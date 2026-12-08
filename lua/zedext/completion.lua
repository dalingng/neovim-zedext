--- 打字自动补全：把 LSP 补全接进 Neovim 自己的插入模式补全窗口（候选窗浮在光标处）。
--- 0.12：'autocomplete' 开内置自动补全，'complete' 补 `o` 才会每敲一个字符都问一次
--- omnifunc（LSP attach 时 Neovim 自己设的 `v:lua.vim.lsp.omnifunc`）。
--- 0.11：没有 'autocomplete'（碰它会报错），只调 vim.lsp.completion.enable 靠触发字符出候选。
--- 两个版本都调 enable(..., autotrigger = true)：这样 <C-y> 确认时才会展开代码片段、
--- 执行 textEdit / command。
--- 三项触发类选项**只设在 attach 了 LSP 的 buffer 上**（global-local / buffer-local），全局值一个
--- 不动：全局一开，安装窗口这种 nofile 窗口里打字也会弹候选，候选还是 buffer 里的单词（#71）。
--- 用户装了 nvim-cmp / blink.cmp 就整体让位：选项与客户端都不动，交给它们。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

local GROUP = "zedext_completion"

--- 追加进 'completeopt' 的项：menu 是 0.12 的默认值（保留即可，缺了也不影响弹窗），
--- menuone 让单个候选也弹，noselect 不预选（否则首个候选会被直接插进 buffer），
--- popup 让候选窗浮在光标旁。
local COMPLETEOPT = { "menu", "menuone", "noselect", "popup" }

--- 'autocomplete' 是 0.12 新选项，0.11 上读写会直接报错。
local HAS_AUTOCOMPLETE = vim.fn.has("nvim-0.12") == 1

--- 我们改过的值，收尾时原样还原。`buffers` 按 buffer 记（#71：选项只落在 attach 的 buffer 上）。
local state = {
  --- bufnr -> { autocomplete = 原局部值（nil = 没设过）, completeopt_local = 原局部值（nil = 没设过），
  --- complete = 原值 }
  buffers = {},
  clients = {}, -- bufnr -> { client_id = true }，enable 过的客户端
}

--- 会跟我们抢补全的插件名；都没有返回 nil。
--- 做成模块函数，测试里可以替换掉，不用真装插件。
function M.conflicting_plugin()
  if vim.fn.exists(":CmpStatus") == 2 then
    return "nvim-cmp"
  end
  if pcall(require, "blink.cmp") then
    return "blink.cmp"
  end
  return nil
end

