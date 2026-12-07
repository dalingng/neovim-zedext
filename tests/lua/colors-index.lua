-- 主题索引缓存：`discover()` 只 stat 主题文件，命中时不再解析任何文件（#73）。
-- 跑法：nvim --headless -u NONE -l tests/lua/colors-index.lua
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

-- 夹具：临时 XDG 三件套 + 两个扩展各带主题文件，settings.json 指到 Index A。
local scratch = vim.fs.joinpath(root, ".agent", "tmp", "colors-index-xdg")
vim.fn.delete(scratch, "rf")
local data_home = vim.fs.joinpath(scratch, "data")
local config_home = vim.fs.joinpath(scratch, "config")
local cache_home = vim.fs.joinpath(scratch, "cache")
vim.env.XDG_DATA_HOME = data_home
vim.env.XDG_CONFIG_HOME = config_home
vim.env.XDG_CACHE_HOME = cache_home

local zed_data = vim.fs.joinpath(data_home, "zed")
local zed_config = vim.fs.joinpath(config_home, "zed")

local function write_json(path, value)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ vim.json.encode(value) }, path)
end

--- 只带 syntax.keyword / comment 的最小主题，够验高亮与索引。
local function theme(name, appearance, keyword)
  return {
    name = name,
    appearance = appearance,
    style = {
      ["editor.foreground"] = "#c8d3f5",
      ["editor.background"] = "#222436",
      syntax = {
        comment = { color = "#636da6", font_style = "italic" },
        keyword = { color = keyword },
      },
    },
  }
end

local a_path = vim.fs.joinpath(zed_data, "extensions", "installed", "ext-a", "themes", "a.json")
local b_path = vim.fs.joinpath(zed_data, "extensions", "installed", "ext-b", "themes", "b.json")
write_json(a_path, { themes = { theme("Index A", "dark", "#c099ff") } })
write_json(b_path, {
  themes = { theme("Index B", "light", "#8f4bd0"), theme("Index C", "dark", "#ff966c") },
})
write_json(vim.fs.joinpath(zed_config, "settings.json"), { theme = "Index A" })

-- 主题文件都「早就存在」：mtime 拨到 100 秒前。缓存对「mtime 与写缓存同一秒」的文件
-- 宁可重解一次（见 colors.index_fresh），这里要的是真正的命中。
local past = os.time() - 100
for _, path in ipairs({ a_path, b_path }) do
  vim.uv.fs_utime(path, past, past)
end

local colors = require("zedext.colors")
local index_path = vim.fs.joinpath(vim.fn.stdpath("cache"), "zedext", "themes-index.json")
local cache_dir = vim.fs.dirname(index_path)

local function hl(group)
  return vim.api.nvim_get_hl(0, { name = group })
end

-- ➓ JSONC 回归：纯 JSON 现在直通，带注释 / 尾逗号的文件仍要剥对，两种写法必须解出同一份。
local plain = '{"a":{"b":[1,2]},"c":"x//y","d":"/*z*/","e":"quote \\" here"}'
local jsonc = table.concat({
  "{",
  "  // 行注释",
  '  "a": { "b": [1, 2], }, /* 块注释 */',
  '  "c": "x//y",',
  '  "d": "/*z*/",',
  '  "e": "quote \\" here",',
  "}",
}, "\n")
local plain_doc, plain_err = colors.decode_jsonc(plain)
local jsonc_doc, jsonc_err = colors.decode_jsonc(jsonc)
check("纯 JSON 直通解析", plain_doc ~= nil, tostring(plain_err))
check("带注释 / 尾逗号的文件仍解析正确", jsonc_doc ~= nil, tostring(jsonc_err))
check("两种写法解出同一份内容", vim.deep_equal(plain_doc, jsonc_doc))
check(
  "字符串里的 // 与 /* 没被误当注释",
  jsonc_doc ~= nil and jsonc_doc.c == "x//y" and jsonc_doc.d == "/*z*/"
)
local bad_doc, bad_err = colors.decode_jsonc("{ nope")
check(
  "坏 JSON 仍返回 nil + 原因",
  bad_doc == nil and type(bad_err) == "string",
  tostring(bad_err)
)

