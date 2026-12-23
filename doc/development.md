# neovim-zedext 开发文档

[中文](development.md) · [English](development.en.md)

面向要改这个仓库的人：目录结构、扩展执行链路、接一个新扩展、测试、调试模块、发布与改动规矩。
用户向的安装与使用见 [user-guide.md](user-guide.md)。

## 1. 项目结构

Cargo workspace（`Cargo.toml`：edition 2024、`rust-version = "1.85"`）：

| 路径 | 作用 |
|---|---|
| `crates/cli` | `zedext` 二进制（包名 `zedext-cli`），子命令 `plugin` / `resolve` / `mcp` / `dap`；入口 `crates/cli/src/main.rs`，命令实现在 `crates/cli/src/commands.rs`，MCP 在 `crates/cli/src/mcp/`，DAP 在 `crates/cli/src/dap/`（`mod.rs` 编排、`client.rs` 传输与状态机） |
| `crates/host` | `zedext-host`：wasmtime 组件宿主 + Zed ABI 绑定；`crates/host/src/bindings.rs` 生成绑定，`crates/host/src/lib.rs` 负责实例化与解析，`crates/host/src/state.rs` 实现 host imports，`crates/host/src/abi.rs` 读 `zed:api-version` 自定义段 |
| `crates/registry` | `zedext-registry`：已装扩展的 manifest 读取与判定（`manifest.rs`）、市场目录缓存（`catalog.rs`，`https://api.zed.dev/extensions?max_schema_version=1`）、下载（`download.rs`，`https://api.zed.dev/extensions/<id>/download`）、解包（`unpack.rs`） |
| `crates/host/wit/` | 从 Zed `crates/extension_api/wit/since_v0.6.0/` 复制的 WIT（Apache-2.0，见同目录 `LICENSE-APACHE`）；`extension.wit` 定义 `world extension` |
| `lua/zedext/` | Neovim 插件实现：`init.lua`（setup / resolve / enable）、`config.lua`（默认值）、`completion.lua`（打字补全）、`list.lua`、`picker.lua`、`colors.lua`、`diagnostics.lua`、`health.lua` 等 |
| `plugin/zedext.lua` | 插件入口：定义 `:ZedExt` 命令，把 `refresh` / `info` / `colors` 分派到 `lua/zedext/` |
| `tests/lua/` | Lua headless 测试：自写 runner `run.lua`、夹具 `fake-zedext` 与 `fake-lsp.js`、`e2e-*.lua` |
| `.github/workflows/` | `ci.yml`（Rust + Lua 双 job）与 `release.yml`（tag `v*` 发布） |
| `doc/` | 本文件与用户文档 `user-guide.md`；`zedext.txt` 只是 `:h zedext` 的索引页 |

Rust 侧依赖边界：`crates/host` 不依赖 `crates/registry`；扩展元数据由 CLI 读已装目录里的
`extension.toml` 后以 `ResolveRequest` 传入（`crates/host/src/lib.rs:24-38`）。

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

## 3. 接一个新扩展要做什么（仓库里没有白名单了）

装扩展不再需要在仓库里登记任何东西：`zedext plugin install <id>` 装市场最新版，状态由已装目录里的
`extension.toml` 现算（判定规则见 README「状态判定」）。仓库只提供解析与判定逻辑，元数据全部来自扩展包：

| 来源 | 用途 |
|---|---|
| `extension.toml` 的 `[lib] version` | wasm ABI（`crates/host/src/abi.rs` 再校验一次），不在 `0.6.0–0.7.0` 即 `broken` |
| `[language_servers.<name>]` | 默认 server 取第一个 `opt_in_languages` 为空的，键名进 `plugin list` 的 `needs LSP` 列 |
| `languages/*/config.toml` 的 `path_suffixes` | 合成 Neovim filetype（`filetypes_from_manifest`），自动启用按这些值匹配 |
| 目录条目的 `wasm_api_version` | `plugin catalog` 的三态（`parsable` / `incompatible` / `no-wasm`），目录条目还没装、读不到 manifest |

让一个新扩展真正可用，走一遍：

1. `zedext plugin install <id> --data-dir /tmp/zedext-probe`：解包到
   `<data-dir>/extensions/<id>/<version>/` 并打印实测 sha256；要钉版本就把这个值写下来，下次加
   `--sha256 <hex>` 让它自己校验；
