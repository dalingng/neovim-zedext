--- 只注册 :ZedExt 命令；业务逻辑在 lua/zedext/*.lua。
if vim.g.loaded_zedext then
  return
end
vim.g.loaded_zedext = 1

require("zedext.command").create()
