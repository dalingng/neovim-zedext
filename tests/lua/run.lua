-- Lua 侧 headless 测试：不依赖 plenary，直接跑 `nvim --headless -l tests/lua/run.lua`。
-- 覆盖：列表渲染、install 失败提示、resolved -> vim.lsp.config 映射（cmd/args/env/
-- init_options/workspace_configuration）、settings 透传与深合并、默认键位、enable 对已开
-- buffer 生效、撞车 warn、enabled.json、三种解析失败提示、refresh 清缓存。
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

--- 清掉 vim.lsp.config 的一条配置：0.11 存在裸表里，0.12 存在 `_configs`（rawset 清不掉，
--- 只清裸表会让后面的 enable 误判成「已存在配置」）。两处都清，并让已解析缓存失效。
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

local fake = root .. "/tests/lua/fake-zdext"
check("假 CLI 可执行", vim.fn.executable(fake) == 1, fake)

vim.cmd("runtime! plugin/zedext.lua")
check(":ZedExt 命令已注册", vim.fn.exists(":ZedExt") == 2)

local zedext = require("zedext")
local data_dir = vim.fn.tempname() .. "/zedext"
zedext.setup({
  bin = fake,
  data_dir = data_dir,
  conflict = "warn",
  lsp_autostart = false,
})

-- 默认键位：setup 里建立；keymaps=false 关闭（并清掉先前建的），再次 setup 恢复。
local zx = vim.fn.maparg("<leader>zx", "n", false, true)
check(
  "setup 建出 <leader>zx 且带 desc",
  type(zx) == "table" and (zx.desc or ""):find("zedext") ~= nil,
  vim.inspect(zx)
)
check(
  "<leader>zr / <leader>zh 也建了",
  vim.fn.maparg("<leader>zr", "n") ~= "" and vim.fn.maparg("<leader>zh", "n") ~= ""
)
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, keymaps = false })
check("keymaps=false 时不建（旧键位也清掉）", vim.fn.maparg("<leader>zx", "n") == "")
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
check("再次 setup 恢复默认键位", vim.fn.maparg("<leader>zx", "n") ~= "")

local exts = zedext.list_extensions()
check(
  "list 返回两条（demo + rejected 负例）",
  exts ~= nil and #exts == 2 and exts[1].id == "demo" and exts[2].status == "rejected"
)

-- :ZedExt 列表可见（stub vim.ui.select）
local captured
local orig_select = vim.ui.select
vim.ui.select = function(items, opts)
  captured = { items = items, prompt = opts.prompt }
end
vim.cmd("ZedExt")
check(
  ":ZedExt 列表可见且带 pending / rejected 标记",
  captured ~= nil
    and #captured.items == 2
    and captured.items[1].text:find("未准入") ~= nil
    and captured.items[2].text:find("ABI 不兼容") ~= nil,
  captured and captured.items[2] and captured.items[2].text
)
vim.ui.select = orig_select

