--- `grr` 的引用列表：收 LSP 的 textDocument/references 结果，交给 picker 渲染成浮窗。
---
--- 不用 `vim.lsp.buf.references()`：它在空结果时自己 vim.notify("No references found") 且
--- 根本不调 on_list，本卡要的「zedext: <符号> 没有引用」没法在它之上实现。这里用它背后的
--- `vim.lsp.buf_request_all` + `make_position_params` + `locations_to_items`，位置参数与
--- 编码换算仍走 Neovim 的实现，只是由我们自己决定空结果怎么说话。
local M = {}

--- 选中后跳转：切 buffer + 定位 + 居中；浮窗由 picker 自己关。
--- 用 bufadd + bufload 而不是 `:edit`：`:edit` 会把同一个文件重新读一遍，
--- 触发 BufReadPre 让 LSP detach 再异步 re-attach，期间再按 `grr` 会报
--- 「这个 buffer 没有 LSP 客户端」。已加载的 buffer 走这里不再重读。
function M.jump(item)
  if type(item) ~= "table" or type(item.filename) ~= "string" then
    return
  end
  local buf = vim.fn.bufadd(item.filename)
  vim.fn.bufload(buf)
  if vim.api.nvim_win_get_buf(0) ~= buf then
    vim.api.nvim_win_set_buf(0, buf)
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { item.lnum, math.max((item.col or 1) - 1, 0) })
  vim.cmd("normal! zz")
end

--- 路径显示成相对 cwd（不在 cwd 下就用 ~ 展开）。
function M.display_path(path)
  local cwd = vim.fn.getcwd()
  local prefix = cwd:sub(-1) == "/" and cwd or (cwd .. "/")
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return vim.fn.fnamemodify(path, ":~")
end

local HINT = "↑↓ 移动 · <CR> 跳转 · <Esc> 关"

--- 标题：符号名 + 条数 + 一行操作提示。
--- 条数超过内置浮窗一屏时标题不再重复（picker 自己会在标题里带「第几条/共几条」）。
function M.title(symbol, total)
  local name = (symbol ~= nil and symbol ~= "") and symbol or "符号"
  local head = "引用 " .. name
  if total > 11 then
    return head
  end
  return ("%s（%d/%d） · %s"):format(head, total, total, HINT)
end

local function make_item(location, client, definition_key)
  local items = vim.lsp.util.locations_to_items({ location }, client.offset_encoding)
  local entry = items[1]
  if entry == nil then
    return nil
  end
  local text = vim.trim(entry.text or "")
  local item = {
    filename = entry.filename,
    lnum = entry.lnum,
    col = entry.col or 1,
    text = text,
  }
  item.label = ("%s:%d: %s"):format(M.display_path(item.filename), item.lnum, text)
  item.is_definition = definition_key ~= nil
    and definition_key == ("%s:%d"):format(item.filename, item.lnum)
  return item
end

--- 定义排最前，其余按 文件 → 行号 → 列 排序。
local function sort_items(a, b)
  if a.is_definition ~= b.is_definition then
    return a.is_definition
  end
  if a.filename ~= b.filename then
    return a.filename < b.filename
  end
  if a.lnum ~= b.lnum then
    return a.lnum < b.lnum
  end
  return a.col < b.col
end

local function render(symbol, items)
  local picker = require("zedext.picker")
  picker.select(items, {
    prompt = M.title(symbol, #items),
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice ~= nil then
      M.jump(choice)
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
    local items = {}
    for client_id, response in pairs(results or {}) do
      local client = vim.lsp.get_client_by_id(client_id)
      if client ~= nil and response.result ~= nil then
        for _, location in ipairs(response.result) do
          local item = make_item(location, client, definition_key)
          if item ~= nil then
            items[#items + 1] = item
          end
        end
      end
    end
    if #items == 0 then
      vim.notify(
        ("zedext: %s 没有引用"):format(symbol ~= "" and symbol or "这个符号"),
        vim.log.levels.INFO
      )
      return
    end
    table.sort(items, sort_items)
    render(symbol, items)
  end)
end

--- 先问定义（把定义那条排最前），再问引用。没有支持引用的客户端就直接提示。
function M.show()
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 then
    vim.notify("zedext: 这个 buffer 没有 LSP 客户端", vim.log.levels.WARN)
    return
  end
  local supported = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/references" })
  if #supported == 0 then
    vim.notify(
      ("zedext: %s 不支持引用列表"):format(clients[1].name or "当前 LSP"),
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
