-- tailwindcss 预设：Zed 内置支持的那一个（`@tailwindcss/language-server` 的
-- `tailwindcss-language-server --stdio`，见 zed/crates/languages/src/tailwind.rs）。
-- 这里钉四件事：预设字段（命令 / filetype 集合 / 找根标记）与 Zed 的语言表一致；
-- 二进制不在 PATH 时仍注册并 enable（不拦截，错误由 Neovim 报）；用户覆盖 cmd 生效；
-- 它只是「附加」服务器——不接管 filetype，`.php` 该跑扩展还是跑扩展。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-tailwind.lua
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

local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
vim.cmd("cd " .. vim.fn.fnameescape(scratch))

local function write_exe(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines or { "#!/bin/sh", "exit 0" }, path)
  vim.fn.setfperm(path, "rwxr-xr-x")
end

local function sorted(list)
  local out = {}
  for i, value in ipairs(list or {}) do
    out[i] = value
  end
  table.sort(out)
  return out
end

local native = require("zedext.native")
-- 本测试只验 tailwindcss 这一条，默认值（native 默认开）由 defaults.lua 钉。
require("zedext.config").defaults.native = false

local enable_calls = {}
local orig_enable = vim.lsp.enable
vim.lsp.enable = function(name)
  enable_calls[#enable_calls + 1] = name
end
local notify_calls = {}
local orig_notify = vim.notify
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { msg = message, level = level }
end

-- ① 预设字段：照 Zed 的语言表（Astro / CSS / ERB / HTML+ERB / HEEx / HTML / JS / TS /
-- PHP / Svelte / TSX / Vue.js）映射成 Neovim filetype。
local preset = native.PRESETS.tailwindcss or {}
local expected_cmd = { "tailwindcss-language-server", "--stdio" }
local expected_ft = {
  "astro",
  "css",
  "eruby",
  "heex",
  "html",
  "javascript",
  "javascriptreact",
  "php",
  "svelte",
  "typescript",
  "typescriptreact",
  "vue",
}
local expected_markers = {
  ".git",
  "package.json",
  "tailwind.config.cjs",
  "tailwind.config.js",
  "tailwind.config.mjs",
  "tailwind.config.ts",
}
check("PRESETS 里有 tailwindcss", native.PRESETS.tailwindcss ~= nil)
check(
  "cmd 就是 Zed 内置那台服务器的启动方式",
  vim.deep_equal(preset.cmd, expected_cmd),
  vim.inspect(preset.cmd)
)
check(
  "filetype 集合与 Zed 的语言表一致",
  vim.deep_equal(sorted(preset.filetypes), expected_ft),
  vim.inspect(sorted(preset.filetypes))
)
check(
  "找根标记与预期一致",
  vim.deep_equal(sorted(preset.root_markers), expected_markers),
  vim.inspect(sorted(preset.root_markers))
)
check("标成附加预设（不接管 filetype）", preset.extra == true, vim.inspect(preset.extra))
check("不需要 tsdk（服务器 initialize 没有必填项）", preset.needs_tsdk == nil)

-- ② 装了就注册：PATH 里放一个同名可执行文件，走预设自己的 cmd。
local bin = vim.fs.joinpath(scratch, "bin")
write_exe(vim.fs.joinpath(bin, "tailwindcss-language-server"))
write_exe(vim.fs.joinpath(bin, "fake-css-server"))
local orig_path = vim.env.PATH
vim.env.PATH = bin .. ":" .. (orig_path or "")

reset_lsp_config("tailwindcss")
enable_calls = {}
notify_calls = {}
native.setup({ tailwindcss = true })
local tw_cfg = vim.lsp.config.tailwindcss
check("PATH 里有服务器时注册了 tailwindcss", tw_cfg ~= nil, vim.inspect(native.state))
check(
  "注册的 cmd 与预设逐项相等",
  vim.deep_equal(tw_cfg and tw_cfg.cmd, expected_cmd),
  tw_cfg and vim.inspect(tw_cfg.cmd)
)
check(
  "注册的 filetypes 与预设逐项相等",
  vim.deep_equal(sorted(tw_cfg and tw_cfg.filetypes), expected_ft),
  tw_cfg and vim.inspect(tw_cfg and tw_cfg.filetypes)
)
check(
  "root_markers / extra / requires_tailwind 是本插件字段，不写进 LSP 配置",
  tw_cfg ~= nil
    and tw_cfg.root_markers == nil
    and tw_cfg.extra == nil
    and tw_cfg.requires_tailwind == nil,
  tw_cfg and vim.inspect(tw_cfg)
)
check(
  "注册后仍有 root_dir 回调（按 buffer 找根）",
  tw_cfg ~= nil and type(tw_cfg.root_dir) == "function"
)
check(
  "enable 了一次 tailwindcss",
  #enable_calls == 1 and enable_calls[1] == "tailwindcss",
  vim.inspect(enable_calls)
)
check("状态是 enabled", native.state.tailwindcss == "enabled", vim.inspect(native.state))

-- ②b 只有项目真用到 tailwind 才挂到 buffer：普通 TS 项目不启动 tailwindcss，
-- 否则 `gd` 会把这个无关客户端算进来（「tailwindcss 不支持跳定义」）。
local function open_file(path, ft)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ "x" }, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  vim.bo.filetype = ft
  return vim.api.nvim_get_current_buf()
end

local function root_for(cfg, bufnr)
  local got = { called = false, dir = nil }
  cfg.root_dir(bufnr, function(dir)
    got.called = true
    got.dir = dir
  end)
  return got
end