--- 逗号列表里补上缺的项；返回新值和「是否改过」（保持原有顺序，不覆盖用户的值）。
local function append_flags(current, flags)
  local present = {}
  for item in (current or ""):gmatch("[^,]+") do
    present[item] = true
  end
  local missing = {}
  for _, flag in ipairs(flags) do
    if not present[flag] then
      missing[#missing + 1] = flag
    end
  end
  if #missing == 0 then
    return current or "", false
  end
  local tail = table.concat(missing, ",")
  if current == nil or current == "" then
    return tail, true
  end
  return current .. "," .. tail, true
end

--- 读 global-local 选项在某个 buffer 上的「局部值」：没设过是 ""（字符串）/ nil（布尔），
--- 不是继承来的全局值。收尾靠它决定是还原还是 `setlocal <opt><`。
local function local_option(bufnr, name)
  local ok, value = pcall(vim.api.nvim_get_option_value, name, { buf = bufnr, scope = "local" })
  if not ok or value == "" then
    return nil
  end
  return value
end

--- 设 buffer-local 值（global-local 选项只影响这个 buffer）。
local function set_buffer_option(bufnr, name, value)
  pcall(vim.api.nvim_set_option_value, name, value, { buf = bufnr })
end

--- 清掉 buffer-local 值，回到继承全局（`setlocal <opt><`）。
local function reset_buffer_option(bufnr, name)
  pcall(vim.api.nvim_buf_call, bufnr, function()
    pcall(vim.cmd, ("setlocal %s<"):format(name))
  end)
end

--- 'completeopt' 在这个 buffer 上该追加成什么：局部设过就用局部的，否则接着全局的。
local function completeopt_base(bufnr)
  return local_option(bufnr, "completeopt") or vim.o.completeopt
end

--- 只在这个 buffer 上打开补全触发（#71：全局一律不动）。
local function apply_scope(bufnr)
  if HAS_AUTOCOMPLETE then
    set_buffer_option(bufnr, "autocomplete", true)
  end
  set_buffer_option(bufnr, "completeopt", (append_flags(completeopt_base(bufnr), COMPLETEOPT)))
  if HAS_AUTOCOMPLETE then
    local complete = vim.api.nvim_get_option_value("complete", { buf = bufnr })
    set_buffer_option(bufnr, "complete", (append_flags(complete, { "o" })))
  end
end

--- 把补全触发清干净（安装窗口 / 选择器的输入 buffer 用）：那里打字不该弹候选。
--- 第 2 条兜底：将来任何全局触发都不该污染这些窗口。
function M.silence(bufnr)
  bufnr = bufnr or 0
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if HAS_AUTOCOMPLETE then
    pcall(vim.api.nvim_set_option_value, "autocomplete", false, { buf = bufnr })
  end
  pcall(vim.api.nvim_set_option_value, "complete", "", { buf = bufnr })
  pcall(vim.api.nvim_set_option_value, "completeopt", "", { buf = bufnr })
end

--- 给一个客户端接线；没有补全能力的客户端跳过。
--- LspAttach 回调传 client 对象，测试里也可以直接塞一个假 client。
function M.attach(bufnr, client)
  if not client or type(client.id) ~= "number" then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if vim.tbl_get(client.server_capabilities or {}, "completionProvider") == nil then
    return
  end
  if type(vim.lsp.completion) ~= "table" or type(vim.lsp.completion.enable) ~= "function" then
    return
  end
  pcall(vim.lsp.completion.enable, true, client.id, bufnr, { autotrigger = true })
  local clients = state.clients[bufnr] or {}
  state.clients[bufnr] = clients
  clients[client.id] = true
  -- 同一个 buffer 挂多个客户端时只记一次原值、只开一次。
  if state.buffers[bufnr] == nil then
    state.buffers[bufnr] = {
      autocomplete = HAS_AUTOCOMPLETE and local_option(bufnr, "autocomplete") or nil,
      completeopt_local = local_option(bufnr, "completeopt"),
      complete = vim.api.nvim_get_option_value("complete", { buf = bufnr }),
    }
    apply_scope(bufnr)
  end
end

--- 按配置接线；setup() 调用，重复调用幂等（先还原再按新配置接）。
function M.setup(options)
  options = options or config.ensure()
  M.disable()
  if options.completion == false then
    return
  end
  local plugin = M.conflicting_plugin()
  if plugin then
    -- INFO + notify_once：只该知道一次，重复 setup / 多个 LSP buffer 别再刷（#74）。
    vim.notify_once(
      "zedext: " .. gettext.t("检测到 %s，补全交给它，不再接管", plugin),
      vim.log.levels.INFO
    )
    return
  end

  -- 三项选项一行都不在这儿设：等 LspAttach 落到具体 buffer（见 M.attach / apply_scope）。
  -- 全局开 'autocomplete' 会让每个 buffer（含 nofile 窗口）每敲一个字符都弹一次补全（#71）。

  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    desc = gettext.t("zedext: LSP 补全接进插入模式补全窗口"),
    callback = function(args)
      M.attach(args.buf, vim.lsp.get_client_by_id(args.data.client_id))
    end,
  })
  -- setup 可能晚于 LSP attach（lazy.nvim 的 config 时机），补扫已有客户端。
  for _, client in ipairs(vim.lsp.get_clients()) do
    for _, bufnr in ipairs(vim.lsp.get_buffers_by_client_id(client.id)) do
      M.attach(bufnr, client)
    end
  end
  -- lazy.nvim 常在 InsertEnter 才加载 nvim-cmp / blink.cmp；那时再确认一次，
  -- 真装了就让位（把动过的选项与客户端都还原）。
  vim.api.nvim_create_autocmd("InsertEnter", {
    group = group,
    once = true,
    callback = function()
      vim.schedule(function()
        local late = M.conflicting_plugin()
        if late then
          M.disable()
          vim.notify_once(
            "zedext: " .. gettext.t("%s 在 InsertEnter 才加载，补全让给它", late),
            vim.log.levels.INFO
          )
        end
      end)
    end,
  })
end

--- 关掉接线并还原动过的选项（completion = false、检测到补全插件时调用）。
function M.disable()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  local api = vim.lsp.completion
  if type(api) == "table" and type(api.enable) == "function" then
    for bufnr, clients in pairs(state.clients) do
      if vim.api.nvim_buf_is_valid(bufnr) then
        for client_id in pairs(clients) do
          pcall(api.enable, false, client_id, bufnr)
        end
      end
    end
  end
  -- 按 buffer 还原：#71 之后这些值只在 attach 过的 buffer 上当局部值，别留残留。
  for bufnr, saved in pairs(state.buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      if HAS_AUTOCOMPLETE then
        if saved.autocomplete == nil then
          reset_buffer_option(bufnr, "autocomplete")
        else
          set_buffer_option(bufnr, "autocomplete", saved.autocomplete)
        end
      end
      if saved.completeopt_local == nil then
        reset_buffer_option(bufnr, "completeopt")
      else
        set_buffer_option(bufnr, "completeopt", saved.completeopt_local)
      end
      set_buffer_option(bufnr, "complete", saved.complete)
    end
  end
  state = {
    buffers = {},
    clients = {},
  }
end

return M
