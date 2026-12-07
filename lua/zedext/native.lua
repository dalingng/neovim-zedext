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

--- 客户端名 → 预设。cmd 缺省必须显式写；filetypes 是 Neovim filetype。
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
}

--- 客户端名 → 状态：enabled | missing:<命令> | user-config | disabled。
--- `:ZedExt info` 与排障都靠它，别在别处另存一份。
M.state = {}

--- 已经由本插件注册并 enable 过的客户端名（重复 setup 时幂等，别把自己配的当成用户配置）。
M.registered = {}

--- 本次 setup 是否开了原生预设（false / nil 就是没开）。
M.active = false

--- 语言名（filetype）与客户端名都能作为开关的 key。
local function key_index()
  local index = {}
  for name, preset in pairs(M.PRESETS) do
    index[name] = name
    for _, ft in ipairs(preset.filetypes) do
      index[ft] = index[ft] or name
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

--- 注册并启用一个预设。返回 true 表示这次真的 enable 了。
function M.enable(name, overrides)
  local preset = M.PRESETS[name]
  if preset == nil then
    return false
  end
  local cfg = vim.tbl_deep_extend("force", {}, preset, overrides or {})
  local command = cfg.cmd and cfg.cmd[1]
  if command == nil then
    M.state[name] = "missing:"
    return false
  end
  if vim.fn.executable(command) ~= 1 then
    M.state[name] = "missing:" .. command
    return false
  end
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
  vim.lsp.config(name, {
    cmd = cfg.cmd,
    filetypes = cfg.filetypes,
    root_dir = root_dir_fn(cfg.root_markers),
  })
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
function M.preset_for(filetype)
  for name, preset in pairs(M.PRESETS) do
    if vim.tbl_contains(preset.filetypes, filetype) then
      return name
    end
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
  elseif state ~= nil and state:match("^missing:") then
    local command = state:sub(#"missing:" + 1)
    return ("%s 没装（缺 %s）"):format(name, command)
  elseif M.active then
    return name .. " 未启用"
  end
  return ("%s 未开（配置里 native = false）"):format(name)
end

return M