local plain_proj = vim.fs.joinpath(scratch, "plain-proj")
vim.fn.mkdir(plain_proj, "p")
vim.fn.writefile({ '{"name":"plain"}' }, vim.fs.joinpath(plain_proj, "package.json"))
local plain_buf = open_file(vim.fs.joinpath(plain_proj, "a.ts"), "typescript")
local plain_root = root_for(tw_cfg, plain_buf)
check(
  "没有 tailwind 信号的 TS 项目不激活 tailwindcss",
  plain_root.called == false,
  vim.inspect(plain_root)
)

local dep_proj = vim.fs.joinpath(scratch, "dep-proj")
vim.fn.mkdir(dep_proj, "p")
vim.fn.writefile(
  { '{"devDependencies":{"tailwindcss":"^4.0.0"}}' },
  vim.fs.joinpath(dep_proj, "package.json")
)
local dep_buf = open_file(vim.fs.joinpath(dep_proj, "a.ts"), "typescript")
local dep_root = root_for(tw_cfg, dep_buf)
check(
  "package.json 依赖里有 tailwindcss 时激活",
  dep_root.called == true,
  vim.inspect(dep_root)
)
check("激活时的根是项目目录", dep_root.dir == dep_proj, vim.inspect(dep_root))

local cfg_proj = vim.fs.joinpath(scratch, "cfg-proj")
vim.fn.mkdir(cfg_proj, "p")
vim.fn.writefile({ "export default {}" }, vim.fs.joinpath(cfg_proj, "tailwind.config.ts"))
local cfg_buf = open_file(vim.fs.joinpath(cfg_proj, "a.ts"), "typescript")
local cfg_root = root_for(tw_cfg, cfg_buf)
check("根目录有 tailwind.config.* 时激活", cfg_root.called == true, vim.inspect(cfg_root))
check("配置项目激活时的根是项目目录", cfg_root.dir == cfg_proj, vim.inspect(cfg_root))

-- ③ 二进制不在 PATH：照常注册、enable、状态 enabled，不代报提示，别的预设照旧。
-- PATH 钉在 sh 所在目录：机器上全局装了 tailwind 时 orig_path 会命中，这里要的是「没有它」。
vim.env.PATH = vim.fs.dirname(vim.fn.exepath("sh"))
reset_lsp_config("tailwindcss")
reset_lsp_config("cssls")
enable_calls = {}
notify_calls = {}
native.setup({ tailwindcss = true, cssls = { cmd = { vim.fs.joinpath(bin, "fake-css-server") } } })
check("没有服务器时仍写 vim.lsp.config", vim.lsp.config.tailwindcss ~= nil)
check(
  "注册的 cmd 仍是预设命令",
  vim.lsp.config.tailwindcss ~= nil and vim.deep_equal(vim.lsp.config.tailwindcss.cmd, expected_cmd),
  vim.lsp.config.tailwindcss and vim.inspect(vim.lsp.config.tailwindcss.cmd)
)
check("状态是 enabled", native.state.tailwindcss == "enabled", vim.inspect(native.state))
check(
  "没装时仍 enable 了两条",
  vim.deep_equal(sorted(enable_calls), { "cssls", "tailwindcss" }),
  vim.inspect(enable_calls)
)
check("注册时不 notify（不代报提示）", #notify_calls == 0, vim.inspect(notify_calls))
check("旁边装了的预设不受影响", vim.lsp.config.cssls ~= nil)

-- ④ 用户覆盖：setup 里写的 cmd 原样到达 vim.lsp.config。
reset_lsp_config("tailwindcss")
enable_calls = {}
native.setup({ tailwindcss = { cmd = { "sh" } } })
local over_cfg = vim.lsp.config.tailwindcss
check(
  "用户覆盖的 cmd 原样到达",
  vim.deep_equal(over_cfg and over_cfg.cmd, { "sh" }),
  over_cfg and vim.inspect(over_cfg.cmd)
)
check(
  "覆盖后仍 enable",
  #enable_calls == 1 and enable_calls[1] == "tailwindcss",
  vim.inspect(enable_calls)
)

-- ⑤ 附加服务器不接管 filetype：它和该语言自己的预设并存，所以 `.php` / `.vue` 的
-- 「有没有 native 接管」仍归主预设，`preset_for` 结果不随 pairs 顺序变。
native.setup({ tailwindcss = { cmd = { "sh" } } })
check("tailwindcss 处于 enabled", native.state.tailwindcss == "enabled")
check("css 仍归 cssls", native.preset_for("css") == "cssls", tostring(native.preset_for("css")))
check(
  "javascript 仍归 ts_ls",
  native.preset_for("javascript") == "ts_ls",
  tostring(native.preset_for("javascript"))
)
check("vue 仍归 vue_ls", native.preset_for("vue") == "vue_ls", tostring(native.preset_for("vue")))
check(
  "php 不被附加预设认领（扩展那条路照旧）",
  native.preset_for("php") == nil and native.claims("php") == nil,
  tostring(native.preset_for("php")) .. " / " .. tostring(native.claims("php"))
)

-- ⑥ 按语言名开关也只认主预设：`native = { css = ... }` 开的是 cssls，不是 tailwindcss。
reset_lsp_config("cssls")
reset_lsp_config("tailwindcss")
enable_calls = {}
native.setup({ css = { cmd = { "sh" } } })
check(
  "native = { css = ... } 落到 cssls",
  #enable_calls == 1 and enable_calls[1] == "cssls",
  vim.inspect(enable_calls)
)
check(
  "同时不会顺手 enable 附加预设",
  vim.lsp.config.tailwindcss == nil and native.state.tailwindcss ~= "enabled",
  vim.inspect(native.state)
)

reset_lsp_config("tailwindcss")
reset_lsp_config("cssls")
vim.lsp.enable = orig_enable
vim.notify = orig_notify

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
