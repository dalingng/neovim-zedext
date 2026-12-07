# neovim-zedext 开发文档

[中文](development.md) · [English](development.en.md)

面向要改这个仓库的人：目录结构、扩展执行链路、新增白名单扩展、测试、调试模块、发布与改动规矩。
用户向的安装与使用见 [user-guide.md](user-guide.md)。

## 1. 项目结构

Cargo workspace（`Cargo.toml`：edition 2024、`rust-version = "1.85"`）：

| 路径 | 作用 |
|---|---|
| `crates/cli` | `zedext` 二进制（包名 `zedext-cli`），子命令 `plugin` / `resolve` / `mcp` / `dap`；入口 `crates/cli/src/main.rs`，命令实现在 `crates/cli/src/commands.rs`，MCP 在 `crates/cli/src/mcp/`，DAP 在 `crates/cli/src/dap/`（`mod.rs` 编排、`client.rs` 传输与状态机） |
| `crates/host` | `zedext-host`：wasmtime 组件宿主 + Zed ABI 绑定；`crates/host/src/bindings.rs` 生成绑定，`crates/host/src/lib.rs` 负责实例化与解析，`crates/host/src/state.rs` 实现 host imports，`crates/host/src/abi.rs` 读 `zed:api-version` 自定义段 |
| `crates/registry` | `zedext-registry`：`support.toml` 模型（`model.rs`，编译期 `include_str!` 嵌入）、下载（`download.rs`，`https://api.zed.dev/extensions/<id>/download`）、解包（`unpack.rs`） |
| `crates/host/wit/` | 从 Zed `crates/extension_api/wit/since_v0.6.0/` 复制的 WIT（Apache-2.0，见同目录 `LICENSE-APACHE`）；`extension.wit` 定义 `world extension` |
| `lua/zedext/` | Neovim 插件实现：`init.lua`（setup / resolve / enable）、`config.lua`（默认值）、`completion.lua`（打字补全）、`list.lua`、`picker.lua`、`colors.lua`、`diagnostics.lua`、`health.lua` 等 |
| `plugin/zedext.lua` | 插件入口：定义 `:ZedExt` 命令，把 `refresh` / `info` / `colors` 分派到 `lua/zedext/` |
| `support.toml` | 白名单（仓库根，编译期嵌入 CLI） |
| `tests/lua/` | Lua headless 测试：自写 runner `run.lua`、夹具 `fake-zedext` 与 `fake-lsp.js`、`e2e-*.lua` |
| `.github/workflows/` | `ci.yml`（Rust + Lua 双 job）与 `release.yml`（tag `v*` 发布） |
| `doc/` | 本文件与用户文档 `user-guide.md`；`zedext.txt` 只是 `:h zedext` 的索引页 |

Rust 侧依赖边界：`crates/host` 不依赖 `crates/registry`；扩展元数据由 CLI 读白名单后以
`ResolveRequest` 传入（`crates/host/src/lib.rs:24-38`）。

## 2. 扩展是怎么被执行的

一条 `zedext resolve <id> --worktree <root>` 的完整链路：

1. **绑定**：`crates/host/src/bindings.rs` 用 `wasmtime::component::bindgen!` 生成组件绑定，
   `path: "wit"`、`world: "extension"`；`worktree` / `project` / `key-value-store` 三个资源
   映射到 `crate::state::*State`。WIT 只有一份（对应 Zed 的 `since_v0.6.0`），因此宿主只支持
   ABI `0.6.0–0.7.0`（`SUPPORTED_WORLDS`，`crates/host/src/lib.rs:212-213`）。
2. **校验 ABI**：`crates/host/src/abi.rs` 递归扫描 wasm 自定义段 `zed:api-version`（6 字节，
   major/minor/patch 各一个大端 `u16`）；不在支持范围返回 `unsupported_abi`，CLI 退出码 3。
