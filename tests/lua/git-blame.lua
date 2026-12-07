-- git 展示层（#85）：光标行行内 blame + `:ZedExt git status` + `git_branch()`。
-- 跑法：nvim --headless -u NONE -l tests/lua/git-blame.lua
--
-- 依赖 #83 的 `lua/zedext/git.lua`（`blame` / `status` / `branch` / `repo_root`）。
-- 那张卡没合入时用下面这个「最小桩」——它仍然真跑 `git` 命令，只少掉缓存与异步刷新；
-- 一旦 `zedext.git` 存在（CI 上 develop 已含 #83），测试自动走真模块。
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)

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

---------------------------------------------------------------- 夹具：真 git 仓库

local scratch = vim.fs.joinpath(root, ".agent", "tmp", "git-blame-fixture")
vim.fn.delete(scratch, "rf")
local repo = vim.fs.joinpath(scratch, "repo")
vim.fn.mkdir(repo, "p")

local function git_run(cwd, argv)
  local cmd = { "git", "-C", cwd }
  vim.list_extend(cmd, argv)
  return vim.system(cmd, { text = true }):wait()
end

local function commit(cwd, message, ago, author)
  local date = os.date("!%Y-%m-%dT%H:%M:%S+00:00", os.time() - ago)
  vim.env.GIT_AUTHOR_DATE = date
  vim.env.GIT_COMMITTER_DATE = date
  local argv = {}
  if author ~= nil then
    vim.list_extend(
      argv,
      { "-c", "user.name=" .. author, "-c", "user.email=" .. author .. "@example.com" }
    )
  end
  vim.list_extend(argv, { "commit", "-q", "-m", message })
  local res = git_run(cwd, argv)
  vim.env.GIT_AUTHOR_DATE = nil
  vim.env.GIT_COMMITTER_DATE = nil
  return res.code == 0
end

git_run(repo, { "init", "-q", "-b", "main" })
git_run(repo, { "config", "user.name", "Alice" })
git_run(repo, { "config", "user.email", "alice@example.com" })
local file = vim.fs.joinpath(repo, "a.lua")
vim.fn.writefile({ "line one", "line two", "line three" }, file)
git_run(repo, { "add", "a.lua" })
check("夹具：首个提交成功（Alice，3 天前）", commit(repo, "first", 3 * 86400))
vim.fn.writefile({ "line one", "line two", "line three by bob" }, file)
git_run(repo, { "add", "a.lua" })
check("夹具：第二个提交成功（Bob，1 天前）", commit(repo, "second", 86400, "Bob"))

---------------------------------------------------------------- git 模块（真模块或最小桩）

local git_ok, git = pcall(require, "zedext.git")
local using_stub = false

