-- clangd（C/C++）、bashls（sh）、basedpyright（Python）三条内置预设，以及 Python
-- 「候选命令」：basedpyright-langserver 与 pyright-langserver 先装先用，都没装用第一候选。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-builtin.lua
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

local native = require("zedext.native")
local config = require("zedext.config")
-- 本测试只验这三条预设，默认值（native 默认开）由 defaults.lua 钉。
config.defaults.native = false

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

--- 只看 PATH 里「装了哪些命令」：CI 上没有 clangd / bash-language-server，不能靠真机。
local real_executable = vim.fn.executable
local function stub_executable(installed)
  local set = {}
  for _, name in ipairs(installed) do
    set[name] = true
  end
  vim.fn.executable = function(name)
    return set[name] and 1 or 0
  end
end

local function reset_all(...)
  for _, name in ipairs({ ... }) do
    reset_lsp_config(name)
    native.registered[name] = nil
  end
  enable_calls = {}
  notify_calls = {}
end

-- ① 三条预设的字段（直接钉表，跟本机装没装无关）。
local presets = native.PRESETS
check("有 clangd 预设", presets.clangd ~= nil)
check(
  "clangd cmd 是零参数的 clangd",
  presets.clangd ~= nil and vim.deep_equal(presets.clangd.cmd, { "clangd" }),
  presets.clangd and vim.inspect(presets.clangd.cmd)
)
check(
  "clangd 管 c / cpp",
  presets.clangd ~= nil and vim.deep_equal(presets.clangd.filetypes, { "c", "cpp" }),
  presets.clangd and vim.inspect(presets.clangd.filetypes)
)
check(
  "clangd 的 root_markers 逐项一致",
  presets.clangd ~= nil
    and vim.deep_equal(presets.clangd.root_markers, {
      "compile_commands.json",
      "compile_flags.txt",
      "CMakeLists.txt",
      ".clangd",
      ".git",
    }),
  presets.clangd and vim.inspect(presets.clangd.root_markers)
)

check("有 bashls 预设", presets.bashls ~= nil)
check(
  "bashls cmd 是 bash-language-server start",
  presets.bashls ~= nil and vim.deep_equal(presets.bashls.cmd, { "bash-language-server", "start" }),
  presets.bashls and vim.inspect(presets.bashls.cmd)
)
check(
  "bashls 管 sh",
  presets.bashls ~= nil and vim.deep_equal(presets.bashls.filetypes, { "sh" }),
  presets.bashls and vim.inspect(presets.bashls.filetypes)
)
check(
  "bashls 的 root_markers 逐项一致",
  presets.bashls ~= nil and vim.deep_equal(presets.bashls.root_markers, { ".git" }),
  presets.bashls and vim.inspect(presets.bashls.root_markers)
)

check("有 basedpyright 预设", presets.basedpyright ~= nil)
check(
  "basedpyright 是候选命令（basedpyright 先，pyright 后）",
  presets.basedpyright ~= nil
    and vim.deep_equal(presets.basedpyright.cmds, {
      { "basedpyright-langserver", "--stdio" },
      { "pyright-langserver", "--stdio" },
    }),
  presets.basedpyright and vim.inspect(presets.basedpyright.cmds)
)
check(
  "basedpyright 管 python",
  presets.basedpyright ~= nil and vim.deep_equal(presets.basedpyright.filetypes, { "python" }),
  presets.basedpyright and vim.inspect(presets.basedpyright.filetypes)
)
check(
  "basedpyright 的 root_markers 逐项一致",
  presets.basedpyright ~= nil
    and vim.deep_equal(presets.basedpyright.root_markers, {
      "pyproject.toml",
      "setup.py",
      "setup.cfg",
      "requirements.txt",
      "pyrightconfig.json",
      ".git",
    }),
  presets.basedpyright and vim.inspect(presets.basedpyright.root_markers)
)
check(
  "basedpyright 的 init_options 照 Zed 的 python.rs",
  presets.basedpyright ~= nil
    and vim.deep_equal(presets.basedpyright.init_options, {
      python = {
        analysis = {
          autoSearchPaths = true,
          useLibraryCodeForTypes = true,
          autoImportCompletions = true,
        },
      },
    }),
  presets.basedpyright and vim.inspect(presets.basedpyright.init_options)
)

