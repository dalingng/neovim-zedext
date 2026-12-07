-- 端到端测试：真 CLI + 真扩展 wasm + 假 LSP 脚本。
-- 需要：ZEDEXT_BIN 指向编译好的 release 二进制，ZEDEXT_TEST_DATA_DIR 指向已安装
-- emmylua 0.20.2 的 data 目录。缺任一条件或扩展未装时跳过（exit 0）。
-- 验证：vim.lsp.config["zedext-emmylua"] 拿到真实 cmd/init_options/settings，
-- 并且假 LSP 脚本真的被启动（其日志文件出现）。
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)

local function skip(reason)
  print("SKIP: " .. reason)
  os.exit(0)
end

local bin = vim.env.ZEDEXT_BIN
local data_dir = vim.env.ZEDEXT_TEST_DATA_DIR
if not bin or not data_dir then
  skip("未设置 ZEDEXT_BIN / ZEDEXT_TEST_DATA_DIR")
end
if vim.fn.executable(bin) ~= 1 then
  skip("ZEDEXT_BIN 不可执行：" .. bin)
end
local wasm = vim.fs.joinpath(data_dir, "extensions", "emmylua", "0.20.2", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 emmylua 0.20.2：" .. wasm)
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local bin_dir = vim.fs.joinpath(tmp, "bin")
vim.fn.mkdir(bin_dir, "p")
local log = "/tmp/zedext-e2e.log"
vim.fn.delete(log)
-- 用会完成 initialize 握手的最小 LSP（node 实现），这样 Neovim 才真正托管它，
-- 退出时才能验证「无残留」。
local fake = vim.fs.joinpath(bin_dir, "emmylua_ls")
local helper = vim.fs.joinpath(root, "tests", "lua", "fake-lsp.js")
assert(vim.fn.filereadable(helper) == 1, "缺少 tests/lua/fake-lsp.js")
vim.fn.writefile(vim.fn.readfile(helper), fake)
vim.fn.setfperm(fake, "rwxr-xr-x")
vim.env.FAKE_LSP_LOG = log

-- 前置假 LSP 到 PATH；CLI 继承该环境。
vim.env.PATH = bin_dir .. ":" .. vim.env.PATH

local failures = {}
local function check(name, cond, detail)
  if cond then
    print("ok - " .. name)
  else
    local line = name .. (detail and (": " .. tostring(detail)) or "")
    failures[#failures + 1] = line
    print("not ok - " .. line)
  end
end

local zedext = require("zedext")
zedext.setup({ bin = bin, data_dir = data_dir, conflict = "warn", lsp_autostart = true })

check("enable 成功", zedext.enable("emmylua") == true)

local cfg = vim.lsp.config["zedext-emmylua"]
check(
  "cmd[1] 指向假 LSP",
  cfg ~= nil and cfg.cmd ~= nil and cfg.cmd[1] == fake,
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 含 lua", cfg ~= nil and vim.tbl_contains(cfg.filetypes or {}, "lua"))
check(
  "init_options / settings 字段已设置",
  cfg ~= nil and cfg.init_options ~= nil or cfg.settings ~= nil
)

-- 打开 .lua 文件并设置 filetype，触发 vim.lsp.enable 启动假 LSP。
-- （`-u NONE` 下 filetype 检测是关的，直接设 buftype 更明确。）
local sample = vim.fs.joinpath(tmp, "sample.lua")
vim.fn.writefile({ "local x = 1" }, sample)
vim.cmd("edit " .. vim.fn.fnameescape(sample))
vim.bo.filetype = "lua"

local started = vim.wait(8000, function()
  return vim.fn.filereadable(log) == 1
end, 100)
check("假 LSP 脚本被真正启动（日志出现）", started, log)
local managed = vim.wait(5000, function()
  return #vim.lsp.get_clients() == 1
end, 100)
check("Neovim 已托管该 LSP 客户端", managed, tostring(#vim.lsp.get_clients()))
local initialized = vim.wait(5000, function()
  return vim.fn.filereadable(log) == 1 and #vim.fn.readfile(log) > 1
end, 100)
check("LSP 完成 initialize 握手", initialized, log)

-- 停 LSP 并确认进程真的退出（`-l` 脚本模式直接 qall 不等子进程）。
for _, client in ipairs(vim.lsp.get_clients()) do
  if client.stop then
    client:stop(true)
  else
    vim.lsp.stop_client(client.id, true)
  end
end
vim.wait(5000, function()
  return #vim.lsp.get_clients() == 0
end, 100)
local pid = nil
if vim.fn.filereadable(log) == 1 then
  local first = vim.fn.readfile(log)[1] or ""
  pid = first:match("pid=(%d+)")
end
if pid then
  local alive = vim.fn.system({ "kill", "-0", pid })
  check("stop_client 后假 LSP 进程已退出（无残留）", vim.v.shell_error ~= 0, alive)
else
  check("能从日志里取到假 LSP 的 pid", false, log)
end

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
