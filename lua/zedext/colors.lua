--- Zed 主题 → Neovim 配色：发现主题、读 JSONC 设置、把 style.syntax 映射成 highlight。
--- 纯 Lua、不联网；`colors` 默认 "syntax"（只铺 Zed 语法色，保住终端底色），读不到就安静保持现状。
local gettext = require("zedext.gettext")

local M = {}

local function notify(msg, level)
  vim.notify("zedext: " .. msg, level)
end

--- 正在按 background 变化重刷：这轮不许再写 background，否则 OptionSet 自激。
local reapplying = false

-- ══ 路径 ═══════════════════════════════════════════════════════════════════
-- Zed 在 Linux 上按 XDG 放数据与配置：~/.local/share/zed、~/.config/zed。
local function xdg(kind)
  local env = vim.env[kind == "data" and "XDG_DATA_HOME" or "XDG_CONFIG_HOME"]
  if type(env) == "string" and env ~= "" then
    return env
  end
  return vim.fs.joinpath(
    vim.env.HOME or vim.fn.expand("~"),
    kind == "data" and ".local/share" or ".config"
  )
end

--- colors 配置的表项可覆盖探测到的目录：{ theme, zed_data, config_dir }。
local function paths(opts)
  opts = opts or {}
  local cfg = require("zedext.config").ensure()
  local conf = type(cfg.colors) == "table" and cfg.colors or {}
  local zed_data = opts.zed_data or conf.zed_data
  local config_dir = opts.config_dir or conf.config_dir
  return {
    zed_data = zed_data or vim.fs.joinpath(xdg("data"), "zed"),
    config_dir = config_dir or vim.fs.joinpath(xdg("config"), "zed"),
  }
end

