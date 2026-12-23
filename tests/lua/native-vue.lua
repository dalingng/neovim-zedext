-- vue_ls 的 tsdk（typescript 的 lib 目录）：`vue-language-server` 2.2.12 在 initialize 里
-- 无条件读 `initializationOptions.typescript.tsdk`，不给就抛
-- "Cannot read properties of undefined (reading 'typescript')"。
-- 这里钉三件事：项目里找得到时报上去、只有服务器旁边找得到时报上去、都找不到时照常 enable
-- （不拦截错误，由语言服务器自己报），外加用户显式给 init_options 时原样透传。
-- 跑法：nvim --headless -u NONE -l tests/lua/native-vue.lua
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

--- 临时根目录放 /tmp 下：仓库里若有 node_modules/typescript，向上查找会把它当成 tsdk。
local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
vim.cmd("cd " .. vim.fn.fnameescape(scratch))

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines or { "" }, path)
end

--- 一个可执行文件当服务器替身（解析要从它的真实路径向上找 typescript）。
local function write_exe(path)
  write_file(path, { "#!/bin/sh", "exit 0" })
  vim.fn.setfperm(path, "rwxr-xr-x")
end

local native = require("zedext.native")
local config = require("zedext.config")
-- 本测试只验 vue_ls 这一条，默认值（native 默认开）由 defaults.lua 钉。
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

