--- `:ZedExt info`：一行说清当前 buffer 的语言状态（谁在管这个文件）。
local gettext = require("zedext.gettext")

local M = {}

--- 当前 buffer 命中的已装扩展 id。
--- 优先看已经 attach 上来的客户端；没有就看启用过的扩展里谁声明了这个 filetype
--- （配置在、buffer 没接上时也能看出来）。
local function extension_id(filetype, clients)
  for _, client in ipairs(clients) do
    local id = client.name:match("^zedext%-(.+)$")
    if id then
      return id, "attached"
    end
  end
  local ok, enabled = pcall(function()
    return require("zedext").read_enabled()
  end)
  if not ok or type(enabled) ~= "table" then
    return nil
  end
  for id in pairs(enabled) do
    local cfg = vim.lsp.config["zedext-" .. id]
    if
      cfg ~= nil
      and type(cfg.filetypes) == "table"
      and vim.tbl_contains(cfg.filetypes, filetype)
    then
      return id, "configured"
    end
  end
  return nil
end

--- 一行状态文本（不含 `zedext: ` 前缀），方便测试直接断言。
function M.line(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local filetype = vim.bo[bufnr].filetype
  local clients = vim.lsp.get_clients({ bufnr = bufnr })

  local names = {}
  for _, client in ipairs(clients) do
    names[#names + 1] = client.name
  end
  table.sort(names)

  local id, how = extension_id(filetype, clients)
  local extension
  if id == nil then
    extension = "-"
  elseif how == "attached" then
    extension = "zedext-" .. id
  else
    extension = gettext.t("zedext-%s（已启用，未 attach）", id)
  end

  local parts = {
    ("ft=%s"):format(filetype == "" and gettext.t("（空）") or filetype),
    gettext.t("扩展: ") .. extension,
    "LSP: " .. (#names > 0 and table.concat(names, ", ") or "-"),
  }
  local hint = require("zedext.native").hint(filetype)
  if hint ~= nil then
    parts[#parts + 1] = gettext.t("原生预设: ") .. hint
  end
  if filetype == "" then
    parts[#parts + 1] =
      gettext.t("（filetype 还是空的：:set filetype=go 或等 filetype 检测跑完）")
  end
  return table.concat(parts, " · ")
end

--- `:ZedExt info` 的实现。
function M.show(bufnr)
  vim.notify("zedext: " .. M.line(bufnr), vim.log.levels.INFO)
end

return M
