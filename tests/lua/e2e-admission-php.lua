-- 准入验收（第二条）：真 CLI + 真 php 扩展 wasm + 真 intelephense LSP。
--
-- 需要三个条件，缺一个就 SKIP（exit 0）：
--   ZEDEXT_BIN            指向编译好的 zedext
--   ZEDEXT_TEST_DATA_DIR  已安装 php 0.5.4 的 data 目录
--   PATH 里有 intelephense（npm i -g intelephense）
--
-- 验的是闭环：内置函数补全真的返回候选、未定义函数真的报诊断。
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
local wasm = vim.fs.joinpath(data_dir, "extensions", "php", "0.5.4", "extension.wasm")
if vim.fn.filereadable(wasm) ~= 1 then
  skip("未安装 php 0.5.4：" .. wasm)
end
local lsp = vim.fn.exepath("intelephense")
if lsp == "" then
  skip("PATH 里没有 intelephense（npm i -g intelephense）")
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

-- 文件必须落在 workspace 根内：插件把 root_dir 设成 worktree 根，根外的文档 server 会忽略。
local tmp = vim.fs.joinpath(root, "tests", "tmp-admission-php")
vim.fn.delete(tmp, "rf")
vim.fn.mkdir(tmp, "p")
local good = vim.fs.joinpath(tmp, "good.php")
vim.fn.writefile({ "<?php", '$name = "world";', "str" }, good)
local bad = vim.fs.joinpath(tmp, "bad.php")
vim.fn.writefile({ "<?php", "unknown_function_zz();", "" }, bad)

local zedext = require("zedext")
zedext.setup({ bin = bin, data_dir = data_dir, conflict = "warn", lsp_autostart = true })

local t_enable = vim.uv.hrtime()
check("enable 成功", zedext.enable("php") == true)
print(
  ("  耗时：enable（含 resolve 子进程）%.0f ms"):format((vim.uv.hrtime() - t_enable) / 1e6)
)
local cfg = vim.lsp.config["zedext-php"]
check(
  "cmd[1] 是真实的 intelephense",
  cfg ~= nil and cfg.cmd ~= nil and cfg.cmd[1] == lsp,
  cfg and vim.inspect(cfg.cmd)
)
check("filetypes 含 php", cfg ~= nil and vim.tbl_contains(cfg.filetypes or {}, "php"))

-- 未定义函数：intelephense 应当把诊断推给 Neovim。
vim.cmd("edit " .. vim.fn.fnameescape(bad))
vim.bo.filetype = "php"
local buf_bad = vim.api.nvim_get_current_buf()
local got_client = vim.wait(20000, function()
  return #vim.lsp.get_clients({ bufnr = buf_bad }) == 1
end, 100)
check("intelephense 客户端附到 php buffer", got_client, tostring(#vim.lsp.get_clients()))
local t_attach = vim.uv.hrtime()
print(("  耗时：enable→客户端 attach %.0f ms"):format((t_attach - t_enable) / 1e6))

local diag_ok = vim.wait(20000, function()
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

-- 内置函数补全：在 "str" 之后请求一次，intelephense 应先建索引。
vim.cmd("edit " .. vim.fn.fnameescape(good))
vim.bo.filetype = "php"
local buf_good = vim.api.nvim_get_current_buf()
vim.wait(20000, function()
  return #vim.lsp.get_clients({ bufnr = buf_good }) == 1
end, 100)

local function completion_at(line, character)
  local resp = vim.lsp.buf_request_sync(buf_good, "textDocument/completion", {
    textDocument = { uri = vim.uri_from_bufnr(buf_good) },
    position = { line = line, character = character },
  }, 15000)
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
  items = completion_at(2, 3) -- 第 3 行的 "str" 之后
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

-- root_dir：cd 到带 .git 的 A 目录，打开 B 目录（无项目标记）的 php 文件。
-- 旧实现 root_dir 写死 getcwd，会把 B 的文件判成 excluded、拿不到真诊断；
-- 现在按 buffer 找根（B 没有标记 → 退到文件所在目录），应当 attach 并拿到真诊断。
local dir_a = vim.fn.tempname()
local dir_b = vim.fn.tempname()
vim.fn.mkdir(vim.fs.joinpath(dir_a, ".git"), "p")
vim.fn.mkdir(dir_b, "p")
local cross = vim.fs.joinpath(dir_b, "cross.php")
vim.fn.writefile({ "<?php", "unknown_function_zz();", "" }, cross)
vim.cmd("cd " .. vim.fn.fnameescape(dir_a))
vim.cmd("edit " .. vim.fn.fnameescape(cross))
vim.bo.filetype = "php"
local buf_cross = vim.api.nvim_get_current_buf()
local cross_attach = vim.wait(20000, function()
  return #vim.lsp.get_clients({ bufnr = buf_cross }) == 1
end, 100)
check("跨目录打开的 php buffer 也 attach（不必重新 :e）", cross_attach)
local cross_client = vim.lsp.get_clients({ bufnr = buf_cross })[1]
check(
  "客户端 root_dir 是文件所在目录，不是 cwd",
  cross_client ~= nil and cross_client.root_dir == dir_b,
  cross_client and tostring(cross_client.root_dir)
)
local cross_diag = vim.wait(20000, function()
  return #vim.diagnostic.get(buf_cross) > 0
end, 200)
local cross_msgs = {}
for _, diag in ipairs(vim.diagnostic.get(buf_cross)) do
  cross_msgs[#cross_msgs + 1] = diag.message
end
local cross_text = table.concat(cross_msgs, " ")
check(
  "跨目录 buffer 拿到真诊断（不是 excluded）",
  cross_diag and #cross_msgs > 0 and not cross_text:find("excluded"),
  cross_text
)
if #cross_msgs > 0 then
  print("  跨目录诊断样本：" .. cross_msgs[1])
end

for _, client in ipairs(vim.lsp.get_clients()) do
  if client.stop then
    client:stop(true)
  end
end
vim.wait(8000, function()
  return #vim.lsp.get_clients() == 0
end, 100)
local leftover = vim.system({ "pgrep", "-f", "intelephense" }, { text = true }):wait()
check("退出后无残留 intelephense 进程", leftover.code == 1, leftover.stdout)

vim.fn.delete(tmp, "rf")
vim.fn.delete(dir_a, "rf")
vim.fn.delete(dir_b, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cquit 1")
end
print("PASSED")
vim.cmd("qall!")