-- ══ JSONC ══════════════════════════════════════════════════════════════════
--- Zed 的 settings.json 是 JSONC：行注释、块注释、尾逗号都得容忍。
--- 字符串里的 `//`、`/*` 和 `,}` 不能误伤，所以逐字符走一遍。
local function strip_jsonc(text)
  local out, pending_comma = {}, false
  local function push(ch)
    out[#out + 1] = ch
  end
  --- 删掉上一个有效字符（尾逗号）——可能隔了若干空白。
  local function drop_comma()
    for k = #out, 1, -1 do
      local ch = out[k]
      if ch == "," then
        table.remove(out, k)
        return
      elseif not ch:match("^%s$") then
        return
      end
    end
  end
  local i, n = 1, #text
  while i <= n do
    local ch = text:sub(i, i)
    if ch == '"' then
      -- 整个字符串原样拷过来（转义字符跳过两个）。
      local j = i + 1
      while j <= n do
        local c = text:sub(j, j)
        if c == "\\" then
          j = j + 2
        elseif c == '"' then
          break
        else
          j = j + 1
        end
      end
      push(text:sub(i, math.min(j, n)))
      pending_comma = false
      i = math.min(j, n) + 1
    elseif ch == "/" and text:sub(i + 1, i + 1) == "/" then
      i = text:find("\n", i, true) or (n + 1) -- 保留换行，防止两行拼一起
    elseif ch == "/" and text:sub(i + 1, i + 1) == "*" then
      local close = text:find("*/", i + 2, true)
      i = close and (close + 2) or (n + 1)
    elseif ch:match("^%s$") then
      push(ch)
      i = i + 1
    elseif ch == "," then
      push(ch)
      pending_comma = true
      i = i + 1
    elseif ch == "}" or ch == "]" then
      if pending_comma then
        drop_comma()
      end
      push(ch)
      pending_comma = false
      i = i + 1
    else
      push(ch)
      pending_comma = false
      i = i + 1
    end
  end
  return table.concat(out)
end

--- 解析 JSONC 文本；失败返回 nil, 原因（不抛错）。
function M.decode_jsonc(text)
  if type(text) ~= "string" or text == "" then
    return nil, gettext.t("内容为空")
  end
  -- 主题与 settings 大多是纯 JSON：先直接解，失败才逐字符剥注释（那一步是启动开销的大头）。
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok then
    ok, decoded = pcall(vim.json.decode, strip_jsonc(text))
  end
  if not ok then
    return nil, tostring(decoded)
  end
  if type(decoded) ~= "table" then
    return nil, gettext.t("顶层不是 JSON 对象")
  end
  return decoded
end

local function read_jsonc(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil, gettext.t("读不到 %s", path)
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return nil, gettext.t("读不到 %s", path)
  end
  return M.decode_jsonc(table.concat(lines, "\n"))
end

-- ══ 主题索引缓存 ═══════════════════════════════════════════════════════════
--- 主题文件的索引（name / appearance / index）落盘复用：启动时只 stat 一遍文件，不再把
--- 每个主题文件整份解析（本机 7 文件 33 主题：36 ms → 0.5 ms）。键是文件绝对路径——天然
--- 带上 `zed_data` / `config_dir` 覆盖，不同目录的同名文件不会互相顶掉；值里的 (mtime, size)
--- 变了才重解那一个文件。`v` 不认识就当没有，重扫重建。
local INDEX_VERSION = 1

local function index_path()
  return vim.fs.joinpath(vim.fn.stdpath("cache"), "zedext", "themes-index.json")
end

--- 读索引：不存在 / 读不出 / 版本不认识 / 结构不对，一律当空缓存（静默重扫）。
local function read_index()
  local ok, lines = pcall(vim.fn.readfile, index_path())
  if ok and type(lines) == "table" then
    local dec_ok, doc = pcall(vim.json.decode, table.concat(lines, "\n"))
    if
      dec_ok
      and type(doc) == "table"
      and doc.v == INDEX_VERSION
      and type(doc.files) == "table"
    then
      return { v = INDEX_VERSION, built_at = tonumber(doc.built_at) or 0, files = doc.files }
    end
  end
  return { v = INDEX_VERSION, built_at = 0, files = {} }
end

--- 写索引：先写 .tmp 再 rename，下次读到的永远是一份完整文件；目录不可写就静默放弃。
local function write_index(files)
  local path = index_path()
  local dir = vim.fs.dirname(path)
  if vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local tmp = path .. ".tmp"
  local payload = vim.json.encode({
    v = INDEX_VERSION,
    built_at = os.time(),
    files = files,
  })
  if not pcall(vim.fn.writefile, { payload }, tmp) then
    return false
  end
  if not pcall(vim.uv.fs_rename, tmp, path) then
    pcall(vim.fn.delete, tmp)
    return false
  end
  return true
end

--- 条目还能用吗：mtime（秒 + 纳秒）与大小都没变，且文件时间早于上次写索引的时刻。
--- 后一条挡「同一秒内改了文件、mtime 与 size 却都没变」——分不清就宁可重解一次，不靠进程内状态。
local function index_fresh(entry, stat, built_at)
  if type(entry) ~= "table" or type(entry.themes) ~= "table" then
    return false
  end
  local mtime = stat.mtime or {}
  return entry.sec == (mtime.sec or 0)
    and entry.nsec == (mtime.nsec or 0)
    and entry.size == (stat.size or 0)
    and (mtime.sec or 0) < built_at
end

--- 解析一个主题文件，只留发现主题要用的字段（主题正文仍由 load() 按需读）。
local function index_file(path)
  local doc = read_jsonc(path)
  if type(doc) ~= "table" or type(doc.themes) ~= "table" then
    return nil
  end
  local themes = {}
  for index, theme in ipairs(doc.themes) do
    local name = type(theme) == "table" and theme.name or nil
    if type(name) == "string" and name ~= "" then
      themes[#themes + 1] = {
        name = name,
        appearance = theme.appearance or (theme.style and theme.style.appearance) or "dark",
        index = index,
      }
    end
  end
  return themes
end

-- ══ 发现主题 ═══════════════════════════════════════════════════════════════
--- 扫 <zed-data>/extensions/installed/*/themes/*.json 与 <config>/themes/*.json。
--- 一个文件可含多个 theme，全部展开；同名保留先出现的（用户主题目录优先）。
--- 返回 { { name, appearance, path, index }, ... }，按名字排序。
function M.discover(opts)
  local dirs = paths(opts)
  local patterns = {
    vim.fs.joinpath(dirs.config_dir, "themes", "*.json"),
    vim.fs.joinpath(dirs.zed_data, "extensions", "installed", "*", "themes", "*.json"),
  }
  local scanned = {}
  for _, pattern in ipairs(patterns) do
    for _, path in ipairs(vim.fn.glob(pattern, false, true)) do
      scanned[#scanned + 1] = path
    end
  end

  local cache = read_index()
  local files, found, seen, changed = {}, {}, {}, false
  for _, path in ipairs(scanned) do
    local stat = vim.uv.fs_stat(path)
    local entry = cache.files[path]
    local themes
    if stat and index_fresh(entry, stat, cache.built_at) then
      themes = entry.themes
      files[path] = entry
    else
      themes = index_file(path)
      changed = true
      if themes and stat then
        local mtime = stat.mtime or {}
        files[path] = {
          sec = mtime.sec or 0,
          nsec = mtime.nsec or 0,
          size = stat.size or 0,
          themes = themes,
        }
      end
    end
    if themes then
      for _, theme in ipairs(themes) do
        local key = theme.name:lower()
        if not seen[key] then
          seen[key] = true
          found[#found + 1] = {
            name = theme.name,
            appearance = theme.appearance,
            path = path,
            index = theme.index,
          }
        end
      end
    end
  end

  -- 本次没扫到的旧条目（删了扩展、换了主题目录）不留在缓存里。
  local keep = {}
  for _, path in ipairs(scanned) do
    keep[path] = true
  end
  for path in pairs(cache.files) do
    if not keep[path] then
      changed = true
    end
  end

  table.sort(found, function(a, b)
    return a.name:lower() < b.name:lower()
  end)
  if changed then
    write_index(files)
  end
  return found
end

--- 按名字找主题（先精确、再忽略大小写），返回发现项。
function M.find(name, opts)
  if type(name) ~= "string" or name == "" then
    return nil, gettext.t("没有指定主题名")
  end
  local themes = M.discover(opts)
  for _, theme in ipairs(themes) do
    if theme.name == name then
      return theme
    end
  end
  for _, theme in ipairs(themes) do
    if theme.name:lower() == name:lower() then
      return theme
    end
  end
  return nil, gettext.t("没找到 Zed 主题「%s」（扫了 %d 个主题）", name, #themes)
end

--- 读发现项所在的文件，取出该 theme 的完整定义（含 style）。
function M.load(entry)
  local doc, err = read_jsonc(entry.path)
  if not doc then
    return nil, err
  end
  local theme = type(doc.themes) == "table" and doc.themes[entry.index] or nil
  if type(theme) ~= "table" then
    return nil, gettext.t("%s 里没有第 %d 个主题", entry.path, entry.index)
  end
  return theme
end

-- ══ 跟随当前主题 ═══════════════════════════════════════════════════════════
--- 当前是深色还是浅色：`$COLORFGBG`（xterm / konsole 等会设成 `前景;背景`，背景 0 附近算
--- 深色、15 附近算浅色）→ `vim.o.background` → dark。Neovim 本身拿不到 OS 的明暗。
function M.background_kind()
  local fgbg = vim.env.COLORFGBG
  if type(fgbg) == "string" then
    local index = tonumber(fgbg:match("%d*;(%d+)$") or "")
    if index ~= nil then
      return index < 8 and "dark" or "light"
    end
  end
  return vim.o.background == "light" and "light" or "dark"
end

--- settings.theme 可能是名字，也可能是 { mode, dark, light }；返回主题名。
--- `mode` 只有明确写 light / dark 时才照它；"system"（或没写）按 background 选变体。
function M.theme_name_from_settings(settings, background)
  local theme = type(settings) == "table" and settings.theme or nil
  if type(theme) == "string" then
    return theme ~= "" and theme or nil
  end
  if type(theme) ~= "table" then
    return nil
  end
  local mode = theme.mode
  if mode == "light" then
    return theme.light or theme.dark
  end
  if mode == "dark" then
    return theme.dark or theme.light
  end
  local kind = background or M.background_kind()
  if kind == "light" then
    return theme.light or theme.dark
  end
  return theme.dark or theme.light
end

--- 读 <config>/settings.json 里的当前主题名。
function M.current_theme_name(opts)
  local dirs = paths(opts)
  local path = vim.fs.joinpath(dirs.config_dir, "settings.json")
  local settings, err = read_jsonc(path)
  if not settings then
    return nil, err
  end
  local name = M.theme_name_from_settings(settings)
  if not name then
    return nil, gettext.t("%s 里没有 theme", path)
  end
  return name
end

-- ══ 色值 / highlight ═══════════════════════════════════════════════════════
--- Zed 的色值可能是 #rrggbbaa，nvim 的 hl 只认 #rrggbb：截掉 alpha，统一小写。
function M.hex(color)
  if type(color) ~= "string" then
    return nil
  end
  local six = color:match("^#(%x%x%x%x%x%x)")
  return six and "#" .. six:lower() or nil
end

--- Zed 的 { color, font_style, font_weight } → nvim_set_hl 的属性表。
function M.spec(token)
  if type(token) ~= "table" then
    return nil
  end
  local hl = { fg = M.hex(token.color) }
  local style = tostring(token.font_style or "")
  hl.italic = style:find("italic", 1, true) ~= nil or nil
  hl.bold = (style:find("bold", 1, true) ~= nil or (tonumber(token.font_weight) or 0) >= 700) or nil
  hl.underline = style:find("underline", 1, true) ~= nil or nil
  hl.strikethrough = style:find("strikethrough", 1, true) ~= nil or nil
  if not (hl.fg or hl.italic or hl.bold or hl.underline or hl.strikethrough) then
    return nil
  end
  return hl
end

--- 传统语法组 → Zed syntax token（按顺序取第一个存在的）。
local SYNTAX_GROUPS = {
  Comment = { "comment" },
  Constant = { "constant" },
  String = { "string" },
  Character = { "string" },
  Number = { "number" },
  Boolean = { "boolean" },
  Float = { "number" },
  Identifier = { "variable" },
  Function = { "function" },
  Statement = { "keyword" },
  Conditional = { "keyword" },
  Repeat = { "keyword" },
  Label = { "label" },
  Operator = { "operator" },
  Keyword = { "keyword" },
  Exception = { "keyword" },
  PreProc = { "preproc" },
  Include = { "preproc" },
  Define = { "preproc" },
  Macro = { "preproc" },
  PreCondit = { "preproc" },
  Type = { "type" },
  StorageClass = { "type" },
  Structure = { "type" },
  Typedef = { "type" },
  Special = { "primary" },
  SpecialChar = { "string.escape" },
  Tag = { "tag" },
  Delimiter = { "punctuation.bracket" },
  SpecialComment = { "comment.doc" },
  Debug = { "primary" },
  Underlined = { "link_uri" },
}

--- treesitter capture → Zed syntax token（0.11 / 0.12 同名）。
local TS_GROUPS = {
  ["@comment"] = "comment",
  ["@comment.documentation"] = "comment.doc",
  ["@constant"] = "constant",
  ["@constant.builtin"] = "constant",
  ["@constant.macro"] = "constant",
  ["@string"] = "string",
  ["@string.regex"] = "string.regex",
  ["@string.escape"] = "string.escape",
  ["@string.special"] = "string.special",
  ["@string.special.symbol"] = "string.special.symbol",
  ["@character"] = "string",
  ["@number"] = "number",
  ["@boolean"] = "boolean",
  ["@variable"] = "variable",
  ["@variable.builtin"] = "variable.special",
  ["@variable.parameter"] = "variable",
  ["@variable.member"] = "property",
  ["@field"] = "property",
  ["@property"] = "property",
  ["@function"] = "function",
  ["@function.builtin"] = "function",
  ["@function.call"] = "function",
  ["@function.method"] = "function",
  ["@function.macro"] = "preproc",
  ["@method"] = "function",
  ["@constructor"] = "constructor",
  ["@keyword"] = "keyword",
  ["@keyword.function"] = "keyword",
  ["@keyword.return"] = "keyword",
  ["@keyword.operator"] = "operator",
  ["@keyword.import"] = "preproc",
  ["@conditional"] = "keyword",
  ["@repeat"] = "keyword",
  ["@exception"] = "keyword",
  ["@label"] = "label",
  ["@operator"] = "operator",
  ["@type"] = "type",
  ["@type.builtin"] = "type",
  ["@type.definition"] = "type",
  ["@type.qualifier"] = "keyword",
  ["@attribute"] = "attribute",
  ["@namespace"] = "primary",
  ["@module"] = "primary",
  ["@tag"] = "tag",
  ["@tag.attribute"] = "attribute",
  ["@tag.delimiter"] = "punctuation.delimiter",
  ["@punctuation"] = "punctuation",
  ["@punctuation.bracket"] = "punctuation.bracket",
  ["@punctuation.delimiter"] = "punctuation.delimiter",
  ["@punctuation.special"] = "punctuation.special",
  ["@title"] = "title",
  ["@markup.heading"] = "title",
  ["@markup.link"] = "link_text",
  ["@markup.link.url"] = "link_uri",
  ["@markup.raw"] = "text.literal",
  ["@markup.strong"] = "emphasis.strong",
  ["@markup.italic"] = "emphasis",
  ["@diff.plus"] = "created",
  ["@diff.minus"] = "deleted",
  ["@diff.delta"] = "modified",
}

--- LSP 语义高亮（Neovim 的 @lsp.type.*）→ Zed syntax token。
local LSP_GROUPS = {
  ["@lsp.type.class"] = "type",
  ["@lsp.type.enum"] = "enum",
  ["@lsp.type.enumMember"] = "constant",
  ["@lsp.type.function"] = "function",
  ["@lsp.type.interface"] = "type",
  ["@lsp.type.keyword"] = "keyword",
  ["@lsp.type.macro"] = "preproc",
  ["@lsp.type.method"] = "function",
  ["@lsp.type.namespace"] = "primary",
  ["@lsp.type.number"] = "number",
  ["@lsp.type.parameter"] = "variable",
  ["@lsp.type.property"] = "property",
  ["@lsp.type.string"] = "string",
  ["@lsp.type.struct"] = "type",
  ["@lsp.type.type"] = "type",
  ["@lsp.type.typeParameter"] = "type",
  ["@lsp.type.variable"] = "variable",
  ["@lsp.type.modifier"] = "keyword",
  ["@lsp.type.operator"] = "operator",
  ["@lsp.type.decorator"] = "attribute",
  ["@lsp.type.event"] = "primary",
}

--- UI 组 → style 里的色键（点号就是键名本身）。
local UI_GROUPS = {
  Normal = { fg = "editor.foreground", bg = "editor.background" },
  NormalFloat = { bg = "editor.active_line.background" },
  NormalNC = { fg = "editor.foreground", bg = "editor.background" },
  LineNr = { fg = "editor.line_number" },
  CursorLine = { bg = "editor.active_line.background" },
  CursorLineNr = { fg = "editor.active_line_number", bold = true },
  Cursor = { fg = "editor.background", bg = "editor.foreground" },
  Visual = { bg = "search.match_background" },
  Search = { fg = "editor.foreground", bg = "search.match_background" },
  IncSearch = { fg = "editor.background", bg = "text.accent" },
  Pmenu = { fg = "editor.foreground", bg = "editor.active_line.background" },
  PmenuSel = { fg = "editor.background", bg = "text.accent" },
  StatusLine = { fg = "editor.foreground", bg = "editor.active_line.background" },
  StatusLineNC = { fg = "editor.line_number", bg = "editor.background" },
  VertSplit = { fg = "border" },
  WinSeparator = { fg = "border" },
  SignColumn = { bg = "editor.background" },
  Folded = { fg = "editor.active_line_number", bg = "editor.active_line.background" },
  NonText = { fg = "editor.line_number" },
  SpecialKey = { fg = "editor.line_number" },
  Whitespace = { fg = "editor.line_number" },
  TabLine = { fg = "editor.line_number", bg = "editor.active_line.background" },
  TabLineSel = { fg = "editor.foreground", bg = "editor.background", bold = true },
  TabLineFill = { bg = "editor.active_line.background" },
  Directory = { fg = "text.accent" },
  Title = { fg = "text.accent", bold = true },
  ErrorMsg = { fg = "error" },
  WarningMsg = { fg = "warning" },
  MoreMsg = { fg = "success" },
  Question = { fg = "success" },
  MatchParen = { bg = "editor.active_line.background", bold = true },
  DiagnosticError = { fg = "error" },
  DiagnosticWarn = { fg = "warning" },
  DiagnosticInfo = { fg = "info" },
  DiagnosticHint = { fg = "hint" },
  DiagnosticOk = { fg = "success" },
  DiffAdd = { fg = "created" },
  DiffDelete = { fg = "deleted" },
  DiffChange = { fg = "modified" },
  DiffText = { fg = "modified", bold = true },
}

--- 主题 JSON → { group = hl 属性表 }。纯函数，测试直接断值。
--- `syntax_only` 时只出语法 / LSP 语义组，不出 UI 组（保住终端底色与前景）。
function M.highlights(theme, syntax_only)
  local style = type(theme) == "table" and theme.style or nil
  if type(style) ~= "table" then
    return {}
  end
  local syntax = type(style.syntax) == "table" and style.syntax or {}
  local groups = {}

  for group, tokens in pairs(SYNTAX_GROUPS) do
    for _, token in ipairs(tokens) do
      local hl = M.spec(syntax[token])
      if hl then
        groups[group] = hl
        break
      end
    end
  end
  for group, token in pairs(TS_GROUPS) do
    local hl = M.spec(syntax[token])
    if hl then
      groups[group] = hl
    end
  end
  for group, token in pairs(LSP_GROUPS) do
    local hl = M.spec(syntax[token])
    if hl then
      groups[group] = hl
    end
  end
  if syntax_only then
    return groups
  end
  for group, refs in pairs(UI_GROUPS) do
    local hl = { fg = M.hex(style[refs.fg]), bg = M.hex(style[refs.bg]) }
    hl.bold = refs.bold or nil
    hl.italic = refs.italic or nil
    if hl.fg or hl.bg or hl.bold or hl.italic then
      groups[group] = hl
    end
  end
  return groups
end

--- 主题名 → 配色名（lazyvim-moon），给 vim.g.colors_name 用。
function M.slug(name)
  return (name or ""):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
end

--- 写进 Neovim：背景、清旧色、逐组 nvim_set_hl、广播 ColorScheme。
--- `syntax_only` 只写给了色的组，不清高亮、不改 background——终端底色与前景原样保留。
function M.apply_groups(theme, groups, syntax_only)
  vim.o.termguicolors = true
  if syntax_only then
    for group, hl in pairs(groups) do
      pcall(vim.api.nvim_set_hl, 0, group, hl)
    end
    return true
  end
  local appearance = theme.appearance == "light" and "light" or "dark"
  if not reapplying then
    vim.o.background = appearance
  end
  pcall(vim.cmd, "highlight clear")
  if vim.fn.exists("syntax_on") == 1 then
    pcall(vim.cmd, "syntax reset")
  end
  for group, hl in pairs(groups) do
    pcall(vim.api.nvim_set_hl, 0, group, hl)
  end
  vim.g.colors_name = M.slug(theme.name)
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  return true
end

--- 应用一个主题：可以是发现项、也可以是主题名。返回 true 或 nil, 原因。
--- `syntax_only` 时只铺语法色，不动 Normal / NormalNC / NormalFloat 与背景。
function M.apply(theme, opts, syntax_only)
  local entry = theme
  if type(theme) == "string" then
    local err
    entry, err = M.find(theme, opts)
    if not entry then
      return nil, err
    end
  end
  if type(entry) ~= "table" or type(entry.path) ~= "string" then
    return nil, gettext.t("主题参数不对（要么名字，要么 discover() 的返回项）")
  end
  -- 名字：load 后以文件里的真实定义为准。
  local full, err
  if type(entry.name) == "string" and type(entry.index) == "number" then
    full, err = M.load(entry)
  else
    full, err = entry, nil
  end
  if not full then
    return nil, err
  end
  local groups = M.highlights(full, syntax_only)
  if next(groups) == nil then
    return nil, gettext.t("主题「%s」没有可用的 style.syntax", entry.name or "?")
  end
  return M.apply_groups({
    name = entry.name or full.name or "zed",
    appearance = entry.appearance or full.appearance,
  }, groups, syntax_only)
end

--- 跟随 Zed 当前主题（true / "syntax"）时，明暗一变就按同一路径重刷一次。
--- `opts` 是 colors 表的目录覆盖项；读不到主题就保持现状，不再吵（重刷本身不改 background）。
local function watch_background(opts, syntax_only)
  vim.api.nvim_create_autocmd("OptionSet", {
    pattern = "background",
    group = vim.api.nvim_create_augroup("zedext_colors", { clear = true }),
    callback = function()
      local name = M.current_theme_name(opts)
      if not name then
        return
      end
      reapplying = true
      local ok, err = M.apply(name, opts, syntax_only)
      reapplying = false
      if not ok and err then
        notify(gettext.t("%s；配色保持现状", err), vim.log.levels.INFO)
      end
    end,
  })
end

--- setup({ colors = ... })：false/nil 关闭、true 跟随 Zed 当前主题（整片）、"syntax" 只铺语法色
--- （默认值）、字符串=指定主题名、表={ theme, zed_data, config_dir }。启动时调用一次，失败只提示不炸。
function M.setup(value)
  local wanted = type(value) == "table" and value.theme or value
  local opts = type(value) == "table" and value or nil
  if wanted == nil or wanted == false then
    pcall(vim.api.nvim_del_augroup_by_name, "zedext_colors")
    return
  end
  local syntax_only = wanted == "syntax"
  local name = wanted
  if wanted == true or syntax_only then
    local err
    name, err = M.current_theme_name(opts)
    if not name then
      notify(
        gettext.t(
          "跟随 Zed 主题失败（%s），配色保持现状；不想跟随就写 colors = false",
          err or gettext.t("读不到当前主题")
        ),
        vim.log.levels.INFO
      )
      return
    end
  end
  local ok, err = M.apply(name, opts, syntax_only)
  if not ok then
    notify(
      gettext.t("%s；配色保持现状", err or gettext.t("应用失败")),
      vim.log.levels.INFO
    )
    return
  end
  if wanted == true or syntax_only then
    watch_background(opts, syntax_only)
  end
  return ok
end

--- :ZedExt colors [名字]。无参 → 浮窗列出全部已发现主题。
function M.command(name)
  if type(name) == "string" and name ~= "" then
    local ok, err = M.apply(name)
    if not ok then
      notify(err, vim.log.levels.WARN)
    end
    return ok
  end
  local themes = M.discover()
  if #themes == 0 then
    notify(
      gettext.t("没发现 Zed 主题（扫了 ~/.local/share/zed 与 ~/.config/zed）"),
      vim.log.levels.WARN
    )
    return
  end
  require("zedext.picker").select(themes, {
    prompt = gettext.t("Zed 主题"),
    format_item = function(theme)
      return ("%s（%s）"):format(theme.name, theme.appearance)
    end,
  }, function(theme)
    if not theme then
      return
    end
    local ok, err = M.apply(theme)
    if not ok then
      notify(err, vim.log.levels.WARN)
    end
  end)
end

return M
