--- 光标行行内 blame：行末 virt_text `作者 · 3 天前`（只读展示）。
---
--- git 调用一律走 `zedext.git`（#83 的地基）：`M.blame(bufnr)` 是同步缓存，这里只负责
--- 「光标停哪行就渲染哪行」+ 300 ms 防抖 + 开关。与 Zed 的口径差异：Zed 的
--- `inline_blame.delay_ms` 默认 0，我们固定 300 ms，避免每次移动光标都 fork 一个 git。
local gettext = require("zedext.gettext")

local M = {}

local NS = vim.api.nvim_create_namespace("zedext_git_blame")
local AUGROUP = "zedext_git_blame"
local HL = "ZedextGitBlame"

--- 防抖间隔：CursorMoved(I) 停 300 ms 后才渲染一次。
M.DEBOUNCE_MS = 300

local uv = vim.uv or vim.loop

local state = {
  --- setup 之后才有意义；false 时零 extmark、零 autocmd。
  enabled = false,
  --- [bufnr] = uv_timer
  timers = {},
}

--- 惰性取 git 模块：它可能还没被 setup 过（本模块只读它的缓存）。
local function git()
  local ok, mod = pcall(require, "zedext.git")
  if ok and type(mod) == "table" then
    return mod
  end
  return nil
end

--- epoch 秒 → 相对时间（与 Zed `inline_blame.date_style = "relative"` 一致）。
function M.relative_time(time)
  if type(time) ~= "number" then
    return nil
  end
  local delta = os.time() - time
  if delta < 0 then
    delta = 0
  end
  if delta < 60 then
    return gettext.t("刚刚")
  elseif delta < 3600 then
    return gettext.t("%d 分钟前", math.floor(delta / 60))
  elseif delta < 86400 then
    return gettext.t("%d 小时前", math.floor(delta / 3600))
  elseif delta < 30 * 86400 then
    return gettext.t("%d 天前", math.floor(delta / 86400))
  elseif delta < 365 * 86400 then
    return gettext.t("%d 个月前", math.floor(delta / (30 * 86400)))
  end
  return gettext.t("%d 年前", math.floor(delta / (365 * 86400)))
end

--- 一条 blame 记录 → virt_text 文案；作者或时间都缺就返回 nil（不画）。
function M.text(entry)
  if type(entry) ~= "table" then
    return nil
  end
  local rel = M.relative_time(entry.time)
  local author = type(entry.author) == "string" and vim.trim(entry.author) or ""
  if author == "" then
    return rel
  end
  if rel == nil then
    return author
  end
  return author .. " · " .. rel
end

local function stop_timer(bufnr)
  local timer = state.timers[bufnr]
  if timer ~= nil then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    state.timers[bufnr] = nil
  end
end

local function clear_buffer(bufnr)
  stop_timer(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  end
end

--- 清掉所有 buffer 的标记与定时器（setup(false) / 关闭时用）。
function M.clear()
  for bufnr in pairs(state.timers) do
    stop_timer(bufnr)
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
    end
  end
end

--- 立刻按光标所在行重画（不防抖）。返回是否画上了。
function M.render(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not state.enabled or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local win = vim.fn.bufwinid(bufnr)
  if win == -1 then
    return false
  end
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local mod = git()
  if mod == nil then
    return false
  end
  local ok, blame = pcall(mod.blame, bufnr)
  if not ok or type(blame) ~= "table" then
    return false
  end
  local text = M.text(blame[lnum])
  if text == nil then
    return false
  end
  vim.api.nvim_buf_set_extmark(bufnr, NS, lnum - 1, 0, {
    virt_text = { { text, HL } },
    virt_text_pos = "eol",
  })
  return true
end

local function schedule(bufnr)
  if not state.enabled or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  stop_timer(bufnr)
  local timer = uv.new_timer()
  if timer == nil then
    -- 定时器都开不出来（极端环境）就退化成同步渲染，功能不丢。
    M.render(bufnr)
    return
  end
  state.timers[bufnr] = timer
  timer:start(
    M.DEBOUNCE_MS,
    0,
    vim.schedule_wrap(function()
      stop_timer(bufnr)
      M.render(bufnr)
    end)
  )
end

--- setup(opts)：opts 就是 config.options.git（可能整组 false）。
--- 只读 inline_blame 这一项；enabled / gutter / debounce 由 #83 的 git 模块自己管。
function M.setup(opts)
  -- 先判 false：`false or {}` 会变成 {}，开关就永远关不掉。
  local enabled = true
  if opts == false then
    enabled = false
  elseif type(opts) == "table" and opts.inline_blame == false then
    enabled = false
  end

  M.clear()
  state.enabled = enabled
  vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  if not enabled then
    return M
  end

  vim.api.nvim_set_hl(0, HL, { link = "Comment", default = true })
  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = false })

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    callback = function(args)
      schedule(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
    group = group,
    callback = function(args)
      schedule(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "BufHidden", "BufDelete" }, {
    group = group,
    callback = function(args)
      clear_buffer(args.buf)
    end,
  })
  -- #83 的 git 模块算完缓存后广播这个事件：缓存变了要立刻重画，不等下次移动。
  -- 广播可能不带 buffer（args.buf == 0 = 当前缓冲区），那就画当前这个。
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "ZedextGitUpdate",
    callback = function(args)
      local target = args.buf ~= 0 and args.buf or vim.api.nvim_get_current_buf()
      if vim.api.nvim_buf_is_valid(target) then
        M.render(target)
      end
    end,
  })
  return M
end

return M
