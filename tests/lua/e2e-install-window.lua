-- 安装窗口（lua/zedext/install_window.lua）：分类页签 / 实时输入过滤 / 已装三态筛选 / <CR>。
-- 夹具经 FAKE_CATALOG_JSON 喂给 fake-zedext，全程不联网、不碰真实 data_dir；
-- install 走 FAKE_CALL_LOG 断言「fake-zedext 收到了 plugin install <id>」。
-- 用法（仓库根）：nvim --headless -u NONE -l tests/lua/e2e-install-window.lua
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

local function buffer_map(buf, lhs, mode)
  local found = {}
  vim.api.nvim_buf_call(buf, function()
    found = vim.fn.maparg(lhs, mode or "i", false, true)
  end)
  return found
end

local function feed(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "x", false)
end

local fake = root .. "/tests/lua/fake-zedext"
check("假 CLI 可执行", vim.fn.executable(fake) == 1, fake)

local tmp = vim.fn.tempname()
local data_dir = vim.fs.joinpath(tmp, "zedext")
vim.fn.mkdir(data_dir, "p")

-- 夹具：language 4 条（sql/toml/lua/php）、dap 2 条、snippets 2 条；已装的是 toml/php/gopls-dap/sql-snippets。
-- status/reason 覆盖 catalog 的值域 parsable / incompatible / no-wasm，以及可静态判定的 reason 与 null。
local catalog = {
  extensions = {
    {
      id = "sql",
      name = "SQL",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "language" },
      installed = false,
      status = "incompatible",
      reason = "ABI 0.4.0 不在宿主支持的 0.6.0–0.7.0",
    },
    {
      id = "toml",
      name = "TOML",
      version = "1.1.0",
      abi = "0.7.0",
      categories = { "language" },
      installed = true,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "lua",
      name = "Lua",
      version = "0.1.11",
      abi = "0.7.0",
      categories = { "language" },
      installed = false,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "php",
      name = "PHP",
      version = "0.5.4",
      abi = "0.7.0",
      categories = { "language" },
      installed = true,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "debugpy",
      name = "debugpy",
      version = "0.0.3",
      abi = "0.7.0",
      categories = { "dap" },
      installed = false,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "gopls-dap",
      name = "Go DAP",
      version = "0.0.2",
      abi = "0.7.0",
      categories = { "dap" },
      installed = true,
      status = "parsable",
      reason = vim.NIL,
    },
    {
      id = "rust-snippets",
      name = "Rust Snippets",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "snippets" },
      installed = false,
      status = "no-wasm",
      reason = vim.NIL,
    },
    {
      id = "sql-snippets",
      name = "SQL Snippets",
      version = "0.0.1",
      abi = "0.4.0",
      categories = { "snippets" },
      installed = true,
      status = "no-wasm",
      reason = "ABI 0.4.0 只支持语法高亮，没有 wasm 组件",
    },
  },
}

vim.env.FAKE_CATALOG_JSON = vim.json.encode(catalog)
vim.env.FAKE_CALL_LOG = vim.fs.joinpath(tmp, "calls.log")
vim.fn.writefile({}, vim.env.FAKE_CALL_LOG)

vim.cmd("runtime! plugin/zedext.lua")
check(":ZedExt 命令已注册", vim.fn.exists(":ZedExt") == 2)

local zedext = require("zedext")
zedext.setup({ bin = fake, data_dir = data_dir, lsp_autostart = false })
local window = require("zedext.install_window")

-- ① `:ZedExt install` 建出浮窗（editor 相对）
vim.cmd("ZedExt install")
local cmd_win = vim.api.nvim_get_current_win()
check(
  ":ZedExt install 建出 editor 相对浮窗",
  vim.api.nvim_win_get_config(cmd_win).relative == "editor",
  vim.inspect(vim.api.nvim_win_get_config(cmd_win))
)
vim.api.nvim_win_close(cmd_win, true)