2. 装好 LSP 后跑 `zedext plugin check <id> --data-dir /tmp/zedext-probe`；`plugin list` 里
   `status` 应为 `parsable`、`本机` 列给出绝对路径，否则按 `broken` 的三条原因逐个查；
3. 真 LSP 闭环用 `tests/lua/e2e-admission*.lua` 跑（见第 4 节），新扩展照现有脚本加一个；
4. 跑通了把证据追加到 README「实测记录」——那是记录，不是门禁，**不要在代码里按 id 分支**。

扩展把下载或外部进程放在必经路径上（`download-file`、`github.*`、`process.run-command`）时，本版宿主
一律返回 `unsupported host import`，`resolve` 报 `requires_download`（退出码 5）；这类扩展要等对应
import 实现，见第 2 节。

## 4. 测试策略

### Rust：`cargo test --workspace`

覆盖三个 crate 的单测与集成测试：

- `crates/cli/tests/plugin_cli.rs`、`crates/cli/tests/mcp_stdio.rs`：CLI 解析、`plugin list` 的状态与 JSON 字段、MCP 帧；
- `crates/cli/src/dap/`：假适配器测两种 `initialized` 顺序、`--adapter-cmd` 切分、断点分组、`--config` 解析、退出码映射；
- `crates/host/tests/abi_rejection.rs`：合成了一个声明 `0.0.6` 的最小 wasm，断言被拒绝；
- `crates/host/tests/real_extensions.rs`：用本机已装扩展跑真实 wasm；未设 `ZEDEXT_TEST_DATA_DIR`
  或扩展缺失时整组跳过，CI 无网络也能跑；
- `crates/registry`：`extension.toml` 解析、默认 server 选取、状态判定与目录缓存（`manifest.rs` / `catalog.rs`）。

本机实跑（2026-12-07，`feat/drop-support-toml` 分支；文档改动不影响测试）：

```console
$ cargo test --workspace
...
test result: ok. 52 passed; 0 failed; 0 ignored; ...  # zedext-cli 单测（含 dap / plugin list / catalog）
test result: ok. 8 passed; 0 failed; ...              # dap_run
test result: ok. 6 passed; 0 failed; ...              # mcp_stdio
test result: ok. 4 passed; 0 failed; ...              # plugin_cli（临时 data-dir 造 manifest 夹具）
test result: ok. 25 passed; 0 failed; ...             # zedext-host 单测
test result: ok. 1 passed; 0 failed; ...              # abi_rejection
test result: ok. 1 passed; 0 failed; ...              # real_extensions（未设 data dir，内部跳过）
test result: ok. 22 passed; 0 failed; ...             # zedext-registry（manifest / catalog）
```

8 个测试目标共 119 个测试通过。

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

本机实跑：Neovim 0.12.4 上 182 条 check 全 ok（0.11.6 是 181 条），末行 `PASSED`，退出码 0。

另有多条独立脚本，同样 `nvim --headless -u NONE -l` 跑：

- `tests/lua/defaults.lua`：默认值锚点——`native` / `colors` 默认开，`colors` 三档
  （`"syntax"` / `false` / `true`）的可观测差异（`nvim_get_hl` 的 `Normal` 变不变），
  `$COLORFGBG` 与 `OptionSet background` 的明暗跟随，以及「读不到 Zed 主题时安静降级」。
  它自己把 `XDG_DATA_HOME` / `XDG_CONFIG_HOME` 指到临时目录，不读本机真实 Zed 配置。
- `tests/lua/native-vue.lua`：`vue_ls` 的 tsdk 解析——项目内找到、只在服务器可执行文件旁边
  找到、都找不到（仍 enable、不注入 tsdk，错误交给服务器），以及用户显式给 `init_options` 时原样透传。
- `tests/lua/native-ts.lua`：`ts_ls` 的 tsdk 解析——项目内找到写进 `fallbackPath`（不压过
  workspace）、只在服务器可执行文件旁边找到、都找不到（仍 enable、不注入 tsserver，错误交给服务器），
  以及用户显式给 `tsserver.path` / `fallbackPath` 时原样保留。
