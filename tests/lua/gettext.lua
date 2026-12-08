-- 界面语言（#87）：gettext 目录读取、语言解析、.po/.mo 一致性、键位 desc 与 :ZedExt lang 切换。
-- 跑法：nvim --headless -u NONE -l tests/lua/gettext.lua
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)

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

-- 汉字判定按码点：Lua 的 `find("[一-龥]")` 是字节区间，✅/❌ 这类 emoji 的字节也落在
-- 里面，只会假红。只认 U+4E00–U+9FFF（CJK 统一汉字）。
local function has_hanzi(text)
  if type(text) ~= "string" then
    return false
  end
  for _, cp in ipairs(vim.fn.str2list(text)) do
    if cp >= 0x4E00 and cp <= 0x9FFF then
      return true
    end
  end
  return false
end
check("汉字判定：中文算中文", has_hanzi("zedext: 跳到定义"))
check(
  "汉字判定：英文与 emoji 不算中文",
  not has_hanzi("zedext: go to definition ✅ ❌")
)

local gettext = require("zedext.gettext")

-- 语言判定只看 LANGUAGE / v:lang / LC_* / LANG，本机 locale 不能影响断言。
-- 键名写死一份：用 `{ LANGUAGE = vim.env.LANGUAGE, ... }` 存原值，没设过的变量
-- 在表里根本不存在（nil 值不入表），pairs 会跳过它，那个变量就既没被改也没被还原。
local ENV_KEYS = { "LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG" }
local function with_env(table_env, fn)
  local saved = {}
  for _, key in ipairs(ENV_KEYS) do
    saved[key] = vim.env[key]
    vim.env[key] = table_env[key]
  end
  local ok, err = pcall(fn)
  for _, key in ipairs(ENV_KEYS) do
    vim.env[key] = saved[key]
  end
  if not ok then
    error(err)
  end
end

-- ── 1. detect：纯函数，输入 locale 字符串 / env 表，输出 zh / en / nil（nil = 用 msgid）
local matrix = {
  { { LANGUAGE = "en_US:zh_CN" }, nil, "en" },
  { { LANGUAGE = "zh_CN" }, nil, "zh" },
  { { LANGUAGE = "en" }, nil, "en" },
  { { LC_ALL = "zh_TW.UTF-8" }, nil, "zh" },
  { { LC_MESSAGES = "zh-Hans" }, nil, "zh" },
  { { LANG = "en_US.UTF-8" }, nil, "en" },
  { { LANG = "C" }, nil, nil },
  { { LANG = "POSIX" }, nil, nil },
  { { LANG = "" }, nil, nil },
  { {}, "zh_CN.UTF-8", "zh" },
  { {}, "C", nil },
  { {}, "", nil },
  -- LANGUAGE 压过 v:lang 与 LC_*
  { { LANGUAGE = "en", LC_ALL = "zh_CN.UTF-8" }, "zh_CN.UTF-8", "en" },
  -- v:lang 压过 LC_* / LANG
  { { LANG = "en_US.UTF-8" }, "zh_CN.UTF-8", "zh" },
}
for _, case in ipairs(matrix) do
  local env, lang, want = case[1], case[2], case[3]
  local got = gettext.detect(env, lang)
  local name = ("detect(%s, %s) == %s"):format(
    vim.inspect(env):gsub("%s+", " "),
    tostring(lang),
    tostring(want)
  )
  check(name, got == want, ("实际 %s"):format(tostring(got)))
end

-- ── 2. 真 .mo：英文目录能读出翻译；未命中回退 msgid（也就是中文）
local mo = vim.fs.joinpath(root, "locale", "en", "LC_MESSAGES", "zedext.mo")
check(".mo 存在", vim.fn.filereadable(mo) == 1, mo)
local catalog = gettext.catalog("en")
local n_catalog = 0
for _ in pairs(catalog or {}) do
  n_catalog = n_catalog + 1
end
check("能读出 .mo 里的条目（>50 条）", n_catalog > 50, tostring(n_catalog))

with_env({ LANGUAGE = "en" }, function()
  gettext.setup("auto")
  check("LANGUAGE=en 时语言是 en", gettext.lang() == "en", gettext.lang())
  check(
    "LANGUAGE=en 时中文 msgid 取到英文译文",
    gettext.t("工作区干净，没有变更文件")
      == "the working tree is clean, no changed files",
    gettext.t("工作区干净，没有变更文件")
  )
  check(
    "英文译文里的占位符照常填",
    gettext.t("%s（缺 %s）", "clangd", "clangd") == "clangd (missing clangd)",
    gettext.t("%s（缺 %s）", "clangd", "clangd")
  )
end)

