-- 扩展 snippet：加载（stem → filetype）/ 缓存（按键路径不 spawn CLI）/ <Tab> 展开 /
-- :ZedExt snippets 列表。CLI 用打桩：CI 的 lua job 没有 zedext 二进制。
-- 跑法：nvim --headless -u NONE -l tests/lua/snippets.lua
local root = vim.fn.getcwd()
vim.opt.runtimepath:append(root)
-- 断言按中文文案写：钉住语言，别让 CI 的 LANG（常常是 C / 没设）把界面变成英文。
-- 两种语言的覆盖在 tests/lua/gettext.lua，这里只验内容。
vim.env.LANGUAGE = "zh_CN"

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

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end

local function encode(value)
  return vim.split(vim.json.encode(value), "\n", { plain = true })
end

-- 夹具：两个扩展的 snippet 文件（Zed 语言名当文件名）+ 一个坏 JSON。
local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, "p")
local vue_json = vim.fs.joinpath(scratch, "vue-snippets", "snippets", "vue.js.json")
write_file(
  vue_json,
  encode({
    -- 同 prefix 两条：按 name 排序后取第一条（A SFC）。
    ["A SFC"] = {
      prefix = "vbase",
      body = { "<template>", "  $0", "</template>" },
      description = "SFC 骨架",
    },
    ["B SFC"] = { prefix = "vbase", body = { "B" }, description = "第二条" },
    ["Ref"] = { prefix = "vref", body = { "ref!" } },
    ["String Body"] = { prefix = "vstr", body = "single line" },
    -- 坏条目：prefix 不是字符串、body 不是表/字符串 → 跳过。
    ["Broken"] = { prefix = 42, body = { "x" } },
  })
)
local go_json = vim.fs.joinpath(scratch, "go-snippets", "snippets", "go.json")
write_file(
  go_json,
  encode({
    ["Go Test"] = {
      prefix = "gtest",
      body = { "func Test(t *testing.T) {" },
      description = "测试",
    },
  })
)
local ts_json = vim.fs.joinpath(scratch, "typescript-snippets", "snippets", "typescript.json")
write_file(
  ts_json,
  encode({ ["TS Import"] = { prefix = "tsimp", body = { "import $0" }, description = "导入" } })
)
local bad_json = vim.fs.joinpath(scratch, "broken-snippets", "snippets", "vue.js.json")
write_file(bad_json, { "{ this is not json" })

local zedext = require("zedext")
local snippets = require("zedext.snippets")
local picker = require("zedext.picker")

local list_calls = 0
local fixtures = {
  { id = "vue-snippets", snippets = { vue_json, bad_json } },
  { id = "go-snippets", snippets = { go_json } },
  { id = "typescript-snippets", snippets = { ts_json } },
}
zedext.list_extensions = function()
  list_calls = list_calls + 1
  return fixtures
end

local function by_prefix(entries, prefix, occurrence)
  local seen = 0
  for _, item in ipairs(entries) do
    if item.prefix == prefix then
      seen = seen + 1
      if seen == (occurrence or 1) then
        return item
      end
    end
  end
  return nil
end

