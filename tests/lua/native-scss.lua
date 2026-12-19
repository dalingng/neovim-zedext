-- #89：`.scss` / `.sass` 默认由 some_sass 预设接管。
-- 现场：Zed 的 zed-scss 扩展声明了两个 server——默认的 `scss-lsp` 实际包的是
-- vscode-css-language-server，第二个 `some-sass-lsp` 才是 some-sass-language-server，而 CLI
-- 只取第一个、没有选的入口（那一半在 `crates/cli` 里，`--server` 已补）。这里钉 Lua 侧：
-- ① 预设字段（命令 / filetype / settings / 找根标记 / hint）与 some-sass 的启动方式一致；
-- ② cssls 不再认领 scss / sass，`.css` / `.less` 仍归它；
-- ③ 真起一个假 LSP：`.scss` / `.sass` attach 到的客户端名是 some_sass，attach 后 zedext 的
--    buffer 键位照旧装上（与 cssls 那套没有区别）；
-- ④ 没装 some-sass-language-server 时只记 missing、不抢 cssls，按文件提示一句安装命令。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-scss.lua
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)
-- 断言按中文文案写：钉住语言，别让 CI 的 LANG（常常是 C / 没设）把界面变成英文。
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

--- 清掉 vim.lsp.config 的一条配置：0.11 存在裸表里，0.12 存在 `_configs`（rawset 清不掉）。
local function reset_lsp_config(name)
  rawset(vim.lsp.config, name, nil)
  local configs = rawget(vim.lsp.config, "_configs")
  if type(configs) == "table" then
    configs[name] = nil
  end
  local enabled = rawget(vim.lsp, "_enabled_configs")
  if type(enabled) == "table" and enabled[name] then
    enabled[name].resolved_config = nil
  end
end

local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
vim.cmd("cd " .. vim.fn.fnameescape(scratch))

local function write_exe(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines or { "#!/bin/sh", "exit 0" }, path)
  vim.fn.setfperm(path, "rwxr-xr-x")
  return path
end

local native = require("zedext.native")
-- 本测试只验 some_sass / cssls 两条，默认值（native 默认开）由 defaults.lua 钉。
require("zedext.config").defaults.native = false
require("zedext.config").defaults.colors = false

local notify_calls = {}
local real_notify = vim.notify
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { msg = message, level = level }
end

-- ① 预设字段：命令、filetype、找根标记、hint。
local preset = native.PRESETS.some_sass or {}
check("PRESETS 里有 some_sass", native.PRESETS.some_sass ~= nil)
check(
  "some_sass 的 cmd 是 some-sass-language-server --stdio",
  vim.deep_equal(preset.cmd, { "some-sass-language-server", "--stdio" }),
  vim.inspect(preset.cmd)
)
check(
  "some_sass 认 scss 与 sass（两种语法都支持）",
  vim.deep_equal(preset.filetypes, { "scss", "sass" }),
  vim.inspect(preset.filetypes)
)
check(
  "some_sass 用 .git 找根",
  vim.deep_equal(preset.root_markers, { ".git" }),
  vim.inspect(preset.root_markers)
)
check(
  "some_sass 的 hint 是 npm 安装命令",
  preset.hint == "npm i -g some-sass-language-server",
  vim.inspect(preset.hint)
)
check(
  "some_sass 带 somesass 空配置（没有它服务器不扫工作区，跨文件跳转全空）",
  type(preset.settings) == "table" and type(preset.settings.somesass) == "table",
  vim.inspect(preset.settings)
)
check(
  "cssls 不再认领 scss（交给 some_sass）",
  vim.deep_equal(native.PRESETS.cssls.filetypes, { "css", "less" }),
  vim.inspect(native.PRESETS.cssls.filetypes)
)

-- ② 归属：scss 归 some_sass，css / less 仍归 cssls，sass 谁也不挂。
check(
  "preset_for('scss') 是 some_sass",
  native.preset_for("scss") == "some_sass",
  tostring(native.preset_for("scss"))
)
check(
  "preset_for('css') 仍是 cssls",
  native.preset_for("css") == "cssls",
  tostring(native.preset_for("css"))
)
check(
  "preset_for('less') 仍是 cssls",
  native.preset_for("less") == "cssls",
  tostring(native.preset_for("less"))
)
check(
  "preset_for('sass') 也是 some_sass（缩进语法同样走它）",
  native.preset_for("sass") == "some_sass",
  tostring(native.preset_for("sass"))
)

-- ③ 真 attach：起一个假 LSP，`.scss` / `.sass` 的客户端名必须是 some_sass。
local node = vim.fn.exepath("node")
check("node 在 PATH（假 LSP 需要）", node ~= "", "node=" .. node)
local fake_lsp = write_exe(vim.fs.joinpath(scratch, "lsp", "some-sass-language-server"), {
  "#!/bin/sh",
  ("exec %s %s"):format(node, vim.fs.joinpath(root, "tests", "lua", "fake-lsp.js")),
})
local fake_css = write_exe(vim.fs.joinpath(scratch, "lsp", "vscode-css-language-server"), {
  "#!/bin/sh",
  ("exec %s %s"):format(node, vim.fs.joinpath(root, "tests", "lua", "fake-lsp.js")),
})

reset_lsp_config("some_sass")
reset_lsp_config("cssls")
native.registered.some_sass = nil
native.registered.cssls = nil

