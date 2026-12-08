--- 扩展自带的 snippet：加载 / 按 filetype 过滤（带缓存）/ `<Tab>` 展开 / `:ZedExt snippets`。
---
--- 数据来自 `plugin list --json` 的 `snippets`（已装扩展里真实存在的文件绝对路径）。
--- 文件是 VSCode 风格 `{ "<名字>": { prefix, body, description } }`，文件名 stem 是
--- **Zed 语言名**（`vue.js.json` / `typescript.json`），不是 Neovim filetype。
local gettext = require("zedext.gettext")

local M = {}

--- stem（Zed 语言名）→ Neovim filetype；表里没有的 stem 只做「与 filetype 完全相等」的匹配。
M.ALIASES = {
  ["vue.js"] = { "vue" },
  javascript = { "javascript", "javascriptreact" },
  typescript = { "typescript", "typescriptreact" },
  ["shell script"] = { "sh" },
  ["c++"] = { "cpp" },
  ["c#"] = { "cs" },
}

--- filetype → 条目列表。`list_extensions()` 会 spawn CLI，按键路径上不能每次都调。
local cache = {}

--- 本次 setup 的配置；没调 setup 直接 require 时也给默认值（测试与脚本会用）。
local options = { enabled = true, keys = { expand = "<Tab>" } }

local AUGROUP = "zedext_snippets"

local function notify(message, level)
  vim.notify("zedext: " .. message, level)
end

local function stem_matches(stem, filetype)
  local aliases = M.ALIASES[stem]
  if aliases ~= nil then
    return vim.tbl_contains(aliases, filetype)
  end
  return stem == filetype
end

--- 读一个 snippet 文件；坏文件 / 坏条目都跳过（不 notify，装扩展不是用户写的代码）。
local function load_file(path)
  local entries = {}
  if vim.fn.filereadable(path) ~= 1 then
    return entries
  end
  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(decoded) ~= "table" then
    return entries
  end
  for name, spec in pairs(decoded) do
    if type(name) == "string" and type(spec) == "table" and type(spec.prefix) == "string" then
      local body = spec.body
      if type(body) == "table" then
        body = table.concat(body, "\n")
      end
      if type(body) == "string" and body ~= "" then
        entries[#entries + 1] = {
          name = name,
          prefix = spec.prefix,
          body = body,
          description = type(spec.description) == "string" and spec.description or "",
          path = path,
        }
      end
    end
  end
  return entries
end

--- 当前 filetype 可用的 snippet（按 name 排序：同 prefix 时取第一条要稳定）。
function M.for_filetype(filetype)
  if type(filetype) ~= "string" or filetype == "" then
    return {}
  end
  local cached = cache[filetype]
  if cached ~= nil then
    return cached
  end
  local entries = {}
  local extensions = require("zedext").list_extensions()
  for _, ext in ipairs(extensions or {}) do
    for _, path in ipairs(ext.snippets or {}) do
      if type(path) == "string" then
        local stem = vim.fs.basename(path):gsub("%.json$", "")
        if stem_matches(stem, filetype) then
          vim.list_extend(entries, load_file(path))
        end
      end
    end
  end
  table.sort(entries, function(a, b)
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.prefix < b.prefix
  end)
  cache[filetype] = entries
  return entries
end

--- 清空缓存（装过 / 更新过扩展后重读）。
function M.clear()
  cache = {}
  return M
end

