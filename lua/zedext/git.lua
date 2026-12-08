--- zedext git 显示层：gutter 变更标记 + 给 #84 / #85 的只读缓存接口。
--- 全插件唯一调用 `git` 的地方——别的模块要 git 数据一律走这里，不要自己 vim.system。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

--- sign 落在 sign 列，组名固定 zedext（测试与用户清场都认这个）。
local SIGN_GROUP = "zedext"
local AUGROUP = "zedext_git"
--- 单文件超过 1 MB 不重算（保留上次的 hunks，不 notify）。
local MAX_BYTES = 1024 * 1024
--- 输入中（on_lines / TextChangedI）按 300ms 节流：debounce=0 也不至于每个按键 spawn 一次 git。
local TEXT_THROTTLE_MS = 300

local SIGN_DEFS = {
  add = { name = "zedext_git_add", text = "+", hl = "ZedextGitAdd", link = "DiffAdd" },
  change = { name = "zedext_git_change", text = "~", hl = "ZedextGitChange", link = "DiffChange" },
  delete = { name = "zedext_git_delete", text = "_", hl = "ZedextGitDelete", link = "DiffDelete" },
}

--- setup() 收到的 git 配置（false = 全关）；nil 时读 config.options.git。
M.opts = nil

--- #84 / #85 直接读这些缓存：同步、不回调。
M.hunks_cache = {}
M.blame_cache = {}
M.status_cache = {}

--- bufnr -> 刷新代号：后一次事件让前一次还没跑的回调作废（debounce 合并）。
local generation = {}
--- bufnr -> 上次文本刷新时刻（节流用）。
local text_refresh_at = {}
--- bufnr -> true：已经 nvim_buf_attach 过，on_lines 覆盖 API 改动（TextChanged 不报 API 改动）。
local attached = {}

--- 前向声明：on_lines 回调要用到（定义在下面）。
local schedule

local function options()
  local raw = M.opts
  if raw == nil then
    raw = config.ensure().git
  end
  if raw == false then
    return { enabled = false, gutter = false, inline_blame = false, debounce = 0 }
  end
  raw = type(raw) == "table" and raw or {}
  return {
    enabled = raw.enabled ~= false,
    gutter = raw.gutter ~= false,
    inline_blame = raw.inline_blame ~= false,
    debounce = math.max(0, tonumber(raw.debounce) or 0),
  }
end

local function normalize(bufnr)
  if bufnr == nil or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

local function buffer_ok(bufnr)
  return vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr)
end

local function git_available()
  return vim.fn.executable("git") == 1
end

