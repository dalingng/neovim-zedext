-- native 已接管的 filetype，自动启用不再跑已装扩展（#76）。
-- 现场：装了 Zed 的 vue 扩展 + native = true，开 .vue 每次多冒一条红色
-- 「vue 需要自动下载 LSP，第一版不支持」；扩展若真能解析，还会与 native 的 vue_ls
-- 抢同一个 buffer（诊断/补全重复）。本脚本用假 CLI（tests/lua/fake-zedext）与假 LSP
-- （tests/lua/fake-lsp.js）钉住可观测事实：
-- ① native 预设 enabled 时，同 filetype 的扩展不 resolve、不 notify、不注册客户端，
--    而 native 的 vue_ls 照常 attach 且 initialized=true；
-- ② 扩展本可解析时也不挂第二个客户端（同 filetype 只有一条路径）；
-- ③ 用户自己配了同名客户端（native 状态 user-config）也算 native 占住了这个 filetype；
-- ④ setup 之前就开着的 .vue 同样不跑扩展（native 先于 auto_enable 初始化）；
-- ⑤ native = false 时扩展路径照旧 attach。
-- ⑥ 自动启用抛错：ERROR 通知带出错误，不静默吞掉，也不重试同一个扩展。
-- 跑法：nvim --headless -u NONE -l tests/lua/auto-native.lua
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

local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
-- 临时 cwd：tsdk 的向上查找不会撞上仓库里的 node_modules。
vim.cmd("cd " .. vim.fn.fnameescape(scratch))

local fake = vim.fs.joinpath(root, "tests", "lua", "fake-zedext")
check("假 CLI 可执行", vim.fn.executable(fake) == 1, fake)

local node = vim.fn.exepath("node")
check("node 在 PATH（假 LSP 需要）", node ~= "", "node=" .. node)

--- 假 LSP：真进程，完成 initialize/initialized 握手，客户端才会 initialized=true。
local lsp_dir = vim.fs.joinpath(scratch, "lsp")
vim.fn.mkdir(lsp_dir, "p")
local fake_lsp = vim.fs.joinpath(lsp_dir, "fake_lsp")
vim.fn.writefile({
  "#!/bin/sh",
  ("exec %s %s"):format(node, vim.fs.joinpath(root, "tests", "lua", "fake-lsp.js")),
}, fake_lsp)
vim.fn.setfperm(fake_lsp, "rwxr-xr-x")
-- vue_ls 预设要 tsdk：把 typescript 摆在服务器可执行文件旁边，让解析确定命中。
local tsdk = vim.fs.joinpath(lsp_dir, "node_modules", "typescript", "lib")
vim.fn.mkdir(tsdk, "p")
vim.fn.writefile({ "// fake typescript" }, vim.fs.joinpath(tsdk, "typescript.js"))

local data_dir = vim.fs.joinpath(scratch, "nvim-data")
local call_log = vim.fs.joinpath(scratch, "calls.log")
vim.fn.writefile({}, call_log)

--- 假 CLI 的 `plugin list --json` 输出：vue 与 yaml 两条 parsable 扩展。
vim.env.FAKE_LIST_JSON = vim.json.encode({
  {
    id = "vue",
    name = "Vue",
    version = "0.4.1",
    abi = "0.7.0",
    archive_sha256 = "",
    status = "parsable",
    capabilities = { "lsp" },
    language_servers = { "vue-language-server" },
    needs_lsp_binary = "vue-language-server",
    known_limits = {},
    host_imports = {},
    filetypes = { Vue = "vue" },
  },
  {
    id = "yaml",
    name = "YAML",
    version = "0.1.0",
    abi = "0.7.0",
    archive_sha256 = "",
    status = "parsable",
    capabilities = { "lsp" },
    language_servers = { "yaml-language-server" },
    needs_lsp_binary = "yaml-language-server",
    known_limits = {},
    host_imports = {},
    filetypes = { YAML = "yaml" },
  },
})
vim.env.FAKE_CALL_LOG = call_log

