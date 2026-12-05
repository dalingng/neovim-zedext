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
- `:ZedExt refresh` — 清空已解析结果缓存（装好 LSP 或更新扩展后重解析用）。
- `:checkhealth zedext` — CLI 是否可执行、data_dir、已启用列表、依赖的 LSP 是否在 PATH。
- Lua API：`require("zedext").install(id)`、`.enable(id)`、`.disable(id)`、
  `.list_extensions()`、`.resolve(id, worktree)`、`.refresh()`、`.explain_error(err, ext)`。

## CLI

```text
zdext list [--json]                                   # 白名单（id/name/version/status）
zdext install <id> [--data-dir P]                     # 下载 + sha256 校验 + 解包
zdext resolve <id> --worktree <root> [--json]         # 真实实例化扩展，取 LSP 命令
zdext verify <id> [--worktree P] [--data-dir P]       # 准入自检：LSP 二进制 + 宿主解析
```

`install` 时若 `support.toml` 的 `archive_sha256` 为空，只打印实测 sha256 并以 0 退出（供回填），
回填后重跑才会解包到 `<data_dir>/extensions/<id>/<version>/`。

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

#### `get-settings` 的边界（php 实测）

扩展会把 `get-settings` 的结果拼进 `workspace_configuration`；我们只回 `{}`，所以解析结果是：

```json
"workspace_configuration": { "intelephense": null }
```

也就是说 **扩展无法把 Zed 里的用户设置透传给 LSP**，`intelephense` 只能吃默认配置（补全/诊断
不受影响，但 `intelephense.environment.includePaths` 这类配置得用户在 Neovim 侧自己写进
`vim.lsp.config` 的 `settings`）。这是第一版的真实边界，不是 bug——要修得实现 Zed settings 映射。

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
扩展每次都要跑一遍 `worktree.shell-env`，整份 env（本机 83 条）透传进 `resolve` 的 `env` 字段）；
Neovim 内 `enable` **1.2 s**；attach **1.8 s**；首条诊断 **1 ms**；补全往返 **3.0 s**（首次要等
ruby-lsp 建索引，后续毫秒级）。

两个真实边界：

- **先探测 bundler，失败才回退**：扩展第一步用 `process.run-command` 问 `bundle`，我们拒掉该 import，
  它落到 `Err` 分支才走 `worktree.which("ruby-lsp")`。所以只要本机 `ruby-lsp` 在位，项目里不需要 Gemfile。
- **ruby-lsp 会在项目根写 `.ruby-lsp/`**：首次启动准备 composed bundle，后台跑 `bundle install` /
  `bundle update`（网络受限时几十秒起步）。它不影响补全/诊断，但项目里会多一个目录，而且
  `client:stop` 管不到它派生的 bundle 子进程——`tests/lua/e2e-admission-ruby.lua` 按 PID 清理后
  再断言「无残留」。测试的 worktree 根固定到 Neovim 缓存目录（`stdpath("cache")/zedext-e2e-ruby`），
  既复用 bundle 缓存又不往仓库里写东西。

### 已准入：csharp 1.3.0

`wasm_api_version` 0.7.0。扩展声明 3 个 language server（csharp-ls / omnisharp / roslyn），全绑语言
`CSharp`，白名单只选 `csharp-ls`：取 LSP 的顺序是 `lsp.csharp-ls.binary.path` → `worktree.which("csharp-ls")`
→ 从 NuGet 下载，本机装了 `csharp-ls` 就不会碰下载那条路。

| 项 | 证据 |
|---|---|
| `zdext resolve csharp --json` | `{"command":"/home/dng/.local/bin/csharp-ls","args":[],"abi":"0.7.0"}` |
| 补全（真实候选） | `string s` 上打 `s.ToU`：`ToUpper`、`Clone`、`CompareTo`… |
| 诊断（真实送达 Neovim） | `[lsp] 应输入 )` @ 3:13（`void M( }` 语法错） |
| 退出 | `stop_client` 后无残留 `csharp-ls` 进程 |

