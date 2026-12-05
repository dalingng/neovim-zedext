# zedext.nvim

用 Neovim 当 UI、把 [Zed](https://zed.dev) 的**语言类扩展**翻译成 Neovim 原生 LSP 配置的插件。
配套一个一次性 CLI `zdext`：下载扩展、校验、解包、用自研 wasmtime 宿主解析出 LSP 启动命令；
**不跑常驻服务**。

> **状态：阶段 2（真实 wasmtime 宿主，只做 0.6.0 世界）。**
> 支持扩展声明 ABI **0.6.0–0.7.0**（生态里 0.7.0 占约 59%，两者合计约 68%）；
> 其它版本明确返回 `unsupported_abi`（退出码 3）。只有 `status = "supported"` 的条目算验证过，
> 其余 `pending` 不构成"已支持"承诺。

## 能覆盖哪些语言，覆盖不了哪些

Zed 把语言支持分成两类，这个切面决定了本插件的能力边界：

- **Zed 原生内置**（LSP 由 Zed 自己调，走 `crates/languages/src/` 的 Rust 代码，**不经扩展**）：
  Bash、C、C++、CSS、Diff、Env、Go、JavaScript、JSON、Markdown、Python、Rust、Tailwind CSS、
  TypeScript、YAML。来源：[zed.dev/docs/languages](https://zed.dev/docs/languages.md) 里带
  `*` 标记的条目。
- **marketplace 扩展形式的语言支持**（本插件能翻译的）：PHP、Java、Kotlin、Zig、Lua、Swift、
  C#、Dart、Elixir、Haskell、Ruby、Scala、Nix、Terraform、Dockerfile、TOML 等。

所以：

- **主流语言请直接用 nvim-lspconfig**。Rust/Go/Python/TS 在 marketplace 里根本没有对应的
  语言服务器扩展（`api.zed.dev/extensions/rust` 直接返回空数组），装上本插件也变不出来。
- 本插件吃的是**长尾语言扩展**——那些社区用 `zed_extension_api` 写、把 LSP 包装成 Zed 扩展的
  语言。`toml` 能成，正因为 TOML 不在原生列表里。

## 组成

| 部分 | 作用 |
|---|---|
| Lua 插件 | `:ZedExt` 白名单列表、安装/启用/停用、写 `vim.lsp.config` / `vim.lsp.enable` |
| `zdext` CLI | `list` / `install` / `resolve` / `verify`，每次调用起停 |
| `crates/host` | wasmtime 组件宿主：实例化扩展 wasm、实现 0.6.0 世界的全部 import、取 LSP 命令 |
| `support.toml` | 白名单：只收我们逐个测过的语言类扩展 |

## 安装

需要两样东西：**Lua 插件** + **`zdext` CLI 二进制**。

1. **下载 CLI**：从本仓库的 Releases 页取对应平台的预编译包（`zdext-<version>-<target>.tar.gz`，
   Windows 是 `.zip`），解出 `zdext`/`zdext.exe`，放到插件目录的 `bin/` 下：

   ```sh
   # 以 x86_64 Linux 为例（<version> 是 tag 去掉开头的 v）
   curl -fsSLO https://github.com/<owner>/<repo>/releases/download/v<version>/zdext-<version>-x86_64-unknown-linux-gnu.tar.gz
   tar -xzf zdext-<version>-x86_64-unknown-linux-gnu.tar.gz -C <插件目录>/bin/
   ```

   同一 release 会附 `sha256sums.txt`，可校验后再用：

   ```sh
   sha256sum -c sha256sums.txt        # macOS：shasum -a 256 -c sha256sums.txt
   ```

   支持的产物：`x86_64-unknown-linux-gnu`、`aarch64-unknown-linux-gnu`、`x86_64-apple-darwin`、
   `aarch64-apple-darwin`、`x86_64-pc-windows-msvc`。

   Linux 预编译包要求 **glibc ≥ 2.35**（在 `ubuntu-22.04` runner 上构建；本机对
   `x86_64-unknown-linux-gnu` 目标的产物实测最高符号版本为 `GLIBC_2.34`，CI 构建后以实际产物为准）。
   需要更老的发行版下界（例如 glibc 2.17）请走下面的源码构建——本版**不提供 musl 静态二进制**。

2. **配置插件**：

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
         -- 打开文件时按 filetype 自动启用匹配的白名单扩展
         auto_enable = true,
       })
     end,
   }
   ```

   CLI 放在 `<插件>/bin/zdext` 即可被自动探测；装在别处就 `setup({ bin = "/path/to/zdext" })`。
   Neovim 最低版本 **0.11**（`vim.lsp.config` / `vim.lsp.enable` 起点）。

3. **从源码构建（备选）**：没有对应平台的预编译包时：

   ```sh
   cargo build --release -p zedext-cli
   mkdir -p bin && cp target/release/zdext bin/
   ```

## 使用

- `:ZedExt` — 打开白名单列表，选择扩展后可以「安装 / 更新」或「启用 / 停用」。
- `:ZedExt refresh` — 清空已解析结果缓存（装好 LSP 或更新扩展后重解析用）。
- `:checkhealth zedext` — CLI 是否可执行、data_dir、已启用列表、依赖的 LSP 是否在 PATH。
- Lua API：`require("zedext").install(id)`、`.enable(id, { settings = ... })`、`.disable(id)`、
  `.list_extensions()`、`.resolve(id, worktree)`、`.refresh()`、`.explain_error(err, ext)`。
- `enable(id)` 会对**已经打开**的匹配缓冲区立即 attach：启动时启用或开 nvim 后手动启用，
  都不需要再 `:e` 一次。
- `root_dir` 按 buffer 找根：从文件所在目录向上找 `.git` / `Cargo.toml` / `composer.json` /
  `Gemfile` / `package.json`，找不到就退到文件所在目录，最后才是 cwd；`enable` 时的 resolve
  用同一个找根函数（当前 buffer）。跨目录打开的文件不会被 LSP 判成 excluded。

## 自动启用（按文件类型）

装好并用 `:ZedExt` 启用扩展后，不需要每次手动开：`setup()` 会装一个 `FileType` autocmd，
**打开文件时**才按白名单里 `supported` 扩展声明的 `filetypes` 解析并启用对应语言，启动阶段
不再全量 spawn 子进程。

- 每个扩展每会话**最多解析一次**（成功或失败都记账，不会每开一个文件都 spawn）；
  失败只提示一次，装好 LSP 后 `:ZedExt refresh`（或 `<leader>zr`）可重试。
- 没有扩展认领的 filetype（`text` / `markdown` 等）**一个子进程都不起**；`pending` /
  `rejected` 的扩展不会被自动启用。
- 完全关闭：`setup({ auto_enable = false })`；手动在 `:ZedExt` 里启用/停用的路径不受影响。

## 键位

`setup()` 会建三条默认键位（都带 `desc`，`maparg` 可查）：

| 键位 | 动作 |
|---|---|
| `<leader>zx` | 扩展列表：安装 / 启用 / 停用（`:ZedExt`） |
| `<leader>zr` | 清空解析缓存（`:ZedExt refresh`） |
| `<leader>zh` | `:checkhealth zedext` |

关闭全部：`require("zedext").setup({ keymaps = false })`；只关一条或改一条：

```lua
require("zedext").setup({
  keymaps = {
    ["<leader>zx"] = { rhs = "<cmd>ZedExt<cr>", desc = "zedext: 扩展列表" },
    ["<leader>zr"] = false, -- 这条不要
  },
})
```

键位只在 `setup()` 里建（重复 `setup` 幂等），`plugin/` 加载时不会覆盖用户自己的映射。

## CLI

```text
zdext list [--json]                                   # 白名单（id/name/version/status）
zdext install <id> [--data-dir P]                     # 下载 + sha256 校验 + 解包
zdext resolve <id> --worktree <root> [--json] [--settings J]  # 真实实例化扩展，取 LSP 命令
zdext verify <id> [--worktree P] [--data-dir P]       # 准入自检：LSP 二进制 + 宿主解析
```

`install` 时若 `support.toml` 的 `archive_sha256` 为空，只打印实测 sha256 并以 0 退出（供回填），
回填后重跑才会解包到 `<data_dir>/extensions/<id>/<version>/`。

`resolve --settings` 传用户 LSP settings（内联 JSON 或 `@<文件>`，默认 `{}`），宿主把它当成扩展
`get-settings` 的答案，扩展再拼进自己的 `workspace_configuration`：`category = "lsp"` 时回 Zed
`LspSettings` 形状（取 `lsp.<server>.{binary, initialization_options, settings}`；没有 `lsp.<server>`
就按 Neovim 形状把 `"<server>": {…}` 包成 `{"settings": {…}}`），其它 category 按 `.` 分段在 JSON
里取值，缺 key 回 `{}`。Lua 侧 `enable(id, { settings = … })` 走同一条路，并把用户 settings 深合并
覆盖扩展模板。

### 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 用法错误 / 扩展不在白名单 / 内嵌白名单损坏 |
| 3 | ABI 不支持 / wasm 实例化或调用失败 |
| 4 | 下载失败 / sha256 不符 / 解包失败 / 安装缺失 |
| 5 | 扩展要求宿主自动下载 LSP（第一版不支持） |
| 6 | LSP 二进制不在 PATH |

### resolve 的 JSON schema

成功（`command` 与 `args` 分开，`env` 是有序的 `[key, value]` 列表）：

```json
{
  "id": "emmylua",
  "command": "/home/me/.local/bin/emmylua_ls",
  "args": [],
  "env": [["PATH", "/home/me/.local/bin:/usr/bin"], ["HOME", "/home/me"]],
  "init_options": { "...": "..." },
  "workspace_configuration": { "...": "..." },
  "abi": "0.7.0",
  "extension": { "id": "emmylua", "version": "0.20.2" }
}
```

失败：

```json
{ "error": "unsupported_abi", "got": "0.0.6", "supported": ["0.6.0-0.7.0"] }
{ "error": "requires_download", "import": "github.latest-github-release" }
{ "error": "lsp_missing", "binary": "zls", "hint": "..." }
{ "error": "host_failed", "message": "..." }
```

Lua 侧把 `command + args` 拼成 `vim.lsp.config.cmd`，`env` 列表转成 map，
`workspace_configuration` 映射到 `settings`。

## 宿主实现（0.6.0 世界）

- **ABI 识别**：读 wasm 自定义段 `zed:api-version`（6 字节，major/minor/patch 各 u16 大端）。
  扩展是组件模型二进制，自定义段嵌在 core module（section 1）里，所以解析器会递归。
  声明在 0.6.0–0.7.0 → 用 0.6.0 世界；否则 `unsupported_abi`。
- **WIT**：复制自 Zed 仓库 `crates/extension_api/wit/since_v0.6.0/`（Apache-2.0，
  许可证见 `crates/host/wit/LICENSE-APACHE`）。只复用 WIT 与 guest SDK 的类型定义，
  **不引入 zed 仓库里任何 GPL crate**（`extension_host` 是 GPL + 依赖 gpui，不可复用）。
- **WASI**：p2，不继承 stdio（`resolve` 的 stdout 必须是纯 JSON），透传环境变量，
  扩展目录只读 preopen（并设 `PWD`，有些扩展 init 时会读）。
- **超时**：epoch 中断，默认 5s；超时按 `host_failed`（退出码 3）返回。
- **明确不支持**（返回 `unsupported host import: <name>`，扩展据此报错）：
  `download-file`、`make-file-executable`、`github.*`、`http-client.*`、`nodejs.*`、
  `process.run-command`、`dap.*`。

### 实测数据（本机 x86_64 Linux，release 构建）

| 指标 | 数值 |
|---|---|
| `zdext` release 二进制 | 30.9 MB |
| 单次 `resolve`（含 wasm 编译，一次性进程无缓存） | 0.33–0.40 s（5 次） |
| 单次 `resolve` 峰值 RSS | 22.2–22.4 MB |
| 扩展 wasm 大小（emmylua 0.20.2 / zig 0.4.2） | 387 KB / 366 KB |

## 白名单

`support.toml` 由仓库维护，不跟随上游 registry 自动收。字段与准入门槛见设计文档。
准入必须同时满足：`zdext verify` 通过、LSP 能起、补全/诊断有真实响应、filetype 映射正确、退出无残留。
第一版只收语言类扩展；主题、grammar、DAP、MCP/slash command 一律不收。

`status` 取值：`pending`（待准入）、`supported`（已用真 LSP 跑通闭环，见下节）、
`rejected`（已测但不兼容）。白名单里不再保留"负例扩展"：ABI 不兼容必须被拒绝这条路径
由离线测试 `crates/host/tests/abi_rejection.rs` 覆盖（合成一个声明 `0.0.6` 的最小 wasm，
断言 `UnsupportedAbi{got:"0.0.6"}`），不需要装旧扩展、不需要网络。

## 准入记录

判据五条，缺一条只能留在 `pending`：`zdext verify` 通过、LSP 能起、**补全有真实候选**、
**诊断真实送达**、退出无残留进程。

### 已准入：toml 1.1.0

`wasm_api_version` 0.7.0，LSP 为上游 `taplo lsp stdio`。

| 项 | 证据 |
|---|---|
| `zdext verify toml` | `{"command":"…/taplo","id":"toml","ok":true}` |
| 解析出的 LSP 命令 | `/home/dng/.local/bin/taplo lsp stdio` |
| 补全（真实候选） | `port`、`host`（来自文档 `#:schema` 指向的 JSON Schema） |
| 诊断（真实送达 Neovim） | `expected "]"` @ 1:8（语法错误文件） |
| 退出 | `stop_client` 后无残留 `taplo lsp stdio` 进程 |

