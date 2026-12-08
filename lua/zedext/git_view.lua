--- 只读的 git 查看：hunk 导航（`]c` / `[c`）、把改动块的旧版本行以虚拟行展开、整文件 diff 视图。
---
--- 数据全部来自 `zedext.git`（#83 的地基，全插件唯一调 git 的地方）：`hunks()` 给改动区间与类型，
--- `diff_text()` 给 unified diff（旧版本行从 `-` 行取）。这里不自己 spawn git，也不改 buffer
--- 的真实行与 `modifiable`——展开只是 `virt_lines` 虚拟行（Zed 的 inline 展开同款）。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

local GROUP = "zedext_git_hunks"
local GROUP_BUFFER = "zedext_git_hunks_buffer"
local NS = vim.api.nvim_create_namespace("zedext_git_hunk_old")

--- 旧版本行的 hl 组：默认连 `DiffDelete`（`colors=false` 时也有颜色），配色方案可覆盖。
local HL = "ZedextGitHunkOld"

--- 展开状态：bufnr -> { [改动块锚点行] = extmark id }；diff 重算后按锚点行匹配保留。
local expanded = {}

--- 本插件建的 buffer-local 映射：bufnr -> { lhs = "created" | "skipped" }。
local installed = {}

--- 导航键按在「diff 还没算完」的 buffer 上时记下方向，算完（`User ZedextGitUpdate`）再跳。
local pending = {}

local function git()
  return require("zedext.git")
end

local function enabled(options)
  options = options or config.ensure()
  if options.git == false or (type(options.git) == "table" and options.git.enabled == false) then
    return false
  end
  if options.keymaps == false then
    return false
  end
  return true
end

local function ensure_hl()
  vim.api.nvim_set_hl(0, HL, { link = "DiffDelete", default = true })
end