--- 光标前紧邻的词（`[%w_]+`）精确等于某条 prefix 时，删掉已输入的词再展开，返回 true。
function M.expand_at_cursor()
  local line = vim.api.nvim_get_current_line()
  local column = vim.api.nvim_win_get_cursor(0)[2]
  -- 插入模式光标在字符之间（行尾时列 = 行长）；normal 模式光标停在字符上，把该字符
  -- 也算进「光标前」才拿得到同一个词（测试与脚本会在 normal 模式直接调这里）。
  if vim.fn.mode():sub(1, 1) ~= "i" then
    column = column + 1
  end
  column = math.min(column, #line)
  local word = line:sub(1, column):match("([%w_]+)$")
  if word == nil then
    return false
  end
  for _, item in ipairs(M.for_filetype(vim.bo.filetype)) do
    if item.prefix == word then
      -- vim.snippet.expand 只往光标处插，不会替你删掉已输入的前缀。
      -- 行号必须取当前行：写死 0/1 会去改第一行——前文比起点短就 E5113，
      -- 够长则静默删掉第一行的字符而片段插在别处。
      local row = vim.fn.line(".") - 1
      local start = column - #word
      if start >= 0 then
        vim.api.nvim_buf_set_text(0, row, start, row, column, { "" })
        vim.api.nvim_win_set_cursor(0, { row + 1, start })
      end
      vim.snippet.expand(item.body)
      return true
    end
  end
  return false
end

--- `:ZedExt snippets`：列出当前 buffer 的片段，选中即展开。
function M.pick()
  if not options.enabled then
    notify(
      gettext.t("snippet 已关闭（setup({ snippets = false }) 后不展开）"),
      vim.log.levels.INFO
    )
    return
  end
  local filetype = vim.bo.filetype
  local entries = M.for_filetype(filetype)
  if #entries == 0 then
    notify(
      gettext.t(
        "当前 buffer（ft=%s）没有可用 snippet：装一个带 snippets 的扩展（:ZedExt 安装窗口的 snippets 栏）再来",
        filetype ~= "" and filetype or gettext.t("空")
      ),
      vim.log.levels.INFO
    )
    return
  end
  require("zedext.picker").select(entries, {
    prompt = "zedext snippets",
    format_item = function(item)
      local suffix = item.description ~= "" and (" — " .. item.description) or ""
      return ("%s  %s%s"):format(item.prefix, item.name, suffix)
    end,
  }, function(choice)
    if choice ~= nil then
      vim.snippet.expand(choice.body)
    end
  end)
end

--- 重建映射与 FileType autocmd 前先摘掉上一轮的 buffer-local 映射。
local function detach_all()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local lhs = vim.b[bufnr].zedext_snippets_key
    if lhs ~= nil then
      pcall(vim.keymap.del, "i", lhs, { buffer = bufnr })
      vim.b[bufnr].zedext_snippets_key = nil
    end
  end
end

--- 只在该 buffer 真有可用 snippet 时建 `<Tab>` 映射（没片段就不碰 Tab）。
local function attach(bufnr)
  if not options.enabled or vim.b[bufnr].zedext_snippets_key ~= nil then
    return
  end
  local filetype = vim.bo[bufnr].filetype
  if filetype == "" or #M.for_filetype(filetype) == 0 then
    return
  end
  local lhs = options.keys.expand
  -- 不用 expr 映射：expr 回调处在 textlock 里（E565 不能改文本），删前缀会失败。
  -- 非 expr 回调里改完文本；不匹配时用 noremap 的 feedkeys 把原键放行（否则会转回自己）。
  vim.keymap.set("i", lhs, function()
    -- 补全菜单开着时不抢 Tab。
    if vim.fn.pumvisible() == 0 and M.expand_at_cursor() then
      return
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "n", false)
  end, { buffer = bufnr, desc = gettext.t("zedext: 展开 snippet") })
  vim.b[bufnr].zedext_snippets_key = lhs
end

--- setup() 里调用。cfg 就是 options.snippets：false 整组关，表可改 keys.expand。
function M.setup(cfg)
  -- 注意先判 false 再兜底：`cfg or {}` 会把 false 变成 {}，开关就失效了。
  if cfg == false then
    options = { enabled = false, keys = { expand = "<Tab>" } }
  else
    cfg = cfg or {}
    options = {
      enabled = cfg.enabled ~= false,
      keys = cfg.keys or { expand = "<Tab>" },
    }
    options.keys.expand = options.keys.expand or "<Tab>"
  end
  -- 幂等：重复 setup 先清组与已建映射，再按新配置重建。
  vim.api.nvim_create_augroup(AUGROUP, { clear = true })
  detach_all()
  if not options.enabled then
    return
  end
  vim.api.nvim_create_autocmd("FileType", {
    group = AUGROUP,
    desc = gettext.t("zedext: 有可用 snippet 的 buffer 建 <Tab> 展开映射"),
    callback = function(args)
      attach(args.buf)
    end,
  })
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      attach(bufnr)
    end
  end
end

return M