if not git_ok then
  using_stub = true
  local function cmd(cwd, argv)
    local res = git_run(cwd, argv)
    if res.code ~= 0 then
      return nil
    end
    return res.stdout
  end

  local function toplevel(path)
    local dir = vim.fs.dirname(path)
    local out = cmd(dir, { "rev-parse", "--show-toplevel" })
    return out and vim.trim(out) or nil
  end

  git = {}
  package.loaded["zedext.git"] = git

  function git.repo_root(bufnr)
    local name = vim.api.nvim_buf_get_name(bufnr or 0)
    if name == "" then
      name = vim.fs.joinpath(vim.fn.getcwd(), "dummy")
    end
    return toplevel(name)
  end

  function git.blame(bufnr)
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == "" then
      return nil
    end
    local top = toplevel(name)
    if top == nil then
      return nil
    end
    local out = cmd(top, { "blame", "--line-porcelain", "--", name:sub(#top + 2) })
    if out == nil then
      return nil
    end
    local result, current = {}, nil
    for line in (out .. "\n"):gmatch("(.-)\n") do
      local sha, _, final = line:match("^(%x+) (%d+) (%d+)")
      if sha ~= nil then
        current = { sha = sha }
        result[tonumber(final)] = current
      elseif current ~= nil then
        local key, value = line:match("^(%w[%w%-]*) (.*)$")
        if key == "author" then
          current.author = value
        elseif key == "author-time" then
          current.time = tonumber(value)
        elseif key == "summary" then
          current.summary = value
        end
      end
    end
    return result
  end

  function git.status(cwd)
    local out = cmd(cwd, { "status", "--porcelain=v1", "-uall" })
    if out == nil then
      return nil
    end
    local entries = {}
    for line in out:gmatch("([^\n]+)") do
      local xy, path = line:sub(1, 2), line:sub(4)
      local mark = "M"
      if xy == "??" then
        mark = "?"
      elseif xy:find("U") or xy == "DD" or xy == "AA" then
        mark = "U"
      elseif xy:find("R") then
        mark = "R"
      elseif xy:find("A") then
        mark = "A"
      elseif xy:find("D") then
        mark = "D"
      end
      entries[#entries + 1] = {
        path = path,
        status = mark,
        staged = xy:sub(1, 1) ~= " " and xy:sub(1, 1) ~= "?",
      }
    end
    return entries
  end

  function git.branch(cwd)
    local out = cmd(cwd, { "rev-parse", "--abbrev-ref", "HEAD" })
    if out == nil then
      return nil
    end
    local name = vim.trim(out)
    if name ~= "HEAD" then
      return name
    end
    local short = cmd(cwd, { "rev-parse", "--short", "HEAD" })
    return short and vim.trim(short) or nil
  end
end

check(
  "git 模块可用（真模块或最小桩）",
  type(git) == "table",
  using_stub and "用桩" or "真模块"
)

---------------------------------------------------------------- 工具

local blame_ns = vim.api.nvim_create_namespace("zedext_git_blame")

local function extmarks(bufnr)
  return vim.api.nvim_buf_get_extmarks(bufnr, blame_ns, 0, -1, { details = true })
end

local function blame_text(bufnr)
  local marks = extmarks(bufnr)
  local first = marks[1]
  if first == nil then
    return nil
  end
  local details = first[4] or {}
  local chunk = (details.virt_text or {})[1] or {}
  return chunk[1], details
end

--- 光标移到 lnum 并走一次 CursorMoved（headless 下事件不会自己进主循环）。
local function move_to(bufnr, lnum)
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
end

local function wait_mark(bufnr)
  return vim.wait(1000, function()
    return #extmarks(bufnr) > 0
  end, 20)
end

local notify_calls = {}
local real_notify = vim.notify
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { message = message, level = level }
end

local blame = require("zedext.git_blame")
local status = require("zedext.git_status")

---------------------------------------------------------------- ① 相对时间与文案

local now = os.time()
check("①a 刚刚", blame.relative_time(now) == "刚刚", blame.relative_time(now))
check(
  "①b 分钟前",
  blame.relative_time(now - 120) == "2 分钟前",
  blame.relative_time(now - 120)
)
check(
  "①c 天前",
  blame.relative_time(now - 3 * 86400) == "3 天前",
  blame.relative_time(now - 3 * 86400)
)
check(
  "①d 文案 = 作者 · 时间",
  blame.text({ author = "Alice", time = now - 3 * 86400 }) == "Alice · 3 天前"
)
check("①e 只有作者时不带分隔符", blame.text({ author = "Alice" }) == "Alice")

---------------------------------------------------------------- ② 行内 blame

vim.cmd("edit " .. vim.fn.fnameescape(file))
local bufnr = vim.api.nvim_get_current_buf()
check(
  "②a 打开的是夹具文件",
  vim.api.nvim_buf_get_name(bufnr) == file,
  vim.api.nvim_buf_get_name(bufnr)
)

blame.setup({ inline_blame = true })
move_to(bufnr, 1)
check("②b 轮询 1s 内出现 extmark", wait_mark(bufnr))
local text, details = blame_text(bufnr)
check(
  "②c 第 1 行文本含作者 Alice 与「前」",
  type(text) == "string" and text:find("Alice") and text:find("前"),
  text
)
check("②d 落在行末（virt_text_pos=eol）", details ~= nil and details.virt_text_pos == "eol")
check("②e extmark 在第 0 行（1-based 第 1 行）", extmarks(bufnr)[1][2] == 0)

move_to(bufnr, 3)
vim.wait(1000, function()
  local current = blame_text(bufnr)
  return type(current) == "string" and current:find("Bob") ~= nil
end, 20)
local text3 = blame_text(bufnr)
check("②g 第 3 行换成 Bob", type(text3) == "string" and text3:find("Bob") ~= nil, text3)
check("②h 只有一条 extmark", #extmarks(bufnr) == 1, tostring(#extmarks(bufnr)))

-- 同一 commit 的连续行（第 1、2 行都是 Alice）不重复调 git：桩没缓存，这里只对真模块断言。
if not using_stub then
  local calls = 0
  local real_blame = git.blame
  git.blame = function(...)
    calls = calls + 1
    return real_blame(...)
  end
  move_to(bufnr, 1)
  move_to(bufnr, 2)
  vim.wait(50)
  git.blame = real_blame
  check(
    "②i 缓存生效：同 commit 内两次移动 ≤ 1 次 git 调用",
    calls <= 1,
    tostring(calls)
  )
end

-- #83 算完缓存会广播 User ZedextGitUpdate：缓存一变 UI 就得跟上（事件不带 buffer 也要画当前 buffer）。
move_to(bufnr, 2)
local real_blame_fn = git.blame
git.blame = function()
  return { [2] = { author = "Carol", time = os.time() - 2 * 3600, summary = "x", sha = "c0ffee" } }
end
vim.api.nvim_exec_autocmds("User", { pattern = "ZedextGitUpdate" })
local refreshed = blame_text(bufnr)
check(
  "②i User ZedextGitUpdate 后立刻重画",
  type(refreshed) == "string" and refreshed:find("Carol") ~= nil,
  refreshed
)
check(
  "②j 重画后的相对时间",
  type(refreshed) == "string" and refreshed:find("2 小时前") ~= nil,
  refreshed
)
git.blame = real_blame_fn

---------------------------------------------------------------- ③ 关闭开关

notify_calls = {}
local calls_when_disabled = 0
local real_blame_for_count = git.blame
git.blame = function(...)
  calls_when_disabled = calls_when_disabled + 1
  return real_blame_for_count(...)
end
blame.setup({ inline_blame = false })
move_to(bufnr, 1)
move_to(bufnr, 3)
vim.wait(400)
check("③a inline_blame=false：零 extmark", #extmarks(bufnr) == 0, tostring(#extmarks(bufnr)))
check(
  "③b inline_blame=false：零 git 调用",
  calls_when_disabled == 0,
  tostring(calls_when_disabled)
)
check(
  "③c inline_blame=false：已卸掉 autocmd",
  #vim.api.nvim_get_autocmds({ group = "zedext_git_blame" }) == 0
)
git.blame = real_blame_for_count

blame.setup(false)
check("③d setup(false) 同样关闭", #extmarks(bufnr) == 0)
blame.setup({ inline_blame = true })

---------------------------------------------------------------- ④ 非 git buffer

notify_calls = {}
local outside_dir = vim.fn.tempname()
vim.fn.mkdir(outside_dir, "p")
local outside = vim.fs.joinpath(outside_dir, "outside.lua")
vim.fn.writefile({ "not in a repo" }, outside)
vim.cmd("edit " .. vim.fn.fnameescape(outside))
local outside_buf = vim.api.nvim_get_current_buf()
move_to(outside_buf, 1)
vim.wait(400)
check("④a 非 git buffer：零 extmark", #extmarks(outside_buf) == 0)
check("④b 非 git buffer：零通知", #notify_calls == 0, vim.inspect(notify_calls))

---------------------------------------------------------------- ⑤ git status 列表

-- 两个修改 + 一个未跟踪：a.lua 已暂存、c.lua 只在工作区、zz.lua 未跟踪
local c_file = vim.fs.joinpath(repo, "c.lua")
vim.fn.writefile({ "c line" }, c_file)
git_run(repo, { "add", "c.lua" })
git_run(repo, { "commit", "-q", "-m", "add c" })
vim.fn.writefile({ "changed one", "line two", "line three by bob" }, file)
git_run(repo, { "add", "a.lua" })
vim.fn.writefile({ "c line changed" }, c_file)
vim.fn.writefile({ "new file" }, vim.fs.joinpath(repo, "zz.lua"))
local entries = git.status(repo)
check(
  "⑤a git.status 返回 3 条",
  type(entries) == "table" and #entries == 3,
  vim.inspect(entries)
)

local items = status.items(entries, repo)
local marks = {}
for _, item in ipairs(items) do
  marks[#marks + 1] = item.status
end
check(
  "⑤b 前缀分别是 M / M / ?",
  table.concat(marks, ",") == "M,M,?",
  table.concat(marks, ",")
)
check("⑤c 标签形如「M  a.lua」", items[1].label:match("^%u  %S") ~= nil, items[1].label)
check(
  "⑤d 已暂存条目带括号说明",
  items[1].label:find("（已暂存）", 1, true) ~= nil,
  items[1].label
)
check(
  "⑤e 条目带绝对路径（给浮窗预览用）",
  items[1].filename == vim.fs.joinpath(repo, "a.lua")
)

---------------------------------------------------------------- ⑥ :ZedExt git status 与 <CR>

require("zedext.config").setup({ picker = "builtin" })
vim.cmd("runtime! plugin/zedext.lua")
check(
  "⑥a :ZedExt git 子命令可补全",
  vim.tbl_contains(vim.fn.getcompletion("ZedExt gi", "cmdline"), "git")
)

vim.cmd("edit " .. vim.fn.fnameescape(file))
local opened = status.open()
check(
  "⑥b 浮窗列出 3 条",
  opened ~= nil and #opened.items == 3,
  opened and tostring(#opened.items)
)
check(
  "⑥c 后端是内置浮窗",
  opened ~= nil and opened.backend == "builtin",
  opened and opened.backend
)

if opened ~= nil and opened.handle ~= nil then
  opened.handle.set_query("zz.lua")
  check("⑥d 过滤后 1 条", opened.handle.count() == 1, tostring(opened.handle.count()))
  opened.handle.confirm()
  check(
    "⑥e <CR> 后当前 buffer 是那条路径",
    vim.api.nvim_buf_get_name(0) == vim.fs.joinpath(repo, "zz.lua"),
    vim.api.nvim_buf_get_name(0)
  )
end

---------------------------------------------------------------- ⑦ git_branch()

local zedext = require("zedext")
check(
  "⑦a 普通分支返回分支名",
  zedext.git_branch(repo) == "main",
  tostring(zedext.git_branch(repo))
)
git_run(repo, { "checkout", "-q", "--detach", "HEAD" })
local detached = zedext.git_branch(repo)
check(
  "⑦b detached HEAD 返回 7 位短 sha",
  type(detached) == "string" and #detached == 7,
  tostring(detached)
)
git_run(repo, { "checkout", "-q", "main" })
check("⑦c 非仓库返回 nil", zedext.git_branch(outside_dir) == nil)

---------------------------------------------------------------- 收尾

vim.notify = real_notify

if using_stub then
  print("# 注意：#83 的 lua/zedext/git.lua 还没合入，本轮用的是测试内最小桩")
end

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
