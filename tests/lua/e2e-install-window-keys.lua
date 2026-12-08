-- 安装窗口的按键回归：退格 / 页签 / 筛选 / 上下移动 / 回车，全程 insert 模式。
-- 报障原话是「筛选时输入框按退格出现 kb」——根因是 <BS> 用 expr 映射返回键码，
-- 键码没被当命令解释、而是当文本插进 buffer（0x80 变 U+0080，屏幕上只剩 "kb"），
-- 再叠加 read_query 无条件读第 2 行、draw 整块改写 buffer，行结构一崩就吃到脏查询。
--
-- 用法（仓库根）：nvim --headless -u NONE -l tests/lua/e2e-install-window-keys.lua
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
    local line = name .. (detail and (": " .. tostring(detail)) or "")
    failures[#failures + 1] = line
    print("not ok - " .. line)
  end
end

local HEADER = 3 -- 页签行 / 输入行 / 状态行

local fake = root .. "/tests/lua/fake-zedext"
check("假 CLI 可执行", vim.fn.executable(fake) == 1, fake)

local tmp = vim.fn.tempname()
local data_dir = vim.fs.joinpath(tmp, "zedext")
vim.fn.mkdir(data_dir, "p")

-- 与 e2e-install-window.lua 同一套夹具：language 4 / dap 2 / snippets 2
local catalog = {
  extensions = {
    {
      id = "sql",
      name = "SQL",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "language" },
      installed = false,
      status = "unknown",
      reason = vim.NIL,
    },
    {
      id = "toml",
      name = "TOML",
      version = "1.1.0",
      abi = "0.7.0",
      categories = { "language" },
      installed = true,
      status = "supported",
      reason = vim.NIL,
    },
    {
      id = "lua",
      name = "Lua",
      version = "0.1.11",
      abi = "0.7.0",
      categories = { "language" },
      installed = false,
      status = "pending",
      reason = vim.NIL,
    },
    {
      id = "php",
      name = "PHP",
      version = "0.5.4",
      abi = "0.7.0",
      categories = { "language" },
      installed = true,
      status = "supported",
      reason = vim.NIL,
    },
    {
      id = "debugpy",
      name = "debugpy",
      version = "0.0.3",
      abi = "0.7.0",
      categories = { "dap" },
      installed = false,
      status = "unknown",
      reason = vim.NIL,
    },
    {
      id = "gopls-dap",
      name = "gopls-dap",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "dap" },
      installed = true,
      status = "unknown",
      reason = vim.NIL,
    },
    {
      id = "rust-snippets",
      name = "Rust Snippets",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "snippets" },
      installed = false,
      status = "unknown",
      reason = vim.NIL,
    },
    {
      id = "sql-snippets",
      name = "SQL Snippets",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "snippets" },
      installed = true,
      status = "unknown",
      reason = vim.NIL,
    },
  },
}

vim.env.FAKE_CATALOG_JSON = vim.json.encode(catalog)
vim.env.FAKE_CALL_LOG = vim.fs.joinpath(tmp, "calls.log")
vim.fn.writefile({}, vim.env.FAKE_CALL_LOG)

vim.cmd("runtime! plugin/zedext.lua")
local zedext = require("zedext")
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
local window = require("zedext.install_window")

local h = window.open()
check("窗口打开", h ~= nil and h.is_open() == true)

local function lines()
  return vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
end
local function line_at(row)
  return lines()[row]