-- ② 三个都装了：注册的 cmd / filetypes / root_dir 正确，插件字段不透传。
stub_executable({ "clangd", "bash-language-server", "basedpyright-langserver" })
reset_all("clangd", "bashls", "basedpyright", "gopls")
native.setup({ clangd = true, bashls = true, basedpyright = true })

local clangd_cfg = vim.lsp.config.clangd
check(
  "clangd 注册后 cmd 是 clangd",
  clangd_cfg ~= nil and vim.deep_equal(clangd_cfg.cmd, { "clangd" }),
  clangd_cfg and vim.inspect(clangd_cfg.cmd)
)
check(
  "clangd 注册后 filetypes 是 c / cpp",
  clangd_cfg ~= nil and vim.deep_equal(clangd_cfg.filetypes, { "c", "cpp" }),
  clangd_cfg and vim.inspect(clangd_cfg.filetypes)
)
check(
  "clangd 注册后 root_dir 是按 root_markers 找根的函数",
  clangd_cfg ~= nil and type(clangd_cfg.root_dir) == "function"
)
check(
  "clangd 的插件字段（cmds / root_markers）不透传给 vim.lsp.config",
  clangd_cfg ~= nil and clangd_cfg.cmds == nil and clangd_cfg.root_markers == nil,
  clangd_cfg and vim.inspect({ cmds = clangd_cfg.cmds, root_markers = clangd_cfg.root_markers })
)

local bashls_cfg = vim.lsp.config.bashls
check(
  "bashls 注册后 cmd 带 start",
  bashls_cfg ~= nil and vim.deep_equal(bashls_cfg.cmd, { "bash-language-server", "start" }),
  bashls_cfg and vim.inspect(bashls_cfg.cmd)
)
check(
  "bashls 注册后 filetypes 是 sh",
  bashls_cfg ~= nil and vim.deep_equal(bashls_cfg.filetypes, { "sh" }),
  bashls_cfg and vim.inspect(bashls_cfg.filetypes)
)

local py_cfg = vim.lsp.config.basedpyright
check(
  "basedpyright 装了首选时用它自己的 argv",
  py_cfg ~= nil and vim.deep_equal(py_cfg.cmd, { "basedpyright-langserver", "--stdio" }),
  py_cfg and vim.inspect(py_cfg.cmd)
)
check(
  "basedpyright 的 cmds 不透传给 vim.lsp.config",
  py_cfg ~= nil and py_cfg.cmds == nil,
  py_cfg and vim.inspect(py_cfg and py_cfg.cmds)
)
check(
  "basedpyright 的 init_options 原样到达",
  py_cfg ~= nil
    and vim.deep_equal(py_cfg.init_options, {
      python = {
        analysis = {
          autoSearchPaths = true,
          useLibraryCodeForTypes = true,
          autoImportCompletions = true,
        },
      },
    }),
  py_cfg and vim.inspect(py_cfg and py_cfg.init_options)
)