--- diff 文本 → 改动块列表：`{ type, anchor, old, start, count, base_start, base_count }`。
--- 一个 hunk 里被上下文隔开的多段改动各算一块（Zed 的 inline 展开也是按改动块）。
--- `anchor` 是「这一处改动」所在的行（1-based，未按 buffer 行数收边界）：
--- change / add 取改动块在新侧的第一行；delete 型没有新侧行，取 `+c,0` 的 c（至少 1），
--- 与 #83 gutter 把 sign 放的那一行是同一行。
function M.parse(text)
  local blocks = {}
  local block = nil
  local cursor = nil -- 当前 hunk 的新侧行号游标
  local header = nil -- 当前 hunk 的 { start, count, base_start, base_count }
  local function flush()
    if block == nil then
      return
    end
    -- 类型按改动块本身判，不能看 hunk 头：有上下文行时纯删除的 hunk 头也是 +c,n（n > 0）
    if block.new_rows == 0 then
      block.type = "delete"
      -- 新侧没有行，改动发生在 `at` 那一行之前：锚点取它上一行（文件开头删则收到第 1 行），
      -- 与 #83 把 delete sign 放在 math.max(1, hunk.start) 是同一行
      block.anchor = math.max(1, block.at - 1)
    elseif #block.old == 0 then
      block.type = "add"
      block.anchor = block.first
    else
      block.type = "change"
      block.anchor = block.first
    end
    blocks[#blocks + 1] = block
    block = nil
  end
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    local base_start, base_count, new_start, new_count =
      line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    if base_start ~= nil then
      flush()
      header = {
        base_start = tonumber(base_start),
        base_count = tonumber(base_count ~= "" and base_count or "1"),
        start = tonumber(new_start),
        count = tonumber(new_count ~= "" and new_count or "1"),
      }
      cursor = header.start
    elseif cursor ~= nil then
      local sign = line:sub(1, 1)
      if sign == " " then
        flush()
        cursor = cursor + 1
      elseif sign == "-" or sign == "+" then
        if block == nil then
          block = {
            start = header.start,
            count = header.count,
            base_start = header.base_start,
            base_count = header.base_count,
            at = cursor,
            anchor = cursor,
            first = cursor,
            last = cursor - 1,
            old = {},
            new_rows = 0,
          }
        end
        if sign == "-" then
          block.old[#block.old + 1] = line:sub(2)
        else
          block.new_rows = block.new_rows + 1
          block.last = cursor
          cursor = cursor + 1
        end
      elseif sign ~= "\\" then
        -- 走到下一个文件的头（`diff --git` / `index` / `---` / `+++`）就收尾
        flush()
        cursor = nil
        header = nil
      end
    end
  end
  flush()
  return blocks
end

--- 锚点收进 buffer 行数范围：delete 型与 #83 的 sign 落点一致（`math.max(1, min(start, 行数))`）。
local function anchor_of(bufnr, block)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if block.type == "delete" then
    return math.max(1, math.min(block.anchor, line_count))
  end
  return block.first
end

--- 光标行落在哪一块改动上（delete 型认锚点行），不在任何改动上返回 nil。
local function block_at(bufnr, blocks, lnum)
  for _, block in ipairs(blocks) do
    if block.type == "delete" then
      if lnum == anchor_of(bufnr, block) then
        return block
      end
    elseif lnum >= block.first and lnum <= block.last then
      return block
    end
  end
  return nil
end

--- 升序的改动锚点行（`]c` / `[c` 的落点）；delete 型用与 sign 相同的锚点行。
local function anchors(bufnr)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local seen = {}
  local list = {}
  for _, hunk in ipairs(git().hunks(bufnr) or {}) do
    if type(hunk.start) == "number" then
      local anchor
      if hunk.type == "delete" then
        anchor = math.max(1, math.min(hunk.start, line_count))
      else
        anchor = hunk.start
      end
      if anchor >= 1 and anchor <= line_count and not seen[anchor] then
        seen[anchor] = true
        list[#list + 1] = anchor
      end
    end
  end
  table.sort(list)
  return list
end

--- 纯函数：`]c` / `[c` 该落到哪一行。`direction` 1 = 下一处，-1 = 上一处。
--- 光标已在某处改动中间时 `]c` 去下一处（不回本处开头）；到头返回 nil（不循环）。
function M.target(list, lnum, direction)
  if direction > 0 then
    for _, line in ipairs(list) do
      if line > lnum then
        return line
      end
    end
    return nil
  end
  for i = #list, 1, -1 do
    if list[i] < lnum then
      return list[i]
    end
  end
  return nil
end

--- 跳到下一处 / 上一处改动。还没算过 diff 就先让 git 算，算完再跳（不弹提示）。
function M.jump(direction)
  local bufnr = vim.api.nvim_get_current_buf()
  local list = anchors(bufnr)
  if #list == 0 then
    if git().hunks(bufnr) == nil then
      pending[bufnr] = direction
      pcall(git().refresh, bufnr)
    end
    return
  end
  local target = M.target(list, vim.api.nvim_win_get_cursor(0)[1], direction)
  if target ~= nil then
    vim.api.nvim_win_set_cursor(0, { target, 0 })
  end
end

--- 旧行挂在哪一行、挂上方还是下方。
--- change / add：挂改动块第一行的上方（`above = true`）。
--- delete：锚点行还有下一行就挂在下一行上方（视觉上紧贴锚点行下方，等于放回被删内容的位置）；
--- 锚点行已经是最后一行（含整文件被删空只剩一个空行）就挂在锚点行下方。
local function placement(bufnr, block)
  if block.type ~= "delete" then
    return block.anchor, true
  end
  local anchor = anchor_of(bufnr, block)
  if anchor < vim.api.nvim_buf_line_count(bufnr) then
    return anchor + 1, true
  end
  return anchor, false
end

local function render(bufnr, block)
  ensure_hl()
  local line, above = placement(bufnr, block)
  local row = math.min(math.max(line - 1, 0), math.max(vim.api.nvim_buf_line_count(bufnr) - 1, 0))
  local virt_lines = {}
  for _, text in ipairs(block.old) do
    virt_lines[#virt_lines + 1] = { { "- " .. text, HL } }
  end
  return vim.api.nvim_buf_set_extmark(bufnr, NS, row, 0, {
    virt_lines = virt_lines,
    virt_lines_above = above,
  })
end

--- 展开 / 收起光标所在改动块的旧版本行。没有旧行（纯新增）或光标不在改动上时静默不动。
function M.toggle(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local text = git().diff_text(bufnr)
  if type(text) ~= "string" or text == "" then
    vim.notify(
      "zedext: "
        .. gettext.t(
          "这个 buffer 没有与 HEAD 的差异（`]c` 跳到改动，`:ZedExt git diff` 看整文件）"
        ),
      vim.log.levels.INFO
    )
    return false
  end
  local block = block_at(bufnr, M.parse(text), vim.api.nvim_win_get_cursor(0)[1])
  if block == nil or #block.old == 0 then
    return false
  end
  local state = expanded[bufnr] or {}
  expanded[bufnr] = state
  if state[block.anchor] ~= nil then
    pcall(vim.api.nvim_buf_del_extmark, bufnr, NS, state[block.anchor])
    state[block.anchor] = nil
    return true
  end
  state[block.anchor] = render(bufnr, block)
  return true
end

--- buffer 改了之后按锚点行匹配重建：还在的继续展开（旧行内容跟着 diff 变），没了的收起。
function M.refresh_expanded(bufnr)
  local state = expanded[bufnr]
  if state == nil or next(state) == nil then
    return
  end
  local by_anchor = {}
  for _, block in ipairs(M.parse(git().diff_text(bufnr) or "")) do
    if #block.old > 0 then
      by_anchor[block.anchor] = block
    end
  end
  for anchor, id in pairs(state) do
    pcall(vim.api.nvim_buf_del_extmark, bufnr, NS, id)
    local block = by_anchor[anchor]
    if block ~= nil then
      state[anchor] = render(bufnr, block)
    else
      state[anchor] = nil
    end
  end
end

--- 这个 buffer 当前展开着哪几处（锚点行列表）；测试与排障用。
function M.expanded(bufnr)
  local state = expanded[bufnr] or {}
  local lines = vim.tbl_keys(state)
  table.sort(lines)
  return lines
end

--- 清掉一个 buffer 的映射、展开状态与待跳方向（wipe 时调用）。
local function forget(bufnr)
  expanded[bufnr] = nil
  installed[bufnr] = nil
  pending[bufnr] = nil
end

--- 在目标 buffer 的上下文里查映射（buffer-local 优先，其次全局）。
local function mapped(bufnr, lhs)
  local found = {}
  vim.api.nvim_buf_call(bufnr, function()
    found = vim.fn.maparg(lhs, "n", false, true)
  end)
  return type(found) == "table" and next(found) ~= nil
end

--- `keymaps.hunks`：`true` / 表（`next_hunk` / `prev_hunk` 覆盖键位，false 不绑）/ false 整组关。
local function lhs_for(name, default)
  local options = config.ensure()
  if options.keymaps == false then
    return nil
  end
  -- 注意别写成 `a and b or nil`：`hunks = false` 会被折叠成 nil，等于没关掉
  local spec
  if type(options.keymaps) == "table" then
    spec = options.keymaps.hunks
  end
  if spec == false then
    return nil
  end
  local value
  if type(spec) == "table" then
    value = spec[name]
  end
  if value == false then
    return nil
  end
  if type(value) == "string" and value ~= "" then
    return value
  end
  return default
end

--- 给仓库里的 buffer 建 `]c` / `[c`；非 git buffer 不调这个函数（调用方先问 `repo_root`）。
function M.attach(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not enabled() then
    return
  end
  if git().repo_root(bufnr) == nil then
    return
  end
  local created = installed[bufnr] or {}
  installed[bufnr] = created
  vim.api.nvim_buf_call(bufnr, function()
    for _, spec in ipairs({
      {
        name = "next_hunk",
        lhs = "]c",
        direction = 1,
        desc = gettext.t("zedext: 下一处 git 改动"),
      },
      {
        name = "prev_hunk",
        lhs = "[c",
        direction = -1,
        desc = gettext.t("zedext: 上一处 git 改动"),
      },
    }) do
      local lhs = lhs_for(spec.name, spec.lhs)
      if lhs ~= nil and created[lhs] == nil then
        if mapped(bufnr, lhs) then
          created[lhs] = "skipped"
        else
          vim.keymap.set("n", lhs, function()
            M.jump(spec.direction)
          end, { buffer = bufnr, desc = spec.desc, silent = true })
          created[lhs] = "created"
        end
      end
    end
  end)
  vim.api.nvim_create_autocmd("TextChanged", {
    group = GROUP_BUFFER,
    buffer = bufnr,
    desc = gettext.t("zedext: 改动后保持展开的旧版本行"),
    callback = function()
      M.refresh_expanded(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = GROUP_BUFFER,
    buffer = bufnr,
    once = true,
    callback = function()
      forget(bufnr)
    end,
  })
end

--- `:ZedExt git diff [path]`：当前 buffer（或 path）与 HEAD 的 diff，只读 nofile buffer。
function M.diff_view(path)
  local bufnr = vim.api.nvim_get_current_buf()
  if path ~= nil and path ~= "" then
    local full = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
    if vim.fn.filereadable(full) == 0 then
      vim.notify("zedext: " .. gettext.t("找不到文件 %s", path), vim.log.levels.WARN)
      return nil
    end
    bufnr = vim.fn.bufadd(full)
    vim.fn.bufload(bufnr)
  end
  local text = git().diff_text(bufnr)
  if type(text) ~= "string" or text == "" then
    vim.notify(
      "zedext: "
        .. gettext.t(
          "这个文件没有与 HEAD 的差异（未跟踪的新文件不在 diff 里，`git add` 之后再看）"
        ),
      vim.log.levels.INFO
    )
    return nil
  end
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    table.remove(lines)
  end
  local out = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(out, 0, -1, false, lines)
  vim.bo[out].buftype = "nofile"
  vim.bo[out].bufhidden = "wipe"
  vim.bo[out].modifiable = false
  vim.bo[out].filetype = "diff"
  vim.api.nvim_win_set_buf(0, out)
  return out
end

--- `:ZedExt git <子命令> [path]`：这一版只做只读查看，别的 git 操作不做。
function M.command(rest)
  local sub, path = (rest or ""):match("^(%S*)%s*(.-)%s*$")
  if sub == "diff" then
    M.diff_view(path ~= "" and path or nil)
    return
  end
  vim.notify(
    "zedext: "
      .. gettext.t(
        "只支持 `:ZedExt git diff [path]`（这一版只做只读查看，不改暂存区、不提交）"
      ),
    vim.log.levels.WARN
  )
end

--- 装 autocmd 并补扫已加载 buffer；重复 setup 幂等。
function M.setup(options)
  options = options or config.ensure()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  pcall(vim.api.nvim_del_augroup_by_name, GROUP_BUFFER)
  for bufnr, created in pairs(installed) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      for lhs, state in pairs(created) do
        if state == "created" then
          pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
        end
      end
    end
  end
  for bufnr in pairs(expanded) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      pcall(vim.api.nvim_buf_clear_namespace, bufnr, NS, 0, -1)
    end
  end
  installed = {}
  expanded = {}
  pending = {}
  if not enabled(options) then
    return
  end
  vim.api.nvim_create_augroup(GROUP_BUFFER, { clear = true })
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = group,
    desc = gettext.t("zedext: 仓库里的文件补 ]c / [c"),
    callback = function(args)
      M.attach(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "ZedextGitUpdate",
    desc = gettext.t("zedext: diff 算完后补上第一次 ]c / [c"),
    callback = function(args)
      local direction = pending[args.buf]
      if direction == nil or not vim.api.nvim_buf_is_valid(args.buf) then
        return
      end
      pending[args.buf] = nil
      if vim.api.nvim_get_current_buf() == args.buf then
        vim.schedule(function()
          if vim.api.nvim_get_current_buf() == args.buf then
            M.jump(direction)
          end
        end)
      end
    end,
  })
  -- setup 可能晚于文件打开（lazy.nvim 的 config 时机），补扫已加载 buffer。
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      M.attach(bufnr)
    end
  end
end

return M
