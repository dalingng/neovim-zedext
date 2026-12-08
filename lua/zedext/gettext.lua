--- 界面语言的 gettext 实现：源语言是中文（msgid 就是源码里的中文文案），英文在
--- `locale/en/LC_MESSAGES/zedext.mo` 里，未命中 / 非中英 locale 一律回退 msgid。
---
--- 为什么自己读 .mo：Neovim 不暴露 `bindtextdomain()`（0.11.6 / 0.12.4 实测都没有），
--- `.mo` 只认 `$VIMRUNTIME/lang/<lang>/LC_MESSAGES`（`mlang.txt`），而 runtime 里一个 `.mo`
--- 都没有——插件的域注册不进去。.po / .mo 是标准格式，翻译仍可用 Poedit / msgfmt 维护，
--- 这里只把读取层自己写掉（不引第三方库）。
---
--- 插件根按本文件位置算，**不能 require("zedext.config")**：config 要用 gettext，会成环。
local M = {}

--- `config.lang` 只认这三个值；其它值按 auto 处理。
M.valid = { auto = true, zh = true, en = true }

--- 当前 `config.lang` 的值（"auto" | "zh" | "en"），与解析结果区分开。
local current = "auto"

--- 语言 → gettext 目录（`LANGUAGE` 是多语言回退链，这里只用单值）。
local CATALOG_LANG = { zh = "zh", en = "en" }

local function plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  local dir = vim.fs.dirname(source) -- <root>/lua/zedext
  return vim.fs.dirname(vim.fs.dirname(dir))
end

--- `.mo` 路径：`<插件根>/locale/<lang>/LC_MESSAGES/zedext.mo`。
function M.catalog_path(lang)
  return vim.fs.joinpath(plugin_root(), "locale", lang, "LC_MESSAGES", "zedext.mo")
end

--- 32 位无符号读；big_endian 时按大端拼（msgfmt 用它自己的字节序，两种都认）。
local function read_u32(bytes, pos, big_endian)
  local b1, b2, b3, b4 = bytes:byte(pos, pos + 3)
  if b4 == nil then
    return nil
  end
  if big_endian then
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  end
  return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

--- 读一个 .mo，返回 `{ [msgid] = msgstr }`（带上下文的键是 `ctx\4msgid`）；读不到返回 nil。
function M.read_mo(path)
  local file = io.open(path, "rb")
  if file == nil then
    return nil
  end
  local bytes = file:read("*a")
  file:close()
  if type(bytes) ~= "string" or #bytes < 28 then
    return nil
  end
  local magic = read_u32(bytes, 1, false)
  local big_endian
  if magic == 0x950412de then
    big_endian = false
  elseif magic == 0xde120495 then
    big_endian = true
  else
    return nil
  end
  local count = read_u32(bytes, 9, big_endian)
  local orig_table = read_u32(bytes, 13, big_endian)
  local trans_table = read_u32(bytes, 17, big_endian)
  if count == nil or orig_table == nil or trans_table == nil then
    return nil
  end
  local catalog = {}
  for i = 0, count - 1 do
    local orig = orig_table + i * 8 + 1
    local trans = trans_table + i * 8 + 1
    local olen, ooff = read_u32(bytes, orig, big_endian), read_u32(bytes, orig + 4, big_endian)
    local tlen, toff = read_u32(bytes, trans, big_endian), read_u32(bytes, trans + 4, big_endian)
    if olen == nil or ooff == nil or tlen == nil or toff == nil then
      return nil
    end
    if ooff + olen <= #bytes and toff + tlen <= #bytes then
      local msgid = bytes:sub(ooff + 1, ooff + olen)
      local msgstr = bytes:sub(toff + 1, toff + tlen)
      if msgid ~= "" then
        catalog[msgid] = msgstr
      end
    end
  end
  return catalog
end

--- lang → catalog（读一次缓存；读不到缓存成 false，别每次翻 IO）。
local cache = {}
function M.catalog(lang)
  local name = CATALOG_LANG[lang]
  if name == nil then
    return nil
  end
  local hit = cache[name]
  if hit == nil then
    hit = M.read_mo(M.catalog_path(name)) or false
    cache[name] = hit
  end
  if hit == false then
    return nil
  end
  return hit
end

--- 清缓存（测试重新生成 .mo 之后用）。
function M.reload()
  cache = {}
end