-- enable：resolved -> vim.lsp.config 映射
local orig_lsp_enable = vim.lsp.enable
vim.lsp.enable = function() end
local ok = zedext.enable("demo")
local cfg = vim.lsp.config["zedext-demo"]
check("enable 成功", ok == true)
check(
  "cmd = command + args",
  cfg ~= nil and vim.deep_equal(cfg.cmd, { "/usr/local/bin/demo_ls", "--stdio" }),
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 映射", cfg ~= nil and vim.deep_equal(cfg.filetypes, { "demo" }))
check("init_options 映射", cfg ~= nil and cfg.init_options ~= nil and cfg.init_options.a == 1)
check(
  "settings 来自 workspace_configuration",
  cfg ~= nil and cfg.settings ~= nil and cfg.settings.b == 2
)
check("env 列表转 map", cfg ~= nil and cfg.env ~= nil and cfg.env.DEMO == "1")
check("enabled.json 已记录", zedext.is_enabled("demo") == true)

-- 撞车 warn：用户已有配置不覆盖
rawset(vim.lsp.config, "zedext-demo", { cmd = { "user_ls" } })
local notified = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
  notified[#notified + 1] = { msg = msg, level = level }
end
ok = zedext.enable("demo")
check(
  "撞车 warn 不覆盖用户配置",
  ok == false and vim.lsp.config["zedext-demo"].cmd[1] == "user_ls"
)
check(
  "撞车有 warn 提示",
  #notified > 0 and notified[#notified].level == vim.log.levels.WARN,
  notified[#notified] and notified[#notified].msg
)
reset_lsp_config("zedext-demo")
notified = {}

-- conflict=skip 也跳过
zedext.setup({ bin = fake, data_dir = data_dir, conflict = "skip", lsp_autostart = false })
rawset(vim.lsp.config, "zedext-demo", { cmd = { "user_ls" } })
ok = zedext.enable("demo")
check("conflict=skip 跳过", ok == false)
reset_lsp_config("zedext-demo")
zedext.setup({ bin = fake, data_dir = data_dir, conflict = "warn", lsp_autostart = false })

-- install 失败：非 0 退出码 -> notify 错误
vim.env.FAKE_INSTALL_EXIT = "1"
ok = zedext.install("demo")
check("install 失败返回 false", ok == false)
check(
  "install 失败有 error 级 notify",
  #notified > 0 and notified[#notified].level == vim.log.levels.ERROR,
  notified[#notified] and notified[#notified].msg
)
vim.env.FAKE_INSTALL_EXIT = nil
notified = {}

-- refresh 清空 resolve 缓存（enable 已解析过一次）
local cleared = zedext.refresh()
check("refresh 返回被清掉的条数", cleared == 1, tostring(cleared))

-- settings：enable(id, {settings = ...}) 透传给 resolve 子进程；扩展模板作基底，
-- 用户手写的 settings 深合并覆盖它，最终落进 vim.lsp.config.settings。
local settings_log = vim.fn.tempname()
vim.env.FAKE_SETTINGS_LOG = settings_log
ok = zedext.enable("demo", { settings = { demo = { fromUser = true, b = 3 } } })
cfg = vim.lsp.config["zedext-demo"]
check("带 settings 的 enable 成功", ok == true)
check(
  "扩展模板进 vim.lsp.config.settings",
  cfg ~= nil and cfg.settings.demo.fromExtension == true
)
check("用户 settings 覆盖扩展模板", cfg ~= nil and cfg.settings.demo.b == 3)
check("用户 settings 的键也落进 settings", cfg ~= nil and cfg.settings.demo.fromUser == true)

local logged = table.concat(vim.fn.readfile(settings_log), "\n")
local log_ok, log_data = pcall(vim.json.decode, logged)
check(
  "settings 从 Lua 传到 resolve 子进程",
  log_ok
    and type(log_data) == "table"
    and log_data.demo
    and log_data.demo.fromUser == true
    and log_data.demo.b == 3,
  logged
)
vim.env.FAKE_SETTINGS_LOG = nil

-- 换 settings 必须重新解析（缓存 key 含 settings）。
zedext.refresh()
local first = zedext.resolve("demo", nil, { demo = { v = 1 } })
local second = zedext.resolve("demo", nil, { demo = { v = 2 } })
check(
  "settings 参与 resolve 缓存 key",
  first ~= nil and second ~= nil and not rawequal(first, second)
)
check(
  "同 settings 命中同一份缓存",
  rawequal(zedext.resolve("demo", nil, { demo = { v = 2 } }), second)
)

-- enable 对「已打开」的 buffer 生效：先用真文件开 buffer、不要重新 :e，再 enable，
-- 断言客户端已经 attach。LSP 用 fake-lsp.js 起真进程，不依赖系统 LSP。
local lsp_dir = vim.fn.tempname()
vim.fn.mkdir(lsp_dir, "p")
local fake_lsp = vim.fs.joinpath(lsp_dir, "fake_lsp")
vim.fn.writefile({
  "#!/bin/sh",
  ("exec %s %s"):format(
    vim.fn.exepath("node"),
    vim.fs.joinpath(root, "tests", "lua", "fake-lsp.js")
  ),
}, fake_lsp)
vim.fn.setfperm(fake_lsp, "rwxr-xr-x")
local demo_dir = vim.fn.tempname()
vim.fn.mkdir(demo_dir, "p")
local demo_file = vim.fs.joinpath(demo_dir, "open.demo")
vim.fn.writefile({ "hello" }, demo_file)
vim.cmd("edit " .. vim.fn.fnameescape(demo_file))
vim.bo.filetype = "demo"
local open_buf = vim.api.nvim_get_current_buf()

reset_lsp_config("zedext-demo")
vim.lsp.enable = orig_lsp_enable
vim.env.FAKE_RESOLVE_COMMAND = fake_lsp
vim.env.FAKE_LSP_LOG = vim.fs.joinpath(lsp_dir, "fake-lsp.log")
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = true, conflict = "warn" })
ok = zedext.enable("demo")
local attached = vim.wait(5000, function()
  return #vim.lsp.get_clients({ bufnr = open_buf, name = "zedext-demo" }) > 0
end, 50)
check("enable 对已打开的 buffer 生效（不必重新 :e）", ok == true and attached)

local gd_map = vim.fn.maparg("gd", "n", false, true)
check(
  "真客户端 attach 后 gd 是 buffer-local 映射且带 desc",
  type(gd_map) == "table" and gd_map.buffer == 1 and (gd_map.desc or ""):find("zedext") ~= nil,
  vim.inspect(gd_map)
)

for _, client in ipairs(vim.lsp.get_clients({ name = "zedext-demo" })) do
  client:stop()
end
vim.lsp.enable("zedext-demo", false)
reset_lsp_config("zedext-demo")
vim.cmd("bwipeout! " .. open_buf)
vim.env.FAKE_RESOLVE_COMMAND = nil
vim.env.FAKE_LSP_LOG = nil
vim.lsp.enable = function() end
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, conflict = "warn" })

