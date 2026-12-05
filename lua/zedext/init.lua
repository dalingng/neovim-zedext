--- zedext 主模块：CLI 调用、安装/启用/停用、状态持久化。
local config = require("zedext.config")

local M = {}

local MISSING_BIN =
  "zdext 二进制不存在：请设置 setup({ bin = ... }) 或先编译 target/release/zdext"

--- 同步调 CLI。返回 { code, stdout, stderr }；二进制缺失时 code=127。
function M.run_cli(args, timeout_ms)
  local opts = config.ensure()
  if not opts.bin then
    return { code = 127, stdout = "", stderr = MISSING_BIN }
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

local function tail(text, limit)
  text = vim.trim(text or "")
  if #text <= (limit or 400) then
    return text
  end
  return text:sub(-(limit or 400))
end

--- 白名单条目（来自 CLI 的 support.toml），失败返回 nil, err。
function M.list_extensions()
  local r = M.run_cli({ "list", "--json" })
  if r.code ~= 0 then
    return nil, tail(r.stderr)
  end
  local ok, data = pcall(vim.json.decode, r.stdout)
  if not ok or type(data) ~= "table" then
    return nil, "解析 `zdext list --json` 输出失败"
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

--- 调 host 解析 LSP 命令。成功返回 table，失败返回 nil, err, code。
function M.resolve(id, worktree)
  local r = M.run_cli({
    "resolve",
    id,
    "--worktree",
    worktree or vim.fn.getcwd(),
    "--json",
  })
  local ok, data = pcall(vim.json.decode, r.stdout)
  if not ok or type(data) ~= "table" then
    return nil, tail(r.stderr), r.code
  end
  if data.error then
    return nil, data.error, r.code
  end
  if r.code ~= 0 then
    return nil, tail(r.stderr), r.code
  end
  return data
end

function M.install(id)
  local r = M.run_cli({ "install", id, "--data-dir", config.ensure().data_dir }, 180000)
  if r.code ~= 0 then
    notify(
      ("安装 %s 失败（退出码 %d）：%s"):format(id, r.code, tail(r.stderr)),
      vim.log.levels.ERROR
    )
    return false
  end
  notify(("安装 %s 完成：%s"):format(id, tail(r.stdout)), vim.log.levels.INFO)
  return true
end

function M.install_with_progress(id, callback)
  notify(("正在安装 %s（下载 + sha256 校验）…"):format(id), vim.log.levels.INFO)
  local ok = M.install(id)
  if callback then
    callback(ok)
  end
  return ok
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

--- support.toml 的 filetypes 是 { ZedLanguage = nvim_filetype } 映射，取去重后的值。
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

--- 把 resolved JSON 落成 vim.lsp.config + enable。返回 true/false。
function M.enable(id)
  local opts = config.ensure()
  local ext = M.find_extension(id)
  if not ext then
    notify(("扩展 %s 不在白名单中"):format(id), vim.log.levels.ERROR)
    return false
  end
  local resolved, err = M.resolve(id)
  if not resolved then
    notify(("解析 %s 失败：%s"):format(id, tostring(err)), vim.log.levels.ERROR)
    return false
  end

  local name = "zedext-" .. id
  local filetypes = filetypes_of(ext)
  local user_config = vim.lsp.config[name]
  if user_config ~= nil and opts.conflict ~= "force" then
    local action = opts.conflict == "skip" and "跳过" or "保留用户配置、不覆盖"
    notify(
      ("%s 已存在配置，%s（conflict=%s）"):format(name, action, opts.conflict),
      vim.log.levels.WARN
    )
    return false
  end

  local clashes = conflicting_servers(name, filetypes)
  if #clashes > 0 then
    notify(
      ("检测到同 filetype 的 server：%s；默认不自动禁用"):format(
        table.concat(clashes, ", ")
      ),
      vim.log.levels.WARN
    )
  end

  local lsp_config = {
    cmd = resolved.command,
    filetypes = filetypes,
  }
  if resolved.env and next(resolved.env) ~= nil then
    lsp_config.env = resolved.env
  end
  if resolved.init_options ~= nil then
    lsp_config.init_options = resolved.init_options
  end
  if resolved.settings ~= nil then
    lsp_config.settings = resolved.settings
  end

  vim.lsp.config(name, lsp_config)
  if opts.lsp_autostart then
    vim.lsp.enable(name)
  end
  M.set_enabled(id, true)
  notify(
    ("已启用 %s（filetypes: %s）"):format(name, table.concat(filetypes, ", ")),
    vim.log.levels.INFO
  )
  return true
end

function M.disable(id)
  local name = "zedext-" .. id
  vim.lsp.enable(name, false)
  M.set_enabled(id, false)
  notify(("已停用 %s"):format(name), vim.log.levels.INFO)
  return true
end

function M.setup(opts)
  config.setup(opts)
  return M
end

return M
