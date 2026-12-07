-- 准入验收：真 CLI + 真 toml 扩展 wasm + 真 taplo LSP。
--
-- 需要三个条件，缺一个就 SKIP（exit 0）：
--   ZEDEXT_BIN            指向编译好的 zedext
--   ZEDEXT_TEST_DATA_DIR  已安装 toml 1.1.0 的 data 目录
--   PATH 里有 taplo（cargo install taplo-cli --locked）
--
-- 验的是「闭环」而不是「配置拼对」：补全真的返回候选、诊断真的送到 Neovim。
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
local wasm = vim.fs.joinpath(data_dir, "extensions", "toml", "1.1.0", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 toml 1.1.0：" .. wasm)
end
local taplo = vim.fn.exepath("taplo")
if taplo == "" then
  skip("PATH 里没有 taplo（cargo install taplo-cli --locked）")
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

-- 文件必须落在 workspace 根内：taplo 会把根之外的文档判成 "excluded"，既不校验
-- 也不给补全（插件已把 root_dir 设成同一个 worktree 根，这里跟着用仓库根）。
local tmp = vim.fs.joinpath(root, "tests", "tmp-admission")
vim.fn.delete(tmp, "rf")
vim.fn.mkdir(tmp, "p")
-- schema 让 taplo 的补全有内容可给（没有 schema 时它只回空列表）。
local schema = {
  type = "object",
  properties = {
    server = {
      type = "object",
      properties = { port = { type = "integer" }, host = { type = "string" } },
    },
  },
}
vim.fn.writefile({ vim.json.encode(schema) }, vim.fs.joinpath(tmp, "schema.json"))
local good = vim.fs.joinpath(tmp, "good.toml")
vim.fn.writefile({ "#:schema ./schema.json", "[server]", "po" }, good)
local bad = vim.fs.joinpath(tmp, "bad.toml")
vim.fn.writefile({ "[server", "port = 1" }, bad)

local zedext = require("zedext")
zedext.setup({ bin = bin, data_dir = data_dir, conflict = "warn", lsp_autostart = true })

local t_enable = vim.uv.hrtime()
check("enable 成功", zedext.enable("toml") == true)
print(
  ("  耗时：enable（含 resolve 子进程）%.0f ms"):format((vim.uv.hrtime() - t_enable) / 1e6)
)
local cfg = vim.lsp.config["zedext-toml"]
check(
  "cmd[1] 是真实的 taplo",
  cfg ~= nil and cfg.cmd ~= nil and cfg.cmd[1] == taplo,
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 含 toml", cfg ~= nil and vim.tbl_contains(cfg.filetypes or {}, "toml"))
check("配置带 root_dir（否则 taplo 判文档 excluded）", cfg ~= nil and cfg.root_dir ~= nil)

-- 打开语法错误的文件：taplo 应当立刻把解析错误推给 Neovim。
vim.cmd("edit " .. vim.fn.fnameescape(bad))
vim.bo.filetype = "toml"
local buf_bad = vim.api.nvim_get_current_buf()
local got_client = vim.wait(15000, function()
  return #vim.lsp.get_clients({ bufnr = buf_bad }) == 1
end, 100)
check("taplo 客户端附到 toml buffer", got_client, tostring(#vim.lsp.get_clients()))
local t_attach = vim.uv.hrtime()
print(("  耗时：enable→客户端 attach %.0f ms"):format((t_attach - t_enable) / 1e6))

local diag_ok = vim.wait(15000, function()
  return #vim.diagnostic.get(buf_bad) > 0
end, 200)
local diags = vim.diagnostic.get(buf_bad)
local real_diag = diags[1] ~= nil and diags[1].message:find("excluded") == nil
print(("  耗时：attach→首条诊断 %.0f ms"):format((vim.uv.hrtime() - t_attach) / 1e6))
check("真诊断送达（语法错误）", diag_ok and real_diag, vim.inspect(diags))
if #diags > 0 then
  print(
    ("  诊断样本：%s @ %d:%d"):format(diags[1].message, diags[1].lnum + 1, diags[1].col + 1)
  )
end

-- 换到引用了 schema 的文件，请求一次补全。
vim.cmd("edit " .. vim.fn.fnameescape(good))
vim.bo.filetype = "toml"
local buf_good = vim.api.nvim_get_current_buf()
vim.wait(15000, function()
  return #vim.lsp.get_clients({ bufnr = buf_good }) == 1
end, 100)

local function completion_at(line, character)
  local resp = vim.lsp.buf_request_sync(buf_good, "textDocument/completion", {
    textDocument = { uri = vim.uri_from_bufnr(buf_good) },
    position = { line = line, character = character },
  }, 10000)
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

-- schema 是异步加载的：先等一会儿，再最多试 3 次。
local items
local t_comp = vim.uv.hrtime()
for _ = 1, 3 do
  items = completion_at(2, 2) -- 第 3 行的 "po" 之后
  if items and #items > 0 then
    break
  end
  vim.wait(3000, function()
    return false
  end, 100)
end
print(
  ("  耗时：补全请求总耗时（含 schema 加载重试）%.0f ms"):format(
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
vim.wait(5000, function()
  return #vim.lsp.get_clients() == 0
end, 100)
local leftover = vim.system({ "pgrep", "-f", "taplo lsp stdio" }, { text = true }):wait()
check("退出后无残留 taplo 进程", leftover.code == 1, leftover.stdout)

vim.fn.delete(tmp, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
