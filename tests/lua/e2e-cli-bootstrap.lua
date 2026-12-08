-- CLI 自举（#86）：假 release 走 file://，验选项构造 / auto_install=false / 只问一次 /
-- 下载装进 bin / cargo 本地编译 / 失败后互相兜底。浮窗交互本身在真 TUI 里手工验（见交付记录）。
-- 跑法：nvim --headless -u NONE -l tests/lua/e2e-cli-bootstrap.lua
local root = vim.fn.getcwd()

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

local function contains(text, needle)
  return type(text) == "string" and text:find(needle, 1, true) ~= nil
end

local function labels_of(items)
  local out = {}
  for i, item in ipairs(items) do
    out[i] = item.label
  end
  return table.concat(out, " | ")
end

local function any_label(entry, needle)
  for _, label in ipairs(entry.labels) do
    if contains(label, needle) then
      return true
    end
  end
  return false
end

-- ---- 夹具：插件根副本 + 假 release + 只含必需工具的 PATH --------------------

local work = vim.fs.joinpath(root, ".agent", "tmp", "cli-bootstrap")
vim.fn.delete(work, "rf")
vim.fn.mkdir(work, "p")

-- 插件根：拷 lua/ plugin/ install.sh（用户管理器装出来的就是这个形状），不带 target / bin。
local plugin = vim.fs.joinpath(work, "plugin-root")
vim.fn.mkdir(plugin, "p")
local copied = vim.fn.system({
  "cp",
  "-a",
  vim.fs.joinpath(root, "lua"),
  vim.fs.joinpath(root, "plugin"),
  vim.fs.joinpath(root, "install.sh"),
  plugin,
})
check("插件根副本拷贝成功", vim.v.shell_error == 0, copied)

vim.opt.runtimepath:append(plugin)
-- 断言按中文文案写：钉住语言，别让 CI 的 LANG（常常是 C / 没设）把界面变成英文。
-- 两种语言的覆盖在 tests/lua/gettext.lua，这里只验内容。
vim.env.LANGUAGE = "zh_CN"
check(
  "require 从副本插件根加载",
  require("zedext.config").plugin_root() == vim.fs.normalize(plugin),
  require("zedext.config").plugin_root()
)

