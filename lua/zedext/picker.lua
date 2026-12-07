--- :ZedExt 的选择器：有 telescope.nvim / fzf-lua / snacks.nvim 就用，都没有就用内置浮窗。
---
--- 为什么要这一层：`vim.ui.select` 的默认实现是命令行提示 + 数字输入，没有窗口、不能筛选，
--- 条目一多就没法用。这里给出统一入口 `M.select(items, opts, on_choice)`，后端按可用性挑，
--- 且任何后端出错都回退到内置浮窗（所以「没装插件」永远不会炸）。
local M = {}

--- 自动模式下的优先级。
M.order = { "telescope", "fzf-lua", "snacks", "builtin" }

--- 允许在 setup({ picker = ... }) 里强制指定的值。
M.valid = {
  telescope = true,
  ["fzf-lua"] = true,
  snacks = true,
  builtin = true,
  ui_select = true,
}

local function has(mod)
  local ok, loaded = pcall(require, mod)
  return ok and loaded ~= nil
end

local probes = {
  telescope = function()
    return has("telescope.pickers") and has("telescope.finders")
  end,
  ["fzf-lua"] = function()
    return has("fzf-lua")
  end,
  snacks = function()
    -- require("snacks") 是懒加载入口，.picker 才真正拉 picker 模块，失败也要吞掉
    local ok, picker = pcall(function()
      return require("snacks").picker
    end)
    return ok and type(picker) == "table" and type(picker.pick) == "function"
  end,
  builtin = function()
    return vim.api.nvim_open_win ~= nil
  end,
  ui_select = function()
    return true
  end,
}

--- 某个后端现在能不能用。
function M.available(backend)
  local probe = probes[backend]
  return probe ~= nil and probe() == true
end

--- 决定这次用哪个后端：forced 合法就用 forced（不检查可用性，交给调用处回退），
--- 否则按 M.order 取第一个可用的。
function M.resolve(forced)
  if forced ~= nil then
    if type(forced) == "string" and M.valid[forced] then
      return forced
    end
    vim.notify(
      ("zedext: 未知的 picker 配置 %s，按自动选择处理"):format(vim.inspect(forced)),
      vim.log.levels.WARN
    )
  end
  for _, backend in ipairs(M.order) do
    if probes[backend]() then
      return backend
    end
  end
  return "ui_select"
end

---------------------------------------------------------------- 后端实现

local function ui_select(items, opts, on_choice)
  vim.ui.select(items, {
    prompt = opts.prompt,
    format_item = opts.format_item,
  }, on_choice)
end

