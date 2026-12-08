-- gd/gD 的浮窗接管（locations.lua）与 picker 内置浮窗的预览/分屏。
-- 钉住的都是可观测事实：quickfix 有没有被打开、浮窗窗口几何、预览 buffer 内容与高亮行、
-- 分屏方向、notify 的级别与文案。LSP 用 stub（vim.lsp.buf_request_all / get_clients），
-- 不依赖真机服务器，也不起子进程。
-- 跑法：nvim --headless -u NONE -l tests/lua/locations.lua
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

-- 宽终端走右侧预览；窄终端的分支在 ⑥ 里临时改小
vim.o.columns = 140
vim.o.lines = 40

local tmp = vim.fs.joinpath(root, ".agent", "tmp", "locations")
vim.fn.mkdir(tmp, "p")
local main_file = vim.fs.joinpath(tmp, "main.ts")
local other_file = vim.fs.joinpath(tmp, "other.ts")
vim.fn.writefile({
  "export function target() {",
  "  return 1",
  "}",
  "",
  "// 下面是足够多的行，让预览有内容可翻",
  "// 04",
  "// 05",
  "// 06",
  "// 07",
  "// 08",
  "// 09",
  "// 10",
  "// 11",
  "// 12",
  "// 13",
  "// 14",
  "// 15",
  "", -- 18
  "", -- 19
  "", -- 20
  "", -- 21
  "", -- 22
  "", -- 23
  "", -- 24
  "// 25",
  "// 26",
  "// 27",
  "// 28",
  "// 29",
  "// 30",
}, main_file)
local other_lines = {
  "export interface Shape {", -- 1
  "  name: string", -- 2
  "}", -- 3
  "", -- 4
  "export function target() {", -- 5
  "  const five = 5", -- 6
  "  return five", -- 7
  "}", -- 8
  "", -- 9
  "export const ten = 10", -- 10
  "// 11", -- 11
  "// 12", -- 12
  "// 13", -- 13
  "// 14", -- 14
  "// 15", -- 15
  "// 16", -- 16
  "// 17", -- 17
  "export const eighteen = 18", -- 18
  "// 19", -- 19
  "// 20", -- 20
  "// 21", -- 21
  "// 22", -- 22
  "// 23", -- 23
  "// 24", -- 24
  "export const twentyfive = 25", -- 25
  "// 26", -- 26
  "// 27", -- 27
  "// 28", -- 28
  "// 29", -- 29
  "// 30", -- 30
}
vim.fn.writefile(other_lines, other_file)
local other_uri = vim.uri_from_fname(other_file)

local function location(lnum, col)
  return {
    uri = other_uri,
    range = {
      start = { line = lnum - 1, character = col or 0 },
      ["end"] = { line = lnum - 1, character = (col or 0) + 5 },
    },
  }
end

local zedext = require("zedext")
local picker = require("zedext.picker")
local keymaps = require("zedext.keymaps")
local references = require("zedext.references")

zedext.setup({
  bin = vim.fs.joinpath(root, "tests", "lua", "fake-zedext"),
  lsp_autostart = false,
  picker = "builtin",
  native = false,
  auto_enable = false,
  colors = false,
  completion = false,
})

