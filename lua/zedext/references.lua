--- `grr` 的引用列表：收 LSP 的 textDocument/references 结果，交给 picker 渲染成浮窗。
---
--- 不用 `vim.lsp.buf.references()`：它在空结果时自己 vim.notify("No references found") 且
--- 根本不调 on_list，本卡要的「zedext: <符号> 没有引用」没法在它之上实现。这里用它背后的
--- `vim.lsp.buf_request_all` + `make_position_params` + `locations_to_items`，位置参数与
--- 编码换算仍走 Neovim 的实现，只是由我们自己决定空结果怎么说话。
---
--- 条目构造、排序、跳转与 `gd` / `gD` 共用 `zedext.locations`（同一套浮窗与预览）。
local gettext = require("zedext.gettext")
local locations = require("zedext.locations")

local M = {}

local function render(symbol, items)
  locations.pick(gettext.t("引用"), symbol, items, function(choice, action)
    if choice ~= nil then
      locations.jump(choice, action)
    end
  end)
end

local function request_references(bufnr, symbol, definition_key)
  local win = vim.api.nvim_get_current_win()
  vim.lsp.buf_request_all(bufnr, "textDocument/references", function(client)
    local params = vim.lsp.util.make_position_params(win, client.offset_encoding)
    ---@diagnostic disable-next-line: inject-field
    params.context = { includeDeclaration = true }
    return params
  end, function(results)
    local items = locations.collect(results, definition_key)
    if #items == 0 then
      vim.notify(
        "zedext: "
          .. gettext.t("%s 没有引用", symbol ~= "" and symbol or gettext.t("这个符号")),
        vim.log.levels.INFO
      )
      return
    end
    render(symbol, items)
  end)
end

--- 先问定义（把定义那条排最前），再问引用。没有支持引用的客户端就直接提示。
function M.show()
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 then
    vim.notify("zedext: " .. gettext.t("这个 buffer 没有 LSP 客户端"), vim.log.levels.WARN)
    return
  end
  local supported = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/references" })
  if #supported == 0 then
    vim.notify(
      "zedext: "
        .. gettext.t("%s 不支持引用列表", clients[1].name or gettext.t("当前 LSP")),
      vim.log.levels.WARN
    )
    return
  end

  local symbol = vim.fn.expand("<cword>")
  local win = vim.api.nvim_get_current_win()
  vim.lsp.buf_request_all(bufnr, "textDocument/definition", function(client)
    return vim.lsp.util.make_position_params(win, client.offset_encoding)
  end, function(results)
    local definition_key = nil
    for _, response in pairs(results or {}) do
      for _, location in ipairs(response.result or {}) do
        -- Location 与 LocationLink 两种形状都认
        local uri = location.uri or location.targetUri
        local range = location.range or location.targetSelectionRange or location.targetRange
        if uri ~= nil and range ~= nil then
          definition_key = ("%s:%d"):format(vim.uri_to_fname(uri), range.start.line + 1)
          break
        end
      end
      if definition_key ~= nil then
        break
      end
    end
    request_references(bufnr, symbol, definition_key)
  end)
end

return M
