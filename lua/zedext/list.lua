--- 扩展条目的文案与动作菜单：安装窗口（install_window.lua）与列表共用，别在两处各写一套。
local M = {}

local function zedext()
  return require("zedext")
end

function M.actions_for(ext)
  local mod = zedext()
  local enabled = mod.is_enabled(ext.id)
  local actions = {
    {
      label = "安装 / 更新",
      run = function()
        mod.install_with_progress(ext.id)
      end,
    },
  }
  if ext.status == "rejected" then
    return actions
  end
  if enabled then
    actions[#actions + 1] = {
      label = "停用",
      run = function()
        mod.disable(ext.id)
      end,
    }
  else
    actions[#actions + 1] = {
      label = "启用",
      run = function()
        mod.enable(ext.id)
      end,
    }
  end
  return actions
end

--- 条目的结构化描述：状态文案（已验证 / 未准入 / ABI 不兼容 / CLI 给的 reason）与颜色分组。
--- catalog 条目与白名单条目（plugin list --json）都能喂进来；`reason` 是 JSON null 时
--- vim.json.decode 给的是 vim.NIL，这里统一归一成 nil。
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
  if status == "supported" then
    d.label = "已验证"
    d.suffix = "（已验证）"
  elseif status == "pending" then
    d.label = "未准入"
    d.suffix = "（未准入）"
  elseif status == "rejected" then
    d.label = "ABI 不兼容"
    d.suffix = "（ABI 不兼容，仅作负例）"
  elseif type(reason) == "string" and reason ~= "" then
    d.label = reason
  end
  -- 不可用（红）：ABI 拒收，或 CLI 给了能静态判定的原因
  d.bad = status == "rejected" or (d.label ~= nil and status ~= "supported" and status ~= "pending")
  return d
end

function M.format_extension(ext)
  local d = M.describe(ext)
  return string.format("%s (%s) %s · %s%s", d.id, d.name, d.version, d.status, d.suffix)
end

function M.on_pick(ext)
  local actions = M.actions_for(ext)
  require("zedext.picker").select(actions, {
    prompt = ext.id .. " 操作",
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
