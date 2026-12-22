--- 原生语言的 LSP 预设。
---
--- zedext 只翻译 Zed 扩展（PHP / Ruby / TOML / C# 这类）；Go / Rust / TS 是 Zed 自己内置
--- 的语言，marketplace 里没有扩展，装了也找不到。所以这里另给一条不属于 Zed
--- 扩展的路径：内置一份 filetype → 常见 LSP 的表，默认开，只接本机装了的（没装自动跳过，
--- 用户自己配过同名客户端也不覆盖）。
---
--- 用法：
---   native = true                       全部预设（装了的），默认值
---   native = false                      全关
---   native = { go = true, rust = false } 按语言 / 客户端名挑
---   native = { gopls = { cmd = { "/opt/gopls" } } } 覆盖命令等字段
---   native = { notify_missing = false }         打开文件缺依赖时不提示（默认提示一次）
local gettext = require("zedext.gettext")

local M = {}

--- 客户端名 → 预设。cmd 或 cmds 必须给一个；filetypes 是 Neovim filetype。
--- hint 是缺依赖时给人复制的安装命令（本插件字段，不透传给 vim.lsp.config）。
M.PRESETS = {
  gopls = {
    cmd = { "gopls" },
    filetypes = { "go", "gomod", "gowork", "gotmpl" },
    root_markers = { "go.work", "go.mod", ".git" },
    hint = "go install golang.org/x/tools/gopls@latest",
  },
  rust_analyzer = {
    cmd = { "rust-analyzer" },
    filetypes = { "rust" },
    root_markers = { "Cargo.toml", ".git" },
    hint = "rustup component add rust-analyzer",
  },
  ts_ls = {
    cmd = { "typescript-language-server", "--stdio" },
    filetypes = { "javascript", "javascriptreact", "typescript", "typescriptreact" },
    root_markers = { "tsconfig.json", "jsconfig.json", "package.json", ".git" },
    -- typescript-language-server 在 initialize 里找不到 workspace / 自带 / 全局的
    -- typescript 就抛 "Could not find a valid TypeScript installation..."。
    -- 找到后写进 initializationOptions.tsserver.fallbackPath（workspace 有版本时
    -- 仍然优先用 workspace 的），找不到就不启用（见 M.find_tsdk）。
    needs_tsdk = "tsserver",
    hint = "npm i -g typescript-language-server typescript",
  },
  vue_ls = {
    cmd = { "vue-language-server", "--stdio" },
    filetypes = { "vue" },
    root_markers = { "package.json", ".git" },
    -- hybridMode 默认 true：服务器把 <script> 里的 TS 功能转交给客户端侧 tsserver
    -- （VS Code 里由 @vue/typescript-plugin 提供）；Neovim 没有加载 TS plugin 的机制，
    -- 于是 hover / definition / references 静默返回空，gd / grr / K 看着就是「没反应」。
    -- 关掉后服务器自己扛 script 级语义；用户自己在 init_options 里改回来照样优先。
    init_options = { vue = { hybridMode = false } },
    -- @vue/language-server 2.x 在 initialize 里无条件读
    -- initializationOptions.typescript.tsdk，不给就在 initialize 阶段抛
    -- "Cannot read properties of undefined (reading 'typescript')"。
    -- 具体目录在这里按本机解析（见 M.find_tsdk），解析不到就不启用。
    needs_tsdk = true,
    hint = "npm i -g @vue/language-server typescript",
  },
  yaml_ls = {
    cmd = { "yaml-language-server", "--stdio" },
    filetypes = { "yaml" },
    root_markers = { ".git" },
    hint = "npm i -g yaml-language-server",
  },
  jsonls = {
    cmd = { "vscode-json-language-server", "--stdio" },
    filetypes = { "json", "jsonc" },
    root_markers = { ".git" },
    hint = "npm i -g vscode-langservers-extracted",
  },
  cssls = {
    cmd = { "vscode-css-language-server", "--stdio" },
    -- scss / sass（缩进语法）交给 some_sass（见下）。
    filetypes = { "css", "less" },
    root_markers = { ".git" },
    hint = "npm i -g vscode-langservers-extracted",
  },
  -- Zed 的 scss 扩展（bajrangCoder/zed-scss）声明了两个 server：默认的 `scss-lsp` 实际包的
  -- 是 vscode-css-language-server，第二个 `some-sass-lsp` 才是 some-sass-language-server。
  -- `.scss` / `.sass` 都走 some-sass（两种语法都支持；变量 / 混入 / 函数的声明跳转才能跨文件），
  -- `.css` / `.less` 仍 cssls。
  some_sass = {
    cmd = { "some-sass-language-server", "--stdio" },
    filetypes = { "scss", "sass" },
    root_markers = { ".git" },
    -- 服务器 initialized 后发 workspace/configuration 要 `somesass` 配置；Neovim 对没配过的
    -- section 回 null，它就不做工作区扫描，@use / @forward 的跨文件跳转（gd / grr）全空。
    -- 给空表走服务端默认值。
    settings = { somesass = {} },
    hint = "npm i -g some-sass-language-server",
  },
  clangd = {
    cmd = { "clangd" },
    filetypes = { "c", "cpp" },
    root_markers = {
      "compile_commands.json",
      "compile_flags.txt",
      "CMakeLists.txt",
      ".clangd",
      ".git",
    },
    hint = "apt install clangd",
  },
  bashls = {
    cmd = { "bash-language-server", "start" },
    filetypes = { "sh" },
    root_markers = { ".git" },
    hint = "npm i -g bash-language-server",
  },
  basedpyright = {
    -- Python 生态有 basedpyright（Zed 默认）与 pyright（Neovim 圈常见）两个可互换的服务器：
    -- 先装哪个用哪个，都没装就安静跳过。
    cmds = {
      { "basedpyright-langserver", "--stdio" },
      { "pyright-langserver", "--stdio" },
    },
    filetypes = { "python" },
    root_markers = {
      "pyproject.toml",
      "setup.py",
      "setup.cfg",
      "requirements.txt",
      "pyrightconfig.json",
      ".git",
    },
    init_options = {
      python = {
        analysis = {
          autoSearchPaths = true,
          useLibraryCodeForTypes = true,
          autoImportCompletions = true,
        },
      },
    },
    hint = "npm i -g basedpyright",
  },
  -- Zed 内置的 Tailwind 支持（不是扩展）：它替你拉起 npm 包
  -- `@tailwindcss/language-server` 的 `tailwindcss-language-server --stdio`，挂在这些语言上。
  -- 它是**附加**服务器：Zed 让它和该语言自己的 LSP 并存（`.vue` 上 vue_ls 与它同时在），
  -- 所以标 extra——native = true 照样开、也能按名字覆盖，但不参与 preset_for：
  -- `.php` 该跑 zedext-php 还是跑，`:ZedExt info` 的归因也不被它抢走。
  tailwindcss = {
    cmd = { "tailwindcss-language-server", "--stdio" },
    filetypes = {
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
    },
    root_markers = {
      "tailwind.config.js",
      "tailwind.config.cjs",
      "tailwind.config.mjs",
      "tailwind.config.ts",
      "package.json",
      ".git",
    },
    hint = "npm i -g @tailwindcss/language-server",
    extra = true,
    -- 只有项目真用到 tailwind 才挂（信号与缺失提示相同：tailwind.config.* 或根
    -- package.json 的 dependencies / devDependencies）。否则每个普通 TS / JS / Vue
    -- 项目都白起一台服务器，`gd` 还会把无关的 tailwindcss 客户端算进去。
    requires_tailwind = true,
  },
}

