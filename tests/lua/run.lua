-- Lua 侧 headless 测试：不依赖 plenary，直接跑 `nvim --headless -l tests/lua/run.lua`。
-- 覆盖：列表渲染、install 失败提示、resolved -> vim.lsp.config 映射、撞车 warn、enabled.json。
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

local exts = zedext.list_extensions()
check("list 返回一条 demo", exts ~= nil and #exts == 1 and exts[1].id == "demo")

-- :ZedExt 列表可见（stub vim.ui.select）
local captured
local orig_select = vim.ui.select
vim.ui.select = function(items, opts)
  captured = { items = items, prompt = opts.prompt }
end
vim.cmd("ZedExt")
check(
  ":ZedExt 列表可见且带 pending 标记",
  captured ~= nil
    and #captured.items == 1
    and captured.items[1].text:find("demo") ~= nil
    and captured.items[1].text:find("未准入") ~= nil,
  captured and captured.items[1] and captured.items[1].text
)
vim.ui.select = orig_select

-- enable：resolved -> vim.lsp.config 映射
local orig_lsp_enable = vim.lsp.enable
vim.lsp.enable = function() end
local ok = zedext.enable("demo")
local cfg = vim.lsp.config["zedext-demo"]
check("enable 成功", ok == true)
check(
  "cmd 映射",
  cfg ~= nil and vim.deep_equal(cfg.cmd, { "demo_ls", "--stdio" }),
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 映射", cfg ~= nil and vim.deep_equal(cfg.filetypes, { "demo" }))
check("init_options 映射", cfg ~= nil and cfg.init_options ~= nil and cfg.init_options.a == 1)
check("settings 映射", cfg ~= nil and cfg.settings ~= nil and cfg.settings.b == 2)
check("env 映射", cfg ~= nil and cfg.env ~= nil and cfg.env.DEMO == "1")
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
rawset(vim.lsp.config, "zedext-demo", nil)
notified = {}

-- conflict=skip 也跳过
zedext.setup({ bin = fake, data_dir = data_dir, conflict = "skip", lsp_autostart = false })
rawset(vim.lsp.config, "zedext-demo", { cmd = { "user_ls" } })
ok = zedext.enable("demo")
check("conflict=skip 跳过", ok == false)
rawset(vim.lsp.config, "zedext-demo", nil)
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

-- resolve 失败：错误 JSON + 退出码 3 -> enable 失败提示
vim.env.FAKE_RESOLVE_ERROR = "1"
ok = zedext.enable("demo")
check("resolve 失败时 enable 返回 false", ok == false)
check(
  "resolve 失败有 error 级 notify（host_not_implemented）",
  #notified > 0 and notified[#notified].msg:find("host_not_implemented") ~= nil,
  notified[#notified] and notified[#notified].msg
)
vim.env.FAKE_RESOLVE_ERROR = nil
notified = {}

-- disable
zedext.disable("demo")
check("disable 清除 enabled 状态", zedext.is_enabled("demo") == false)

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
