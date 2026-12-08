-- Lua 侧 headless 测试：不依赖 plenary，直接跑 `nvim --headless -l tests/lua/run.lua`。
-- 覆盖：列表渲染、install 失败提示、resolved -> vim.lsp.config 映射（cmd/args/env/
-- init_options/workspace_configuration）、settings 透传与深合并、默认键位、enable 对已开
-- buffer 生效、撞车 warn、enabled.json、三种解析失败提示、refresh 清缓存、选择器后端与
-- 内置浮窗（过滤 / 导航 / 选中 / 取消 / 缺插件回退）。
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

local fake = root .. "/tests/lua/fake-zedext"
check("假 CLI 可执行", vim.fn.executable(fake) == 1, fake)

vim.cmd("runtime! plugin/zedext.lua")
check(":ZedExt 命令已注册", vim.fn.exists(":ZedExt") == 2)

local zedext = require("zedext")
-- 默认值（native / colors 默认开）由 tests/lua/defaults.lua 钉死；这套测试验的是各处功能，
-- 一律把这两个默认开项关掉，免得机器上装了 gopls / Zed 主题时行为跟着机器变。
local config = require("zedext.config")
config.defaults.native = false
config.defaults.colors = false
-- 文案断言按中文写：这套测试反复 setup()，每次都按 config.lang（默认 auto）重判语言，
-- 所以钉住环境变量（双语覆盖与语言检测在 tests/lua/gettext.lua）。
vim.env.LANGUAGE = "zh_CN"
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
  "list 返回两条（demo + broken 负例）",
  exts ~= nil and #exts == 2 and exts[1].id == "demo" and exts[2].status == "broken"
)

-- :ZedExt / :ZedExt install 打开安装窗口（分类 / 输入过滤 / 已装筛选在
-- e2e-install-window.lua 里细测）；这里只验契约：开窗、行文案带 parsable / incompatible 标记。
local orig_select = vim.ui.select
vim.env.FAKE_CATALOG_JSON = vim.json.encode({
  extensions = {
    {
      id = "demo",
      name = "Demo",
      version = "0.1.0",
      abi = "0.7.0",
      categories = { "language" },
      installed = false,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "olddemo",
      name = "Old Demo",
      version = "0.0.1",
      abi = "0.0.6",
      categories = { "language" },
      installed = false,
      status = "incompatible",
      reason = vim.NIL,
    },
  },
})
local window = require("zedext.install_window").open()
check(
  ":ZedExt 打开安装窗口（editor 相对浮窗）",
  window ~= nil and vim.api.nvim_win_get_config(window.win).relative == "editor",
  window and vim.inspect(vim.api.nvim_win_get_config(window.win))
)
-- #71 的回归判据：安装窗口里打字不该弹补全（候选来自 buffer 单词那种）。
if window then
  local opt = {
    complete = vim.bo[window.buf].complete,
    completeopt = vim.bo[window.buf].completeopt,
    autocomplete = vim.fn.exists("+autocomplete") == 1 and vim.bo[window.buf].autocomplete or "n/a",
  }
  check(
    "安装窗口 buffer 关掉补全触发",
    opt.complete == "" and opt.completeopt == "" and opt.autocomplete ~= true,
    vim.inspect(opt)
  )
end
local rows = window and window.labels() or {}
check(
  "窗口行文案带 parsable / incompatible 标记",
  #rows == 2
    and rows[1]:find("可解析", 1, true) ~= nil
    and rows[2]:find("ABI 不兼容", 1, true) ~= nil,
  vim.inspect(rows)
)
if window then
  window.close()
end
vim.env.FAKE_CATALOG_JSON = nil
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })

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