with_env({ LANGUAGE = "zh_CN" }, function()
  gettext.setup("auto")
  check("LANGUAGE=zh_CN 时语言是 zh", gettext.lang() == "zh", gettext.lang())
  check(
    "中文（msgid）原样输出",
    gettext.t("工作区干净，没有变更文件") == "工作区干净，没有变更文件",
    gettext.t("工作区干净，没有变更文件")
  )
end)

with_env({ LANGUAGE = "en" }, function()
  gettext.setup("auto")
  check(
    "未命中的 msgid 原样返回（不炸、不空）",
    gettext.t("没有这条文案") == "没有这条文案",
    gettext.t("没有这条文案")
  )
  check(
    "未命中时不吞格式参数",
    gettext.t("没有这条 %s", "x") == "没有这条 x",
    gettext.t("没有这条 %s", "x")
  )
end)

-- 非中英 locale：回退 msgid（中文），不装死也不给英文
with_env({ LANGUAGE = "fr_FR" }, function()
  gettext.setup("auto")
  check("法语 locale 回退 msgid（中文）", gettext.lang() == "zh", gettext.lang())
  check(
    "法语 locale 输出中文文案",
    gettext.t("工作区干净，没有变更文件") == "工作区干净，没有变更文件",
    gettext.t("工作区干净，没有变更文件")
  )
end)

-- ── 3. .po / .mo 一致 + 占位符逐条相等（防 stale 与手改漏占位符）
local po = vim.fs.joinpath(root, "locale", "en", "LC_MESSAGES", "zedext.po")
local tmp_mo = vim.fn.tempname() .. ".mo"
vim.fn.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", "scripts/po2mo.lua", po, tmp_mo })
local regenerated = io.open(tmp_mo, "rb")
local committed = io.open(mo, "rb")
local same = regenerated ~= nil
  and committed ~= nil
  and regenerated:read("*a") == committed:read("*a")
if regenerated then
  regenerated:close()
end
if committed then
  committed:close()
end
vim.fn.delete(tmp_mo)
check("提交的 .mo 与 .po 重新生成的逐字节一致", same)

