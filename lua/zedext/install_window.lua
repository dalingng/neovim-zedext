--- 安装窗口：内置浮窗里的扩展目录——分类页签、实时输入过滤、已装三态筛选。
---
--- 为什么不用 picker：分类与筛选如果三套外部选择器（telescope / fzf-lua / snacks）各写一遍
--- 不划算，而且没装任何选择器插件的用户就完全用不上。这里只用 nvim_open_win，零依赖。
---
--- 数据源是 `zedext plugin catalog --json`（字段 id/name/version/abi/categories/installed/
--- status/reason，契约见 #56 的 Thread）。CLI 太旧没有这条命令时回退 `plugin list --json`：
--- 分类退化成只有 language，已装状态用扩展目录现判。
---
--- 键位（都是 buffer-local）：<Tab> 循环分类、1/2/3 直达分类、<C-e> 三态筛选、
--- <CR> 已装进动作菜单 / 未装直接装、<C-n>/<C-p>/上下移光标、<Esc> 退出输入、normal 下 <Esc>/q 关闭。
--- 注意 <C-i> 与 <Tab> 在终端是同一个键码（0x09），没法同时绑两个动作，所以筛选落在 <C-e>。
---
--- 第 2 行是用户的输入行：重绘一律不写它（写它会打断 insert），行首 <BS> 直接吞掉——
--- 否则会把输入行 join 到页签行上，行结构一崩，后续就读到脏的查询词。
local gettext = require("zedext.gettext")

local M = {}

local TABS = { "language", "dap", "snippets" }
-- 筛选按钮的文案：msgid 是中文，en 由 .po 给
local FILTER_MSGID = { all = "全部", installed = "只看已装", uninstalled = "只看未装" }
local FILTERS = { "all", "installed", "uninstalled" }
local NS = vim.api.nvim_create_namespace("zedext.install_window")
local HEADER = 3 -- 页签行 / 输入行 / 状态行
local INPUT_ROW = 2 -- 输入行（1 基）；只有光标落在这一行时 buffer 才算查询源
local BS_KEY = vim.api.nvim_replace_termcodes("<BS>", true, false, true)

local function options()
  return require("zedext.config").ensure()
end

local function installed_on_disk(id)
  return vim.fn.isdirectory(vim.fs.joinpath(options().data_dir, "extensions", id)) == 1
end

--- 读目录数据：优先 catalog；CLI 不认这条命令就回退 list。
--- 返回 items, fallback(boolean), err（失败时 items 为 nil）。
function M.load()
  local mod = require("zedext")
  local r = mod.run_cli({ "plugin", "catalog", "--json", "--data-dir", options().data_dir })
  if r.code == 0 then
    local ok, data = pcall(vim.json.decode, r.stdout)
    if ok and type(data) == "table" and type(data.extensions) == "table" then
      local items = {}
      for _, ext in ipairs(data.extensions) do
        items[#items + 1] = vim.tbl_extend("force", ext, {
          categories = type(ext.categories) == "table" and ext.categories or { "language" },
        })
      end
      return items, false
    end
  end
  local list, err = mod.list_extensions()
  if not list then
    return nil, true, err
  end
  local items = {}
  for _, ext in ipairs(list) do
    items[#items + 1] = vim.tbl_extend("force", ext, {
      categories = { "language" },
      installed = installed_on_disk(ext.id),
    })
  end
  return items, true
end

--- 三个状态色组只做默认链接，任何配色都自适应；用户可自行覆盖同名组。
local function ensure_highlights()
  vim.api.nvim_set_hl(0, "ZedExtInstalled", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "ZedExtUnavailable", { link = "DiagnosticError", default = true })
  vim.api.nvim_set_hl(0, "ZedExtPending", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "ZedExtTabActive", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "ZedExtTabInactive", { link = "Comment", default = true })
end

