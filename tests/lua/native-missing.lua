-- 打开文件时缺原生 LSP 的提示：FileType 时 WARN 一句安装命令、每条预设每会话一次、
-- tailwind 只在该项目真用到时提示、notify_missing = false 关掉。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-missing.lua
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

local native = require("zedext.native")
local real_executable = vim.fn.executable
local real_find_tsdk = native.find_tsdk
local real_notify = vim.notify
local orig_enable = vim.lsp.enable

local enable_calls = {}
vim.lsp.enable = function(name)
  enable_calls[#enable_calls + 1] = name
end

local notify_calls = {}
vim.notify = function(message, level)
  notify_calls[#notify_calls + 1] = { msg = message, level = level }
end

local function reset_notify()
  notify_calls = {}
end

--- 只看 PATH 里「装了哪些命令」：CI 上没有这些 LSP，不能靠真机。
local function stub_executable(installed)
  local set = {}
  for _, name in ipairs(installed) do
    set[name] = true
  end
  vim.fn.executable = function(name)
    return set[name] and 1 or 0
  end
end

local function reset(name)
  reset_lsp_config(name)
  native.registered[name] = nil
end

local function reset_all(...)
  for _, name in ipairs({ ... }) do
    reset(name)
  end
  enable_calls = {}
  reset_notify()
end

--- 造一个带路径与 filetype 的 buffer 并设为当前 buffer：设 'filetype' 会触发 FileType
---（0.11.6 / 0.12.4 都实测触发），这就是「打开文件」在插件眼里发生的事。
local paths = {}
local function open(ft, dir)
  local path =
    vim.fs.joinpath(dir or vim.fn.tempname(), "buf-" .. tostring(#paths + 1) .. "." .. ft)
  paths[#paths + 1] = path
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.api.nvim_set_current_buf(bufnr)
  vim.bo[bufnr].filetype = ft
  return bufnr
end

--- 数提示 autocmd：augroup 不存在（旧实现）时按 0 条算，别让整个脚本崩掉。
local function missing_autocmds()
  local ok, autocmds = pcall(vim.api.nvim_get_autocmds, {
    group = "zedext_native_missing",
    event = "FileType",
  })
  return ok and #autocmds or 0
end

local function only_notify(msg_part)
  if #notify_calls ~= 1 then
    return false
  end
  return notify_calls[1].msg:find(msg_part, 1, true) ~= nil
end

-- ① 每条预设都有 hint；hint 是本插件字段，不写进 vim.lsp.config。
stub_executable({ "clangd" })
reset_all("clangd")
native.setup({ clangd = true })
local no_hint = {}
for name, preset in pairs(native.PRESETS) do
  if type(preset.hint) ~= "string" or preset.hint == "" then
    no_hint[#no_hint + 1] = name
  end
end
check("每条预设都有非空 hint", #no_hint == 0, table.concat(no_hint, ", "))
-- hint 只留能直接复制的命令（ASCII），macOS 那条替代命令走 gettext 备注，见 native.hint_text。
check("clangd 的 hint 是 apt 安装命令", native.PRESETS.clangd.hint == "apt install clangd")
check(
  "hint 不透传给 vim.lsp.config",
  vim.lsp.config.clangd ~= nil and vim.lsp.config.clangd.hint == nil,
  vim.inspect(vim.lsp.config.clangd and vim.lsp.config.clangd.hint)
)
check("setup 只建一条 FileType 提示 autocmd", missing_autocmds() == 1)
check("装好的预设不提示", #notify_calls == 0, vim.inspect(notify_calls))

-- ② 缺 vue_ls：打开 .vue 提示一条，文案带预设名、安装命令与出口。
stub_executable({})
reset_all("vue_ls")
native.setup({ vue = true })
check(
  "缺 vue_ls 时状态是 missing:vue-language-server",
  native.state.vue_ls == "missing:vue-language-server",
  vim.inspect(native.state)
)
open("vue")
check(
  "打开 .vue 提示一条 WARN",
  only_notify("zedext: 打开 .vue 需要 vue_ls（没装）"),
  vim.inspect(notify_calls)
)
check(
  "提示里带可复制的安装命令",
  #notify_calls == 1 and notify_calls[1].msg:find("npm i -g @vue/language-server", 1, true) ~= nil,
  vim.inspect(notify_calls)
)
check(
  "提示里带 :ZedExt info 出口",
  #notify_calls == 1
    and notify_calls[1].msg:find(":ZedExt info 看全部原生预设", 1, true) ~= nil,
  vim.inspect(notify_calls)
)
check(
  "提示等级是 WARN",
  #notify_calls == 1 and notify_calls[1].level == vim.log.levels.WARN,
  vim.inspect(notify_calls)
)

-- ③ 同一条预设同一会话只提示一次：再开两个 .vue 仍然只有一条。
open("vue")
open("vue")
check("再开两个 .vue 不重复提示", #notify_calls == 1, vim.inspect(notify_calls))

-- ④ setup() 是会话边界：重新 setup 清空 hinted，下一次打开还会提示一次。
native.setup({ vue = true })
open("vue")
check("重新 setup 后 .vue 再提示一次", #notify_calls == 2, vim.inspect(notify_calls))

-- ⑤ 已装好（enabled）不提示。
stub_executable({ "clangd" })
reset_all("clangd")
native.setup({ clangd = true })
open("c")
check("enabled 的 .c 不提示", #notify_calls == 0, vim.inspect(notify_calls))
check("clangd 状态是 enabled", native.state.clangd == "enabled", vim.inspect(native.state))

-- ⑥ 用户自己在 vim.lsp.config 里配了同名客户端（user-config）不提示。
stub_executable({ "gopls" })
reset_all("gopls")
vim.lsp.config("gopls", { cmd = { "gopls" } })
native.setup({ go = true })
check(
  "用户配过的 gopls 状态是 user-config",
  native.state.gopls == "user-config",
  vim.inspect(native.state)
)
open("go")
check("user-config 的 .go 不提示", #notify_calls == 0, vim.inspect(notify_calls))
reset("gopls")

-- ⑦ notify_missing = false：预设照旧启用（仍是 missing），但打开文件一声不响。
stub_executable({})
reset_all("vue_ls")
native.setup({ vue = true, notify_missing = false })
check("notify_missing = false 生效", native.notify_missing == false)
check(
  "开关不影响预设的选择（仍记 missing）",
  native.state.vue_ls == "missing:vue-language-server",
  vim.inspect(native.state)
)
open("vue")
check("关掉后打开 .vue 不提示", #notify_calls == 0, vim.inspect(notify_calls))

-- ⑧ 只写开关（native = { notify_missing = false }）不清空预设：仍是全部预设都开。
stub_executable({})
native.setup({ notify_missing = false })
check(
  "只写开关时预设仍是默认全开（gopls 记 missing 而非 disabled）",
  native.state.gopls == "missing:gopls",
  vim.inspect(native.state)
)
check("只写开关不报未知预设", #notify_calls == 0, vim.inspect(notify_calls))

-- ⑨ tailwind：项目没有信号不提示；package.json 里出现 tailwindcss 才提示；只提示一次。
stub_executable({ "vscode-css-language-server" })
reset_all("cssls", "tailwindcss")
native.setup({ cssls = true, tailwindcss = true })
check("cssls 装好时是 enabled", native.state.cssls == "enabled", vim.inspect(native.state))
check(
  "tailwindcss 没装时记 missing",
  native.state.tailwindcss == "missing:tailwindcss-language-server",
  vim.inspect(native.state)
)
local plain = vim.fn.tempname()
vim.fn.mkdir(plain, "p")
open("css", plain)
check(
  "项目没有 tailwind 信号时 .css 不提示",
  #notify_calls == 0,
  vim.inspect(notify_calls)
)

vim.fn.writefile(
  { '{"devDependencies":{"tailwindcss":"^4.0.0"}}' },
  vim.fs.joinpath(plain, "package.json")
)
open("css", plain)
check(
  "package.json 依赖里有 tailwindcss 时提示一条",
  only_notify("zedext: 打开 .css 需要 tailwindcss（没装）"),
  vim.inspect(notify_calls)
)
check(
  "tailwind 提示里带它的安装命令",
  #notify_calls == 1
    and notify_calls[1].msg:find("npm i -g @tailwindcss/language-server", 1, true) ~= nil,
  vim.inspect(notify_calls)
)
open("css", plain)
check("tailwind 同一会话只提示一次", #notify_calls == 1, vim.inspect(notify_calls))

-- ⑩ tailwind 的另一种信号：根目录 tailwind.config.*（重新 setup 清空 hinted）。
local config_dir = vim.fn.tempname()
vim.fn.mkdir(config_dir, "p")
vim.fn.writefile({ "export default {}" }, vim.fs.joinpath(config_dir, "tailwind.config.ts"))
reset_notify()
native.setup({ cssls = true, tailwindcss = true })
open("css", config_dir)
check(
  "根目录有 tailwind.config.ts 时提示",
  only_notify("需要 tailwindcss（没装）"),
  vim.inspect(notify_calls)
)

-- ⑪ vue_ls 缺 typescript（tsdk）保持 #81 的安静降级，不走「没装」提示。
stub_executable({ "vue-language-server" })
native.find_tsdk = function()
  return nil
end
reset_all("vue_ls")
native.setup({ vue = true })
check(
  "缺 tsdk 时状态是 missing:typescript(tsdk)",
  native.state.vue_ls == "missing:typescript(tsdk)",
  vim.inspect(native.state)
)
open("vue")
check("缺 tsdk 打开 .vue 不提示", #notify_calls == 0, vim.inspect(notify_calls))
native.find_tsdk = real_find_tsdk

-- ⑫ 多次 setup 不叠加 autocmd。
check("多次 setup 后仍只有一条 FileType autocmd", missing_autocmds() == 1)

-- 收尾：还原全局桩、清 augroup 与临时文件。
vim.api.nvim_create_augroup("zedext_native_missing", { clear = true })
for _, path in ipairs(paths) do
  vim.fn.delete(path)
end
reset_all("clangd", "gopls", "vue_ls", "cssls", "tailwindcss")
vim.fn.executable = real_executable
vim.lsp.enable = orig_enable
vim.notify = real_notify

if #failures > 0 then
  print(("\nFAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("\nPASSED")
os.exit(0)
