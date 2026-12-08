--- 只注册 :ZedExt 命令；业务逻辑在 lua/zedext/*.lua。
if vim.g.loaded_zedext then
  return
end
vim.g.loaded_zedext = 1

vim.api.nvim_create_user_command("ZedExt", function(args)
  local sub, rest = args.args:match("^(%S+)%s*(.*)$")
  if sub == "refresh" then
    require("zedext").refresh()
    return
  end
  if sub == "info" then
    require("zedext.info").show()
    return
  end
  if sub == "colors" then
    require("zedext.colors").command(rest ~= "" and rest or nil)
    return
  end
  if sub == "snippets" then
    require("zedext.snippets").pick()
    return
  end
  -- `:ZedExt cli`：启动时没自举成功的话，手动再问一次装法（下载 / 本地编译）
  if sub == "cli" then
    require("zedext.cli_install").command()
    return
  end
  -- `:ZedExt git` 的两个子命令分属两个模块：status 看变更文件，diff 看本文件与 HEAD 的改动
  if sub == "git" then
    local action = rest:match("^(%S*)") or ""
    if action == "diff" then
      require("zedext.git_view").command(rest)
    elseif action == "" or action == "status" then
      require("zedext.git_status").command(rest)
    else
      vim.notify(
        "zedext: `:ZedExt git` 只支持 `status`（看变更文件）与 `diff [path]`（看本文件与 HEAD 的改动）",
        vim.log.levels.WARN
      )
    end
    return
  end
  -- `:ZedExt` 与 `:ZedExt install` 都开安装窗口（分类 / 输入过滤 / 已装筛选）
  require("zedext.install_window").open()
end, {
  desc = "Zed 扩展安装窗口：分类页签 / 输入过滤 / 已装筛选（:ZedExt refresh 清解析缓存，"
    .. ":ZedExt info 看当前 buffer 的语言状态，:ZedExt colors 用 Zed 主题配色，"
    .. ":ZedExt snippets 展开扩展自带的代码片段，:ZedExt git status 看变更文件，"
    .. ":ZedExt git diff [path] 看本文件与 HEAD 的改动，:ZedExt cli 手动装 CLI）",
  nargs = "?",
  complete = function()
    return { "install", "refresh", "info", "colors", "snippets", "git", "cli" }
  end,
})