-- ② 分类页签：默认 language，计数与夹具一致；<Tab> / 1-2-3 切换
local h = window.open()
check("拿到窗口句柄且窗口开着", h ~= nil and h.is_open() == true)
check("默认停在 language 类", h.state.tab == 1, h.state.tab)
check("language 条目数 = 夹具 4 条", h.count() == 4, h.count())
local tabs_line = vim.api.nvim_buf_get_lines(h.buf, 0, 1, false)[1]
check(
  "页签行标出三类与各自条目数",
  tabs_line:find("language 4", 1, true) ~= nil
    and tabs_line:find("dap 2", 1, true) ~= nil
    and tabs_line:find("snippets 2", 1, true) ~= nil,
  tabs_line
)
h.switch_tab(2)
check("切到 dap 后条目数 2", h.count() == 2, h.count())
h.switch_tab(3)
check("切到 snippets 后条目数 2", h.count() == 2, h.count())
h.switch_tab(1)
h.next_tab()
check("<Tab> 切下一个分类（language → dap）", h.state.tab == 2, h.state.tab)
feed("<Tab>")
check("按键 <Tab> 也切分类（dap → snippets）", h.state.tab == 3, h.state.tab)
feed("1")
check("normal 模式 1/2/3 直达分类", h.state.tab == 1, h.state.tab)
h.switch_tab(1)

-- ③ 输入过滤：实时、id / name 子串、大小写不敏感
h.set_query("SQL")
check(
  "键入 SQL（大小写不同）只剩 sql",
  h.count() == 1 and h.current().id == "sql",
  vim.inspect(h.labels())
)
h.set_query("sql")
check("小写 sql 同样命中", h.count() == 1 and h.current().id == "sql")
h.set_query("TOML")
check("按 name 也能命中（TOML → toml）", h.count() == 1 and h.current().id == "toml")
h.set_query("zzz")
check("无匹配时条目为 0", h.count() == 0)
check(
  "空态显示 (none) 而不是空浮窗",
  vim.api.nvim_buf_get_lines(h.buf, 3, 4, false)[1]:find("(none)", 1, true) ~= nil,
  vim.api.nvim_buf_get_lines(h.buf, 3, 4, false)[1]
)
h.set_query("")
check("清空输入恢复全部", h.count() == 4, h.count())