--- 新开一个 buffer 并设好 filetype 与内容（`enew` 会复用空 buffer，带上上一轮的映射）。
local function buffer(filetype, lines)
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(bufnr)
  vim.bo[bufnr].filetype = filetype
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_win_set_cursor(0, { 1, #lines[1] })
end

local function current_lines()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

-- ① stem → filetype 映射 + body 拼接 + 坏 JSON / 坏条目跳过
list_calls = 0
snippets.clear()
local vue = snippets.for_filetype("vue")
check(
  "vue 只拿到 vue.js.json 里的条目（坏 JSON 与别的语言都跳过）",
  #vue == 4,
  vim.inspect(vue)
)
check(
  "条目按 name 排序（同 prefix 取第一条要稳定）",
  vue[1].name == "A SFC",
  vim.inspect(vue)
)
local vbase = by_prefix(vue, "vbase")
check(
  "prefix / description 来自 JSON 字段",
  vbase.prefix == "vbase" and vbase.description == "SFC 骨架"
)
check("body 数组按换行拼接", vbase.body == "<template>\n  $0\n</template>", vbase.body)
check("path 是 snippet 文件绝对路径", vbase.path == vue_json, vbase.path)
local vstr = by_prefix(vue, "vstr")
check(
  "body 是字符串时原样保留",
  vstr ~= nil and vstr.body == "single line",
  vstr and vstr.body
)
check("坏条目（prefix 不是字符串）被跳过", by_prefix(vue, "42") == nil)

-- ② 只按 stem 命中对应语言；别的 filetype 拿不到 vue 的
local go = snippets.for_filetype("go")
check("go 只拿到 go.json 的条目", #go == 1 and go[1].prefix == "gtest", vim.inspect(go))
local tsx = snippets.for_filetype("typescriptreact")
check(
  "typescript.json 的条目同时给 typescriptreact（别名表）",
  #tsx == 1 and tsx[1].prefix == "tsimp",
  vim.inspect(tsx)
)

-- ③ 缓存：同一 filetype 第二次不 spawn CLI
local before = list_calls
snippets.for_filetype("vue")
snippets.for_filetype("vue")
check(
  "同一 filetype 命中缓存，不再调 list_extensions",
  list_calls == before,
  tostring(list_calls)
)

-- ④ expand_at_cursor：精确匹配才展开，真改 buffer
buffer("vue", { "vbase" })
local expanded = snippets.expand_at_cursor()
check("精确匹配 prefix 时返回 true", expanded == true)
check(
  "buffer 文本真的被 snippet 展开（同 prefix 取 A SFC）",
  vim.deep_equal(current_lines(), { "<template>", "  ", "</template>" }),
  vim.inspect(current_lines())
)

buffer("vue", { "vbas" })
check("前缀不精确相等时不展开", snippets.expand_at_cursor() == false)
check("不展开时 buffer 一个字节都不动", vim.deep_equal(current_lines(), { "vbas" }))

buffer("vue", { "xx vbase" })
check(
  "光标前有多个词时只看紧邻的那个（仍能识别 vbase）",
  snippets.expand_at_cursor() == true
)

-- ④b 多行 buffer：前缀在第 3 行，前两行必须逐字节不变（行号写死会炸或毁前文）。
buffer("vue", { "line one", "line two", "line three vbase" })
vim.api.nvim_win_set_cursor(0, { 3, #"line three vbase" })
local multi_ok, multi_ret = pcall(snippets.expand_at_cursor)
check(
  "多行 buffer 里前缀在第 3 行也能展开",
  multi_ok and multi_ret == true,
  tostring(multi_ret)
)
local multi = current_lines()
check(
  "前两行逐字节不变",
  multi[1] == "line one" and multi[2] == "line two",
  vim.inspect(multi)
)
check(
  "片段落在第 3 行、前缀被删",
  multi[3] == "line three <template>",
  vim.inspect(multi)
)
check(
  "片段后续行跟着上",
  multi[4] == "  " and multi[5] == "</template>",
  vim.inspect(multi)
)

-- ④c 第 1 行比前缀起点还短：旧实现会 E5113（start_col 越界）。
buffer("vue", { "x", "line two vbase" })
vim.api.nvim_win_set_cursor(0, { 2, #"line two vbase" })
local short_ok, short_ret = pcall(snippets.expand_at_cursor)
check(
  "第一行很短时也不炸（E5113 回归）",
  short_ok and short_ret == true,
  tostring(short_ret)
)
local short = current_lines()
check("第一行原样不动", short[1] == "x", vim.inspect(short))
check("第 2 行展开", short[2] == "line two <template>", vim.inspect(short))

-- ⑤ setup：只在有可用 snippet 的 buffer 建 <Tab> 映射
local keys = { expand = "<Tab>" }
-- Neovim 0.12 给 insert 模式挂了一个全局 <Tab>（vim.snippet.jump），所以只看 buffer-local。
local function buffer_map(lhs)
  for _, item in ipairs(vim.api.nvim_buf_get_keymap(0, "i")) do
    if item.lhs == lhs then
      return item
    end
  end
  return nil
end

snippets.setup({ enabled = true, keys = keys })
buffer("vue", { "" })
local map = buffer_map(keys.expand) or {}
check(
  "有可用 snippet 的 buffer 建了 <Tab> 映射",
  type(map) == "table" and next(map) ~= nil,
  vim.inspect(map)
)
check(
  "映射不是 expr（textlock 里不能改文本，改前缀会 E565）",
  map.expr ~= 1,
  vim.inspect(map)
)
check("映射带 zedext 的 desc", (map.desc or ""):find("snippet") ~= nil, map.desc)

local function callback_for(lhs)
  local m = buffer_map(lhs)
  return m and m.callback or nil
end

buffer("vue", { "vbase" })
local cb = callback_for(keys.expand)
check("映射回调存在", type(cb) == "function")
cb()
check(
  "精确匹配时映射回调把词换成片段",
  vim.deep_equal(current_lines(), { "<template>", "  ", "</template>" }),
  vim.inspect(current_lines())
)

buffer("vue", { "vbas" })
local cb2 = callback_for(keys.expand)
cb2()
check(
  "非精确匹配时按键照旧（buffer 一个字节都不动）",
  vim.deep_equal(current_lines(), { "vbas" })
)

-- 补全菜单开着（pumvisible 非 0）时不抢 Tab。
local orig_pum = vim.fn.pumvisible
vim.fn.pumvisible = function()
  return 1
end
buffer("vue", { "vbase" })
callback_for(keys.expand)()
check(
  "补全菜单开着时 Tab 不展开",
  vim.deep_equal(current_lines(), { "vbase" }),
  vim.inspect(current_lines())
)
vim.fn.pumvisible = orig_pum

buffer("python", { "" })
local py_map = buffer_map(keys.expand)
check("没有可用 snippet 的 buffer 不建 <Tab> 映射", py_map == nil, vim.inspect(py_map))

-- ⑥ FileType / 按键路径上没有 CLI 调用（缓存生效）
list_calls = 0
buffer("vue", { "" })
check("FileType 建映射时不再 spawn CLI", list_calls == 0, tostring(list_calls))

-- ⑦ :ZedExt snippets：列表 + 选中展开；空列表给中文提示
local notified = {}
local orig_notify = vim.notify
vim.notify = function(message, level)
  notified[#notified + 1] = { msg = message, level = level }
end
local orig_select = picker.select
local captured = nil
picker.select = function(items, opts, on_choice)
  captured = { items = items, opts = opts, on_choice = on_choice }
end

buffer("vue", { "" })
snippets.pick()
check(
  ":ZedExt snippets 把当前 filetype 的条目交给 picker",
  captured ~= nil and #captured.items == 4,
  vim.inspect(captured and captured.items)
)
check(
  "format_item 是 `prefix  name — description`",
  captured.opts.format_item(captured.items[1]) == "vbase  A SFC — SFC 骨架",
  captured.opts.format_item(captured.items[1])
)
check(
  "format_item 没有 description 时不留尾巴",
  captured.opts.format_item(captured.items[2]) == "vbase  B SFC — 第二条",
  captured.opts.format_item(captured.items[2])
)
captured.on_choice(captured.items[3])
check("选中即展开", vim.deep_equal(current_lines(), { "ref!" }), vim.inspect(current_lines()))

buffer("python", { "" })
captured = nil
notified = {}
snippets.pick()
check("没有可用 snippet 时 picker 不被调用", captured == nil)
check(
  "给出中文提示",
  #notified == 1 and notified[1].msg:find("snippet") ~= nil,
  vim.inspect(notified)
)
check(
  "提示说要装带 snippets 的扩展（怎么修）",
  #notified == 1 and notified[1].msg:find("扩展") ~= nil,
  vim.inspect(notified)
)

-- ⑧ snippets = false：整组关闭（不建映射、:ZedExt snippets 提示关闭）
snippets.setup(false)
buffer("vue", { "" })
local off_map = buffer_map(keys.expand)
check("snippets = false 时不建映射", off_map == nil, vim.inspect(off_map))
notified = {}
snippets.pick()
check(
  "snippets = false 时 :ZedExt snippets 说明已关闭",
  #notified == 1 and notified[1].msg:find("关") ~= nil,
  vim.inspect(notified)
)

picker.select = orig_select
vim.notify = orig_notify

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