local function resolve_ids()
  local ids = {}
  for _, line in ipairs(vim.fn.readfile(call_log)) do
    local id = line:match("^resolve (%S+)")
    if id then
      ids[#ids + 1] = id
    end
  end
  return ids
end

-- notify 全量收下：断言等级 + 文案，不只断言「不报错」。
local orig_notify = vim.notify
local notify_calls = {}
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { msg = message, level = level }
end

local function errors()
  local out = {}
  for _, n in ipairs(notify_calls) do
    if n.level == vim.log.levels.ERROR then
      out[#out + 1] = n.msg
    end
  end
  return out
end

local function has_text(text)
  for _, n in ipairs(notify_calls) do
    if n.msg:find(text, 1, true) then
      return n
    end
  end
  return nil
end

local zedext = require("zedext")
-- 本测试只关心 auto_enable 与 native 的先后关系，配色默认开项关掉免得扫本机主题。
require("zedext.config").defaults.colors = false

local base = {
  bin = fake,
  data_dir = data_dir,
  colors = false,
  conflict = "warn",
  lsp_autostart = true,
}

local files = vim.fs.joinpath(scratch, "files")
vim.fn.mkdir(files, "p")

local function open_ft(name, ft)
  local path = vim.fs.joinpath(files, name)
  vim.fn.writefile({ "x" }, path)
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

--- 停掉客户端、禁用配置、清注册、扔 buffer：场景之间互不影响。
local function cleanup(bufnr, ...)
  for _, name in ipairs({ ... }) do
    for _, client in ipairs(vim.lsp.get_clients({ name = name })) do
      client:stop()
    end
    vim.wait(3000, function()
      return #vim.lsp.get_clients({ name = name }) == 0
    end, 20)
    pcall(vim.lsp.enable, name, false)
    reset_lsp_config(name)
  end
  if bufnr ~= nil and vim.api.nvim_buf_is_valid(bufnr) then
    vim.cmd("bwipeout! " .. bufnr)
  end
end

local native = require("zedext.native")

-- ① 真实现场：扩展要自己下载 LSP（requires_download），native 已接管 .vue。
vim.env.FAKE_RESOLVE_ERROR = "requires_download"
zedext.setup(vim.tbl_extend("force", base, { native = { vue_ls = { cmd = { fake_lsp } } } }))
check(
  "setup 后 vue_ls 状态是 enabled",
  native.state.vue_ls == "enabled",
  vim.inspect(native.state)
)
vim.fn.writefile({}, call_log)
notify_calls = {}
local buf = open_ft("App.vue", "vue")
local clients = wait_client(buf, "vue_ls")
check(
  "native 的 vue_ls 照常 attach 且 initialized=true",
  #clients == 1 and clients[1].initialized == true,
  vim.inspect(vim.tbl_map(function(c)
    return { name = c.name, initialized = c.initialized }
  end, vim.lsp.get_clients({ bufnr = buf })))
)
check("已接管的 filetype 不再解析扩展", #resolve_ids() == 0, vim.inspect(resolve_ids()))
check("没有 ERROR 级 notify", #errors() == 0, vim.inspect(errors()))
check(
  "文案里没有「需要自动下载 LSP」",
  has_text("需要自动下载 LSP") == nil,
  vim.inspect(vim.tbl_map(function(n)
    return n.msg
  end, notify_calls))
)
check("没有注册 zedext-vue 配置", vim.lsp.config["zedext-vue"] == nil)
check(
  "没有 zedext-vue 客户端",
  #vim.lsp.get_clients({ bufnr = buf, name = "zedext-vue" }) == 0
)
cleanup(buf, "vue_ls")

-- ② 第二重风险：扩展本可解析时，不能与 native 抢同一个 filetype。
vim.env.FAKE_RESOLVE_ERROR = nil
vim.env.FAKE_RESOLVE_COMMAND = fake_lsp
zedext.refresh()
zedext.setup(vim.tbl_extend("force", base, { native = { vue_ls = { cmd = { fake_lsp } } } }))
vim.fn.writefile({}, call_log)
notify_calls = {}
buf = open_ft("Dup.vue", "vue")
clients = wait_client(buf, "vue_ls")
check(
  "扩展可解析时 native 的 vue_ls 仍 attach",
  #clients == 1 and clients[1].initialized == true
)
check("扩展本可解析也不解析", #resolve_ids() == 0, vim.inspect(resolve_ids()))
check("同 filetype 没有 zedext-vue 配置", vim.lsp.config["zedext-vue"] == nil)
check(
  "同 filetype 没有第二个客户端",
  #vim.lsp.get_clients({ bufnr = buf, name = "zedext-vue" }) == 0,
  vim.inspect(vim.tbl_map(function(c)
    return c.name
  end, vim.lsp.get_clients({ bufnr = buf })))
)
cleanup(buf, "vue_ls", "zedext-vue")

-- ③ 用户自己配了同名客户端：native 不注册，但那个 filetype 也已被占住。
reset_lsp_config("yaml_ls")
vim.lsp.config("yaml_ls", { cmd = { "sh" }, filetypes = { "yaml" } })
zedext.refresh()
vim.env.FAKE_RESOLVE_COMMAND = nil
notify_calls = {}
zedext.setup(vim.tbl_extend("force", base, { native = { yaml_ls = { cmd = { fake_lsp } } } }))
check(
  "用户配置时 native 状态是 user-config",
  native.state.yaml_ls == "user-config",
  vim.inspect(native.state)
)
vim.fn.writefile({}, call_log)
notify_calls = {}
buf = open_ft("notes.yaml", "yaml")
vim.wait(500, function()
  return false
end, 50)
check(
  "user-config 的 filetype 也不解析扩展",
  #resolve_ids() == 0,
  vim.inspect(resolve_ids())
)
check("user-config 的 filetype 没有 ERROR 级 notify", #errors() == 0, vim.inspect(errors()))
check("user-config 的 filetype 不注册 zedext-yaml", vim.lsp.config["zedext-yaml"] == nil)
cleanup(buf, "yaml_ls")

-- ④ setup 之前已经开着的 .vue：native 必须先初始化，补扫 buffer 时才能让扩展让路。
-- 先把上一个场景的 FileType autocmd 摘掉，模拟「插件还没 setup 就有 buffer」的启动顺序。
pcall(vim.api.nvim_del_augroup_by_name, "zedext_auto_enable")
zedext.refresh()
buf = open_ft("Early.vue", "vue")
vim.fn.writefile({}, call_log)
notify_calls = {}
zedext.setup(vim.tbl_extend("force", base, { native = { vue_ls = { cmd = { fake_lsp } } } }))
check("setup 前开着的 .vue 不解析扩展", #resolve_ids() == 0, vim.inspect(resolve_ids()))
check("setup 前开着的 .vue 没有 ERROR 级 notify", #errors() == 0, vim.inspect(errors()))
check(
  "setup 前开着的 .vue 不出现「需要自动下载 LSP」",
  has_text("需要自动下载 LSP") == nil
)
check("setup 前开着的 .vue 不注册 zedext-vue", vim.lsp.config["zedext-vue"] == nil)
cleanup(buf, "vue_ls")

-- ⑤ 不回归：native = false 时扩展路径照旧 attach。
vim.env.FAKE_RESOLVE_COMMAND = fake_lsp
zedext.refresh()
zedext.setup(vim.tbl_extend("force", base, { native = false }))
vim.fn.writefile({}, call_log)
notify_calls = {}
buf = open_ft("Legacy.vue", "vue")
clients = wait_client(buf, "zedext-vue")
check(
  "native=false 时扩展路径照旧 attach",
  #clients == 1 and clients[1].initialized == true,
  vim.inspect(vim.tbl_map(function(c)
    return { name = c.name, initialized = c.initialized }
  end, vim.lsp.get_clients({ bufnr = buf })))
)
check(
  "native=false 时解析了一次 vue",
  vim.deep_equal(resolve_ids(), { "vue" }),
  vim.inspect(resolve_ids())
)
local enabled_notice = has_text("已启用 zedext-vue")
check(
  "native=false 时 INFO 说明已启用 zedext-vue",
  enabled_notice ~= nil and enabled_notice.level == vim.log.levels.INFO,
  vim.inspect(notify_calls)
)
check("native=false 时没有 ERROR 级 notify", #errors() == 0, vim.inspect(errors()))
cleanup(buf, "zedext-vue")

local orig_enable = zedext.enable
zedext.enable = function()
  error("boom")
end
vim.fn.writefile({}, call_log)
notify_calls = {}
buf = open_ft("Boom.yaml", "yaml")
local boom_errors = errors()
check(
  "自动启用抛错时 ERROR 通知带出错误",
  #boom_errors == 1
    and boom_errors[1]:find("自动启用 yaml 出错", 1, true) ~= nil
    and boom_errors[1]:find("boom", 1, true) ~= nil,
  vim.inspect(boom_errors)
)
notify_calls = {}
local boom_buf = open_ft("Boom2.yaml", "yaml")
check("失败的扩展不再重试", #errors() == 0, vim.inspect(errors()))
check("没有注册 zedext-yaml", vim.lsp.config["zedext-yaml"] == nil)
zedext.enable = orig_enable
cleanup(boom_buf, "zedext-yaml")
cleanup(buf, "zedext-yaml")

vim.notify = orig_notify
vim.env.FAKE_LIST_JSON = nil
vim.env.FAKE_CALL_LOG = nil
vim.env.FAKE_RESOLVE_COMMAND = nil
vim.env.FAKE_RESOLVE_ERROR = nil

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
