--- zedext 主模块：CLI 调用、安装/启用/停用、状态持久化。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

--- 缺 CLI 的报错文案；按当前语言现取（:ZedExt lang 之后也要跟着变）。
local function missing_bin()
  return gettext.t(
    "找不到 zedext CLI：插件目录的 bin/、target/release 和 PATH 里都没有——"
      .. "用 :ZedExt cli 从 Releases 下载或在本地编译，或 setup({ bin = ... }) 显式指定"
  )
end

--- 同步调 CLI。返回 { code, stdout, stderr }；二进制缺失时 code=127。
function M.run_cli(args, timeout_ms)
  local opts = config.ensure()
  if not opts.bin then
    return { code = 127, stdout = "", stderr = missing_bin() }
  end
  local cmd = { opts.bin }
  for _, arg in ipairs(args) do
    cmd[#cmd + 1] = arg
  end
  local result = vim.system(cmd, { text = true, timeout = timeout_ms or 30000 }):wait()
  return {
    code = result.code or -1,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
  }
end

local function notify(message, level)
  vim.notify("zedext: " .. message, level)
end

--- 异步调 CLI：不阻塞主线程，回调在 vim.schedule 里拿到 { code, stdout, stderr }。
--- 二进制缺失也走回调，调用方只有一条路径。install 用它；resolve / list / health
--- 仍走同步的 run_cli（它们的调用链是同步的，见 doc/development.md）。
function M.run_cli_async(args, timeout_ms, on_done)
  local opts = config.ensure()
  local function finish(result)
    if on_done then
      on_done(result)
    end
  end
  if not opts.bin then
    vim.schedule(function()
      finish({ code = 127, stdout = "", stderr = missing_bin() })
    end)
    return
  end
  local cmd = { opts.bin }
  for _, arg in ipairs(args) do
    cmd[#cmd + 1] = arg
  end
  vim.system(cmd, { text = true, timeout = timeout_ms or 30000 }, function(result)
    local out = {
      code = result.code or -1,
      stdout = result.stdout or "",
      stderr = result.stderr or "",
    }
    vim.schedule(function()
      finish(out)
    end)
  end)
end

local function tail(text, limit)
  text = vim.trim(text or "")
  if #text <= (limit or 400) then
    return text
  end
  return text:sub(-(limit or 400))
end

--- 已装扩展清单（`zedext plugin list --json`，状态由 CLI 静态判定），失败返回 nil, err。
function M.list_extensions()
  local r = M.run_cli({ "plugin", "list", "--json", "--data-dir", config.ensure().data_dir })
  if r.code ~= 0 then
    return nil, tail(r.stderr)
  end
  local ok, data = pcall(vim.json.decode, r.stdout)
  if not ok or type(data) ~= "table" then
    return nil, gettext.t("解析 `zedext plugin list --json` 输出失败")
  end
  return data
end

function M.find_extension(id)
  local extensions = M.list_extensions()
  if not extensions then
    return nil
  end
  for _, ext in ipairs(extensions) do
    if ext.id == id then
      return ext
    end
  end
  return nil
end

--- vim.json.decode 把 JSON 的 `{}` 解成 vim.empty_dict()（userdata），
--- vim.lsp.config 只接受 table，所以递归归一化。
local function normalize_json(value)
  if type(value) == "userdata" then
    return {}
  end
  if type(value) == "table" then
    local out = {}
    for key, item in pairs(value) do
      out[key] = normalize_json(item)
    end
    return out
  end
  return value
end

--- 已解析结果的缓存：key 是 `id + worktree`。`:ZedExt refresh` 清空。
local resolved_cache = {}
--- 自动启用的内存状态：id -> "enabled" | "failed"。每个扩展每会话最多 resolve 一次
--- （失败的也记下来，避免每打开一个文件就 spawn 一次解析）。
local auto_state = {}
--- filetype -> 扩展 id 索引；nil 表示还没构建，false 表示构建失败（不再重试）。
local auto_index = nil

--- 清空 resolve 缓存（扩展 / LSP 装好后重新解析用）。
function M.refresh()
  local count = 0
  for _ in pairs(resolved_cache) do
    count = count + 1
  end
  resolved_cache = {}
  -- 顺带重置自动启用状态：装好 LSP / 更新扩展后 refresh 能重试之前失败的扩展。
  auto_index = nil
  auto_state = {}
  notify(gettext.t("已清空 %d 条已解析结果", count), vim.log.levels.INFO)
  return count
end

--- 只让某个扩展的 resolve 缓存失效（install / 更新成功后用）：key 是 `id\0root\0settings`，
--- 按 `id\0` 前缀清就够，省得用户自己记得 `:ZedExt refresh`。
local function invalidate_resolve(id)
  local prefix = id .. "\0"
  local removed = 0
  for key in pairs(resolved_cache) do
    if key:sub(1, #prefix) == prefix then
      resolved_cache[key] = nil
      removed = removed + 1
    end
  end
  return removed
end

--- 空 settings 不发 `--settings`（保持旧命令行），非空才编码成 JSON 参数。
local function encode_settings(settings)
  if type(settings) ~= "table" or next(settings) == nil then
    return nil
  end
  return vim.json.encode(settings)
end

--- 调 host 解析 LSP 命令。成功返回 table；失败返回 nil, err, code。
--- err 是 CLI 的 JSON 错误 table（requires_download / unsupported_abi / lsp_missing /
--- host_failed），无法解析时退回 stderr 文本。
--- settings 是用户 LSP settings（`{"<server>": {...}}`，可空）：透传给宿主，
--- 扩展据此算 workspace_configuration；也会进缓存 key，换 settings 会重新解析。
function M.resolve(id, worktree, settings)
  local root = worktree or vim.fn.getcwd()
  local settings_json = encode_settings(settings)
  local cache_key = id .. "\0" .. root .. "\0" .. (settings_json or "")
  if resolved_cache[cache_key] then
    return resolved_cache[cache_key]
  end
  local args = {
    "resolve",
    id,
    "--worktree",
    root,
    "--data-dir",
    config.ensure().data_dir,
    "--json",
  }
  if settings_json then
    args[#args + 1] = "--settings"
    args[#args + 1] = settings_json
  end
  local r = M.run_cli(args)
  local ok, data = pcall(vim.json.decode, r.stdout)
  if not ok or type(data) ~= "table" then
    return nil, tail(r.stderr), r.code
  end
  if data.error then
    return nil, data, r.code
  end
  if r.code ~= 0 then
    return nil, tail(r.stderr), r.code
  end
  resolved_cache[cache_key] = data
  return data
end

--- 把 host 错误翻成人话，给列表和 notify 共用。
function M.explain_error(err, ext)
  local id = ext and ext.id or gettext.t("扩展")
  local binary = (ext and ext.needs_lsp_binary) or gettext.t("对应的 LSP")
  if type(err) == "table" then
    if err.error == "unsupported_abi" then
      return gettext.t(
        "%s 的 ABI 未适配（扩展声明 %s），第一版只支持 %s",
        id,
        tostring(err.got),
        table.concat(err.supported or {}, ", ")
      )
    elseif err.error == "requires_download" then
      return gettext.t(
        "%s 需要自动下载 LSP，第一版不支持；请先手动安装 %s 并确保在 PATH 中",
        id,
        binary
      )
    elseif err.error == "lsp_missing" then
      return gettext.t(
        "找不到 LSP 可执行文件 %s；%s",
        tostring(err.binary),
        tostring(err.hint or gettext.t("请先安装"))
      )
    elseif err.error == "host_failed" then
      -- 最常见的一种：LSP 没装，扩展自己去 GitHub 下载然后失败。
      -- 真正有用的信息在 message 里，不能只回一个错误码。
      return gettext.t(
        "宿主解析失败（%s）：%s",
        id,
        tostring(err.message or gettext.t("未提供原因"))
      )
    end
    return gettext.t("%s 解析失败：%s", id, tostring(err.error or vim.inspect(err)))
  end
  return gettext.t("%s 解析失败：%s", id, tostring(err))
end

--- 安装收尾：notify 结果，成功则让这个扩展的 resolve 缓存失效。
local function finish_install(id, r)
  if r.code ~= 0 then
    notify(
      gettext.t("安装 %s 失败（退出码 %d）：%s", id, r.code, tail(r.stderr)),
      vim.log.levels.ERROR
    )
    return false
  end
  notify(gettext.t("安装 %s 完成：%s", id, tail(r.stdout)), vim.log.levels.INFO)
  invalidate_resolve(id)
  -- 新装的扩展可能带 snippets：清掉按 filetype 的缓存，下次 FileType 重读。
  pcall(function()
    require("zedext.snippets").clear()
  end)
  return true
end

local function install_args(id)
  return { "plugin", "install", id, "--data-dir", config.ensure().data_dir }
end

--- 安装 / 更新扩展（超时 180 秒）。给了 on_done 就异步、不阻塞主线程，回调拿 boolean；
--- 不给时保持同步并返回 boolean（脚本与测试用）。
function M.install(id, on_done)
  if on_done then
    M.run_cli_async(install_args(id), 180000, function(r)
      on_done(finish_install(id, r))
    end)
    return
  end
  return finish_install(id, M.run_cli(install_args(id), 180000))
end

--- 带进度的异步安装：开始时 notify 一条，结束时按结果 notify 并回调。
--- 返回只代表「进程已起」，编辑器状态栏、按键、其它 autocmd 照常跑。
function M.install_with_progress(id, callback)
  notify(gettext.t("正在安装 %s（下载 + sha256 校验）…", id), vim.log.levels.INFO)
  M.install(id, function(ok)
    if callback then
      callback(ok)
    end
  end)
end

local function enabled_path()
  return vim.fs.joinpath(config.ensure().data_dir, "enabled.json")
end

function M.read_enabled()
  local path = enabled_path()
  if vim.fn.filereadable(path) ~= 1 then
    return {}
  end
  local ok, data = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(data) ~= "table" then
    return {}
  end
  return data
end

function M.is_enabled(id)
  return M.read_enabled()[id] == true
end

function M.set_enabled(id, value)
  local data = M.read_enabled()
  if value then
    data[id] = true
  else
    data[id] = nil
  end
  local path = enabled_path()
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ vim.json.encode(data) }, path)
end

--- CLI 给的 filetypes 是 { ZedLanguage = nvim_filetype } 映射，取去重后的值。
local function filetypes_of(ext)
  local out, seen = {}, {}
  for _, ft in pairs(ext.filetypes or {}) do
    if not seen[ft] then
      seen[ft] = true
      out[#out + 1] = ft
    end
  end
  table.sort(out)
  return out
end

--- 同 filetype 的其它 server 名（尽力而为：只看已注册的 vim.lsp.config）。
local function conflicting_servers(name, filetypes)
  local out = {}
  local wanted = {}
  for _, ft in ipairs(filetypes or {}) do
    wanted[ft] = true
  end
  for other, cfg in pairs(vim.lsp.config) do
    if other ~= name and type(cfg) == "table" then
      for _, ft in ipairs(cfg.filetypes or {}) do
        if wanted[ft] then
          out[#out + 1] = other
          break
        end
      end
    end
  end
  return out
end

--- 项目根标记：从 buffer 向上找，找不到就退到文件所在目录，最后才是 cwd。
local ROOT_MARKERS = { ".git", "Cargo.toml", "composer.json", "Gemfile", "package.json" }

--- 按 buffer 找项目根；bufnr 传 0/nil 时取当前 buffer。
local function root_for_buffer(bufnr)
  if bufnr == nil or bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" then
    local root = vim.fs.root(bufnr, ROOT_MARKERS)
    if root then
      return root
    end
    local dir = vim.fs.dirname(name)
    if dir and dir ~= "" then
      return dir
    end
  end
  return vim.fn.getcwd()
end

--- 对已加载且 filetype 匹配的 buffer 触发 FileType：vim.lsp.enable 只在 VimEnter
--- 之后才补接管已有 buffer，启动阶段 / 手动 enable 时得自己触发，否则用户要重新 :e。
local function attach_open_buffers(name, filetypes)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_loaded(bufnr)
      and vim.tbl_contains(filetypes, vim.bo[bufnr].filetype)
      and #vim.lsp.get_clients({ bufnr = bufnr, name = name }) == 0
    then
      pcall(vim.api.nvim_exec_autocmds, "FileType", { buffer = bufnr })
    end
  end
end

--- 扩展给的 workspace_configuration 作基底，用户手写的 settings 深合并覆盖它。
local function merge_settings(template, user)
  local base = type(template) == "table" and normalize_json(template) or {}
  if type(user) ~= "table" or next(user) == nil then
    return base
  end
  return vim.tbl_deep_extend("force", base, normalize_json(user))
end

--- 把 resolved JSON 落成 vim.lsp.config + enable。返回 true/false。
--- enable_opts.settings 是用户 LSP settings，优先级高于扩展模板。
function M.enable(id, enable_opts)
  enable_opts = type(enable_opts) == "table" and enable_opts or {}
  local opts = config.ensure()
  local ext = M.find_extension(id)
  if not ext then
    notify(
      gettext.t("扩展 %s 没装（`zedext plugin list` 可见已装清单）", id),
      vim.log.levels.ERROR
    )
    return false
  end
  local root = root_for_buffer(0)
  local resolved, err = M.resolve(id, root, enable_opts.settings)
  if not resolved then
    notify(M.explain_error(err, ext), vim.log.levels.ERROR)
    return false
  end

  local name = "zedext-" .. id
  local filetypes = filetypes_of(ext)
  local user_config = vim.lsp.config[name]
  if user_config ~= nil and opts.conflict ~= "force" then
    local action = opts.conflict == "skip" and gettext.t("跳过")
      or gettext.t("保留用户配置、不覆盖")
    notify(
      gettext.t("%s 已存在配置，%s（conflict=%s）", name, action, opts.conflict),
      vim.log.levels.WARN
    )
    return false
  end

  local clashes = conflicting_servers(name, filetypes)
  if #clashes > 0 then
    notify(
      gettext.t(
        "检测到同 filetype 的 server：%s；默认不自动禁用",
        table.concat(clashes, ", ")
      ),
      vim.log.levels.WARN
    )
  end

  -- CLI 输出的是 command + args 分离、env 为 [[k, v]] 列表；Neovim 要 cmd 数组 + env map。
  local cmd = { resolved.command }
  for _, arg in ipairs(resolved.args or {}) do
    cmd[#cmd + 1] = arg
  end
  local lsp_config = {
    cmd = cmd,
    filetypes = filetypes,
    -- 必须给 root_dir：Neovim 只会把「有根的客户端」作为 workspaceFolders 发过去，
    -- 而 taplo 这类 LSP 拿不到 workspace 就把文档判成 excluded（不校验、不给补全）。
    -- 按 buffer 找根（项目标记 → 文件所在目录 → cwd），跨目录打开的文件才有自己的根；
    -- resolve 用同一个找根函数（启用时那个 buffer），扩展看到的项目边界与之一致。
    root_dir = function(bufnr, on_dir)
      on_dir(root_for_buffer(bufnr))
    end,
  }
  if resolved.env and #resolved.env > 0 then
    local env = {}
    for _, pair in ipairs(resolved.env) do
      env[pair[1]] = pair[2]
    end
    lsp_config.env = env
  end
  if resolved.init_options ~= nil then
    lsp_config.init_options = normalize_json(resolved.init_options)
  end
  local settings = merge_settings(resolved.workspace_configuration, enable_opts.settings)
  if next(settings) ~= nil then
    lsp_config.settings = settings
  end

  vim.lsp.config(name, lsp_config)
  if opts.lsp_autostart then
    vim.lsp.enable(name)
    attach_open_buffers(name, filetypes)
  end
  M.set_enabled(id, true)
  notify(
    gettext.t("已启用 %s（filetypes: %s）", name, table.concat(filetypes, ", ")),
    vim.log.levels.INFO
  )
  pcall(require("zedext.diagnostics").attach, name)
  return true
end

function M.disable(id)
  local name = "zedext-" .. id
  vim.lsp.enable(name, false)
  M.set_enabled(id, false)
  notify(gettext.t("已停用 %s", name), vim.log.levels.INFO)
  return true
end

--- 自动启用：setup() 装 FileType autocmd，按已装扩展声明的 filetypes 懒启用。
--- 只处理 status = parsable 的扩展（manifest 可读、ABI 在窗口内、有默认 server）；
--- language-only / broken 不自动碰。
local AUTO_GROUP = "zedext_auto_enable"

--- 构建 filetype -> 扩展 id 索引；失败返回 nil, err。
local function build_auto_index()
  local extensions, err = M.list_extensions()
  if not extensions then
    return nil, err
  end
  local index = {}
  for _, ext in ipairs(extensions) do
    if ext.status == "parsable" then
      for _, ft in ipairs(filetypes_of(ext)) do
        index[ft] = index[ft] or ext.id
      end
    end
  end
  return index
end

--- 看 buffer 的 filetype 决定启用谁；每个扩展每会话最多走一次 resolve。
local function auto_enable_buffer(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local ft = vim.bo[bufnr].filetype
  if ft == "" then
    return
  end
  if auto_index == nil then
    local index, err = build_auto_index()
    if not index then
      auto_index = false
      notify(
        gettext.t("自动启用不可用：%s", err or gettext.t("读取扩展清单失败")),
        vim.log.levels.WARN
      )
      return
    end
    auto_index = index
  end
  if auto_index == false then
    return
  end
  local id = auto_index[ft]
  if not id or auto_state[id] ~= nil then
    return
  end
  -- native 已经接管这个 filetype：再跑扩展就是同一个 buffer 挂两个客户端（诊断/补全
  -- 重复），而扩展往往要自己下载 LSP（第一版不支持），每次打开都白冒一条红字。
  if require("zedext.native").claims(ft) then
    return
  end
  -- 手动 enable 过的（配置已存在）只记账，不再 resolve。
  if vim.lsp.config["zedext-" .. id] ~= nil then
    auto_state[id] = "enabled"
    return
  end
  auto_state[id] = "pending"
  local call_ok, enabled = pcall(vim.api.nvim_buf_call, bufnr, function()
    return M.enable(id)
  end)
  if not call_ok then
    auto_state[id] = "failed"
    notify(gettext.t("自动启用 %s 出错：%s", id, tostring(enabled)), vim.log.levels.ERROR)
    return
  end
  auto_state[id] = enabled and "enabled" or "failed"
end

--- 装/清 FileType autocmd；重复 setup 幂等（先删组再建）。
local function setup_auto_enable(enabled)
  pcall(vim.api.nvim_del_augroup_by_name, AUTO_GROUP)
  if not enabled then
    return
  end
  local group = vim.api.nvim_create_augroup(AUTO_GROUP, { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    desc = gettext.t("zedext: 按 filetype 懒启用扩展"),
    callback = function(args)
      auto_enable_buffer(args.buf)
    end,
  })
  -- setup 可能晚于文件打开（lazy.nvim 的 config 时机），补扫已加载 buffer。
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    auto_enable_buffer(bufnr)
  end
end

--- setup() 装过的键位（lhs → true）；改成 keymaps=false 时据此清掉，保证幂等。
local installed_keymaps = {}

--- 按配置建/清默认键位：只在 setup() 调用，不在 plugin/ 里无条件覆盖用户键位。
local function apply_keymaps(keymaps)
  local wanted = type(keymaps) == "table" and keymaps or {}
  for lhs in pairs(installed_keymaps) do
    if wanted[lhs] == nil or wanted[lhs] == false then
      pcall(vim.keymap.del, "n", lhs)
      installed_keymaps[lhs] = nil
    end
  end
  for lhs, spec in pairs(wanted) do
    if type(spec) == "table" and spec.rhs ~= nil then
      -- desc 存的是 msgid（默认键位就是中文文案）：命中有译文就现取，用户写的原文原样返回。
      local desc = gettext.t(spec.desc)
      vim.keymap.set("n", lhs, spec.rhs, { desc = desc, remap = false })
      installed_keymaps[lhs] = true
    end
  end
end

--- `:ZedExt lang` 用：按当前语言重建所有键位（全局 / LSP buffer-local / git 查看 / snippet Tab）。
--- autocmd 的 desc 在各自 setup 时定下，语言切换后要等下次 setup 才换；键位是 immediate 的。
function M.rebuild_keymaps()
  local options = config.ensure()
  apply_keymaps(options.keymaps)
  require("zedext.keymaps").setup(options)
  require("zedext.git_view").setup(options)
  require("zedext.snippets").setup(options.snippets)
  -- 命令的 desc 也是用户可见文案，跟着语言一起换
  require("zedext.command").create()
end

--- 当前分支名（detached HEAD 时是短 sha，非仓库返回 nil）。给状态栏之类的调用方用：
--- `require("zedext").git_branch()`；git 模块不在（#83 未装的那一档）时安静返回 nil。
function M.git_branch(cwd)
  local ok, git = pcall(require, "zedext.git")
  if not ok or type(git) ~= "table" or type(git.branch) ~= "function" then
    return nil
  end
  local ok2, branch = pcall(git.branch, cwd or vim.fn.getcwd())
  if not ok2 then
    return nil
  end
  return branch
end

function M.setup(opts)
  local options = config.setup(opts)
  gettext.setup(options.lang)
  apply_keymaps(options.keymaps)
  -- native 先于 auto_enable：补扫已经打开的 buffer 时，native 已接管的 filetype 才能
  -- 让扩展让路，否则 setup 前开着的 .vue 还会冒一条「需要自动下载 LSP」。
  require("zedext.native").setup(options.native)
  setup_auto_enable(options.auto_enable)
  require("zedext.code_action").install()
  require("zedext.keymaps").setup(options)
  require("zedext.completion").setup(options)
  require("zedext.snippets").setup(options.snippets)
  require("zedext.git").setup(options.git)
  require("zedext.cli_install").setup()
  -- git 数据层先就位，再装「仓库里的 buffer 补 ]c/[c」的补扫，最后接 blame
  require("zedext.git_view").setup(options)
  require("zedext.git_blame").setup(options.git)
  require("zedext.float_close").setup(options)
  require("zedext.colors").setup(options.colors)
  return M
end

return M