-- 三种失败各给人话提示
local function enable_error(kind)
  vim.env.FAKE_RESOLVE_ERROR = kind
  notified = {}
  local result = zedext.enable("demo")
  vim.env.FAKE_RESOLVE_ERROR = nil
  return result, notified[#notified] and notified[#notified].msg or ""
end

local result, msg = enable_error("unsupported_abi")
check(
  "unsupported_abi 时 enable 失败并提示 ABI 未适配",
  result == false and msg:find("ABI 未适配") ~= nil,
  msg
)
result, msg = enable_error("requires_download")
check(
  "requires_download 时提示需手动装 LSP",
  result == false and msg:find("自动下载 LSP") ~= nil and msg:find("demo_ls") ~= nil,
  msg
)
result, msg = enable_error("lsp_missing")
check(
  "lsp_missing 时提示找不到可执行文件",
  result == false and msg:find("找不到 LSP") ~= nil and msg:find("demo_ls") ~= nil,
  msg
)
result, msg = enable_error("host_failed")
check(
  "host_failed 时带上扩展抛回的原因（不只回错误码）",
  result == false and msg:find("宿主解析失败") ~= nil and msg:find("boom") ~= nil,
  msg
)

-- 列表渲染：supported 要能一眼看出「已验证」，其余状态不加这句。
local list = require("zedext.list")
local supported_text = list.format_extension({
  id = "toml",
  name = "TOML",
  version = "1.1.0",
  status = "supported",
})
check(
  "supported 标注为（已验证）",
  supported_text:find("已验证") ~= nil and supported_text:find("未准入") == nil,
  supported_text
)

-- LSP 键位：LspAttach 后只给 zdext-* 客户端建 buffer-local 映射；不覆盖用户映射；
-- keymaps.lsp / keymaps=false 两级开关。
local keymaps = require("zedext.keymaps")

local function maparg_buf(bufnr, lhs)
  local found = {}
  vim.api.nvim_buf_call(bufnr, function()
    found = vim.fn.maparg(lhs, "n", false, true)
  end)
  return found
end

zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, conflict = "warn" })
local kb1 = vim.api.nvim_create_buf(false, true)
keymaps.attach(kb1, { name = "zedext-demo", id = 1 })
local gd_one = maparg_buf(kb1, "gd")
check(
  "attach 后 5 条 buffer-local 映射存在且带 desc",
  gd_one.desc == "zedext: 跳到定义"
    and maparg_buf(kb1, "gD").desc == "zedext: 跳到声明"
    and maparg_buf(kb1, "K").desc == "zedext: 悬浮文档"
    and maparg_buf(kb1, "gl").desc == "zedext: 诊断浮窗"
    and maparg_buf(kb1, "<C-s>").desc == "zedext: 函数签名",
  vim.inspect(gd_one)
)
check(
  "LSP 映射只作用于该 buffer",
  gd_one.buffer == 1 and vim.fn.maparg("gd", "n", false, true).buffer ~= 1,
  vim.inspect(gd_one)
)

local kb2 = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_call(kb2, function()
  vim.keymap.set("n", "gd", function() end, { buffer = kb2, desc = "user gd" })
end)
keymaps.attach(kb2, { name = "zedext-demo", id = 2 })
check(
  "用户已有的 gd 不被覆盖",
  maparg_buf(kb2, "gd").desc == "user gd",
  vim.inspect(maparg_buf(kb2, "gd"))
)
check(
  "用户 gd 存在时其它 4 条照样建",
  maparg_buf(kb2, "K").desc == "zedext: 悬浮文档"
)

zedext.setup({
  bin = fake,
  data_dir = data_dir,
  lsp_autostart = false,
  keymaps = { lsp = false },
  conflict = "warn",
})
local kb3 = vim.api.nvim_create_buf(false, true)
keymaps.attach(kb3, { name = "zedext-demo", id = 3 })
check("keymaps.lsp=false 时不建 LSP 键位", next(maparg_buf(kb3, "gd")) == nil)
check("keymaps.lsp=false 时 .ZedExt 三条仍在", vim.fn.maparg("<leader>zx", "n") ~= "")

zedext.setup({
  bin = fake,
  data_dir = data_dir,
  lsp_autostart = false,
  keymaps = false,
  conflict = "warn",
})
local kb4 = vim.api.nvim_create_buf(false, true)
keymaps.attach(kb4, { name = "zedext-demo", id = 4 })
check("keymaps=false 时不建 LSP 键位", next(maparg_buf(kb4, "gd")) == nil)

zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, conflict = "warn" })
for _, created_buf in ipairs({ kb1, kb2, kb3, kb4 }) do
  pcall(vim.api.nvim_buf_delete, created_buf, { force = true })
end

-- disable
zedext.disable("demo")
check("disable 清除 enabled 状态", zedext.is_enabled("demo") == false)

-- 自动启用：setup 装 FileType autocmd，按白名单 supported 扩展的 filetypes 懒加载。
-- FAKE_LIST_JSON 提供 supported 扩展（默认夹具只有 pending/rejected）；
-- FAKE_CALL_LOG 数 resolve 次数，断言每个扩展每会话最多解析一次、无关 filetype 不解析。
local auto_dir = vim.fn.tempname()
local auto_log = vim.fn.tempname()
vim.fn.writefile({}, auto_log)
vim.env.FAKE_CALL_LOG = auto_log
vim.env.FAKE_LIST_JSON = vim.json.encode({
  {
    id = "php",
    name = "PHP",
    version = "0.5.4",
    abi = "0.7.0",
    archive_sha256 = "",
    status = "supported",
    capabilities = { "lsp" },
    language_servers = { "intelephense" },
    needs_lsp_binary = "intelephense",
    known_limits = {},
    host_imports = {},
    filetypes = { PHP = "php" },
  },
  {
    id = "toml",
    name = "TOML",
    version = "1.1.0",
    abi = "0.7.0",
    archive_sha256 = "",
    status = "supported",
    capabilities = { "lsp" },
    language_servers = { "taplo" },
    needs_lsp_binary = "taplo",
    known_limits = {},
    host_imports = {},
    filetypes = { TOML = "toml" },
  },
  {
    id = "lua",
    name = "Lua",
    version = "0.1.11",
    abi = "0.7.0",
    archive_sha256 = "",
    status = "pending",
    capabilities = { "lsp" },
    language_servers = { "lua-language-server" },
    needs_lsp_binary = "lua-language-server",
    known_limits = {},
    host_imports = {},
    filetypes = { Lua = "lua" },
  },
})

local function resolve_ids()
  local ids = {}
  for _, line in ipairs(vim.fn.readfile(auto_log)) do
    local id = line:match("^resolve (%S+)")
    if id then
      ids[#ids + 1] = id
    end
  end
  return ids
end

zedext.setup({ bin = fake, data_dir = auto_dir, lsp_autostart = false, conflict = "warn" })
zedext.refresh() -- 重建索引（此前已按默认夹具构建过空索引）

local auto_files = vim.fn.tempname()
vim.fn.mkdir(auto_files, "p")

local function open_with_ft(name, ft)
  local path = vim.fs.joinpath(auto_files, name)
  vim.fn.writefile({ "x" }, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  vim.bo.filetype = ft
end

open_with_ft("a.php", "php")
check(
  "打开 a.php 只解析一次 php",
  vim.deep_equal(resolve_ids(), { "php" }),
  vim.inspect(resolve_ids())
)

open_with_ft("b.toml", "toml")
check(
  "再打开 b.toml 多解析一次 toml",
  vim.deep_equal(resolve_ids(), { "php", "toml" }),
  vim.inspect(resolve_ids())
)

open_with_ft("c.txt", "text")
check("没有扩展认领的 c.txt 不解析", #resolve_ids() == 2, vim.inspect(resolve_ids()))

open_with_ft("d.php", "php")
check("同扩展的第二个文件不重复解析", #resolve_ids() == 2, vim.inspect(resolve_ids()))

open_with_ft("f.lua", "lua")
check(
  "pending 的 lua 不会被自动启用",
  #resolve_ids() == 2 and vim.lsp.config["zedext-lua"] == nil,
  vim.inspect(resolve_ids())
)

zedext.setup({
  bin = fake,
  data_dir = auto_dir,
  lsp_autostart = false,
  auto_enable = false,
  conflict = "warn",
})
open_with_ft("e.php", "php")
check(
  "auto_enable=false 时打开 e.php 不解析、无客户端",
  #resolve_ids() == 2 and #vim.lsp.get_clients({ name = "zedext-php" }) == 0
)

vim.cmd("bwipeout!")
vim.env.FAKE_CALL_LOG = nil
vim.env.FAKE_LIST_JSON = nil
reset_lsp_config("zedext-php")
reset_lsp_config("zedext-toml")
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, conflict = "warn" })

vim.lsp.enable = orig_lsp_enable
vim.notify = orig_notify

-- 残留检查：测试脚本内所有 CLI 都是同步 wait，不应有存活 job。
local procs = vim.system({ "pgrep", "-f", "fake-zdext" }, { text = true }):wait()
check("无残留 fake-zdext 进程", procs.code == 1, procs.stdout)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
