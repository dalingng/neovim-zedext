--- zdext 的 LSP 通用键位：只在真正 attach 了 `zedext-*` 客户端的 buffer 建 buffer-local
--- 映射，不动全局键位，也不覆盖用户自己设过的同名映射。
local config = require("zedext.config")

local M = {}

local GROUP = "zedext_lsp_keymaps"

--- 5 条默认映射：动作包一层函数，按键时才 require/取 vim.lsp.buf（和内置映射一致）。
local MAPS = {
  {
    lhs = "gd",
    desc = "zedext: 跳到定义",
    action = function()
      vim.lsp.buf.definition()
    end,
  },
  {
    lhs = "gD",
    desc = "zedext: 跳到声明",
    action = function()
      vim.lsp.buf.declaration()
    end,
  },
  {
    lhs = "K",
    desc = "zedext: 悬浮文档",
    action = function()
      vim.lsp.buf.hover()
    end,
  },
  {
    lhs = "gl",
    desc = "zedext: 诊断浮窗",
    action = function()
      vim.diagnostic.open_float()
    end,
  },
  {
    lhs = "<C-s>",
    desc = "zedext: 函数签名",
    action = function()
      vim.lsp.buf.signature_help()
    end,
  },
}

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

--- 给一个 buffer 建映射；client 必须是 zdext-*（别的 LSP 客户端不碰）。
function M.attach(bufnr, client)
  if not client or type(client.name) ~= "string" or not client.name:match("^zedext%-") then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if not M.enabled(config.ensure()) then
    return
  end
  local created = installed[bufnr] or {}
  installed[bufnr] = created
  vim.api.nvim_buf_call(bufnr, function()
    for _, spec in ipairs(MAPS) do
      local lhs = spec.lhs
      if not created[lhs] then
        if mapped(bufnr, lhs) then
          created[lhs] = "skipped"
          vim.notify(("zedext: %s 已有映射，跳过"):format(lhs), vim.log.levels.DEBUG)
        else
          vim.keymap.set("n", lhs, spec.action, {
            buffer = bufnr,
            desc = spec.desc,
            silent = true,
          })
          created[lhs] = "created"
        end
      end
    end
  end)
end

--- 注册 LspAttach（幂等：先删组与旧映射再建）；补扫已经 attach 的 zdext 客户端。
function M.setup(options)
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  cleanup()
  if not M.enabled(options) then
    return
  end
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    desc = "zedext: 给 zdext 客户端加 LSP 键位",
    callback = function(args)
      M.attach(args.buf, vim.lsp.get_client_by_id(args.data.client_id))
    end,
  })
  for _, client in ipairs(vim.lsp.get_clients()) do
    if type(client.name) == "string" and client.name:match("^zedext%-") then
      for _, bufnr in ipairs(vim.lsp.get_buffers_by_client_id(client.id)) do
        M.attach(bufnr, client)
      end
    end
  end
end

return M
