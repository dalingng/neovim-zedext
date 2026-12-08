-- 客户端侧主动 pull 诊断：给只做 pull 的服务端（csharp-ls 这类）补一条通道。
--
-- 背景：这类服务端用**动态注册**声明 `textDocument/diagnostic`（diagnosticProvider），
-- 一旦客户端宣告了该能力就不再 push。Neovim 客户端会宣告，却不接受服务端的动态注册：
-- `client.server_capabilities.diagnosticProvider` 为 nil，
-- `client:supports_method("textDocument/diagnostic")` 为 false，自动 pull 被能力检查拦掉，
-- 结果是既不 push 也拉不到。
--
-- 这里的做法：低层 `client:request` 不做能力检查，直接发 `textDocument/diagnostic`，
-- 再把报告交给 Neovim 自己的诊断处理器 `vim.lsp.diagnostic.on_diagnostic` 写回——走的
-- 就是它自动 pull 时那条路（含 LSP Diagnostic → vim.Diagnostic 的转换与命名空间）。
--
-- 默认关闭：`setup({ diagnostics = { pull = { "csharp" } } })` 才生效，push 型服务端
-- （taplo / intelephense / ruby-lsp）不会被多拉一遍。
local M = {}

local config = require("zedext.config")
local gettext = require("zedext.gettext")

--- 拿到非空诊断前最多补拉几次（冷启动时服务端可能还没载入完工程）。
local MAX_PROBES = 6
--- 补拉间隔（ms）：首次空报告之后等工程继续载入。
local PROBE_INTERVAL = 2000
--- 编辑后重拉的去抖（ms）。
local EDIT_DEBOUNCE = 500
--- 等客户端 initialize 完成的上限（每步 500 ms，共 20 s）。
local INIT_WAIT_STEPS = 40

--- 通过 attach(name) 打开 pull 的客户端名（"zedext-csharp" …）。
local registered = {}

--- 装过 hook 的 client_id，避免重复包 handler。
local hooked = {}

--- 已包过 `$/progress` 的 client_id（Lua 函数不能挂字段，用独立表记）。
local progress_wrapped = {}

--- [client_id][bufnr] = { result_id, written, probes, init_waits }
local states = {}

--- 每个 buffer 的编辑去抖序号：只有最后一次调度真正发请求。
local edit_seq = {}

--- 扩展 id 是否在 setup({ diagnostics = { pull = … } }) 里。
local function pull_enabled(name)
  local id = name:match("^zedext%-(.+)$")
  if not id then
    return false
  end
  local opts = config.ensure()
  local pull = type(opts.diagnostics) == "table" and opts.diagnostics.pull or nil
  if type(pull) ~= "table" then
    return false
  end
  for _, item in ipairs(pull) do
    if item == id then
      return true
    end
  end
  return false
end

local function state_of(client_id, bufnr)
  states[client_id] = states[client_id] or {}
  local st = states[client_id][bufnr]
  if not st then
    st = { probes = 0, init_waits = 0 }
    states[client_id][bufnr] = st
  end
  return st
end

--- Neovim 0.12 的 on_diagnostic 会读内部 bufstate（只有 `_enable` 会建），0.11 不需要；
--- 两边都调一次是幂等的。私有 API，用 pcall 兜住版本差异。
local function ensure_pull_state(bufnr)
  if type(vim.lsp.diagnostic._enable) == "function" then
    pcall(vim.lsp.diagnostic._enable, bufnr)
  end
end