- `tests/lua/colors-index.lua`：主题索引缓存——第二次 `discover()` 不再读任何主题文件、
  改文件 / 新增文件 / 换 `zed_data` 目录都会让对应条目失效，以及缓存是垃圾或目录只读时不抛错、
  不 notify；`XDG_CACHE_HOME` 同样指到临时目录。
- `tests/lua/auto-native.lua`：native 已接管的 filetype 让扩展让路——预设 `enabled` 或
  `user-config` 时同 filetype 不再 resolve / notify / 注册 `zedext-<id>`，`vue_ls` 照常
  attach，`native = false` 时扩展路径照旧，自动启用抛错时 ERROR 通知带出错误且不重试；
  假 CLI + 假 LSP，不依赖本机装了什么。
- `tests/lua/health.lua`：`:checkhealth zedext` 的 setup 检查（headless 下把 `vim.health`
  换成收集器；真渲染在 TUI 里看）。
- `tests/lua/native-scss.lua`：`.scss` / `.sass` 的归属——`some_sass` 预设的字段（命令 / filetype /
  settings / 找根标记）、`cssls` 不再认领 scss / sass 而 `.css` / `.less` 仍归它；真起假 LSP
  后 `.scss` / `.sass` attach 到的客户端名是 `some_sass` 且 `gd` / `K` 的 buffer-local 键位照旧装上，
  没装服务器时仍注册并 enable，打开文件交给 Neovim 处理（插件不代报提示）。
- `tests/lua/locations.lua`：`gd` / `gD` 的浮窗接管与 picker 预览——多结果时开浮窗且
  `getqflist()` 为空、`getwininfo()` 里没有 `quickfix == 1` 的窗口，单结果直接跳且 jumplist
  留下原位置，`<C-v>` / `<C-x>` 的分屏方向（`winlayout()`），预览窗的几何与高亮行（宽终端
  右侧、窄终端下方、太小不显示），以及 `grr` 复用同一套预览；LSP 用 `buf_request_all` /
  `get_clients` 桩，不起子进程。
- `tests/lua/git-gutter.lua`：git 显示层的最小闭环——真临时仓库里未改动时 `hunks` 是空表、零 sign，
  改第 3 行后 `hunks[1]` 是 `change` / `start=3` / `count=1` 且 sign 落在第 3 行，删一行得到
  `count=0` / `base_start=5` 的 `delete` 且 sign 落在相邻行；非仓库 / 未跟踪 / `git=false` / 缺 git
  时 `hunks` 是 `nil` 而不是空表、零 sign、零 notify，`:checkhealth zedext` 分别写「已关闭」与缺 git。
- `tests/lua/git-blame.lua`：行内 blame 与变更文件列表——相对时间四档（刚刚 / 分钟前 / 天前 / 只有作者），
  光标停下后行末出一条 `virt_text_pos="eol"` 的 extmark、文本是「作者 · 时间」、光标换到另一行换成
  该行作者、`User ZedextGitUpdate` 后立刻重画且同一时刻只有一条；`inline_blame = false` 与
  `setup({ git = false })` 时零 extmark、零 git 调用、autocmd 已卸；`:ZedExt git status` 的前缀是
  `M` / `?`、已暂存条目带括号说明、内置浮窗里再开一次拿到的是新数据。
- `tests/lua/git-diff.lua`：git 只读查看——真临时仓库里 `]c` / `[c` 的落点（1 → 3 → 15、
  中间行 10 → 15 / 3、最后一处再按不动）、`<leader>zp` 展开的虚拟行文本是 HEAD 侧旧行且
  不改真实行、纯新增 hunk 静默不动、`:ZedExt git diff` 的内容与真 `git diff -- <path>`
  逐行相等；非 git buffer 不绑 `]c` / `[c` 且只给一句中文提示。

### e2e 脚本

`tests/lua/` 下的端到端脚本分两类：

- `e2e-real.lua`（假 LSP 进程 + 真 CLI/wasm）、`e2e-csharp-pull.lua`（csharp pull 诊断）；
- 四个真 LSP 实测脚本：`e2e-admission.lua`（toml/taplo）、`e2e-admission-php.lua`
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
| 适配器 | `adapter_command()` | `--adapter-cmd` 直接切分；否则取已装版本目录、查 wasm、`discover_adapters`、`WasmtimeHost::resolve_dap` 取命令 |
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
- `vim.lsp.buf.definition()` / `declaration()` 在 0.11 与 0.12 上都是结果多于一条就
  `setqflist` + `botright copen`（`runtime/lua/vim/lsp/buf.lua`），屏幕底部开 quickfix 窗口。
  要统一成浮窗就不能调它们：`gd` / `gD` 走 `locations.show()` 自己发请求
  （`lua/zedext/locations.lua`），条目构造与跳转和 `grr` 共用一份。测「不开 quickfix」要同时
  断言 `getqflist()` 为空与 `getwininfo()` 里没有 `quickfix == 1` 的窗口。
