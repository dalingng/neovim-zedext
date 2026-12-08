-- .po -> .mo（纯 Lua，不引第三方库；msgfmt 不是到处都有，CI 也不装 gettext）。
--
-- 跑法：nvim --headless -u NONE -l scripts/po2mo.lua [<po> <mo>]
-- 缺省输入 locale/en/LC_MESSAGES/zedext.po，输出同目录 zedext.mo。
--
-- 只实现本项目用到的子集：msgctxt / msgid / msgstr 三种字段、字符串续行（`"..."` 单独一行）、
-- 常见转义（\\ \" \n \t \r）。复数形式（msgid_plural）不写就说明也不需要。
local SCRIPT = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fs.dirname(vim.fs.dirname(SCRIPT))
local PO = arg[1] or vim.fs.joinpath(ROOT, "locale", "en", "LC_MESSAGES", "zedext.po")
local MO = arg[2] or vim.fs.joinpath(ROOT, "locale", "en", "LC_MESSAGES", "zedext.mo")

local function die(msg)
  io.stderr:write(("po2mo: %s\n"):format(msg))
  os.exit(1)
end

local function unescape(text)
  local out = {}
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\\" then
      local n = text:sub(i + 1, i + 1)
      if n == "n" then
        out[#out + 1] = "\n"
      elseif n == "t" then
        out[#out + 1] = "\t"
      elseif n == "r" then
        out[#out + 1] = "\r"
      elseif n == '"' then
        out[#out + 1] = '"'
      elseif n == "\\" then
        out[#out + 1] = "\\"
      elseif n == "a" then
        out[#out + 1] = "\a"
      elseif n == "b" then
        out[#out + 1] = "\b"
      elseif n == "f" then
        out[#out + 1] = "\f"
      elseif n == "v" then
        out[#out + 1] = "\v"
      else
        die(("不认识的转义 \\%s"):format(n))
      end
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end

--- 一条 `msgid "..."` 行里的字符串字面量（去掉首尾引号并反转义）。
local function literal(line)
  local body = line:match('^%s*[%w_]+%s+"(.*)"%s*$')
  if body == nil then
    die(("这行看不懂：%s"):format(line))
  end
  return unescape(body)
end

local function read_po(path)
  local file = io.open(path, "r")
  if file == nil then
    die(("打不开 %s"):format(path))
  end
  local entries = {}
  local cur = { msgid = nil, msgstr = nil, msgctxt = nil }
  local field = nil -- 上一次出现的字段名，续行跟着它拼

  local function flush()
    if cur.msgid == nil then
      return
    end
    if cur.msgstr == nil then
      die(("msgid 没有 msgstr：%s"):format(cur.msgid))
    end
    local key = cur.msgid
    if cur.msgctxt ~= nil then
      -- gettext 的上下文键用 \x04 拼接，见 M.tc
      key = cur.msgctxt .. "\4" .. cur.msgid
    end
    entries[key] = cur.msgstr
    cur = { msgid = nil, msgstr = nil, msgctxt = nil }
    field = nil
  end

  for line in file:lines() do
    if line:match("^%s*$") then
      flush()
    elseif line:match("^%s*#") then
      -- 注释（`#` / `#.` / `#:` / `#,` 与文件头说明）不参与解析，也不起续行
      field = nil
    elseif line:match("^%s*msgctxt%s") then
      flush()
      cur.msgctxt = literal(line)
      field = "msgctxt"
    elseif line:match("^%s*msgid%s") then
      if cur.msgstr ~= nil then
        flush()
      end
      cur.msgid = literal(line)
      field = "msgid"
    elseif line:match("^%s*msgstr%s") then
      cur.msgstr = literal(line)
      field = "msgstr"
    elseif line:match('^%s*".*"%s*$') and field ~= nil then
      local more = unescape(line:match('^%s*"(.*)"%s*$'))
      if field == "msgid" then
        cur.msgid = cur.msgid .. more
      elseif field == "msgstr" then
        cur.msgstr = cur.msgstr .. more
      else
        cur.msgctxt = cur.msgctxt .. more
      end
    else
      die(("这行看不懂：%s"):format(line))
    end
  end
  flush()
  file:close()
  return entries
end

--- 32 位小端（LuaJIT 没有 string.pack，自己拼字节）。
local function u32(n)
  n = n % 4294967296
  return string.char(
    n % 256,
    math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256,
    math.floor(n / 16777216) % 256
  )
end

local function build_mo(entries)
  local keys = {}
  for key in pairs(entries) do
    keys[#keys + 1] = key
  end
  table.sort(keys)

  local n = #keys
  local header_size = 28
  local orig_table = header_size
  local trans_table = orig_table + n * 8
  local data_start = trans_table + n * 8

  -- .mo 的索引表每项是 (长度, 偏移)，别写反。
  local data = {}
  local offset = data_start
  local orig_offsets, trans_offsets = {}, {}
  for i, key in ipairs(keys) do
    local orig = key .. "\0"
    orig_offsets[i] = { #orig - 1, offset }
    data[#data + 1] = orig
    offset = offset + #orig
  end
  for i, key in ipairs(keys) do
    local trans = entries[key] .. "\0"
    trans_offsets[i] = { #trans - 1, offset }
    data[#data + 1] = trans
    offset = offset + #trans
  end

  local parts = {
    u32(0x950412de), -- 魔数（小端）
    u32(0), -- 版本
    u32(n),
    u32(orig_table),
    u32(trans_table),
    u32(0), -- hash 表大小：不建，gettext 允许为 0
    u32(data_start),
  }
  for _, o in ipairs(orig_offsets) do
    parts[#parts + 1] = u32(o[1]) .. u32(o[2])
  end
  for _, o in ipairs(trans_offsets) do
    parts[#parts + 1] = u32(o[1]) .. u32(o[2])
  end
  for _, chunk in ipairs(data) do
    parts[#parts + 1] = chunk
  end
  return table.concat(parts)
end

local entries = read_po(PO)
local bytes = build_mo(entries)
local out = assert(io.open(MO, "wb"), MO)
out:write(bytes)
out:close()

local count = 0
for _ in pairs(entries) do
  count = count + 1
end
io.stderr:write(("po2mo: %d 条 -> %s（%d 字节）\n"):format(count - 1, MO, #bytes))
