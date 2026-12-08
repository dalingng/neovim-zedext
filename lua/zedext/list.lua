--- 扩展条目的文案与动作菜单：安装窗口（install_window.lua）与列表共用，别在两处各写一套。
local gettext = require("zedext.gettext")

local M = {}

local function zedext()
  return require("zedext")
end

function M.actions_for(ext)
  local mod = zedext()
  local enabled = mod.is_enabled(ext.id)
  local actions = {
    {
      label = gettext.t("安装 / 更新"),
      run = function()
        mod.install_with_progress(ext.id)
      end,
    },
  }
  -- ABI 越界（catalog）或 manifest 读不出：给了也只能装，启用也起不来，只留安装一项。
  if ext.status == "incompatible" or ext.status == "broken" then
    return actions
  end
  if enabled then
    actions[#actions + 1] = {
      label = gettext.t("停用"),
      run = function()
        mod.disable(ext.id)
      end,
    }
  else
    actions[#actions + 1] = {
      label = gettext.t("启用"),
      run = function()
        mod.enable(ext.id)
      end,
    }
  end
  return actions
end

--- 条目的结构化描述：状态文案与颜色分组。状态值域由 CLI 给：
--- `plugin list --json` 是 parsable / language-only / broken（已装 manifest 静态判定），
--- `plugin catalog --json` 是 parsable / incompatible / no-wasm（市场目录，还没装）。
--- `reason` 是 JSON null 时 vim.json.decode 给的是 vim.NIL，这里统一归一成 nil。
function M.describe(ext)
  local reason = ext.reason
  if reason == vim.NIL then
    reason = nil
  end
  local status = ext.status or "unknown"
  local d = {
    id = ext.id,
    name = ext.name or "",
    version = ext.version or "",
    status = status,
    installed = ext.installed == true,
    categories = ext.categories,
    suffix = "",
  }
  if status == "parsable" then
    d.label = gettext.t("可解析")
    d.suffix = gettext.t("（可解析）")
  elseif status == "language-only" or status == "no-wasm" then
    d.label = gettext.t("纯语法")
    d.suffix = gettext.t("（纯语法，无 LSP）")
  elseif status == "incompatible" then
    d.label = gettext.t("ABI 不兼容")
    d.suffix = gettext.t("（ABI 不兼容）")
  elseif status == "broken" then
    d.label = gettext.t("不可用")
    d.suffix = gettext.t("（不可用）")
  elseif type(reason) == "string" and reason ~= "" then
    d.label = reason
  end
  -- 不可用（红）：ABI 越界、manifest 读不出，或 CLI 给了能静态判定的原因
  d.bad = status == "incompatible"
    or status == "broken"
    or (
      d.label ~= nil
      and status ~= "parsable"
      and status ~= "language-only"
      and status ~= "no-wasm"
    )
  return d
end

function M.format_extension(ext)
  local d = M.describe(ext)
  return string.format("%s (%s) %s · %s%s", d.id, d.name, d.version, d.status, d.suffix)
end

function M.on_pick(ext)
  local actions = M.actions_for(ext)
  require("zedext.picker").select(actions, {
    prompt = gettext.t("%s 操作", ext.id),
    format_item = function(action)
      return action.label
    end,
  }, function(action)
    if action then
      action.run()
    end
  end)
end

--- 打开安装窗口（分类 / 过滤 / 已装筛选都在那边，见 install_window.lua）。
function M.pick()
  require("zedext.install_window").open()
end

return M