- `vim.lsp.enable` 对“已经打开的 buffer”补接管有边界：插件在 enable 后自己遍历 buffer 触发
  `FileType`（`lua/zedext/init.lua:294-306`），否则用户得重新 `:e`。
- `setup()` 里 native 预设必须早于 `setup_auto_enable()`：`setup()` 会补扫已经打开的
  buffer，只有 native 的 `state` 先就位，已接管的 filetype 才能让扩展让路
  （`lua/zedext/init.lua:585-591`；判定在 `native.claims`，`lua/zedext/native.lua:265`）。
- `zedext mcp` 的 stdio 帧是**每行一个 JSON**，不是 LSP 的 `Content-Length` 头；写入只写
  JSON-lines，读取两种都接受（`crates/cli/src/mcp/mod.rs:1-4`）。
- DAP 扩展只认 `user-installed-path` 给的适配器路径，不给就去 GitHub 下载（宿主不支持）；
  CLI 缺省按适配器名在 `PATH` 找一次，或由 `--adapter-path` 显式指定
  （`crates/cli/src/commands.rs:704-707`）。
- Neovim 的 highlight 只认 `#rrggbb`，Zed 主题里的 `#rrggbbaa` 会被截掉 alpha
  （`lua/zedext/colors.lua:380-387`）。
- 主题发现走磁盘索引缓存：`M.discover()` 只 `uv.fs_stat` 每个主题文件，命中就复用
  `stdpath("cache")/zedext/themes-index.json` 里的 `name / appearance / index`。键是文件绝对
  路径（`zed_data` / `config_dir` 覆盖天然分开），值带 mtime/size，`v` 不认识就当没有重扫；
  条目只留本次 glob 到的路径，删掉缓存文件即强制重建。主题正文仍由 `M.load()` 按需读，不进
  缓存（`lua/zedext/colors.lua:135-220`）。`decode_jsonc` 先直通 `vim.json.decode`，失败才逐字符
  剥 JSONC 注释（`lua/zedext/colors.lua:106-129`），所以纯 JSON 的主题文件没有解析开销。
- 宿主不下载 LSP：扩展要求自动下载时返回 `requires_download`（退出码 5），先自己装好
  `needs_lsp_binary`。
- 缺省 data_dir 是**探测**出来的，不是固定值：`resolve_data_dir()`（`crates/cli/src/commands.rs:884-896`）
  按「显式 `--data-dir` → CLI 缺省 `XDG_DATA_HOME/zedext`（有 `extensions/`）→ Neovim 侧
  `stdpath("data")/zedext`（有 `extensions/`）→ CLI 缺省」挑目录，`pick_data_dir()` 是其中的纯函数
  （`crates/cli/src/commands.rs:869-882`）；走到 Neovim 侧才在 stderr 提示一次。插件侧固定
  `stdpath("data")/zedext`。写测试时别假设两边是同一个目录。
- 仓库里不含任何扩展元数据：`plugin list` 只列已装目录里的 `extension.toml`，一条没装就只有表头。
  写测试时夹具必须自己造 manifest（见 `crates/cli/tests/plugin_cli.rs` 的 `write_extension`）。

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
  `stylua --check lua plugin tests/lua`、`nvim --headless -u NONE -l tests/lua/run.lua`、
  `nvim --headless -u NONE -l tests/lua/defaults.lua`、
  `nvim --headless -u NONE -l tests/lua/health.lua`。
- CI 的 Lua job 跑 Neovim `stable` 与 `v0.11.3` 双版本（`.github/workflows/ci.yml:20-25`），
  本地至少用当前版本跑一遍；插件最低支持 0.11。
- 交付写清「结果 + 改动文件:行 + 验证证据 + 遗留风险」；跨模块/API 变更先在 Thread 定方案。