-- ④ 已装三态筛选：全部 → 只看已装 → 只看未装
check("初始筛选态是全部", h.state.filter == "all", h.state.filter)
h.cycle_filter()
check(
  "切到只看已装：只剩 toml / php",
  h.state.filter == "installed" and h.count() == 2,
  h.count()
)
local installed_ids = {}
for _, ext in ipairs(h.items()) do
  installed_ids[#installed_ids + 1] = ext.id
end
check(
  "只看已装的两条正是 toml 与 php",
  vim.deep_equal(installed_ids, { "toml", "php" }),
  vim.inspect(installed_ids)
)
h.cycle_filter()
check(
  "再切只看未装：只剩 sql / lua",
  h.state.filter == "uninstalled" and h.count() == 2,
  h.count()
)
h.cycle_filter()
check("第三下回到全部", h.state.filter == "all" and h.count() == 4, h.count())
feed("<C-e>")
check("按键 <C-e> 也切筛选态", h.state.filter == "installed", h.state.filter)
h.cycle_filter()
h.cycle_filter()
check("按键切完再回到全部", h.state.filter == "all", h.state.filter)

-- ⑤ <CR> 在未装条目上让 fake-zedext 收到 plugin install <id>；装完刷新该行、窗口不关
h.set_query("sql")
check(
  "准备安装前当前项是未装的 sql",
  h.current().id == "sql" and h.current().installed == false
)
h.confirm()
local installed_call = vim.wait(5000, function()
  local calls = table.concat(vim.fn.readfile(vim.env.FAKE_CALL_LOG or ""), "\n")
  return calls:find("plugin install sql", 1, true) ~= nil
end, 20)
check(
  "<CR> 让 fake-zedext 收到 plugin install sql",
  installed_call,
  vim.inspect(vim.fn.readfile(vim.env.FAKE_CALL_LOG))
)
local refreshed = vim.wait(5000, function()
  return h.is_open() and h.current() ~= nil and h.current().installed == true
end, 20)
check(
  "装完后该行标成已装且窗口不关",
  refreshed and h.is_open(),
  vim.inspect(h.current())
)
check(
  "装完的行文本带 ✓ 前缀",
  (h.labels()[1] or ""):find("✓", 1, true) == 1,
  h.labels()[1]
)

-- ⑥ 已装条目 <CR> 走动作菜单（用 picker.select 的替身断言，不真的装）
local picker = require("zedext.picker")
local selected_actions
local saved_select = picker.select
local saved_lsp_enable = vim.lsp.enable
vim.lsp.enable = function() end
picker.select = function(actions, opts, on_choice)
  selected_actions = { items = actions, prompt = opts.prompt, on_choice = on_choice }
  return "builtin", nil
end
h.set_query("toml")
check("当前项是已装的 toml", h.current().id == "toml" and h.current().installed == true)
h.confirm()
check(
  "已装条目 <CR> 打开动作菜单（启用 / 停用 / 更新）",
  selected_actions ~= nil
    and #selected_actions.items == 2
    and selected_actions.prompt == "toml 操作",
  vim.inspect(selected_actions and selected_actions.prompt)
)
-- 动作的 run 接线：夹具里的 toml 没装 wasm，enable 会拒绝，所以只验「菜单第二项调到 enable」
local enable_calls = {}
local saved_enable = zedext.enable
zedext.enable = function(id)
  enable_calls[#enable_calls + 1] = id
  return true
end
selected_actions.on_choice(selected_actions.items[2])
check(
  "动作菜单第二项调到 enable(toml)",
  enable_calls[1] == "toml",
  vim.inspect(enable_calls)
)
zedext.enable = saved_enable
picker.select = saved_select
vim.lsp.enable = saved_lsp_enable

-- ⑦ 键位全是 buffer-local（仓库既有验收口径）
for _, case in ipairs({
  { "<Tab>", "i" },
  { "<C-e>", "i" },
  { "<CR>", "i" },
  { "<C-n>", "i" },
  { "<C-p>", "i" },
  { "q", "n" },
  { "<Esc>", "n" },
  { "1", "n" },
}) do
  local found = buffer_map(h.buf, case[1], case[2])
  check(
    ("窗口内 %s（%s 模式）是 buffer-local 映射"):format(case[1], case[2]),
    found.buffer == 1,
    vim.inspect(found)
  )
end

-- ⑧ 状态色组：已装绿 / 不可用红 / 未准入黄
local function linked(group)
  return vim.api.nvim_get_hl(0, { name = group, link = true }).link
end
check(
  "三个状态组都链接到标准诊断组（已装 / 不可用 / 未准入）",
  vim.deep_equal(linked("ZedExtInstalled"), "DiagnosticOk")
    and vim.deep_equal(linked("ZedExtUnavailable"), "DiagnosticError")
    and vim.deep_equal(linked("ZedExtPending"), "DiagnosticWarn"),
  vim.inspect({ linked("ZedExtInstalled"), linked("ZedExtUnavailable"), linked("ZedExtPending") })
)

-- ⑨ normal 模式 <Esc> / q 关窗
feed("<Esc>")
check("<Esc> 关窗", h.is_open() == false)

local h2 = window.open()
check("重新打开窗口可用", h2 ~= nil and h2.is_open() == true)
feed("q")
check("q 关窗", h2.is_open() == false)

-- ⑩ 旧 CLI（没有 plugin catalog）：回退 plugin list，分类只剩 language，已装用扩展目录现判
vim.fn.mkdir(vim.fs.joinpath(data_dir, "extensions", "demo", "0.1.0"), "p")
vim.env.FAKE_CATALOG_UNSUPPORTED = "1"
local notified = {}
local saved_notify = vim.notify
vim.notify = function(message, level)
  notified[#notified + 1] = { msg = message, level = level }
end
local h3 = window.open()
vim.notify = saved_notify
check(
  "catalog 不可用时回退 plugin list（2 条夹具）",
  h3 ~= nil and h3.state.fallback == true and h3.count() == 2,
  h3 and h3.count()
)
check(
  "回退时 warn 一次并说清升级后可用",
  #notified == 1
    and notified[1].level == vim.log.levels.WARN
    and notified[1].msg:find("catalog", 1, true) ~= nil,
  vim.inspect(notified)
)
local fallback_ids = {}
for _, ext in ipairs(h3.items()) do
  fallback_ids[#fallback_ids + 1] = ext.id
end
check(
  "回退后条目按 manifest 顺序",
  vim.deep_equal(fallback_ids, { "demo", "olddemo" }),
  vim.inspect(fallback_ids)
)
check("回退后 demo 按扩展目录判为已装", h3.current().installed == true)
h3.switch_tab(2)
check("回退后 dap 类为空（(none)）", h3.count() == 0)
h3.close()
vim.env.FAKE_CATALOG_UNSUPPORTED = nil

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
