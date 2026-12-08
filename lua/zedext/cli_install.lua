--- CLI 自举：启动完成后没找到 zedext CLI 就问一次装法。
---
--- 只做三件事：探测、问、装。安装本身不重写下载逻辑：
--- 「下载」直接跑仓库自带的 install.sh（平台探测 / sha256 校验 / curl+wget 兜底都在里面），
--- 「本地编译」跑 cargo build --release --locked -p zedext-cli，产物落插件根的
--- target/release/，本来就在 config.find_bin 的第二档。
local config = require("zedext.config")
local gettext = require("zedext.gettext")

local M = {}

local GROUP = "zedext_cli_install"

local INSTALL_URL = "https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh"

--- 模块内会话状态：asked = 本会话已经问过（选「先算了」/Esc 也算），启动时只问一次；
--- prompting = 浮窗还开着，别叠第二个；busy = 正在下载/编译；failed = 哪条路失败过，
--- 免得「下载失败 → 编译失败 → 又回去下载」来回踢皮球。
local state = { asked = false, prompting = false, busy = false, failed = {} }

local function notify(message, level)
  vim.notify("zedext: " .. message, level)
end

--- 取 stderr 最后几行：底层异常动辄几十行，报给人看只留能定位的那几行。
local function tail(text, lines)
  local all = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    all[#all + 1] = line
  end
  local first = math.max(1, #all - lines + 1)
  return table.concat(all, "\n", first)
end

function M.plugin_root()
  return config.plugin_root()
end

--- 插件目录里的安装脚本：下载这条路唯一的执行入口。
function M.script()
  return vim.fs.joinpath(M.plugin_root(), "install.sh")
end

function M.bin_dir()
  return vim.fs.joinpath(M.plugin_root(), "bin")
end

function M.bin_path()
  return vim.fs.joinpath(M.bin_dir(), "zedext")
end

local function cli_options()
  local opts = config.ensure()
  return type(opts.cli) == "table" and opts.cli or {}
end

--- 自举浮窗的选项。本机没有 cargo 就不给「本地编译」——一个必然失败的选项只会浪费一次点击。
function M.choices()
  local items = {
    {
      action = "download",
      label = gettext.t("A 从 Releases 下载（装到 %s）", M.bin_path()),
    },
  }
  if vim.fn.executable("cargo") == 1 then
    items[#items + 1] = {
      action = "build",
      label = gettext.t("B 用 cargo 本地编译（几分钟，要 crates.io 可达）"),
    }
  end
  items[#items + 1] = {
    action = "skip",
    label = gettext.t("C 这次先算了（之后 :ZedExt cli 再来）"),
  }
  return items
end

--- 两条手动装法，给「哪条都走不通」时兜底；错误信息要能直接复制去跑。
function M.hints(level)
  vim.notify(
    table.concat({
      "zedext: " .. gettext.t("手动装 CLI 两条路："),
      ("  1) curl -fsSL %s | bash"):format(INSTALL_URL),
      gettext.t(
        "  2) cargo build --release -p zedext-cli（产物在 target/release/，插件第二档直接认）"
      ),
      gettext.t(
        "网络不通就给 install.sh 换镜像：ZEDEXT_BASE_URL=<镜像地址> bash install.sh"
      ),
    }, "\n"),
    level
  )
end

--- 统一入口：挑选项一律走 picker.select（有 telescope / fzf-lua / snacks 用它们，都没有是内置浮窗，
--- 见 picker.lua）；prompting 挡住叠第二个浮窗。
local function choose(items, prompt, on_choice)
  if state.prompting then
    return
  end
  state.prompting = true
  local ok, err = pcall(require("zedext.picker").select, items, {
    prompt = prompt,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    state.prompting = false
    if on_choice then
      on_choice(choice)
    end
  end)
  if not ok then
    state.prompting = false
    notify(gettext.t("选择器打不开：%s", tostring(err)), vim.log.levels.ERROR)
  end
end

--- 装好之后切到新 CLI：find_bin 会命中 <插件根>/bin 或 <插件根>/target/release。
local function activate()
  local opts = config.ensure()
  local found = config.find_bin()
  if found == nil then
    notify(
      gettext.t(
        "没在 <插件根>/bin 或 target/release 里找到 zedext（%s）",
        M.plugin_root()
      ),
      vim.log.levels.ERROR
    )
    return false
  end
  opts.bin = found
  local version = vim.system({ found, "--version" }, { text = true, timeout = 10000 }):wait()
  local text = vim.trim(version.stdout or "")
  if text == "" then
    text = gettext.t("--version 退出码 %d", version.code or -1)
  end
  notify(
    gettext.t(
      "CLI 就位：%s（%s），不用重启 Neovim，直接 :ZedExt 装语言扩展",
      found,
      text
    ),
    vim.log.levels.INFO
  )
  return true
end

--- 一条路失败后先别劝退：本机还有另一条没失败过的路就再问一次，两条都试过才给命令。
function M.recover(failed)
  local other
  if failed == "download" then
    if vim.fn.executable("cargo") == 1 and not state.failed.build then
      other = "build"
    end
  elseif not state.failed.download then
    other = "download"
  end
  if other == nil then
    M.hints(vim.log.levels.WARN)
    return
  end
  choose(
    {
      {
        action = other,
        label = other == "build" and gettext.t("改用 cargo 本地编译（B）")
          or gettext.t("改用从 Releases 下载（A）"),
      },
      { action = "skip", label = gettext.t("这次先算了") },
    },
    "zedext: " .. gettext.t("换一种装法？"),
    function(choice)
      if choice == nil or choice.action == "skip" then
        return
      end
      if choice.action == "build" then
        M.build()
      else
        M.download()
      end
    end
  )
end

--- 从 Releases 装：install.sh 负责平台探测、sha256 与临时目录，装进 <插件根>/bin。
function M.download()
  state.asked = true
  if state.busy then
    return
  end
  local script = M.script()
  if vim.fn.filereadable(script) ~= 1 then
    notify(
      gettext.t("插件目录里没有 install.sh（%s），没法自举", script),
      vim.log.levels.WARN
    )
    M.hints(vim.log.levels.WARN)
    return
  end
  if vim.fn.filewritable(M.plugin_root()) == 0 then
    notify(
      gettext.t(
        "插件目录 %s 不可写，装不进去；用 install.sh --bin-dir <可写目录> 手动装，再 setup({ bin = ... }) 指过去",
        M.plugin_root()
      ),
      vim.log.levels.WARN
    )
    return
  end
  state.busy = true
  local base_url = cli_options().base_url
  local env
  if type(base_url) == "string" and base_url ~= "" then
    -- 只有显式配了才覆盖，否则 install.sh 继承环境里已有的 ZEDEXT_BASE_URL。
    env = { ZEDEXT_BASE_URL = base_url }
  end
  notify(gettext.t("正在从 Releases 下载 zedext CLI（装到 %s）…", M.bin_path()))
  vim.system(
    { "bash", script, "--bin-dir", M.bin_dir() },
    { text = true, env = env, timeout = 180000 },
    function(result)
      vim.schedule(function()
        state.busy = false
        if result.code ~= 0 then
          state.failed.download = true
          notify(
            gettext.t(
              "下载安装失败（退出码 %d）：%s",
              result.code or -1,
              tail(result.stderr, 6)
            ),
            vim.log.levels.WARN
          )
          M.recover("download")
          return
        end
        activate()
      end)
    end
  )
end

--- 本地编译：在插件根跑 cargo，产物落 target/release/zedext，不用再拷进 bin/。
function M.build()
  state.asked = true
  if state.busy then
    return
  end
  if vim.fn.executable("cargo") ~= 1 then
    notify(
      gettext.t(
        "本机没有 cargo，装好 Rust（https://rustup.rs）再 :ZedExt cli；或者直接选从 Releases 下载"
      ),
      vim.log.levels.WARN
    )
    return
  end
  state.busy = true
  notify(
    gettext.t(
      "正在用 cargo 编译 zedext CLI（%s，首次编译要几分钟）…",
      M.plugin_root()
    )
  )
  vim.system(
    { "cargo", "build", "--release", "--locked", "-p", "zedext-cli" },
    { cwd = M.plugin_root(), text = true, timeout = 1800000 },
    function(result)
      vim.schedule(function()
        state.busy = false
        if result.code ~= 0 then
          state.failed.build = true
          notify(
            gettext.t(
              "cargo 编译失败（退出码 %d）：\n%s\n装 Rust（https://rustup.rs）后重来，或改用从 Releases 下载（A）",
              result.code or -1,
              tail(result.stderr, 8)
            ),
            vim.log.levels.WARN
          )
          M.recover("build")
          return
        end
        activate()
      end)
    end
  )
end

--- 浮窗问一次装法。选「先算了」/Esc 之后本会话不再问。
function M.ask()
  state.asked = true
  choose(M.choices(), "zedext: " .. gettext.t("没找到 CLI，怎么装？"), function(choice)
    if choice == nil or choice.action == "skip" then
      return
    end
    if choice.action == "build" then
      M.build()
    else
      M.download()
    end
  end)
end

--- VimEnter 回调：没有 CLI 且没关掉自举才问。:ZedExt cli 也走这里。
function M.check()
  local opts = config.ensure()
  if opts.bin ~= nil and vim.fn.executable(opts.bin) == 1 then
    return
  end
  if cli_options().auto_install == false or state.asked then
    return
  end
  M.ask()
end

--- `:ZedExt cli`：手动重来。已经找得到 CLI 就只报一句，否则清掉「问过」再问。
function M.command()
  local opts = config.ensure()
  if opts.bin ~= nil and vim.fn.executable(opts.bin) == 1 then
    notify(
      gettext.t("已经找得到 CLI：%s（要换就 setup({ bin = ... })）", opts.bin),
      vim.log.levels.INFO
    )
    return
  end
  state.asked = false
  M.ask()
end

--- setup() 末尾注册一次性 VimEnter：启动完成后再问，别挡首屏。重复 setup 只留一个。
function M.setup()
  pcall(vim.api.nvim_del_augroup_by_name, GROUP)
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd("VimEnter", {
    group = group,
    once = true,
    desc = gettext.t("zedext: 启动后没找到 CLI 时问一次装法"),
    callback = function()
      M.check()
    end,
  })
  return M
end

return M