local function telescope_select(items, opts, on_choice)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local format_item = opts.format_item or tostring

  local entries = {}
  for i, item in ipairs(items) do
    entries[i] = { value = item, display = format_item(item) }
  end

  pickers
    .new({}, {
      prompt_title = opts.prompt or "选择",
      -- 空查询时也要保持传入时的顺序（telescope 默认 descending 会倒过来）
      sorting_strategy = "ascending",
      finder = finders.new_table({
        results = entries,
        entry_maker = function(entry)
          return { value = entry.value, display = entry.display, ordinal = entry.display }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr)
        actions.select_default:replace(function()
          local selection = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          on_choice(selection and selection.value or nil)
        end)
        return true
      end,
    })
    :find()
end

local function fzf_lua_select(items, opts, on_choice)
  local fzf = require("fzf-lua")
  local format_item = opts.format_item or tostring
  local labels = {}
  local by_label = {}
  for i, item in ipairs(items) do
    local label = format_item(item)
    labels[i] = label
    by_label[label] = item
  end
  fzf.fzf_exec(labels, {
    prompt = (opts.prompt or "选择") .. "> ",
    actions = {
      ["default"] = function(selected)
        local pick = selected and selected[1]
        on_choice(pick ~= nil and by_label[pick] or nil)
      end,
    },
  })
end

local function snacks_select(items, opts, on_choice)
  -- snacks 自带 vim.ui.select 的替代实现：处理了标题、高度、Esc 取消回调 nil
  require("snacks").picker.select(items, opts, on_choice)
end

--- 内置浮窗：零依赖。第 1 行是输入框（直接在上面打字过滤），下面列出匹配项。
--- 返回一个句柄（测试里直接用它驱动过滤/选中/取消，不必 feedkeys）。
function M.builtin(items, opts, on_choice)
  local format_item = opts.format_item or tostring
  local labels = {}
  for i, item in ipairs(items) do
    labels[i] = format_item(item)
  end

  local state = { query = "", cursor = 1, closed = false }
  local filtered = {}

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = true
  -- 第 1 行是输入框，打字不该弹补全（#71：同一个 bug 的另一个入口）。
  require("zedext.completion").silence(buf)

  local height = math.max(3, math.min(#items + 2, 12))
  local width = math.max(30, math.min(76, vim.o.columns - 4))
  local prompt = opts.prompt or "选择"
  -- 窗口里第 1 行是输入框，下面最多 height-1 条
  local list_rows = height - 1
  local view_top = 1 -- filtered 里的第一条可见索引
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "rounded",
    title = " " .. prompt .. " ",
    title_pos = "center",
  })

  local function apply_filter()
    filtered = {}
    local query = state.query:lower()
    for i, label in ipairs(labels) do
      if query == "" or label:lower():find(query, 1, true) ~= nil then
        filtered[#filtered + 1] = { item = items[i], label = label }
      end
    end
    if state.cursor > #filtered then
      state.cursor = 1
    end
    view_top = 1
  end

  local function draw()
    local total = #filtered
    local lines = {}
    if total == 0 then
      lines[1] = "  （无匹配）"
    else
      -- 跟随当前项滚动，条目多于可见行时标题里标出进度
      if state.cursor < view_top then
        view_top = state.cursor
      elseif state.cursor > view_top + list_rows - 1 then
        view_top = state.cursor - list_rows + 1
      end
      local last = math.min(view_top + list_rows - 1, total)
      for i = view_top, last do
        lines[#lines + 1] = (i == state.cursor and "❯ " or "  ") .. filtered[i].label
      end
    end
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.api.nvim_buf_set_lines(buf, 1, -1, false, lines)
    if not state.closed then
      vim.api.nvim_win_set_cursor(win, { 1, #state.query })
      local title = total > list_rows and (" %s （%d/%d） "):format(prompt, state.cursor, total)
        or (" " .. prompt .. " ")
      vim.api.nvim_win_set_config(win, { title = title })
    end
  end

  local function finish(choice)
    if state.closed then
      return
    end
    state.closed = true
    -- 关窗前先退出插入模式，否则回到原窗口还停在 -- INSERT --
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    on_choice(choice)
  end

  local function current()
    local entry = filtered[state.cursor]
    return entry and entry.item or nil
  end

  local function confirm()
    finish(current())
  end

  local function cancel()
    finish(nil)
  end

  local function move(delta)
    if #filtered == 0 then
      return
    end
    state.cursor = ((state.cursor - 1 + delta) % #filtered) + 1
    draw()
  end

  local function set_query(text)
    state.query = text or ""
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { state.query })
    end
    apply_filter()
    draw()
  end

  local function read_query()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
    if line ~= state.query then
      state.query = line
      apply_filter()
      draw()
    end
  end

  local map = function(mode, lhs, rhs)
    vim.keymap.set(mode, lhs, rhs, { buffer = buf, nowait = true, silent = true })
  end
  map({ "i", "n" }, "<CR>", confirm)
  map({ "i", "n" }, "<Esc>", cancel)
  map({ "i", "n" }, "<C-c>", cancel)
  -- 万一切到普通模式（<C-\><C-n>、<C-o>）也能用 q 退出
  map("n", "q", cancel)
  map({ "i", "n" }, "<C-n>", function()
    move(1)
  end)
  map({ "i", "n" }, "<C-p>", function()
    move(-1)
  end)
  map({ "i", "n" }, "<Down>", function()
    move(1)
  end)
  map({ "i", "n" }, "<Up>", function()
    move(-1)
  end)
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = buf,
    callback = read_query,
  })

  apply_filter()
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "" })
  draw()
  -- headless 下也能跑，失败无非是没进插入模式，不影响选择
  pcall(vim.cmd, "startinsert")

  return {
    win = win,
    buf = buf,
    set_query = set_query,
    read_query = read_query,
    move = move,
    confirm = confirm,
    cancel = cancel,
    current = current,
    count = function()
      return #filtered
    end,
    labels = function()
      local out = {}
      for i, entry in ipairs(filtered) do
        out[i] = entry.label
      end
      return out
    end,
    is_open = function()
      return not state.closed and vim.api.nvim_win_is_valid(win)
    end,
  }
end

local handlers = {
  telescope = telescope_select,
  ["fzf-lua"] = fzf_lua_select,
  snacks = snacks_select,
  builtin = M.builtin,
  ui_select = ui_select,
}

--- 统一入口。opts: { prompt, format_item }。返回 (实际用的后端, 句柄或 nil)。
--- 指定的后端报错（没装插件、API 变了）就 warn 一次并回退内置浮窗。
function M.select(items, opts, on_choice)
  opts = opts or {}
  local config = require("zedext.config").ensure()
  local backend = M.resolve(config.picker)
  local handler = handlers[backend] or ui_select
  local ok, result = pcall(handler, items, opts, on_choice)
  if ok then
    return backend, result
  end
  vim.notify(
    ("zedext: picker %s 不可用（%s），回退内置浮窗"):format(backend, tostring(result)),
    vim.log.levels.WARN
  )
  local handle = M.builtin(items, opts, on_choice)
  return "builtin", handle
end

return M