--- 打开安装窗口。返回句柄（测试直接驱动过滤 / 切类 / 选中，不必 feedkeys）。
function M.open()
  local items, fallback, err = M.load()
  if not items then
    vim.notify(
      "zedext: " .. gettext.t("读取扩展目录失败：%s", tostring(err)),
      vim.log.levels.ERROR
    )
    return nil
  end
  if fallback then
    vim.notify(
      "zedext: "
        .. gettext.t(
          "当前 CLI 没有 `plugin catalog`，已回退 `plugin list`（没有分类，升级后可用）"
        ),
      vim.log.levels.WARN
    )
  end
  ensure_highlights()

  local list = require("zedext.list")
  local state = {
    tab = 1,
    query = "",
    filter = "all",
    cursor = 1,
    closed = false,
    drawing = false,
    fallback = fallback,
  }
  local filtered = {}

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buftype = "nofile"
  -- 这个窗口是用来打字的（输入行即查询词），补全触发一律关掉：否则 0.12 的自动补全会把
  -- 列表里的词当候选弹出来（#71）。全局触发也不该漏进来，所以三项都显式设。
  require("zedext.completion").silence(buf)
  local win

  local function alive()
    return not state.closed and win ~= nil and vim.api.nvim_win_is_valid(win)
  end

  local function tab_items()
    local name = TABS[state.tab]
    local out = {}
    for _, ext in ipairs(items) do
      if vim.tbl_contains(ext.categories or { "language" }, name) then
        out[#out + 1] = ext
      end
    end
    return out
  end

  local function counts()
    local by = {}
    for _, name in ipairs(TABS) do
      by[name] = 0
    end
    for _, ext in ipairs(items) do
      for _, name in ipairs(ext.categories or { "language" }) do
        if by[name] ~= nil then
          by[name] = by[name] + 1
        end
      end
    end
    return by
  end

  local function matches(ext, query)
    if query == "" then
      return true
    end
    local id = (ext.id or ""):lower()
    local name = (ext.name or ""):lower()
    return id:find(query, 1, true) ~= nil or name:find(query, 1, true) ~= nil
  end

  local function apply_filter()
    local query = state.query:lower()
    filtered = {}
    for _, ext in ipairs(tab_items()) do
      local installed = ext.installed == true
      local keep = state.filter == "all"
        or (state.filter == "installed" and installed)
        or (state.filter == "uninstalled" and not installed)
      if keep and matches(ext, query) then
        filtered[#filtered + 1] = ext
      end
    end
    if state.cursor > #filtered or state.cursor < 1 then
      state.cursor = 1
    end
  end

  local function row_text(ext)
    local d = list.describe(ext)
    local mark = d.installed and "✓ " or "  "
    local label = d.label and (" · " .. d.label) or ""
    return ("%s%s (%s) %s%s"):format(mark, d.id or "", d.name, d.version, label), d
  end

  local function row_group(d)
    if d.installed then
      return "ZedExtInstalled"
    elseif d.bad then
      return "ZedExtUnavailable"
    elseif d.status == "parsable" then
      -- 没装又「可解析」= 装下去就能用，用黄色提醒这是可选项。
      return "ZedExtPending"
    end
  end

  local function status_line()
    return gettext.t(
      "筛选: %s · <C-e> 切换 · <Tab> 类别 · 1/2/3 直达 · <CR> 安装/动作 · q 关闭",
      gettext.t(FILTER_MSGID[state.filter])
    )
  end

  local function draw()
    if not alive() then
      return
    end
    state.drawing = true
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)

    local by = counts()
    local tabs = {}
    for i, name in ipairs(TABS) do
      tabs[i] = ("%s %d"):format(name, by[name] or 0)
    end
    local tabs_text = table.concat(tabs, "   ")

    local body = {}
    local groups = {}
    if #filtered == 0 then
      body[1] = "  (none)"
    else
      for i, ext in ipairs(filtered) do
        local text, d = row_text(ext)
        body[i] = (i == state.cursor and "❯ " or "  ") .. text
        groups[i] = row_group(d)
      end
    end

    -- 行数只应由 draw 自己改变；和上次画完的行数不一致，说明有人在 draw 之外动了
    -- 行结构（退格 join、用户 dd）。这时整块重建并按 state.query 恢复输入行——绝不
    -- 拿「第 2 行当前内容」当查询，结构坏时它可能是页签行或状态行。
    if state.lines_drawn ~= nil and vim.api.nvim_buf_line_count(buf) ~= state.lines_drawn then
      local lines = { tabs_text, state.query, status_line() }
      vim.list_extend(lines, body)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    else
      -- 输入行（第 2 行）归用户，重绘一律不碰它：改了它就会打断 insert（光标列、
      -- undo 合并点），这正是「按退格后输入行出现 kb」的放大器。
      if vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= tabs_text then
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { tabs_text })
      end
      local status = status_line()
      if vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1] ~= status then
        vim.api.nvim_buf_set_lines(buf, 2, 3, false, { status })
      end
      if not vim.deep_equal(vim.api.nvim_buf_get_lines(buf, HEADER, -1, false), body) then
        vim.api.nvim_buf_set_lines(buf, HEADER, -1, false, body)
      end
    end
    state.lines_drawn = vim.api.nvim_buf_line_count(buf)

    local offset = 0
    for i, text in ipairs(tabs) do
      local hl = i == state.tab and "ZedExtTabActive" or "ZedExtTabInactive"
      vim.api.nvim_buf_set_extmark(buf, NS, 0, offset, { end_col = offset + #text, hl_group = hl })
      offset = offset + #text + 3
    end
    if #filtered > 0 then
      for i, group in ipairs(groups) do
        if group then
          vim.api.nvim_buf_set_extmark(buf, NS, HEADER + i - 1, 0, {
            end_col = #body[i],
            hl_group = group,
          })
        end
      end
    end

    local height = math.max(HEADER + 2, math.min(HEADER + math.max(#filtered, 1), 18))
    if state.height ~= height then
      state.height = height
      pcall(vim.api.nvim_win_set_config, win, { height = height })
    end
    -- 只在 insert 模式下把光标放回输入行行尾（用户正在打字）；normal 模式别抢光标，
    -- 否则他想在列表里停一下也做不到。
    local mode = vim.api.nvim_get_mode().mode
    if mode:sub(1, 1) == "i" or mode == "R" then
      pcall(vim.api.nvim_win_set_cursor, win, { INPUT_ROW, #state.query })
    end
    state.drawing = false
  end

  local function close()
    if state.closed then
      return
    end
    state.closed = true
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end

  local function current()
    return filtered[state.cursor]
  end

  local function confirm()
    local ext = current()
    if not ext then
      return
    end
    if ext.installed then
      list.on_pick(ext)
      return
    end
    require("zedext").install_with_progress(ext.id, function(ok)
      if ok and not state.closed then
        ext.installed = true
        apply_filter()
        draw()
      end
    end)
  end

  local function move(delta)
    if #filtered == 0 then
      return
    end
    state.cursor = (state.cursor - 1 + delta) % #filtered + 1
    draw()
  end

  local function switch_tab(index)
    state.tab = index
    state.cursor = 1
    apply_filter()
    draw()
  end

  local function next_tab()
    switch_tab(state.tab % #TABS + 1)
  end

  local function cycle_filter()
    local index = 1
    for i, name in ipairs(FILTERS) do
      if name == state.filter then
        index = i
      end
    end
    state.filter = FILTERS[index % #FILTERS + 1]
    state.cursor = 1
    apply_filter()
    draw()
  end

  local function set_query(text)
    state.query = text or ""
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_line_count(buf) >= INPUT_ROW then
      vim.api.nvim_buf_set_lines(buf, INPUT_ROW - 1, INPUT_ROW, false, { state.query })
    end
    apply_filter()
    draw()
  end

  local function read_query()
    if state.closed or state.drawing or not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if not alive() then
      return
    end
    if vim.api.nvim_buf_line_count(buf) < HEADER then
      -- 结构坏了：重建而不是把某一行当查询读
      draw()
      return
    end
    -- 光标不在输入行（用户在列表里）时 buffer 内容不是查询，别把列表行读成过滤词
    if vim.api.nvim_win_get_cursor(win)[1] ~= INPUT_ROW then
      return
    end
    local line = vim.api.nvim_buf_get_lines(buf, INPUT_ROW - 1, INPUT_ROW, false)[1] or ""
    if line == state.query then
      return
    end
    state.query = line
    apply_filter()
    draw()
  end

  local width = math.max(30, math.min(76, vim.o.columns - 4))
  local height = 12
  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "rounded",
    title = gettext.t(" ZedExt 安装 "),
    title_pos = "center",
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "", "", "" })

  local function map(mode, lhs, rhs, extra)
    local opts =
      vim.tbl_extend("force", { buffer = buf, nowait = true, silent = true }, extra or {})
    vim.keymap.set(mode, lhs, rhs, opts)
  end

  map({ "i", "n" }, "<Tab>", next_tab)
  map("n", "1", function()
    switch_tab(1)
  end)
  map("n", "2", function()
    switch_tab(2)
  end)
  map("n", "3", function()
    switch_tab(3)
  end)
  map({ "i", "n" }, "<C-e>", cycle_filter)
  map({ "i", "n" }, "<CR>", confirm)
  map({ "i", "n" }, "<C-c>", close)
  map("n", "<Esc>", close)
  map("n", "q", close)
  -- <BS>：不能用 expr——expr 返回的键码在 insert 里不会被当命令解释，而是当文本插进
  -- buffer（0x80 变成 U+0080，屏幕上只剩 "kb"）。改成普通映射 + feedkeys："i" 把键插到
  -- typeahead 头部立即执行（否则连按退格时行状态还没更新，第二个退格会落到行首把行
  -- join 掉），"n" 不重映射。行首 / 不在输入行时直接吞。
  map("i", "<BS>", function()
    if not alive() then
      return
    end
    local pos = vim.api.nvim_win_get_cursor(win)
    if pos[1] ~= INPUT_ROW or pos[2] == 0 then
      return
    end
    vim.api.nvim_feedkeys(BS_KEY, "in", false)
  end)
  for _, key in ipairs({ "<C-n>", "<Down>" }) do
    map({ "i", "n" }, key, function()
      move(1)
    end)
  end
  for _, key in ipairs({ "<C-p>", "<Up>" }) do
    map({ "i", "n" }, key, function()
      move(-1)
    end)
  end

  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    group = vim.api.nvim_create_augroup("zedext_install_window", {}),
    buffer = buf,
    callback = read_query,
  })

  apply_filter()
  draw()
  -- draw 时还是 normal 模式，不会替 user 抢光标；这里显式落到输入行再进 insert，
  -- 否则 startinsert 从第 1 行（页签行）开始，打字会追加到页签行上。
  pcall(vim.api.nvim_win_set_cursor, win, { INPUT_ROW, 0 })
  pcall(vim.cmd, "startinsert")

  return {
    win = win,
    buf = buf,
    state = state,
    set_query = set_query,
    read_query = read_query,
    switch_tab = switch_tab,
    next_tab = next_tab,
    cycle_filter = cycle_filter,
    move = move,
    confirm = confirm,
    close = close,
    current = current,
    items = function()
      return filtered
    end,
    count = function()
      return #filtered
    end,
    labels = function()
      local out = {}
      for i, ext in ipairs(filtered) do
        out[i] = (row_text(ext))
      end
      return out
    end,
    is_open = function()
      return alive()
    end,
  }
end

return M
