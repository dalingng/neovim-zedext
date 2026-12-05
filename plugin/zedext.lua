--- 只注册 :ZedExt 命令；业务逻辑在 lua/zedext/init.lua。
if vim.g.loaded_zedext then
  return
end
vim.g.loaded_zedext = 1

vim.api.nvim_create_user_command("ZedExt", function()
  require("zedext.list").pick()
end, {
  desc = "Zed 扩展白名单：安装 / 启用 / 停用",
})
