--- 只注册 :ZedExt 命令；业务逻辑在 lua/zedext/init.lua。
if vim.g.loaded_zedext then
  return
end
vim.g.loaded_zedext = 1

vim.api.nvim_create_user_command("ZedExt", function(args)
  if args.args == "refresh" then
    require("zedext").refresh()
    return
  end
  require("zedext.list").pick()
end, {
  desc = "Zed 扩展白名单：安装 / 启用 / 停用（:ZedExt refresh 清解析缓存）",
  nargs = "?",
  complete = function()
    return { "refresh" }
  end,
})