复现（先 `cargo install taplo-cli --locked`，再装扩展）：

```sh
target/release/zdext install toml --data-dir "$XDG_DATA_HOME/zedext"
target/release/zdext resolve toml --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
```

`tests/lua/e2e-admission.lua` 缺 `ZDEXT_BIN` / 扩展 / `taplo` 任一条件就 SKIP 并以 0 退出。

实测耗时（本机 x86_64 Linux，release 构建）：

| 指标 | 数值 |
|---|---|
| `zdext install toml`（从零，下载 141 KB 归档 + 解包 424 KB） | 14–20 s |
| `zdext resolve toml`（含 wasm 实例化） | 0.28–0.29 s，峰值 RSS ~26 MB |
| Neovim 内 `enable`（含 resolve 子进程） | 0.3–0.6 s |
| 开 buffer → taplo 客户端 attach | 5–11 s（taplo 启动时会拉 schemastore catalog，受限网络下更久） |
| attach → 首条诊断 | 2–28 ms |
| 一次补全往返 | 1–9 ms |

已知环境因素：`taplo` 冷启动会请求 `https://www.schemastore.org` 的 catalog，网络受限时
attach 会等它超时（失败只打 warning，不影响本地 `#:schema` 校验与补全）；同一进程复用后
不再重复请求。

