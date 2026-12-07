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
local M = {}

--- 客户端名 → 预设。cmd 或 cmds 必须给一个；filetypes 是 Neovim filetype。
M.PRESETS = {
  gopls = {
    cmd = { "gopls" },
    filetypes = { "go", "gomod", "gowork", "gotmpl" },
    root_markers = { "go.work", "go.mod", ".git" },
  },
  rust_analyzer = {
    cmd = { "rust-analyzer" },
    filetypes = { "rust" },
    root_markers = { "Cargo.toml", ".git" },
  },
  ts_ls = {
    cmd = { "typescript-language-server", "--stdio" },
    filetypes = { "javascript", "javascriptreact", "typescript", "typescriptreact" },
    root_markers = { "tsconfig.json", "jsconfig.json", "package.json", ".git" },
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
  },
  yaml_ls = {
    cmd = { "yaml-language-server", "--stdio" },
    filetypes = { "yaml" },
    root_markers = { ".git" },
  },
  jsonls = {
    cmd = { "vscode-json-language-server", "--stdio" },
    filetypes = { "json", "jsonc" },
    root_markers = { ".git" },
  },
  cssls = {
    cmd = { "vscode-css-language-server", "--stdio" },
    filetypes = { "css", "scss", "less" },
    root_markers = { ".git" },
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
  },
  bashls = {
    cmd = { "bash-language-server", "start" },
    filetypes = { "sh" },
    root_markers = { ".git" },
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
    extra = true,
  },
}

--- 客户端名 → 状态：enabled | missing:<命令> | user-config | disabled。
--- `:ZedExt info` 与排障都靠它，别在别处另存一份。
M.state = {}

--- 已经由本插件注册并 enable 过的客户端名（重复 setup 时幂等，别把自己配的当成用户配置）。
M.registered = {}

--- 本次 setup 是否开了原生预设（false / nil 就是没开）。
M.active = false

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
local function root_dir_fn(markers)
  return function(bufnr, on_dir)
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

--- vue_ls 要的 tsdk（typescript 的 lib 目录），找不到返回 nil。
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
  -- 服务器初始化必需的本机路径（目前只有 vue_ls 的 tsdk）：解析不到就不启用，
  -- 安静降级——调用方不许在这里 notify。
  if cfg.needs_tsdk then
    local given = cfg.init_options and cfg.init_options.typescript
    local tsdk = type(given) == "table" and given.tsdk or nil
    if type(tsdk) ~= "string" or tsdk == "" then
      tsdk = M.find_tsdk(cfg.cmd)
    end
    if tsdk == nil then
      M.state[name] = "missing:typescript(tsdk)"
      return false
    end
    cfg.init_options = vim.tbl_deep_extend(
      "force",
      {},
      cfg.init_options or {},
      { typescript = { tsdk = tsdk } }
    )
  end
  -- root_markers / needs_tsdk / extra / cmds 是本插件自己的字段，其余整份交给
  -- vim.lsp.config（用户覆盖的 init_options / settings / handlers 等也一起透传）。
  local client_cfg = {}
  for key, value in pairs(cfg) do
    if key ~= "root_markers" and key ~= "needs_tsdk" and key ~= "extra" and key ~= "cmds" then
      client_cfg[key] = value
    end
  end
  client_cfg.root_dir = root_dir_fn(cfg.root_markers)
  vim.lsp.config(name, client_cfg)
  vim.lsp.enable(name)
  M.registered[name] = cfg.cmd
  M.state[name] = "enabled"
  return true
end

--- setup() 里调用。cfg 就是 options.native：false/nil 什么都不做。
--- 返回这次启用成功的客户端名（排好序，测试与 info 都用）。
function M.setup(cfg)
  M.active = false
  M.state = {}
  if cfg == nil or cfg == false then
    return {}
  end
  local wanted = {}
  if cfg == true then
    for name in pairs(M.PRESETS) do
      wanted[name] = {}
    end
  elseif type(cfg) == "table" then
    local index = key_index()
    for key, value in pairs(cfg) do
      local name = index[key]
      if name == nil then
        vim.notify(
          ("zedext: 未知的原生语言预设 %q（可选：%s）"):format(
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
  else
    vim.notify("zedext: native 只接受 true / false / 表，已忽略", vim.log.levels.WARN)
    return {}
  end

  M.active = true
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
    return name .. " 已启用"
  elseif state == "user-config" then
    return name .. " 走你自己的配置"
  elseif state == "missing:typescript(tsdk)" then
    return name
      .. " 缺 typescript（`.vue` 找不到 tsdk：装进项目或服务器旁边后重启 Neovim）"
  elseif state ~= nil and state:match("^missing:") then
    local command = state:sub(#"missing:" + 1)
    return ("%s 没装（缺 %s）"):format(name, command)
  elseif M.active then
    return name .. " 未启用"
  end
  return ("%s 未开（配置里 native = false）"):format(name)
end

return M
