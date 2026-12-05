# zedext.nvim

用 Neovim 当 UI、把 [Zed](https://zed.dev) 的**语言类扩展**翻译成 Neovim 原生 LSP 配置的插件。
配套一个一次性 CLI `zdext`：下载扩展、校验、解包、解析出 LSP 启动命令；**不跑常驻服务**。

> **状态：阶段 1（外壳 + 真实下载 + LSP 映射壳）。**
> 真实 wasmtime 宿主尚未实现，`zdext resolve` 现在恒返回 `host_not_implemented`（退出码 3）。
> `support.toml` 里的条目全部是 `pending`（未跑完准入），**不构成"已支持"承诺**。

## 组成

| 部分 | 作用 |
|---|---|
| Lua 插件 | `:ZedExt` 白名单列表、安装/启用/停用、写 `vim.lsp.config` / `vim.lsp.enable` |
| `zdext` CLI | `list` / `install` / `resolve` / `verify`，每次调用起停 |
| `support.toml` | 白名单：只收我们逐个测过的语言类扩展 |

## 安装

```lua
{
  "you/zedext.nvim",
  config = function()
    require("zedext").setup({
      -- bin 默认按顺序探测 <插件>/bin/zdext、<插件>/target/release/zdext
      bin = nil,
      -- 默认 stdpath("data")/zedext
      data_dir = nil,
      -- 与已有配置撞车时：warn | skip | force
      conflict = "warn",
      lsp_autostart = true,
    })
  end,
}
```

CLI 需自行放在 `bin/zdext` 或用 `setup({ bin = "..." })` 指定（预编译分发包属于发布阶段的事）。

Neovim 最低版本 **0.11**（`vim.lsp.config` / `vim.lsp.enable` 起点）。

## 使用

- `:ZedExt` — 打开白名单列表，选择扩展后可以「安装 / 更新」或「启用 / 停用」。
- `:checkhealth zedext` — CLI 是否可执行、data_dir、已启用列表、依赖的 LSP 是否在 PATH。
- Lua API：`require("zedext").install(id)`、`.enable(id)`、`.disable(id)`、`.list_extensions()`。

## CLI

```text
zdext list [--json]                                   # 白名单（id/name/version/status）
zdext install <id> [--data-dir P]                     # 下载 + sha256 校验 + 解包
zdext resolve <id> --worktree <root> [--json]         # 解析 LSP 命令（阶段 1 恒失败）
zdext verify <id> [--worktree P] [--data-dir P]       # 准入自检：LSP 二进制 + 宿主解析
```

`install` 时若 `support.toml` 的 `archive_sha256` 为空，只打印实测 sha256 并以 0 退出（供回填），
回填后重跑才会解包到 `<data_dir>/extensions/<id>/<version>/`。

### 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 用法错误 / 扩展不在白名单 / 内嵌白名单损坏 |
| 3 | ABI 不支持 / 宿主未实现 / wasm 失败 |
| 4 | 下载失败 / sha256 不符 / 解包失败 / 安装缺失 |
| 5 | 扩展要求宿主自动下载 LSP（第一版不支持） |
| 6 | LSP 二进制不在 PATH |

### resolve 的 JSON schema

成功：

```json
{ "id": "emmylua", "command": ["emmylua_ls"], "env": {}, "init_options": {}, "settings": {} }
```

失败：

```json
{ "error": "host_not_implemented" }
{ "error": "unsupported_abi", "got": "0.9.0", "supported": ["0.8.0"] }
{ "error": "requires_download", "import": "download_file" }
{ "error": "lsp_missing", "binary": "zls", "hint": "..." }
{ "error": "host_failed", "message": "..." }
```

## 白名单

`support.toml` 由仓库维护，不跟随上游 registry 自动收。字段与准入门槛见设计文档。
准入必须同时满足：`zdext verify` 通过、LSP 能起、补全/诊断有真实响应、filetype 映射正确、退出无残留。
第一版只收语言类扩展；主题、grammar、DAP、MCP/slash command 一律不收。

## 已知限制（阶段 1）

- **宿主未实现**：`resolve` 恒 `host_not_implemented`；`support.toml` 全部 `pending`，不对外宣称支持。
- 不自动下载 LSP：扩展要求宿主下载 LSP 时第一版不支持，用户需自备并确保在 PATH。
- 不做主题转换、grammar 编译、DAP、MCP、slash command。
- 与 nvim-lspconfig 撞车只提示、不自动禁用；用户已有 `vim.lsp.config["zedext-<id>"]` 时默认不覆盖。

## 开发

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
luacheck lua plugin tests/lua
stylua --check lua plugin tests/lua
nvim --headless -u NONE -l tests/lua/run.lua
```