顺带修掉的一个真实缺陷：`enable` 生成的 `vim.lsp.config` 原先不给 `root_dir`，Neovim 便
不发 `workspaceFolders`，`taplo` 会把文档判成 `excluded`——既不校验也不补全。现在固定用
resolve 所用的同一个 worktree 根。

### 已准入：php 0.5.4

`wasm_api_version` 0.7.0，LSP 为 `intelephense --stdio`（扩展声明里第一个 language server）。

| 项 | 证据 |
|---|---|
| `zdext resolve php --json` | `{"command":"…/intelephense","args":["--stdio"],"abi":"0.7.0"}` |
| 补全（真实候选） | `STREAM_BUFFER_FULL`、`STREAM_BUFFER_LINE`…（`str` 前缀） |
| 诊断（真实送达 Neovim） | `[intelephense] Undefined function 'unknown_function_zz'.` @ 2:1 |
| 退出 | `stop_client` 后无残留 `intelephense` 进程 |

复现（先 `npm i -g intelephense`，再装扩展）：

```sh
target/release/zdext install php --data-dir "$XDG_DATA_HOME/zedext"
target/release/zdext resolve php --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-php.lua
```

实测耗时（同机 release）：`enable` **0.37 s**；`enable → attach` **0.71 s**；attach → 首条诊断
**0.10 s**；补全往返 **42 ms**。`intelephense` 冷启动比 `taplo` 快一个数量级——它不拉远程
catalog，所以 attach 只要 0.7 s 而不是 5–11 s。

