-- 准入验收（第四条）：真 CLI + 真 csharp 扩展 wasm + 真 csharp-ls。
--
-- 需要四个条件，缺一个就 SKIP（exit 0）：
--   ZDEXT_BIN            指向编译好的 zdext
--   ZDEXT_TEST_DATA_DIR  已安装 csharp 1.3.0 的 data 目录
--   PATH 里有 csharp-ls（dotnet tool install -g csharp-ls）
--   PATH 里有 dotnet（csharp-ls 加载工程要 .NET SDK）
--
-- 验的是闭环：C# 成员补全真的返回候选、语法错误真的报诊断。
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)

local function skip(reason)
  print("SKIP: " .. reason)
  os.exit(0)
end

local bin = vim.env.ZDEXT_BIN
local data_dir = vim.env.ZDEXT_TEST_DATA_DIR
if not bin or not data_dir then
  skip("未设置 ZDEXT_BIN / ZDEXT_TEST_DATA_DIR")
end
if vim.fn.executable(bin) ~= 1 then
  skip("ZDEXT_BIN 不可执行：" .. bin)
end
local wasm = vim.fs.joinpath(data_dir, "extensions", "csharp", "1.3.0", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 csharp 1.3.0：" .. wasm)
end
local lsp = vim.fn.exepath("csharp-ls")
if lsp == "" then
  skip("PATH 里没有 csharp-ls（dotnet tool install -g csharp-ls）")
end
if vim.fn.exepath("dotnet") == "" then
  skip("PATH 里没有 dotnet（csharp-ls 需要 .NET SDK）")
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

-- csharp-ls 必须有工程文件才能起：它按 workspace 根找 .csproj/.sln，找不到直接崩
-- （`no or .csproj/.fsproj or sln files found`）。所以测试目录里放一个最小 csproj。
-- 目录固定到缓存里：csharp-ls 加载工程会写 obj/ 与 bin/，别落进仓库。
local workdir = vim.fs.joinpath(vim.fn.stdpath("cache"), "zedext-e2e-csharp")
vim.fn.mkdir(workdir, "p")
vim.cmd("cd " .. vim.fn.fnameescape(workdir))
local csproj = vim.fs.joinpath(workdir, "Probe.csproj")
if vim.fn.filereadable(csproj) ~= 1 then
  vim.fn.writefile({
    '<Project Sdk="Microsoft.NET.Sdk">',
    "  <PropertyGroup>",
    "    <TargetFramework>net10.0</TargetFramework>",
    "    <ImplicitUsings>disable</ImplicitUsings>",
    "  </PropertyGroup>",
    "</Project>",
  }, csproj)
end
-- 清空 NuGet 源：工程没有任何 PackageReference，隐式 restore 本来就不需要网络；
-- 显式清空后即使机器在受限网络里也不会卡在 nuget.org 的超时上（那是分钟级抖动）。
local nuget = vim.fs.joinpath(workdir, "nuget.config")
if vim.fn.filereadable(nuget) ~= 1 then
  vim.fn.writefile({
    '<?xml version="1.0" encoding="utf-8"?>',
    "<configuration>",
    "  <packageSources>",
    "    <clear />",
    "  </packageSources>",
    "</configuration>",
  }, nuget)
end
local good = vim.fs.joinpath(workdir, "Good.cs")
vim.fn.writefile({
  "class Good",
  "{",
  "    static void Main()",
  "    {",
  '        string s = "world";',
  "        s.ToU",
  "    }",
  "}",
}, good)
local bad = vim.fs.joinpath(workdir, "Bad.cs")
vim.fn.writefile({ "class Bad", "{", "    void M( }", "}" }, bad)

local zedext = require("zedext")
zedext.setup({ bin = bin, data_dir = data_dir, conflict = "warn", lsp_autostart = true })

local t_enable = vim.uv.hrtime()
check("enable 成功", zedext.enable("csharp") == true)
print(
  ("  耗时：enable（含 resolve 子进程）%.0f ms"):format((vim.uv.hrtime() - t_enable) / 1e6)
)
local cfg = vim.lsp.config["zedext-csharp"]
check(
  "cmd[1] 是真实的 csharp-ls",
  cfg ~= nil and cfg.cmd ~= nil and cfg.cmd[1] == lsp,
  cfg and vim.inspect(cfg.cmd)
)
-- Neovim 侧 filetype 用 `cs`（扩展声明的是语言名 CSharp，path_suffixes 是 cs）。
check("filetypes 含 cs", cfg ~= nil and vim.tbl_contains(cfg.filetypes or {}, "cs"))

-- 语法错误：csharp-ls（Roslyn）应当把 Bad.cs 的诊断送到 Neovim。诊断文案随 .NET 的 UI 语言变，
-- 所以只断言「有诊断」并把样本打出来，不断言具体措辞。
vim.cmd("edit " .. vim.fn.fnameescape(bad))
vim.bo.filetype = "cs"
local buf_bad = vim.api.nvim_get_current_buf()
local got_client = vim.wait(120000, function()
  return #vim.lsp.get_clients({ bufnr = buf_bad }) == 1
end, 100)
check("csharp-ls 客户端附到 cs buffer", got_client, tostring(#vim.lsp.get_clients()))
local t_attach = vim.uv.hrtime()
print(("  耗时：enable→客户端 attach %.0f ms"):format((t_attach - t_enable) / 1e6))

-- 诊断通道：csharp-ls 声明的是 **pull 诊断**（`diagnosticProvider`，`workspaceDiagnostics = true`），
-- 一旦客户端宣告 `textDocument.diagnostic`（Neovim 0.11 默认就宣告），它就不再 push。所以这里的
-- 证据只能来自 pull：Neovim 会在 didOpen/didChange 后自动拉一次，本机实测 5–13 s 落到
-- `vim.diagnostic`（namespace 与 client 的 ns 不同，别用 client ns 去取）。
-- 冷启动时自动那一次可能落在工程还没载入完成的时候（拿到空表后不会自动重试），所以等不到就
-- 摸 buffer（同内容 → 版本 +1 → didChange，跟着 :write 触发 didSave）逼 Neovim 重拉；
-- 再不行就自己发一次 `textDocument/diagnostic` 并用 client 的 handler 把结果写进诊断缓冲区
-- （和 Neovim 内部做的事一致）。诊断文案随 .NET 的 UI 语言变，只断言「有诊断」并打样本。
local function pull_diagnostics(buf)
  local uri = vim.uri_from_bufnr(buf)
  local resp = vim.lsp.buf_request_sync(buf, "textDocument/diagnostic", {
    textDocument = { uri = uri },
  }, 20000)
  for client_id, item in pairs(resp or {}) do
    local result = item.result
    if result and result.items and #result.items > 0 then
      -- 用 Neovim 自己的 pull 处理器把结果写进诊断缓冲区（就是它自动拉取时走的同一条路径，
      -- 包括把 LSP Diagnostic 转成 vim.diagnostic 条目）
      vim.lsp.diagnostic.on_diagnostic(nil, result, {
        client_id = client_id,
        bufnr = buf,
        method = "textDocument/diagnostic",
        params = { textDocument = { uri = uri } },
      })
      return #result.items
    end
  end
  return 0
end

local diag_ok = vim.wait(20000, function()
  return #vim.diagnostic.get(buf_bad) > 0
end, 200)
local channel = diag_ok and "Neovim 自动 pull" or nil
local attempts = 0
while not diag_ok and attempts < 4 do
  attempts = attempts + 1
  local lines = vim.api.nvim_buf_get_lines(buf_bad, 0, -1, false)
  vim.api.nvim_buf_set_lines(buf_bad, 0, -1, false, lines)
  vim.cmd("silent write")
  diag_ok = vim.wait(8000, function()
    return #vim.diagnostic.get(buf_bad) > 0
  end, 200)
  if diag_ok then
    channel = "摸 buffer 后自动 pull"
    break
  end
  if pull_diagnostics(buf_bad) > 0 then
    diag_ok = #vim.diagnostic.get(buf_bad) > 0
    channel = "本测试手动 pull"
  end
end
local diags = vim.diagnostic.get(buf_bad)
print(
  ("  耗时：attach→首条诊断 %.0f ms（摸 buffer %d 次；通道：%s）"):format(
    (vim.uv.hrtime() - t_attach) / 1e6,
    attempts,
    channel or "无"
  )
)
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

-- 成员补全：`string s` 上打 `s.ToU`，期望拿到 `ToUpper` 一类的成员。
vim.cmd("edit " .. vim.fn.fnameescape(good))
vim.bo.filetype = "cs"
local buf_good = vim.api.nvim_get_current_buf()
vim.wait(120000, function()
  return #vim.lsp.get_clients({ bufnr = buf_good }) == 1
end, 100)

local function completion_at(buf, line, character)
  local resp = vim.lsp.buf_request_sync(buf, "textDocument/completion", {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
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
  items = completion_at(buf_good, 5, 13) -- 第 6 行 `        s.ToU` 末尾
  if items and #items > 0 then
    break
  end
  vim.wait(3000, function()
    return false
  end, 100)
end
print(
  ("  耗时：补全请求总耗时（含工程加载等待）%.0f ms"):format(
    (vim.uv.hrtime() - t_comp) / 1e6
  )
)
check("真补全非空", items ~= nil and #items > 0, items and ("#items=" .. #items) or "nil")
local labels = {}
local has_to_upper = false
for _, item in ipairs(items or {}) do
  if tostring(item.label) == "ToUpper" then
    has_to_upper = true
  end
  if #labels < 3 then
    labels[#labels + 1] = tostring(item.label)
  end
end
check("补全里出现 string 成员 ToUpper", has_to_upper, table.concat(labels, ", "))
if #labels > 0 then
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
local leftover = vim.system({ "pgrep", "-f", "csharp-ls" }, { text = true }):wait()
check("退出后无残留 csharp-ls 进程", leftover.code == 1, leftover.stdout)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
