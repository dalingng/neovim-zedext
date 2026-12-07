-- 验收（#17）：插件侧主动 pull 诊断，让只做 pull 的服务端（csharp-ls）在 Neovim 里
-- 也能拿到诊断。三轮冷启动，每轮都是全新工程目录（csharp-ls 重新载入）：
--   1) setup({ diagnostics = { pull = { "csharp" } } }) → 20 s 内拿到真诊断（通道：插件 pull）
--   2) 同样配置再冷启动一次 → 仍然 20 s 内拿到（证明可复现，不是一次性碰运气）
--   3) setup({ diagnostics = { pull = {} } })（默认）→ 20 s 内零诊断（证明是这张卡的效果）
--
-- 需要四个条件，缺一个就 SKIP（exit 0）：
--   ZEDEXT_BIN            指向编译好的 zedext
--   ZEDEXT_TEST_DATA_DIR  已安装 csharp 1.3.0 的 data 目录
--   PATH 里有 csharp-ls（dotnet tool install -g csharp-ls）
--   PATH 里有 dotnet（csharp-ls 加载工程要 .NET SDK）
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
local wasm = vim.fs.joinpath(data_dir, "extensions", "csharp", "1.3.0", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 csharp 1.3.0：" .. wasm)
end
if vim.fn.exepath("csharp-ls") == "" then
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

-- 每轮一个全新工程目录；整棵放缓存里，csharp-ls 的 obj/bin 不落进仓库。
-- 跑之前先整棵删掉：csharp-ls 的工程载入缓存与我们的目录都从零开始（冷启动）。
local base = vim.fs.joinpath(vim.fn.stdpath("cache"), "zedext-e2e-csharp")
vim.fn.delete(base, "rf")
vim.fn.mkdir(base, "p")

local function write_project(dir)
  vim.fn.mkdir(dir, "p")
  -- csharp-ls 按 workspace 根找 .csproj/.sln，找不到直接崩。
  vim.fn.writefile({
    '<Project Sdk="Microsoft.NET.Sdk">',
    "  <PropertyGroup>",
    "    <TargetFramework>net10.0</TargetFramework>",
    "    <ImplicitUsings>disable</ImplicitUsings>",
    "  </PropertyGroup>",
    "</Project>",
  }, vim.fs.joinpath(dir, "Probe.csproj"))
  -- 工程没有 PackageReference，隐式 restore 不需要网络；清空源避免受限网络里卡 nuget.org。
  vim.fn.writefile({
    '<?xml version="1.0" encoding="utf-8"?>',
    "<configuration>",
    "  <packageSources>",
    "    <clear />",
    "  </packageSources>",
    "</configuration>",
  }, vim.fs.joinpath(dir, "nuget.config"))
  vim.fn.writefile({ "class Bad", "{", "    void M( }", "}" }, vim.fs.joinpath(dir, "Bad.cs"))
end

local function stop_clients()
  for _, client in ipairs(vim.lsp.get_clients()) do
    if client.stop then
      pcall(client.stop, client, true)
    end
  end
  vim.wait(20000, function()
    return #vim.lsp.get_clients() == 0
  end, 100)
end

--- 跑一轮冷启动。pull_ids 为空时就是「不开启 pull」的对照组。
--- 返回 { ok, ms, diags }。
local function run_round(label, pull_ids)
  stop_clients()
  local dir = vim.fs.joinpath(base, label)
  vim.fn.delete(dir, "rf")
  write_project(dir)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.cmd("edit " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "Bad.cs")))
  vim.bo.filetype = "cs"
  local bufnr = vim.api.nvim_get_current_buf()

  local zedext = require("zedext")
  zedext.setup({
    bin = bin,
    data_dir = data_dir,
    conflict = "force",
    lsp_autostart = true,
    diagnostics = { pull = pull_ids },
  })

  local started = vim.uv.hrtime()
  local enabled = zedext.enable("csharp")
  check(("%s：enable 成功"):format(label), enabled == true)
  if not enabled then
    return { ok = false, ms = 0, diags = {} }
  end

  -- 先确认客户端真的 attach 了：否则「零诊断」的对照组说明不了任何问题。
  local attached = vim.wait(20000, function()
    return #vim.lsp.get_clients({ bufnr = bufnr }) > 0
  end, 100)
  check(("%s：csharp-ls 客户端已 attach"):format(label), attached)

  -- 20 s 内必须自己拿到诊断：测试不写文件、不手动发请求，全靠插件自己的触发点。
  local ok = vim.wait(20000, function()
    return #vim.diagnostic.get(bufnr) > 0
  end, 200)
  local ms = (vim.uv.hrtime() - started) / 1e6
  local diags = vim.diagnostic.get(bufnr)
  print(("  耗时：enable→首条诊断 %.0f ms（%s，%d 条）"):format(ms, label, #diags))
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
  return { ok = ok, ms = ms, diags = diags }
end

local pull_ids = { "csharp" }

local first = run_round("round-1-pull", pull_ids)
check("冷启动第 1 次：20 s 内拿到真诊断", first.ok, "#diags=" .. #first.diags)
if first.ok then
  print("  通道：插件 pull")
end
check(
  "首次诊断样本非空",
  first.ok and #first.diags > 0 and #(first.diags[1].message or "") > 0
)

local second = run_round("round-2-pull", pull_ids)
check("冷启动第 2 次：20 s 内拿到真诊断", second.ok, "#diags=" .. #second.diags)
if second.ok then
  print("  通道：插件 pull")
end
check(
  "第 2 次诊断样本非空",
  second.ok and #second.diags > 0 and #(second.diags[1].message or "") > 0
)

-- 对照组：同样的冷启动，但 pull 列表为空（默认配置）→ 20 s 内必须零诊断。
local off = run_round("round-3-no-pull", {})
check(
  "不开启 pull 时 20 s 内零诊断（证明效果来自本卡）",
  off.ok == false and #off.diags == 0
)
print("  通道：无（pull 未开启）")

stop_clients()
local leftover = vim.system({ "pgrep", "-f", "csharp-ls" }, { text = true }):wait()
local pids = vim.trim(leftover.stdout or "")
check("退出后无残留 csharp-ls 进程", pids == "", pids)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