#### `get-settings` 的行为（php 实测）

扩展会把 `get-settings` 的答案拼进 `workspace_configuration`。不传 settings（默认 `{}`）时解析结果是：

```json
"workspace_configuration": { "intelephense": null }
```

此时 `intelephense` 吃默认配置（补全/诊断不受影响）。要覆盖它，两种形状都实测可用：

```sh
# Zed 形状：lsp.<server>.settings 直接成为扩展的 workspace_configuration
zdext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"lsp":{"intelephense":{"settings":{"intelephense.environment.includePaths":["/tmp/vendor"]}}}}'
# → "workspace_configuration": {"intelephense": {"intelephense.environment.includePaths": ["/tmp/vendor"]}}

# Neovim 形状：包的 "intelephense" 键被包成 {"settings": …}
zdext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"intelephense":{"files":{"associations":["*.php"]}}}'
# → "workspace_configuration": {"intelephense": {"files": {"associations": ["*.php"]}}}
```

Neovim 侧写 `require("zedext").enable("php", { settings = … })` 走同一条路，用户 settings 会深合并
覆盖扩展模板；`init_options` 仍只包含扩展自己生成的部分。

### 已准入：ruby 0.16.22

`wasm_api_version` 0.7.0。扩展声明了 8 个 language server（fuzzy-ruby-server / herb / kanayago /
rubocop / ruby-lsp / solargraph / sorbet / steep），白名单只选 `ruby-lsp`：`zdext resolve` 拿到的
就是 `which("ruby-lsp")` 的结果。