local sorted_enabled = vim.deepcopy(enable_calls)
table.sort(sorted_enabled)
check(
  "三条预设都 enable 了",
  vim.deep_equal(sorted_enabled, { "basedpyright", "bashls", "clangd" }),
  vim.inspect(enable_calls)
)
check(
  "三条状态都是 enabled",
  native.state.clangd == "enabled"
    and native.state.bashls == "enabled"
    and native.state.basedpyright == "enabled",
  vim.inspect(native.state)
)
check(
  "registered 存的是实际选中的 argv",
  vim.deep_equal(native.registered.clangd, { "clangd" })
    and vim.deep_equal(native.registered.bashls, { "bash-language-server", "start" })
    and vim.deep_equal(native.registered.basedpyright, { "basedpyright-langserver", "--stdio" }),
  vim.inspect(native.registered)
)
check("注册成功不 notify（安静）", #notify_calls == 0, vim.inspect(notify_calls))

-- ③ claims：按 filetype 找归属。
check("claims('c') 是 clangd", native.claims("c") == "clangd")
check("claims('cpp') 是 clangd", native.claims("cpp") == "clangd")
check("claims('sh') 是 bashls", native.claims("sh") == "bashls")
check("claims('python') 是 basedpyright", native.claims("python") == "basedpyright")
check("没开的主预设不认领", native.claims("go") == nil)
check("预设表里能按名字找到 clangd", native.preset_for("c") == "clangd")

-- ④ 重复 setup 幂等：候选命令第二次仍然选同一个 argv，不重复 enable。
reset_all("clangd", "bashls", "basedpyright")
stub_executable({ "clangd", "bash-language-server", "basedpyright-langserver" })
native.setup({ clangd = true, bashls = true, basedpyright = true })
local first_enable = vim.deepcopy(enable_calls)
enable_calls = {}
native.setup({ clangd = true, bashls = true, basedpyright = true })
check(
  "重复 setup 不重复 enable",
  #enable_calls == 0 and #first_enable == 3,
  vim.inspect({ first = first_enable, second = enable_calls })
)
check(
  "重复 setup 后状态仍是 enabled",
  native.state.basedpyright == "enabled",
  vim.inspect(native.state)
)

-- ⑤ 只有 pyright：候选回退到第二个，且 registered 记实际 argv。
reset_all("clangd", "bashls", "basedpyright")
stub_executable({ "pyright-langserver" })
native.setup({ basedpyright = true })
py_cfg = vim.lsp.config.basedpyright
check(
  "只装了 pyright 时 cmd 是 pyright-langserver --stdio",
  py_cfg ~= nil and vim.deep_equal(py_cfg.cmd, { "pyright-langserver", "--stdio" }),
  py_cfg and vim.inspect(py_cfg.cmd)
)
check(
  "只装了 pyright 时状态是 enabled",
  native.state.basedpyright == "enabled",
  vim.inspect(native.state)
)
check(
  "registered 记的是 pyright 的 argv（不是候选表）",
  vim.deep_equal(native.registered.basedpyright, { "pyright-langserver", "--stdio" }),
  vim.inspect(native.registered)
)

-- ⑥ 两个都没装：回退第一候选，照常写配置、enable、状态 enabled（错误交给 Neovim 报）。
reset_all("clangd", "bashls", "basedpyright")
stub_executable({})
native.setup({ basedpyright = true })
py_cfg = vim.lsp.config.basedpyright
check(
  "两个 Python 服务器都没装时 cmd 是第一候选",
  py_cfg ~= nil and vim.deep_equal(py_cfg.cmd, { "basedpyright-langserver", "--stdio" }),
  py_cfg and vim.inspect(py_cfg.cmd)
)
check(
  "两个都没装时照常 enable",
  #enable_calls == 1 and enable_calls[1] == "basedpyright",
  vim.inspect(enable_calls)
)
check(
  "两个都没装时状态是 enabled",
  native.state.basedpyright == "enabled",
  vim.inspect(native.state)
)
check(
  "两个都没装时不代报提示（不 notify）",
  #notify_calls == 0,
  vim.inspect(notify_calls)
)
check(
  "两个都没装时 claims('python') 是 basedpyright",
  native.claims("python") == "basedpyright"
)

-- ⑦ 用户覆盖 cmd：cmd 优先于 cmds，sh 当替身。
reset_all("clangd", "bashls", "basedpyright")
stub_executable({ "sh" })
native.setup({
  clangd = { cmd = { "sh" } },
  basedpyright = { cmd = { "sh" } },
})
clangd_cfg = vim.lsp.config.clangd
check(
  "用户覆盖 clangd 的 cmd 原样到达",
  clangd_cfg ~= nil and vim.deep_equal(clangd_cfg.cmd, { "sh" }),
  clangd_cfg and vim.inspect(clangd_cfg.cmd)
)
py_cfg = vim.lsp.config.basedpyright
check(
  "用户覆盖 cmd 时优先于 cmds",
  py_cfg ~= nil and vim.deep_equal(py_cfg.cmd, { "sh" }),
  py_cfg and vim.inspect(py_cfg.cmd)
)
check(
  "覆盖后 registered 记的是用户的 argv",
  vim.deep_equal(native.registered.clangd, { "sh" })
    and vim.deep_equal(native.registered.basedpyright, { "sh" }),
  vim.inspect(native.registered)
)
check(
  "覆盖后状态是 enabled",
  native.state.clangd == "enabled" and native.state.basedpyright == "enabled",
  vim.inspect(native.state)
)

-- 收尾：还原全局桩。
reset_all("clangd", "bashls", "basedpyright")
vim.fn.executable = real_executable
vim.lsp.enable = orig_enable
vim.notify = orig_notify

if #failures > 0 then
  print(("\nFAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("\nPASSED")
os.exit(0)
