-- ts_ls 的 tsdk（typescript 的 lib 目录）：typescript-language-server 在 initialize 时
-- 找不到 workspace / 自带 / 全局的 typescript 就抛
-- "Could not find a valid TypeScript installation..."。
-- 这里钉五件事：项目里找得到时写进 tsserver.fallbackPath、只有服务器旁边找得到时也写、
-- 都找不到时照常 enable（不拦截错误，由语言服务器自己报）、用户显式给了
-- tsserver.path / fallbackPath 时原样保留。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-ts.lua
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

--- 临时根目录放 /tmp 下：仓库里若有 node_modules/typescript，向上查找会把它当成 tsdk。
local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
vim.cmd("cd " .. vim.fn.fnameescape(scratch))

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines or { "" }, path)
end

--- 一个可执行文件当服务器替身（解析要从它的真实路径向上找 typescript）。
local function write_exe(path)
  write_file(path, { "#!/bin/sh", "exit 0" })
  vim.fn.setfperm(path, "rwxr-xr-x")
end

--- 在 dir 下摆一份假 typescript，返回 lib 目录。
local function write_typescript(dir)
  local lib = vim.fs.joinpath(dir, "node_modules", "typescript", "lib")
  write_file(vim.fs.joinpath(lib, "typescript.js"), { "// fake typescript" })
  write_file(vim.fs.joinpath(lib, "tsserver.js"), { "// fake tsserver" })
  return lib
end

local native = require("zedext.native")
local config = require("zedext.config")
-- 本测试只验 ts_ls 这一条，默认值（native 默认开）由 defaults.lua 钉。
config.defaults.native = false

