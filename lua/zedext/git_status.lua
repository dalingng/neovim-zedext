--- `:ZedExt git status`：变更文件列表（只读，没有任何 stage / commit 入口）。
---
--- 数据全来自 `zedext.git`（#83）：`M.status(cwd)` 给出 `{ path, status, staged }`，
--- 这里只做「排版 + 交给 picker + 打开文件」。前缀照 git 的习惯：`M` 修改、`A` 新增、
--- `D` 删除、`R` 重命名、`U` 冲突、`?` 未跟踪；已暂存的条目补一句「（已暂存）」。
local gettext = require("zedext.gettext")

local M = {}

local function git()
  local ok, mod = pcall(require, "zedext.git")
  if ok and type(mod) == "table" then
    return mod
  end
  return nil
end

--- 相对仓库根的路径 → 绝对路径。
local function absolute(root, path)
  if root == nil or path == nil then
    return path
  end
  return vim.fs.joinpath(root, path)
end

--- `git.status()` 的条目 → picker 条目（纯函数，测试直接断言）。
--- 带上 `filename` / `lnum` 是为了让内置浮窗给预览与 `<C-v>` / `<C-x>` 分屏。
function M.items(entries, root)
  local items = {}
  for _, entry in ipairs(entries or {}) do
    local mark = tostring(entry.status or "?")
    local label = ("%s  %s"):format(mark, entry.path or "")
    if entry.staged == true then
      label = label .. gettext.t("（已暂存）")
    end
    items[#items + 1] = {
      path = entry.path,
      status = mark,
      staged = entry.staged == true,
      label = label,
      filename = absolute(root, entry.path),
      lnum = 1,
    }
  end
  table.sort(items, function(a, b)
    return (a.path or "") < (b.path or "")
  end)
  return items
end

--- 打开一条变更文件。action 只在内置浮窗上给（"vsplit" / "hsplit"）。
function M.open_file(item, action)
  if item == nil or item.filename == nil then
    return
  end
  local target = vim.fn.fnameescape(item.filename)
  if action == "vsplit" then
    vim.cmd("vsplit " .. target)
  elseif action == "hsplit" then
    vim.cmd("split " .. target)
  else
    vim.cmd("edit " .. target)
  end
end

--- 列变更文件。返回 `{ backend, handle, items }`；没有仓库 / 没有变更时返回 nil。
--- 返回句柄是给测试驱动用的（真机上是键盘驱动浮窗）。
function M.open()
  local mod = git()
  if mod == nil then
    return nil
  end
  local root = mod.repo_root(0) or mod.repo_root(vim.fn.bufnr())
  if root == nil then
    vim.notify(
      "zedext: " .. gettext.t("当前目录不是 git 仓库，没有变更可看"),
      vim.log.levels.WARN
    )
    return nil
  end
  -- #83 的 status 是缓存值（由 BufWritePost 之类的刷新喂）。显式打开列表时丢掉这一项，
  -- 让它在打开的那一刻现算——否则外部 `git add` / `git commit` 之后看到的还是旧列表。
  if type(mod.status_cache) == "table" then
    mod.status_cache[root] = nil
  end
  local entries = mod.status(root)
  if entries == nil then
    -- nil 有两种来源：git 集成被关（git.enabled = false / setup({ git = false })）或本机没装 git。
    -- 绝不能把它当成「工作区干净」——那是硬错话术。
    vim.notify(
      "zedext: "
        .. gettext.t(
          "读不到 git 状态——git 集成已关闭（setup({ git = false })）或本机没有 git"
        ),
      vim.log.levels.WARN
    )
    return nil
  end
  local items = M.items(entries, root)
  if #items == 0 then
    vim.notify("zedext: " .. gettext.t("工作区干净，没有变更文件"), vim.log.levels.INFO)
    return nil
  end
  local backend, handle = require("zedext.picker").select(items, {
    prompt = gettext.t("git 变更"),
    format_item = function(item)
      return item.label
    end,
  }, function(choice, action)
    M.open_file(choice, action)
  end)
  return { backend = backend, handle = handle, items = items, root = root }
end

--- `:ZedExt git <sub>`：目前只有 status。
function M.command(arg)
  local sub = arg ~= nil and vim.trim(arg) or ""
  if sub == "" or sub == "status" then
    M.open()
    return
  end
  vim.notify("zedext: " .. gettext.t("只支持 :ZedExt git status"), vim.log.levels.WARN)
end

return M
