--- :checkhealth zedext
local M = {}

--- native 的当前状态：setup() 已经记在 native.state（enabled / missing:<cmd> / user-config），
--- 这里只做展示，不再解析一遍配置表。
local function describe_native()
  local native = require("zedext.native")
  if not native.active then
    return "关"
  end
  local parts = {}
  for name, state in pairs(native.state) do
    local missing = state:match("^missing:(.*)$")
    if state == "enabled" then
      parts[#parts + 1] = name
    elseif missing then
      parts[#parts + 1] = ("%s（缺 %s）"):format(name, missing ~= "" and missing or "命令")
    elseif state == "user-config" then
      parts[#parts + 1] = name .. "（沿用你的配置）"
    end
  end
  table.sort(parts)
  if #parts == 0 then
    return "开，但没有可用的预设"
  end
  return table.concat(parts, ", ")
end

function M.check()
  local health = vim.health
  local config = require("zedext.config")
  -- ensure() 会按默认值 setup()，所以「是否调过 setup」必须在它之前判断。
  local configured = config.options ~= nil
  local opts = config.ensure()
  local zedext = require("zedext")

  health.start("zedext")

  if configured then
    health.ok(
      ("setup() 已调用：auto_enable=%s，native=%s"):format(
        tostring(opts.auto_enable),
        describe_native()
      )
    )
  else
    health.warn(
      "从未调用 setup()：只有 :ZedExt 命令可用，键位 / 按 filetype 自动启用 / 补全 / native 预设 / Zed 配色都没接线",
      {
        'require("zedext").setup({})',
        "默认会接上 native 预设（Go / Rust / TS 等，没装的自动跳过）与 Zed 当前配色；不想要就写 setup({ native = false, colors = false })",
      }
    )
  end

  if opts.bin and vim.fn.executable(opts.bin) == 1 then
    local r = zedext.run_cli({ "--version" })
    if r.code == 0 then
      health.ok(("zedext 可执行：%s（%s）"):format(opts.bin, vim.trim(r.stdout)))
    else
      health.error(
        ("zedext 无法运行：%s"):format(opts.bin),
        { "退出码 " .. tostring(r.code) }
      )
    end
  else
    health.error("找不到 zedext CLI（插件 bin/、target/release、PATH 里都没有）", {
      ":ZedExt cli 从 Releases 下载，或在本地用 cargo 编译",
      "用 install.sh 装到 PATH 里的目录，如 ~/.local/bin（在 PATH 里就会被找到）",
      "开发时 cargo build --release 后拷到 <插件目录>/bin/",
      "或 setup({ bin = ... }) 显式指定",
    })
  end

  health.info("data_dir: " .. opts.data_dir)
  health.info(("conflict=%s, lsp_autostart=%s"):format(opts.conflict, tostring(opts.lsp_autostart)))

  local git = require("zedext.git")
  local git_opts = git.options()
  local probe = git.probe()
  if not git_opts.enabled then
    health.info(
      "git=已关闭（setup 里 git=false 或 git.enabled=false），侧栏变更标记不工作"
    )
  elseif not probe.installed then
    health.warn("git=没装 git，侧栏变更标记不可用", {
      "装 git（apt install git / brew install git）后 :checkhealth 复查",
    })
  elseif probe.root then
    local line = ("git=可用（%s），当前目录在仓库 %s 里"):format(
      probe.version,
      probe.root
    )
    if not git_opts.gutter then
      line = line .. "；gutter 已关（git.gutter=false），不画标记"
    end
    health.ok(line)
  else
    local line = ("git=可用（%s），但当前目录不是 git 仓库"):format(probe.version)
    if not git_opts.gutter then
      line = line .. "；gutter 已关（git.gutter=false），不画标记"
    end
    health.info(line)
  end

  local enabled = {}
  for id in pairs(zedext.read_enabled()) do
    enabled[#enabled + 1] = id
  end
  table.sort(enabled)
  if #enabled == 0 then
    health.info("已启用扩展：无")
  else
    health.info("已启用扩展：" .. table.concat(enabled, ", "))
  end

  local extensions = zedext.list_extensions()
  if not extensions then
    health.warn("无法读取扩展清单（CLI 不可用）")
    return
  end
  for _, ext in ipairs(extensions) do
    -- JSON 的 null 解出来是 vim.NIL（在 Lua 里为真），没声明 LSP 的扩展会走到这里。
    if type(ext.needs_lsp_binary) == "string" then
      if vim.fn.executable(ext.needs_lsp_binary) == 1 then
        health.ok(("%s 依赖的 LSP 已找到：%s"):format(ext.id, ext.needs_lsp_binary))
      else
        health.warn(
          ("%s 依赖的 LSP 不在 PATH：%s"):format(ext.id, ext.needs_lsp_binary),
          { "第一版不支持自动下载 LSP，请手动安装后 :checkhealth 复查" }
        )
      end
    end
  end
end

return M
