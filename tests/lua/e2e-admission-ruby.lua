-- 准入验收（第三条）：真 CLI + 真 ruby 扩展 wasm + 真 ruby-lsp。
--
-- 需要三个条件，缺一个就 SKIP（exit 0）：
--   ZEDEXT_BIN            指向编译好的 zedext
--   ZEDEXT_TEST_DATA_DIR  已安装 ruby 0.16.22 的 data 目录
--   PATH 里有 ruby-lsp（gem install ruby-lsp）
--
-- 验的是闭环：String 方法补全真的返回候选、语法错误真的报诊断。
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
local wasm = vim.fs.joinpath(data_dir, "extensions", "ruby", "0.16.22", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 ruby 0.16.22：" .. wasm)
end
local lsp = vim.fn.exepath("ruby-lsp")
if lsp == "" then
  skip("PATH 里没有 ruby-lsp（gem install ruby-lsp）")
end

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

-- worktree 根固定成缓存目录：ruby-lsp 首次会在项目根写 .ruby-lsp/Gemfile 并跑一次
-- bundle install（几十秒），复用同一目录才能让第二次跑得快，也避免往仓库里写东西。
-- 插件把 root_dir 设成 worktree 根，文档必须落在它里面。
local workdir = vim.fs.joinpath(vim.fn.stdpath("cache"), "zedext-e2e-ruby")
vim.fn.mkdir(workdir, "p")
vim.cmd("cd " .. vim.fn.fnameescape(workdir))
local good = vim.fs.joinpath(workdir, "good.rb")
vim.fn.writefile({ '"world".up' }, good)
local bad = vim.fs.joinpath(workdir, "bad.rb")
vim.fn.writefile({ "def broken(" }, bad)

local zedext = require("zedext")
zedext.setup({ bin = bin, data_dir = data_dir, conflict = "warn", lsp_autostart = true })

local t_enable = vim.uv.hrtime()
check("enable 成功", zedext.enable("ruby") == true)
print(
  ("  耗时：enable（含 resolve 子进程）%.0f ms"):format((vim.uv.hrtime() - t_enable) / 1e6)
)
local cfg = vim.lsp.config["zedext-ruby"]
check(
  "cmd[1] 是真实的 ruby-lsp",
  cfg ~= nil and cfg.cmd ~= nil and cfg.cmd[1] == lsp,
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 含 ruby", cfg ~= nil and vim.tbl_contains(cfg.filetypes or {}, "ruby"))

-- 语法错误：ruby-lsp 应当把诊断推给 Neovim。
vim.cmd("edit " .. vim.fn.fnameescape(bad))
vim.bo.filetype = "ruby"
local buf_bad = vim.api.nvim_get_current_buf()
local got_client = vim.wait(120000, function()
  return #vim.lsp.get_clients({ bufnr = buf_bad }) == 1
end, 100)
check("ruby-lsp 客户端附到 ruby buffer", got_client, tostring(#vim.lsp.get_clients()))
local t_attach = vim.uv.hrtime()
print(("  耗时：enable→客户端 attach %.0f ms"):format((t_attach - t_enable) / 1e6))

local diag_ok = vim.wait(60000, function()
  return #vim.diagnostic.get(buf_bad) > 0
end, 200)
local diags = vim.diagnostic.get(buf_bad)
print(("  耗时：attach→首条诊断 %.0f ms"):format((vim.uv.hrtime() - t_attach) / 1e6))
check("真诊断送达", diag_ok and #diags > 0, vim.inspect(diags))
if #diags > 0 then
  print(
    ("  诊断样本：[%s] %s @ %d:%d"):format(
      diags[1].source or "?",
      diags[1].message,
      diags[1].lnum + 1,
      diags[1].col + 1
    )
  )
end

-- String 方法补全：在 `"world".up` 之后请求一次（字面量接收者才有类型，变量赋值 ruby-lsp 推不出来）。
vim.cmd("edit " .. vim.fn.fnameescape(good))
vim.bo.filetype = "ruby"
local buf_good = vim.api.nvim_get_current_buf()
vim.wait(60000, function()
  return #vim.lsp.get_clients({ bufnr = buf_good }) == 1
end, 100)

local function completion_at(line, character)
  local resp = vim.lsp.buf_request_sync(buf_good, "textDocument/completion", {
    textDocument = { uri = vim.uri_from_bufnr(buf_good) },
    position = { line = line, character = character },
  }, 60000)
  if not resp then
    return nil
  end
  for _, item in pairs(resp) do
    if item.result then
      return item.result.items or item.result
    end
  end
  return nil
end

local items
local t_comp = vim.uv.hrtime()
for _ = 1, 3 do
  items = completion_at(0, 10) -- 第 1 行 `"world".up` 之后
  if items and #items > 0 then
    break
  end
  vim.wait(3000, function()
    return false
  end, 100)
end
print(
  ("  耗时：补全请求总耗时（含索引等待）%.0f ms"):format(
    (vim.uv.hrtime() - t_comp) / 1e6
  )
)
check("真补全非空", items ~= nil and #items > 0, items and ("#items=" .. #items) or "nil")
if items and #items > 0 then
  local labels = {}
  for i = 1, math.min(3, #items) do
    labels[i] = tostring(items[i].label)
  end
  print("  补全样本：" .. table.concat(labels, ", "))
end

for _, client in ipairs(vim.lsp.get_clients()) do
  if client.stop then
    client:stop(true)
  end
end
vim.wait(8000, function()
  return #vim.lsp.get_clients() == 0
end, 100)
-- ruby-lsp 启动后会在后台准备 composed bundle（`bundle update ruby-lsp debug prism rbs`），
-- 那是它自己派生、不受 client:stop 管的子进程；先按 PID 清掉它，否则会把上游的后台任务当成我们的残留。
local found = vim.system({ "pgrep", "-f", "bundle update ruby-lsp" }, { text = true }):wait()
for pid in ((found.stdout or ""):gmatch("%d+")) do
  vim.system({ "kill", pid }):wait()
end
vim.wait(1000, function()
  return false
end, 100)
local leftover = vim.system({ "pgrep", "-f", "bin/ruby-lsp" }, { text = true }):wait()
check("退出后无残留 ruby-lsp 进程", leftover.code == 1, leftover.stdout)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