| 项 | 证据 |
|---|---|
| `zdext resolve ruby --json` | `{"command":"/home/dng/.local/bin/ruby-lsp","args":[],"abi":"0.7.0"}` |
| 补全（真实候选） | `"world".up` 之后：`upcase`、`upcase!`、`upto` |
| 诊断（真实送达 Neovim） | `[Prism] unexpected end-of-input; expected a ) to close the parameters` @ 1:12（`def broken(`） |
| 退出 | `stop_client` 后无残留 `ruby-lsp` 进程 |

复现（先 `gem install ruby-lsp`，再装扩展）：

```sh
target/release/zdext install ruby --data-dir "$XDG_DATA_HOME/zedext"
target/release/zdext resolve ruby --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-ruby.lua
```

实测耗时（同机 release）：`resolve` **1.17–1.25 s**（峰值 RSS 63.6 MB，比 toml 的 26 MB 高——
扩展每次都要跑一遍 `worktree.shell-env`）；Neovim 内 `enable` **1.2 s**；attach **1.8 s**；首条诊断
**1 ms**；补全往返 **3.0 s**（首次要等 ruby-lsp 建索引，后续毫秒级）。

两个真实边界：

- **先探测 bundler，失败才回退**：扩展第一步用 `process.run-command` 问 `bundle`，我们拒掉该 import，
  它落到 `Err` 分支才走 `worktree.which("ruby-lsp")`。所以只要本机 `ruby-lsp` 在位，项目里不需要 Gemfile。
- **ruby-lsp 会在项目根写 `.ruby-lsp/`**：首次启动准备 composed bundle，后台跑 `bundle install` /
  `bundle update`（网络受限时几十秒起步）。它不影响补全/诊断，但项目里会多一个目录，而且
  `client:stop` 管不到它派生的 bundle 子进程——`tests/lua/e2e-admission-ruby.lua` 按 PID 清理后
  再断言「无残留」。测试的 worktree 根固定到 Neovim 缓存目录（`stdpath("cache")/zedext-e2e-ruby`），
  既复用 bundle 缓存又不往仓库里写东西。

### 未准入：lua 0.1.11（扩展取 LSP 的写法绕不过 GitHub）

`wasm_api_version` 0.7.0，`language_servers = ["lua-language-server"]`。本机 `~/.local/bin/lua-language-server`
是 3.19.1，`zdext resolve lua` 仍然只有一条失败：

```json
{"error":"requires_download","import":"github.latest-github-release"}
```

原因在扩展源码（zed-extensions/lua `src/lua.rs`，0.1.6–0.1.11 同一写法）：

```rust
let path = binary
    .and_then(|binary| binary.path)
    .or_else(|| worktree.which("lua-language-server"))
    .unwrap_or(self.zed_managed_binary_path(language_server_id)?);
```