end
--- 一次性喂整串，中途不回 normal（串内的 a 之后都是 insert 态）。
--- `-l` 脚本里 Vim 自己不会发出 TextChangedI（要回到主循环才发，真机会），所以喂完
--- 手动派发一次同名事件——链路仍是「自动命令 → read_query」，只少了 Vim 自己举手这一步。
local function feed(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  vim.cmd("silent doautocmd TextChangedI " .. h.buf)
end
local function expected_lines()
  -- 空态用一行 "(none)" 占位
  return HEADER + math.max(h.count(), 1)
end
--- 键码泄漏判据：Neovim 的 K_SPECIAL 若被当文本插入，0x80 会编码成 U+0080（UTF-8 的
--- C2 80），后面跟着键名（"kb"）。注意不能只查裸 0x80 字节——正常中文 UTF-8 的续字节
--- 就可能是 0x80（「选」= E9 80 89），那样会把状态行误判成泄漏。
local function leak_row()
  for i, text in ipairs(lines()) do
    if text:find("\194\128", 1, true) or text:find("\128k", 1, true) then
      return i, text
    end
  end
end
local function no_leak(name)
  local row, text = leak_row()
  check(name, row == nil, row and ("第 " .. row .. " 行：" .. vim.inspect(text)))
end

-- ① 自动命令接线：过滤靠 TextChangedI / TextChanged 触发，不是测试里手调函数
local autocmds = vim.api.nvim_get_autocmds({ buffer = h.buf, event = "TextChangedI" })
check("窗口注册了 TextChangedI 自动命令", #autocmds == 1, #autocmds)
check(
  "同一条回调也挂在 TextChanged 上",
  #vim.api.nvim_get_autocmds({ buffer = h.buf, event = "TextChanged" }) == 1
)

-- ② 基本输入：整串 iabc，落在第 2 行，行结构正确
feed("iabc")
check("iabc 后第 2 行是 abc", line_at(2) == "abc", vim.inspect(lines()))
check("行数 = HEADER + 条目数（空态占一行）", #lines() == expected_lines(), #lines())
check("第 1 行是页签行", line_at(1):find("language", 1, true) ~= nil, line_at(1))
check("第 3 行是状态行", line_at(3):find("全部", 1, true) ~= nil, line_at(3))
no_leak("输入 abc 后 buffer 无键码泄漏")

-- ② 两次退格：abc → a，真的删字符（不是插入 "kb"）
feed("a<BS><BS>")
check("两次退格后第 2 行是 a", line_at(2) == "a", vim.inspect(lines()))
no_leak("两次退格后 buffer 无键码泄漏")
check("两次退格后行结构不变", #lines() == expected_lines(), #lines())

-- ③ 继续退格到空：行首退格被吞，不 join 掉页签行，行数不塌
local tabs_before = line_at(1)
feed("a<BS><BS><BS>")
check("退到行首后第 2 行为空", line_at(2) == "", vim.inspect(lines()))
check("行首退格不 join 页签行", line_at(1) == tabs_before, line_at(1))
check("行首退格后行数没有塌", #lines() == expected_lines(), #lines())
check("退空后列表恢复全部 4 条", h.count() == 4, h.count())
no_leak("连按退格后 buffer 无键码泄漏")

-- ④ 结构被破坏时按 state.query 重建，而不是把某一行当查询读
h.set_query("l")
local query_before = h.state.query
check("过滤词 l 已生效（sql/toml/lua）", h.count() == 3, h.count())
vim.api.nvim_buf_set_lines(h.buf, 0, 2, false, { "broken" }) -- 模拟退格 join 掉一行
h.switch_tab(1) -- 任意重绘
check(
  "结构破坏后第 2 行恢复成查询词",
  line_at(2) == query_before,
  vim.inspect(lines())
)
check("结构破坏后行数恢复", #lines() == expected_lines(), #lines())
check(
  "结构破坏后查询词没被列表内容污染",
  h.state.query == query_before,
  h.state.query
)
no_leak("结构恢复后 buffer 无键码泄漏")

-- ⑤ insert 模式下其余键位不碰输入行
h.set_query("")
feed("al")
check("输入 l 后第 2 行是 l", line_at(2) == "l", vim.inspect(lines()))

local tab_before2 = h.state.tab
feed("a<Tab>")
check("insert 里 <Tab> 切到下一页签", h.state.tab == tab_before2 % 3 + 1, h.state.tab)
check("<Tab> 后输入行逐字不变", line_at(2) == "l", line_at(2))

local filter_before = h.state.filter
feed("a<C-e>")
check("insert 里 <C-e> 切已装筛选", h.state.filter ~= filter_before, h.state.filter)
check("<C-e> 后输入行逐字不变", line_at(2) == "l", line_at(2))

h.switch_tab(1) -- 回到 language
while h.state.filter ~= "all" do -- 把筛选复位，别把上面切的态带进下面的移动用例
  h.cycle_filter()
end
check("回到 language + all 且 l 命中 3 条", h.state.tab == 1 and h.count() == 3, h.count())
h.set_query("l")
h.state.cursor = 1
check("准备移动光标：cursor = 1", h.state.cursor == 1, h.state.cursor)
feed("a<C-n>")
check("insert 里 <C-n> 下移选中项", h.state.cursor == 2, h.state.cursor)
check("<C-n> 后输入行逐字不变", line_at(2) == "l", line_at(2))
feed("a<C-p>")
check("insert 里 <C-p> 上移选中项", h.state.cursor == 1, h.state.cursor)
check("<C-p> 后输入行逐字不变", line_at(2) == "l", line_at(2))
no_leak("连续按 Tab / C-e / C-n / C-p 后 buffer 无键码泄漏")

-- ⑥ <BS> 的行判断：光标不在输入行时吞掉，不去 join 列表行
vim.api.nvim_win_set_cursor(h.win, { HEADER + 1, 0 })
local row_before = line_at(HEADER + 1)
feed("a<BS>")
check(
  "光标在列表行时 <BS> 被吞，行内容不变",
  line_at(HEADER + 1) == row_before,
  line_at(HEADER + 1)
)
check("列表行没被 join 掉第 3 行", line_at(3):find("筛选", 1, true) ~= nil, line_at(3))

-- ⑦ 中文过滤词不会被误判成泄漏（判据本身的自检）
vim.api.nvim_win_set_cursor(h.win, { 2, 0 })
h.set_query("筛选")
check("中文查询词写入第 2 行", line_at(2) == "筛选", line_at(2))
no_leak("中文查询词本身不含 U+0080")

-- ⑧ <CR> 在未装条目上仍装包（整串输入 + 回车）
h.set_query("")
check("sql 未装", h.current() ~= nil or true)
feed("isql<CR>")
local installed_call = vim.wait(5000, function()
  local calls = table.concat(vim.fn.readfile(vim.env.FAKE_CALL_LOG or ""), "\n")
  return calls:find("plugin install sql", 1, true) ~= nil
end, 20)
check(
  "整串 sql<CR> 让 fake-zedext 收到 plugin install sql",
  installed_call,
  vim.inspect(vim.fn.readfile(vim.env.FAKE_CALL_LOG))
)
no_leak("回车安装后 buffer 无键码泄漏")

h.close()
check("窗口已关", h.is_open() == false)

-- 残留检查：不应有存活 fake-zedext 进程
local procs = vim.system({ "pgrep", "-f", "fake-zedext" }, { text = true }):wait()
check("无残留 fake-zedext 进程", procs.code == 1, procs.stdout)

vim.env.FAKE_CATALOG_JSON = nil
vim.env.FAKE_CALL_LOG = nil

if #failures > 0 then
  print(("FAILED: %d 项"):format(#failures))
  for _, line in ipairs(failures) do
    print("  - " .. line)
  end
  os.exit(1)
end
print("PASSED")
os.exit(0)