local info_line = require("zedext.info").line(open_buf)
check(
  ":ZedExt info 报出命中的已装扩展与已 attach 的客户端",
  info_line:find("zedext%-demo") ~= nil and info_line:find("LSP: zedext%-demo") ~= nil,
  info_line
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

-- 列表渲染：parsable 标「可解析」，language-only 标「纯语法」，broken 标「不可用」并归红。
local list = require("zedext.list")
local parsable_text = list.format_extension({
  id = "toml",
  name = "TOML",
  version = "1.1.0",
  status = "parsable",
})
check(
  "parsable 标注为（可解析）",
  parsable_text:find("可解析", 1, true) ~= nil,
  parsable_text
)
local syntax_text = list.format_extension({
  id = "sql",
  name = "SQL",
  version = "0.0.1",
  status = "language-only",
})
check(
  "language-only 标注为（纯语法，无 LSP）",
  syntax_text:find("纯语法", 1, true) ~= nil,
  syntax_text
)
check(
  "broken 是红色分组且标注不可用",
  list.describe({ id = "x", status = "broken" }).bad == true
    and list.format_extension({ id = "x", status = "broken" }):find("不可用", 1, true) ~= nil
)
check("parsable 不是红色分组", list.describe({ id = "x", status = "parsable" }).bad == false)

-- LSP 键位：LspAttach 后只给 zedext-* 客户端建 buffer-local 映射；不覆盖用户映射；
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

-- 自动启用：setup 装 FileType autocmd，按已装 parsable 扩展的 filetypes 懒加载。
-- FAKE_LIST_JSON 提供 parsable 扩展（默认夹具是 parsable/broken）；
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
    status = "parsable",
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
    status = "parsable",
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

-- 选择器：后端解析、内置浮窗（过滤 / 导航 / 选中 / 取消）、缺插件回退
local picker = require("zedext.picker")
local auto_backend = picker.resolve(nil)
check(
  "自动模式选到内置浮窗（本机没装 telescope/fzf-lua/snacks）",
  auto_backend == "builtin",
  auto_backend
)
check("可强制 ui_select 后端", picker.resolve("ui_select") == "ui_select")

local saved_notify = vim.notify
local warns = {}
vim.notify = function(message, level)
  warns[#warns + 1] = { msg = message, level = level }
end
local bogus = picker.resolve("telescope_typo")
check(
  "未知 picker 配置 warn 一次并回落到自动选择",
  bogus == "builtin" and #warns == 1 and warns[1].level == vim.log.levels.WARN,
  vim.inspect(warns)
)

local demo_items = {
  { id = "toml", label = "toml (TOML) 1.1.0 · supported（已验证）" },
  { id = "php", label = "php (PHP) 0.5.4 · supported（已验证）" },
  { id = "ruby", label = "ruby (Ruby) 0.16.22 · supported（已验证）" },
}
local function format_item(item)
  return item.label
end

local chosen = "unset"
local handle = picker.builtin(demo_items, {
  prompt = "Zed 扩展（已装）",
  format_item = format_item,
}, function(choice)
  chosen = choice
end)
local win_config = vim.api.nvim_win_get_config(handle.win)
check(
  "内置浮窗是编辑器相对的浮窗",
  win_config.relative == "editor" and vim.api.nvim_win_is_valid(handle.win),
  vim.inspect(win_config)
)
do
  local opt = {
    complete = vim.bo[handle.buf].complete,
    completeopt = vim.bo[handle.buf].completeopt,
    autocomplete = vim.fn.exists("+autocomplete") == 1 and vim.bo[handle.buf].autocomplete or "n/a",
  }
  check(
    "内置浮窗（能打字的输入框）关掉补全触发",
    opt.complete == "" and opt.completeopt == "" and opt.autocomplete ~= true,
    vim.inspect(opt)
  )
end
check("一开始列出全部条目", handle.count() == 3, vim.inspect(handle.labels()))
handle.set_query("php")
check(
  "输入过滤后只剩命中的一条",
  handle.count() == 1 and handle.current().id == "php",
  vim.inspect(handle.labels())
)
handle.set_query("")
check("清空输入恢复全部", handle.count() == 3)
handle.move(1)
check("↓ 下移一位", handle.current().id == "php")
handle.move(-1)
handle.move(-1)
check("↑ 到顶后回绕到最后一条", handle.current().id == "ruby", handle.current().id)
handle.set_query("ruby")
handle.confirm()
check(
  "<CR> 选中当前条目",
  type(chosen) == "table" and chosen.id == "ruby",
  vim.inspect(chosen)
)
check("确认后浮窗关闭", vim.api.nvim_win_is_valid(handle.win) == false)

local cancelled = "unset"
local handle2 = picker.builtin(
  demo_items,
  { prompt = "取消", format_item = format_item },
  function(choice)
    cancelled = choice
  end
)
handle2.set_query("zzz")
check(
  "无匹配时条目数为 0 且没有当前项",
  handle2.count() == 0 and handle2.current() == nil
)
handle2.cancel()
check(
  "取消回调 nil 并关窗",
  cancelled == nil and vim.api.nvim_win_is_valid(handle2.win) == false
)

-- 按键路径：headless 进不了插入模式，但普通模式下的映射同样能驱动浮窗
local esc_cancelled = "unset"
local handle4 = picker.builtin(
  demo_items,
  { prompt = "按键", format_item = format_item },
  function(choice)
    esc_cancelled = choice
  end
)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
check(
  "<Esc> 关闭浮窗且回调收到 nil",
  esc_cancelled == nil and vim.api.nvim_win_is_valid(handle4.win) == false
)

-- 模拟「在输入行打字」：直接改缓冲区首行再触发读回
local typed
local handle5 = picker.builtin(
  demo_items,
  { prompt = "打字", format_item = format_item },
  function(choice)
    typed = choice
  end
)
vim.api.nvim_buf_set_lines(handle5.buf, 0, 1, false, { "php" })
handle5.read_query()
check(
  "从输入行读回查询后同样过滤",
  handle5.count() == 1 and handle5.current().id == "php",
  vim.inspect(handle5.labels())
)
handle5.cancel()
check("打字用例取消后回调收到 nil", typed == nil)

-- 条目多于窗口高度：只渲染可见行，滚到最后一条也不掉出窗口
local many = {}
for i = 1, 20 do
  many[i] = { id = ("e%02d"):format(i), label = ("扩展 %02d"):format(i) }
end
local handle3 = picker.builtin(
  many,
  { prompt = "多条", format_item = format_item },
  function() end
)
local rendered = vim.api.nvim_buf_get_lines(handle3.buf, 1, -1, false)
check(
  "条目多于窗口高度时只渲染可见行",
  #rendered == 11 and handle3.count() == 20,
  ("渲染 %d 行 / 共 %d 条"):format(#rendered, handle3.count())
)
handle3.move(-1) -- 从第 1 条回绕到最后一条
local tail = vim.api.nvim_buf_get_lines(handle3.buf, 1, -1, false)
--- 0.12 会把浮窗 title 归一成 { {文本, hl}, ... }，两种形状都要能读
local function title_text(title)
  if type(title) == "string" then
    return title
  end
  local parts = {}
  for _, part in ipairs(type(title) == "table" and title or {}) do
    parts[#parts + 1] = type(part) == "table" and part[1] or part
  end
  return table.concat(parts)
end
local title = title_text(vim.api.nvim_win_get_config(handle3.win).title)
check(
  "滚到最后一条仍在可见范围内且标题标出进度",
  tail[#tail]:find("扩展 20") ~= nil
    and handle3.current().id == "e20"
    and title:find("20/20") ~= nil,
  ("末行=%s 标题=%s"):format(tail[#tail], title)
)
handle3.cancel()

-- 强制一个没装的后端：报错要吞掉并回退内置浮窗
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, picker = "telescope" })
warns = {}
local fell_back = "unset"
local used, fallback_handle = picker.select(demo_items, {
  prompt = "回退测试",
  format_item = format_item,
}, function(choice)
  fell_back = choice
end)
check(
  "强制未安装的 telescope 回退内置浮窗并 warn",
  used == "builtin"
    and #warns == 1
    and warns[1].level == vim.log.levels.WARN
    and vim.api.nvim_win_is_valid(fallback_handle.win),
  vim.inspect(warns)
)
fallback_handle.cancel()
check("回退得到的内置浮窗可正常取消", fell_back == nil)

-- 显式 ui_select 后端要真的调 vim.ui.select
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false, picker = "ui_select" })
local ui_picked = "unset"
vim.ui.select = function(items, _opts, on_choice)
  on_choice(items[2])
end
local ui_backend = picker.select(
  demo_items,
  { prompt = "ui", format_item = format_item },
  function(item)
    ui_picked = item
  end
)
check(
  "picker = ui_select 时走 vim.ui.select",
  ui_backend == "ui_select" and type(ui_picked) == "table" and ui_picked.id == "php",
  vim.inspect(ui_picked)
)
vim.ui.select = orig_select
vim.notify = saved_notify

-- 不带 picker 的 setup 要回到自动选择（不粘住上一次的强制值）
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
check(
  "重新 setup 后 picker 回到自动（nil）",
  require("zedext.config").options.picker == nil
)

-- 原生语言预设（native.lua）与 :ZedExt info（info.lua）
local native = require("zedext.native")
local info = require("zedext.info")
local orig_enable_native = vim.lsp.enable
local enable_calls = {}
vim.lsp.enable = function(name, flag)
  enable_calls[#enable_calls + 1] = { name = name, flag = flag }
end
local native_notify = {}
vim.notify = function(message, level)
  native_notify[#native_notify + 1] = { msg = message, level = level }
end
local function base_opts(extra)
  local opts = {
    bin = fake,
    data_dir = data_dir,
    lsp_autostart = false,
    auto_enable = false,
  }
  return vim.tbl_extend("force", opts, extra or {})
end

-- ① 没配 native（本测试把默认值关掉了，真实默认 true 由 defaults.lua 钉）：
-- 一个预设都不注册
reset_lsp_config("gopls")
enable_calls = {}
zedext.setup(base_opts())
check("没配 native 时不注册 gopls", vim.lsp.config.gopls == nil)
check("没配 native 时不调 vim.lsp.enable", #enable_calls == 0, vim.inspect(enable_calls))

-- ② 按语言名挑 + 覆盖 cmd（用 sh 当替身，没装 gopls 的机器也能断言）
reset_lsp_config("gopls")
enable_calls = {}
zedext.setup(base_opts({ native = { go = { cmd = { "sh" } } } }))
local gopls_cfg = vim.lsp.config.gopls
check(
  "native = { go = ... } 按语言名注册 gopls，cmd 用覆盖值",
  gopls_cfg ~= nil and vim.deep_equal(gopls_cfg.cmd, { "sh" }),
  gopls_cfg and vim.inspect(gopls_cfg.cmd)
)
check(
  "预设的 filetypes 一起写进配置",
  gopls_cfg ~= nil and vim.deep_equal(gopls_cfg.filetypes, { "go", "gomod", "gowork", "gotmpl" }),
  gopls_cfg and vim.inspect(gopls_cfg.filetypes)
)
check(
  "注册后调用了 vim.lsp.enable(gopls)",
  #enable_calls == 1 and enable_calls[1].name == "gopls",
  vim.inspect(enable_calls)
)
check("没挑的预设不注册", vim.lsp.config.rust_analyzer == nil)
check("没挑的预设状态标成 disabled", native.state.rust_analyzer == "disabled")

-- ③ 用户已有同名配置：不覆盖、不 enable
reset_lsp_config("gopls")
rawset(vim.lsp.config, "gopls", { cmd = { "user_gopls" } })
enable_calls = {}
zedext.setup(base_opts({ native = { gopls = { cmd = { "sh" } } } }))
check(
  "用户已有 gopls 配置时不覆盖也不 enable",
  vim.lsp.config.gopls.cmd[1] == "user_gopls"
    and #enable_calls == 0
    and native.state.gopls == "user-config",
  vim.inspect({ cmd = vim.lsp.config.gopls and vim.lsp.config.gopls.cmd, calls = enable_calls })
)
reset_lsp_config("gopls")

-- ② 补：native = true 时本机装了的那几个都注册（没装就跳过，CI 上不能假红）。
-- vue_ls 还要本机找得到 typescript（tsdk），找不到就不启用；这条由 native-vue.lua 专门验。
local function expect_enabled(preset)
  local argv = native.resolve_cmd(preset)
  if argv == nil then
    argv = preset.cmds and preset.cmds[1] or { "" }
  end
  if vim.fn.executable(argv[1]) ~= 1 then
    return false
  end
  return not preset.needs_tsdk or native.find_tsdk(argv) ~= nil
end

local expected_native = {}
enable_calls = {}
zedext.setup(base_opts({ native = true }))
for name, preset in pairs(native.PRESETS) do
  if expect_enabled(preset) then
    expected_native[#expected_native + 1] = name
    if vim.lsp.config[name] == nil then
      check(("native = true 时注册了本机已装的 %s"):format(name), false, name)
    end
  end
end
check(
  "native = true 注册的预设数 = 本机已装且能启用的数",
  #enable_calls == #expected_native,
  ("预期 %d，enable 调用 %d"):format(#expected_native, #enable_calls)
)
local missing_bad = {}
for name, preset in pairs(native.PRESETS) do
  if not expect_enabled(preset) then
    local state = native.state[name] or ""
    if state:match("^missing:") == nil then
      missing_bad[#missing_bad + 1] = name .. "=" .. state
    end
  end
end
check("没启用的预设都记成 missing:<原因>", #missing_bad == 0, vim.inspect(missing_bad))
for name in pairs(native.PRESETS) do
  reset_lsp_config(name)
end

-- ④ :ZedExt info
reset_lsp_config("gopls")
zedext.setup(base_opts({ native = { gopls = { cmd = { "sh" } } } }))
local info_dir = vim.fn.tempname()
vim.fn.mkdir(info_dir, "p")
local go_file = vim.fs.joinpath(info_dir, "main.go")
vim.fn.writefile({ "package main" }, go_file)
vim.cmd("edit " .. vim.fn.fnameescape(go_file))
vim.bo.filetype = "go"
native_notify = {}
vim.cmd("ZedExt info")
check(
  ":ZedExt info 打印当前 filetype",
  #native_notify == 1 and native_notify[1].msg:find("ft=go") ~= nil,
  vim.inspect(native_notify)
)
check(
  ":ZedExt info 报出原生预设状态",
  #native_notify == 1 and native_notify[1].msg:find("gopls 已启用") ~= nil,
  native_notify[1] and native_notify[1].msg
)

-- 扩展列：配置在、buffer 没 attach 也要看得出来
zedext.set_enabled("demo", true)
rawset(vim.lsp.config, "zedext-demo", { filetypes = { "demo" } })
vim.cmd("enew")
vim.bo.filetype = "demo"
local configured_line = info.line(0)
check(
  "info 显示已启用但未 attach 的已装扩展",
  configured_line:find("zedext%-demo（已启用，未 attach）") ~= nil,
  configured_line
)
reset_lsp_config("zedext-demo")
zedext.set_enabled("demo", false)

-- filetype 还是空的时候不能只打一行空白
vim.cmd("enew")
vim.bo.filetype = ""
check(
  "info 在 filetype 为空时给出提示",
  info.line(0):find("ft=（空）") ~= nil,
  info.line(0)
)

-- 未知的原生预设 key：warn 一次，不炸
native_notify = {}
zedext.setup(base_opts({ native = { nonsuch = true } }))
check(
  "未知的原生预设 key warn 一次",
  #native_notify == 1
    and native_notify[1].level == vim.log.levels.WARN
    and native_notify[1].msg:find("nonsuch") ~= nil,
  vim.inspect(native_notify)
)

for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
end
vim.lsp.enable = orig_enable_native
vim.notify = saved_notify
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })

-- 引用列表（references.lua）与 grr 键位
local references = require("zedext.references")
local lsp_keymaps = require("zedext.keymaps")
local picker_mod = require("zedext.picker")

local ref_dir = vim.fs.joinpath(root, ".agent", "tmp", "refs")
vim.fn.mkdir(ref_dir, "p")
local ref_file = vim.fs.joinpath(ref_dir, "main.go")
vim.fn.writefile({
  "package main",
  "",
  "func target() {}",
  "",
  "func main() {",
  "\ttarget()",
  "}",
}, ref_file)
local ref_uri = vim.uri_from_fname(ref_file)

local function location(lnum)
  return {
    uri = ref_uri,
    range = {
      start = { line = lnum - 1, character = 0 },
      ["end"] = { line = lnum - 1, character = 5 },
    },
  }
end

--- 装一套假 LSP：clients 决定有没有客户端，results 决定返回什么。
local function stub_lsp(opts)
  opts = opts or {}
  local clients = opts.clients or { { id = 1, name = "gopls", offset_encoding = "utf-16" } }
  local original = {
    get_clients = vim.lsp.get_clients,
    get_client_by_id = vim.lsp.get_client_by_id,
    request_all = vim.lsp.buf_request_all,
    select = picker_mod.select,
  }
  vim.lsp.get_clients = function(filter)
    if filter ~= nil and filter.method ~= nil then
      return opts.supports_references == false and {} or clients
    end
    return clients
  end
  vim.lsp.get_client_by_id = function(id)
    return { id = id, name = "gopls", offset_encoding = "utf-16" }
  end
  vim.lsp.buf_request_all = function(_, method, _, handler)
    if method == "textDocument/definition" then
      handler({ [1] = { result = opts.definitions or {} } })
    else
      handler({ [1] = { result = opts.references or {} } })
    end
  end
  local ref_picked = {}
  picker_mod.select = function(items, picker_opts, on_choice)
    ref_picked.items = items
    ref_picked.opts = picker_opts
    ref_picked.on_choice = on_choice
    return "builtin", nil
  end
  return ref_picked,
    function()
      vim.lsp.get_clients = original.get_clients
      vim.lsp.get_client_by_id = original.get_client_by_id
      vim.lsp.buf_request_all = original.request_all
      picker_mod.select = original.select
    end
end

-- ① 有客户端：走 picker，条目/标题/排序都对
vim.cmd("edit " .. vim.fn.fnameescape(ref_file))
vim.bo.filetype = "go"
vim.api.nvim_win_set_cursor(0, { 6, 1 })
local ref_picked, restore = stub_lsp({
  definitions = { location(3) },
  references = { location(6), location(3) },
})
native_notify = {}
vim.notify = function(message, level)
  native_notify[#native_notify + 1] = { msg = message, level = level }
end
references.show()
restore()
check(
  "有客户端时引用列表走 picker",
  ref_picked.items ~= nil and #ref_picked.items == 2,
  vim.inspect(ref_picked.items)
)
check(
  "标题含符号名与条数",
  ref_picked.opts ~= nil
    and ref_picked.opts.prompt:find("引用 target") ~= nil
    and ref_picked.opts.prompt:find("（2/2）") ~= nil,
  ref_picked.opts and ref_picked.opts.prompt
)
check(
  "条目格式为 相对路径:行: 代码",
  ref_picked.items ~= nil
    and ref_picked.opts.format_item(ref_picked.items[2]):find("main%.go:6: target%(%)") ~= nil,
  ref_picked.items and ref_picked.opts.format_item(ref_picked.items[2])
)
check(
  "定义排在第一条，其余按行号排",
  ref_picked.items ~= nil
    and ref_picked.items[1].lnum == 3
    and ref_picked.items[1].is_definition == true
    and ref_picked.items[2].lnum == 6,
  vim.inspect(vim.tbl_map(function(item)
    return { item.lnum, item.is_definition }
  end, ref_picked.items or {}))
)
check("有结果时不乱发提示", #native_notify == 0, vim.inspect(native_notify))

-- ② 选中后跳转：切到目标文件并定位（jump 与 gd/grr 共用 zedext.locations）
require("zedext.locations").jump(ref_picked.items[2])
check(
  "选中后跳到目标行",
  vim.api.nvim_buf_get_name(0) == ref_file and vim.api.nvim_win_get_cursor(0)[1] == 6,
  vim.api.nvim_buf_get_name(0) .. ":" .. tostring(vim.api.nvim_win_get_cursor(0)[1])
)

-- ③ 有客户端但没结果：只提示，不弹窗
native_notify = {}
ref_picked, restore = stub_lsp({ definitions = {}, references = {} })
vim.notify = function(message, level)
  native_notify[#native_notify + 1] = { msg = message, level = level }
end
references.show()
restore()
check(
  "没有引用时只提示不弹窗",
  ref_picked.items == nil
    and #native_notify == 1
    and native_notify[1].msg:find("target 没有引用") ~= nil,
  vim.inspect(native_notify)
)

-- ④ 没有 LSP 客户端
native_notify = {}
ref_picked, restore = stub_lsp({ clients = {} })
vim.notify = function(message, level)
  native_notify[#native_notify + 1] = { msg = message, level = level }
end
references.show()
restore()
check(
  "没有 LSP 客户端时只提示不弹窗",
  ref_picked.items == nil
    and #native_notify == 1
    and native_notify[1].msg:find("没有 LSP 客户端") ~= nil,
  vim.inspect(native_notify)
)

-- ⑤ 客户端不支持引用
native_notify = {}
ref_picked, restore = stub_lsp({ supports_references = false })
vim.notify = function(message, level)
  native_notify[#native_notify + 1] = { msg = message, level = level }
end
references.show()
restore()
check(
  "LSP 不支持引用时说明原因",
  ref_picked.items == nil
    and #native_notify == 1
    and native_notify[1].msg:find("不支持引用列表") ~= nil,
  vim.inspect(native_notify)
)

-- ⑥ 键位：默认建 buffer-local grr，覆盖 Neovim 内置默认，desc 是插件的
--- 只看 buffer-local 映射（nvim_buf_get_keymap 不含全局，正好用来验键位建在哪个 buffer）。
--- nvim_buf_get_keymap 把 <C-s> 规范化成 <C-S>，两种写法都认。
local function buffer_map(bufnr, lhs)
  local ctrl = lhs:gsub("<C%-(%a)>", function(c)
    return "<C-" .. c:upper() .. ">"
  end)
  for _, spec in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if spec.lhs == lhs or spec.lhs == ctrl then
      return spec
    end
  end
  return nil
end

local fake_client = { id = 1, name = "gopls" }
zedext.setup(base_opts())
vim.cmd("edit " .. vim.fn.fnameescape(ref_file))
vim.bo.filetype = "go"
local kb_buf = vim.api.nvim_get_current_buf()
-- headless -u NONE 没有 Neovim 真机 attach 时自挂的全局 K，这里照原样补一个，
-- 验「已有映射就跳过」不会把它换成插件的。
vim.keymap.set("n", "K", function() end, { desc = "vim.lsp.buf.hover()" })
lsp_keymaps.attach(kb_buf, fake_client)
local grr = buffer_map(kb_buf, "grr")
check(
  "非 zedext 客户端也建了 buffer-local grr 并覆盖内置默认",
  grr ~= nil and grr.buffer == kb_buf and (grr.desc or ""):find("引用列表") ~= nil,
  vim.inspect(grr)
)
check(
  "gr 不绑（只是前缀）",
  buffer_map(kb_buf, "gr") == nil,
  vim.inspect(buffer_map(kb_buf, "gr"))
)

-- ⑥b 闸门已放开：非 zedext-* 客户端（gopls）也建全组，四条补位键都在
for _, spec in ipairs({
  { "gd", "跳到定义" },
  { "gD", "跳到声明" },
  { "gl", "诊断浮窗" },
  { "<C-s>", "函数签名" },
  { "gra", "代码动作" },
}) do
  local found = buffer_map(kb_buf, spec[1])
  check(
    "非 zedext 客户端也建了 buffer-local " .. spec[1],
    found ~= nil and found.buffer == kb_buf and (found.desc or ""):find(spec[2]) ~= nil,
    vim.inspect(found)
  )
end

-- K 通常已被 Neovim 自己挂上（vim.lsp.buf.hover），插件按「已有映射就跳过」不动它
local k_info = {}
vim.api.nvim_buf_call(kb_buf, function()
  k_info = vim.fn.maparg("K", "n", false, true)
end)
check(
  "原生 buffer 的 K 仍是 Neovim 自己的，插件跳过",
  buffer_map(kb_buf, "K") == nil
    and k_info.buffer == 0
    and (k_info.desc or "") == "vim.lsp.buf.hover()",
  vim.inspect({ buffer_local = buffer_map(kb_buf, "K"), resolved = k_info })
)

-- ⑥c #74：跳过已有映射时一句都不提示——DEBUG 级 `vim.notify` 在 Neovim 里不隐身（默认实现
-- 是 nvim_echo，忽略 level），等于每开一个代码文件刷一条。预置 buffer-local K 再 attach：
-- 既不能提示，也不能把用户的 K 换掉。
local preset_buf = vim.api.nvim_create_buf(false, false)
local my_hover = function() end
vim.keymap.set("n", "K", my_hover, { buffer = preset_buf, desc = "我自己的悬浮" })
local skip_notify = {}
local saved_kb_notify = vim.notify
vim.notify = function(message, level)
  skip_notify[#skip_notify + 1] = { message = message, level = level }
end
lsp_keymaps.attach(preset_buf, fake_client)
vim.notify = saved_kb_notify
local preset_k = buffer_map(preset_buf, "K")
check(
  "跳过已有映射时零次 notify（DEBUG 级也不打）",
  #skip_notify == 0,
  vim.inspect(skip_notify)
)
check(
  "预置的 buffer-local K 原样保留（desc 与 callback 都没被换）",
  preset_k ~= nil
    and preset_k.desc == "我自己的悬浮"
    and preset_k.callback == my_hover
    and lsp_keymaps.installed(preset_buf).K == "skipped",
  vim.inspect({ map = preset_k, installed = lsp_keymaps.installed(preset_buf) })
)

-- ⑥d 没预置映射的 buffer 照旧建全六条（headless 没有 0.12 attach 时自挂的默认 K，
-- 这里的全局 K 顶它的位置，所以 K 仍是 skipped），created/skipped 状态可查。
local fresh_buf = vim.api.nvim_create_buf(false, false)
lsp_keymaps.attach(fresh_buf, fake_client)
local fresh_states = lsp_keymaps.installed(fresh_buf)
check(
  "无预置映射时六条补位键全部 created",
  fresh_states.gd == "created"
    and fresh_states.gD == "created"
    and fresh_states.gl == "created"
    and fresh_states["<C-s>"] == "created"
    and fresh_states.gra == "created"
    and fresh_states.grr == "created",
  vim.inspect(fresh_states)
)
check(
  "K 被判 skipped，整组七条状态都记着",
  fresh_states.K == "skipped" and vim.tbl_count(fresh_states) == 7,
  vim.inspect(fresh_states)
)

-- ⑦ 用户自己设过的 grr 不被覆盖
local user_buf = vim.api.nvim_create_buf(true, false)
vim.keymap.set("n", "grr", function() end, { buffer = user_buf, desc = "我自己的引用" })
lsp_keymaps.attach(user_buf, fake_client)
check(
  "用户自设的 grr 保留不动",
  (buffer_map(user_buf, "grr") or {}).desc == "我自己的引用",
  vim.inspect(buffer_map(user_buf, "grr"))
)

-- ⑧ references = false 时不建；改成 gr 时按新键建
zedext.setup(base_opts({ keymaps = { lsp = { references = false } } }))
local off_buf = vim.api.nvim_create_buf(true, false)
lsp_keymaps.attach(off_buf, fake_client)
check(
  "references = false 时不建 grr",
  buffer_map(off_buf, "grr") == nil,
  vim.inspect(buffer_map(off_buf, "grr"))
)

zedext.setup(base_opts({ keymaps = { lsp = { references = "gr" } } }))
local moved_buf = vim.api.nvim_create_buf(true, false)
lsp_keymaps.attach(moved_buf, fake_client)
check(
  'references = "gr" 时按 gr 建',
  buffer_map(moved_buf, "gr") ~= nil,
  vim.inspect(buffer_map(moved_buf, "gr"))
)

-- ⑨ code_action：只拦 kind=codeaction，条目中英对照，选择结果原样回传
local saved_ui_select = vim.ui.select
local passthrough = {}
vim.ui.select = function(items, opts, on_choice)
  passthrough[#passthrough + 1] = { items = items, opts = opts, on_choice = on_choice }
end
zedext.setup(base_opts())
local code_action = require("zedext.code_action")
local installed_ui = vim.ui.select
code_action.install()
check(
  "重复 install 不叠（只包一层）",
  vim.ui.select == installed_ui,
  vim.inspect({ same = vim.ui.select == installed_ui })
)

local ca_items = {
  { action = { title = "Organize Imports" }, ctx = { bufnr = 0 } },
  { action = { title = "Add test for target" }, ctx = {} },
  { action = { title = "Server Only Action" }, ctx = {} },
  { action = { title = "Suppress this warning", disabled = { reason = "nope" } }, ctx = {} },
}
local picked_cn, picker_calls = {}, 0
local saved_picker_select = picker_mod.select
picker_mod.select = function(items, opts, on_choice)
  picker_calls = picker_calls + 1
  picked_cn.items = items
  picked_cn.opts = opts
  picked_cn.on_choice = on_choice
  return "builtin", nil
end

local ca_chosen = {}
vim.ui.select(ca_items, { kind = "codeaction" }, function(item, index)
  ca_chosen.item = item
  ca_chosen.index = index
end)
check(
  "codeaction 走 picker 且标题中文",
  picker_calls == 1 and picked_cn.opts.prompt == "代码动作",
  vim.inspect({ calls = picker_calls, prompt = picked_cn.opts and picked_cn.opts.prompt })
)
check(
  "条目命中词典：整理导入（Organize Imports）",
  picked_cn.opts.format_item(ca_items[1]) == "整理导入（Organize Imports）",
  picked_cn.opts.format_item(ca_items[1])
)
check(
  "词典捕获组替换：为 target 添加测试",
  picked_cn.opts.format_item(ca_items[2]) == "为 target 添加测试（Add test for target）",
  picked_cn.opts.format_item(ca_items[2])
)
check(
  "词典没覆盖时保留英文原文",
  picked_cn.opts.format_item(ca_items[3]) == "Server Only Action",
  picked_cn.opts.format_item(ca_items[3])
)
check(
  "action.disabled 标（不可用）",
  picked_cn.opts.format_item(ca_items[4])
    == "忽略警告 this warning（Suppress this warning）（不可用）",
  picked_cn.opts.format_item(ca_items[4])
)
check(
  "action.disabled 为 nil 时不加（不可用）",
  picked_cn.opts.format_item({ action = { title = "Quick Fix" }, ctx = {} })
    == "快速修复（Quick Fix）",
  picked_cn.opts.format_item({ action = { title = "Quick Fix" }, ctx = {} })
)

local first_on_choice = picked_cn.on_choice
first_on_choice(ca_items[4])
check(
  "选中回传原始 item（disabled 语义保留）与 index",
  ca_chosen.item == ca_items[4]
    and ca_chosen.index == 4
    and ca_chosen.item.action.disabled.reason == "nope",
  vim.inspect({
    index = ca_chosen.index,
    disabled = ca_chosen.item and ca_chosen.item.action.disabled,
  })
)

ca_chosen = {}
vim.ui.select(ca_items, { kind = "codeaction" }, function(item, index)
  ca_chosen.item = item
  ca_chosen.index = index
end)
picked_cn.on_choice(nil)
check(
  "取消回传 nil（不触发动作）",
  ca_chosen.item == nil and ca_chosen.index == nil and picker_calls == 2,
  vim.inspect({ item = ca_chosen.item, index = ca_chosen.index, calls = picker_calls })
)

vim.ui.select(ca_items, { prompt = "别的选择" }, function() end)
check(
  "非 codeaction 的 vim.ui.select 原样透传",
  #passthrough == 1 and passthrough[1].opts.prompt == "别的选择" and picker_calls == 2,
  vim.inspect({ passthrough = #passthrough, calls = picker_calls })
)

-- ⑩ code_action = false 时不建 gra
zedext.setup(base_opts({ keymaps = { lsp = { code_action = false } } }))
local ca_off_buf = vim.api.nvim_create_buf(true, false)
lsp_keymaps.attach(ca_off_buf, fake_client)
check(
  "code_action = false 时不建 gra",
  buffer_map(ca_off_buf, "gra") == nil,
  vim.inspect(buffer_map(ca_off_buf, "gra"))
)

picker_mod.select = saved_picker_select
vim.ui.select = saved_ui_select
pcall(vim.api.nvim_buf_delete, ca_off_buf, { force = true })
-- ⑩ 浮窗关闭键（float_close.lua）：`K`/`gl` 这类 focusable 浮窗补 <Esc>/q/<C-c>。
-- Neovim 建这类浮窗时 enter=false（人始终在原 buffer），所以键要建在**原 buffer** 上；
-- 浮窗自己的 buffer 也建一份，走进浮窗时同样能关。
local float_close = require("zedext.float_close")

--- 建一个浮窗；enter=false 时与 Neovim 的 `K`/`gl` 一样不抢焦点。
local function open_float(focusable, enter)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hover" })
  local win = vim.api.nvim_open_win(buf, enter and true or false, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 20,
    height = 3,
    focusable = focusable,
    style = "minimal",
  })
  return buf, win
end

zedext.setup(base_opts())
local home_win = vim.api.nvim_get_current_win()
local home_buf = vim.api.nvim_get_current_buf()
local home_cursor = vim.api.nvim_win_get_cursor(home_win)

-- ① 浮窗出现 → 原 buffer 上补了三条 buffer-local 关闭键，desc 是插件的
local fbuf, fwin = open_float(true, false)
vim.wait(500, function()
  return buffer_map(home_buf, "q") ~= nil
end, 20)
for _, lhs in ipairs({ "<Esc>", "q", "<C-c>" }) do
  local found = buffer_map(home_buf, lhs)
  check(
    "浮窗出现后原 buffer 补了 buffer-local " .. lhs,
    found ~= nil and (found.desc or "") == "zedext: 关闭浮窗",
    vim.inspect(found)
  )
end
check(
  "浮窗自己的 buffer 也补了 <Esc>",
  (buffer_map(fbuf, "<Esc>") or {}).desc == "zedext: 关闭浮窗",
  vim.inspect(buffer_map(fbuf, "<Esc>"))
)

-- ② 在人所在的原窗口按 <Esc> → 浮窗关掉，焦点与光标都不动
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
check(
  "按 <Esc> 关掉浮窗且焦点留在原窗口",
  not vim.api.nvim_win_is_valid(fwin) and vim.api.nvim_get_current_win() == home_win,
  vim.inspect({ valid = vim.api.nvim_win_is_valid(fwin), cur = vim.api.nvim_get_current_win() })
)
check(
  "关窗后光标位置不变",
  vim.deep_equal(vim.api.nvim_win_get_cursor(home_win), home_cursor),
  vim.inspect(vim.api.nvim_win_get_cursor(home_win))
)

-- ③ 浮窗关掉后原 buffer 上的映射撤掉，不留残留
vim.wait(200, function()
  return buffer_map(home_buf, "q") == nil
end, 20)
check(
  "关窗后撤掉原 buffer 上的关闭键",
  buffer_map(home_buf, "<Esc>") == nil and buffer_map(home_buf, "q") == nil,
  vim.inspect(vim.api.nvim_buf_get_keymap(home_buf, "n"))
)

-- ④ 按 q 同样能关
local _, qwin = open_float(true, false)
vim.wait(500, function()
  return buffer_map(home_buf, "q") ~= nil
end, 20)
vim.api.nvim_feedkeys("q", "x", false)
check("按 q 也能关浮窗", not vim.api.nvim_win_is_valid(qwin), vim.inspect(qwin))
vim.wait(200, function()
  return buffer_map(home_buf, "q") == nil
end, 20)

-- ⑤ 原 buffer 上用户自己设过 <Esc> → 不覆盖，其余两条照建
vim.keymap.set("n", "<Esc>", function() end, { buffer = home_buf, desc = "我自己的 Esc" })
local _, uwin = open_float(true, false)
vim.wait(500, function()
  return buffer_map(home_buf, "q") ~= nil
end, 20)
check(
  "用户自设的 <Esc> 保留不动",
  (buffer_map(home_buf, "<Esc>") or {}).desc == "我自己的 Esc",
  vim.inspect(buffer_map(home_buf, "<Esc>"))
)
pcall(vim.api.nvim_win_close, uwin, true)
vim.wait(200, function()
  return buffer_map(home_buf, "q") == nil
end, 20)
pcall(vim.keymap.del, "n", "<Esc>", { buffer = home_buf })

-- ⑥ 非 focusable 浮窗不补键
local nbuf, nwin = open_float(false, false)
vim.wait(300, function()
  return false
end, 20)
check(
  "非 focusable 浮窗不补关闭键",
  buffer_map(nbuf, "<Esc>") == nil and buffer_map(home_buf, "q") == nil,
  vim.inspect({ float = buffer_map(nbuf, "<Esc>"), home = buffer_map(home_buf, "q") })
)
pcall(vim.api.nvim_win_close, nwin, true)

-- ⑦ 普通窗口不受影响
float_close.track(home_win, home_buf)
check(
  "普通窗口不补关闭键",
  buffer_map(home_buf, "<Esc>") == nil and buffer_map(home_buf, "q") == nil,
  vim.inspect(vim.api.nvim_buf_get_keymap(home_buf, "n"))
)

-- ⑧ keymaps.lsp = false 时整组不补
zedext.setup(base_opts({ keymaps = { lsp = false } }))
local _, dis_win = open_float(true, false)
vim.wait(300, function()
  return false
end, 20)
check(
  "keymaps.lsp = false 时不补关闭键",
  buffer_map(home_buf, "<Esc>") == nil and buffer_map(home_buf, "q") == nil,
  vim.inspect(vim.api.nvim_buf_get_keymap(home_buf, "n"))
)
pcall(vim.api.nvim_win_close, dis_win, true)
zedext.setup(base_opts())

vim.notify = saved_notify
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
vim.cmd("bwipeout! " .. kb_buf)
pcall(vim.api.nvim_buf_delete, user_buf, { force = true })
pcall(vim.api.nvim_buf_delete, off_buf, { force = true })
pcall(vim.api.nvim_buf_delete, moved_buf, { force = true })

-- ⑫ 配色：Zed 主题发现 / JSONC 设置 / highlight 映射 / :ZedExt colors
local colors = require("zedext.colors")
local zed_fixtures = root .. "/tests/lua/fixtures/zed"
local fixture_opts = { zed_data = zed_fixtures, config_dir = zed_fixtures .. "/config" }
local color_notify = {}
local before_color_notify = vim.notify
vim.notify = function(message, level)
  color_notify[#color_notify + 1] = { msg = message, level = level }
end

local discovered = colors.discover(fixture_opts)
check(
  "配色：一个文件里的两个主题都展开（名字 + appearance）",
  #discovered == 2
    and discovered[1].name == "Fixture Dark"
    and discovered[1].appearance == "dark"
    and discovered[2].name == "Fixture Light"
    and discovered[2].appearance == "light",
  vim.inspect(discovered)
)

local settings, settings_err =
  colors.decode_jsonc(table.concat(vim.fn.readfile(zed_fixtures .. "/config/settings.json"), "\n"))
check(
  "配色：JSONC 容忍行注释 / 块注释 / 尾逗号（字符串里的 // 与 /* 不受伤）",
  settings ~= nil
    and settings.buffer_font_size == 14
    and settings.url_like_string == "https://zed.dev//path/*star*/",
  settings_err or vim.inspect(settings)
)
check(
  "配色：theme 对象按 mode 取色（dark / light），字符串形式直接用",
  settings ~= nil
    and colors.theme_name_from_settings(settings) == "Fixture Dark"
    and colors.theme_name_from_settings({ theme = { mode = "light", dark = "D", light = "L" } }) == "L"
    and colors.theme_name_from_settings({ theme = "One Dark" }) == "One Dark"
)
check(
  "配色：current_theme_name 读 settings.json",
  colors.current_theme_name(fixture_opts) == "Fixture Dark"
)

local dark_theme, load_err = colors.load(discovered[1])
local hl = colors.highlights(dark_theme)
check(
  "配色：#rrggbbaa 截成 #rrggbb（#222436ff / #c3e88dcc / #3e68d780）",
  colors.hex("#222436ff") == "#222436"
    and hl.Normal.bg == "#222436"
    and hl["@string"].fg == "#c3e88d"
    and hl.Search.bg == "#3e68d7",
  load_err
)
check(
  "配色：@keyword / @function / @type 映射到对应 token 色",
  hl["@keyword"].fg == "#c099ff" and hl["@function"].fg == "#82aaff" and hl["@type"].fg == "#ffc777",
  vim.inspect({ keyword = hl["@keyword"], fn = hl["@function"] })
)
check(
  "配色：font_style=italic 与 font_weight>=700 生效",
  hl["@comment"].italic == true and hl["@title"].bold == true and hl["@keyword"].italic == nil
)
check(
  "配色：LSP 语义组与诊断组都在",
  hl["@lsp.type.function"].fg == "#82aaff" and hl.DiagnosticError.fg == "#c53b53"
)

local scheme_events = 0
local scheme_au = vim.api.nvim_create_autocmd("ColorScheme", {
  callback = function()
    scheme_events = scheme_events + 1
  end,
})
local applied, apply_err = colors.apply("Fixture Dark", fixture_opts)
check(
  "配色：apply 后 nvim_get_hl('@keyword').fg == 0xc099ff",
  applied == true and vim.api.nvim_get_hl(0, { name = "@keyword" }).fg == 0xC099FF,
  apply_err or vim.inspect(vim.api.nvim_get_hl(0, { name = "@keyword" }))
)
check(
  "配色：Normal 背景 / vim.g.colors_name / ColorScheme 广播都对",
  vim.api.nvim_get_hl(0, { name = "Normal" }).bg == 0x222436
    and vim.g.colors_name == "fixture-dark"
    and scheme_events >= 1,
  vim.inspect({
    bg = vim.api.nvim_get_hl(0, { name = "Normal" }).bg,
    colors_name = vim.g.colors_name,
    events = scheme_events,
  })
)

local missing, missing_err = colors.apply("不存在的主题", fixture_opts)
check(
  "配色：未知主题返回原因、不静默",
  missing == nil and type(missing_err) == "string" and missing_err:find("没找到", 1, true) ~= nil,
  missing_err
)

zedext.setup(base_opts({ colors = false }))
check(
  "配色：colors = false 不覆盖现有配色",
  vim.g.colors_name == "fixture-dark"
    and vim.api.nvim_get_hl(0, { name = "@keyword" }).fg == 0xC099FF
)

-- :ZedExt colors（无参）→ 列主题；有参 → 直接应用
local color_picker = {}
local saved_color_select = picker_mod.select
picker_mod.select = function(items, opts)
  color_picker = { items = items, prompt = opts.prompt, label = opts.format_item(items[1]) }
end
zedext.setup(
  base_opts({ colors = { zed_data = zed_fixtures, config_dir = zed_fixtures .. "/config" } })
)
vim.cmd("ZedExt colors")
picker_mod.select = saved_color_select
check(
  "配色：:ZedExt colors 用「Zed 主题」列出全部主题",
  #color_picker.items == 2 and color_picker.prompt == "Zed 主题",
  vim.inspect({ prompt = color_picker.prompt, n = color_picker.items and #color_picker.items })
)

vim.cmd("ZedExt colors Fixture Light")
check(
  "配色：:ZedExt colors <名字> 直接应用（light → background=light）",
  vim.g.colors_name == "fixture-light" and vim.o.background == "light",
  vim.inspect({ name = vim.g.colors_name, background = vim.o.background })
)

zedext.setup(base_opts({
  colors = {
    theme = "Fixture Dark",
    zed_data = zed_fixtures,
    config_dir = zed_fixtures .. "/config",
  },
}))
check(
  "配色：setup({ colors = 主题名 }) 冷启动即有配色",
  vim.g.colors_name == "fixture-dark" and vim.o.background == "dark"
)
zedext.setup(base_opts({
  colors = { theme = true, zed_data = zed_fixtures, config_dir = zed_fixtures .. "/config" },
}))
check(
  "配色：colors = true 跟随 settings.json 的当前主题",
  vim.g.colors_name == "fixture-dark",
  vim.g.colors_name
)

color_notify = {}
zedext.setup(base_opts({ colors = function() end }))
check(
  "配色：非法 colors 配置校验成 false 并 warn",
  require("zedext.config").options.colors == false and #color_notify == 1,
  vim.inspect(color_notify)
)

pcall(vim.api.nvim_del_autocmd, scheme_au)
vim.notify = before_color_notify

-- 补全（#31 / #71）：'autocomplete' / 'complete' / 'completeopt' 只落在 LSP attach 的 buffer 上。
-- #71：这三项原来设成全局，安装窗口（nofile）里打字也弹候选，候选还是 buffer 里的单词。
local completion = require("zedext.completion")
local has_012 = vim.fn.has("nvim-0.12") == 1
local function has_flag(value, flag)
  return vim.tbl_contains(vim.split(value, ",", { plain = true, trimempty = true }), flag)
end

-- 前面每个 zedext.setup 都会重新接线；先清掉，基线干净再断言。
completion.disable()
local saved_completeopt, saved_complete = vim.o.completeopt, vim.o.complete
local saved_autocomplete = has_012 and vim.o.autocomplete or false

vim.o.completeopt = "menuone"
vim.o.complete = ".,w"
local before_completeopt, before_complete = vim.o.completeopt, vim.o.complete
local before_autocomplete = has_012 and vim.o.autocomplete or false
completion.setup({ completion = true })

-- 全局一个都不动：不 attach 的 buffer 没有触发源，#71 的根因就没了。
check(
  "补全：setup 不动全局 'completeopt'",
  vim.o.completeopt == before_completeopt,
  vim.o.completeopt
)
check("补全：setup 不动全局 'complete'", vim.o.complete == before_complete, vim.o.complete)
if has_012 then
  check(
    "补全：setup 不动全局 'autocomplete'",
    vim.o.autocomplete == before_autocomplete,
    tostring(vim.o.autocomplete)
  )
else
  check(
    "补全：0.11 上没有 'autocomplete' 选项，setup 不报错",
    vim.fn.exists("+autocomplete") == 0
  )
end

-- 没 attach LSP 的 buffer：没有自动补全触发。
local plain_buf = vim.api.nvim_create_buf(false, true)
check(
  "补全：没 attach 的 buffer 上 autocomplete 不为 true",
  not has_012 or vim.bo[plain_buf].autocomplete ~= true,
  has_012 and tostring(vim.bo[plain_buf].autocomplete) or "0.11 无此选项"
)
check(
  "补全：没 attach 的 buffer 上 complete 不含 o",
  not has_flag(vim.bo[plain_buf].complete, "o"),
  vim.bo[plain_buf].complete
)

-- attach 过的 buffer：局部打开，主功能不能被这次收窄改坏。
local scoped_buf = vim.api.nvim_create_buf(false, false)
completion.attach(scoped_buf, {
  id = 9110,
  name = "fake-scope",
  server_capabilities = { completionProvider = { triggerCharacters = { "." } } },
})
check(
  "补全：attach 的 buffer 上 completeopt 含 menu/menuone/noselect/popup",
  has_flag(vim.bo[scoped_buf].completeopt, "menu")
    and has_flag(vim.bo[scoped_buf].completeopt, "menuone")
    and has_flag(vim.bo[scoped_buf].completeopt, "noselect")
    and has_flag(vim.bo[scoped_buf].completeopt, "popup"),
  vim.bo[scoped_buf].completeopt
)
if has_012 then
  check(
    "补全：attach 的 buffer 上 autocomplete = true",
    vim.bo[scoped_buf].autocomplete == true,
    tostring(vim.bo[scoped_buf].autocomplete)
  )
  check(
    "补全：attach 的 buffer 上 complete 含 o 且原有项不丢",
    has_flag(vim.bo[scoped_buf].complete, "o") and has_flag(vim.bo[scoped_buf].complete, "."),
    vim.bo[scoped_buf].complete
  )
else
  check(
    "补全：0.11 上不动 'complete'（o 源不存在）",
    vim.bo[scoped_buf].complete == before_complete,
    vim.bo[scoped_buf].complete
  )
end

completion.disable()
check(
  "补全：disable() 把 buffer-local 清干净（autocomplete 不残留 true、complete 还原）",
  (not has_012 or vim.bo[scoped_buf].autocomplete ~= true)
    and vim.bo[scoped_buf].complete == before_complete
    and vim.bo[scoped_buf].completeopt == before_completeopt,
  vim.inspect({
    autocomplete = has_012 and vim.bo[scoped_buf].autocomplete or "n/a",
    complete = vim.bo[scoped_buf].complete,
    completeopt = vim.bo[scoped_buf].completeopt,
  })
)

vim.o.completeopt = "menuone"
vim.o.complete = ".,w"
local ok_disabled = pcall(completion.setup, { completion = false })
check(
  "补全：completion = false 时三项都不动",
  ok_disabled
    and vim.o.completeopt == "menuone"
    and vim.o.complete == ".,w"
    and (not has_012 or vim.o.autocomplete == before_autocomplete)
)

local original_conflict = completion.conflicting_plugin
local notify_calls = {}
local original_notify = vim.notify
completion.conflicting_plugin = function()
  return "nvim-cmp"
end
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { message = message, level = level }
end
completion.setup({ completion = true })
check(
  "补全：检测到 nvim-cmp 时不改任何选项",
  vim.o.completeopt == "menuone" and vim.o.complete == ".,w"
)
-- #74：这两条「让位」消息改 INFO + notify_once——重复 setup 不该再刷一遍。
completion.setup({ completion = true })
check(
  "补全：让位提示只 notify_once 一次（连调两次 setup）",
  #notify_calls == 1
    and notify_calls[1].level == vim.log.levels.INFO
    and notify_calls[1].message:find("补全交给它", 1, true) ~= nil,
  vim.inspect(notify_calls)
)
completion.conflicting_plugin = original_conflict

-- 同一机制的第二处：InsertEnter 才加载的补全插件（lazy.nvim），也要 INFO + notify_once。
notify_calls = {}
local late_calls = 0
completion.conflicting_plugin = function()
  late_calls = late_calls + 1
  if late_calls == 1 then
    return nil
  end
  return "blink.cmp"
end
completion.setup({ completion = true })
vim.cmd("doautocmd InsertEnter")
vim.wait(1000, function()
  return #notify_calls > 0
end)
check(
  "补全：InsertEnter 才加载的插件让位时 INFO 提示一次",
  #notify_calls == 1
    and notify_calls[1].level == vim.log.levels.INFO
    and notify_calls[1].message:find("InsertEnter", 1, true) ~= nil,
  vim.inspect(notify_calls)
)
completion.conflicting_plugin = original_conflict
vim.notify = original_notify

local completion_enable_calls = {}
local original_enable = vim.lsp.completion.enable
vim.lsp.completion.enable = function(enable, client_id, bufnr, opts)
  completion_enable_calls[#completion_enable_calls + 1] = {
    enable = enable,
    client_id = client_id,
    bufnr = bufnr,
    autotrigger = type(opts) == "table" and opts.autotrigger or nil,
  }
end
completion.setup({ completion = true })
completion.attach(0, {
  id = 9001,
  name = "fake-completion",
  server_capabilities = { completionProvider = { triggerCharacters = { "." } } },
})
check(
  "补全：有 completionProvider 的客户端按 autotrigger 接线",
  #completion_enable_calls == 1
    and completion_enable_calls[1].enable == true
    and completion_enable_calls[1].autotrigger == true,
  vim.inspect(completion_enable_calls)
)
completion.attach(0, { id = 9002, name = "no-completion", server_capabilities = {} })
check("补全：没有 completionProvider 的客户端不接线", #completion_enable_calls == 1)
completion.disable()
check(
  "补全：disable() 把接线过的客户端 enable(false)",
  #completion_enable_calls == 2
    and completion_enable_calls[2].enable == false
    and completion_enable_calls[2].client_id == 9001,
  vim.inspect(completion_enable_calls)
)
vim.lsp.completion.enable = original_enable

vim.o.completeopt = saved_completeopt
vim.o.complete = saved_complete
if has_012 then
  vim.o.autocomplete = saved_autocomplete
end

-- ⑬ config.find_bin()：插件目录内优先，PATH 兜底；显式 setup({ bin }) 不探测。
do
  local bin_cfg = require("zedext.config")
  local function fake_bin(dir)
    vim.fn.mkdir(dir, "p")
    local path = vim.fs.joinpath(dir, "zedext")
    vim.fn.writefile({ "#!/bin/sh", "exit 0" }, path)
    vim.fn.setfperm(path, "rwxr-xr-x")
    return path
  end

  local saved_path, saved_root = vim.env.PATH, bin_cfg.plugin_root
  local path_bin = fake_bin(vim.fn.tempname() .. "/path")
  local plugin_bin = fake_bin(vim.fn.tempname() .. "/plug/bin")
  local empty_root = vim.fn.tempname() .. "/plug"
  local path_dir = vim.fs.dirname(path_bin)
  vim.env.PATH = path_dir .. ":" .. saved_path

  bin_cfg.plugin_root = function()
    return empty_root
  end
  local found = bin_cfg.find_bin()
  check("find_bin：PATH 里的 zedext 兜底命中", found == path_bin, tostring(found))

  bin_cfg.plugin_root = function()
    return vim.fs.dirname(vim.fs.dirname(plugin_bin))
  end
  found = bin_cfg.find_bin()
  check("find_bin：插件目录内优先于 PATH", found == plugin_bin, tostring(found))

  vim.env.PATH = vim.fn.tempname() .. "/empty"
  bin_cfg.plugin_root = function()
    return empty_root
  end
  found = bin_cfg.find_bin()
  check("find_bin：插件目录与 PATH 都没有时返回 nil", found == nil, tostring(found))

  vim.env.PATH = path_dir .. ":" .. saved_path
  local probes = 0
  bin_cfg.plugin_root = function()
    probes = probes + 1
    return empty_root
  end
  local opts = bin_cfg.setup({ bin = "/x/y/z", data_dir = vim.fn.tempname() .. "/zedext" })
  check("setup({ bin }) 原样使用给定值", opts.bin == "/x/y/z", tostring(opts.bin))
  check(
    "setup({ bin }) 不探测插件目录",
    probes == 0,
    "plugin_root 调用了 " .. probes .. " 次"
  )

  bin_cfg.plugin_root = saved_root
  vim.env.PATH = saved_path
  zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
end

-- ⑭ 找不到 CLI 的报错文案：run_cli 与 health 都要说清 PATH 这条出路（#43）。
do
  local hint_cfg = require("zedext.config")
  local hint_zedext = require("zedext")
  local saved_options = hint_cfg.options
  hint_cfg.options = { bin = nil, data_dir = vim.fn.tempname() .. "/zedext" }

  local r = hint_zedext.run_cli({ "--version" })
  check(
    "run_cli：无 bin 时 stderr 提 PATH 与 :ZedExt cli",
    r.code == 127
      and r.stderr:find("PATH", 1, true) ~= nil
      and r.stderr:find(":ZedExt cli", 1, true) ~= nil,
    r.stderr
  )

  local health_calls = {}
  local saved_health = vim.health
  vim.health = {
    start = function() end,
    ok = function() end,
    info = function() end,
    warn = function() end,
    error = function(message, advice)
      health_calls[#health_calls + 1] = { msg = message, advice = advice }
    end,
  }
  require("zedext.health").check()
  vim.health = saved_health
  hint_cfg.options = saved_options

  local first_error = health_calls[1] or {}
  local advice = table.concat(first_error.advice or {}, " ")
  local text = (first_error.msg or "") .. " " .. advice
  check(
    "health：找不到 CLI 时提示提 PATH 与 install.sh",
    #health_calls == 1
      and text:find("PATH", 1, true) ~= nil
      and text:find("install.sh", 1, true) ~= nil,
    vim.inspect(health_calls)
  )
end

-- ⑮ CLI 调用不冻结编辑器 + install 后 resolve 缓存失效（#48）。
do
  local async_zedext = require("zedext")
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  vim.env.FAKE_INSTALL_SLEEP = "0.6"
  vim.env.FAKE_CALL_LOG = vim.fs.joinpath(tmp, "calls.log")

  -- 只认 vim.defer_fn：uv timer 在同步 `:wait()` 里照样跑（实测 6 次），证明不了阻塞。
  local done, install_ok, ticks = false, nil, 0
  local function tick()
    ticks = ticks + 1
    if not done then
      vim.defer_fn(tick, 100)
    end
  end
  vim.defer_fn(tick, 100)

  async_zedext.install_with_progress("demo", function(installed)
    done = true
    install_ok = installed
  end)
  check("install_with_progress 立即返回（回调还没被调）", not done)
  vim.wait(5000, function()
    return done
  end, 10)
  check(
    "install 异步完成，回调拿到 ok",
    done and install_ok == true,
    vim.inspect({ done, install_ok })
  )
  check("install 期间 vim 定时器在跑（≥ 2 次）", ticks >= 2, "ticks=" .. ticks)

  -- 缓存：install 成功后同一 id 的 resolve 应该重新调 CLI。
  vim.env.FAKE_INSTALL_SLEEP = nil
  async_zedext.refresh()
  vim.fn.writefile({}, vim.env.FAKE_CALL_LOG)
  local worktree = vim.fn.tempname()
  async_zedext.resolve("demo", worktree)
  local calls_after_resolve = #vim.fn.readfile(vim.env.FAKE_CALL_LOG)

  local done2, ok2 = false, nil
  async_zedext.install_with_progress("demo", function(installed)
    ok2 = installed
    done2 = true
  end)
  vim.wait(5000, function()
    return done2
  end, 10)
  local calls_after_install = #vim.fn.readfile(vim.env.FAKE_CALL_LOG)

  async_zedext.resolve("demo", worktree)
  local calls_after_second = #vim.fn.readfile(vim.env.FAKE_CALL_LOG)
  check(
    "install 后缓存失效：resolve 重新调了一次 CLI",
    ok2 == true
      and calls_after_resolve == 1
      and calls_after_install == 2
      and calls_after_second == 3,
    vim.inspect({ calls_after_resolve, calls_after_install, calls_after_second })
  )
  vim.env.FAKE_CALL_LOG = nil
end

-- 残留检查：测试脚本内所有 CLI 都是同步 wait，不应有存活 job。
local procs = vim.system({ "pgrep", "-f", "fake-zedext" }, { text = true }):wait()
check("无残留 fake-zedext 进程", procs.code == 1, procs.stdout)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
