-- 默认值锚点：`native` / `colors` 默认「开」，colors 的三档行为与明暗跟随。
-- 跑法：nvim --headless -u NONE -l tests/lua/defaults.lua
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

-- 夹具：把 Zed 主题与 settings.json 摆进一份临时的 XDG 目录，让默认的 colors = true
-- 走真实探测路径（<XDG_DATA_HOME>/zed 与 <XDG_CONFIG_HOME>/zed），不碰本机真实 Zed 配置。
local scratch = vim.fs.joinpath(root, ".agent", "tmp", "defaults-xdg")
vim.fn.delete(scratch, "rf")
local zed_data = vim.fs.joinpath(scratch, "data", "zed")
local zed_config = vim.fs.joinpath(scratch, "config", "zed")
local theme_dir = vim.fs.joinpath(zed_data, "extensions", "installed", "fixture-theme", "themes")
vim.fn.mkdir(theme_dir, "p")
vim.fn.mkdir(zed_config, "p")
local theme_src = vim.fs.joinpath(
  root,
  "tests/lua/fixtures/zed/extensions/installed/fixture-theme/themes/zed-theme.json"
)
vim.fn.writefile(vim.fn.readfile(theme_src), vim.fs.joinpath(theme_dir, "zed-theme.json"))

local function write_settings(theme)
  vim.fn.writefile(
    { vim.json.encode({ theme = theme }) },
    vim.fs.joinpath(zed_config, "settings.json")
  )
end

write_settings({ mode = "system", dark = "Fixture Dark", light = "Fixture Light" })
local fixture_data = vim.fs.joinpath(scratch, "data")
local fixture_config = vim.fs.joinpath(scratch, "config")
vim.env.XDG_DATA_HOME = fixture_data
vim.env.XDG_CONFIG_HOME = fixture_config
local saved_colorfgbg = vim.env.COLORFGBG
vim.env.COLORFGBG = "" -- 明暗先只看 vim.o.background

local function hl(group)
  return vim.api.nvim_get_hl(0, { name = group })
end

local base_opts = { bin = "/bin/true", data_dir = vim.fs.joinpath(scratch, "nvim-data") }

--- 显式关掉两个默认开项：只验本条测试关心的东西。
local function setup(extra)
  require("zedext").setup(
    vim.tbl_extend("force", base_opts, { native = false, colors = false }, extra or {})
  )
end

--- 默认值原样（native / colors 都不传），验「默认开」的正面证据。
local function setup_defaults(extra)
  require("zedext").setup(vim.tbl_extend("force", base_opts, extra or {}))
end

local config = require("zedext.config")
check("默认 native = true", config.defaults.native == true)
check(
  '默认 colors = "syntax"（只铺语法色，保住终端配色）',
  config.defaults.colors == "syntax"
)
check(
  "默认 snippets 开，<Tab> 展开",
  config.defaults.snippets.enabled == true and config.defaults.snippets.keys.expand == "<Tab>",
  vim.inspect(config.defaults.snippets)
)

-- ① 明暗判定：只看纯函数，先于任何 setup，免得被高亮状态干扰。
local colors = require("zedext.colors")
local pair = { theme = { mode = "system", dark = "Fixture Dark", light = "Fixture Light" } }
check(
  "mode=system + background=dark → dark 变体",
  colors.theme_name_from_settings(pair, "dark") == "Fixture Dark"
)
check(
  "mode=system + background=light → light 变体",
  colors.theme_name_from_settings(pair, "light") == "Fixture Light"
)
check(
  "显式 mode=light / mode=dark 仍照写",
  colors.theme_name_from_settings({ theme = { mode = "light", dark = "D", light = "L" } }) == "L"
    and colors.theme_name_from_settings({ theme = { mode = "dark", dark = "D", light = "L" } })
      == "D"
)
check(
  "没写 mode 也按明暗挑变体",
  colors.theme_name_from_settings(pair, "light") == "Fixture Light"
)
vim.env.COLORFGBG = "15;0"
check("COLORFGBG=15;0（背景 0）→ dark", colors.background_kind() == "dark")
check(
  "COLORFGBG 说深色时 mode=system 选 dark 变体",
  colors.theme_name_from_settings(pair) == "Fixture Dark"
)
vim.env.COLORFGBG = "0;15"
check("COLORFGBG=0;15（背景 15）→ light", colors.background_kind() == "light")
check(
  "COLORFGBG 说浅色时 mode=system 选 light 变体",
  colors.theme_name_from_settings(pair) == "Fixture Light"
)
vim.env.COLORFGBG = ""
vim.o.background = "light"
check("没有 COLORFGBG 时退回 vim.o.background", colors.background_kind() == "light")
check(
  "退回 background 后 mode=system 也跟着选 light 变体",
  colors.theme_name_from_settings(pair) == "Fixture Light"
)
vim.o.background = "dark"