3. **实例化**：`instantiate_extension()`（`crates/host/src/lib.rs:366-437`）读 wasm、建
   `Engine`（epoch 中断，默认 5 s 超时）、挂 WASI p2 与 host linker、设 `PWD` 为扩展目录、
   只读挂载该目录，最后调用扩展导出的 `init-extension`。
4. **调用导出**：`resolve_extension()`（`crates/host/src/lib.rs:246-301`）依次调用
   `language_server_command`、`language_server_initialization_options`、
   `language_server_workspace_configuration`，得到 `ResolvedConfig`
   （`crates/host/src/lib.rs:41-58`）：`command` / `args` / `env`（有序 `[k,v]` 列表）/
   `init_options` / `workspace_configuration` / `abi` / `extension{id,version}`。
   `command` 会校验可用性：绝对路径查文件，裸名字查 `PATH`；查不到是 `lsp_missing`（退出码 6）。
5. **翻译成 Neovim 配置**：Lua 侧 `M.enable()`（`lua/zedext/init.lua:319-392`）把结果写成
   `vim.lsp.config("zedext-<id>", ...)`：`cmd = {command, args...}`、`env` 列表转 map、
   `init_options` 原样、`workspace_configuration` 作基底与用户 `settings` 深合并；
   然后 `vim.lsp.enable(name)`，并对已打开且 filetype 匹配的 buffer 手动触发 `FileType`
   （`attach_open_buffers`，`lua/zedext/init.lua:294-306`）。

**实现了的 host imports**（`crates/host/src/state.rs`）：

- `worktree`：`id`、`root-path`、`read-text-file`（限制在 worktree 内，防目录穿越）、
  `which`、`shell-env`；
- `project`：`worktree-ids`；
- `key-value-store`：`insert`（内存表）；
- `get-settings`（把用户 JSON 翻成 Zed `LspSettings` 形状）、
  `set-language-server-installation-status`（只记日志）、`platform.current-platform`；
- `dap.resolve-tcp-template`（只填缺省值，不建连接）。

**未实现、返回 `unsupported host import: <name>` 的 imports**：`download-file`、
`make-file-executable`、`process.run-command`、`github.*`、`http-client.*`、`nodejs.*`。
扩展把这个字符串抛回时，`map_extension_error()`（`crates/host/src/lib.rs:459-471`）识别成
`requires_download`，CLI 退出码 5。注意：扩展若自己捕获了该错误并回退（例如 ruby 扩展
先试 `process.run-command`，失败后改走 `worktree.which`），解析仍可能成功。

`lsp` / `common` / `context-server` / `slash-command` 的 host trait 是空实现：只要求类型存在，
本版不提供实际能力。

## 3. 怎么新增一个白名单扩展

准入判据（五条，缺一条只能留在 `pending`，见 README「准入记录」）：`zedext plugin check <id>`
通过、LSP 能起、补全有真实候选、诊断真实送达、退出无残留进程。

`support.toml` 一条 `[[extension]]` 的字段（类型见 `crates/registry/src/model.rs:15-41`）：

| 字段 | 含义 |
|---|---|
| `id` / `name` / `version` | 扩展标识、展示名、**我们测过的版本**（也是安装目录名） |
| `abi` | wasm 声明的 `zed:api-version` 主版本；本版只收 `0.6.0`–`0.7.0` |
| `archive_sha256` | 归档的 sha256；`supported` 必须非空，留空时 install 只打印实测值 |
| `status` | `pending` / `supported` / `rejected`（`rejected` 用于已测但不兼容的负例） |
| `capabilities` | 本版只填 `["lsp"]` |
| `language_servers` | 扩展 `extension.toml` 里声明的 server 名，`resolve` 取第一个 |
| `needs_lsp_binary` | 真正要装进 `PATH` 的 LSP 可执行名，`plugin list` / `check` / health 用它 |
| `known_limits` | 已知限制，只作文档记录（代码不据此分支） |
| `host_imports` | 扩展实际用到的 host imports，只作记录（代码不据此分支） |
| `filetypes` | `[extension.filetypes]` 表：Zed 语言名 → Neovim filetype；自动启用按这些值匹配 |