`unwrap_or` 的参数是**急切求值**：`which` 有没有命中都先执行 `zed_managed_binary_path`，而它第一件事
就是 `latest_github_release("LuaLS/lua-language-server")`。实测（宿主里临时打点）：

```
which(lua-language-server) = Some("/home/dng/.local/bin/lua-language-server")
latest_github_release(LuaLS/lua-language-server) called      ← 紧随其后，仍在同一次取 LSP 里
```

把 `unwrap_or` 换成 `unwrap_or_else` 就能短路，这是扩展的写法问题，不是宿主缺能力。第一版不实现
`github.*` 与 `download-file`，所以 lua 只能留在 `pending`：`install` 可装、`resolve` 必报
`requires_download`（退出码 5），`zdext list` 显示「（未准入）」。要真正支持，得先开一张实现
`github.latest-github-release` 的卡（GitHub API 在本机可达，`api.github.com` 实测 200）。

## 已知限制（第一版）

- **只支持 ABI 0.6.0–0.7.0**：0.0.x 与 0.8.0 的扩展会直接报 `unsupported_abi`。
  组件模型的世界是静态类型化的，没有宽容降级。
- **只支持「PATH 里已有 LSP」，且扩展取 LSP 的路径不能硬依赖 GitHub**：第一版不实现
  `github.*` 与 `download-file`。长尾扩展实测分两派——一派先 `worktree.which("…")`、命中就用
  （ruby / toml / php；csharp 探针实测也能走通，白名单尚未收），另一派在取 LSP 的路径上自己
  去 GitHub 下二进制，这就一律
  `requires_download`（lua / kotlin / java；`api.github.com` 本身可达，是我们主动不做下载）。
  **急切求值也算硬依赖**：`lua 0.1.11` 把后备路径写成
  `which(...).unwrap_or(self.zed_managed_binary_path(..)?)`，`unwrap_or` 的参数无论 `Some` 与否
  都会执行，所以 PATH 里有 `lua-language-server` 也照样撞 `github.latest-github-release`——写卡
  或选扩展时先确认取 LSP 的调用路径，别只看「本机有没有 LSP」。报什么错误码取决于扩展自己的
  翻译：`emmylua` / `lua` / `kotlin` / `java` 报 `requires_download`（退出码 5），`toml` 报
  `host_failed`（退出码 3）并把扩展抛回的原因带在 `message` 里。
- 不下载 LSP、不跑 grammar（Zed 归档里是 tree-sitter 的 wasm，Neovim 吃不了 `.so` 以外的）、
  不用 nodejs 包装的扩展、不用 context server / DAP / slash command。
- 与 nvim-lspconfig 撞车只提示、不自动禁用；用户已有 `vim.lsp.config["zedext-<id>"]` 时默认不覆盖。
- settings 只回显用户传入的 JSON（`resolve --settings` / `enable(id, {settings=…})`），
  **不读 Zed 自己的配置文件**（`settings.json`、`language_overrides`）；不传就是 `{}`，
  `init_options` 始终只包含扩展自己生成的部分。

## 发布

推 tag 触发 `.github/workflows/release.yml`（tag 形如 `v0.1.0`）：

```sh
git tag v0.1.0 && git push origin v0.1.0
```

workflow 打五个平台的 `zdext-<version>-<target>.tar.gz`/`.zip`，汇总 `sha256sums.txt` 后
发布到 GitHub Release，正文模板在 `.github/release-notes.md`。

## 开发

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace                       # 单测 + 可选的真实扩展集成测试
luacheck lua plugin tests/lua
stylua --check lua plugin tests/lua
nvim --headless -u NONE -l tests/lua/run.lua
```

真实扩展的集成测试默认跳过；本机装好扩展后指定数据目录即可跑：

```sh
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext cargo test -p zedext-host --test real_extensions
```

端到端（真 CLI + 真 wasm + 假 LSP 脚本）：

```sh
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-real.lua
```

准入闭环（真 CLI + 真 wasm + **真 LSP**；toml 要 PATH 里有 `taplo`，php 要 `intelephense`，
ruby 要 `ruby-lsp`）：

```sh
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-php.lua
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-ruby.lua
```