--- 客户端名 → 状态：enabled | missing:<命令> | user-config | disabled。
--- `:ZedExt info` 与排障都靠它，别在别处另存一份。
M.state = {}

--- 已经由本插件注册并 enable 过的客户端名（重复 setup 时幂等，别把自己配的当成用户配置）。
M.registered = {}

--- 本次 setup 是否开了原生预设（false / nil 就是没开）。
M.active = false

--- 本次会话已经提示过的预设名：每条预设只提醒一次，setup() 时清空。
M.hinted = {}

--- 打开文件时缺依赖要不要 WARN（setup({ native = { notify_missing = false } }) 关闭）。
M.notify_missing = true

--- 语言名（filetype）与客户端名都能作为开关的 key。
--- 附加预设（`extra`）只认客户端名：`vue = true` 必须落到 vue_ls，不能被 tailwindcss 抢走。
local function key_index()
  local index = {}
  for name, preset in pairs(M.PRESETS) do
    index[name] = name
    if preset.extra ~= true then
      for _, ft in ipairs(preset.filetypes) do
        index[ft] = index[ft] or name
      end
    end
  end
  return index
end

--- 按 buffer 找根：项目标记 → 文件所在目录 → cwd（单文件也要有根，否则 LSP 不干活）。
--- predicate 给了就先过它：不过就不调用 on_dir，按 Neovim 的约定表示「这个 buffer 不启动」。
local function root_dir_fn(markers, predicate)
  return function(bufnr, on_dir)
    if predicate ~= nil and not predicate(bufnr) then
      return
    end
    local root = vim.fs.root(bufnr, markers)
    if root == nil then
      local name = vim.api.nvim_buf_get_name(bufnr)
      local dir = name ~= "" and vim.fs.dirname(name) or nil
      root = (dir ~= nil and dir ~= "") and dir or vim.fn.getcwd()
    end
    on_dir(root)
  end