新增流程：

1. 在 `support.toml` 追加条目，`archive_sha256 = ""` 先留空；
2. 跑 `zedext plugin install <id> --data-dir /tmp/zedext-admission`：下载并打印实测
   `sha256 <hex>`，**不解包**，退出码 0；
3. 把 sha256 回填 `archive_sha256`，重跑同一条命令，解包到
   `<data-dir>/extensions/<id>/<version>/`（`extension.toml` + `extension.wasm`）；
4. 装好 LSP 后跑 `zedext plugin check <id> --data-dir /tmp/zedext-admission`，再用
   `tests/lua/e2e-admission*.lua` 跑真 LSP 闭环（见第 4 节）；
5. 白名单是**编译期嵌入**的（`crates/registry/src/model.rs:6`，`include_str!`），改完必须重编
   CLI：`cargo build --release -p zedext-cli`；只改文件不重编，跑的还是旧白名单。

写条目的模板（字段名以 `support.toml` 现有条目为准，别自造）：

```toml
[[extension]]
id = "demo"
name = "Demo"
version = "1.2.3"
abi = "0.7.0"
archive_sha256 = "<64 位十六进制>"
status = "pending"
capabilities = ["lsp"]
language_servers = ["demo-ls"]
needs_lsp_binary = "demo_ls"
known_limits = ["需自备 LSP"]
host_imports = ["worktree.which", "get-settings"]

[extension.filetypes]
Demo = "demo"
```

## 4. 测试策略

### Rust：`cargo test --workspace`

覆盖三个 crate 的单测与集成测试：

- `crates/cli/tests/plugin_cli.rs`、`crates/cli/tests/mcp_stdio.rs`：CLI 解析、白名单输出、MCP 帧；
- `crates/cli/src/dap/`：假适配器测两种 `initialized` 顺序、`--adapter-cmd` 切分、断点分组、`--config` 解析、退出码映射；
- `crates/host/tests/abi_rejection.rs`：合成了一个声明 `0.0.6` 的最小 wasm，断言被拒绝；
- `crates/host/tests/real_extensions.rs`：用本机已装扩展跑真实 wasm；未设 `ZEDEXT_TEST_DATA_DIR`
  或扩展缺失时整组跳过，CI 无网络也能跑；
- `crates/registry`：`support.toml` 解析与字段约束（`supported` 必须有 sha256 等）。

本机实跑（2026-12-07，`6daca37` 的仓库根；文档改动不影响测试）：

```console
$ cargo test --workspace
...
test result: ok. 40 passed; 0 failed; 0 ignored; ...  # zedext-cli 单测（含 dap）
test result: ok. 5 passed; 0 failed; ...              # mcp_stdio
test result: ok. 3 passed; 0 failed; ...              # plugin_cli
test result: ok. 24 passed; 0 failed; ...             # zedext-host 单测
test result: ok. 1 passed; 0 failed; ...              # abi_rejection
test result: ok. 1 passed; 0 failed; ...              # real_extensions（未设 data dir，内部跳过）
test result: ok. 13 passed; 0 failed; ...             # zedext-registry
```

7 个测试目标共 87 个测试通过。

### Lua：`tests/lua/run.lua`（自写 runner，不引 plenary/busted）

```sh
nvim --headless -u NONE -l tests/lua/run.lua
```

必须在**仓库根**执行（脚本用 `vim.fn.getcwd()` 定位夹具，`tests/lua/run.lua:6`）。runner 只有
一个 `check(name, cond, detail)`：成功打印 `ok - ...`，失败打印 `not ok - ...`，末尾
`PASSED` 退出 0 / `FAILED` 汇总并 `os.exit(1)`。覆盖列表渲染、install 失败提示、resolved →
`vim.lsp.config` 映射、settings 透传与深合并、默认键位、enable 对已开 buffer 生效、撞车 warn、
`enabled.json`、`refresh`、选择器后端与内置浮窗、配色、打字补全接线与让位、install 异步不冻结
（`vim.defer_fn` 计数 + 回调时序）与 install 后 resolve 缓存失效。