local function read_index_doc()
  if vim.fn.filereadable(index_path) ~= 1 then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, table.concat(vim.fn.readfile(index_path), "\n"))
  return ok and doc or nil
end

local function names(list)
  local out = {}
  for _, item in ipairs(list) do
    out[#out + 1] = item.name
  end
  return table.concat(out, ",")
end

--- 捕获 notify：缓存读不出 / 写不进都不该吵到用户。
local notes = {}
local real_notify = vim.notify
local function capture_notify(msg, level)
  notes[#notes + 1] = { msg = msg, level = level or vim.log.levels.INFO }
end

check(
  "夹具落在临时 XDG 缓存里（不碰真实缓存）",
  vim.startswith(index_path, scratch),
  index_path
)
check("缓存文件初始不存在", vim.fn.filereadable(index_path) == 0)

-- ① 首次发现：建缓存，条目只留 name/appearance/index。
local started = vim.uv.hrtime()
local first = colors.discover()
print(("  首次 discover（含建缓存）: %.2f ms"):format((vim.uv.hrtime() - started) / 1e6))
check("第一次 discover 扫到 3 个主题", #first == 3, names(first))
check("第一次 discover 建了缓存文件", vim.fn.filereadable(index_path) == 1)
local doc = read_index_doc()
check("缓存是合法 JSON 且带 schema 版本号 v = 1", type(doc) == "table" and doc.v == 1)
check(
  "缓存按文件路径索引两个主题文件",
  type(doc) == "table" and type(doc.files) == "table" and vim.tbl_count(doc.files) == 2
)
local a_entry = type(doc) == "table" and type(doc.files) == "table" and doc.files[a_path] or nil
check(
  "缓存条目记了 mtime 与大小",
  type(a_entry) == "table" and a_entry.sec == past and a_entry.size == vim.uv.fs_stat(a_path).size,
  type(a_entry) == "table" and ("sec=%s size=%s"):format(a_entry.sec, a_entry.size) or "缺条目"
)
check(
  "缓存条目只存索引字段，不存整份主题",
  type(a_entry) == "table"
    and type(a_entry.themes) == "table"
    and #a_entry.themes == 1
    and a_entry.themes[1].name == "Index A"
    and a_entry.themes[1].appearance == "dark"
    and a_entry.themes[1].index == 1
    and a_entry.themes[1].style == nil
)

-- ② 命中：第二次一个主题文件都不读，结果与第一次逐项一致。
local reads = {}
local real_readfile = vim.fn.readfile
vim.fn.readfile = function(path, ...)
  reads[#reads + 1] = tostring(path)
  return real_readfile(path, ...)
end
local second = colors.discover()
vim.fn.readfile = nil
local theme_reads = {}
for _, path in ipairs(reads) do
  if path ~= index_path then
    theme_reads[#theme_reads + 1] = path
  end
end
check(
  "第二次 discover 不解析任何主题文件（readfile 0 次）",
  #theme_reads == 0,
  table.concat(theme_reads, ",")
)
check(
  "第二次只碰 1 次 1 KB 的缓存文件",
  #reads == 1 and reads[1] == index_path,
  table.concat(reads, ",")
)
check("两次 discover 结果 vim.deep_equal", vim.deep_equal(first, second))

-- ③ 改主题正文（Keyword 颜色）：索引缓存不许连带缓存主题内容，apply 必须读新值。
write_json(a_path, { themes = { theme("Index A", "dark", "#ff0000ff") } })
local after_color = colors.discover()
check(
  "改了主题文件后 discover 仍列出 Index A",
  names(after_color):find("Index A", 1, true) ~= nil
)
local ok_apply, err_apply = colors.apply("Index A")
check(
  "改颜色后 apply 拿到新值",
  ok_apply == true and hl("Keyword").fg == tonumber("ff0000", 16),
  ("ok=%s fg=%s err=%s"):format(tostring(ok_apply), tostring(hl("Keyword").fg), tostring(err_apply))
)

-- ④ 索引字段变了（外观 dark ← light，大小同时变）：缓存条目必须失效。
write_json(b_path, {
  themes = { theme("Index B", "dark", "#8f4bd0"), theme("Index C", "dark", "#ff966c") },
})
local reloaded = colors.discover()
local b_appearance
for _, item in ipairs(reloaded) do
  if item.name == "Index B" then
    b_appearance = item.appearance
  end
end
check("改了 appearance 后 discover 给新值", b_appearance == "dark", tostring(b_appearance))

-- ④b 换一个 zed_data（colors = { zed_data = ... } 那种覆盖）：同名主题不互相顶掉，
-- 且旧目录的条目按「只留本次扫到的」被清掉。
local other_zed = vim.fs.joinpath(scratch, "data2", "zed")
local other_a = vim.fs.joinpath(other_zed, "extensions", "installed", "ext-a", "themes", "a.json")
write_json(other_a, { themes = { theme("Index A", "light", "#00ff00") } })
vim.uv.fs_utime(other_a, past, past)
local other = colors.discover({ zed_data = other_zed, config_dir = zed_config })
check(
  "换个 zed_data 读到的是那个目录的 Index A",
  #other == 1 and other[1].appearance == "light",
  ("%s/%s"):format(names(other), tostring(other[1] and other[1].appearance))
)
local other_doc = read_index_doc()
check(
  "缓存条目按绝对路径分开，换目录后只留新目录的条目",
  type(other_doc) == "table"
    and vim.tbl_count(other_doc.files or {}) == 1
    and other_doc.files[other_a] ~= nil
)
local back = colors.discover()
check(
  "换回默认目录仍拿到默认目录的 Index A",
  #back == 3 and back[1].name == "Index A" and back[1].appearance == "dark",
  names(back)
)

-- ⑤ 等长改动（大小不变、可能同一秒）：靠 mtime 与写缓存时刻的比较兜底。
local b_text = table.concat(real_readfile(b_path), "\n")
vim.fn.writefile({ (b_text:gsub('"Index C"', '"Index D"')) }, b_path)
check("等长改动前后文件大小没变", vim.uv.fs_stat(b_path).size == #b_text + 1)
local same_size = colors.discover()
check(
  "等长改名也会被发现",
  names(same_size):find("Index D", 1, true) ~= nil,
  names(same_size)
)

-- ⑥ 新增主题文件：glob 就能发现（缓存只管解析，不缓存目录内容）。
local c_path = vim.fs.joinpath(zed_data, "extensions", "installed", "ext-c", "themes", "c.json")
write_json(c_path, { themes = { theme("Index E", "dark", "#82aaff") } })
vim.uv.fs_utime(c_path, past, past)
local grown = colors.discover()
check("新增主题文件被扫到", #grown == 4, names(grown))
local grown_doc = read_index_doc()
check(
  "新文件进了索引、旧条目仍复用",
  type(grown_doc) == "table"
    and type(grown_doc.files) == "table"
    and grown_doc.files[c_path] ~= nil
    and grown_doc.files[a_path] ~= nil
)

-- ⑦ 缓存文件内容是垃圾：静默重扫，不抛错、不吵。
vim.fn.writefile({ "{ oops" }, index_path)
notes = {}
vim.notify = capture_notify
local ok_garbage, garbage = pcall(colors.discover)
vim.notify = real_notify
check("缓存文件是垃圾时 discover 不抛错", ok_garbage == true, tostring(garbage))
check(
  "垃圾缓存下仍能扫出全部主题",
  ok_garbage == true and #garbage == 4,
  ok_garbage and names(garbage) or ""
)
check("垃圾缓存不 notify", #notes == 0, vim.inspect(notes))
local rewritten = read_index_doc()
check(
  "垃圾缓存被重写成合法 JSON",
  type(rewritten) == "table" and rewritten.v == 1 and vim.tbl_count(rewritten.files or {}) == 3
)

-- ⑧ 缓存目录只读（写不进）：照常出结果，不 notify。
vim.fn.delete(index_path)
vim.uv.fs_chmod(cache_dir, 365) -- 0o555
notes = {}
vim.notify = capture_notify
local ok_ro, ro = pcall(colors.discover)
vim.notify = real_notify
check("缓存目录只读时 discover 不抛错", ok_ro == true, tostring(ro))
check("只读目录下仍能扫出全部主题", ok_ro == true and #ro == 4)
check("只读目录写不进缓存也不 notify", #notes == 0, vim.inspect(notes))
check("只读目录下确实没写成缓存", vim.fn.filereadable(index_path) == 0)
vim.uv.fs_chmod(cache_dir, 493) -- 0o755

-- ⑨ 缓存目录建不出来（父目录只读）：mkdir / 写文件都失败，同样静默。
vim.fn.delete(cache_dir, "rf")
vim.uv.fs_chmod(vim.fn.stdpath("cache"), 365) -- 0o555
notes = {}
vim.notify = capture_notify
local ok_nodir, nodir = pcall(colors.discover)
vim.notify = real_notify
vim.uv.fs_chmod(vim.fn.stdpath("cache"), 493)
check("建不出缓存目录时 discover 不抛错", ok_nodir == true, tostring(nodir))
check("建不出缓存目录时仍能扫出全部主题", ok_nodir == true and #nodir == 4)
check("建不出缓存目录时不 notify", #notes == 0, vim.inspect(notes))

-- ⑩ 走 setup 的默认档：缓存已删（上一次写失败），仍要静默、配色照常上。
notes = {}
vim.notify = capture_notify
local ok_setup, err_setup = pcall(require("zedext").setup, {
  bin = "/bin/true",
  native = false,
  colors = "syntax",
})
vim.notify = real_notify
check(
  "缓存不在时 setup({ colors = 'syntax' }) 不抛错",
  ok_setup == true,
  tostring(err_setup)
)
check(
  "setup 后 Keyword 是主题色",
  hl("Keyword").fg == tonumber("ff0000", 16),
  tostring(hl("Keyword").fg)
)
check("setup 全程不 notify", #notes == 0, vim.inspect(notes))
check("setup 之后缓存又建回来了", vim.fn.filereadable(index_path) == 1)

-- ⑪ colors = false 保持一次都不扫。
local discover_calls = 0
local real_discover = colors.discover
colors.discover = function(...)
  discover_calls = discover_calls + 1
  return real_discover(...)
end
pcall(require("zedext").setup, { bin = "/bin/true", native = false, colors = false })
colors.discover = real_discover
check("colors = false 一次 discover 都不调", discover_calls == 0, tostring(discover_calls))

-- ⑫ :ZedExt colors 的交互列表走同一个 discover，主题不漏。
local picker = require("zedext.picker")
local picked
local real_select = picker.select
picker.select = function(items, _opts, _on_choice)
  picked = items
end
notes = {}
vim.notify = capture_notify
colors.command()
vim.notify = real_notify
picker.select = real_select
check(
  ":ZedExt colors 列出全部 4 个主题",
  type(picked) == "table" and #picked == 4,
  type(picked) == "table" and names(picked) or "没弹列表"
)
check(":ZedExt colors 不 notify", #notes == 0, vim.inspect(notes))

if #failures > 0 then
  print(("\n%d 条失败："):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  vim.cmd("cq")
end
print(("\n全部通过（%s）"):format(names(grown)))