local enable_calls = {}
local orig_enable = vim.lsp.enable
vim.lsp.enable = function(name)
  enable_calls[#enable_calls + 1] = name
end
local notify_calls = {}
local orig_notify = vim.notify
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { msg = message, level = level }
end

--- 打开一个文件当「当前 buffer」，让 tsdk 解析从它的目录开始。
local function edit(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
end

--- 取配置里的 tsserver.fallbackPath。
local function fallback_path(cfg)
  return cfg ~= nil and vim.tbl_get(cfg.init_options or {}, "tsserver", "fallbackPath") or nil
end

-- ① 预设声明要 tsdk。
check(
  "ts_ls 预设声明需要本机 typescript",
  native.PRESETS.ts_ls.needs_tsdk ~= nil,
  vim.inspect(native.PRESETS.ts_ls.needs_tsdk)
)

-- ② 项目里自带 typescript：从 buffer 目录向上找到，写进 fallbackPath，不压过 workspace。
local proj = vim.fs.joinpath(scratch, "proj")
local proj_tsdk = write_typescript(proj)
edit(vim.fs.joinpath(proj, "src", "recall.ts"))
reset_lsp_config("ts_ls")
enable_calls = {}
notify_calls = {}
local ok = pcall(native.setup, {
  ts_ls = {
    cmd = { "sh" },
    init_options = { tsserver = { logDirectory = "/tmp/zedext-ts-log" } },
  },
})
local proj_cfg = vim.lsp.config.ts_ls
check("项目内找到 tsdk 时注册 ts_ls", ok and proj_cfg ~= nil, vim.inspect(native.state))
check(
  "fallbackPath 指到项目里的 lib/tsserver.js",
  fallback_path(proj_cfg) == vim.fs.joinpath(proj_tsdk, "tsserver.js"),
  proj_cfg and vim.inspect(proj_cfg.init_options)
)
check(
  "不写 tsserver.path（workspace 自己的版本优先）",
  proj_cfg ~= nil and vim.tbl_get(proj_cfg.init_options or {}, "tsserver", "path") == nil,
  proj_cfg and vim.inspect(proj_cfg.init_options)
)
check(
  "用户原有的 init_options 保留",
  proj_cfg ~= nil
    and vim.tbl_get(proj_cfg.init_options or {}, "tsserver", "logDirectory")
      == "/tmp/zedext-ts-log",
  proj_cfg and vim.inspect(proj_cfg.init_options)
)
check(
  "报上去的 tsserver.js 真实存在",
  proj_cfg ~= nil and vim.fn.filereadable(vim.fs.joinpath(proj_tsdk, "tsserver.js")) == 1
)
check(
  "root_markers / needs_tsdk 不当作 LSP 字段写进配置",
  proj_cfg ~= nil and proj_cfg.root_markers == nil and proj_cfg.needs_tsdk == nil,
  proj_cfg and vim.inspect(proj_cfg)
)
check(
  "项目内解析到 enable 一次 ts_ls",
  #enable_calls == 1 and enable_calls[1] == "ts_ls",
  vim.inspect(enable_calls)
)
check(
  "项目内解析到状态是 enabled",
  native.state.ts_ls == "enabled",
  vim.inspect(native.state)
)
check("注册成功不 notify", #notify_calls == 0, vim.inspect(notify_calls))

-- ③ 只有服务器自己旁边有 typescript：从服务器可执行文件真实路径旁边解析出来。
local srv = vim.fs.joinpath(scratch, "srv")
local srv_bin = vim.fs.joinpath(srv, "typescript-language-server")
write_exe(srv_bin)
local srv_tsdk = write_typescript(srv)
local bare = vim.fs.joinpath(scratch, "bare")
vim.fn.mkdir(bare, "p")
edit(vim.fs.joinpath(bare, "Other.ts"))
reset_lsp_config("ts_ls")
enable_calls = {}
notify_calls = {}
native.setup({ ts_ls = { cmd = { srv_bin } } })
local srv_cfg = vim.lsp.config.ts_ls
check("只有服务器旁边有 tsdk 时也注册 ts_ls", srv_cfg ~= nil, vim.inspect(native.state))
check(
  "fallbackPath 从服务器可执行文件真实路径旁边解析出来",
  fallback_path(srv_cfg) == vim.fs.joinpath(srv_tsdk, "tsserver.js"),
  srv_cfg and vim.inspect(srv_cfg.init_options)
)
check(
  "服务器旁边解析到 enable 一次 ts_ls",
  #enable_calls == 1 and enable_calls[1] == "ts_ls",
  vim.inspect(enable_calls)
)

-- ④ 都找不到：不拦截错误，照常 enable 但不注入 tsserver（由语言服务器自己报错）。
local bare_bin = vim.fs.joinpath(bare, "typescript-language-server")
write_exe(bare_bin)
edit(vim.fs.joinpath(bare, "Empty.ts"))
reset_lsp_config("ts_ls")
enable_calls = {}
notify_calls = {}
local ok_none = pcall(native.setup, { ts_ls = { cmd = { bare_bin } } })
check("找不到 tsdk 时不抛错", ok_none)
check("找不到 tsdk 时仍写 vim.lsp.config", vim.lsp.config.ts_ls ~= nil)
check(
  "找不到 tsdk 时仍 enable 一次 ts_ls",
  #enable_calls == 1 and enable_calls[1] == "ts_ls",
  vim.inspect(enable_calls)
)
check(
  "找不到 tsdk 时状态是 enabled",
  native.state.ts_ls == "enabled",
  vim.inspect(native.state)
)
check(
  "找不到 tsdk 时不注入 tsserver.fallbackPath",
  vim.lsp.config.ts_ls ~= nil
    and fallback_path(vim.lsp.config.ts_ls) == nil
    and vim.lsp.config.ts_ls.init_options == nil,
  vim.lsp.config.ts_ls and vim.inspect(vim.lsp.config.ts_ls.init_options)
)
check(
  "找不到 tsdk 时插件不 notify（错误由服务器报）",
  #notify_calls == 0,
  vim.inspect(notify_calls)
)
vim.bo.filetype = "typescript"
check("缺 tsdk 打开 .ts 插件不提示", #notify_calls == 0, vim.inspect(notify_calls))
local ts_hint = native.hint("typescript") or ""
check("hint 只说已启用", ts_hint == "ts_ls 已启用", ts_hint)

-- ⑤ 用户显式给 tsserver.path / fallbackPath：原样保留，不因主机没装 typescript 被跳过。
local custom_path = vim.fs.joinpath(scratch, "custom", "tsserver.js")
edit(vim.fs.joinpath(bare, "Explicit.ts"))
reset_lsp_config("ts_ls")
enable_calls = {}
notify_calls = {}
native.setup({
  ts_ls = {
    cmd = { bare_bin },
    init_options = { tsserver = { path = custom_path, logDirectory = "/tmp/ts-log" } },
  },
})
local path_cfg = vim.lsp.config.ts_ls
check("用户显式给了 tsserver.path 时仍 enable", path_cfg ~= nil and #enable_calls == 1)
check(
  "用户给的 tsserver.path 不被改写",
  path_cfg ~= nil and vim.tbl_get(path_cfg.init_options or {}, "tsserver", "path") == custom_path,
  path_cfg and vim.inspect(path_cfg.init_options)
)
check(
  "显式给 tsserver.path 时不注入 fallbackPath",
  path_cfg ~= nil and fallback_path(path_cfg) == nil,
  path_cfg and vim.inspect(path_cfg.init_options)
)
check(
  "用户其余的 tsserver 配置保留",
  path_cfg ~= nil
    and vim.tbl_get(path_cfg.init_options or {}, "tsserver", "logDirectory") == "/tmp/ts-log",
  path_cfg and vim.inspect(path_cfg.init_options)
)

local custom_fallback = vim.fs.joinpath(scratch, "custom", "fallback-tsserver.js")
reset_lsp_config("ts_ls")
enable_calls = {}
native.setup({
  ts_ls = {
    cmd = { bare_bin },
    init_options = { tsserver = { fallbackPath = custom_fallback } },
  },
})
local fallback_cfg = vim.lsp.config.ts_ls
check(
  "用户显式给了 tsserver.fallbackPath 时原样保留",
  fallback_cfg ~= nil and fallback_path(fallback_cfg) == custom_fallback,
  fallback_cfg and vim.inspect(fallback_cfg.init_options)
)
check(
  "用户显式给了 tsserver.fallbackPath 时仍 enable",
  #enable_calls == 1 and enable_calls[1] == "ts_ls",
  vim.inspect(enable_calls)
)

reset_lsp_config("ts_ls")
vim.lsp.enable = orig_enable
vim.notify = orig_notify

if #failures > 0 then
  print(("\nFAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("\nPASSED")
os.exit(0)