local zedext = require("zedext")
zedext.setup({
  auto_enable = false,
  colors = false,
  native = {
    some_sass = { cmd = { fake_lsp } },
    cssls = { cmd = { fake_css } },
  },
})
check(
  "两条预设都 enabled",
  native.state.some_sass == "enabled" and native.state.cssls == "enabled",
  vim.inspect(native.state)
)
check(
  "vim.lsp.config.some_sass 的 filetypes 认 scss 与 sass",
  vim.lsp.config.some_sass ~= nil
    and vim.deep_equal(vim.lsp.config.some_sass.filetypes, { "scss", "sass" }),
  vim.lsp.config.some_sass and vim.inspect(vim.lsp.config.some_sass.filetypes)
)

local files = vim.fs.joinpath(scratch, "files")
vim.fn.mkdir(files, "p")
local function open_ft(name, ft)
  local path = vim.fs.joinpath(files, name)
  vim.fn.writefile({ "// " .. name }, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  vim.bo.filetype = ft
  return vim.api.nvim_get_current_buf()
end

local function wait_client(bufnr, name)
  vim.wait(5000, function()
    local clients = vim.lsp.get_clients({ bufnr = bufnr, name = name })
    return #clients == 1 and clients[1].initialized == true
  end, 20)
  return vim.lsp.get_clients({ bufnr = bufnr, name = name })
end

local scss_buf = open_ft("app.scss", "scss")
local scss_clients = wait_client(scss_buf, "some_sass")
check(
  ".scss attach 到 some_sass 且 initialized=true",
  #scss_clients == 1 and scss_clients[1].initialized == true,
  vim.inspect(vim.tbl_map(function(client)
    return { name = client.name, initialized = client.initialized }
  end, vim.lsp.get_clients({ bufnr = scss_buf })))
)
check(
  ".scss 上没有 cssls 客户端（不重复挂）",
  #vim.lsp.get_clients({ bufnr = scss_buf, name = "cssls" }) == 0,
  vim.inspect(vim.tbl_map(function(client)
    return client.name
  end, vim.lsp.get_clients({ bufnr = scss_buf })))
)

--- 在目标 buffer 的上下文里查映射（buffer-local 优先，其次全局）。
local function maparg_buf(bufnr, lhs)
  local found = {}
  vim.api.nvim_buf_call(bufnr, function()
    found = vim.fn.maparg(lhs, "n", false, true)
  end)
  return found
end
local gd = maparg_buf(scss_buf, "gd")
check(
  "attach 后 .scss 上 gd 仍是 zedext 的跳转",
  type(gd) == "table" and gd.desc == "zedext: 跳到定义",
  vim.inspect(gd)
)
check(
  "attach 后 .scss 上 K 仍是 zedext 的悬浮文档",
  maparg_buf(scss_buf, "K").desc == "zedext: 悬浮文档",
  vim.inspect(maparg_buf(scss_buf, "K"))
)

-- .css / .less 仍走 cssls，.sass 不挂任何客户端。
local css_buf = open_ft("app.css", "css")
local css_clients = wait_client(css_buf, "cssls")
check(
  ".css attach 到 cssls",
  #css_clients == 1 and css_clients[1].initialized == true,
  vim.inspect(vim.tbl_map(function(client)
    return client.name
  end, vim.lsp.get_clients({ bufnr = css_buf })))
)
local sass_buf = open_ft("app.sass", "sass")
local sass_clients = wait_client(sass_buf, "some_sass")
check(
  ".sass attach 到 some_sass 且 initialized=true",
  #sass_clients == 1 and sass_clients[1].initialized == true,
  vim.inspect(vim.tbl_map(function(client)
    return { name = client.name, initialized = client.initialized }
  end, vim.lsp.get_clients({ bufnr = sass_buf })))
)

-- ④ 没装 some-sass-language-server：安静记 missing，按文件提示一句安装命令。
for _, name in ipairs({ "some_sass", "cssls" }) do
  for _, client in ipairs(vim.lsp.get_clients({ name = name })) do
    client:stop()
  end
  vim.wait(3000, function()
    return #vim.lsp.get_clients({ name = name }) == 0
  end, 20)
  pcall(vim.lsp.enable, name, false)
  reset_lsp_config(name)
  native.registered[name] = nil
end
for _, bufnr in ipairs({ scss_buf, css_buf, sass_buf }) do
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.cmd("bwipeout! " .. bufnr)
  end
end

-- PATH 里没有 some-sass-language-server（临时 PATH 里只放假的 css 服务器）。
local empty_bin = vim.fs.joinpath(scratch, "empty-bin")
vim.fn.mkdir(empty_bin, "p")
local saved_path = vim.env.PATH
vim.env.PATH = empty_bin
notify_calls = {}
native.setup({ some_sass = true, cssls = { cmd = { fake_css } } })
check(
  "没装时 some_sass 记成 missing:<命令>",
  native.state.some_sass == "missing:some-sass-language-server",
  vim.inspect(native.state)
)
check(
  "没装 some_sass 不影响 cssls 启用",
  native.state.cssls == "enabled",
  vim.inspect(native.state)
)
-- `open_ft` 设 filetype 时 FileType 已经派发过，提示只出一次（每条预设每会话一次）。
open_ft("warn.scss", "scss")
local warns = {}
for _, item in ipairs(notify_calls) do
  if item.level == vim.log.levels.WARN then
    warns[#warns + 1] = item.msg
  end
end
check(
  "打开 .scss 时提示一句安装命令",
  #warns == 1
    and warns[1]:find("some_sass", 1, true) ~= nil
    and warns[1]:find("npm i -g some-sass-language-server", 1, true) ~= nil,
  vim.inspect(warns)
)
vim.env.PATH = saved_path

vim.notify = real_notify
vim.fn.delete(scratch, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
