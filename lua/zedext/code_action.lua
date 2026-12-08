--- 把 `gra`（vim.lsp.buf.code_action）的选择界面换成插件浮窗：标题中文，动作名
--- 「中文注解（服务端英文原名）」。执行（apply / resolve / disabled）仍完全走
--- Neovim 原实现——这里只拦 `vim.ui.select` 的 `kind = "codeaction"` 调用。
local gettext = require("zedext.gettext")

local M = {}

--- 中文词典：pattern 是 Lua pattern，%1 被捕获组替换；按顺序取第一个命中。
--- 只覆盖常见动作，没命中的保留英文原文，不硬翻。
M.zh = {
  { pattern = "^Organize Imports$", zh = "整理导入" },
  { pattern = "^Add missing imports?$", zh = "补全缺失导入" },
  { pattern = "^Remove unused imports?$", zh = "删除未使用导入" },
  { pattern = "^Add test for (.+)$", zh = "为 %1 添加测试" },
  { pattern = "^Generate(.*)$", zh = "生成%1" },
  { pattern = "^Extract (.+)$", zh = "提取 %1" },
  { pattern = "^Inline (.+)$", zh = "内联 %1" },
  { pattern = "^Rename (.+)$", zh = "重命名 %1" },
  { pattern = "Quick Fix", zh = "快速修复" },
  { pattern = "^Suppress (.*)$", zh = "忽略警告 %1" },
  { pattern = "^Run (.+)$", zh = "运行 %1" },
  { pattern = "^Fill (.+)$", zh = "填充 %1" },
  { pattern = "^Document (.+)$", zh = "文档 %1" },
  { pattern = "^Browse (.+)$", zh = "浏览 %1" },
  { pattern = "^Test (.+)$", zh = "测试 %1" },
}

--- 动作标题：CodeAction 用 action.title，Command 用 action.command.title。
local function action_title(item)
  local action = type(item) == "table" and item.action or nil
  if type(action) == "table" then
    if type(action.title) == "string" then
      return action.title
    end
    local command = action.command
    if type(command) == "table" and type(command.title) == "string" then
      return command.title
    end
  end
  return gettext.t("（无标题动作）")
end

--- 英文标题 → 中文注解；没命中返回 nil。
function M.translate(title)
  if type(title) ~= "string" then
    return nil
  end
  for _, entry in ipairs(M.zh) do
    local captured = title:match(entry.pattern)
    if captured ~= nil then
      local text = entry.zh:gsub("%%1", function()
        return captured
      end)
      return text
    end
  end
  return nil
end

--- picker 的条目文案：`中文注解（English title）`；中文模式才注解，英文模式只留原名；
--- CodeAction.disabled 再标一句不可用。
function M.format_item(item)
  local title = action_title(item)
  local zh = gettext.lang() == "zh" and M.translate(title) or nil
  local text = zh and (zh .. "（" .. title .. "）") or title
  local action = type(item) == "table" and item.action or nil
  if type(action) == "table" and action.disabled then
    text = text .. gettext.t("（不可用）")
  end
  return text
end

--- 当前包装函数；setup() 重复调用时用它判断是否已经包过。
local wrapped = nil

--- 包装 vim.ui.select，只拦 kind = "codeaction"；其余原样透传。
function M.install()
  if wrapped ~= nil and vim.ui.select == wrapped then
    return
  end
  local original = vim.ui.select
  wrapped = function(items, opts, on_choice)
    if type(opts) ~= "table" or opts.kind ~= "codeaction" then
      return original(items, opts, on_choice)
    end
    -- 不把 kind 传给 picker：ui_select 后端会把 opts.kind 转回 vim.ui.select，
    -- 传下去会递归进我们自己的包装。
    require("zedext.picker").select(items, {
      prompt = gettext.t("代码动作"),
      format_item = M.format_item,
    }, function(choice)
      if choice == nil then
        return on_choice(nil, nil)
      end
      local index
      for i, candidate in ipairs(items) do
        if candidate == choice then
          index = i
          break
        end
      end
      -- 原样回传 Neovim 的 item（含 action / ctx / disabled），执行逻辑零改动
      on_choice(choice, index)
    end)
  end
  vim.ui.select = wrapped
end

return M
