--- zedext 的 LSP 通用键位：任何 LSP 客户端 attach 到 buffer 就建 buffer-local 映射
--- （zedext-* 与原生语言预设一视同仁），不动全局键位，也不覆盖用户自己设过的同名映射。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

local GROUP = "zedext_lsp_keymaps"

--- 默认映射：动作包一层函数，按键时才 require/取 vim.lsp.buf（和内置映射一致）。
--- name 是 keymaps.lsp 里覆盖键位的键；desc 是 msgid（装映射时按当前语言翻译，
--- 所以 :ZedExt lang 切完要重建）；default_desc 表示「这是 Neovim 内置默认
--- 映射，可以覆盖」，用户自己 set 过的同名映射仍然跳过。
local MAPS = {
  {
    name = "definition",
    lhs = "gd",
    desc = "zedext: 跳到定义",
    action = function()
      require("zedext.locations").show("definition")
    end,
  },
  {
    name = "declaration",
    lhs = "gD",
    desc = "zedext: 跳到声明",
    action = function()
      require("zedext.locations").show("declaration")
    end,
  },
  {
    name = "hover",
    lhs = "K",
    desc = "zedext: 悬浮文档",
    action = function()
      vim.lsp.buf.hover()
    end,
  },
  {
    name = "diagnostics",
    lhs = "gl",
    desc = "zedext: 诊断浮窗",
    action = function()
      vim.diagnostic.open_float()
    end,
  },
  {
    name = "signature",
    lhs = "<C-s>",
    desc = "zedext: 函数签名",
    action = function()
      vim.lsp.buf.signature_help()
    end,
  },
  {
    name = "code_action",
    lhs = "gra",
    desc = "zedext: 代码动作（中文浮窗）",
    action = function()
      vim.lsp.buf.code_action()
    end,
    -- gra 也是 Neovim 内置默认映射：内置的要覆盖，用户自己 set 过的要保留
    default_desc = "vim.lsp.buf.code_action()",
  },
  {
    name = "references",
    lhs = "grr",
    desc = "zedext: 引用列表（浮窗）",
    action = function()
      require("zedext.references").show()
    end,
    -- grr 是 Neovim 内置默认映射：内置的要覆盖，用户自己 set 过的要保留
    default_desc = "vim.lsp.buf.references()",
  },
}

--- keymaps.lsp 可以是 true / false / 表；表里按 name 覆盖键位，false 表示不绑。
local function lhs_for(spec, keymaps)
  local lsp = type(keymaps) == "table" and keymaps.lsp or nil
  if type(lsp) == "table" then
    local value = lsp[spec.name]
    if value == false then
      return nil
    end
    if type(value) == "string" and value ~= "" then
      return value
    end
  end
  return spec.lhs
end

--- 目标 buffer 里这个键位是不是 Neovim 内置默认映射（内置的可以覆盖）。
local function builtin_default(bufnr, lhs, spec)
  if spec.default_desc == nil then
    return false
  end
  local info = {}
  vim.api.nvim_buf_call(bufnr, function()
    info = vim.fn.maparg(lhs, "n", false, true)
  end)
  return type(info) == "table" and (info.desc or "") == spec.default_desc
end

--- `keymaps = false` 整组关；`keymaps = { lsp = false }` 只关这一组。
function M.enabled(options)
  local keymaps = options and options.keymaps
  if keymaps == false then
    return false
  end
  if type(keymaps) == "table" and keymaps.lsp == false then
    return false
  end
  return true
end

--- bufnr -> { lhs -> "created" | "skipped" }；skipped 的不删（是用户的映射）。
local installed = {}

--- 这个 buffer 上每条键位的结果：`created` 是本插件建的，`skipped` 是原本就有的。
--- 跳过时不再打任何提示（#74），想知道「K 为什么不是插件的」看这里或 `:verbose map K`。
function M.installed(bufnr)
  return vim.deepcopy(installed[bufnr] or {})
end

local function cleanup()
  for bufnr, created in pairs(installed) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      for lhs, state in pairs(created) do
        if state == "created" then
          pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
        end
      end
    end
  end
  installed = {}
end

--- 在目标 buffer 的上下文里查映射（buffer-local 优先，其次全局）。
local function mapped(bufnr, lhs)
  local found = {}
  vim.api.nvim_buf_call(bufnr, function()
    found = vim.fn.maparg(lhs, "n", false, true)
  end)
  return type(found) == "table" and next(found) ~= nil
end

--- 给一个 buffer 建映射：任何 LSP 客户端都建全组，原生语言（gopls / rust-analyzer 等）
--- 与 zedext-* 客户端一视同仁。
function M.attach(bufnr, client)
  if not client or type(client.name) ~= "string" then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local options = config.ensure()
  if not M.enabled(options) then
    return
  end
  local created = installed[bufnr] or {}
  installed[bufnr] = created
  vim.api.nvim_buf_call(bufnr, function()
    for _, spec in ipairs(MAPS) do
      local lhs = lhs_for(spec, options.keymaps)
      if lhs ~= nil and not created[lhs] then
        if mapped(bufnr, lhs) and not builtin_default(bufnr, lhs, spec) then
          -- 静默跳过：DEBUG 级 notify 在 Neovim 里不隐身（默认实现忽略 level），
          -- 而 0.12 在 attach 时自己建 buffer-local K，等于每开一个代码文件刷一条（#74）。
          -- 想知道为什么某条没建：`M.installed(bufnr)` 或 `:verbose map <键>`。
          created[lhs] = "skipped"
        else
          vim.keymap.set("n", lhs, spec.action, {
            buffer = bufnr,
            desc = gettext.t(spec.desc),
            silent = true,
          })
          created[lhs] = "created"
        end
      end
    end
  end)
end

--- 注册 LspAttach（幂等：先删组与旧映射再建）；补扫已经 attach 的 LSP 客户端。
function M.setup(options)
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  cleanup()
  if not M.enabled(options) then
    return
  end
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    desc = gettext.t("zedext: 给 zedext 客户端加 LSP 键位"),
    callback = function(args)
      M.attach(args.buf, vim.lsp.get_client_by_id(args.data.client_id))
    end,
  })
  for _, client in ipairs(vim.lsp.get_clients()) do
    if type(client.name) == "string" then
      for _, bufnr in ipairs(vim.lsp.get_buffers_by_client_id(client.id)) do
        M.attach(bufnr, client)
      end
    end
  end
end

return M