-- 假 release：zedext-0.0.1-x86_64-unknown-linux-gnu.tar.gz + sha256sums.txt，
-- 同时摆进 releases/download/v<ver>/ 与 releases/latest/download/（install.sh 两条路都走）。
local version, target = "0.0.1", "x86_64-unknown-linux-gnu"
local base = vim.fs.joinpath(work, "release-base")
local stable = vim.fs.joinpath(base, "releases", "download", "v" .. version)
local latest = vim.fs.joinpath(base, "releases", "latest", "download")
vim.fn.mkdir(stable, "p")
vim.fn.mkdir(latest, "p")
local pkg = vim.fs.joinpath(work, "pkg")
vim.fn.mkdir(pkg, "p")
vim.fn.writefile({ "#!/bin/sh", 'echo "zedext ' .. version .. '"' }, vim.fs.joinpath(pkg, "zedext"))
vim.fn.system({ "chmod", "+x", vim.fs.joinpath(pkg, "zedext") })
local asset = ("zedext-%s-%s.tar.gz"):format(version, target)
local asset_path = vim.fs.joinpath(stable, asset)
local tarred = vim.fn.system({
  "tar",
  "-czf",
  asset_path,
  "-C",
  pkg,
  "zedext",
})
check("造假 release 包", vim.v.shell_error == 0, tarred)
local sum = vim.fn.system({ "sha256sum", asset_path }):match("^(%x+)")
check("算出假包 sha256", sum ~= nil and #sum == 64, tostring(sum))
vim.fn.writefile({ sum .. "  " .. asset }, vim.fs.joinpath(stable, "sha256sums.txt"))
vim.fn.system({
  "cp",
  asset_path,
  vim.fs.joinpath(latest, asset),
})
vim.fn.system({
  "cp",
  vim.fs.joinpath(stable, "sha256sums.txt"),
  vim.fs.joinpath(latest, "sha256sums.txt"),
})
local base_url = "file://" .. base

-- PATH 里只留 install.sh 与测试要用的工具：确保 PATH 里没有真 zedext / cargo（本机装了也不干扰），
-- 再由用例自行加假 cargo。
local tools = vim.fs.joinpath(work, "tools")
vim.fn.mkdir(tools, "p")
for _, name in ipairs({
  "bash",
  "sh",
  "env",
  "uname",
  "mktemp",
  "mkdir",
  "cp",
  "chmod",
  "mv",
  "rm",
  "tar",
  "gzip",
  "awk",
  "cat",
  "grep",
  "sed",
  "curl",
  "wget",
  "sha256sum",
  "shasum",
  "ln",
  "ls",
  "dirname",
  "basename",
  "tr",
  "head",
  "tail",
  "touch",
  "find",
}) do
  local found = vim.fn.exepath(name)
  if found ~= "" then
    vim.fn.system({ "ln", "-sf", found, vim.fs.joinpath(tools, name) })
  end
end
-- 假 cargo：按自举给的参数在插件根造出 target/release/zedext（证明走的是 cargo build 那条路）。
vim.fn.writefile({
  "#!/bin/sh",
  "set -e",
  "mkdir -p target/release",
  'printf "#!/bin/sh\\necho \\"zedext 0.0.2\\"\\n" > target/release/zedext',
  "chmod +x target/release/zedext",
}, vim.fs.joinpath(tools, "cargo"))
vim.fn.system({ "chmod", "+x", vim.fs.joinpath(tools, "cargo") })

local saved_path = vim.env.PATH
local saved_os, saved_arch = vim.env.ZEDEXT_OS, vim.env.ZEDEXT_ARCH
vim.env.PATH = tools
vim.env.ZEDEXT_OS = "Linux"
vim.env.ZEDEXT_ARCH = "x86_64"

local config = require("zedext.config")
check(
  "默认 cli.auto_install = true（启动就问）",
  config.defaults.cli.auto_install == true,
  vim.inspect(config.defaults.cli)
)

-- ---- 桩：picker.select 记录浮窗内容并按队列回选；notify 收进列表 -------------

local picker = require("zedext.picker")
local prompts = {}
local queue = {}
local real_select = picker.select
picker.select = function(items, opts, on_choice)
  local labels = {}
  for i, item in ipairs(items) do
    labels[i] = item.label
  end
  prompts[#prompts + 1] = { prompt = opts.prompt, labels = labels }
  local want = table.remove(queue, 1)
  if want == nil then
    return
  end
  for _, item in ipairs(items) do
    if item.action == want then
      on_choice(item)
      return
    end
  end
  on_choice(nil)
end

local notices = {}
local real_notify = vim.notify
vim.notify = function(message, level)
  notices[#notices + 1] = { msg = message, level = level }
end
local function notice_matching(needle)
  for _, notice in ipairs(notices) do
    if contains(notice.msg, needle) then
      return notice
    end
  end
  return nil
end

local function wait_for(predicate, timeout)
  return vim.wait(timeout or 20000, predicate, 50)
end

local cli_install = require("zedext.cli_install")
local bin = cli_install.bin_path()
local compiled = vim.fs.joinpath(plugin, "target", "release", "zedext")

-- 起始状态：插件根副本里没有 bin/ 与 target/，PATH 里没有 zedext。
require("zedext").setup({
  colors = false,
  native = false,
  cli = { base_url = base_url },
})
check("自举前找不到 CLI", config.ensure().bin == nil, tostring(config.ensure().bin))

-- ---- ① 选项按本机有没有 cargo 构造 -----------------------------------------

local cargo = vim.fs.joinpath(tools, "cargo")
local cargo_body = vim.fn.readfile(cargo)
vim.fn.delete(cargo) -- 先模拟没有 cargo
local plain = cli_install.choices()
check("没有 cargo 时只给两项（下载 / 先算了）", #plain == 2, #plain)
check(
  "没有 cargo 时第一项是从 Releases 下载",
  contains(plain[1] and plain[1].label or "", "从 Releases 下载")
)
check(
  "没有 cargo 时不给本地编译选项",
  not contains(labels_of(plain), "cargo 本地编译")
)
check(
  "最后一项是先算了",
  contains(plain[#plain] and plain[#plain].label or "", "先算了")
)

vim.fn.writefile(cargo_body, cargo)
vim.fn.system({ "chmod", "+x", cargo })
local with_cargo = cli_install.choices()
check("有 cargo 时给三项", #with_cargo == 3, #with_cargo)
check(
  "选项 A 是下载",
  contains(with_cargo[1] and with_cargo[1].label or "", "从 Releases 下载")
)
check(
  "选项 B 是 cargo 本地编译",
  contains(with_cargo[2] and with_cargo[2].label or "", "cargo 本地编译")
)
check("选项 C 是先算了", contains(with_cargo[3] and with_cargo[3].label or "", "先算了"))
vim.env.PATH = tools

-- ---- ② auto_install=false：VimEnter 到了也不弹 ----------------------------

local cli_group = "zedext_cli_install"
require("zedext").setup({
  colors = false,
  native = false,
  bin = nil,
  cli = { base_url = base_url, auto_install = false },
})
local ok_ac, autocmds = pcall(vim.api.nvim_get_autocmds, { group = cli_group, event = "VimEnter" })
check(
  "setup() 注册了一次性 VimEnter",
  ok_ac and #autocmds == 1 and autocmds[1].once == true,
  vim.inspect({ ok = ok_ac, count = ok_ac and #autocmds or autocmds })
)
prompts = {}
vim.api.nvim_exec_autocmds("VimEnter", {})
check("cli.auto_install=false 时不弹浮窗", #prompts == 0, #prompts)

-- ---- ③ 默认开：问一次，选「先算了」后本会话不再问 -------------------------

require("zedext").setup({
  colors = false,
  native = false,
  cli = { base_url = base_url },
})
check("重开自举后仍找不到 CLI", config.ensure().bin == nil)
prompts = {}
queue = { "skip" }
vim.api.nvim_exec_autocmds("VimEnter", {})
check("启动后发现没有 CLI 弹一次浮窗", #prompts == 1, #prompts)
check("浮窗第一项是下载", any_label(prompts[1] or { labels = {} }, "从 Releases 下载"))
check("浮窗最后一项是先算了", any_label(prompts[1] or { labels = {} }, "先算了"))
-- 再注册一次 VimEnter（不是同一个 once autocmd），验证挡住第二次的是模块状态。
require("zedext").setup({
  colors = false,
  native = false,
  cli = { base_url = base_url },
})
vim.api.nvim_exec_autocmds("VimEnter", {})
check("选过先算了之后本会话不再问", #prompts == 1, #prompts)

-- ---- ④ :ZedExt cli → 选下载：真跑 install.sh 装进插件根 bin/ --------------

vim.cmd("runtime plugin/zedext.lua")
check(":ZedExt 有 cli 子命令", vim.fn.exists(":ZedExt") == 2)
notices = {}
prompts = {}
queue = { "download" }
vim.cmd("ZedExt cli")
check(":ZedExt cli 手动重来会再问", #prompts == 1, #prompts)
check(
  "下载先 notify 正在下载",
  notice_matching("正在从 Releases 下载") ~= nil,
  vim.inspect(notices)
)
check(
  "下载后 bin/zedext 落盘",
  wait_for(function()
    return vim.fn.filereadable(bin) == 1
  end),
  bin
)
check("落盘的是可执行文件", vim.fn.executable(bin) == 1)
check(
  "config.ensure().bin 指向插件根的 bin/zedext",
  wait_for(function()
    return config.ensure().bin == bin
  end),
  tostring(config.ensure().bin)
)
check("装好 notify 里报出 CLI 路径与实际版本", wait_for(function()
  return notice_matching("CLI 就位") ~= nil
end) and notice_matching("zedext " .. version) ~= nil, vim.inspect(notices))
local ran = vim.system({ bin, "--version" }, { text = true, timeout = 10000 }):wait()
check(
  "装出来的 CLI 能跑且版本是夹具的 0.0.1",
  vim.trim(ran.stdout) == "zedext " .. version,
  ran.stdout
)

-- ---- ⑤ 已经找得到 CLI：:ZedExt cli 不再弹窗 ------------------------------

prompts = {}
notices = {}
vim.cmd("ZedExt cli")
check("已有 CLI 时不再弹窗", #prompts == 0, #prompts)
check(
  "已有 CLI 时只通知路径",
  notice_matching("已经找得到 CLI") ~= nil,
  vim.inspect(notices)
)

-- ---- ⑥ :ZedExt cli → 选本地编译：假 cargo 在插件根造 target/release -------

vim.env.PATH = tools
config.ensure().bin = nil
vim.fn.delete(bin)
notices = {}
prompts = {}
queue = { "build" }
vim.cmd("ZedExt cli")
check(
  "有 cargo 时浮窗给出本地编译",
  any_label(prompts[1] or { labels = {} }, "cargo 本地编译")
)
check(
  "编译后 target/release/zedext 落盘",
  wait_for(function()
    return vim.fn.filereadable(compiled) == 1
  end),
  compiled
)
check("编译产物可执行", vim.fn.executable(compiled) == 1)
check(
  "config.ensure().bin 指向 target/release/zedext",
  wait_for(function()
    return config.ensure().bin == compiled
  end),
  tostring(config.ensure().bin)
)
check(
  "编译完成 notify 报出版本",
  wait_for(function()
    return notice_matching("zedext 0.0.2") ~= nil
  end),
  vim.inspect(notices)
)

-- ---- ⑦ 下载失败 + 有 cargo：改成再问一次编译，而不是直接劝退 ------------

config.ensure().bin = nil
vim.fn.delete(compiled)
config.ensure().cli.base_url = "file://" .. vim.fs.joinpath(work, "no-such-release")
vim.env.PATH = tools
notices = {}
prompts = {}
queue = { "download", "skip" }
vim.cmd("ZedExt cli")
check(
  "下载失败 notify 带退出码与 stderr 摘要",
  wait_for(function()
    return notice_matching("下载安装失败") ~= nil
  end),
  vim.inspect(notices)
)
check("下载失败后改问本地编译（第二次浮窗）", wait_for(function()
  return #prompts == 2
end) and any_label(prompts[2] or { labels = {} }, "cargo 本地编译"), #prompts)
check(
  "兜底浮窗里只剩编译与先算了两项",
  prompts[2] ~= nil and #prompts[2].labels == 2,
  prompts[2] and #prompts[2].labels or 0
)

-- ---- 收尾 -----------------------------------------------------------------

picker.select = real_select
vim.notify = real_notify
vim.env.PATH = saved_path
vim.env.ZEDEXT_OS = saved_os
vim.env.ZEDEXT_ARCH = saved_arch

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
