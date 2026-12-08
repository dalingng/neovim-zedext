--- `gd` / `gD` 与 `grr` 共用的「LSP 位置 → 浮窗条目」与跳转。
---
--- 为什么不用 `vim.lsp.buf.definition()`：0.11 与 0.12 在结果多于一条时都是
--- `setqflist` + `botright copen`（runtime/lua/vim/lsp/buf.lua），在屏幕底部开一个
--- quickfix 窗口；本插件统一用浮窗列表（与 `grr`、`:ZedExt` 一套组件）。单条结果仍
--- 直接跳，不弹任何窗，和 Neovim 的习惯一致（`<C-o>` 能回来）。
local gettext = require("zedext.gettext")

local M = {}

--- 跳转：切 buffer + 定位 + 居中。`action` 为 `vsplit` / `hsplit` 时先切分屏。
--- 用 bufadd + bufload 而不是 `:edit`：`:edit` 会把同一个文件重新读一遍，
--- 触发 BufReadPre 让 LSP detach 再异步 re-attach，期间再按 `grr` 会报
--- 「这个 buffer 没有 LSP 客户端」。已加载的 buffer 走这里不再重读。
function M.jump(item, action)
  if type(item) ~= "table" or type(item.filename) ~= "string" then
    return
  end
  -- 与 Neovim 自己的单条跳转一致：记 jumplist（<C-o> 能回来）并压 tagstack
  local from = { vim.fn.bufnr("%"), vim.fn.line("."), vim.fn.col("."), 0 }
  vim.cmd("normal! m'")
  -- 空行上 expand("<cword>") 会抛 E348（无字符串），tagstack 只是给 :tag 用，允许为空
  local ok_tag, tagname = pcall(vim.fn.expand, "<cword>")
  vim.fn.settagstack(
    vim.fn.win_getid(),
    { items = { { tagname = ok_tag and tagname or "", from = from } } },
    "t"
  )
  local buf = vim.fn.bufadd(item.filename)
  vim.fn.bufload(buf)
  if action == "vsplit" or action == "hsplit" then
    vim.cmd(action == "vsplit" and "vsplit" or "split")
  end
  local win = vim.api.nvim_get_current_win()
  vim.bo[buf].buflisted = true
  if vim.api.nvim_win_get_buf(win) ~= buf then
    vim.api.nvim_win_set_buf(win, buf)
  end
  pcall(vim.api.nvim_win_set_cursor, win, { item.lnum, math.max((item.col or 1) - 1, 0) })
  vim.cmd("normal! zv")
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

--- 标题：`<head> <符号名>（条数） · 一行操作提示`。
--- 条数超过内置浮窗一屏时标题不再重复（picker 自己会在标题里带「第几条/共几条」）。
function M.title(head, symbol, total)
  local name = (symbol ~= nil and symbol ~= "") and symbol or gettext.t("符号")
  local text = ("%s %s"):format(head, name)
  if total > 11 then
    return text
  end
  return ("%s（%d/%d） · %s"):format(
    text,
    total,
    total,
    gettext.t("↑↓ 移动 · <CR> 跳转 · <Esc> 关")
  )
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

--- `vim.lsp.buf_request_all` 的回调结果 → 排好序的条目。
--- definition 允许直接回单个 Location（不是列表），引用一定回列表。
function M.collect(results, definition_key)
  local items = {}
  for client_id, response in pairs(results or {}) do
    local client = vim.lsp.get_client_by_id(client_id)
    local locations = response and response.result
    if client ~= nil and locations ~= nil then
      if not vim.islist(locations) then
        locations = { locations }
      end
      for _, location in ipairs(locations) do
        local item = make_item(location, client, definition_key)
        if item ~= nil then
          items[#items + 1] = item
        end
      end
    end
  end
  table.sort(items, sort_items)
  return items
end

--- 浮窗列表：多条结果时用；单条由调用处直接跳。
function M.pick(head, symbol, items, on_choice)
  local picker = require("zedext.picker")
  picker.select(items, {
    prompt = M.title(head, symbol, #items),
    format_item = function(item)
      return item.label
    end,
  }, on_choice)
end

local METHODS = {
  definition = { method = "textDocument/definition", head = "定义", what = "定义" },
  declaration = { method = "textDocument/declaration", head = "声明", what = "声明" },
}

--- `gd` / `gD` 的入口：`kind` 是 `definition` 或 `declaration`。
function M.show(kind)
  local spec = METHODS[kind]
  if spec == nil then
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  if #clients == 0 then
    vim.notify("zedext: " .. gettext.t("这个 buffer 没有 LSP 客户端"), vim.log.levels.WARN)
    return
  end
  local supported = vim.lsp.get_clients({ bufnr = bufnr, method = spec.method })
  if #supported == 0 then
    vim.notify(
      "zedext: "
        .. gettext.t(
          "%s 不支持跳%s",
          clients[1].name or gettext.t("当前 LSP"),
          gettext.t(spec.what)
        ),
      vim.log.levels.WARN
    )
    return
  end

  local symbol = vim.fn.expand("<cword>")
  local win = vim.api.nvim_get_current_win()
  vim.lsp.buf_request_all(bufnr, spec.method, function(client)
    return vim.lsp.util.make_position_params(win, client.offset_encoding)
  end, function(results)
    local items = M.collect(results)
    if #items == 0 then
      vim.notify(
        "zedext: "
          .. gettext.t(
            "%s 找不到%s（多半是索引还没建完：等一下再试，或 :LspInfo 看语言服务器状态）",
            symbol ~= "" and symbol or gettext.t("光标下的符号"),
            gettext.t(spec.what)
          ),
        vim.log.levels.INFO
      )
      return
    end
    if #items == 1 then
      M.jump(items[1])
      return
    end
    M.pick(gettext.tc("float-title", spec.head), symbol, items, function(choice, action)
      if choice ~= nil then
        M.jump(choice, action)
      end
    end)
  end)
end

return M