-- notify 全量收集：提示文案与级别都是判据
local notifies = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  notifies[#notifies + 1] = { msg = msg, level = level }
end
local function notify_text()
  local out = {}
  for i, n in ipairs(notifies) do
    out[i] = ("[%d] %s"):format(n.level or 0, n.msg)
  end
  return table.concat(out, " | ")
end

-- picker.select 的包装：照常跑真后端（真浮窗），只是留一份句柄给测试驱动
local real_select = picker.select
local captured = nil
picker.select = function(items, opts, on_choice)
  local backend, handle = real_select(items, opts, on_choice)
  captured =
    { backend = backend, handle = handle, items = items, opts = opts, on_choice = on_choice }
  return backend, handle
end

local STUB_CLIENT = { id = 1, name = "fake-ls", offset_encoding = "utf-16" }
local stub_requests = {}
local stub_results = {}
local real_lsp = {
  get_clients = vim.lsp.get_clients,
  get_client_by_id = vim.lsp.get_client_by_id,
  request_all = vim.lsp.buf_request_all,
}

--- 假 LSP：results 里按方法给返回；unsupported 指定一个「服务端不支持」的方法。
local function activate_lsp(opts)
  opts = opts or {}
  local clients = opts.clients or { STUB_CLIENT }
  stub_requests = {}
  stub_results = opts.results or {}
  vim.lsp.get_clients = function(filter)
    if filter ~= nil and filter.method ~= nil and opts.unsupported == filter.method then
      return {}
    end
    return clients
  end
  vim.lsp.get_client_by_id = function()
    return STUB_CLIENT
  end
  vim.lsp.buf_request_all = function(_, method, params_fn, handler)
    stub_requests[#stub_requests + 1] = method
    -- 真实的位置参数构造也走一遍（编码换算、光标位置）
    params_fn(STUB_CLIENT)
    handler({ [STUB_CLIENT.id] = { result = stub_results[method] } })
  end
end

-- 0.11 的 vim.lsp.buf.definition() 逐客户端 client:request()，给假客户端补上这个方法，
-- 这样红证（旧实现）在两个版本上都能跑到「quickfix 被打开」的断言，而不是半路崩掉。
STUB_CLIENT.request = function(_, method, _, handler)
  stub_requests[#stub_requests + 1] = method
  handler(nil, stub_results[method], nil)
end

local function deactivate_lsp()
  vim.lsp.get_clients = real_lsp.get_clients
  vim.lsp.get_client_by_id = real_lsp.get_client_by_id
  vim.lsp.buf_request_all = real_lsp.request_all
end

--- 浮窗标题在 config 里是 chunk 表（{{" 文本 "}}），取纯文本便于断言。
local function title_text(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) ~= "table" then
    return tostring(title)
  end
  local parts = {}
  for _, chunk in ipairs(title) do
    if type(chunk) == "table" then
      parts[#parts + 1] = chunk[1]
    else
      parts[#parts + 1] = chunk
    end
  end
  return table.concat(parts)
end

local function float_wins()
  local out = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      out[#out + 1] = win
    end
  end
  return out
end

local function quickfix_wins()
  local count = 0
  for _, info in ipairs(vim.fn.getwininfo()) do
    if info.quickfix == 1 then
      count = count + 1
    end
  end
  return count
end

local function buffer_map(bufnr, lhs)
  local ctrl = lhs:gsub("<C%-(%a)>", function(c)
    return "<C-" .. c:upper() .. ">"
  end)
  for _, spec in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if spec.lhs == lhs or spec.lhs == ctrl then
      return spec
    end
  end
  return nil
end

--- 清场：关掉所有浮窗、wipe 普通 buffer（映射与句柄都跟着消失）。
local function reset()
  captured = nil
  notifies = {}
  for _, win in ipairs(float_wins()) do
    pcall(vim.api.nvim_win_close, win, true)
  end
  if #vim.fn.getwininfo() > 1 then
    pcall(vim.cmd, "only")
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    end
  end
  deactivate_lsp()
end

--- 打开 main.ts 并把光标放在 target 上，装 gd/gD 映射（走真实 keymaps.attach）。
local function open_main()
  vim.cmd("edit " .. vim.fn.fnameescape(main_file))
  vim.bo.filetype = "typescript"
  vim.api.nvim_win_set_cursor(0, { 1, 16 })
  local bufnr = vim.api.nvim_get_current_buf()
  keymaps.attach(bufnr, STUB_CLIENT)
  return bufnr
end

local function goto_definition(keys)
  vim.cmd("normal " .. keys)
end

-- ① 多条定义：浮窗列表，不开 quickfix
reset()
local main_buf
open_main()
activate_lsp({
  results = { ["textDocument/definition"] = { location(5), location(18), location(25) } },
})
goto_definition("gd")
check(
  "多条 gd 请求的是 textDocument/definition",
  stub_requests[1] == "textDocument/definition",
  vim.inspect(stub_requests)
)
check(
  "多条 gd 走内置浮窗列表",
  captured ~= nil and captured.backend == "builtin" and captured.handle ~= nil,
  vim.inspect(captured and captured.backend)
)
check(
  "多条 gd 的条目是三条且按行号排",
  captured ~= nil
    and #captured.items == 3
    and captured.items[1].lnum == 5
    and captured.items[3].lnum == 25,
  vim.inspect(captured and captured.items)
)
check("多条 gd 不碰 quickfix 列表", #vim.fn.getqflist() == 0, vim.inspect(vim.fn.getqflist()))
check("多条 gd 不开 quickfix 窗口", quickfix_wins() == 0, vim.inspect(vim.fn.getwininfo()))
check(
  "多条 gd 只多了列表与预览两个浮窗",
  #float_wins() == 2 and captured.handle.preview ~= nil,
  vim.inspect(vim.tbl_map(function(w)
    return vim.api.nvim_win_get_config(w).relative
  end, float_wins()))
)

-- ② 预览：右侧、内容跟着条目走、当前行整行高亮
-- 所有断言都对 captured 做 nil 兜底：旧实现不开浮窗时这里要给出 not ok，而不是把脚本弄崩。
local handle = captured and captured.handle
local preview = handle and handle.preview
local list_cfg = handle and vim.api.nvim_win_get_config(handle.win)
local preview_cfg = preview and vim.api.nvim_win_get_config(preview.win)
check(
  "预览窗在列表右侧且够宽",
  preview_cfg ~= nil and preview_cfg.col > list_cfg.col + list_cfg.width and preview_cfg.width >= 30,
  vim.inspect({ list = list_cfg and list_cfg.col, preview = preview_cfg and preview_cfg.col })
)
check(
  "预览窗标题是 相对路径:行号",
  preview ~= nil and title_text(preview.win):find("other%.ts:5") ~= nil,
  preview and title_text(preview.win) or "没有预览窗"
)
local ns = vim.api.nvim_get_namespaces()["zedext_picker_preview"]
local marks = preview and vim.api.nvim_buf_get_extmarks(preview.buf, ns, 0, -1, { details = true })
  or {}
check(
  "预览高亮第一条的目标行",
  #marks == 1 and marks[1][2] == 4 and marks[1][4].line_hl_group == "ZedextPreviewLine",
  vim.inspect(marks)
)
check(
  "预览第 1 条显示的是 other.ts 第 5 行",
  preview ~= nil and vim.api.nvim_buf_get_lines(preview.buf, 4, 5, false)[1] == other_lines[5],
  preview and vim.api.nvim_buf_get_lines(preview.buf, 4, 5, false)[1] or "没有预览窗"
)

if handle ~= nil then
  handle.move(1)
  handle.move(1)
end
marks = preview and vim.api.nvim_buf_get_extmarks(preview.buf, ns, 0, -1, { details = true }) or {}
-- 第三条在 25 行：预览从第 15 行开始（25-1-10），目标行在预览 buffer 里的第 10 行（0 基）
local third_row = 25 - 1 - math.max(0, 25 - 1 - 10)
check(
  "移动条目后预览跟着滚到第三条",
  #marks == 1
    and marks[1][2] == third_row
    and vim.api.nvim_buf_get_lines(preview.buf, third_row, third_row + 1, false)[1]
      == other_lines[25],
  vim.inspect({ marks[1] and marks[1][2], third_row })
)
check(
  "移动条目后预览从第 15 行开始显示",
  preview ~= nil and vim.api.nvim_buf_get_lines(preview.buf, 0, 1, false)[1] == other_lines[15],
  preview and vim.api.nvim_buf_get_lines(preview.buf, 0, 1, false)[1] or "没有预览窗"
)
check(
  "移动条目后预览标题跟着变",
  preview ~= nil and title_text(preview.win):find("other%.ts:25") ~= nil,
  preview and title_text(preview.win) or "没有预览窗"
)
check(
  "浮窗里绑了 <C-v> / <C-x>",
  handle ~= nil
    and buffer_map(handle.buf, "<C-v>") ~= nil
    and buffer_map(handle.buf, "<C-x>") ~= nil
)

-- ③ <CR> 选中：跳过去、浮窗关掉、quickfix 仍然为空
if handle ~= nil then
  handle.confirm()
end
check(
  "<CR> 后跳到第三条第 25 行",
  vim.api.nvim_buf_get_name(0) == other_file and vim.api.nvim_win_get_cursor(0)[1] == 25,
  vim.api.nvim_buf_get_name(0) .. ":" .. tostring(vim.api.nvim_win_get_cursor(0)[1])
)
check("<CR> 后浮窗全部关闭", #float_wins() == 0, vim.inspect(float_wins()))
check("<CR> 后 quickfix 仍为空", #vim.fn.getqflist() == 0 and quickfix_wins() == 0)
check("跳转过程没有多余提示", #notifies == 0, notify_text())

-- ④ 单条定义：零浮窗直接跳，jumplist 留记录（<C-o> 能回来）
reset()
main_buf = open_main()
activate_lsp({
  -- 单个 Location（不是列表）：LSP 规范允许这种形状
  results = { ["textDocument/definition"] = location(18) },
})
goto_definition("gd")
check("单条 gd 不弹浮窗", captured == nil and #float_wins() == 0, vim.inspect(captured))
check(
  "单条 gd 直接跳到目标行",
  vim.api.nvim_buf_get_name(0) == other_file and vim.api.nvim_win_get_cursor(0)[1] == 18,
  vim.api.nvim_buf_get_name(0) .. ":" .. tostring(vim.api.nvim_win_get_cursor(0)[1])
)
local jumplist = vim.fn.getjumplist()[1]
local last = jumplist[#jumplist]
check(
  "单条 gd 在 jumplist 里留下原位置",
  last ~= nil and last.bufnr == main_buf and last.lnum == 1,
  vim.inspect(last)
)
check("单条 gd 不碰 quickfix", #vim.fn.getqflist() == 0 and quickfix_wins() == 0)

-- ⑤ gD 声明：同样走浮窗；<C-v> 竖分屏、<C-x> 横分屏
reset()
open_main()
activate_lsp({
  results = { ["textDocument/declaration"] = { location(5), location(18) } },
})
goto_definition("gD")
check(
  "gD 请求的是 textDocument/declaration",
  stub_requests[1] == "textDocument/declaration",
  vim.inspect(stub_requests)
)
check(
  "多条 gD 也走浮窗",
  captured ~= nil and #captured.items == 2 and #float_wins() == 2,
  vim.inspect(captured and captured.items)
)
if captured ~= nil and captured.handle ~= nil then
  captured.handle.move(1)
  captured.handle.split("vsplit")
end
local vsplit_layout = vim.fn.winlayout()
check(
  "<C-v> 竖分屏：两个窗口、横向并排",
  #vim.api.nvim_list_wins() == 2
    and vsplit_layout[1] == "row"
    and vim.api.nvim_buf_get_name(0) == other_file
    and vim.api.nvim_win_get_cursor(0)[1] == 18,
  vim.inspect({ vsplit_layout, vim.api.nvim_buf_get_name(0) })
)
check("分屏后浮窗已关闭", #float_wins() == 0)

reset()
open_main()
activate_lsp({
  results = { ["textDocument/declaration"] = { location(5), location(18) } },
})
goto_definition("gD")
if captured ~= nil and captured.handle ~= nil then
  captured.handle.split("hsplit")
end
local hsplit_layout = vim.fn.winlayout()
check(
  "<C-x> 横分屏：两个窗口、上下排列",
  #vim.api.nvim_list_wins() == 2
    and hsplit_layout[1] == "col"
    and vim.api.nvim_buf_get_name(0) == other_file
    and vim.api.nvim_win_get_cursor(0)[1] == 5,
  vim.inspect({ hsplit_layout, vim.api.nvim_buf_get_name(0) })
)

-- ⑥ 预览布局：窄但够高放列表下方；太小就退化成无预览且不报错
reset()
vim.o.columns = 60
vim.o.lines = 30
open_main()
activate_lsp({ results = { ["textDocument/definition"] = { location(5), location(18) } } })
goto_definition("gd")
handle = captured and captured.handle
list_cfg = handle and vim.api.nvim_win_get_config(handle.win)
preview_cfg = handle and handle.preview and vim.api.nvim_win_get_config(handle.preview.win)
check(
  "窄终端把预览放在列表下方",
  list_cfg ~= nil
    and preview_cfg ~= nil
    and preview_cfg.col == list_cfg.col
    and preview_cfg.row > list_cfg.row + list_cfg.height,
  vim.inspect({
    list = list_cfg and { list_cfg.col, list_cfg.row, list_cfg.height },
    preview = preview_cfg and { preview_cfg.col, preview_cfg.row },
  })
)
if handle ~= nil then
  handle.cancel()
end

reset()
vim.o.columns = 60
vim.o.lines = 14
open_main()
activate_lsp({ results = { ["textDocument/definition"] = { location(5), location(18) } } })
goto_definition("gd")
check(
  "窗口太小则只有列表、没有预览",
  captured ~= nil
    and captured.handle ~= nil
    and captured.handle.preview == nil
    and #float_wins() == 1,
  vim.inspect(captured and captured.handle and captured.handle.preview)
)
check("退化时也不报错", #notifies == 0, notify_text())
if captured ~= nil and captured.handle ~= nil then
  captured.handle.cancel()
end
vim.o.columns = 140
vim.o.lines = 40

-- ⑦ 非位置条目（主题、动作菜单）：没有预览，也不绑分屏键
reset()
local plain = picker.builtin({
  { label = "动作一" },
  { label = "动作二" },
}, {
  prompt = "选择",
  format_item = function(item)
    return item.label
  end,
}, function() end)
check("非位置条目没有预览", plain.preview == nil, vim.inspect(plain.preview))
check(
  "非位置条目不绑 <C-v> / <C-x>",
  buffer_map(plain.buf, "<C-v>") == nil and buffer_map(plain.buf, "<C-x>") == nil
)
plain.cancel()

-- ⑧ grr 的引用列表自动获得同一套预览与跳转
reset()
open_main()
activate_lsp({
  results = {
    ["textDocument/definition"] = { location(5) },
    ["textDocument/references"] = { location(25), location(5), location(18) },
  },
})
references.show()
handle = captured and captured.handle
preview = handle and handle.preview
check(
  "grr 仍然走内置浮窗",
  captured ~= nil and #captured.items == 3,
  vim.inspect(captured and captured.items)
)
check(
  "grr 定义排最前且带预览",
  captured ~= nil and captured.items[1].is_definition == true and preview ~= nil,
  vim.inspect(captured and captured.items[1])
)
check(
  "grr 标题是引用 + 符号 + 条数",
  captured ~= nil
    and captured.opts.prompt:find("引用 target") ~= nil
    and captured.opts.prompt:find("（3/3）") ~= nil,
  captured and captured.opts.prompt or "没有浮窗"
)
if handle ~= nil then
  handle.move(1)
end
check(
  "grr 移动条目时预览跟着变",
  preview ~= nil and title_text(preview.win):find("other%.ts:18") ~= nil,
  preview and title_text(preview.win) or "没有预览窗"
)
if handle ~= nil then
  handle.confirm()
end
check(
  "grr <CR> 后跳到目标行",
  vim.api.nvim_buf_get_name(0) == other_file and vim.api.nvim_win_get_cursor(0)[1] == 18,
  vim.api.nvim_buf_get_name(0) .. ":" .. tostring(vim.api.nvim_win_get_cursor(0)[1])
)
check("grr 跳转后没有新增提示", #notifies == 0, notify_text())

-- ⑨ 空结果与缺能力：只提示，不弹窗、不开 quickfix
reset()
open_main()
activate_lsp({ results = { ["textDocument/definition"] = {} } })
goto_definition("gd")
check(
  "gd 空结果只提示并说明怎么修",
  captured == nil
    and #notifies == 1
    and notifies[1].level == vim.log.levels.INFO
    and notifies[1].msg:find("target 找不到定义") ~= nil
    and notifies[1].msg:find("LspInfo") ~= nil,
  notify_text()
)
check("gd 空结果不开 quickfix", #vim.fn.getqflist() == 0 and quickfix_wins() == 0)

reset()
open_main()
activate_lsp({ clients = {} })
goto_definition("gd")
check(
  "没有 LSP 客户端时说明原因",
  captured == nil
    and #notifies == 1
    and notifies[1].level == vim.log.levels.WARN
    and notifies[1].msg:find("没有 LSP 客户端") ~= nil,
  notify_text()
)

reset()
open_main()
activate_lsp({ unsupported = "textDocument/definition" })
goto_definition("gd")
check(
  "LSP 不支持定义跳转时说明原因",
  captured == nil
    and #notifies == 1
    and notifies[1].level == vim.log.levels.WARN
    and notifies[1].msg:find("不支持跳定义") ~= nil,
  notify_text()
)

-- ⑩ gd / gD 的映射本身：desc 与绑定位置没变
reset()
main_buf = open_main()
local gd = buffer_map(main_buf, "gd")
local gD = buffer_map(main_buf, "gD")
check(
  "gd 是插件建的 buffer-local 映射",
  gd ~= nil and gd.buffer == main_buf and (gd.desc or ""):find("跳到定义") ~= nil,
  vim.inspect(gd)
)
check(
  "gD 是插件建的 buffer-local 映射",
  gD ~= nil and gD.buffer == main_buf and (gD.desc or ""):find("跳到声明") ~= nil,
  vim.inspect(gD)
)

reset()
vim.notify = real_notify

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