-- ② native 默认开：只注册本机装了的预设，没装的不碰。
local native = require("zedext.native")
local enable_calls = {}
local orig_enable = vim.lsp.enable
vim.lsp.enable = function(name)
  enable_calls[#enable_calls + 1] = name
end
local function reset_presets()
  for name in pairs(native.PRESETS) do
    reset_lsp_config(name)
  end
end

reset_presets()
enable_calls = {}
setup_defaults({ colors = false }) -- 不传 native：走默认值
-- 预设实际用的 argv（有 cmds 的按「先装先用」挑）；vue_ls 额外要本机找得到
-- typescript（tsdk），找不到就不启用（native-vue.lua 专门验这条）。
local function preset_argv(preset)
  local argv = native.resolve_cmd(preset)
  if argv == nil then
    argv = preset.cmds and preset.cmds[1] or { "" }
  end
  return argv
end

local function preset_state(preset)
  local argv = preset_argv(preset)
  if vim.fn.executable(argv[1]) ~= 1 then
    return "missing:" .. argv[1]
  end
  if preset.needs_tsdk and native.find_tsdk(argv) == nil then
    return "missing:typescript(tsdk)"
  end
  return "enabled"
end

local installed = {}
for name, preset in pairs(native.PRESETS) do
  if preset_state(preset) == "enabled" then
    installed[#installed + 1] = name
  end
end
table.sort(installed)
local enabled = vim.deepcopy(enable_calls)
table.sort(enabled)
check("默认 native 生效（native.active == true）", native.active == true)
check(
  "默认只 enable 本机装了的预设",
  vim.deep_equal(enabled, installed),
  vim.inspect({ enabled = enabled, installed = installed })
)
local states_ok = true
for name, preset in pairs(native.PRESETS) do
  local want = preset_state(preset)
  if native.state[name] ~= want then
    states_ok = false
  end
end
check("每个预设的状态与实际装没装一致", states_ok, vim.inspect(native.state))

-- ③ 预设命令不存在：不写配置、不 enable（现有行为的防回归断言）。
reset_presets()
enable_calls = {}
setup({ native = { gopls = { cmd = { "/nonexistent-zedext-gopls" } } } })
check("预设命令不存在时 vim.lsp.config 不写", vim.lsp.config.gopls == nil)
check(
  "预设命令不存在时不动 vim.lsp.enable",
  #enable_calls == 0,
  vim.inspect(enable_calls)
)
check(
  "预设命令不存在时状态是 missing:<命令>",
  native.state.gopls == "missing:/nonexistent-zedext-gopls",
  vim.inspect(native.state)
)

-- ④ 显式 native = false：全关，且不动任何客户端。
reset_presets()
enable_calls = {}
setup({ native = false })
check("native = false 时 native.active == false", native.active == false)
check("native = false 时不动任何客户端", #enable_calls == 0 and vim.lsp.config.gopls == nil)
reset_presets()
vim.lsp.enable = orig_enable

-- ⑤ 默认 colors = "syntax"：语法色换掉，Normal / background / colors_name 原样不动。
vim.cmd("highlight clear")
vim.o.background = "dark"
local base_normal, base_keyword = hl("Normal"), hl("Keyword")
local base_colors_name = vim.g.colors_name
setup_defaults({ native = false })
check(
  "默认 colors：Keyword 铺上了主题色",
  hl("Keyword").fg == 0xC099FF,
  vim.inspect(hl("Keyword"))
)
check(
  "默认 colors：Keyword 确实变了（不是没生效）",
  not vim.deep_equal(hl("Keyword"), base_keyword),
  vim.inspect({ before = base_keyword, after = hl("Keyword") })
)
check(
  "默认 colors：Normal 的 fg / bg 与 setup 前完全相同（跟随终端配色）",
  vim.deep_equal(hl("Normal"), base_normal),
  vim.inspect({ before = base_normal, after = hl("Normal") })
)
check("默认 colors：不改 vim.g.colors_name", vim.g.colors_name == base_colors_name)
check("默认 colors：不改 background", vim.o.background == "dark")

-- ⑥ 显式 colors = true：整片 Zed 主题（含背景与 Normal），给「nvim 里也是 Zed 那样」的人。
setup({ colors = true })
check("colors = true：跟随 settings.json 的当前主题", vim.g.colors_name == "fixture-dark")
check(
  "colors = true：Normal 用 Zed 的 editor.foreground（与默认档的判据相反）",
  hl("Normal").fg == 0xC8D3F5,
  vim.inspect(hl("Normal"))
)
check("整片模式下 background 跟着主题走", vim.o.background == "dark")
vim.o.background = "light"
check(
  "整片模式下 background 切 light 后重刷成 light 变体",
  vim.g.colors_name == "fixture-light" and hl("Normal").fg == 0x2F334D,
  vim.inspect({ name = vim.g.colors_name, normal = hl("Normal") })
)
check("重刷本身不写 background（不自激）", vim.o.background == "light")

-- ⑦ colors = false：完全不动现有配色。
local kept = { keyword = hl("Keyword"), normal = hl("Normal"), name = vim.g.colors_name }
setup({ colors = false })
check(
  "colors = false 时 Keyword / Normal / colors_name 全都不变",
  vim.deep_equal(hl("Keyword"), kept.keyword)
    and vim.deep_equal(hl("Normal"), kept.normal)
    and vim.g.colors_name == kept.name,
  vim.inspect({ now = { name = vim.g.colors_name, normal = hl("Normal") } })
)

-- ⑧ 没有 Zed 主题来源时安静降级：不抛错、不改高亮、最多 info 一次。
local notices = {}
local orig_notify = vim.notify
vim.notify = function(message, level)
  notices[#notices + 1] = { msg = message, level = level }
end
vim.env.XDG_DATA_HOME = vim.fs.joinpath(scratch, "empty", "data")
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(scratch, "empty", "config")
local ok, err = pcall(setup_defaults, { native = false })
check("找不到 Zed 主题时不抛错", ok, tostring(err))
check(
  "找不到 Zed 主题时高亮保持现状",
  vim.deep_equal(hl("Normal"), kept.normal) and vim.deep_equal(hl("Keyword"), kept.keyword),
  vim.inspect({ normal = hl("Normal"), keyword = hl("Keyword") })
)
local loud = {}
for _, notice in ipairs(notices) do
  if notice.level == nil or notice.level > vim.log.levels.INFO then
    loud[#loud + 1] = notice
  end
end
check("找不到 Zed 主题时最多 info，不 warn / error", #loud == 0, vim.inspect(loud))
vim.env.XDG_DATA_HOME = fixture_data
vim.env.XDG_CONFIG_HOME = fixture_config

-- ⑨ 默认档（syntax）+ 明暗切换：OptionSet background 重刷语法色，且不自激。
vim.cmd("highlight clear")
vim.o.background = "dark"
setup_defaults({ native = false })
check("跟随模式起始是 dark 变体", hl("Keyword").fg == 0xC099FF, vim.inspect(hl("Keyword")))
vim.o.background = "light"
check(
  "background 切到 light 后语法色重刷成 light 变体",
  hl("Keyword").fg == 0x8F4BD0,
  vim.inspect(hl("Keyword"))
)
check("重刷本身不写 background（不自激）", vim.o.background == "light")
vim.notify = orig_notify
vim.env.COLORFGBG = saved_colorfgbg

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
