-- git 显示层：hunks 计算（已保存 / 未保存）/ gutter sign / 缓存接口 / 降级路径。
-- 跑法：nvim --headless -u NONE -l tests/lua/git-gutter.lua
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

local function wait_until(fn, label, timeout)
  local ok = vim.wait(timeout or 2000, fn, 10)
  check(label, ok)
  return ok
end

local function sign_list(bufnr)
  local placed = vim.fn.sign_getplaced(bufnr, { group = "zedext" })
  return placed[1] and placed[1].signs or {}
end

local function signs_by_line(bufnr)
  local by_line = {}
  for _, sign in ipairs(sign_list(bufnr)) do
    by_line[sign.lnum] = sign.name
  end
  return by_line
end

--- 把可能为 nil / 零返回值的调用结果安全地放进断言详情。
local function repr(value)
  if value == nil then
    return "nil"
  end
  return type(value) == "string" and value or vim.inspect(value)
end

local function find_hunk(hunks, start)
  for _, hunk in ipairs(hunks or {}) do
    if hunk.start == start then
      return hunk
    end
  end
  return nil
end

-- 假通知：任何 notify 都算噪音（非仓库 / 缺 git / untracked 都不该打扰用户）。
local notifications = {}
local original_notify = vim.notify
vim.notify = function(message, level)
  notifications[#notifications + 1] = { message = message, level = level }
end

-- 夹具：临时 git 仓库 + 一个文件名带空格与中文的 20 行文件。
local base = vim.fs.joinpath(root, ".agent", "tmp", "git-gutter-fixture")
vim.fn.delete(base, "rf")
vim.fn.mkdir(base, "p")
local repo = vim.fs.joinpath(base, "repo")
vim.fn.mkdir(repo, "p")

local function sh(args, cwd)
  local result = vim.system(args, { cwd = cwd, text = true }):wait()
  if result.code ~= 0 then
    error(
      ("命令失败（%d）：%s\n%s"):format(
        result.code,
        table.concat(args, " "),
        result.stderr or ""
      )
    )
  end
  return result.stdout or ""
end

sh({ "git", "init", "-q", "-b", "main", repo })
sh({ "git", "-C", repo, "config", "user.email", "git-gutter@example.com" })
sh({ "git", "-C", repo, "config", "user.name", "test" })

local rel = "中文 文件名.lua"
local target = vim.fs.joinpath(repo, rel)
local origin = {}
for i = 1, 20 do
  origin[i] = ("local line_%d = %d"):format(i, i)
end
vim.fn.writefile(origin, target)
sh({ "git", "-C", repo, "add", rel })
sh({ "git", "-C", repo, "commit", "-q", "-m", "init" })

local config = require("zedext.config")
config.setup({ git = { enabled = true, gutter = true, inline_blame = true, debounce = 0 } })
local git = require("zedext.git")
git.setup()

--- User ZedextGitUpdate：接口要求刷新完成必须发这个事件。
local updates = {}
vim.api.nvim_create_autocmd("User", {
  pattern = "ZedextGitUpdate",
  callback = function(args)
    updates[#updates + 1] = args.data
  end,
})

local function open(path)
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.fn.readfile(path))
  vim.api.nvim_set_current_buf(bufnr)
  return bufnr
end

local function update_count()
  return #updates
end

local function wait_update(before, label)
  return wait_until(function()
    return #updates > before
  end, label)
end

-- ① 打开 tracked 文件：先空表；改第 3 行并保存 → 1 条 change @3 + 第 3 行 sign。
local buf = open(target)
wait_until(function()
  return git.hunks(buf) ~= nil
end, "打开 tracked 文件后算出 hunks（空表）")
local repo_root = git.repo_root(buf)
local initial_hunks = git.hunks(buf) or {}
check("仓库根识别正确", repo_root == repo, repr(repo_root))
check("未改动时 hunks 是空表", #initial_hunks == 0, vim.inspect(initial_hunks))
check("未改动时零 sign", #sign_list(buf) == 0, vim.inspect(sign_list(buf)))

local saved = vim.deepcopy(origin)
saved[3] = "local line_3 = 333"
vim.api.nvim_buf_set_lines(buf, 0, -1, false, saved)
vim.api.nvim_buf_call(buf, function()
  vim.cmd("write!")
end)

wait_until(function()
  return #(git.hunks(buf) or {}) == 1
end, "保存修改后 M.hunks 出现 1 条")
local hunks = git.hunks(buf)
check("hunk 是 change", hunks and hunks[1].type == "change", vim.inspect(hunks))
check(
  "hunk start=3、count=1",
  hunks and hunks[1].start == 3 and hunks[1].count == 1,
  vim.inspect(hunks)
)
wait_until(function()
  return signs_by_line(buf)[3] ~= nil
end, "第 3 行出现 sign")
check(
  "第 3 行是 change sign",
  signs_by_line(buf)[3] == "zedext_git_change",
  vim.inspect(sign_list(buf))
)
check("保存后 sign 只有 1 条", #sign_list(buf) == 1, vim.inspect(sign_list(buf)))

-- ② 不保存改第 10 行：1 s 内 hunks 与 sign 都出现（on_lines 覆盖 API 改动，也覆盖真实打字）。
local unsaved = vim.deepcopy(saved)
unsaved[10] = "local line_10 = 1010"
vim.api.nvim_buf_set_lines(buf, 0, -1, false, unsaved)
wait_until(function()
  return find_hunk(git.hunks(buf), 10) ~= nil
end, "未保存的第 10 行改动 1 s 内进入 M.hunks")
local hunk10 = find_hunk(git.hunks(buf), 10)
check(
  "第 10 行 hunk 是 change、count=1",
  hunk10 and hunk10.type == "change" and hunk10.count == 1,
  vim.inspect(git.hunks(buf))
)
wait_until(function()
  return signs_by_line(buf)[10] ~= nil
end, "第 10 行出现 sign")
check(
  "第 10 行是 change sign",
  signs_by_line(buf)[10] == "zedext_git_change",
  vim.inspect(sign_list(buf))
)

-- ②b 干净的空文件：HEAD 是空串、buffer 是 {""}，不能误报一条「新增」。
local empty_rel = "empty.lua"
local empty_path = vim.fs.joinpath(repo, empty_rel)
vim.fn.writefile({}, empty_path)
sh({ "git", "-C", repo, "add", empty_rel })
sh({ "git", "-C", repo, "commit", "-q", "-m", "empty" })
local empty_buf = open(empty_path)
local before_empty = update_count()
git.refresh(empty_buf)
wait_update(before_empty, "干净空文件刷新后发了 User 事件")
check(
  "干净空文件 hunks 为空",
  #(git.hunks(empty_buf) or {}) == 0,
  vim.inspect(git.hunks(empty_buf))
)
check("干净空文件零 sign", #sign_list(empty_buf) == 0, vim.inspect(sign_list(empty_buf)))

-- ③ untracked（HEAD 里没有、也没 git add）：不画 sign，不 notify。
local fresh_path = vim.fs.joinpath(repo, "brand-new.lua")
vim.fn.writefile({ "return 1" }, fresh_path)
local fresh_buf = open(fresh_path)
local before = update_count()
git.refresh(fresh_buf)
wait_update(before, "untracked 文件刷新后发了 User ZedextGitUpdate")
check(
  "untracked 文件 hunks 为空或 nil",
  git.hunks(fresh_buf) == nil or #git.hunks(fresh_buf) == 0,
  vim.inspect(git.hunks(fresh_buf))
)
check("untracked 文件零 sign", #sign_list(fresh_buf) == 0, vim.inspect(sign_list(fresh_buf)))

-- ④ 删掉一整行：type=delete、count=0、base_start 指原行，sign 落在相邻行。
vim.api.nvim_buf_call(buf, function()
  vim.cmd("write!")
end)
local deleted = vim.deepcopy(unsaved)
table.remove(deleted, 5)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, deleted)
vim.api.nvim_buf_call(buf, function()
  vim.cmd("write!")
end)
wait_until(function()
  for _, hunk in ipairs(git.hunks(buf) or {}) do
    if hunk.type == "delete" then
      return true
    end
  end
  return false
end, "删除整行后出现 delete hunk")
local delete_hunk
for _, hunk in ipairs(git.hunks(buf) or {}) do
  if hunk.type == "delete" then
    delete_hunk = hunk
  end
end
check(
  "delete hunk：count=0、base_start=5（原第 5 行）",
  delete_hunk and delete_hunk.count == 0 and delete_hunk.base_start == 5,
  vim.inspect(git.hunks(buf))
)
wait_until(function()
  return signs_by_line(buf)[delete_hunk and delete_hunk.start or 0] ~= nil
end, "delete hunk 的相邻行出现 sign")
check(
  "delete sign 落在相邻行",
  delete_hunk ~= nil and signs_by_line(buf)[delete_hunk.start] == "zedext_git_delete",
  vim.inspect({ hunks = git.hunks(buf), signs = sign_list(buf) })
)

-- ⑤ 钉死的只读接口：#84 / #85 直接读这些缓存值。
local branch = git.branch(repo)
check("branch 取到 main", branch == "main", repr(branch))
local status = git.status(repo)
local entry
for _, item in ipairs(status or {}) do
  if item.path == rel then
    entry = item
  end
end
check(
  "status 里该文件是未暂存修改（M, staged=false）",
  entry ~= nil and entry.status == "M" and entry.staged == false,
  vim.inspect(status)
)
local blame = git.blame(buf)
check(
  "blame 带 author / sha",
  blame ~= nil
    and blame[1] ~= nil
    and blame[1].author == "test"
    and type(blame[1].sha) == "string"
    and #blame[1].sha == 40,
  vim.inspect(blame and blame[1])
)
check("blame 是同步可读的缓存值（不传 callback）", type(blame) == "table", type(blame))
local diff = git.diff_text(buf)
check(
  "diff_text 是标准 unified diff 头",
  type(diff) == "string" and diff:find("@@ %-%d", 1) ~= nil,
  type(diff)
)
check(
  "diff_text 的路径被改写成仓库相对路径",
  type(diff) == "string"
    and diff:find("diff --git a/" .. rel .. " b/" .. rel, 1, true) ~= nil
    and diff:find("--- a/" .. rel, 1, true) ~= nil
    and diff:find("+++ b/" .. rel, 1, true) ~= nil,
  type(diff) == "string" and diff:sub(1, 200) or tostring(diff)
)
check(
  "diff_text 带上下文与增删行（#84 直接解析）",
  type(diff) == "string"
    and diff:find(" local line_1 = 1", 1, true) ~= nil
    and diff:find("-local line_3 = 3", 1, true) ~= nil
    and diff:find("+local line_3 = 333", 1, true) ~= nil,
  type(diff) == "string" and diff or tostring(diff)
)

-- ⑥ 非 git 目录：repo_root nil、零 sign、零通知。
local no_repo_dir = vim.fn.tempname()
vim.fn.mkdir(no_repo_dir, "p")
local no_repo_file = vim.fs.joinpath(no_repo_dir, "plain.lua")
vim.fn.writefile({ "return 1" }, no_repo_file)
local no_repo_buf = open(no_repo_file)
before = update_count()
git.refresh(no_repo_buf)
wait_update(before, "非仓库目录刷新后也发了 User 事件")
local no_repo_root = git.repo_root(no_repo_buf)
check("非 git 目录 repo_root 为 nil", no_repo_root == nil, repr(no_repo_root))
check(
  "非 git 目录 hunks 为 nil",
  git.hunks(no_repo_buf) == nil,
  vim.inspect(git.hunks(no_repo_buf))
)
check("非 git 目录零 sign", #sign_list(no_repo_buf) == 0, vim.inspect(sign_list(no_repo_buf)))

-- health 的 git= 行：用收集器代替 checkhealth 渲染；CLI 探测也 stub 掉，只看 git 分支。
local reported = {}
local function record(msg)
  reported[#reported + 1] = msg
end
vim.health = {
  start = function() end,
  ok = record,
  warn = record,
  info = record,
  error = record,
}
local zedext = require("zedext")
local original_run_cli = zedext.run_cli
local original_list = zedext.list_extensions
zedext.run_cli = function()
  return { code = 0, stdout = "zedext test" }
end
zedext.list_extensions = function()
  return {}
end
local function health_git_line()
  reported = {}
  require("zedext.health").check()
  for _, msg in ipairs(reported) do
    if msg:find("^git=") then
      return msg
    end
  end
  return nil
end

-- ⑦ git = false：走公开入口 setup()，零 autocmd、零 sign、M.hunks nil，手动 refresh 也不接线。
zedext.setup({ native = false, colors = false, keymaps = false, git = false })
local ok_autocmds = pcall(vim.api.nvim_get_autocmds, { group = "zedext_git" })
check("git=false 不装 autocmd", ok_autocmds == false, tostring(ok_autocmds))
check("git=false 清掉已有 sign", #sign_list(buf) == 0, vim.inspect(sign_list(buf)))
check("git=false 时 M.hunks 为 nil", git.hunks(buf) == nil, vim.inspect(git.hunks(buf)))
local disabled_branch = git.branch(repo)
check("git=false 时 branch 为 nil", disabled_branch == nil, repr(disabled_branch))
local disabled_line = health_git_line()
check(
  "git=false 时 health 写「已关闭」",
  disabled_line ~= nil and disabled_line:find("已关闭", 1, true) ~= nil,
  tostring(disabled_line)
)
check(
  "git=false 时 health 不再写「可用」",
  disabled_line ~= nil and disabled_line:find("可用", 1, true) == nil,
  tostring(disabled_line)
)

-- ⑧ PATH 里没有 git：不报错、零 sign、health 那行写缺 git。
zedext.setup({
  native = false,
  colors = false,
  keymaps = false,
  git = { enabled = true, gutter = true, inline_blame = true, debounce = 0 },
})
local no_git_bin = vim.fn.tempname()
vim.fn.mkdir(no_git_bin, "p")
local original_path = vim.env.PATH
vim.env.PATH = no_git_bin
git.setup()
local probe = git.probe()
check(
  "缺 git 时 probe 报未安装",
  probe ~= nil and probe.installed == false,
  vim.inspect(probe)
)
local ok_refresh, refresh_err = pcall(git.refresh, buf)
wait_until(function()
  return true
end, "缺 git 时 refresh 不抛错", 100)
check("缺 git 时 refresh 不抛错（补充断言）", ok_refresh, tostring(refresh_err))
check("缺 git 时零 sign", #sign_list(buf) == 0, vim.inspect(sign_list(buf)))
check("缺 git 时 hunks 为 nil", git.hunks(buf) == nil, vim.inspect(git.hunks(buf)))

local missing_line = health_git_line()
check("health 有 git= 行", missing_line ~= nil, vim.inspect(reported))
check(
  "缺 git 时 health 写缺 git",
  missing_line ~= nil and missing_line:find("没装", 1, true) ~= nil,
  tostring(missing_line)
)
zedext.run_cli = original_run_cli
zedext.list_extensions = original_list
vim.env.PATH = original_path

-- 全程零 notify（缺 git / 非仓库 / untracked 都安静）。
check("全程零 notify", #notifications == 0, vim.inspect(notifications))

vim.notify = original_notify
vim.fn.delete(base, "rf")
vim.fn.delete(no_repo_dir, "rf")
vim.fn.delete(no_git_bin, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