夹具：

- `tests/lua/fake-zedext`：假 CLI，协议与真 CLI 一致；在 `setup({ bin = fake })` 里替换真二进制。
  用环境变量造场景：`FAKE_RESOLVE_ERROR`（`requires_download` / `unsupported_abi` /
  `lsp_missing` / `host_failed`）、`FAKE_RESOLVE_COMMAND`、`FAKE_SETTINGS_LOG`、
  `FAKE_CALL_LOG`、`FAKE_LIST_JSON`、`FAKE_INSTALL_SLEEP`（让 install 睡几秒，验证异步）；
- `tests/lua/fake-lsp.js`：Node 写的最小 LSP（只处理 initialize / initialized / shutdown /
  exit，其余请求回 `null`）；runner 在临时目录生成一个 shell 包装脚本再交给 Neovim，用来验证
  真进程 attach 与退出无残留。

本机实跑：155 条 check 全 ok，末行 `PASSED`，退出码 0。

### e2e 脚本

`tests/lua/` 下的端到端脚本分两类：

- `e2e-real.lua`（假 LSP 进程 + 真 CLI/wasm）、`e2e-csharp-pull.lua`（csharp pull 诊断）；
- 四个真 LSP 准入脚本：`e2e-admission.lua`（toml/taplo）、`e2e-admission-php.lua`
  （intelephense）、`e2e-admission-ruby.lua`（ruby-lsp）、`e2e-admission-csharp.lua`
  （csharp-ls + dotnet），要求 PATH 里有对应 LSP。

两类都靠两个环境变量（未设置时脚本自行 SKIP 并以 0 退出）：

- `ZEDEXT_BIN`：编译好的 `zedext`；
- `ZEDEXT_TEST_DATA_DIR`：已 `zedext plugin install` 过的 data 目录（`crates/host/tests/real_extensions.rs`
  也认这个变量）。

```sh
cargo build --release -p zedext-cli
ZEDEXT_BIN=target/release/zedext ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
```