--- locale 字符串 → 语言名："zh" / "en" / nil（nil = 用 msgid，也就是中文）。
--- 去掉 `.codeset` 与 `@modifier`；`C` / `POSIX` / 空 / 其它语言都是 nil。
local function language_of(value)
  if type(value) ~= "string" then
    return nil
  end
  local name = value:match("^([^@.]*)"):lower()
  if name == "" or name == "c" or name == "posix" then
    return nil
  end
  if name:match("^zh") then
    return "zh"
  end
  if name:match("^en") then
    return "en"
  end
  return nil
end

--- 纯函数：按 libintl 的顺序判语言。
--- `$LANGUAGE`（冒号列表，取第一个认得的）→ `lang`（`vim.v.lang`）→ `$LC_ALL` → `$LC_MESSAGES` → `$LANG`。
--- 返回 "zh" / "en" / nil（nil 表示没有可用的翻译目录，回退 msgid）。
function M.detect(env, lang)
  env = type(env) == "table" and env or {}
  local list = env.LANGUAGE
  if type(list) == "string" and list ~= "" then
    for item in list:gmatch("[^:]+") do
      local found = language_of(item)
      if found ~= nil then
        return found
      end
    end
  end
  -- 先滤掉 nil 再遍历：{ lang, env.LC_ALL, ... } 这种字面量表里前几项可能是 nil，
  -- `#` 与 ipairs 都会在空洞处停住，只写了 LC_MESSAGES 的环境就整条链看不到。
  local chain = {}
  for _, value in ipairs({
    lang or false,
    env.LC_ALL or false,
    env.LC_MESSAGES or false,
    env.LANG or false,
  }) do
    if value then
      chain[#chain + 1] = value
    end
  end
  for _, value in ipairs(chain) do
    local found = language_of(value)
    if found ~= nil then
      return found
    end
  end
  return nil
end

--- 当前生效语言："zh"（中文 = msgid）/ "en"。
function M.lang()
  if current ~= "auto" then
    return current
  end
  local detected = M.detect({
    LANGUAGE = vim.env.LANGUAGE,
    LC_ALL = vim.env.LC_ALL,
    LC_MESSAGES = vim.env.LC_MESSAGES,
    LANG = vim.env.LANG,
  }, vim.v.lang)
  -- 没有可用目录（含 C / POSIX / 法语这类）就回退 msgid，而 msgid 是中文
  return detected or "zh"
end

--- 当前配置值（"auto" | "zh" | "en"）。
function M.mode()
  return current
end

--- 运行时切语言：非法值返回 nil（调用方负责提示），成功返回生效值。
function M.set_lang(lang)
  if not M.valid[lang] then
    return nil
  end
  current = lang
  return lang
end

--- setup() 里调用：校验 config.lang，非法值按 auto 并 WARN。
function M.setup(lang)
  if lang == nil then
    lang = "auto"
  end
  if not M.valid[lang] then
    vim.notify(
      "zedext: " .. M.t("不认识的语言 %q（auto | zh | en）", tostring(lang)),
      vim.log.levels.WARN
    )
    lang = "auto"
  end
  current = lang
  return current
end

--- 当前语言的目录；不是 en 就没有（中文 = msgid）。
local function active_catalog()
  if M.lang() ~= "en" then
    return nil
  end
  return M.catalog("en")
end

--- 带上下文取文案（`.po` 里的 msgctxt）：同一个 msgid 在不同上下文可以有不同的译文。
function M.tc(context, msgid, ...)
  local text = msgid
  local catalog = active_catalog()
  if catalog ~= nil then
    local key = context ~= nil and (context .. "\4" .. msgid) or msgid
    text = catalog[key] or msgid
  end
  if select("#", ...) > 0 then
    local ok, formatted = pcall(string.format, text, ...)
    if ok then
      return formatted
    end
  end
  return text
end

--- 取文案：`M.t(msgid, ...)`，带 string.format 参数；未命中回退 msgid（中文）。
function M.t(msgid, ...)
  return M.tc(nil, msgid, ...)
end

--- `:ZedExt lang [auto|zh|en]`：不带参数打印当前语言；切换后重建键位并提示。
function M.command(arg)
  local value = vim.trim(arg or "")
  if value == "" then
    vim.notify(
      "zedext: " .. M.t("当前语言：%s（auto → %s）", M.mode(), M.lang()),
      vim.log.levels.INFO
    )
    return
  end
  local switched = M.set_lang(value)
  if switched == nil then
    vim.notify(
      "zedext: " .. M.t("不认识的语言 %q（auto | zh | en）", value),
      vim.log.levels.WARN
    )
    return
  end
  require("zedext").rebuild_keymaps()
  vim.notify(
    "zedext: " .. M.t("语言已切到 %s，键位已重建", switched),
    vim.log.levels.INFO
  )
end

return M