--- 发一次 textDocument/diagnostic 并把结果交给 Neovim 的诊断处理器。
local function pull(client, bufnr, why)
  if not client or not vim.lsp.get_client_by_id(client.id) then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  if vim.bo[bufnr].buftype ~= "" then
    return
  end
  local st = state_of(client.id, bufnr)
  if not client.initialized then
    -- initialize 还没回来，现在发请求是协议违规；等一会儿再看。
    st.init_waits = st.init_waits + 1
    if st.init_waits <= INIT_WAIT_STEPS then
      vim.defer_fn(function()
        pull(client, bufnr, "init-wait")
      end, 500)
    end
    return
  end
  st.init_waits = 0

  local params = { textDocument = { uri = vim.uri_from_bufnr(bufnr) } }
  local cap = client.server_capabilities and client.server_capabilities.diagnosticProvider
  if type(cap) == "table" and cap.identifier ~= nil then
    params.identifier = cap.identifier
  end
  if st.result_id ~= nil then
    params.previousResultId = st.result_id
  end

  local function handler(err, result)
    if err ~= nil or type(result) ~= "table" then
      vim.lsp.log.warn(
        "zedext: "
          .. gettext.t(
            "pull 诊断失败（%s, bufnr=%d）: %s",
            tostring(why),
            bufnr,
            vim.inspect(err or result)
          )
      )
      return
    end
    if result.resultId ~= nil then
      st.result_id = result.resultId
    end
    if result.kind == "unchanged" then
      return
    end
    local items = result.items
    local has_items = type(items) == "table" and vim.islist(items) and #items > 0
    local ctx = {
      client_id = client.id,
      bufnr = bufnr,
      method = "textDocument/diagnostic",
      params = params,
    }
    if has_items then
      st.written = true
      st.probes = 0
      vim.lsp.diagnostic.on_diagnostic(nil, result, ctx)
      return
    end
    if st.written then
      -- 以前有、现在没有：真修好了，让 Neovim 清掉；冷启动早期的空报告不走这里，
      -- 免得把服务端还没载入完的空表当结论写下去。
      st.written = false
      vim.lsp.diagnostic.on_diagnostic(nil, result, ctx)
      return
    end
    if st.probes < MAX_PROBES then
      -- 工程还没载入完（冷启动常见）：有界补拉，不无限轮询。
      st.probes = st.probes + 1
      vim.defer_fn(function()
        pull(client, bufnr, "probe")
      end, PROBE_INTERVAL)
    end
  end

  local ok, err = pcall(client.request, client, "textDocument/diagnostic", params, handler, bufnr)
  if not ok then
    vim.lsp.log.warn(
      "zedext: "
        .. gettext.t("pull 诊断请求发不出去（%s）: %s", tostring(why), tostring(err))
    )
  end
end

--- 编辑后重拉：BufWritePost / TextChanged 共用，500 ms 去抖。
local function schedule_edit_pull(bufnr)
  edit_seq[bufnr] = (edit_seq[bufnr] or 0) + 1
  local mine = edit_seq[bufnr]
  vim.defer_fn(function()
    if edit_seq[bufnr] ~= mine then
      return
    end
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
      if registered[client.name] then
        pull(client, bufnr, "edit")
      end
    end
  end, EDIT_DEBOUNCE)
end

--- 包一层 `$/progress` handler：收到 `end` 后拉一次。
--- 不按 token 文案匹配（各服务端 token 名不一，且可能是多个并行 token）。
local function wrap_progress(client)
  if progress_wrapped[client.id] then
    return
  end
  progress_wrapped[client.id] = true
  client.handlers = client.handlers or {}
  local current = client.handlers["$/progress"]
  local inner = current or vim.lsp.handlers["$/progress"]
  local wrapper = function(err, result, ctx, ...)
    if inner then
      inner(err, result, ctx, ...)
    end
    local value = type(result) == "table" and result.value or nil
    if type(value) == "table" and value.kind == "end" then
      vim.defer_fn(function()
        if not vim.lsp.get_client_by_id(client.id) then
          return
        end
        for bufnr in pairs(client.attached_buffers or {}) do
          pull(client, bufnr, "progress")
        end
      end, 200)
    end
  end
  client.handlers["$/progress"] = wrapper
end

local function setup_client(client)
  if hooked[client.id] then
    return
  end
  hooked[client.id] = true
  wrap_progress(client)
end

local function enable_buf(client, bufnr)
  ensure_pull_state(bufnr)
  state_of(client.id, bufnr)
  -- attach 之后先自己拉一次：冷启动时服务端可能还没载入完，空报告会触发有界补拉。
  vim.defer_fn(function()
    pull(client, bufnr, "attach")
  end, 1000)
end

local augroup = nil

local function ensure_autocmds()
  if augroup then
    return
  end
  augroup = vim.api.nvim_create_augroup("zedext.diagnostics", { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = augroup,
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if not client or not registered[client.name] then
        return
      end
      setup_client(client)
      enable_buf(client, args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("LspDetach", {
    group = augroup,
    callback = function(args)
      local client_id = args.data.client_id
      hooked[client_id] = nil
      progress_wrapped[client_id] = nil
      states[client_id] = nil
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWritePost", "TextChanged" }, {
    group = augroup,
    callback = function(args)
      schedule_edit_pull(args.buf)
    end,
  })
end

--- 为某个客户端名打开 pull 诊断（由 `enable()` 末尾调用，也可单独调）。
--- 配置里没列这个扩展时是空操作，并顺带注销（改成 pull = {} 后要能关掉）。
function M.attach(name)
  if type(name) ~= "string" or not name:match("^zedext%-") then
    return
  end
  if not pull_enabled(name) then
    registered[name] = nil
    return
  end
  registered[name] = true
  ensure_autocmds()
  -- enable() 末尾调用时客户端可能已经 attach（attach_open_buffers 是同步的），补装 hook。
  for _, client in ipairs(vim.lsp.get_clients({ name = name })) do
    setup_client(client)
    for bufnr in pairs(client.attached_buffers or {}) do
      enable_buf(client, bufnr)
    end
  end
end

return M