### lint

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
luacheck lua plugin tests/lua      # 配置在 .luacheckrc：std = "lua51"
stylua --check lua plugin tests/lua
```

## 5. 调试模块：`zedext dap run`

两个文件分工：`crates/cli/src/dap/mod.rs` 管一次运行的编排（参数 → 适配器命令 → 会话 → 快照 →
退出码，外加文本/JSON 两套渲染），`crates/cli/src/dap/client.rs` 只做传输与状态机（帧读写、请求
seq 记账、`run_to_first_stop` / `step_once` / `wait_stop`），不认 CLI 参数、不打印，所以能用假
适配器整段测。

`mod.rs` 的一轮流程：

| 步骤 | 函数 | 做什么 |
|---|---|---|
| 适配器 | `adapter_command()` | `--adapter-cmd` 直接切分；否则读白名单、查已装 wasm、`discover_adapters`、`WasmtimeHost::resolve_dap` 取命令 |
| 配置 | `launch_config()` | 从 `--config` 抠出 `request`（launch/attach），其余字段原样作为 DAP 参数；`--program` 覆盖 `program` |
| 断点 | `breakpoint_groups()` | `--break` 按文件分组（`BTreeMap`），相对路径按 `--worktree` 解析 |
| 建会话 | `StdioTransport::spawn` + `Session::new` | 起适配器进程，stdout 由读线程按帧送 channel，stderr 留最后 4 KiB |
| 跑到停 | `run_to_first_stop` | `initialize` 等响应 → 发 launch → 进 `wait_stop` |
| 单步 | `step_once` | 发 `next` 再回 `wait_stop`，最多 `--steps` 次 |
| 快照 | `collect_snapshot()` | `stackTrace` → `scopes` → `variables`，`Locals` 只取一层 |
| 求值 | `evaluate_prints()` | 每条 `--print` 发一次 `evaluate`（`context: repl`），失败收进 `error` |
| 收尾 | `disconnect()` + `StdioTransport::shutdown` | `disconnect` 的响应能读就读；关 stdin，2 s 不退就 kill |

**为什么是事件驱动状态机**：`initialized` 的位置是适配器方言。DAP 规范在 `initialize` 响应后
立刻发；debugpy 要等 `launch` 之后才发，而且把 `launch` 的响应压到 `configurationDone` 之后。
所以 `run_to_first_stop` 只做「`initialize` 等响应 → 发 `launch` → 进事件循环」，不阻塞等任何
事件；`wait_stop` 按事件分派：

- `initialized` → 设断点 + `configurationDone`（靠 `configured` 标记只做一次）；
- `stopped` → 收口，返回线程号与原因；
- `terminated` → 程序结束（`StopOutcome::Exited`）；
- `output` / `module` / `thread` / `process` 等一律忽略；
- 中途收到 `success: false` 的响应 → 协议错（退出码 3）。

谁想把状态机「简化」成顺序写法（「先发 launch 再阻塞等 initialized」），只对 debugpy 的方言成立：
规范顺序的适配器在 `launch` 响应前就把 `initialized` 发出来了，阻塞写法必然超时。`client.rs` 里的
两个假适配器测试 `standard_order_initialized_before_launch` / `debugpy_order_initialized_after_launch`
就是在保这条：改坏了这两条会红，不是可以顺手删的测试。

**帧格式**：`Content-Length: N\r\n\r\n{...}`，N 是 JSON 的 UTF-8 **字节数**（`read_frame`，
`crates/cli/src/dap/client.rs:240-272`）。这和 MCP 的 JSON-lines（`crates/cli/src/mcp/mod.rs`）
是两套协议，别混：往 DAP 适配器写 JSON-lines 会直接卡住。

**退出码从哪来**：`EXIT_STOPPED = 10` 定义在 `crates/cli/src/commands.rs:28`，只在「停在断点上、
有快照」时返回；`0` 是两个结束态（`exited` / `running`）；`DapError` 的四类映射到 `2`（Usage）、
`7`（AdapterUnavailable）、`3`（Protocol / Timeout）（`crates/cli/src/dap/client.rs:39-45`）。

本机验证（debugpy 1.8.22 / Python 3.14，样例与输出见用户指南「调试（DAP）」）：

```sh
python -m venv /tmp/dap-venv && /tmp/dap-venv/bin/pip install debugpy
target/release/zedext dap run --adapter-cmd "/tmp/dap-venv/bin/python -m debugpy.adapter" \
  --program sample.py --break sample.py:2 --worktree /tmp/dap-demo ; echo "exit=$?"
```

## 6. 调试与已知坑

- `nvim --headless -u NONE -l <脚本>` 不会替你跑 filetype 探测：`:edit foo.py` 后
  `vim.bo.filetype` 还是空，测试里要显式赋值或手动 `nvim_exec_autocmds("FileType")`
  （`tests/lua/run.lua:212`）。
- `vim.lsp.enable` 对“已经打开的 buffer”补接管有边界：插件在 enable 后自己遍历 buffer 触发
  `FileType`（`lua/zedext/init.lua:294-306`），否则用户得重新 `:e`。
- `zedext mcp` 的 stdio 帧是**每行一个 JSON**，不是 LSP 的 `Content-Length` 头；写入只写
  JSON-lines，读取两种都接受（`crates/cli/src/mcp/mod.rs:1-4`）。
- DAP 扩展只认 `user-installed-path` 给的适配器路径，不给就去 GitHub 下载（宿主不支持）；
  CLI 缺省按适配器名在 `PATH` 找一次，或由 `--adapter-path` 显式指定
  （`crates/cli/src/commands.rs:704-707`）。
- Neovim 的 highlight 只认 `#rrggbb`，Zed 主题里的 `#rrggbbaa` 会被截掉 alpha
  （`lua/zedext/colors.lua:228-235`）。
