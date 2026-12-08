--- `:ZedExt` 命令本身的注册：只做子命令分派，业务逻辑都落在各自模块。
--- 单独一个文件是为了能重建：`:ZedExt lang` 切完语言要连命令的 desc 一起换掉。
local gettext = require("zedext.gettext")

local M = {}

--- 注册（重复调用等于覆盖，desc 按当前语言重算）。
function M.create()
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
    -- `:ZedExt lang`：不带参数打印当前语言；带 auto|zh|en 切换并重建键位
    if sub == "lang" then
      gettext.command(rest)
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
          "zedext: "
            .. gettext.t(
              "`:ZedExt git` 只支持 `status`（看变更文件）与 `diff [path]`（看本文件与 HEAD 的改动）"
            ),
          vim.log.levels.WARN
        )
      end
      return
    end
    -- `:ZedExt` 与 `:ZedExt install` 都开安装窗口（分类 / 输入过滤 / 已装筛选）
    require("zedext.install_window").open()
  end, {
    desc = gettext.t(
      "Zed 扩展安装窗口：分类页签 / 输入过滤 / 已装筛选（:ZedExt refresh 清解析缓存，"
        .. ":ZedExt info 看当前 buffer 的语言状态，:ZedExt colors 用 Zed 主题配色，"
        .. ":ZedExt snippets 展开扩展自带的代码片段，:ZedExt git status 看变更文件，"
        .. ":ZedExt git diff [path] 看本文件与 HEAD 的改动，:ZedExt cli 手动装 CLI，"
        .. ":ZedExt lang 切中英）"
    ),
    nargs = "?",
    complete = function()
      return { "install", "refresh", "info", "colors", "snippets", "git", "cli", "lang" }
    end,
  })
end

return M
