-- 安装方式实测：插件与包管理器无关，两种「零第三方管理器」的装法各真装一次。
--   ① 纯 clone 进 `site/pack/<任意名>/start/`：不写任何 init，启动即加载
--   ② Neovim 0.12+ 内置 `vim.pack`（0.11 跳过）
-- 两条都在临时 XDG_DATA_HOME 里跑子进程，不碰用户目录；CLI 用 `find_bin()` 断言，
-- 不要求本机真装了 zedext。
-- 用法（仓库根）：nvim --headless -u NONE -l tests/lua/e2e-install-methods.lua
local root = vim.fn.getcwd()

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

local function child_env(data, conf)
  local env = vim.fn.environ()
  env.XDG_DATA_HOME = data
  env.XDG_CONFIG_HOME = conf
  return env
end

local tmp = vim.fn.tempname()
local data = vim.fs.joinpath(tmp, "data")
local conf = vim.fs.joinpath(tmp, "config")
vim.fn.mkdir(vim.fs.joinpath(data, "nvim", "site", "pack", "plugins", "start"), "p")
vim.fn.mkdir(conf, "p")
local cloned = vim.fs.joinpath(data, "nvim", "site", "pack", "plugins", "start", "neovim-zedext")

-- ① 零配置：clone 进 start/，子进程用空 XDG_CONFIG_HOME 启动（没有 init.lua）。
local clone = vim
  .system({ "git", "clone", "--quiet", root, cloned }, { text = true, cwd = root })
  :wait()
check("clone 进 site/pack/plugins/start/ 成功", clone.code == 0, clone.stderr)
check(
  "start/ 下有 plugin/zedext.lua",
  vim.fn.filereadable(vim.fs.joinpath(cloned, "plugin", "zedext.lua")) == 1
)

local zero = vim
  .system({
    "nvim",
    "--headless",
    "-c",
    'lua print("CMD=" .. vim.fn.exists(":ZedExt")) print("ROOT=" .. require("zedext.config").plugin_root())',
    "-c",
    "qa",
  }, { text = true, env = child_env(data, conf) })
  :wait()
local zero_out = (zero.stdout or "") .. (zero.stderr or "")
check(
  "零配置启动（没有 init.lua）时 :ZedExt 已注册",
  zero_out:find("CMD=2", 1, true) ~= nil,
  zero_out
)
check(
  "零配置时 plugin_root 指向 clone 出来的目录",
  zero_out:find("ROOT=" .. cloned, 1, true) ~= nil,
  zero_out
)

-- ② vim.pack（Neovim 0.12+）：同样在临时 data 目录里装，不写 init。
-- 独立的 data 目录：① 的 start/ 包会在子进程启动时自动加载，会抢在 vim.pack 前面。
local data_pack = vim.fs.joinpath(tmp, "data-pack")
vim.fn.mkdir(data_pack, "p")
local probe = vim.fs.joinpath(tmp, "probe-pack.lua")
vim.fn.writefile({
  -- `vim.pack` 在 0.11 上可能不是干净的 nil：部分 build 访问它走 metatable 懒加载、
  -- 直接抛 E5113。把存在性判断裹进 pcall，任何 0.11 上都只会得到 NOPACK，不会把 probe 炸掉。
  "local ok, pack = pcall(function() return vim.pack end)",
  "if not ok or type(pack) ~= 'table' or type(pack.add) ~= 'function' then",
  "  print('NOPACK')",
  "  os.exit(0)",
  "end",
  "pack.add({ { src = 'file://" .. root .. "' } })",
  "local cfg = require('zedext.config')",
  "print('ROOT=' .. cfg.plugin_root())",
  "print('BIN=' .. tostring(cfg.find_bin()))",
  "print('EXE=' .. vim.fn.exepath('zedext'))",
}, probe)

local pack = vim
  .system({ "nvim", "--headless", "-u", "NONE", "-l", probe }, {
    text = true,
    cwd = root,
    env = child_env(data_pack, conf),
  })
  :wait()
local pack_out = (pack.stdout or "") .. (pack.stderr or "")
if pack_out:find("NOPACK", 1, true) then
  print("SKIP: Neovim < 0.12 没有 vim.pack（A 路径已覆盖零配置场景）")
else
  local expected =
    vim.fs.joinpath(data_pack, "nvim", "site", "pack", "core", "opt", vim.fs.basename(root))
  check(
    "vim.pack 装到 site/pack/core/opt/<目录名>",
    pack_out:find("ROOT=" .. expected, 1, true) ~= nil,
    pack_out
  )
  check(
    "vim.pack 装出来的目录里 lua/zedext/config.lua 可读",
    vim.fn.filereadable(vim.fs.joinpath(expected, "lua", "zedext", "config.lua")) == 1
  )
  -- 插件目录里没有 bin/、也没有 target/release：find_bin 只能落到 PATH 或 nil。
  local got = pack_out:match("BIN=([^\n]*)")
  local exe = pack_out:match("EXE=([^\n]*)") or ""
  check(
    "find_bin 在插件目录没有二进制时落到 PATH（或 nil）",
    got == "nil" or (exe ~= "" and got == exe),
    (got or "?") .. " / PATH 里是 " .. (exe == "" and "空" or exe)
  )
end

-- ③ 文档里的 Lua 片段至少要能解析（不执行）：lazy.nvim 与 mini.deps 两段与 README 逐字一致。
local snippets = {
  lazy = [[return {
  "dalingng/neovim-zedext",
  config = function()
    require("zedext").setup({})
  end,
}]],
  mini_deps = [[local MiniDeps = require("mini.deps")
MiniDeps.add({ source = "dalingng/neovim-zedext" })
require("zedext").setup({})]],
}
for name, code in pairs(snippets) do
  local fn, err = loadstring(code, name)
  check("文档片段可解析：" .. name, fn ~= nil, err)
end

vim.fn.delete(tmp, "rf")

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
