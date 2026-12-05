--- :ZedExt 列表 UI：先选扩展，再选动作（安装/启用/停用）。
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

function M.format_extension(ext)
  local status = ext.status or "unknown"
  local mark = ""
  if ext.status == "pending" then
    mark = "（未准入）"
  elseif ext.status == "supported" then
    mark = "（已验证）"
  elseif ext.status == "rejected" then
    mark = "（ABI 不兼容，仅作负例）"
  end
  return string.format("%s (%s) %s · %s%s", ext.id, ext.name, ext.version, status, mark)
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

--- 打开列表；CLI 不可用时给出明确错误。
function M.pick()
  local extensions, err = zedext().list_extensions()
  if not extensions then
    vim.notify("zedext: 读取白名单失败：" .. tostring(err), vim.log.levels.ERROR)
    return
  end
  local items = {}
  for _, ext in ipairs(extensions) do
    items[#items + 1] = { ext = ext, text = M.format_extension(ext) }
  end
  require("zedext.picker").select(items, {
    prompt = "Zed 扩展（白名单）",
    format_item = function(item)
      return item.text
    end,
  }, function(item)
    if item then
      M.on_pick(item.ext)
    end
  end)
end

return M