复现（先 `dotnet tool install -g csharp-ls`，本机 0.28.0 + .NET SDK 10）：

```sh
target/release/zdext install csharp --data-dir "$XDG_DATA_HOME/zedext"
target/release/zdext resolve csharp --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-csharp.lua
```

实测耗时（同机 release；工程目录全新时明显更慢，因为 csharp-ls 要隐式还原并载入工程）：

| 阶段 | 实测区间 |
|---|---|
| `zdext resolve` | 0.43–0.46 s，峰值 RSS ~25 MB |
| Neovim 内 `enable` | 0.44–1.1 s |
| attach | 1.2–3.0 s |
| attach → 首条诊断 | 3.2–9.4 s（工程目录刚建好时偏 8–9 s，同机后续跑落到 3–4 s） |
| 补全往返 | 0.37–1.2 s |

三个真实边界：

- **必须有工程文件**：csharp-ls 按 workspace 根找 `.csproj` / `.fsproj` / `.sln`，找不到直接崩
  （`Unhandled exception: no or .csproj/.fsproj or sln files found on <dir>`，进程 signal 6）。
  单个 `.cs` 文件用不了，项目里得有一个最小 csproj。测试用 `dotnet new console` 等价的最小
  `<Project Sdk="Microsoft.NET.Sdk">`（不需要联网 restore，csharp-ls 自己会隐式 restore/build）。
- **它会往工程目录写 `obj/` 与 `bin/`**：加载工程时跑隐式还原与构建，产物落在工程根下（不写用户
  目录）。`tests/lua/e2e-admission-csharp.lua` 的工程固定建在 `stdpath("cache")/zedext-e2e-csharp`，
  不往仓库里写东西。
- **诊断走 pull，不靠 push**：csharp-ls 声明的是 `diagnosticProvider`（`workspaceDiagnostics = true`），
  只要客户端宣告了 `textDocument.diagnostic`（Neovim 0.11 默认就宣告），它就不再发
  `publishDiagnostics`——实测 LSP 日志里一条 push 都没有，诊断只从 `textDocument/diagnostic` 的响应
  回来（`kind = "full"`，带 `resultId`）。Neovim 会在 `didOpen` / `didChange` 后自动拉一次，冷启动时
  这次可能落在工程还没载入完成的时候（拿到空表，之后不会自动重试）。
  `tests/lua/e2e-admission-csharp.lua` 因此不干等：先等 20 s 自动拉；没结果就摸 buffer（同内容重设
  让版本号 +1 触发 `didChange`、跟着 `:write` 触发 `didSave`）逼 Neovim 重拉；再不行自己发一次
  `textDocument/diagnostic`，用 Neovim 自己的 `vim.lsp.diagnostic.on_diagnostic` 把结果写回诊断缓冲区
  （就是它自动拉取时走的同一条路径）。最多 4 轮、每轮等 8 s，有上限。
  **用户侧同样适用**：诊断没出来时敲一下文件或 `:w`，Neovim 会重新拉一次。

另外两点小噪音：诊断文案跟 .NET 的 UI 语言走（本机 `LANG=zh_CN` 输出中文，别把措辞写死进断言）；
`workspace_configuration` 是 `null`，csharp-ls 启动时会 warn
`could not retrieve 'csharp' workspace configuration section`（它内部 `NullReferenceException`），
不影响补全与诊断。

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
  （toml / php / ruby / csharp），另一派在取 LSP 的路径上自己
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
- 不映射 Zed settings：`get-settings` 返回 `{}`，所以 `init_options`/`settings` 只包含扩展
  自己生成的部分。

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
ruby 要 `ruby-lsp`，csharp 要 `csharp-ls` 与 `dotnet`）：

```sh
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-php.lua
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-ruby.lua
ZDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZDEXT_BIN=target/release/zdext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-csharp.lua
```
