--- 给 Neovim 自己的浮窗补关闭键。
---
--- `K`（文档浮窗）与 `gl`（诊断浮窗）是可聚焦浮窗，但 Neovim 用
--- `nvim_open_win(..., false, ...)` 创建它们，**不把焦点放进去**：实测 0.12.4 与 0.11.6
--- 里浮窗出现后当前窗口仍是原窗口（`vim.lsp.util.open_floating_preview` 只给浮窗 buffer
--- 绑了个 `q`，人却不在那个窗口里）。所以只给浮窗 buffer 建 `<Esc>` 没有用。
---
--- 这里的做法：`WinNew` 看到 focusable 浮窗，就在**打开它时所在的 buffer** 上建
--- buffer-local 的 `<Esc>` / `q` / `<C-c>`——有浮窗就关浮窗，没有就原样放行；浮窗自己的
--- buffer 也建一份，用户真用 `nvim_win_set_current_win` / `<C-w>` 走进去时同样能关。
--- 浮窗一关（`WinClosed`）就把原 buffer 上的映射撤掉，不留残留。已有同名映射不覆盖。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

local GROUP = "zedext_float_close"

--- 三条关闭键同口径：只在目标 buffer 上没有同名映射时建。
local MAPS = {
  { lhs = "<Esc>", desc = "zedext: 关闭浮窗" },
  { lhs = "q", desc = "zedext: 关闭浮窗" },
  { lhs = "<C-c>", desc = "zedext: 关闭浮窗" },
}

--- 打开顺序：跟踪到的浮窗窗口 id；`floats.origin[win]` = 打开它时所在的 buffer。
local floats = { origin = {} }

--- bufnr -> { lhs -> "created" | "skipped" }；skipped 的不删（是别人已经设过的）。
local buffers = {}

--- 在目标 buffer 的上下文里查映射（buffer-local 优先，其次全局）。
local function mapped(bufnr, lhs)
  local found = {}
  vim.api.nvim_buf_call(bufnr, function()
    found = vim.fn.maparg(lhs, "n", false, true)
  end)
  return type(found) == "table" and next(found) ~= nil
end

--- 原样放行这个键（不再触发映射，避免自我递归）。
local function passthrough(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "n", false)
end

local close_float

--- 最新一个还活着的浮窗关掉；没有就返回 false（调用方放行原键）。
local function close_newest_float()
  for i = #floats, 1, -1 do
    local win = floats[i]
    if vim.api.nvim_win_is_valid(win) then
      close_float(win)
      return true
    end
    table.remove(floats, i)
  end
  return false
end

--- 键位整组被关掉时也不补：`keymaps = false` 或 `keymaps = { lsp = false }`。
local function enabled()
  return require("zedext.keymaps").enabled(config.ensure())
end

--- 目标 buffer 上的映射只留「还有活浮窗需要它们」的，其余撤掉。
local function reconcile()
  local wanted = {}
  for i = #floats, 1, -1 do
    local win = floats[i]
    if vim.api.nvim_win_is_valid(win) then
      local entry = floats.origin[win]
      wanted[vim.api.nvim_win_get_buf(win)] = true
      if entry ~= nil and vim.api.nvim_buf_is_valid(entry) then
        wanted[entry] = true
      end
    else
      table.remove(floats, i)
      floats.origin[win] = nil
    end
  end
  for bufnr, entries in pairs(buffers) do
    if not wanted[bufnr] or not vim.api.nvim_buf_is_valid(bufnr) then
      if vim.api.nvim_buf_is_valid(bufnr) then
        for lhs, state in pairs(entries) do
          if state == "created" then
            pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
          end
        end
      end
      buffers[bufnr] = nil
    end
  end
end

--- 给一个 buffer 补关闭键；同一个 buffer 只处理一次。
local function map_buffer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or buffers[bufnr] ~= nil then
    return
  end
  local entries = {}
  buffers[bufnr] = entries
  for _, spec in ipairs(MAPS) do
    if mapped(bufnr, spec.lhs) then
      entries[spec.lhs] = "skipped"
    else
      vim.keymap.set("n", spec.lhs, function()
        if not close_newest_float() then
          passthrough(spec.lhs)
        end
      end, {
        buffer = bufnr,
        desc = gettext.t(spec.desc),
        silent = true,
        nowait = true,
      })
      entries[spec.lhs] = "created"
    end
  end
end

--- 关掉一个浮窗：先关窗，再把不再需要的映射撤掉。
function close_float(win)
  if vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  for i = #floats, 1, -1 do
    if floats[i] == win then
      table.remove(floats, i)
    end
  end
  floats.origin[win] = nil
  reconcile()
end

--- 记一个浮窗并补键；普通窗口、非可聚焦浮窗、终端浮窗直接跳过。
--- origin 是「打开浮窗时所在的 buffer」——用户按 `<Esc>` 时人还在那里。
function M.track(win, origin)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative == "" or not cfg.focusable then
    return
  end
  local bufnr = vim.api.nvim_win_get_buf(win)
  -- 终端浮窗要留着 `<Esc>`/`q` 给终端自己用，不接管。
  if vim.bo[bufnr].buftype == "terminal" then
    return
  end
  if not enabled() then
    return
  end
  for _, existing in ipairs(floats) do
    if existing == win then
      return
    end
  end
  floats[#floats + 1] = win
  floats.origin[win] = origin
  map_buffer(bufnr)
  if origin ~= nil and origin ~= bufnr then
    map_buffer(origin)
  end
end

--- 装/清 autocmd 与映射；重复 setup 幂等。
function M.setup(options)
  options = options or config.ensure()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  for bufnr, entries in pairs(buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      for lhs, state in pairs(entries) do
        if state == "created" then
          pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
        end
      end
    end
  end
  buffers = {}
  floats = { origin = {} }
  if not require("zedext.keymaps").enabled(options) then
    return
  end
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  -- WinNew 是唯一「浮窗刚建出来」的钩子：`K`/`gl` 的浮窗不会进 WinEnter/BufEnter
  -- （人始终在原窗口），WinEnter 时浮窗的 buffer 甚至还没换上去，所以在这里记窗口、
  -- 推迟一个 tick 再读 buffer（那会儿 buffer 已经换好了）。
  vim.api.nvim_create_autocmd("WinNew", {
    group = group,
    desc = gettext.t("zedext: 给可聚焦浮窗补 Esc/q 关闭键"),
    callback = function()
      local win = vim.api.nvim_get_current_win()
      local origin = vim.api.nvim_win_get_buf(win)
      vim.schedule(function()
        M.track(win, origin)
      end)
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    desc = gettext.t("zedext: 浮窗关掉后撤掉补的键"),
    callback = function(args)
      local win = tonumber(args.match)
      if win ~= nil then
        vim.schedule(reconcile)
      end
    end,
  })
end

return M