end

--- 从 dir 逐级向上找 node_modules/typescript（含 dir 本身），找到返回 lib 目录。
local function tsdk_upwards(dir)
  if dir == nil or dir == "" then
    return nil
  end
  local current = vim.fs.normalize(dir)
  while current ~= nil and current ~= "" do
    local lib = vim.fs.joinpath(current, "node_modules", "typescript", "lib")
    if vim.fn.filereadable(vim.fs.joinpath(lib, "typescript.js")) == 1 then
      return lib
    end
    local parent = vim.fs.dirname(current)
    current = (parent ~= current) and parent or nil
  end
  return nil
end

--- vue_ls / ts_ls 要的 tsdk（typescript 的 lib 目录），找不到返回 nil。
--- 顺序：当前 buffer 目录 → cwd（都逐级向上找 node_modules/typescript）→
--- 服务器可执行文件真实路径旁边（dsh-lsp 这类把依赖装在服务器目录里的装法）。
function M.find_tsdk(cmd)
  local starts = {}
  local bufname = vim.api.nvim_buf_get_name(0)
  if bufname ~= "" then
    starts[#starts + 1] = vim.fs.dirname(bufname)
  end
  starts[#starts + 1] = vim.fn.getcwd()
  for _, dir in ipairs(starts) do
    local lib = tsdk_upwards(dir)
    if lib ~= nil then
      return lib
    end
  end
  local exe = vim.fn.exepath(cmd and cmd[1] or "")
  if exe ~= "" then
    return tsdk_upwards(vim.fs.dirname(vim.fn.resolve(exe)))
  end
  return nil
end

--- tailwind 是附加预设：只有项目真用到才挂 / 才提示，否则每个不写 tailwind 的 Vue / TS
--- 项目都白起一台服务器，`gd` 也会把无关的 tailwindcss 客户端算进来。
--- 信号：根目录有 tailwind.config.*，或根 package.json 的 dependencies / devDependencies 里有它。
local TAILWIND_MARKERS = {
  "tailwind.config.js",
  "tailwind.config.cjs",
  "tailwind.config.mjs",
  "tailwind.config.ts",
  "package.json",
}

local function package_json_uses_tailwind(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return false
  end
  local decoded
  ok, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok or type(decoded) ~= "table" then
    return false
  end
  for _, field in ipairs({ "dependencies", "devDependencies" }) do
    local deps = decoded[field]
    if type(deps) == "table" and deps.tailwindcss ~= nil then
      return true
    end
  end
  return false
end

local function project_uses_tailwind(bufnr)
  local root = vim.fs.root(bufnr, TAILWIND_MARKERS)
  if root == nil then
    return false
  end
  for _, file in ipairs(TAILWIND_MARKERS) do
    local path = vim.fs.joinpath(root, file)
    if vim.fn.filereadable(path) == 1 then
      if file ~= "package.json" then
        return true
      end
      return package_json_uses_tailwind(path)
    end
  end
  return false
end

--- 预设实际要用的 argv：cmd 优先（两者同时给时以 cmd 为准）；否则按顺序取 cmds 里
--- 第一个 argv[1] 已安装的。都没装返回 nil，由调用方按第一候选报 missing。
function M.resolve_cmd(preset)
  if preset.cmd ~= nil then
    return preset.cmd
  end
  for _, argv in ipairs(preset.cmds or {}) do
    if argv[1] ~= nil and vim.fn.executable(argv[1]) == 1 then
      return argv
    end
  end
  return nil
end

--- 注册并启用一个预设。返回 true 表示这次真的 enable 了。
function M.enable(name, overrides)
  local preset = M.PRESETS[name]
  if preset == nil then
    return false
  end
  local cfg = vim.tbl_deep_extend("force", {}, preset, overrides or {})
  local command = M.resolve_cmd(cfg)
  if command == nil then
    local first = cfg.cmds and cfg.cmds[1]
    M.state[name] = "missing:" .. (first and first[1] or "")
    return false
  end
  if vim.fn.executable(command[1]) ~= 1 then
    M.state[name] = "missing:" .. command[1]
    return false
  end
  cfg.cmd = command
  -- 重复 setup 时我们自己写的配置不算「用户配置」：cmd 还是我们写的那份就是我们的。
  local registered_cmd = M.registered[name]
  local current = vim.lsp.config[name]
  if registered_cmd ~= nil and current ~= nil and vim.deep_equal(current.cmd, registered_cmd) then
    M.state[name] = "enabled"
    return true
  end
  M.registered[name] = nil
  -- 用户自己在 vim.lsp.config 里配过的同名客户端不覆盖、也不重复 enable。
  if vim.lsp.config[name] ~= nil then
    M.state[name] = "user-config"
    return false
  end
  -- 服务器初始化必需的本机 typescript（vue_ls 的 tsdk / ts_ls 的 tsserver）：
  -- 解析不到就不启用，安静降级——调用方不许在这里 notify。
  if cfg.needs_tsdk then
    local want_tsserver = cfg.needs_tsdk == "tsserver"
    local given
    if want_tsserver then
      local tsserver = cfg.init_options and cfg.init_options.tsserver
      given = type(tsserver) == "table" and (tsserver.path or tsserver.fallbackPath) or nil
    else
      local typescript = cfg.init_options and cfg.init_options.typescript
      given = type(typescript) == "table" and typescript.tsdk or nil
    end
    if type(given) ~= "string" or given == "" then
      local tsdk = M.find_tsdk(cfg.cmd)
      if tsdk == nil then
        M.state[name] = "missing:typescript(tsdk)"
        return false
      end
      local inject = want_tsserver
          and { tsserver = { fallbackPath = vim.fs.joinpath(tsdk, "tsserver.js") } }
        or { typescript = { tsdk = tsdk } }
      cfg.init_options = vim.tbl_deep_extend("force", {}, cfg.init_options or {}, inject)
    end
  end
  -- root_markers / needs_tsdk / requires_tailwind / extra / cmds / hint 是本插件自己的
  -- 字段，其余整份交给 vim.lsp.config（用户覆盖的 init_options / settings / handlers
  -- 等也一起透传）。
  local client_cfg = {}
  for key, value in pairs(cfg) do
    if
      key ~= "root_markers"
      and key ~= "needs_tsdk"
      and key ~= "requires_tailwind"
      and key ~= "extra"
      and key ~= "cmds"
      and key ~= "hint"
    then
      client_cfg[key] = value
    end
  end
  local predicate = cfg.requires_tailwind and project_uses_tailwind or nil
  client_cfg.root_dir = root_dir_fn(cfg.root_markers, predicate)
  vim.lsp.config(name, client_cfg)
  vim.lsp.enable(name)
  M.registered[name] = cfg.cmd
  M.state[name] = "enabled"
  return true
end

--- 「缺依赖」提示只认 missing:<命令>；tsdk 那种「服务器装了、项目缺 typescript」
--- 不提示（#81 的约定是打开 .vue 安静降级，`:ZedExt info` 里照旧写明）。
local TSDK_MISSING = "typescript(tsdk)"

--- 缺的服务器命令；状态不是 missing:<命令> 就 nil（enabled / user-config / disabled 都安静）。
local function missing_command(name)
  local state = M.state[name]
  local command = type(state) == "string" and state:match("^missing:(.+)$") or nil
  if command == nil or command == TSDK_MISSING then
    return nil
  end
  return command
end

--- 安装命令 + 一句按语言给的备注（macOS 的替代命令这类）。命令本身是 ASCII 数据，
--- 注释走 gettext（`NOTES`），别把中文混进能直接复制的命令里。
-- 安装命令后面的备注（按 preset 名）：命令本身是 ASCII，说明才需要翻译。
local NOTES = {
  clangd = "（macOS：brew install llvm）",
  basedpyright = "（也可以 npm i -g pyright）",
}

local function hint_text(name, command)
  local preset = M.PRESETS[name]
  local text = (preset and preset.hint) or command
  local note = NOTES[name]
  if note ~= nil then
    text = text .. gettext.t(note)
  end
  return text
end

--- 提示一句：打开的文件 + 缺哪个预设 + 能直接复制的安装命令 + 去哪看全部。
local function report_missing(ft, name, command)
  M.hinted[name] = true
  vim.notify(
    "zedext: "
      .. gettext.t(
        "打开 .%s 需要 %s（没装）。装它：%s。:ZedExt info 看全部原生预设。",
        ft,
        name,
        hint_text(name, command)
      ),
    vim.log.levels.WARN
  )
end

--- FileType 时检查：该 filetype 的主预设 + 附加预设，缺哪个提示哪个（每条每会话一次）。
local function notify_missing_on_filetype(args)
  if not M.active or not M.notify_missing then
    return
  end
  local bufnr = args.buf
  local ft = vim.bo[bufnr].filetype
  if ft == "" then
    return
  end
  local names = {}
  local primary = M.preset_for(ft)
  if primary ~= nil then
    names[#names + 1] = primary
  end
  local extras = {}
  for name, preset in pairs(M.PRESETS) do
    if preset.extra == true and vim.tbl_contains(preset.filetypes, ft) then
      extras[#extras + 1] = name
    end
  end
  table.sort(extras)
  vim.list_extend(names, extras)
  for _, name in ipairs(names) do
    local command = missing_command(name)
    if
      command ~= nil
      and M.hinted[name] == nil
      and (M.PRESETS[name].extra ~= true or project_uses_tailwind(bufnr))
    then
      report_missing(ft, name, command)
    end
  end
end

--- setup() 建一次 FileType autocmd；重复 setup 用 augroup clear 覆盖，不叠加。
local function install_missing_notify(enabled)
  local group = vim.api.nvim_create_augroup("zedext_native_missing", { clear = true })
  if not enabled then
    return
  end
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    callback = notify_missing_on_filetype,
    desc = gettext.t("zedext: 缺原生 LSP 时提示一次安装命令"),
  })
end

--- setup() 里调用。cfg 就是 options.native：false/nil 什么都不做。
--- 返回这次启用成功的客户端名（排好序，测试与 info 都用）。
function M.setup(cfg)
  M.active = false
  M.state = {}
  M.hinted = {}
  M.notify_missing = true
  -- 先清掉上一次 setup 的提示 autocmd；native 关着就到此为止，不留空转的回调。
  install_missing_notify(false)
  if cfg == nil or cfg == false then
    return {}
  end
  local wanted = {}
  if cfg == true then
    for name in pairs(M.PRESETS) do
      wanted[name] = {}
    end
  elseif type(cfg) == "table" then
    M.notify_missing = cfg.notify_missing ~= false
    local index = key_index()
    local picked = 0
    for key, value in pairs(cfg) do
      if key ~= "notify_missing" then
        picked = picked + 1
        local name = index[key]
        if name == nil then
          vim.notify(
            "zedext: "
              .. gettext.t(
                "未知的原生语言预设 %q（可选：%s）",
                tostring(key),
                table.concat(vim.tbl_keys(M.PRESETS), ", ")
              ),
            vim.log.levels.WARN
          )
        elseif value == true then
          wanted[name] = {}
        elseif type(value) == "table" then
          wanted[name] = value
        end
        -- value == false 就是不启用这个预设，默认就没开，不用记
      end
    end
    -- 只写了开关（native = { notify_missing = false }）：其余照默认，全部预设都开。
    if picked == 0 and cfg.notify_missing ~= nil then
      for name in pairs(M.PRESETS) do
        wanted[name] = {}
      end
    end
  else
    vim.notify(
      "zedext: " .. gettext.t("native 只接受 true / false / 表，已忽略"),
      vim.log.levels.WARN
    )
    return {}
  end

  M.active = true
  install_missing_notify(true)
  -- 这次没要的预设记成 disabled，方便 info 说清「有预设但没开」
  for name in pairs(M.PRESETS) do
    if wanted[name] == nil and M.state[name] == nil then
      M.state[name] = "disabled"
    end
  end
  local enabled = {}
  for name in pairs(wanted) do
    if M.enable(name, wanted[name]) then
      enabled[#enabled + 1] = name
    end
  end
  table.sort(enabled)
  return enabled
end

--- 覆盖某个 filetype 的预设名（没有就 nil）。
--- 附加预设（`extra`，目前只有 tailwindcss）不算：它跟着该语言一起挂，不代表接管。
--- 同档按名字排序取靠前的那个，结果不随 pairs 顺序变（claims / info / 按语言名开关都靠它）。
function M.preset_for(filetype)
  local names = {}
  for name, preset in pairs(M.PRESETS) do
    if preset.extra ~= true then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if vim.tbl_contains(M.PRESETS[name].filetypes, filetype) then
      return name
    end
  end
  return nil
end

--- 这个 filetype 是否已经有 native 客户端：预设 enabled（本插件注册了）或 user-config
---（用户自己配了同名客户端）。自动启用据此让路，避免同一 filetype 挂两个客户端。
--- 返回占住它的客户端名；没有则 nil。
function M.claims(filetype)
  local name = M.preset_for(filetype)
  if name == nil then
    return nil
  end
  local state = M.state[name]
  if state == "enabled" or state == "user-config" then
    return name
  end
  return nil
end

--- `:ZedExt info` 用的一句话：nil 表示这个 filetype 没有原生预设。
function M.hint(filetype)
  local name = M.preset_for(filetype)
  if name == nil then
    return nil
  end
  local state = M.state[name]
  if state == "enabled" then
    return gettext.t("%s 已启用", name)
  elseif state == "user-config" then
    return gettext.t("%s 走你自己的配置", name)
  elseif state == "missing:typescript(tsdk)" then
    return gettext.t(
      "%s 缺 typescript（找不到 tsdk：装进项目或服务器旁边后重启 Neovim）",
      name
    )
  elseif state ~= nil and state:match("^missing:") then
    return gettext.t("%s 没装（缺 %s）", name, state:sub(#"missing:" + 1))
  elseif M.active then
    return gettext.t("%s 未启用", name)
  end
  return gettext.t("%s 未开（配置里 native = false）", name)
end

return M