local placeholder_mismatch = {}
for msgid, msgstr in pairs(catalog or {}) do
  local key = msgid:gsub("^.*\4", "")
  local want, got = {}, {}
  for token in key:gmatch("%%[%dsq]") do
    want[#want + 1] = token
  end
  for token in msgstr:gmatch("%%[%dsq]") do
    got[#got + 1] = token
  end
  if table.concat(want, ",") ~= table.concat(got, ",") then
    placeholder_mismatch[#placeholder_mismatch + 1] = key
  end
end
check(
  "每条译文的占位符集合与 msgid 相等",
  #placeholder_mismatch == 0,
  table.concat(placeholder_mismatch, " / ")
)

-- ── 4. config.lang 覆盖 env；:ZedExt lang 切回 auto
vim.cmd("runtime! plugin/zedext.lua")
check("plugin/ 注册了 :ZedExt", vim.fn.exists(":ZedExt") == 2)

local function desc_of(lhs)
  local info = vim.fn.maparg(lhs, "n", false, true)
  if type(info) ~= "table" then
    return nil
  end
  return info.desc
end

with_env({ LANGUAGE = "zh_CN" }, function()
  require("zedext").setup({
    bin = "/bin/true",
    colors = false,
    native = false,
    completion = false,
    git = false,
    cli = { auto_install = false },
    lang = "auto",
  })
  check("auto + LANGUAGE=zh_CN：语言是 zh", gettext.lang() == "zh", gettext.lang())
  check(
    "中文：<leader>zx 的 desc 是中文",
    desc_of("<leader>zx") == "zedext: 扩展列表（安装 / 启用 / 停用）",
    tostring(desc_of("<leader>zx"))
  )

  -- LSP buffer-local 键位：假 client 走 keymaps.attach（真 client 由 TUI 验）
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local function buf_desc(lhs)
    local info = {}
    vim.api.nvim_buf_call(buf, function()
      info = vim.fn.maparg(lhs, "n", false, true)
    end)
    return type(info) == "table" and info.desc or nil
  end
  require("zedext.keymaps").attach(
    buf,
    { name = "zedext-test", id = 4242, offset_encoding = "utf-16" }
  )
  check(
    "中文：buffer-local gd 的 desc 是中文",
    buf_desc("gd") == "zedext: 跳到定义",
    tostring(buf_desc("gd"))
  )

  -- :ZedExt lang en：全局键位当场换语言
  vim.cmd("ZedExt lang en")
  check(":ZedExt lang en 后语言是 en", gettext.lang() == "en", gettext.lang())
  check(
    "英文：<leader>zx 的 desc 换成英文",
    desc_of("<leader>zx") == "zedext: extension list (install / enable / disable)",
    tostring(desc_of("<leader>zx"))
  )
  check(
    "英文：<leader>zh 的 desc 换成英文",
    desc_of("<leader>zh") == "zedext: health check",
    tostring(desc_of("<leader>zh"))
  )
  -- 换语言后新建的 buffer-local 映射也是英文（attach 时现取）
  local buf2 = vim.api.nvim_create_buf(true, false)
  require("zedext.keymaps").attach(
    buf2,
    { name = "zedext-test", id = 4243, offset_encoding = "utf-16" }
  )
  local info2 = {}
  vim.api.nvim_buf_call(buf2, function()
    info2 = vim.fn.maparg("gd", "n", false, true)
  end)
  check(
    "英文：新 buffer 的 gd desc 是英文",
    info2.desc == "zedext: go to definition",
    tostring(info2.desc)
  )

  -- 切回中文
  vim.cmd("ZedExt lang zh")
  check(":ZedExt lang zh 后语言是 zh", gettext.lang() == "zh", gettext.lang())
  check(
    "切回中文：<leader>zx 的 desc 回到中文",
    desc_of("<leader>zx") == "zedext: 扩展列表（安装 / 启用 / 停用）",
    tostring(desc_of("<leader>zx"))
  )

  -- 配置里写死 en：压过 env
  require("zedext").setup({
    bin = "/bin/true",
    colors = false,
    native = false,
    completion = false,
    git = false,
    cli = { auto_install = false },
    lang = "en",
  })
  check("config.lang = en 压过 LANGUAGE=zh_CN", gettext.lang() == "en", gettext.lang())
  check(
    "config.lang = en 时 <leader>zx 的 desc 是英文",
    desc_of("<leader>zx") == "zedext: extension list (install / enable / disable)",
    tostring(desc_of("<leader>zx"))
  )

  -- :ZedExt lang auto：交回环境
  vim.cmd("ZedExt lang auto")
  check(":ZedExt lang auto 交回 env", gettext.lang() == "zh", gettext.lang())
end)

-- ── 5. 通知文案两种语言；:ZedExt lang 的查询与非法值
local function notify_text(fn)
  local seen = nil
  local saved = vim.notify
  vim.notify = function(msg)
    seen = msg
  end
  local ok, err = pcall(fn)
  vim.notify = saved
  if not ok then
    return "ERR: " .. tostring(err)
  end
  return seen
end

with_env({ LANGUAGE = "en" }, function()
  gettext.setup("auto")
  require("zedext").setup({
    bin = "/bin/true",
    colors = false,
    native = false,
    completion = false,
    git = false,
    cli = { auto_install = false },
    lang = "auto",
  })
  local text = notify_text(function()
    require("zedext.cli_install").command()
  end)
  check(
    "英文：:ZedExt cli 已装时提示英文",
    type(text) == "string" and text:find("already found the CLI", 1, true) ~= nil,
    tostring(text)
  )
  check("英文提示里没有中文", not has_hanzi(text), tostring(text))
end)

with_env({ LANGUAGE = "zh_CN" }, function()
  gettext.setup("auto")
  local current = notify_text(function()
    vim.cmd("ZedExt lang")
  end)
  check(
    "不带参数打印当前语言",
    type(current) == "string" and current:find("当前语言", 1, true) ~= nil,
    tostring(current)
  )
  local bad = notify_text(function()
    vim.cmd("ZedExt lang klingon")
  end)
  check(
    "非法语言值只 warn，不切换",
    type(bad) == "string" and bad:find("klingon", 1, true) ~= nil and gettext.mode() == "auto",
    tostring(bad)
  )
end)

-- ── 6. 接口名与键位不翻：子命令补全项保持 ASCII
check(
  ":ZedExt 的补全项含 lang",
  vim.tbl_contains(vim.fn.getcompletion("ZedExt ", "cmdline"), "lang")
)

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
