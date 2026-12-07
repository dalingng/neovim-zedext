--- 打字自动补全：把 LSP 补全接进 Neovim 自己的插入模式补全窗口（候选窗浮在光标处）。
--- 0.12：'autocomplete' 开内置自动补全，'complete' 补 `o` 才会每敲一个字符都问一次
--- omnifunc（LSP attach 时 Neovim 自己设的 `v:lua.vim.lsp.omnifunc`）。
--- 0.11：没有 'autocomplete'（碰它会报错），只调 vim.lsp.completion.enable 靠触发字符出候选。
--- 两个版本都调 enable(..., autotrigger = true)：这样 <C-y> 确认时才会展开代码片段、
--- 执行 textEdit / command。
--- 用户装了 nvim-cmp / blink.cmp 就整体让位：选项与客户端都不动，交给它们。
local config = require("zedext.config")

local M = {}

local GROUP = "zedext_completion"

--- 追加进 'completeopt' 的项：menu 是 0.12 的默认值（保留即可，缺了也不影响弹窗），
--- menuone 让单个候选也弹，noselect 不预选（否则首个候选会被直接插进 buffer），
--- popup 让候选窗浮在光标旁。
local COMPLETEOPT = { "menu", "menuone", "noselect", "popup" }

--- 'autocomplete' 是 0.12 新选项，0.11 上读写会直接报错。
local HAS_AUTOCOMPLETE = vim.fn.has("nvim-0.12") == 1

--- 我们改过的值，收尾时原样还原；nil 表示没动过。
local state = {
  autocomplete = nil, -- 改之前的 'autocomplete'
  completeopt = nil, -- 改之前的整串 'completeopt'
  complete = nil, -- 改之前的 'complete'（全局值）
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
    vim.notify(
      ("zedext: 检测到 %s，补全交给它，不再接管"):format(plugin),
      vim.log.levels.DEBUG
    )
    return
  end

  if HAS_AUTOCOMPLETE and not vim.o.autocomplete then
    state.autocomplete = vim.o.autocomplete
    vim.o.autocomplete = true
  end
  local completeopt, completeopt_changed = append_flags(vim.o.completeopt, COMPLETEOPT)
  if completeopt_changed then
    state.completeopt = vim.o.completeopt
    vim.o.completeopt = completeopt
  end
  -- `o` 是 0.12 才加进 'complete' 的源（0.11 上写进去直接 E539）。
  if HAS_AUTOCOMPLETE then
    local complete, complete_changed = append_flags(vim.o.complete, { "o" })
    if complete_changed then
      state.complete = vim.o.complete
      vim.o.complete = complete
    end
  end

  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    desc = "zedext: LSP 补全接进插入模式补全窗口",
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
          vim.notify(
            ("zedext: %s 在 InsertEnter 才加载，补全让给它"):format(late),
            vim.log.levels.DEBUG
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
  if state.complete ~= nil then
    vim.o.complete = state.complete
  end
  if state.completeopt ~= nil then
    vim.o.completeopt = state.completeopt
  end
  if state.autocomplete ~= nil then
    vim.o.autocomplete = state.autocomplete
  end
  state = {
    autocomplete = nil,
    completeopt = nil,
    complete = nil,
    clients = {},
  }
end

return M
