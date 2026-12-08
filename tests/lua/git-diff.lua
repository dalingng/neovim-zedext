-- #84：git 只读查看——`]c` / `[c` 跳改动、`<leader>zp` 展开旧版本行、`:ZedExt git diff` 视图。
-- 数据层是 #83 的 `zedext.git`：这里建真临时 git 仓库、真改文件、真读 diff，不 stub 数据层，
-- 断言的是真 hunk 行号、真旧行文本、与真 `git diff` 输出逐行相等。
-- 跑法：nvim --headless -u NONE -l tests/lua/git-diff.lua
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)
-- 断言按中文文案写：钉住语言，别让 CI 的 LANG（常常是 C / 没设）把界面变成英文。
-- 两种语言的覆盖在 tests/lua/gettext.lua，这里只验内容。
vim.env.LANGUAGE = "zh_CN"

local failures = {}
local function check(name, cond, detail)
  if cond then
    print("ok - " .. name)
  else
    local line = name .. (detail and (": " .. detail) or "")
    failures[#failures + 1] = line
    print("not ok - " .. line)
  end
end

local ok_git, git = pcall(require, "zedext.git")
check("依赖 #83 的 zedext.git 已合入", ok_git, tostring(git))
if not ok_git then
  print("FAILED: 1 项")
  print("  - 依赖 #83 的 zedext.git 已合入")
  os.exit(1)
end

local tmp = vim.fs.dirname(vim.fn.tempname())
local repo = vim.fs.joinpath(tmp, "zedext-git-diff")
vim.fn.delete(repo, "rf")
vim.fn.mkdir(repo, "p")

local function system(args)
  return vim.fn.system(args)
end
local function git_run(...)
  local args = { "git", "-C", repo }
  for _, value in ipairs({ ... }) do
    args[#args + 1] = value
  end
  return system(args)
end

git_run("init", "-q")
git_run("config", "user.email", "zedext@example.com")
git_run("config", "user.name", "zedext")
git_run("config", "commit.gpgsign", "false")

local file = vim.fs.joinpath(repo, "app.lua")
local base = {}
for i = 1, 30 do
  base[i] = ("line %d"):format(i)
end
vim.fn.writefile(base, file)
git_run("add", ".")
git_run("commit", "-qm", "base")

-- 改第 3 行与第 15 行（保存进工作区）：两处 change hunk，起始行 3 / 15。
local changed = vim.deepcopy(base)
changed[3] = "changed 3"
changed[15] = "changed 15"
vim.fn.writefile(changed, file)

local zedext = require("zedext")
local git_view = require("zedext.git_view")

local function setup(opts)
  zedext.setup(vim.tbl_extend("force", {
    bin = vim.fs.joinpath(root, "tests", "lua", "fake-zedext"),
    lsp_autostart = false,
    native = false,
    auto_enable = false,
    colors = false,
    completion = false,
  }, opts or {}))
end

setup()

local notifies = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  notifies[#notifies + 1] = { msg = msg, level = level }
end

local function notify_text()
  local out = {}
  for i, item in ipairs(notifies) do
    out[i] = ("[%d] %s"):format(item.level or 0, item.msg)
  end
  return table.concat(out, " | ")
end

local function buffer_map(bufnr, lhs)
  for _, spec in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if spec.lhs == lhs then
      return spec
    end
  end
  return nil
end

local function open(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end

--- 等数据层把 diff 算出来（异步刷新），最多 3 秒。
local function wait_hunks(bufnr)
  return vim.wait(3000, function()
    local list = git.hunks(bufnr)
    return list ~= nil and #list > 0
  end, 20)
end

local function virt_marks(bufnr)
  local ns = vim.api.nvim_get_namespaces()["zedext_git_hunk_old"]
  if ns == nil then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

local function virt_text(mark)
  local lines = mark[4] and mark[4].virt_lines or {}
  local out = {}
  for i, line in ipairs(lines) do
    local chunks = {}
    for _, chunk in ipairs(line) do
      chunks[#chunks + 1] = chunk[1]
    end
    out[i] = table.concat(chunks)
  end
  return out
end

local function press(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "x", false)
end

-- ① ]c / [c：光标 1 → 3 → 15；反向 15 → 3；中间 10 → 15 / 3
local buf = open(file)
check("打开仓库里的文件后算出了改动", wait_hunks(buf), vim.inspect(git.hunks(buf)))
check(
  "仓库里的 buffer 建了 ]c / [c",
  buffer_map(buf, "]c") ~= nil and buffer_map(buf, "[c") ~= nil,
  vim.inspect(vim.tbl_map(function(spec)
    return spec.lhs
  end, vim.api.nvim_buf_get_keymap(buf, "n")))
)

vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd("normal ]c")
check(
  "光标 1 行按 ]c 到第 3 行",
  vim.api.nvim_win_get_cursor(0)[1] == 3,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
vim.cmd("normal ]c")
check(
  "再按 ]c 到第 15 行",
  vim.api.nvim_win_get_cursor(0)[1] == 15,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
vim.cmd("normal ]c")
check(
  "最后一个 hunk 上再 ]c：光标不动、不报错",
  vim.api.nvim_win_get_cursor(0)[1] == 15 and #notifies == 0,
  tostring(vim.api.nvim_win_get_cursor(0)[1]) .. " / " .. notify_text()
)
vim.cmd("normal [c")
check(
  "15 行按 [c 回第 3 行",
  vim.api.nvim_win_get_cursor(0)[1] == 3,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
vim.cmd("normal [c")
check(
  "第 3 行再按 [c：到头不动",
  vim.api.nvim_win_get_cursor(0)[1] == 3,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
vim.api.nvim_win_set_cursor(0, { 10, 0 })
vim.cmd("normal ]c")
check(
  "10 行按 ]c 到第 15 行",
  vim.api.nvim_win_get_cursor(0)[1] == 15,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
vim.api.nvim_win_set_cursor(0, { 10, 0 })
vim.cmd("normal [c")
check(
  "10 行按 [c 到第 3 行",
  vim.api.nvim_win_get_cursor(0)[1] == 3,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)

-- ② <leader>zp：第 3 行上方插一条 virt_line，文本是旧版第 3 行；再按一次收起
local wins_before = #vim.api.nvim_list_wins()
local lines_before = vim.api.nvim_buf_get_lines(0, 0, -1, false)
local leader_zp = vim.fn.maparg("<leader>zp", "n", false, true)
check(
  "<leader>zp 是默认键位且带中文 desc",
  type(leader_zp) == "table" and (leader_zp.desc or ""):find("旧版本行") ~= nil,
  vim.inspect(leader_zp)
)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
press("<leader>zp")
local marks = virt_marks(buf)
check("展开后有且只有一条 virt_line 挂件", #marks == 1, vim.inspect(marks))
check(
  "virt_line 挂在第 3 行（0 基第 2 行）上方",
  marks[1] ~= nil and marks[1][2] == 2 and marks[1][4].virt_lines_above == true,
  vim.inspect(marks[1] and { marks[1][2], marks[1][4].virt_lines_above })
)
check(
  "virt_line 文本是旧版第 3 行原文（前缀 - ）",
  marks[1] ~= nil and vim.deep_equal(virt_text(marks[1]), { "- line 3" }),
  vim.inspect(marks[1] and virt_text(marks[1]))
)
check(
  "不碰 buffer 真实行、不动 modifiable",
  vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), lines_before)
    and vim.bo[buf].modifiable == true,
  vim.inspect(vim.bo[buf].modifiable)
)
check(
  "展开时不新增窗口",
  #vim.api.nvim_list_wins() == wins_before,
  vim.inspect({ before = wins_before, now = #vim.api.nvim_list_wins() })
)
press("<leader>zp")
check("再按一次收起：extmark 消失", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))
check(
  "收起后窗口数不变、没有多余提示",
  #vim.api.nvim_list_wins() == wins_before and #notifies == 0,
  notify_text()
)

-- ③ 纯新增 hunk：没有旧行 → 静默不动（不报错、不插虚拟行）
vim.fn.writefile({ "brand new line" }, file, "a")
buf = open(file)
wait_hunks(buf)
vim.api.nvim_win_set_cursor(0, { 31, 0 })
local added = git_view.toggle()
check("纯新增 hunk 上 toggle 返回 false", added == false, tostring(added))
check("纯新增 hunk 上不插 virt_line", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))
check("纯新增 hunk 上不报错也不提示", #notifies == 0, notify_text())

-- ④ 展开状态跨改动保持：改了内容后按 hunk 起始行匹配继续展开，旧行文本跟着 HEAD 走
vim.cmd("edit! " .. vim.fn.fnameescape(file))
buf = vim.api.nvim_get_current_buf()
wait_hunks(buf)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
press("<leader>zp")
local before_change = virt_text(virt_marks(buf)[1] or { [4] = { virt_lines = {} } })
check(
  "改动前展开的是旧版第 3 行",
  vim.deep_equal(before_change, { "- line 3" }),
  vim.inspect(before_change)
)
vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "changed 3 again" })
vim.cmd("doautocmd TextChanged")
marks = virt_marks(buf)
check(
  "改内容后仍然展开（按 hunk 起始行匹配）",
  #marks == 1 and marks[1][2] == 2,
  vim.inspect(marks)
)
check(
  "重算后 virt_line 仍是 HEAD 侧旧行",
  #marks == 1 and vim.deep_equal(virt_text(marks[1]), { "- line 3" }),
  vim.inspect(#marks == 1 and virt_text(marks[1]) or {})
)
vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "changed 3" })
vim.api.nvim_win_set_cursor(0, { 3, 0 })
press("<leader>zp")
check("收起后不留 extmark", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))
check(
  "收起后 buffer 真实行没被动过",
  vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1] == "changed 3",
  vim.inspect(vim.api.nvim_buf_get_lines(buf, 2, 3, false))
)

-- ⑤ :ZedExt git diff：内容与真 `git diff -- <path>` 逐行相等，只读 nofile buffer
vim.cmd("runtime! plugin/zedext.lua")
check(":ZedExt 命令已注册", vim.fn.exists(":ZedExt") == 2)
vim.cmd("ZedExt git diff")
local view_buf = vim.api.nvim_get_current_buf()
local view_lines = vim.api.nvim_buf_get_lines(view_buf, 0, -1, false)
local want = vim.fn.systemlist({ "git", "-C", repo, "diff", "--", "app.lua" })
check(
  "diff 视图内容与真 git diff 逐行相等",
  vim.deep_equal(view_lines, want),
  vim.inspect({ got = #view_lines, want = #want, first_got = view_lines[1], first_want = want[1] })
)
check(
  "diff 视图是只读 nofile diff buffer",
  vim.bo[view_buf].buftype == "nofile"
    and vim.bo[view_buf].modifiable == false
    and vim.bo[view_buf].filetype == "diff",
  vim.inspect({ vim.bo[view_buf].buftype, vim.bo[view_buf].modifiable, vim.bo[view_buf].filetype })
)
local view_text = table.concat(view_lines, "\n")
check(
  "diff 视图内容不缩进不截断（含 @@ 与 - 行）",
  view_text:find("\n@@ ", 1, true) ~= nil and view_text:find("\n-line 3", 1, true) ~= nil,
  vim.inspect(view_lines[1])
)

-- ⑥ 纯删除 hunk：锚点行就是 #83 放 sign 的那一行，旧行挂在锚点行下方
local function prepare_delete(name, removed)
  local path = vim.fs.joinpath(repo, name)
  vim.fn.writefile(base, path)
  git_run("add", "--", name)
  git_run("commit", "-qm", name .. " base")
  local kept = {}
  for index, line in ipairs(base) do
    if not vim.tbl_contains(removed, index) then
      kept[#kept + 1] = line
    end
  end
  vim.fn.writefile(kept, path)
  return path
end

local function delete_hunk(bufnr)
  for _, item in ipairs(git.hunks(bufnr) or {}) do
    if item.type == "delete" then
      return item
    end
  end
  return nil
end

-- (a) 删中间一行（第 6 行）：锚点在第 5 行，旧行挂在第 6 行上方（紧贴锚点行下方）
buf = open(prepare_delete("del-mid.lua", { 6 }))
wait_hunks(buf)
local hunk = delete_hunk(buf)
check(
  "删第 6 行得到 delete hunk：start=5、base_start=6",
  hunk ~= nil and hunk.type == "delete" and hunk.start == 5 and hunk.base_start == 6,
  vim.inspect(hunk)
)
local placed = vim.fn.sign_getplaced(buf, { group = "zedext" })[1]
local signs = placed ~= nil and placed.signs or {}
check(
  "删中间行：#83 的 delete sign 落在第 5 行（锚点行）",
  #signs == 1 and signs[1].lnum == 5,
  vim.inspect(signs)
)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd("normal ]c")
check(
  "删中间行：]c 也认这一行（跳到第 5 行）",
  vim.api.nvim_win_get_cursor(0)[1] == 5,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)
press("<leader>zp")
marks = virt_marks(buf)
check("删中间行：展开后一条 virt_line", #marks == 1, vim.inspect(marks))
check(
  "删中间行：挂第 6 行上方（above=true）",
  marks[1] ~= nil and marks[1][2] == 5 and marks[1][4].virt_lines_above == true,
  vim.inspect(marks[1] and { marks[1][2], marks[1][4].virt_lines_above })
)
check(
  "删中间行：文本是被删的旧行原文",
  marks[1] ~= nil and vim.deep_equal(virt_text(marks[1]), { "- line 6" }),
  vim.inspect(marks[1] and virt_text(marks[1]))
)
press("<leader>zp")
check("删中间行：再按收起", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))

-- (b) 删最后一行：锚点就是最后一行，旧行挂在它下方（above=false）
buf = open(prepare_delete("del-last.lua", { 30 }))
wait_hunks(buf)
hunk = delete_hunk(buf)
check(
  "删最后一行：delete hunk start=29、base_start=30",
  hunk ~= nil and hunk.start == 29 and hunk.base_start == 30,
  vim.inspect(hunk)
)
vim.api.nvim_win_set_cursor(0, { 29, 0 })
press("<leader>zp")
marks = virt_marks(buf)
check(
  "删最后一行：挂最后一行下方（above=false）",
  #marks == 1 and marks[1][2] == 28 and marks[1][4].virt_lines_above == false,
  vim.inspect(marks[1] and { marks[1][2], marks[1][4].virt_lines_above })
)
check(
  "删最后一行：文本是 - line 30",
  #marks == 1 and vim.deep_equal(virt_text(marks[1]), { "- line 30" }),
  vim.inspect(#marks == 1 and virt_text(marks[1]) or {})
)
press("<leader>zp")
check("删最后一行：再按收起", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))

-- (c) 连续删 3 行（10..12）：3 条 virt_line，顺序与原文件一致
buf = open(prepare_delete("del-three.lua", { 10, 11, 12 }))
wait_hunks(buf)
hunk = delete_hunk(buf)
check(
  "连续删 3 行：delete hunk start=9、base_count=3",
  hunk ~= nil and hunk.start == 9 and hunk.base_count == 3,
  vim.inspect(hunk)
)
vim.api.nvim_win_set_cursor(0, { 9, 0 })
press("<leader>zp")
marks = virt_marks(buf)
check(
  "连续删 3 行：3 条 virt_line 且顺序与原文件一致",
  #marks == 1 and vim.deep_equal(virt_text(marks[1]), { "- line 10", "- line 11", "- line 12" }),
  vim.inspect(#marks == 1 and virt_text(marks[1]) or marks)
)
check(
  "连续删 3 行：挂第 10 行上方（above=true）",
  #marks == 1 and marks[1][2] == 9 and marks[1][4].virt_lines_above == true,
  vim.inspect(#marks == 1 and { marks[1][2], marks[1][4].virt_lines_above } or marks)
)
press("<leader>zp")
check("连续删 3 行：再按收起", #virt_marks(buf) == 0, vim.inspect(virt_marks(buf)))

-- ⑦ 非 git buffer：完全不绑 ]c / [c；:ZedExt git diff 只给一句中文提示、不开窗口
vim.cmd("only")
local plain = vim.fs.joinpath(tmp, "not-a-repo.txt")
vim.fn.writefile({ "hello" }, plain)
vim.cmd("edit " .. vim.fn.fnameescape(plain))
local plain_buf = vim.api.nvim_get_current_buf()
check(
  "非 git buffer 没有 ]c 映射",
  vim.fn.maparg("]c", "n") == "",
  vim.inspect(buffer_map(plain_buf, "]c"))
)
check(
  "非 git buffer 没有 [c 映射",
  vim.fn.maparg("[c", "n") == "",
  vim.inspect(buffer_map(plain_buf, "[c"))
)
vim.cmd("normal ]c")
check("非 git buffer 按 ]c 光标不动、不报错", vim.api.nvim_win_get_cursor(0)[1] == 1)
notifies = {}
local wins = #vim.api.nvim_list_wins()
vim.cmd("ZedExt git diff")
check(
  "非 git buffer 的 :ZedExt git diff 只提示一句中文",
  #notifies == 1
    and notifies[1].level == vim.log.levels.INFO
    and notifies[1].msg:find("没有与 HEAD 的差异"),
  notify_text()
)
check(
  "非 git buffer 的 :ZedExt git diff 不开窗口",
  #vim.api.nvim_list_wins() == wins and vim.api.nvim_get_current_buf() == plain_buf,
  vim.inspect({ wins, now = #vim.api.nvim_list_wins() })
)
check(
  "非 git buffer 上 toggle 也只提示、不插虚拟行",
  git_view.toggle() == false and #virt_marks(plain_buf) == 0 and #notifies == 2,
  notify_text()
)

-- ⑧ 键位语义与既有 lsp 组一致：hunks = false 只关 [c/]c，<leader>zp 仍在
open(file)
setup({ keymaps = { hunks = false } })
check(
  "hunks=false 时不建 ]c / [c",
  vim.fn.maparg("]c", "n") == "" and vim.fn.maparg("[c", "n") == ""
)
check(
  "hunks=false 不影响 <leader>zp / <leader>zg",
  vim.fn.maparg("<leader>zp", "n") ~= "" and vim.fn.maparg("<leader>zg", "n") ~= ""
)
setup({ keymaps = false })
check(
  "keymaps=false 时三条都不建",
  vim.fn.maparg("<leader>zp", "n") == ""
    and vim.fn.maparg("<leader>zg", "n") == ""
    and vim.fn.maparg("]c", "n") == ""
)
setup()

-- ⑨ 待跳方向：diff 还没算完时按 ]c，算完（User ZedextGitUpdate）再跳一次
local slow = vim.fs.joinpath(repo, "slow.lua")
vim.fn.writefile(base, slow)
git_run("add", "slow.lua")
git_run("commit", "-qm", "slow base")
local slow_changed = vim.deepcopy(base)
slow_changed[5] = "slow 5"
vim.fn.writefile(slow_changed, slow)
local real_hunks = git.hunks
local real_refresh = git.refresh
local calls = 0
git.hunks = function(target)
  calls = calls + 1
  -- 头两次假装还没算完（nil），之后交回真实现
  if calls <= 2 then
    return nil
  end
  return real_hunks(target)
end
git.refresh = function() end
open(slow)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.cmd("normal ]c")
check("diff 未算完时按 ]c 不报错、光标不动", vim.api.nvim_win_get_cursor(0)[1] == 1)
git.hunks = real_hunks
git.refresh = real_refresh
vim.api.nvim_exec_autocmds("User", { pattern = "ZedextGitUpdate" })
vim.wait(1000, function()
  return vim.api.nvim_win_get_cursor(0)[1] == 5
end, 20)
check(
  "算完后按同一个方向补跳到第 5 行",
  vim.api.nvim_win_get_cursor(0)[1] == 5,
  tostring(vim.api.nvim_win_get_cursor(0)[1])
)

-- ⑩ :ZedExt git 按子命令分流：status 归 #85 的 git_status、diff 归本模块，互不吃掉
local git_status = require("zedext.git_status")
local real_status_open = git_status.open
local real_diff_view = git_view.diff_view
local routed = {}
git_status.open = function()
  routed[#routed + 1] = "status"
end
git_view.diff_view = function(path)
  routed[#routed + 1] = path == nil and "diff" or ("diff:" .. path)
end
local target = vim.fs.joinpath(repo, "app.lua")
notifies = {}
vim.cmd("ZedExt git status")
check(
  ":ZedExt git status 走 git_status.open",
  #routed == 1 and routed[1] == "status" and #notifies == 0,
  vim.inspect(routed) .. " / " .. notify_text()
)
vim.cmd("ZedExt git")
check(
  ":ZedExt git（不带子命令）也走 git_status.open",
  #routed == 2 and routed[2] == "status" and #notifies == 0,
  vim.inspect(routed) .. " / " .. notify_text()
)
vim.cmd("ZedExt git diff")
check(
  ":ZedExt git diff 走 git_view.diff_view（不带路径时 path=nil）",
  #routed == 3 and routed[3] == "diff" and #notifies == 0,
  vim.inspect(routed) .. " / " .. notify_text()
)
vim.cmd("ZedExt git diff " .. target)
check(
  ":ZedExt git diff <path> 把路径原样交给 git_view",
  #routed == 4 and routed[4] == ("diff:" .. target) and #notifies == 0,
  vim.inspect(routed) .. " / " .. notify_text()
)
vim.cmd("ZedExt git push")
check(
  "git 的未知子命令只给一句提示，且两个子命令都列出来",
  #routed == 4
    and #notifies == 1
    and notifies[1].level == vim.log.levels.WARN
    and notifies[1].msg:find("status", 1, true)
    and notifies[1].msg:find("diff", 1, true),
  notify_text()
)
git_status.open = real_status_open
git_view.diff_view = real_diff_view

vim.notify = real_notify
vim.fn.delete(repo, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