--- 打开一个文件当「当前 buffer」，让 tsdk 解析从它的目录开始。
local function edit(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
end

-- ① 项目里自带 typescript：从 buffer 目录向上找到。
local proj = vim.fs.joinpath(scratch, "proj")
local proj_tsdk = vim.fs.joinpath(proj, "node_modules", "typescript", "lib")
write_file(vim.fs.joinpath(proj_tsdk, "typescript.js"), { "// fake typescript" })
edit(vim.fs.joinpath(proj, "src", "App.vue"))
reset_lsp_config("vue_ls")
enable_calls = {}
native.setup({ vue_ls = { cmd = { "sh" } } })
local proj_cfg = vim.lsp.config.vue_ls
check("项目内找到 tsdk 时注册 vue_ls", proj_cfg ~= nil, vim.inspect(native.state))
check(
  "tsdk 指到项目里的 node_modules/typescript/lib",
  proj_cfg ~= nil and proj_cfg.init_options.typescript.tsdk == proj_tsdk,
  proj_cfg and vim.inspect(proj_cfg.init_options)
)
check(
  "报上去的 tsdk 目录真实存在（含 typescript.js）",
  proj_cfg ~= nil
    and vim.fn.filereadable(
        vim.fs.joinpath(proj_cfg.init_options.typescript.tsdk, "typescript.js")
      )
      == 1
)
check(
  "项目内解析到 enable 一次 vue_ls",
  #enable_calls == 1 and enable_calls[1] == "vue_ls",
  vim.inspect(enable_calls)
)
check(
  "项目内解析到状态是 enabled",
  native.state.vue_ls == "enabled",
  vim.inspect(native.state)
)
check(
  "root_markers / needs_tsdk 不当作 LSP 字段写进配置",
  proj_cfg ~= nil and proj_cfg.root_markers == nil and proj_cfg.needs_tsdk == nil,
  proj_cfg and vim.inspect(proj_cfg)
)
-- #77：hybridMode 默认 true 时 vue_ls 把 <script> 里的 TS 功能转交给客户端侧 tsserver
-- （VS Code 由 @vue/typescript-plugin 提供），Neovim 没有这个东西 → hover/definition/
-- references 静默返回空。预设必须显式关掉它，否则 gd / grr / K 在 .vue 里全无反应。
check(
  "预设补上 vue.hybridMode = false",
  proj_cfg ~= nil and vim.tbl_get(proj_cfg.init_options, "vue", "hybridMode") == false,
  proj_cfg and vim.inspect(proj_cfg.init_options)
)
check(
  "注册后仍有 root_dir 回调（按 buffer 找根）",
  proj_cfg ~= nil and type(proj_cfg.root_dir) == "function"
)

-- ② 只有服务器自己旁边有 typescript（dsh-lsp 这类「服务器自带依赖」的装法）。
local srv = vim.fs.joinpath(scratch, "srv")
local srv_bin = vim.fs.joinpath(srv, "vue-language-server")
local srv_tsdk = vim.fs.joinpath(srv, "node_modules", "typescript", "lib")
write_exe(srv_bin)
write_file(vim.fs.joinpath(srv_tsdk, "typescript.js"), { "// fake typescript" })
local bare = vim.fs.joinpath(scratch, "bare")
vim.fn.mkdir(bare, "p")
edit(vim.fs.joinpath(bare, "App.vue"))
reset_lsp_config("vue_ls")
enable_calls = {}
native.setup({ vue_ls = { cmd = { srv_bin } } })
local srv_cfg = vim.lsp.config.vue_ls
check(
  "只有服务器旁边有 tsdk 时也注册 vue_ls",
  srv_cfg ~= nil,
  vim.inspect(native.state)
)
check(
  "tsdk 从服务器可执行文件真实路径旁边解析出来",
  srv_cfg ~= nil and srv_cfg.init_options.typescript.tsdk == srv_tsdk,
  srv_cfg and vim.inspect(srv_cfg.init_options)
)
check(
  "服务器旁边解析到 enable 一次 vue_ls",
  #enable_calls == 1 and enable_calls[1] == "vue_ls",
  vim.inspect(enable_calls)
)

-- ③ 都找不到：不拦截错误，照常 enable 但不注入 tsdk（由语言服务器自己报错）。
reset_lsp_config("vue_ls")
enable_calls = {}
notify_calls = {}
edit(vim.fs.joinpath(bare, "Other.vue"))
local ok = pcall(native.setup, { vue_ls = { cmd = { "sh" } } })
check("找不到 tsdk 时不抛错", ok)
check("找不到 tsdk 时仍写 vim.lsp.config", vim.lsp.config.vue_ls ~= nil)
check(
  "找不到 tsdk 时仍 enable 一次 vue_ls",
  #enable_calls == 1 and enable_calls[1] == "vue_ls",
  vim.inspect(enable_calls)
)
check(
  "找不到 tsdk 时状态是 enabled",
  native.state.vue_ls == "enabled",
  vim.inspect(native.state)
)
check(
  "找不到 tsdk 时不注入 typescript.tsdk（hybridMode 仍保留）",
  vim.lsp.config.vue_ls ~= nil
    and vim.tbl_get(vim.lsp.config.vue_ls.init_options or {}, "typescript", "tsdk") == nil
    and vim.tbl_get(vim.lsp.config.vue_ls.init_options or {}, "vue", "hybridMode") == false,
  vim.lsp.config.vue_ls and vim.inspect(vim.lsp.config.vue_ls.init_options)
)
check(
  "找不到 tsdk 时插件不 notify（错误由服务器报）",
  #notify_calls == 0,
  vim.inspect(notify_calls)
)
local vue_hint = native.hint("vue") or ""
check("hint 只说已启用", vue_hint == "vue_ls 已启用", vue_hint)

-- ④ 用户显式给 init_options：原样到达 vim.lsp.config，不因主机没装 typescript 被跳过。
local custom_tsdk = vim.fs.joinpath(scratch, "custom", "typescript", "lib")
write_file(vim.fs.joinpath(custom_tsdk, "typescript.js"), { "// fake typescript" })
reset_lsp_config("vue_ls")
enable_calls = {}
native.setup({
  vue_ls = { cmd = { "sh" }, init_options = { typescript = { tsdk = custom_tsdk } } },
})
local custom_cfg = vim.lsp.config.vue_ls
check("用户给的 init_options 原样到达 vim.lsp.config", custom_cfg ~= nil)
check(
  "用户给的 tsdk 不被改写",
  custom_cfg ~= nil and custom_cfg.init_options.typescript.tsdk == custom_tsdk,
  custom_cfg and vim.inspect(custom_cfg.init_options)
)
check(
  "用户显式给了 tsdk 时仍 enable",
  #enable_calls == 1 and enable_calls[1] == "vue_ls",
  vim.inspect(enable_calls)
)

-- ④b 用户自己写 hybridMode：按用户的来（预设只是默认值），tsdk 照样注入。
local hybrid_proj = vim.fs.joinpath(proj, "src", "Hybrid.vue")
write_file(hybrid_proj, { "<template><div /></template>" })
edit(hybrid_proj)
reset_lsp_config("vue_ls")
enable_calls = {}
native.setup({
  vue_ls = {
    cmd = { "sh" },
    init_options = { vue = { hybridMode = true } },
  },
})
local hybrid_cfg = vim.lsp.config.vue_ls
check(
  "用户把 hybridMode 写回 true 时不被预设盖掉",
  hybrid_cfg ~= nil and vim.tbl_get(hybrid_cfg.init_options, "vue", "hybridMode") == true,
  hybrid_cfg and vim.inspect(hybrid_cfg.init_options)
)
check(
  "用户覆盖 hybridMode 时 tsdk 仍然注入",
  hybrid_cfg ~= nil and hybrid_cfg.init_options.typescript.tsdk == proj_tsdk,
  hybrid_cfg and vim.inspect(hybrid_cfg.init_options)
)

-- ⑤ 其它预设没有 tsdk 这回事：照旧注册，且配置里不带 init_options。
reset_lsp_config("gopls")
reset_lsp_config("vue_ls")
enable_calls = {}
native.setup({ gopls = { cmd = { "sh" } } })
local gopls_cfg = vim.lsp.config.gopls
check("gopls 不找 tsdk 直接注册", gopls_cfg ~= nil)
check(
  "gopls 的配置里没有 init_options",
  gopls_cfg ~= nil and gopls_cfg.init_options == nil,
  gopls_cfg and vim.inspect(gopls_cfg)
)
check(
  "gopls 覆盖的 cmd 原样到达",
  gopls_cfg ~= nil and vim.deep_equal(gopls_cfg.cmd, { "sh" }),
  gopls_cfg and vim.inspect(gopls_cfg.cmd)
)

reset_lsp_config("vue_ls")
reset_lsp_config("gopls")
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