- 宿主不下载 LSP：扩展要求自动下载时返回 `requires_download`（退出码 5），先自己装好
  `needs_lsp_binary`。
- 缺省 data_dir 是**探测**出来的，不是固定值：`resolve_data_dir()`（`crates/cli/src/commands.rs:884-896`）
  按「显式 `--data-dir` → CLI 缺省 `XDG_DATA_HOME/zedext`（有 `extensions/`）→ Neovim 侧
  `stdpath("data")/zedext`（有 `extensions/`）→ CLI 缺省」挑目录，`pick_data_dir()` 是其中的纯函数
  （`crates/cli/src/commands.rs:869-882`）；走到 Neovim 侧才在 stderr 提示一次。插件侧固定
  `stdpath("data")/zedext`。写测试时别假设两边是同一个目录。
- `support.toml` 编译期嵌入：改白名单后必须 `cargo build --release -p zedext-cli`，否则
  `zedext` 还是旧列表。

## 7. 发布流程

`.github/workflows/release.yml` 由 tag `v*` 触发（`on.push.tags`）。矩阵四个目标：

| target | runner | 产物 |
|---|---|---|
| `x86_64-unknown-linux-gnu` | `ubuntu-22.04` | `zedext-<version>-x86_64-unknown-linux-gnu.tar.gz` |
| `aarch64-unknown-linux-gnu` | `ubuntu-22.04`（`cross` 0.2.5） | 同上换 target |
| `x86_64-apple-darwin` | `macos-15` | `.tar.gz` |
| `aarch64-apple-darwin` | `macos-15` | `.tar.gz` |

流程：`cargo build --release --locked --target <target> -p zedext-cli` → 打包（包内只有
`zedext`）→ 上传 artifact；`release` job 汇总生成 `sha256sums.txt`，用
`.github/release-notes.md` 渲染发布说明，再 `softprops/action-gh-release` 发到 GitHub Release。
runner 一律钉版本，Linux 产物下界是 glibc 2.35，不提供 musl 静态二进制。

发版命令：

```sh
git tag v0.1.0
git push origin v0.1.0
```

**现状**：远端 `origin = git@github.com:dalingng/neovim-zedext.git`（2026-12-07 起），有 `main`
与 `develop` 两条分支。CI 已真跑 4 次：ubuntu 侧三次全绿；`develop@e28eb1e` 那轮的 macOS job 因
GitHub 2026-11-02 下线 `macos-14` 镜像被取消（零步骤），CI 已换 `macos-15`，新矩阵
`ubuntu + macos-15` 还没真跑，macOS 侧仍无证据。release 端到端仍未验：还没打过 `v*` tag（打 tag
是公开动作，由 Human 决定）。

## 8. 改动时的规矩

- 分支模型：`main` 发布线（只由 Human 推进）← `develop` 集成线 ← `feat/<任务>`；
  `develop` 不直接开发，任务分支验收后由 lead 用 `git merge --ff-only` 合入。
- 一个任务 = 一个分支 = 一个 worktree，worktree 放
  `/home/dng/work/neovim-plugins/.worktrees/<分支名去掉 feat/>`（已在 `.gitignore` 的
  `/.worktrees/` 下）；同一文件同一时间只有一个人改。
- 提交前按改动范围跑检查；全量检查在推送/发布前跑一次：
  `cargo fmt --all -- --check`、`cargo clippy --workspace --all-targets -- -D warnings`、
  `cargo test --workspace`、`luacheck lua plugin tests/lua`、
  `stylua --check lua plugin tests/lua`、`nvim --headless -u NONE -l tests/lua/run.lua`。
- CI 的 Lua job 跑 Neovim `stable` 与 `v0.11.3` 双版本（`.github/workflows/ci.yml:20-25`），
  本地至少用当前版本跑一遍；插件最低支持 0.11。
- 交付写清「结果 + 改动文件:行 + 验证证据 + 遗留风险」；跨模块/API 变更先在 Thread 定方案。
