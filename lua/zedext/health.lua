--- :checkhealth zedext
local M = {}

function M.check()
  local health = vim.health
  local config = require("zedext.config")
  local opts = config.ensure()
  local zedext = require("zedext")

  health.start("zedext")

  if opts.bin and vim.fn.executable(opts.bin) == 1 then
    local r = zedext.run_cli({ "--version" })
    if r.code == 0 then
      health.ok(("zedext 可执行：%s（%s）"):format(opts.bin, vim.trim(r.stdout)))
    else
      health.error(
        ("zedext 无法运行：%s"):format(opts.bin),
        { "退出码 " .. tostring(r.code) }
      )
    end
  else
    health.error("找不到 zedext CLI（插件 bin/、target/release、PATH 里都没有）", {
      "用 install.sh 装到 PATH 里的目录，如 ~/.local/bin（在 PATH 里就会被找到）",
      "开发时 cargo build --release 后拷到 <插件目录>/bin/",
      "或 setup({ bin = ... }) 显式指定",
    })
  end

  health.info("data_dir: " .. opts.data_dir)
  health.info(("conflict=%s, lsp_autostart=%s"):format(opts.conflict, tostring(opts.lsp_autostart)))

  local enabled = {}
  for id in pairs(zedext.read_enabled()) do
    enabled[#enabled + 1] = id
  end
  table.sort(enabled)
  if #enabled == 0 then
    health.info("已启用扩展：无")
  else
    health.info("已启用扩展：" .. table.concat(enabled, ", "))
  end

  local extensions = zedext.list_extensions()
  if not extensions then
    health.warn("无法读取扩展清单（CLI 不可用）")
    return
  end
  for _, ext in ipairs(extensions) do
    if ext.needs_lsp_binary then
      if vim.fn.executable(ext.needs_lsp_binary) == 1 then
        health.ok(("%s 依赖的 LSP 已找到：%s"):format(ext.id, ext.needs_lsp_binary))
      else
        health.warn(
          ("%s 依赖的 LSP 不在 PATH：%s"):format(ext.id, ext.needs_lsp_binary),
          { "第一版不支持自动下载 LSP，请手动安装后 :checkhealth 复查" }
        )
      end
    end
  end
end

return M
