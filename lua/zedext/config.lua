--- zedext 配置：默认值、路径探测与合并。
local M = {}

M.defaults = {
  --- zdext CLI 路径；nil 时按插件 bin/ → target/release 顺序探测。
  bin = nil,
  --- 扩展安装根目录；nil 时用 stdpath('data')/zedext。
  data_dir = nil,
  --- 与已有配置撞车时：warn | skip | force。
  conflict = "warn",
  --- 启用后是否 vim.lsp.enable 自动起 LSP。
  lsp_autostart = true,
}

M.options = nil

--- 仓库根：本文件位于 <root>/lua/zedext/config.lua。
function M.plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  local dir = vim.fs.dirname(source)
  return vim.fs.dirname(vim.fs.dirname(dir))
end

function M.find_bin()
  local root = M.plugin_root()
  local candidates = {
    vim.fs.joinpath(root, "bin", "zdext"),
    vim.fs.joinpath(root, "target", "release", "zdext"),
  }
  for _, path in ipairs(candidates) do
    if vim.fn.executable(path) == 1 then
      return path
    end
  end
  return nil
end

--- 幂等：重复调用只合并传入项。
function M.setup(opts)
  opts = opts or {}
  local merged = vim.tbl_deep_extend("force", M.defaults, opts)
  if merged.data_dir == nil then
    merged.data_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "zedext")
  end
  if merged.bin == nil then
    merged.bin = M.find_bin()
  end
  M.options = merged
  return M.options
end

--- 未调用 setup 时也能工作（health、直接 require 的脚本）。
function M.ensure()
  if M.options == nil then
    M.setup({})
  end
  return M.options
end

return M
