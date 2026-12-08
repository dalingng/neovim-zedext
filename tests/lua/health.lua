-- :checkhealth zedext 的 setup 检查：不调 setup() 时警告，调过之后带出 auto_enable / native。
-- 跑法：nvim --headless -u NONE -l tests/lua/health.lua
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

-- plugin/ 只注册 :ZedExt；setup() 之前 config.options 还是 nil。
vim.cmd("runtime! plugin/zedext.lua")
check("plugin/ 注册了 :ZedExt", vim.fn.exists(":ZedExt") == 2)

local config = require("zedext.config")
check(
  "测试起点：config.options == nil（从未 setup）",
  config.options == nil,
  tostring(config.options)
)

-- headless 下 vim.health.* 没有 checkhealth 上下文，换成收集器（真实 :checkhealth 由 Neovim 渲染）。
local reported = {}
local function record(level, msg, advice)
  reported[#reported + 1] = { level = level, msg = msg, advice = advice }
end
vim.health = {
  start = function(name)
    record("start", name)
  end,
  ok = function(msg, advice)
    record("ok", msg, advice)
  end,
  warn = function(msg, advice)
    record("warn", msg, advice)
  end,
  info = function(msg, advice)
    record("info", msg, advice)
  end,
  error = function(msg, advice)
    record("error", msg, advice)
  end,
}

-- CLI 探测与扩展清单走 stub：这条测试只关心 setup 状态，不碰真 CLI 与本机 PATH。
local zedext = require("zedext")
zedext.run_cli = function()
  return { code = 0, stdout = "zedext test" }
end
zedext.list_extensions = function()
  return {}
end

local function rendered()
  local parts = {}
  for _, item in ipairs(reported) do
    parts[#parts + 1] = ("%s %s"):format(item.level, item.msg)
    for _, advice in ipairs(item.advice or {}) do
      parts[#parts + 1] = "  " .. advice
    end
  end
  return table.concat(parts, "\n")
end

local function find_level(level, needle)
  for _, item in ipairs(reported) do
    if item.level == level and item.msg:find(needle, 1, true) then
      return item
    end
  end
  return nil
end

local function advice_has(item, needle)
  for _, advice in ipairs(item and item.advice or {}) do
    if advice:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- ① 未调用 setup()：必须 warn，且给出修复命令。
local health = require("zedext.health")
health.check()
local warn = find_level("warn", "setup")
check("未 setup 时 health 有 warn", warn ~= nil, rendered())
check(
  "warn 文案提到 setup()",
  warn ~= nil and warn.msg:find("setup()", 1, true) ~= nil,
  rendered()
)
check(
  'warn 给了修复命令 require("zedext").setup({})',
  warn ~= nil and advice_has(warn, 'require("zedext").setup({})'),
  rendered()
)
check(
  "未 setup 时没有 ok 分支的 setup 行",
  find_level("ok", "setup() 已调用") == nil,
  rendered()
)

-- ② 调过 setup()：warn 消失，ok 分支带出 auto_enable 与 native 客户端（默认开）。
reported = {}
-- native 不传：默认开，这里正好验默认值；colors 关掉，免得跟着本机 Zed 主题跑。
zedext.setup({
  bin = "/bin/true",
  data_dir = vim.fn.tempname() .. "/zedext-health",
  auto_enable = true,
  colors = false,
})
health.check()
check("setup 后不再有那条 warn", find_level("warn", "setup") == nil, rendered())
local ok = find_level("ok", "setup() 已调用")
check("setup 后 ok 行存在", ok ~= nil, rendered())
check(
  "ok 行带出 auto_enable=true",
  ok ~= nil and ok.msg:find("auto_enable=true", 1, true) ~= nil,
  rendered()
)
check(
  "ok 行带出 native 客户端 gopls",
  ok ~= nil and ok.msg:find("gopls", 1, true) ~= nil,
  rendered()
)

-- ③ 扩展清单里 needs_lsp_binary 是 JSON null（解出来是 vim.NIL，在 Lua 里为真）：
-- 没有 LSP 的扩展（sql / gotmpl）不能让 checkhealth 抛 E1174。
zedext.list_extensions = function()
  return {
    { id = "sql", needs_lsp_binary = vim.NIL },
    { id = "toml", needs_lsp_binary = "taplo" },
  }
end
reported = {}
local ok_check, check_err = pcall(health.check)
check("清单里有 JSON null 的 needs_lsp_binary 时不抛错", ok_check, tostring(check_err))
check(
  "有 LSP 声明的扩展照常出结论",
  find_level("ok", "toml 依赖的 LSP") ~= nil or find_level("warn", "toml 依赖的 LSP") ~= nil,
  rendered()
)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