--- 同步跑 git；root 非空时统一 `git -C <root>`（不 cd）。失败只回错误码，不抛异常。
local function run(root, args)
  if not git_available() then
    return { code = 127, stdout = "", stderr = gettext.t("找不到 git") }
  end
  local cmd = { "git" }
  if root then
    cmd[#cmd + 1] = "-C"
    cmd[#cmd + 1] = root
  end
  vim.list_extend(cmd, args)
  local ok, result = pcall(function()
    return vim.system(cmd, { text = true, timeout = 15000 }):wait()
  end)
  if not ok or result == nil then
    return { code = -1, stdout = "", stderr = gettext.t("git 调用失败") }
  end
  return { code = result.code or -1, stdout = result.stdout or "", stderr = result.stderr or "" }
end

--- 文本按行切：不区分「末尾有没有换行」，两侧统一补一个换行后再写进临时文件。
local function lines_of(text)
  if text == nil or text == "" then
    return {}
  end
  local body = text
  if body:sub(-1) ~= "\n" then
    body = body .. "\n"
  end
  local lines = {}
  for line in body:gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

local function write_temp(lines)
  local path = vim.fn.tempname()
  vim.fn.writefile(lines, path)
  return path
end

--- buffer 内容 vs HEAD：走 `git diff --no-index`（0.11 / 0.12 通用，且输出就是标准 unified diff）。
--- 返回 nil 表示 git 自己出错（code > 1），空串表示两边一致。
local function unified_diff(root, base_lines, cur_lines, context)
  local base_path = write_temp(base_lines)
  local cur_path = write_temp(cur_lines)
  local result = run(root, {
    "diff",
    "--no-index",
    "--no-color",
    "--no-ext-diff",
    "--unified=" .. tostring(context),
    "--",
    base_path,
    cur_path,
  })
  vim.fn.delete(base_path)
  vim.fn.delete(cur_path)
  if result.code > 1 then
    return nil
  end
  return result.stdout or ""
end

--- `@@ -a,b +c,d @@` -> hunks；行号 1-based，delete 型 count=0 按 base_start 定位。
local function parse_hunks(text)
  local hunks = {}
  for line in text:gmatch("[^\n]+") do
    local a_start, a_count, b_start, b_count = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    if a_start then
      local base_count = a_count ~= "" and tonumber(a_count) or 1
      local count = b_count ~= "" and tonumber(b_count) or 1
      local kind = "change"
      if base_count == 0 then
        kind = "add"
      elseif count == 0 then
        kind = "delete"
      end
      hunks[#hunks + 1] = {
        type = kind,
        start = tonumber(b_start),
        count = count,
        base_start = tonumber(a_start),
        base_count = base_count,
      }
    end
  end
  return hunks
end

--- 把临时文件名换回仓库相对路径，其余保持标准 unified diff（#84 直接解析）。
local function rewrite_headers(text, rel)
  local lines = vim.split(text, "\n", { plain = true })
  local in_header = true
  for i, line in ipairs(lines) do
    if in_header then
      if line:match("^diff %-%-git ") then
        lines[i] = ("diff --git a/%s b/%s"):format(rel, rel)
      elseif line:match("^%-%-%- ") then
        lines[i] = "--- a/" .. rel
      elseif line:match("^%+%+%+ ") then
        lines[i] = "+++ b/" .. rel
      elseif line:match("^@@") then
        in_header = false
      end
    end
  end
  return table.concat(lines, "\n")
end

--- porcelain=v1 -z 的条目：`XY<空格>path\0`（rename 会多一项旧路径）。
local STATUS_MAP = { M = "M", A = "A", D = "D", R = "R", C = "R", U = "U", T = "M" }

local function parse_status(out)
  local items = {}
  local pos = 1
  while true do
    local nul = out:find("\0", pos, true)
    if not nul then
      if pos <= #out then
        items[#items + 1] = out:sub(pos)
      end
      break
    end
    items[#items + 1] = out:sub(pos, nul - 1)
    pos = nul + 1
  end

  local result = {}
  local i = 1
  while i <= #items do
    local entry = items[i]
    local x, y = entry:sub(1, 1), entry:sub(2, 2)
    local path = entry:sub(4)
    if x == "R" or x == "C" or y == "R" or y == "C" then
      i = i + 1
      if path == "" and items[i] then
        path = items[i]
      end
    end
    if path ~= "" then
      local status, staged
      if x == "?" then
        status, staged = "?", false
      elseif x == "U" or y == "U" then
        status, staged = "U", false
      elseif y ~= " " and y ~= "?" then
        status, staged = STATUS_MAP[y] or "M", x ~= " "
      else
        status, staged = STATUS_MAP[x] or "M", true
      end
      result[#result + 1] = { path = path, status = status, staged = staged }
    end
    i = i + 1
  end
  return result
end

--- line-porcelain：每行头是 `sha orig final count`，随后是 author / author-time / summary。
local function parse_blame(out)
  local map = {}
  local current
  for line in out:gmatch("[^\n]+") do
    local sha, _, final = line:match("^(%x+) (%d+) (%d+)")
    if sha and #sha >= 8 then
      current = { sha = sha }
      map[tonumber(final)] = current
    elseif current and line:sub(1, 1) ~= "\t" then
      local author = line:match("^author (.*)$")
      if author then
        current.author = author
      end
      local time = line:match("^author%-time (%d+)$")
      if time then
        current.time = tonumber(time)
      end
      local summary = line:match("^summary (.*)$")
      if summary then
        current.summary = summary
      end
    end
  end
  return map
end

local function fire(bufnr)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = "ZedextGitUpdate",
    modeline = false,
    data = { bufnr = bufnr },
  })
end

local function place_signs(bufnr, hunks)
  vim.fn.sign_unplace(SIGN_GROUP, { buffer = bufnr })
  local max = vim.api.nvim_buf_line_count(bufnr)
  if max < 1 then
    return
  end
  local id = 0
  for _, hunk in ipairs(hunks) do
    local def = SIGN_DEFS[hunk.type]
    if def then
      if hunk.type == "delete" then
        local lnum = math.max(1, math.min(hunk.start, max))
        id = id + 1
        pcall(vim.fn.sign_place, id, SIGN_GROUP, def.name, bufnr, { lnum = lnum, priority = 10 })
      else
        for offset = 0, hunk.count - 1 do
          local lnum = hunk.start + offset
          if lnum >= 1 and lnum <= max then
            id = id + 1
            pcall(
              vim.fn.sign_place,
              id,
              SIGN_GROUP,
              def.name,
              bufnr,
              { lnum = lnum, priority = 10 }
            )
          end
        end
      end
    end
  end
end

local function define_signs()
  for _, def in pairs(SIGN_DEFS) do
    vim.fn.sign_define(def.name, { text = def.text, texthl = def.hl, priority = 10 })
    vim.api.nvim_set_hl(0, def.hl, { link = def.link, default = true })
  end
end

--- Neovim 的空文件是 {""}；HEAD 为空串时把这一行也当空，别给干净的空文件画一条「新增」。
local function normalize_lines(lines, head)
  if head == "" and #lines == 1 and lines[1] == "" then
    return {}
  end
  return lines
end

local function head_text(root, rel)
  local result = run(root, { "show", "HEAD:" .. rel })
  if result.code ~= 0 then
    return nil
  end
  return result.stdout
end

--- buffer 的仓库根 + 仓库相对路径；不在仓库里返回 nil。
local function repo_relative(bufnr)
  local root = M.repo_root(bufnr)
  if not root then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if name:sub(1, #prefix) ~= prefix then
    return nil
  end
  return root, name:sub(#prefix + 1)
end

local function clear_buffer(bufnr)
  M.hunks_cache[bufnr] = nil
  M.blame_cache[bufnr] = nil
  pcall(vim.fn.sign_unplace, SIGN_GROUP, { buffer = bufnr })
  fire(bufnr)
end

local function update_status(root)
  local result = run(root, { "status", "--porcelain=v1", "-z", "--untracked-files=all" })
  if result.code ~= 0 then
    return
  end
  M.status_cache[root] = parse_status(result.stdout)
end

local function compute(bufnr, full)
  if not buffer_ok(bufnr) then
    return
  end
  local opts = options()
  if not opts.enabled then
    return
  end
  local root, rel = repo_relative(bufnr)
  if not root then
    clear_buffer(bufnr)
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local bytes = 0
  for _, line in ipairs(lines) do
    bytes = bytes + #line + 1
  end
  if bytes > MAX_BYTES then
    return
  end
  if not git_available() then
    clear_buffer(bufnr)
    return
  end

  local head = head_text(root, rel)
  if head == nil then
    -- HEAD 里没有：只有已经 git add 过（index 里有）才按「全新增」画，untracked 不画。
    if run(root, { "ls-files", "--error-unmatch", "--", rel }).code ~= 0 then
      M.hunks_cache[bufnr] = nil
      M.blame_cache[bufnr] = nil
      if opts.gutter then
        vim.fn.sign_unplace(SIGN_GROUP, { buffer = bufnr })
      end
      fire(bufnr)
      return
    end
    head = ""
  end

  lines = normalize_lines(lines, head)
  local text = unified_diff(root, lines_of(head), lines, 0)
  if text == nil then
    return
  end
  local hunks = parse_hunks(text)
  M.hunks_cache[bufnr] = hunks
  M.blame_cache[bufnr] = nil
  if opts.gutter then
    place_signs(bufnr, hunks)
  else
    vim.fn.sign_unplace(SIGN_GROUP, { buffer = bufnr })
  end
  if full then
    if opts.inline_blame then
      M.blame(bufnr)
    end
    update_status(root)
  end
  fire(bufnr)
end

local function ensure_attached(bufnr)
  if attached[bufnr] or not buffer_ok(bufnr) then
    return
  end
  local ok = pcall(vim.api.nvim_buf_attach, bufnr, false, {
    on_lines = function(_, buf)
      schedule(buf, false, true)
    end,
    on_reload = function(_, buf)
      schedule(buf, true)
    end,
    on_detach = function(_, buf)
      attached[buf] = nil
    end,
  })
  if ok then
    attached[bufnr] = true
  end
end

function schedule(bufnr, full, from_text)
  bufnr = normalize(bufnr)
  if not buffer_ok(bufnr) then
    return
  end
  local opts = options()
  if not opts.enabled or vim.bo[bufnr].buftype ~= "" then
    return
  end
  if from_text then
    local now = vim.uv.now()
    local last = text_refresh_at[bufnr] or 0
    text_refresh_at[bufnr] = now
    if now - last < TEXT_THROTTLE_MS then
      -- 尾沿：打字停下来 300ms 内还有一次事件也只算一次；程序化改动只发一次事件也不会被吞。
      generation[bufnr] = (generation[bufnr] or 0) + 1
      local token = generation[bufnr]
      vim.defer_fn(function()
        if generation[bufnr] ~= token or not buffer_ok(bufnr) then
          return
        end
        compute(bufnr, false)
      end, TEXT_THROTTLE_MS)
      return
    end
  end
  ensure_attached(bufnr)
  generation[bufnr] = (generation[bufnr] or 0) + 1
  local token = generation[bufnr]
  local function fire_if_current()
    if generation[bufnr] ~= token then
      return
    end
    compute(bufnr, full)
  end
  if opts.debounce > 0 then
    vim.defer_fn(fire_if_current, opts.debounce)
  else
    vim.schedule(fire_if_current)
  end
end

--- 幂等：读 config.options.git（或用传入的表），重建 autocmd 与 sign 定义。
function M.setup(opts)
  if opts == nil then
    M.opts = config.ensure().git
  else
    M.opts = opts
  end
  define_signs()
  M.hunks_cache = {}
  M.blame_cache = {}
  M.status_cache = {}
  generation = {}
  text_refresh_at = {}
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      pcall(vim.fn.sign_unplace, SIGN_GROUP, { buffer = bufnr })
    end
  end
  if not options().enabled then
    return M
  end

  local group = vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    desc = gettext.t("zedext: 进入 buffer 时刷新 git 变更标记"),
    callback = function(args)
      schedule(args.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    desc = gettext.t("zedext: 保存后刷新 git 变更标记"),
    callback = function(args)
      schedule(args.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", {
    group = group,
    desc = gettext.t("zedext: 退出插入模式时刷新 git 变更标记"),
    callback = function(args)
      schedule(args.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("TextChanged", {
    group = group,
    desc = gettext.t("zedext: 文本变化时刷新 git 变更标记（节流）"),
    callback = function(args)
      schedule(args.buf, false, true)
    end,
  })
  vim.api.nvim_create_autocmd("TextChangedI", {
    group = group,
    desc = gettext.t("zedext: 输入中刷新 git 变更标记（节流）"),
    callback = function(args)
      schedule(args.buf, false, true)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "ZedextGitRefresh",
    desc = gettext.t("zedext: 外部请求刷新 git 变更标记"),
    callback = function(args)
      schedule(args.buf, true)
    end,
  })
  vim.api.nvim_create_autocmd("BufDelete", {
    group = group,
    desc = gettext.t("zedext: buffer 删除时清缓存与 sign"),
    callback = function(args)
      M.hunks_cache[args.buf] = nil
      M.blame_cache[args.buf] = nil
      attached[args.buf] = nil
      pcall(vim.fn.sign_unplace, SIGN_GROUP, { buffer = args.buf })
    end,
  })

  -- setup 可能晚于文件打开（lazy.nvim 的 config 时机），补扫已加载 buffer。
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_loaded(bufnr)
      and vim.bo[bufnr].buftype == ""
      and vim.api.nvim_buf_get_name(bufnr) ~= ""
    then
      schedule(bufnr, true)
    end
  end
  return M
end

--- buffer 所在仓库根；不在仓库里返回 nil。
function M.repo_root(bufnr)
  bufnr = normalize(bufnr)
  if not buffer_ok(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  if vim.api.nvim_buf_get_name(bufnr) == "" then
    return nil
  end
  return vim.fs.root(bufnr, { ".git" })
end

--- 上次算好的 hunks（同步读）。空表 = 没有改动；nil = 不在仓库 / untracked / 没算过。
function M.hunks(bufnr)
  return M.hunks_cache[normalize(bufnr)]
end

--- 强制重算（异步）：算完更新 sign 并发 User ZedextGitUpdate。
function M.refresh(bufnr)
  bufnr = normalize(bufnr)
  if not buffer_ok(bufnr) then
    return
  end
  local opts = options()
  if not opts.enabled then
    clear_buffer(bufnr)
    return
  end
  generation[bufnr] = (generation[bufnr] or 0) + 1
  local token = generation[bufnr]
  vim.schedule(function()
    if generation[bufnr] ~= token then
      return
    end
    compute(bufnr, true)
  end)
end

--- 当前目录的变更清单（同步读缓存；没有缓存就现算一次）。
function M.status(cwd)
  if not options().enabled then
    return nil
  end
  cwd = cwd or vim.fn.getcwd()
  local cached = M.status_cache[cwd]
  if cached ~= nil then
    return cached
  end
  if not git_available() then
    return nil
  end
  local toplevel = run(cwd, { "rev-parse", "--show-toplevel" })
  if toplevel.code ~= 0 then
    return nil
  end
  local root = vim.trim(toplevel.stdout)
  if M.status_cache[root] ~= nil then
    M.status_cache[cwd] = M.status_cache[root]
    return M.status_cache[root]
  end
  local result = run(root, { "status", "--porcelain=v1", "-z", "--untracked-files=all" })
  if result.code ~= 0 then
    return nil
  end
  local list = parse_status(result.stdout)
  M.status_cache[root] = list
  M.status_cache[cwd] = list
  return list
end

--- 行 -> 提交信息（同步读缓存；没有缓存就现算一次）。time 是 author-time 的 epoch 秒。
function M.blame(bufnr)
  if not options().enabled then
    return nil
  end
  bufnr = normalize(bufnr)
  local cached = M.blame_cache[bufnr]
  if cached ~= nil then
    return cached
  end
  local root, rel = repo_relative(bufnr)
  if not root then
    return nil
  end
  local result = run(root, { "blame", "--line-porcelain", "--", rel })
  if result.code ~= 0 then
    return nil
  end
  local map = parse_blame(result.stdout)
  M.blame_cache[bufnr] = map
  return map
end

--- 分支名；detached 时短 sha；不在仓库 / 没装 git 返回 nil。
function M.branch(cwd)
  if not options().enabled or not git_available() then
    return nil
  end
  cwd = cwd or vim.fn.getcwd()
  local result = run(cwd, { "rev-parse", "--abbrev-ref", "HEAD" })
  if result.code ~= 0 then
    return nil
  end
  local name = vim.trim(result.stdout)
  if name ~= "HEAD" then
    return name
  end
  local sha = run(cwd, { "rev-parse", "--short", "HEAD" })
  if sha.code ~= 0 then
    return nil
  end
  return vim.trim(sha.stdout)
end

--- 当前 buffer vs HEAD 的标准 unified diff（含上下文行，路径是仓库相对路径）；untracked 返回 nil。
--- opts.context 覆盖上下文行数（默认 3）。
function M.diff_text(bufnr, opts)
  if not options().enabled then
    return nil
  end
  opts = type(opts) == "table" and opts or {}
  bufnr = normalize(bufnr)
  if not buffer_ok(bufnr) then
    return nil
  end
  local root, rel = repo_relative(bufnr)
  if not root then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local head = head_text(root, rel)
  if head == nil then
    if run(root, { "ls-files", "--error-unmatch", "--", rel }).code ~= 0 then
      return nil
    end
    head = ""
  end
  lines = normalize_lines(lines, head)
  local text = unified_diff(root, lines_of(head), lines, tonumber(opts.context) or 3)
  if text == nil then
    return nil
  end
  return rewrite_headers(text, rel)
end

--- health 用：git 能不能跑 + 当前目录是不是仓库。
function M.probe(cwd)
  cwd = cwd or vim.fn.getcwd()
  if not git_available() then
    return { installed = false }
  end
  local version = run(nil, { "--version" })
  if version.code ~= 0 then
    return { installed = false }
  end
  local toplevel = run(cwd, { "rev-parse", "--show-toplevel" })
  return {
    installed = true,
    version = vim.trim(version.stdout),
    root = toplevel.code == 0 and vim.trim(toplevel.stdout) or nil,
  }
end

M.options = options

return M
