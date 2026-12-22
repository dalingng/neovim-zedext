# neovim-zedext

[中文](README.md) · [English](README.en.md)

用 Neovim 当 UI、把 [Zed](https://zed.dev) 的**语言类扩展**翻译成 Neovim 原生 LSP 配置的插件。
配套一个 CLI `zedext`：下载扩展、校验、解包、用自研 wasmtime 宿主解析出 LSP 启动命令；
除 `zedext mcp`（给 agent 的 stdio MCP server，按需手动起）外**不跑常驻服务**。

**本插件不默认启用任何语言**：Zed 市场里的扩展任意一个都能装——装最新版、打印实测 sha256，
要钉版本就自己加 `--sha256`。装完按扩展自带的 `extension.toml` 静态判定状态
（`parsable` / `language-only` / `broken`），你在 `:ZedExt` 里挑着装、挑着启用，装哪门只有哪门生效
（和 Zed 里装扩展是同一个动作）。

> **状态：阶段 2（真实 wasmtime 宿主，只做 0.6.0 世界）。**
> 支持扩展声明 ABI **0.6.0–0.7.0**（生态里 0.7.0 占约 59%，两者合计约 68%）；
> 其它版本明确返回 `unsupported_abi`（退出码 3）。状态由 `plugin list` 现算（`parsable` /
> `language-only` / `broken`），"我们实测过哪些"只是记录，不构成任何准入承诺。

## 快速开始（三步）

**1. 用插件管理器装本插件**（以 [lazy.nvim](https://github.com/folke/lazy.nvim) 为例，新建
`~/.config/nvim/lua/plugins/zedext.lua`）：

```lua
return {
  "dalingng/neovim-zedext",
  -- lazy.nvim 默认延迟加载；本插件要在 FileType 上生效，别用 event = "VeryLazy" 之外的花活
  config = function()
    require("zedext").setup({})
  end,
}
```

CLI 不用手装：第一次启动发现没有会弹浮窗问（见下一步）。重启 nvim，`:Lazy` 里能看到
`neovim-zedext` 就装好了（`:Lazy sync` 手动同步）。

**2. 装 `zedext` CLI**（插件本身不带二进制，得单独放一个）：

最省事的是让插件自己问：装好插件后第一次启动 Neovim，发现没有 CLI 会弹浮窗——选「A 从 Releases
下载」就装到 `<插件目录>/bin/zedext`；本机有 cargo 还可以选「B 用 cargo 本地编译」。之后随时用
`:ZedExt cli` 重来；不想被问就 `setup({ cli = { auto_install = false } })`。

也可以手动一条命令装进 `PATH`（不需要 Rust，装到 `${ZEDEXT_BIN_DIR:-$HOME/.local/bin}`）：

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
```

插件依次找 `<插件目录>/bin/zedext`、`<插件目录>/target/release/zedext`，最后 `PATH` 里的 `zedext`
（`vim.fn.exepath`）——装到 `~/.local/bin` 且该目录在 `PATH` 里就能直接用；想钉死某个 binary 就
`setup({ bin = ... })`，也可以直接把 CLI 装进插件目录：

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh \
  | bash -s -- --bin-dir ~/.local/share/nvim/lazy/neovim-zedext/bin
```

手动下预编译包、平台对照表与校验见[安装](#安装)。装完确认插件找得到（打印 `nil` 就是没指对）：

```sh
nvim --headless "+lua print(vim.inspect(require('zedext.config').find_bin()))" +qa
```

**3. 呼出选择器装语言扩展**：

```
:ZedExt          " 或默认键位 <leader>zx
```

弹出可筛选的列表（装了 telescope.nvim / fzf-lua / snacks.nvim 就用它们，都没有则用内置浮窗；
输入 `php` 之类关键字过滤）→ `<CR>` 选扩展 → 选「安装 / 更新」→ 装完再呼出一次选「启用」。
之后打开 `.php` 文件就有补全与诊断（LSP 二进制要自己先装好，见「使用」里的说明）。

## 管理语言支持（`zedext plugin`）

语言支持（扩展 / 它要用的 LSP 二进制 / 自检）全归 `zedext plugin` 管，跟 MCP、DAP 没关系。
插件固定用 `stdpath("data")/zedext`（Linux 上是 `~/.local/share/nvim/zedext`）；CLI 不给
`--data-dir` 时先看 `~/.local/share/zedext`，没有已装扩展就回落到插件那份并在 stderr 提示一行。

### `zedext plugin list`：已装扩展 + 版本 + 本机 LSP

```console
$ zedext plugin list --data-dir ~/.local/share/nvim/zedext
id             name             status          installed  needs LSP             本机
csharp         C#               parsable        1.3.0      csharp-ls             /home/dng/.local/bin/csharp-ls
php            PHP              parsable        0.5.4      intelephense          /home/dng/.local/bin/intelephense
ruby           Ruby             parsable        0.16.22    ruby-lsp              /home/dng/.local/bin/ruby-lsp
sql            SQL              language-only   1.1.8      -                     -
toml           TOML             parsable        1.1.0      taplo                 /home/dng/.local/bin/taplo
`?` = 命令由扩展 wasm 决定，本命令静态判不了，跑 `zedext plugin check <id>` 看结果
`-` = 扩展没声明要 LSP；`✗` = 按 manifest 的 server 键当二进制名没找到
`needs LSP` 与 `✗` 都是静态推断（manifest 没有二进制字段，server 键只是社区惯例）：
`✗` 不代表这扩展用不了，真命令由 wasm 决定，跑 `zedext plugin check <id>` 看结果
```

- 只列**这个 data-dir 里真的装着的**扩展（`installed` 是版本号），一条没装就是空表；
- `status` 是静态判定的三态：`parsable`（manifest 可读 + ABI 在 0.6.0–0.7.0 + 有默认 server）、
  `language-only`（纯语法，有高亮无 LSP）、`broken`（manifest 读不出 / ABI 越界 / 所有 server
  都要用户 opt-in）；
- `needs LSP` 取扩展 `[language_servers.<name>]` 的键（与它声明的语言同名时给 `-`，那种情况只有
  `check` 跑一次解析才拿得到真名字）；
- `本机` 与 `resolve` / `check` 走同一份解析：先找 `<扩展安装目录>/<二进制名>`（扩展自己下载二进制的
  落点），没有再按 basename 回退 `PATH`，命中就打印绝对路径；`✗` = 按静态推断的二进制名两处都没有找着（**不代表扩展用不了**，真名跑
  `check` 才知道）；`?` = 命令由扩展 wasm 决定（如 `neocmake` 的键 `cmake`），静态判不了，得跑
  `zedext plugin check <id>`；`-` = 扩展没声明 server（纯语法），不涉及 LSP。表格下面那几行就是这份
  图例（这条命令不下载任何东西）；
- `--json` 给插件和脚本用：字段集固定（`id` / `name` / `version` / `abi` / `archive_sha256` /
  `status` / `capabilities` / `language_servers` / `needs_lsp_binary` / `known_limits` /
  `host_imports` / `filetypes` / `installed` / `lsp{binary,path,required}`），取不到的给
  `null` / 空数组，键一个不少；
- `filetypes` 从扩展自带的 `languages/*/config.toml` 的 `path_suffixes` 合成，插件就拿它映射
  Neovim filetype，装 `sql` / `neocmake` 这类扩展 Lua 侧不用改一行。

### `zedext plugin install <id>`：装扩展，顺手交代 LSP 缺什么

```console
$ zedext plugin install csharp --data-dir ~/.local/share/nvim/zedext
installed /home/dng/.local/share/nvim/zedext/extensions/csharp/1.3.0
LSP csharp-ls: /home/dng/.local/bin/csharp-ls
```

LSP 解析不到（扩展目录和 `PATH` 都没有）时不升级成失败（扩展确实装好了，退出码仍是 0），只把缺的
二进制和复核命令打出来：

```console
$ zedext plugin install php --data-dir /tmp/zedext-readme-68
installed /tmp/zedext-readme-68/extensions/php/0.5.4
LSP intelephense: ✗ 本机没有
缺少 LSP 二进制 intelephense：装进 PATH，或放进扩展目录 /tmp/zedext-readme-68/extensions/php/0.5.4；装好后用 `zedext plugin check php --data-dir /tmp/zedext-readme-68` 复核（安装方式见 README「管理语言支持」）
```

不限制装哪个扩展，一律装市场上的最新版：

- 下载入口 `https://api.zed.dev/extensions/<id>/download`，装完打印实测 sha256；
- 要钉版本就把 sha256 自己记下来，下次加 `--sha256 <hex>` 校验（不符即失败，信息里带期望与实测）；
- **没有「版本 + sha 钉死」能力了**：下载入口永远给最新版，sha 只对具体版本有效，所以仓库里不再
  维护任何版本表。

```console
$ zedext plugin install sql --data-dir /tmp/zedext-readme-56
sha256 6a27b9f4a9b6db34612d31aded30594d9ee69745ba470cd6e7fb12562faec393
installed /tmp/zedext-readme-56/extensions/sql/1.1.8
```

版本号不用预先知道：解包后从扩展自带的 `extension.toml` 读，落到
`<data_dir>/extensions/<id>/<version>/`。

### `zedext plugin check <id>`：自检

等价于旧版的 `verify`（旧名保留到 1.0），输出与 JSON 结构完全不变（LSP 在不在、扩展能不能解析出命令）。
任何已装扩展都能自检：读已装目录的 manifest 取 server，跑一次解析拿命令；纯语法扩展没有外部
依赖，直接算通过（`ok` 为 `true`、`command` 为 `null`，另给一条 `note`）：

```console
$ zedext plugin check csharp --data-dir ~/.local/share/nvim/zedext
{"command":"/home/dng/.local/bin/csharp-ls","id":"csharp","ok":true}
```

扩展声明的相对命令（如 `languages/neocmakelsp`）先按 `<扩展安装目录>/<命令>` 解析，没有再按
basename 找 `PATH`；解析顺序见 `doc/user-guide.md` 的 `plugin check` 一节。
manifest 没有二进制字段，所以 `check` 会先按「server 键 = 二进制名」猜一个——这只当提示：猜的名字
本机没有**不再短路**，照样跑 wasm 按真实命令判定（scss 扩展就是这种，`scss-lsp` 实际调的是
`vscode-css-language-server`）。要指定解析哪一台服务器加 `--server <id>`（`[language_servers.<id>]`
的键名），未知 id 会列出可用的名字。

### `zedext plugin preflight <id>`：静态自检（不实例化 wasm）

```console
$ zedext plugin preflight sql --data-dir /tmp/zedext-readme-56
扩展 sql 1.1.8（/tmp/zedext-readme-56/extensions/sql/1.1.8）
language: 通过（1 个语言、1 个 filetype；grammar: sql）
lsp: 不可用：没有 extension.wasm（纯语法扩展，不提供 LSP）
dap: 不可用：未声明 debug_adapters
snippets: 不可用：未声明或文件缺失
```

只读扩展包里的文件与 wasm 导入表（wasmtime 编译一次、不跑 `init-extension`），所以没有副作用，
也不要求本机装好 LSP。`--json` 给四类判定：`{"language":{"ok","languages","filetypes","grammars",
"problems"},"lsp":{"ok","status","reason","servers","abi","needs_download"},"dap":{"ok","adapters"},
"snippets":{"ok","files"}}`。

`lsp.status` 三态 `ok` / `unavailable` / `unknown`，读 JSON 请以它为准：`ok` 字段只在 `status` 为
`ok` 时是 `true`，而 `unknown`（命令由 wasm 决定、要靠扩展自下载）时 `ok` 的 `false` 不代表不可用，
判决要跑 `zedext plugin check <id>`。`needs_download` 是静态初筛而不是判决：它只扫导入表，`PATH` 里
已有二进制时那条下载路径根本不走，所以会高估；完整口径见 `doc/user-guide.md` 的 `preflight` 一节。

### `zedext plugin catalog`：市场目录 + 本地已装状态

```console
$ zedext plugin catalog --data-dir ~/.local/share/nvim/zedext
language (365)
html                     HTML                         0.3.2              parsable
toml                     TOML                         1.1.0              parsable
java                     Java                         6.8.30     [已装]  parsable

dap (15)
...

snippets (44)
...
```

数据源 `https://api.zed.dev/extensions?max_schema_version=1`，缓存在 `<data_dir>/catalog.json`，
24 小时内不重复拉网（`--refresh` 强制刷新；网络失败回落到旧缓存并提示，不硬失败）。
`--json` 契约：`{"extensions":[{"id","name","version","abi","categories","installed","status",
"reason"}]}`——`categories` ⊆ `["language","dap","snippets"]` 取自 `provides`，`status` 是
`parsable` / `incompatible`（ABI 越界）/ `no-wasm`（纯语法扩展，没有 wasm 组件），`reason` 给能
静态判定的不可用原因，没问题时是 `null`。

### 扩展要用的 LSP：得自己装

本仓库**不代下载 LSP**（没有稳定的下载来源表），扩展声明的键就是二进制名：

| 扩展 | 状态 | 需要装好的 LSP |
|---|---|---|
| `toml` | parsable | `taplo`（`cargo install taplo-cli` / npm / 发行版包） |
| `php` | parsable | `intelephense`（`npm i -g intelephense`） |
| `ruby` | parsable | `ruby-lsp`（`gem install ruby-lsp`） |
| `csharp` | parsable | `csharp-ls`（`dotnet tool install -g csharp-ls`）+ .NET SDK；诊断要开 `diagnostics = { pull = { "csharp" } }` |
| `emmylua` | parsable | 需自备 `emmylua_ls`（扩展支持在 PATH 缺失时自动下载 LSP，第一版不支持） |
| `zig` | parsable | 需自备 `zls`（同上） |
| `lua` | broken | 需自备 `lua-language-server`；扩展取 LSP 时必然请求 `github.latest-github-release`，第一版宿主不实现该 import，`resolve` 必报 `requires_download` |

旧名 `zedext list` / `zedext install` / `zedext verify` 保留到 1.0，执行时在 stderr 提示一次迁移；
`zedext --help` 里只出现 `plugin`。

## 给 agent 用：MCP（`zedext mcp`）

`zedext mcp` 起一个 stdio MCP server，把语言服务器的语义能力（定义 / 引用 / 悬浮 / 诊断 /
符号 / 跳实现 / 重命名 / 代码动作）交给 agent。**agent 不需要 Neovim**：它和插件共用同一个
`zedext` 与同一份扩展安装目录。

前置条件只有一条：先按上一节把扩展装好、`zedext plugin check <id>` 通过（LSP 二进制在 `PATH`
里、扩展能解析出命令）；`--data-dir` 指向装着扩展的那份目录。

### 1. 装 `zedext`

```sh
cargo install --path crates/cli    # 需要 Rust 1.85+；或下 release 预编译包解压进 PATH
zedext mcp --help                   # 装好的自检
```

### 2. 配 MCP 客户端

```json
{
  "mcpServers": {
    "zedext": {
      "command": "zedext",
      "args": ["mcp", "--data-dir", "/home/me/.local/share/zedext"]
    }
  }
}
```

九个工具。位置类参数统一 `{ file, line, column }`（1-based，`column` 按字节）；`symbols` /
`diagnostics` 只要 `file`，`rename` 多一个 `new_name`，`code_action` 可用 `end_line` /
`end_column` 扩到多行（缺省到当前行行尾）：

| 工具 | 调用的 LSP 请求 |
|---|---|
| `definition` | `textDocument/definition` |
| `references` | `textDocument/references`（含声明本身） |
| `hover` | `textDocument/hover` |
| `diagnostics` | `textDocument/diagnostic`（主动 pull；push 型服务端读已送达的缓存） |
| `symbols` | `textDocument/documentSymbol` |
| `type_definition` | `textDocument/typeDefinition` |
| `implementation` | `textDocument/implementation` |
| `rename` | `textDocument/rename`（只返回跨文件 edits，不落盘） |
| `code_action` | `textDocument/codeAction`（edits / needsCommand / disabled，不执行） |

**写操作不落盘**：`rename` / `code_action` 只返回 edits 与命令标记，改文件由调用方决定；
服务端的 `workspace/applyEdit` 一律回 `applied: false`。

**帧格式**：MCP 的 stdio transport 是**每行一个 JSON**（JSON-lines），不是 LSP 的
`Content-Length` 头——写入只按 JSON-lines，读取两种都接受（见「MCP 实测记录」）。

语言服务器按「客户端 + 项目根」懒启动并复用：同一个项目里连问十个文件只起一个进程；
项目根按 `*.csproj` / `composer.json` / `Cargo.toml` / `package.json` / `go.mod` /
`pyproject.toml` / `Gemfile` / `.git` 向上找。stdin EOF 时关掉所有子进程再退出。

**调试脚注**：`--lsp` 跳过扩展解析、直接把命令交给这个 MCP 进程（`zedext mcp --lsp "csharp-ls"`），
只影响这一次进程，**不是安装方式**——装扩展、装 LSP 走上一节的 `zedext plugin`。

## 能覆盖哪些语言，覆盖不了哪些

Zed 把语言支持分成两类，这个切面决定了本插件的能力边界：

- **Zed 原生内置**（LSP 由 Zed 自己调，走 `crates/languages/src/` 的 Rust 代码，**不经扩展**）：
  Bash、C、C++、CSS、Diff、Env、Go、JavaScript、JSON、Markdown、Python、Rust、Tailwind CSS、
  TypeScript、YAML。来源：[zed.dev/docs/languages](https://zed.dev/docs/languages.md) 里带
  `*` 标记的条目。
- **marketplace 扩展形式的语言支持**（本插件能翻译的）：PHP、Java、Kotlin、Zig、Lua、Swift、
  C#、Dart、Elixir、Haskell、Ruby、Scala、Nix、Terraform、Dockerfile、TOML 等。

所以：

- **主流语言不走扩展**。Rust/Go/Python/TS 在 marketplace 里根本没有对应的语言服务器扩展
  （`api.zed.dev/extensions/rust` 直接返回空数组），装上本插件也变不出来。Go / Rust / TS 走插件
  内置的「原生语言预设」（`setup()` 后默认开，见「原生语言预设」一节）；C/C++、Bash、Python
  也在这份预设里（`clangd` / `bash-language-server` / `basedpyright` 或 `pyright`）。
- 本插件吃的是**长尾语言扩展**——那些社区用 `zed_extension_api` 写、把 LSP 包装成 Zed 扩展的
  语言。`toml` 能成，正因为 TOML 不在原生列表里。

## 除了语言服务器，Zed 扩展还能带什么

Zed 扩展 manifest 能声明的类别（`zed/crates/extension/src/extension_manifest.rs`）：

| 类别 | 作用 | 本插件 |
|---|---|---|
| `language_servers` | LSP 命令、初始化参数、settings | **支持**——本插件只做这一项 |
| `languages` + `grammars` | 语言定义与 tree-sitter grammar（高亮） | 未做（Neovim 要编译好的 parser，见上节用 nvim-treesitter） |
| `themes` / `icon_themes` | 编辑器配色 / 文件图标 | 配色**做了**（Zed 主题 JSON → highlight，见「配色」）；图标未做 |
| `snippets` | 代码片段 | 未做（可转 `vim.snippet` / LuaSnip，暂不做） |
| `debug_adapters` / `debug_locators` | 调试适配器（DAP） | **做了**：`zedext dap <id>` 解析启动命令，`zedext dap run` 跑一次（断点/单步/求值）；交互式前端（nvim-dap）未接 |
| `context_servers` | MCP 上下文服务器 | 未做（Zed 助手侧协议，无对应物） |
| `slash_commands` | 助手斜杠命令 | 未做（无 Neovim 对应物） |
| `language_model_providers` | AI 模型提供方 | 未做（无对应物） |

所以「Zed 插件能用」在本插件里等于「Zed 语言扩展里的 LSP 能用」；其余类别要么没有 Neovim 对应物，
要么需要另写适配层，当前版本不做。

## 组成

| 部分 | 作用 |
|---|---|
| Lua 插件 | `:ZedExt` 已装扩展列表、安装/启用/停用、写 `vim.lsp.config` / `vim.lsp.enable` |
| `zedext` CLI | `list` / `install` / `resolve` / `verify`，每次调用起停 |
| `crates/host` | wasmtime 组件宿主：实例化扩展 wasm、实现 0.6.0 世界的全部 import、取 LSP 命令 |

## 安装

两件事：Lua 插件（**整仓安装**：管理器 clone 全仓，仓库跟踪文件 1.1 MB，没有 lua-only 分支/子仓库）
+ `zedext` CLI（不在包里，单独装）。第一次启动时插件发现没有 CLI 会弹浮窗问装法。

### ① 插件（管理器整仓安装）

```lua
-- lazy.nvim
{ "dalingng/neovim-zedext", config = function() require("zedext").setup() end }
```

```lua
-- vim.pack（0.12+）
vim.pack.add({ "https://github.com/dalingng/neovim-zedext" })
require("zedext").setup()
```

```vim
" vim-plug
Plug 'dalingng/neovim-zedext'
lua require("zedext").setup()
```

`install.sh` 装完 CLI 会打印五段可直接粘贴的片段（lazy.nvim / vim.pack / vim-plug / dein.vim /
mini.deps），复制即可；vim-plug 那段在 init.vim 已有 `plug#begin()/end()` 时只抄 `Plug` 行和最后的
`lua` 行。插件只依赖 Neovim ≥ 0.11 的 `vim.lsp.config`；`plugin/zedext.lua` 只注册
`:ZedExt`，**键位 / 自动按 filetype 启用 / 补全 / `native` 预设 / Zed 配色都要调了 `setup()` 才生效**，
正常用法是调一次 `setup({})`，且要赶在第一次 `FileType` 前，别 lazy-load 到 `VeryLazy` 之后；不调
`setup()` 时 `:checkhealth zedext` 会警告。

mini.deps / dein.vim、本地 clone 目录（`rtp` / `pack/` / lazy `dir` 三选一）见
[用户指南 · 安装](doc/user-guide.md#安装)。

### ② CLI（四选一）

- **自举**（默认开）：第一次启动 Neovim 发现没有 CLI 会弹浮窗——A 从 Releases 下载（调 `install.sh`
  装到 `<插件目录>/bin/zedext`）、B 用 cargo 本地编译（本机有 cargo 才出现，产物在
  `target/release/zedext`）、C 先算了；一条路失败会先提示另一条。`:ZedExt cli` 随时重来，
  `setup({ cli = { auto_install = false } })` 关掉。
- **install.sh**（最短一条路径，装进 `PATH`）：

  ```sh
  curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
  ```

- **源码编译**（Rust 1.85+；产物 `target/release/zedext` 第二档直接认，不用配 `PATH`）：

  ```sh
  cargo build --release -p zedext-cli
  ```

- **手动下 release 包**放 `<插件目录>/bin/`，平台表与校验见 [用户指南 · 安装](doc/user-guide.md#安装)。

网络不通：`ZEDEXT_BASE_URL=<镜像>` 覆盖下载基址（`install.sh` 与自举浮窗都认），或直接走源码编译。
界面中英双语跟系统语言走（通知 / 键位说明 / 浮窗文案 / `:checkhealth`），`:ZedExt lang en` 随时切；
译文是标准 gettext 目录（`locale/en/LC_MESSAGES/zedext.po`，纯 Lua 生成 `.mo`），细节见
[用户指南 · 语言（中英）](doc/user-guide.md#语言中英)。
Linux x86_64 / arm64、macOS Intel / Apple Silicon；**Windows 原生不支持**（WSL 按 Linux 装）。

调完 `setup({})` 默认就有两件事：本机装了的 `gopls` / `rust-analyzer` / `ts_ls` 等原生预设自动接上，配色只铺 Zed 的语法色、**保留你终端的底色与字色**。想改：

```lua
require("zedext").setup({})                          -- 默认：原生预设 + Zed 语法色
require("zedext").setup({ native = false })          -- 不要原生预设
require("zedext").setup({ colors = false })          -- 配色完全不动
require("zedext").setup({ colors = true })           -- 整片 Zed 主题（含背景）
require("zedext").setup({ colors = "LazyVim Moon" }) -- 指定一个 Zed 主题
```

插件按下面的顺序找 CLI（细节见 [用户指南 · 安装](doc/user-guide.md#安装)）：

| 顺序 | 位置 |
|---|---|
| 0 | `setup({ bin = "/path/to/zedext" })`（显式指定，优先一切） |
| 1 | `<插件目录>/bin/zedext`（自举 / `install.sh --bin-dir ./bin` 落这里） |
| 2 | `<插件目录>/target/release/zedext`（源码编译产物） |
| 3 | `PATH` 里的 `zedext`（脚本默认落 `~/.local/bin`） |


## 使用

### 装一个语言扩展（完整流程）

```
1) :ZedExt（或 <leader>zx）      → 安装窗口：<Tab> 或 1/2/3 切分类，直接打字实时过滤
2) 挑一个未装的，<CR>            → 直接安装：下载 wasm、校验 sha256、解包（装完行变 ✓，窗口不关）
3) 再 <CR> 这条已装条目          → 动作菜单：启用 / 停用 / 更新（启用 = 解析 LSP 命令并 enable）
4) 打开对应文件                  → 客户端 attach，补全/诊断来自扩展声明的那个 LSP
```

有的扩展依赖的 LSP 需要你自己先装（`plugin list` 的 `needs LSP` 列非 `-` 就说明要它）：扩展 → LSP
的完整对照表见「管理语言支持（`zedext plugin`）」一节。

LSP 命令解析不出来时 `enable` 会报 `lsp_missing`（退出码 6）并给出缺哪个命令（相对命令先看扩展
安装目录、再按 basename 找 `PATH`）。装好后
`:ZedExt refresh` 清一次解析缓存，或重启 nvim。

### 命令与 API

- `:ZedExt`（`:ZedExt install` 同义）— 安装窗口：分类页签 / 打字过滤 / 已装三态筛选（`<C-e>`）；
  `<CR>` 未装直接装、已装进动作菜单（启用 / 停用 / 更新），键位见用户指南「安装窗口内键位」。
- `:ZedExt colors [主题名]` — 用 Zed 主题配 Neovim 配色：无参弹主题浮窗（选中立即生效），
  带名字直接应用；见「配色」。
- `:ZedExt refresh` — 清空已解析结果缓存（装好 LSP 或更新扩展后重解析用）。
- `:ZedExt info` — 当前 buffer 的语言状态（谁在管这个文件），一行看完：
  `ft=go · 扩展: - · LSP: gopls · 原生预设: gopls 已启用`。排查「打开文件没反应」先跑它；
  看引用/调用列表按 `grr`（浮窗，见「键位」）。
- `:checkhealth zedext` — CLI 是否可执行、data_dir、已启用列表、依赖的 LSP 是否在 PATH；
  排查问题时先跑这个。
- Lua API：`require("zedext").install(id)`、`.enable(id, { settings = ... })`、`.disable(id)`、
  `.list_extensions()`、`.resolve(id, worktree)`、`.refresh()`、`.explain_error(err, ext)`。
- `enable(id)` 会对**已经打开**的匹配缓冲区立即 attach：启动时启用或开 nvim 后手动启用，
  都不需要再 `:e` 一次。
- `root_dir` 按 buffer 找根：从文件所在目录向上找 `.git` / `Cargo.toml` / `composer.json` /
  `Gemfile` / `package.json`，找不到就退到文件所在目录，最后才是 cwd；`enable` 时的 resolve
  用同一个找根函数（当前 buffer）。跨目录打开的文件不会被 LSP 判成 excluded。

### 自动启用（按文件类型）

装好并用 `:ZedExt` 启用扩展后，不需要每次手动开：`setup()` 会装一个 `FileType` autocmd，
**打开文件时**才按状态为 `parsable` 的已装扩展声明的 `filetypes` 解析并启用对应语言，启动阶段
不再全量 spawn 子进程。

- 每个扩展每会话**最多解析一次**（成功或失败都记账，不会每开一个文件都 spawn）；
  失败只提示一次，装好 LSP 后 `:ZedExt refresh`（或 `<leader>zr`）可重试。
- 没有扩展认领的 filetype（`text` / `markdown` 等）**一个子进程都不起**；`language-only` /
  `broken` 的扩展不会被自动启用。
- 已被 `native` 预设接管的 filetype（预设 `enabled`，或你自己配了同名客户端）不再跑扩展那条路：
  同一 filetype 只挂一个客户端，也不会冒「需要自动下载 LSP」。
- 完全关闭：`setup({ auto_enable = false })`；手动在 `:ZedExt` 里启用/停用的路径不受影响。

### 原生语言预设（Go / Rust / TS 这些没有扩展的）

上面那条路径只翻译 **Zed 扩展**。Go / Rust / TypeScript 这类是 Zed 内置语言，marketplace
里没有对应扩展——所以插件另给一条**不属于 Zed 扩展**的路径：内置一份
filetype → 常见 LSP 的表，装了就接上，没装自动跳过。

默认 **开**：`setup({})` 就会把本机装了的预设接上，没装的自动跳过，不会替你起一个不存在的
进程。要关、要挑、要改命令：

```lua
require("zedext").setup({
  -- native = true,                        -- 默认值：全部预设（本机装了的那些）
  -- native = false,                       -- 全关
  -- native = { go = true, rust = false },          -- 按语言 / 客户端名挑
  -- native = { gopls = { cmd = { "/opt/gopls" } } }, -- 顺便覆盖命令等字段
})
```

| 预设（客户端名） | 命令 | filetype | 找根标记 |
|---|---|---|---|
| `gopls` | `gopls` | go / gomod / gowork / gotmpl | `go.work`、`go.mod`、`.git` |
| `rust_analyzer` | `rust-analyzer` | rust | `Cargo.toml`、`.git` |
| `ts_ls` | `typescript-language-server --stdio` | js / jsx / ts / tsx | `tsconfig.json`、`jsconfig.json`、`package.json`、`.git` |
| `vue_ls` | `vue-language-server --stdio` | vue | `package.json`、`.git` |
| `yaml_ls` | `yaml-language-server --stdio` | yaml | `.git` |
| `jsonls` | `vscode-json-language-server --stdio` | json / jsonc | `.git` |
| `cssls` | `vscode-css-language-server --stdio` | css / less | `.git` |
| `some_sass` | `some-sass-language-server --stdio` | scss / sass | `.git` |
| `clangd` | `clangd` | c / cpp | `compile_commands.json`、`compile_flags.txt`、`CMakeLists.txt`、`.clangd`、`.git` |
| `bashls` | `bash-language-server start` | sh | `.git` |
| `basedpyright` | `basedpyright-langserver --stdio`（没装就退到 `pyright-langserver --stdio`） | python | `pyproject.toml`、`setup.py`、`setup.cfg`、`requirements.txt`、`pyrightconfig.json`、`.git` |
| `tailwindcss` | `tailwindcss-language-server --stdio` | astro / css / eruby / heex / html / js / jsx / php / svelte / ts / tsx / vue | `tailwind.config.{js,cjs,mjs,ts}`、`package.json`、`.git` |

- 三条服务器的装法：`clangd` 用各发行版的包管理器（`apt install clangd` / `brew install llvm`）；
  `bash-language-server` 与 `basedpyright` 走 npm：`npm i -g bash-language-server`、
  `npm i -g basedpyright`（Neovim 圈常见的 `pyright` 也行，`npm i -g pyright`，两个都装时用前者）。
- 只对 `vim.fn.executable(cmd[1]) == 1` 的预设 `vim.lsp.config` + `vim.lsp.enable`；**没装就跳过**，
  `:checkhealth zedext` 的 `native=` 那行会写「缺 gopls」，`:ZedExt info` 也一样。
- 打开缺依赖的文件会 **WARN 一次**（每条预设每会话一次）：会点出缺的客户端、给一行能直接复制的
  安装命令，并指向 `:ZedExt info`。就是一句 `vim.notify`——不弹选择框、不阻塞。不喜欢就
  `setup({ native = { notify_missing = false } })` 关掉（默认开）。
- `tailwindcss` 只在该项目**真用到**时才挂、才提示：根目录有 `tailwind.config.{js,cjs,mjs,ts}`，或根
  `package.json` 的 `dependencies` / `devDependencies` 里有 `tailwindcss`；没信号的普通 TS / JS /
  Vue 项目不启动它（否则 `gd` 会把无关的 tailwindcss 客户端算进来、报「不支持跳定义」）。
- `scss` / `sass`（缩进语法）交给 `some_sass`：Zed 的 scss 扩展声明了两个 server，默认那个
  `scss-lsp` 实际包的是 `vscode-css-language-server`，第二个 `some-sass-lsp` 才是 some-sass。
  装法：`npm i -g some-sass-language-server`；`.css` / `.less` 仍归 `cssls`。
  预设自带 `settings = { somesass = {} }`：服务器初始化时要这份配置，Neovim 对没配过的
  section 回 null 它就不扫工作区，`@use` / `@forward` 的变量、混入跨文件跳转（`gd` / `grr`）
  会全空。
  想换命令：`setup({ native = { scss = { cmd = { "/opt/some-sass-language-server", "--stdio" } } } })`
  （按 filetype 名开关，落到的就是 `some_sass` 这条预设）。
- `vue_ls` / `ts_ls` 缺 `typescript`（tsdk）仍按上面的约定安静跳过、不提示；`:checkhealth zedext` 的
  `native=` 一行与 `:ZedExt info` 仍是完整清单（enabled / 缺命令 / 你自己的配置）。
- `vue_ls` 还要求本机有 typescript：服务器 `initialize` 时**无条件**读
  `initializationOptions.typescript.tsdk`。插件从当前 buffer / cwd 向上找 `node_modules/typescript`，
  再从 `vue-language-server` 所在目录向上找；两处都找不到就跳过这个预设（打开 `.vue` 安静降级、
  不弹 init 错误），`:ZedExt info` 写「缺 typescript」。自己显式给了 `tsdk` 的以你的为准。
- `ts_ls` 同样要求项目或服务器旁边有 typescript：`typescript-language-server` 的 `initialize`
  找不到就抛 `Could not find a valid TypeScript installation...`。插件按同一顺序找 tsdk，找到后
  写进 `initializationOptions.tsserver.fallbackPath`（workspace 自带版本时仍优先用 workspace 的），
  找不到就跳过这个预设（打开 `.ts` 安静降级、不弹 init 错误），`:ZedExt info` 写「缺 typescript」。
  自己显式给了 `init_options.tsserver.path` 或 `fallbackPath` 的以你的为准。
- `vue_ls` 还被设 `init_options.vue.hybridMode = false`：它默认 `true` 时服务器把 `<script>` 里的
  TS 功能转交给客户端侧 tsserver（VS Code 由 `@vue/typescript-plugin` 提供），Neovim 没有这个机制，
  hover / `gd` / `grr` 就静默返回空。想改回来自己写
  `native = { vue_ls = { init_options = { vue = { hybridMode = true } } } }`。
- `tailwindcss` 是 Zed **内置**支持的 Tailwind（不是扩展，是内置适配器）：插件不代装 LSP，
  先 `npm i -g @tailwindcss/language-server`；没装就 `missing:tailwindcss-language-server` 安静跳过。
  装了也只在项目真用到 tailwind 时才挂到 buffer（信号见上）。
  它是**附加**服务器——和该语言自己的 LSP 并存（`.vue` 上 `vue_ls` 与它一起挂），所以不占 filetype：
  `.php` 仍走 `zedext-php` 扩展，`:ZedExt info` 的归因也给主预设。
- 你已经在 `vim.lsp.config` 里配过同名客户端（比如自己调的 `gopls`）就**不覆盖**，两边不打架。
- `root_dir` 用函数找根：项目标记 → 文件所在目录 → cwd，单文件（没有 `go.mod`）也能起。
- 两套路径互不干扰：`.toml` 仍由 `zedext-toml` 接管，`.go` 由原生预设接管。

### git 变更标记（默认开）

- `+` / `~` / `_` 落在 sign 列，对应相对 `HEAD` 的新增 / 修改 / 删除行；**只对 tracked 文件**画，
  untracked 不画。
- 打开、保存、退出插入模式、文本变化都会刷新（输入中按 300 ms 节流），**未保存的改动也反映**；
  单文件超过 1 MB 跳过重算、保留上次标记。
- `setup({ git = { gutter = false } })` 只关 sign；`git = { debounce = 100 }` 把刷新推迟 100 ms
  （默认 0）；`git = false` 或 `git.enabled = false` 全关——不装 autocmd、零 sign。
- `:checkhealth zedext` 的 `git=` 一行说明 git 能不能跑、当前目录在不在仓库里；非仓库 / 没装 git
  时安静降级（零 sign、不报错、不通知）。

### 补全（默认开）

LSP 的候选原来只到「数据层」：`vim.lsp.completion.enable` 没被调用、0.12 的 `'autocomplete'`
默认 off，所以打字不弹。`setup()` 现在自己接线：

- **0.12**：`'autocomplete'` 打开（内置自动补全），`'completeopt'` 追加缺的
  `menu`/`menuone`/`noselect`/`popup`，`'complete'` 追加 `o` 让每个字符都问一次 omnifunc——
  **打普通字母就弹**，候选窗浮在光标处，不用先打 `.`。
- **0.11**：没有 `'autocomplete'`（写进去直接 `E539`/`Unknown option`），只按服务端的
  `triggerCharacters` 弹（gopls 是 `.`），所以 0.11 上还是「打点才弹」。
- 三项触发类选项（`'autocomplete'` / `'complete'` / `'completeopt'`）**只设在 attach 了 LSP 的
  buffer 上**（global-local / buffer-local），全局值一个不动——全局一开，`:ZedExt` 的安装窗口里
  打字也会弹候选，候选还是列表里的词。`disable()` 会把这些 buffer-local 值清干净。
- 安装窗口与内置浮窗（能打字的选择器）各自再关一次：`'complete'` 空、`'completeopt'` 空、
  `'autocomplete'` off，将来任何全局触发都漏不进这些窗口。
- 两个版本都在 `LspAttach` 时调 `vim.lsp.completion.enable(true, client.id, bufnr,
  { autotrigger = true })`：`<C-y>` 确认才会展开代码片段、执行 `textEdit` / `command`。
- 只**追加缺的项**，不覆盖你已有的值；不动 `omnifunc` / `completefunc`（0.12 在 attach 时
  自己设成 `v:lua.vim.lsp.omnifunc`）。

用法：打字出候选 → `<C-n>` / `<C-p>` 上下选 → `<C-y>` 确认（`<CR>` 不行，内置补全只认
`<C-y>`）；`<C-e>` 关掉候选窗继续手打。

- 关掉：`setup({ completion = false })`，三项选项与 autocmd 都不碰。
- 装了 **nvim-cmp** 或 **blink.cmp** 会自动让位：`vim.fn.exists(":CmpStatus") == 2` 或
  `require("blink.cmp")` 成功就跳过接管，只提示一次（INFO，重复 `setup()`
  不再刷）；lazy.nvim 拖到 `InsertEnter` 才加载的，第一次进插入模式时再判断一次，探到就
  把动过的选项还原。

### 代码片段（扩展自带，默认开）

装了带 snippets 的扩展（比如 `vue-snippets`），`setup()` 会读它的 VSCode 风格片段文件并接线：

- 插入模式按 `<Tab>`：光标前紧邻的那个词**精确等于**某条 `prefix` 才展开（同时把已输入的词删掉），
  其它情况原样返回 `<Tab>`——缩进、补全菜单都不受影响（候选窗开着时不抢）。
- 只在**当前 buffer 真有可用片段**时建 `<Tab>` 映射；片段按 filetype 缓存，按键路径不调 CLI。
- `:ZedExt snippets` 列出当前 buffer 的片段（`prefix  name — description`），选中直接展开。
- 文件名是 Zed 的语言名（`vue.js.json` / `typescript.json`），不是 filetype：内置
  `vue.js → vue`、`typescript → typescript/typescriptreact`、`javascript → javascript/javascriptreact`、
  `shell script → sh`、`c++ → cpp`、`c# → cs` 的别名，其余按同名匹配。
- 关掉 / 换键：`setup({ snippets = false })` / `setup({ snippets = { keys = { expand = "<C-j>" } } })`。

### 光标行 blame 与变更文件列表（默认开）

只读展示，没有任何 stage / commit / checkout 入口：

- 光标停在哪一行，行末就显示 `作者 · 3 天前`（相对时间，和 Zed 的
  `inline_blame.date_style = "relative"` 一致）。移动光标 **300 ms** 后才渲染一次——Zed 的
  `inline_blame.delay_ms` 默认 0，这里刻意加了防抖，免得每次移动都 fork 一个 `git blame`。
- 关掉：`setup({ git = { inline_blame = false } })`；`setup({ git = false })` 连变更标记一起关。
- `:ZedExt git status` 用同一个选择器后端（telescope / fzf-lua / snacks / 内置浮窗）列变更文件，
  每行 `M  path`（修改）、`A`（新增）、`D`（删除）、`R`（重命名）、`U`（冲突）、`?`（未跟踪），
  已暂存的条目后面标「（已暂存）」；`<CR>` 打开、内置浮窗上 `<C-v>` / `<C-x>` 竖/横分屏。
- `require("zedext").git_branch()`：当前分支名，detached HEAD 返回 7 位短 sha，非仓库返回
  `nil`。lualine 接入示例：

```lua
require("lualine").setup({
  sections = { lualine_b = { function() return require("zedext").git_branch() or "" end } },
})
```

### 查看 git 改动：`]c`/`[c`、展开旧版本行、`:ZedExt git diff`

这一节只做**看**，不碰暂存区、不提交：

- `]c` / `[c`：跳到下一处 / 上一处改动。**只在 git 仓库里的 buffer 建映射**，仓库外的文件一个字都不绑；
  光标已经在某处改动中间时 `]c` 去下一处、不回本处开头；到头静默停住，不循环。
- `<leader>zp`：展开 / 收起光标所在改动块的**旧版本行**——`HEAD` 侧的行以 `- ` 前缀、`DiffDelete`
  配色的**虚拟行**插在改动块上方，不动 buffer 真实行，也不改 `modifiable`。纯新增的改动块没有旧行，
  按了不动；buffer 内容变了之后按改动起始行匹配，展开状态继续保留。纯删除的改动块没有新侧行，`]c` / `[c` 与 `<leader>zp` 都认标记所在的那一行，旧行挂在它下方（已经是最后一行就挂在末尾之后）。
- `<leader>zg`（或 `:ZedExt git diff [path]`）：开一个只读 `diff` buffer，内容是当前文件（或指定
  路径）与 `HEAD` 的差异，和真跑 `git diff -- <path>` 逐行一致；`nofile` + `modifiable=false`。

键位覆盖与其它默认键位一个口径：

```lua
setup({
  keymaps = {
    hunks = { next_hunk = "]c", prev_hunk = "[c" }, -- false 关掉这一对，或写成别的键
    ["<leader>zp"] = false,                        -- 单条 false 不绑
  },
})
```

数据层与侧栏标记见「git 变更标记」一节；两个动作都只在仓库里、文件已跟踪时才有内容。

### pull 诊断（默认关闭）

有些 LSP 只做 **pull 诊断**：服务端用动态注册声明 `textDocument/diagnostic`，客户端一旦宣告了
这个能力就不再 push（`csharp-ls` 就是这样）。Neovim 客户端会宣告能力，却不接受服务端的动态注册，
`client.server_capabilities.diagnosticProvider` 是 `nil`、`supports_method("textDocument/diagnostic")`
是 `false`——既不 push 也拉不到，表现就是零诊断。

插件侧补了一条通道：对配置里列出的扩展，客户端 attach 后主动用 `client:request` 发
`textDocument/diagnostic`（低层 API 不做能力检查），把报告交给 Neovim 自己的
`vim.lsp.diagnostic.on_diagnostic` 写回。触发点有三个：`$/progress` 收到 `end` 后拉一次、
`BufWritePost` / `TextChanged` 后（500 ms 去抖）重拉、以及 attach 后先拉一次（冷启动拿到空报告
时按 2 s 间隔有界补拉，最多 6 次，不会无限轮询）。`previousResultId` 会带上，服务端可以回
`kind = "unchanged"` 省流量。

默认空列表——push 型服务端（taplo / intelephense / ruby-lsp）不会被多拉一遍。要给 csharp 开：

```lua
require("zedext").setup({
  diagnostics = { pull = { "csharp" } },
})
```

开了之后 `csharp` 的语法/语义诊断（真 csharp-ls 给出）会正常出现在 `vim.diagnostic` 里。
cold start 时服务端载入工程要几秒，插件会自己补拉；冷启动实测 **4.3–11.4 s** 拿到 4 条诊断，
不开 pull 时 20 s 零诊断（对照见 `tests/lua/e2e-csharp-pull.lua`）。csharp 的状态是自动判定的：
装了 1.3.0 且 ABI 在窗口内就是 `parsable`，不需要谁去清单里手工标。

### 配色（Zed 主题，默认只上语法色）

Zed 主题是一份 JSON（`themes[].style.syntax` 的 39 个 token + `editor.foreground` /
`editor.background` 这些 UI 色），插件直接读它、映射成 Neovim 的 highlight 组：传统语法组
（`Comment`/`Keyword`/`Type`…）、treesitter captures（`@keyword`/`@function`/`@type`…）、
LSP 语义高亮（`@lsp.type.*`）和基础 UI（`Normal`/`LineNr`/`Pmenu`/`Diagnostic*`…）。
`#rrggbbaa` 的 alpha 会被截掉（Neovim 的 hl 不认 alpha），`font_style = italic` /
`font_weight >= 700` 会翻成 `italic` / `bold`。

默认 `"syntax"`：只上语法 / 语义色，**`Normal`/`NormalNC`/`NormalFloat` 的 fg、bg 一个都不动**，
所以终端自己的底色、字色、透明背景都还在——「跟随终端配色」就是这个档。

```lua
require("zedext").setup({
  -- colors = "syntax",         -- 默认：只上语法色，终端配色不动
  -- colors = false,            -- 完全不动你现在的配色
  -- colors = true,             -- 整片 Zed 主题（含背景与 Normal）
  -- colors = "LazyVim Moon",   -- 指定一个 Zed 主题，同样整片
  -- colors = { theme = "syntax", zed_data = "/mnt/data/zed" }, -- 表形式：可覆盖 Zed 数据/配置目录
})
```

- 明暗怎么跟：`settings.json` 的 `theme.mode` 写 `"light"`/`"dark"` 就照写；`"system"`（或没写
  `mode`）时用 `$COLORFGBG`（终端会设成 `前景;背景`）近似，没有就退回 `vim.o.background`，再没有
  就 dark。切 `:set background=light` 会触发重刷，不用重启。
- 主题从哪来：`<zed-data>/extensions/installed/*/themes/*.json`（装的 Zed 主题扩展，默认
  `~/.local/share/zed`）与 `~/.config/zed/themes/*.json`（自己放的主题），一个文件里的多个主题
  全部展开；Zed 目录不存在或读不到当前主题时安静保持现状，最多一条 info。发现结果缓存在
  `stdpath('cache')/zedext/themes-index.json`：按每个文件的 mtime/size 失效，第二次启动不再
  解析主题文件，删掉它即强制重扫；主题正文不缓存。
- `:ZedExt colors` 无参 → 浮窗列全部主题（名字 + dark/light），选中立即生效（整片）；`:ZedExt
  colors LazyVim Moon` 直接应用。整片模式应用后 `vim.g.colors_name` 是主题名的小写连字符形式
  （`lazyvim-moon`），并广播 `ColorScheme`（lualine 这类会自动换色）；`"syntax"` 档不设它。
- 只管配色，不接管 treesitter：Neovim 0.12 默认关掉 treesitter 高亮，需要你自己在配置层
  开（`vim.treesitter.start()` 或 nvim-treesitter 的 `highlight.enable`）。

### 常见问题

**`:ZedExt` 说「找不到 zedext CLI」** — 二进制没放在插件目录 `bin/` 下，或路径不对：
`nvim --headless "+lua print(vim.inspect(require('zedext.config').find_bin()))" +qa` 看它找的是什么，
用 `setup({ bin = ... })` 直接指定。

**装扩展时报 `下载失败`** — 网络抖动（TLS 提前断开）现在会自动重试 3 次并打印每次原因；
`sha256 不符` 是下载被截断或代理改写，删掉 data_dir 里该扩展目录重装一次。

**装好了但补全/诊断不来** — 按顺序查：`:checkhealth zedext`（LSP 在不在 PATH）→ `:LspInfo`
（客户端有没有 attach、`root_dir` 对不对）→ `:ZedExt refresh` 后重开文件。

**扩展报 `requires_download`（退出码 5）** — 这个扩展要求宿主替它自动下载 LSP，本版不提供
（`java` / `kotlin` / `lua` 这类）。自己把 LSP 装进 PATH 也没用：扩展取 LSP 的代码路径上就带着
GitHub 下载调用，`resolve` 会直接失败。

**主流语言（Rust/Go/Python/TS…）为什么没有** — 那些是 Zed 原生语言，不走扩展，请用
nvim-lspconfig；清单见上文「能覆盖哪些语言，覆盖不了哪些」。

## 键位

### 插件自己的键位

`setup()` 会建三条默认键位（都带 `desc`，`maparg` 可查）：

| 键位 | 动作 |
|---|---|
| `<leader>zx` | 安装窗口：分类 / 输入过滤 / 已装筛选（`:ZedExt`） |
| `<leader>zr` | 清空解析缓存（`:ZedExt refresh`） |
| `<leader>zh` | `:checkhealth zedext` |

### LSP 通用键位

任何一门语言 LSP attach 到 buffer 就有下面这些键（原生语言预设也算）。**上半是 Neovim 0.11+
自带的**，**下半由本插件补**（buffer-local，只在该 buffer 生效，不覆盖你自己设过的同名键）：

| 键位 | 动作 | 来源 |
|---|---|---|
| `[d` / `]d` | 上一条 / 下一条诊断 | Neovim 内置 |
| `grn` | 重命名 | Neovim 内置 |
| `gri` | 找实现 | Neovim 内置 |
| `grt` | 找类型定义 | Neovim 内置 |
| `gO` | 文档符号 | Neovim 内置 |
| `grx` | 运行 codelens | Neovim 内置 |
| `grr` | 找引用 —— **插件换成浮窗列表**（内置是塞 quickfix） | 插件补（覆盖内置默认） |
| `gra` | 代码动作 —— **插件换成中文浮窗**（动作名中英对照） | 插件补（覆盖内置默认） |
| `gd` | 跳到定义 —— **多条结果换成浮窗列表**（内置是塞 quickfix） | 插件补 |
| `gD` | 跳到声明 —— **多条结果换成浮窗列表** | 插件补 |
| `K` | 悬浮文档 | 插件补 |
| `gl` | 诊断浮窗 | 插件补 |
| `<C-s>` | 签名提示 | 插件补 |

`grr` 的浮窗跟 `:ZedExt` 同一套组件：标题写「引用 <光标下的符号>（条数）」，每条
`相对路径:行: 代码`，定义排最前，`↑/↓`（或 `<C-n>/<C-p>`）移动，`<CR>` 跳过去并关窗，
`<Esc>` / `<C-c>` / `q` 关。没有 LSP、或者这个符号没有引用时只出一句话，不弹空窗。
`grr` 是 Neovim 内置默认映射，插件会**覆盖它**；如果 `grr` 是你自己 `vim.keymap.set` 过的，
插件跳过、保留你的。`gr` 单独是前缀（等 `timeoutlen` 才会响应），插件不绑；想改绑见下面的
`keymaps.lsp.references`。

`gd` / `gD` 也由插件接管：只有一条结果时直接跳过去（`<C-o>` 能回来，不开窗），多条结果
**进浮窗列表**，不再像 Neovim 内置那样在屏幕底部开 quickfix 窗口。`gd` / `gD` / `grr` 的
列表都带预览：移动条目时在右侧（窗口 ≥ 100 列）或下方显示目标行上下 10 行、当前行整行高亮；
窗口太小时退化成纯列表，不报错。列表里 `<CR>` 跳转，`<C-v>` 竖分屏，`<C-x>` 横分屏，
`<Esc>` / `q` 关。

`gr` 单独按什么都不发生（它只是前缀，等 `timeoutlen` 后不完整就什么也不做），`grn` 是重命名、
`grr` 才是引用——这三个最容易记混。

`gra` 现在弹插件浮窗，标题「代码动作」，每条是 `中文注解（服务端英文原名）`，例如
`整理导入（Organize Imports）`、`为 target 添加测试（Add test for target）`。中文注解只覆盖
常见动作（词典在 `lua/zedext/code_action.lua`），没覆盖的动作只显示英文原文——语言服务器
返回什么就是什么，客户端翻不了动态标题。动作**执行**仍完全走 Neovim 原逻辑（apply /
resolve / disabled 提示都不变），插件只换了选择界面。`gra` 也是内置默认映射，覆盖与保留规则
同 `grr`；想改绑用 `keymaps.lsp.code_action`。

`K`（文档）和 `gl`（诊断）打开的浮窗是可聚焦浮窗，但 Neovim 建它们时**不把焦点放进去**
（人还在原 buffer 里），也没给 `<Esc>`：插件在浮窗出现时就在你当时所在的 buffer 上补
buffer-local 的 `<Esc>` / `q` / `<C-c>`——有浮窗就关掉，没有就原样放行；浮窗自己的 buffer 也补
一份，走进去时同样能关。关窗后光标位置不动，浮窗关掉这些键随即撤掉。已有同名映射不覆盖，
终端浮窗不接管，这一组跟 LSP 键位同一个开关（`keymaps.lsp = false` 一起关）。

`K` 在 Neovim 0.12 里 attach 时会被 Neovim 自己挂上 `vim.lsp.buf.hover()`，效果相同，插件按
「不覆盖已有映射」跳过、**一句提示都不打**（DEBUG 级提示在 Neovim 里照样会显示，所以干脆不打），
所以 `:verbose map K` 显示的 desc 可能不是本插件的。

`keymaps = false` 连 `:ZedExt` 三条一起关；只要关插件补的那组用
`setup({ keymaps = { lsp = false } })`。只想动引用列表或代码动作这两条：

```lua
require("zedext").setup({
  keymaps = {
    lsp = {
      references = false, -- 不绑（继续用 Neovim 内置的 quickfix 版 grr）
      -- references = "gr", -- 改绑；⚠️ gr 是前缀，按了要等 timeoutlen 才触发
      code_action = false, -- 不绑（gra 回到 Neovim 内置英文界面）
      -- code_action = "ga", -- 改绑
    },
  },
})
```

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
zedext plugin list [--json] [--data-dir P]             # 已装扩展 + 版本 + 本机 LSP 状态
zedext plugin install <id> [--sha256 HEX] [--data-dir P]  # 装扩展：清单内钉版本+sha，清单外装最新版
zedext plugin check <id> [--server ID] [--worktree P] [--data-dir P] # 自检：LSP 二进制 + 宿主解析
zedext plugin preflight <id> [--json] [--data-dir P]   # 静态自检：language / lsp / dap / snippets
zedext plugin catalog [--json] [--refresh] [--data-dir P]  # 市场目录 + 已装状态（缓存 24 h）
zedext resolve <id> --worktree <root> [--server ID] [--json] [--settings J]  # 真实实例化扩展，取 LSP 命令
zedext dap <id> --worktree <root> [--adapter N] [--config J] [--adapter-path P] [--json]
                                                      # 解析调试适配器启动命令（不启动进程）
zedext dap run [--break F:L]... [--steps N] [--print E]... [--adapter-cmd CMD] [--program P]
                                                      # 跑一次调试：断点/单步/求值，退出码带「有无快照」
zedext mcp [--data-dir P] [--lsp CMD] [--settings J]   # stdio MCP server（见「给 agent 用」）
```

`mcp` 是唯一常驻的子命令：起后一直跑，直到 stdin EOF。`--lsp` 跳过扩展解析直接给命令
（`--lsp "csharp-ls"`），`--settings` 同时当扩展的 LSP settings 与 `--lsp` 的
`initializationOptions`。`find_bin()` 之外它不读 Neovim 的任何状态，所以 agent 侧不需要 nvim。

`plugin install` 一律打印实测 sha256；要钉版本就加 `--sha256` 自己校验
（供回填），回填后重跑才会解包到 `<data_dir>/extensions/<id>/<version>/`；装完会报它需要的 LSP
状态（缺了只提示，退出码不变）。

> `--data-dir` 不给时 CLI 按「`~/.local/share/zedext`（有 `extensions/`）→ Neovim 侧
> `stdpath("data")/zedext」回落，回落到插件那份时 stderr 打一行提示；**插件调 CLI 时一律显式传
> `--data-dir`**（`stdpath("data")/zedext`，即 `~/.local/share/nvim/zedext`）。显式值不探测、不提示，
> `zedext plugin install` 想装进插件能看见的地方就带 `--data-dir ~/.local/share/nvim/zedext`
> （Linux；macOS 是 `~/Library/Application Support/nvim/zedext`），或者干脆在 `:ZedExt` 里装。

`resolve --settings` 传用户 LSP settings（内联 JSON 或 `@<文件>`，默认 `{}`），宿主把它当成扩展
`get-settings` 的答案，扩展再拼进自己的 `workspace_configuration`：`category = "lsp"` 时回 Zed
`LspSettings` 形状（取 `lsp.<server>.{binary, initialization_options, settings}`；没有 `lsp.<server>`
就按 Neovim 形状把 `"<server>": {…}` 包成 `{"settings": {…}}`），其它 category 按 `.` 分段在 JSON
里取值，缺 key 回 `{}`。Lua 侧 `enable(id, { settings = … })` 走同一条路，并把用户 settings 深合并
覆盖扩展模板。

`zedext dap <id>` 把扩展声明的调试适配器（`[debug_adapters.<name>]`）翻译成启动命令，**只解析、
不启动进程**（要真跑一次调试用 `zedext dap run`，见用户指南「调试（DAP）」）：

```json
{
  "command": "/tmp/bin/netcoredbg",
  "arguments": ["--interpreter=vscode"],
  "envs": {},
  "cwd": null,
  "connection": null,
  "requestArgs": { "configuration": "{…}", "request": "launch" }
}
```

- `--adapter` 缺省取扩展声明的第一个（`extension.toml` 的 `[debug_adapters.*]`，退化为
  `debug_adapter_schemas/*.json` 的文件名）；推不出来就要求显式传。
- `--config` 是调试配置 JSON，缺省 `{"request":"launch","program":"","args":[],"cwd":"<worktree>"}`。
- 扩展只在 `user-installed-path` 里认用户装好的适配器，不给就转去 GitHub 下载（宿主不支持）。
  所以缺省按适配器名在 `PATH` 里找一次，`--adapter-path` 可显式指定；找不到就是
  `dap_unavailable`（退出码 7），消息里带适配器名与处理建议。
- 非 JSON 模式打印一行命令 + 一行参数摘要。**不作调试前端**：Neovim 侧要 `nvim-dap`，还没接。

### 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 用法错误 / manifest 不支持 |
| 3 | ABI 不支持 / wasm 实例化或调用失败 |
| 4 | 下载失败 / sha256 不符 / 解包失败 / 安装缺失 |
| 5 | 扩展要求宿主自动下载 LSP（第一版不支持） |
| 6 | LSP 命令解析不出来（扩展安装目录与 PATH 都没有） |
| 7 | 调试适配器解析不出来（扩展报错 / 适配器不存在 / 命令不在 PATH） |
| 10 | `zedext dap run` 结束时仍停在断点，有快照可看 |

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
  许可证见 `crates/host/wit/LICENSE-APACHE`，第三方来源汇总见 `NOTICE`）。
  只复用 WIT 与 guest SDK 的类型定义，
  **不引入 zed 仓库里任何 GPL crate**（`extension_host` 是 GPL + 依赖 gpui，不可复用）。
- **WASI**：p2，不继承 stdio（`resolve` 的 stdout 必须是纯 JSON），透传环境变量，
  扩展目录只读 preopen（并设 `PWD`，有些扩展 init 时会读）。
- **超时**：epoch 中断，默认 5s；超时按 `host_failed`（退出码 3）返回。
- **明确不支持**（返回 `unsupported host import: <name>`，扩展据此报错）：
  `download-file`、`make-file-executable`、`github.*`、`http-client.*`、`nodejs.*`、
  `process.run-command`。`dap.resolve-tcp-template` 已实现（只做缺省填充：`port = 0`、
  `host = 127.0.0.1`、`timeout = none`），`zedext dap` 靠它。

### 实测数据（本机 x86_64 Linux，release 构建）

| 指标 | 数值 |
|---|---|
| `zedext` release 二进制 | 30.9 MB |
| 单次 `resolve`（含 wasm 编译，一次性进程无缓存） | 0.33–0.40 s（5 次） |
| 单次 `resolve` 峰值 RSS | 22.2–22.4 MB |
| 扩展 wasm 大小（emmylua 0.20.2 / zig 0.4.2） | 387 KB / 366 KB |

## MCP 实测记录

本机 x86_64 Linux、release 构建（`cargo install --path crates/cli` 装进独立目录，`env -i`
只给 `PATH`，确认不依赖仓库），夹具在 `.agent/probes/mcp/fixtures/`：

| 场景 | 首包（含 LSP 冷启动） | 同进程后续请求 | server RSS | LSP 子进程 RSS | idle CPU |
|---|---|---|---|---|---|
| csharp（csharp-ls 0.28.0 + .NET SDK 10） | 5.2 s（definition） | 0.1–0.5 s | 23 MB | 197 MB | 0.0% |
| php（intelephense） | 1.7 s（definition） | 0.02–0.5 s | 23 MB | 159 MB | 0.0% |

- `initialize` 响应 < 10 ms。首包大头是语言服务器自己的工程载入：`--lsp` 直连 csharp-ls
  时首包 4.2 s，扩展解析只占 0.44 s。
- 进程复用：一个 server 进程内按「扩展 + 项目根」懒启动，同一项目连问十个文件只起一个 LSP；
  csharp 与 php 混问时各起一个（第二个首包多 1.4 s，之后各自 0.02 s 级）。
- 诊断两条通道都验过：csharp-ls 只做 pull（显式 `textDocument/diagnostic`，回来 CS0103 +
  CS8019），intelephense 走 push（读 `publishDiagnostics` 缓存，回来 P1008）。
- 语言服务器启动失败（例如 `intelephense` 的 `#!/usr/bin/env node` 找不到 node）会立刻报
  「语言服务器 X 已退出」；设 `ZEDEXT_MCP_DEBUG=1` 让它继承 stderr 看真实原因。

**帧格式**：MCP 的 stdio transport 是每行一个 JSON，没有 `Content-Length` 头——那是 LSP 的。
官方 Rust SDK `rmcp` 的 `AsyncRwTransport` 按 `\n` 切分、单行上限 16 MiB，按 `Content-Length`
写会连不上真实客户端。这里写入只按 JSON-lines，读取两种都接受（手工用 LSP 帧调试时不至于卡住）。

**已知限制**：`--settings` 只转发给扩展的 `get-settings` 与 `--lsp` 的 `initializationOptions`，
不做 Neovim 侧那份深合并；项目根按固定标记表找，多根 workspace 只取文件所在的那个。

**冷启动**：语言服务器索引没建完时不报错，而是静默回空（实测 intelephense 首查 0.7 s 就回
`found:false`，同一文件第二次才对）。所以 `definition` / `references` / `hover` 在**会话第一次
查询**且结果为空时会补发，间隔 1.5 s、最多 2 次（合计 ≤ 3 s，命中非空立刻返回）；同会话之后
再空就是真的没有。诊断另有 30 s 预算：先读 `publishDiagnostics` 缓存，空才主动 pull（push 型
服务端偶发延迟送达时还是会先拿到空结果，等下一轮再问即可）。

## 状态判定

**仓库里不再维护任何白名单**（原来那份 `support.toml` 已删）：装哪个扩展、装什么版本全由市场和用户决定，
`zedext` 只按已装目录里的 `extension.toml` 静态判定，判定结果写在 `plugin list --json` 的 `status`：

- `parsable`：manifest 可读 + `[lib] version` 在宿主支持的 `0.6.0–0.7.0` + 有不要求 opt-in 的默认
  server。这一类才会被「自动启用」接管。
- `language-only`：manifest 可读、没有 `language_servers`——纯语法扩展，有高亮、没有 LSP。
- `broken`：manifest 读不出、ABI 越界、或所有 server 都声明在 `opt_in_languages` 里（本版不替用户挑）。

市场目录（`plugin catalog`）另走一套：`parsable` / `incompatible`（ABI 越界）/ `no-wasm`（纯语法，
没有 wasm 组件）——目录条目可能还没装，读不到 manifest，只能按目录自带的 `wasm_api_version` 判。

ABI 不兼容必须被拒绝这条路径由离线测试 `crates/host/tests/abi_rejection.rs` 覆盖（合成一个声明
`0.0.6` 的最小 wasm，断言 `UnsupportedAbi{got:"0.0.6"}`），不需要装旧扩展、不需要网络。

## 实测记录

下面是我们自己逐个跑过的扩展（真 CLI + 真 wasm + **真 LSP**）。这些记录不再充当门禁——它们的价值是
「装完应该看到什么」，以及踩过的坑；状态由 `plugin list` 现算，不靠谁在这份文档里手工标。

### 实测：toml 1.1.0

`wasm_api_version` 0.7.0，LSP 为上游 `taplo lsp stdio`。

| 项 | 证据 |
|---|---|
| `zedext plugin check toml` | `{"command":"…/taplo","id":"toml","ok":true}` |
| 解析出的 LSP 命令 | `/home/dng/.local/bin/taplo lsp stdio` |
| 补全（真实候选） | `port`、`host`（来自文档 `#:schema` 指向的 JSON Schema） |
| 诊断（真实送达 Neovim） | `expected "]"` @ 1:8（语法错误文件） |
| 退出 | `stop_client` 后无残留 `taplo lsp stdio` 进程 |

复现（先 `cargo install taplo-cli --locked`，再装扩展）：

```sh
target/release/zedext plugin install toml --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve toml --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
```

`tests/lua/e2e-admission.lua` 缺 `ZEDEXT_BIN` / 扩展 / `taplo` 任一条件就 SKIP 并以 0 退出。

实测耗时（本机 x86_64 Linux，release 构建）：

| 指标 | 数值 |
|---|---|
| `zedext plugin install toml`（从零，下载 141 KB 归档 + 解包 424 KB） | 14–20 s |
| `zedext resolve toml`（含 wasm 实例化） | 0.28–0.29 s，峰值 RSS ~26 MB |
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

### 实测：php 0.5.4

`wasm_api_version` 0.7.0，LSP 为 `intelephense --stdio`（扩展声明里第一个 language server）。

| 项 | 证据 |
|---|---|
| `zedext resolve php --json` | `{"command":"…/intelephense","args":["--stdio"],"abi":"0.7.0"}` |
| 补全（真实候选） | `STREAM_BUFFER_FULL`、`STREAM_BUFFER_LINE`…（`str` 前缀） |
| 诊断（真实送达 Neovim） | `[intelephense] Undefined function 'unknown_function_zz'.` @ 2:1 |
| 退出 | `stop_client` 后无残留 `intelephense` 进程 |

复现（先 `npm i -g intelephense`，再装扩展）：

```sh
target/release/zedext plugin install php --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve php --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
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
zedext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"lsp":{"intelephense":{"settings":{"intelephense.environment.includePaths":["/tmp/vendor"]}}}}'
# → "workspace_configuration": {"intelephense": {"intelephense.environment.includePaths": ["/tmp/vendor"]}}

# Neovim 形状：包的 "intelephense" 键被包成 {"settings": …}
zedext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"intelephense":{"files":{"associations":["*.php"]}}}'
# → "workspace_configuration": {"intelephense": {"files": {"associations": ["*.php"]}}}
```

Neovim 侧写 `require("zedext").enable("php", { settings = … })` 走同一条路，用户 settings 会深合并
覆盖扩展模板；`init_options` 仍只包含扩展自己生成的部分。

### 实测：ruby 0.16.22

`wasm_api_version` 0.7.0。扩展声明了 8 个 language server（fuzzy-ruby-server / herb / kanayago /
rubocop / ruby-lsp / solargraph / sorbet / steep），我们只认 `ruby-lsp`：`zedext resolve` 拿到的
就是 `which("ruby-lsp")` 的结果。

| 项 | 证据 |
|---|---|
| `zedext resolve ruby --json` | `{"command":"/home/dng/.local/bin/ruby-lsp","args":[],"abi":"0.7.0"}` |
| 补全（真实候选） | `"world".up` 之后：`upcase`、`upcase!`、`upto` |
| 诊断（真实送达 Neovim） | `[Prism] unexpected end-of-input; expected a ) to close the parameters` @ 1:12（`def broken(`） |
| 退出 | `stop_client` 后无残留 `ruby-lsp` 进程 |

复现（先 `gem install ruby-lsp`，再装扩展）：

```sh
target/release/zedext plugin install ruby --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve ruby --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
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

### 实测：csharp 1.3.0（补全 + pull 诊断）

`wasm_api_version` 0.7.0。扩展声明 3 个 language server（csharp-ls / omnisharp / roslyn），全绑语言
`CSharp`，我们只认 `csharp-ls`：取 LSP 的顺序是 `lsp.csharp-ls.binary.path` → `worktree.which("csharp-ls")`
→ 从 NuGet 下载，本机装了 `csharp-ls` 就不会碰下载那条路。

| 项 | 结果 |
|---|---|
| `zedext resolve csharp --json` | `{"command":"/home/dng/.local/bin/csharp-ls","args":[],"abi":"0.7.0"}` |
| 补全（真实候选） | `string s` 上打 `s.ToU` 得到 `ToUpper`（样本 `Clone, CompareTo, Contains`） |
| 诊断（真实送达 Neovim） | `[lsp] 应输入 )` @ 3:13（4 条；通道：插件侧 pull，`diagnostics = { pull = { "csharp" } }`） |
| 退出 | `stop_client` 后无残留 `csharp-ls` 进程 |

复现（先 `dotnet tool install -g csharp-ls`，本机 0.28.0 + .NET SDK 10；脚本自己会开
`diagnostics.pull = { "csharp" }`，找不到诊断就 FAILED）：

```sh
target/release/zedext plugin install csharp --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve csharp --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-csharp.lua
```

实测耗时（同机；工程目录全新时明显更慢，因为 csharp-ls 要隐式还原并载入工程）：

| 阶段 | 实测区间 |
|---|---|
| `zedext resolve` | 0.43–0.46 s，峰值 RSS ~25 MB |
| Neovim 内 `enable` | 0.44–1.1 s（冷启动 5.6 s，含 resolve 子进程） |
| attach | 1.2–3.0 s |
| 首条诊断（插件 pull，冷启动） | 4.3–11.4 s |
| 补全往返 | 0.37–1.2 s |

三条真实边界：

- **诊断走 pull，必须开插件侧 pull**：csharp-ls 在 `initialize` 里声明 `diagnosticProvider`
  （`workspaceDiagnostics = true`），客户端一旦宣告 `textDocument.diagnostic`（Neovim 0.11 默认就宣告），
  它就**不再发 `publishDiagnostics`**，诊断只从 `textDocument/diagnostic` 的响应回来。而 Neovim 对这条
  动态注册的处理不稳：attach 后 `client.server_capabilities.diagnosticProvider = nil`、
  `supports_method("textDocument/diagnostic") = false`，`vim.lsp.buf_request*` 直接被拦（日志：
  `method "textDocument/diagnostic" is not supported by any server activated for this buffer`），
  表现为零诊断。裸 stdio 探针（不宣告该能力）**5.7 s** 就能收到 `publishDiagnostics`——**差异在客户端
  能力宣告，不在等待时间**。插件侧 #17 用低层 `client:request` 绕开能力检查（见「pull 诊断」），
  冷启动 **4.3–11.4 s** 拿到 4 条真诊断、不开 pull 时 20 s 零诊断，`tests/lua/e2e-csharp-pull.lua`
  三轮对照可复现，所以这条不再是判定障碍。
- **必须有工程文件**：csharp-ls 按 workspace 根找 `.csproj` / `.fsproj` / `.sln`，找不到直接崩
  （`Unhandled exception: no or .csproj/.fsproj or sln files found on <dir>`，进程 signal 6）。
  单个 `.cs` 文件用不了，项目里得有一个最小 csproj。测试用 `dotnet new console` 等价的最小
  `<Project Sdk="Microsoft.NET.Sdk">`（不需要联网 restore，csharp-ls 自己会隐式 restore/build）。
- **它会往工程目录写 `obj/` 与 `bin/`**：加载工程时跑隐式还原与构建，产物落在工程根下（不写用户
  目录）。`tests/lua/e2e-admission-csharp.lua` 的工程固定建在 `stdpath("cache")/zedext-e2e-csharp`，
  每轮先整棵删掉（保证冷启动），不往仓库里写东西。

### 未通过：lua 0.1.11（扩展取 LSP 的写法绕不过 GitHub）

`wasm_api_version` 0.7.0，`language_servers = ["lua-language-server"]`。本机 `~/.local/bin/lua-language-server`
是 3.19.1，`zedext resolve lua` 仍然只有一条失败：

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
`github.*` 与 `download-file`，所以 lua 扩展装得上但解析不了：`install` 成功、`resolve` 必报
`requires_download`（退出码 5），`zedext plugin list` 里它是 `broken`。要真正支持，得先开一张实现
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
- **只做 pull 诊断的服务端要手动开**：默认不主动 pull，`setup({ diagnostics = { pull = { … } } })`
  才生效（见「pull 诊断」）；不开启时这类服务端在 Neovim 里零诊断。
- settings 只回显用户传入的 JSON（`resolve --settings` / `enable(id, {settings=…})`），
  **不读 Zed 自己的配置文件**（`settings.json`、`language_overrides`）；不传就是 `{}`，
  `init_options` 始终只包含扩展自己生成的部分。

## 发布

推 tag 触发 `.github/workflows/release.yml`（tag 形如 `v0.1.0`）：

```sh
git tag v0.1.0 && git push origin v0.1.0
```

workflow 打四个平台的 `zedext-<version>-<target>.tar.gz`，汇总 `sha256sums.txt` 后
发布到 GitHub Release，正文模板在 `.github/release-notes.md`。

## 开发

拆到什么粒度、怎么验证、怎么提交、文档怎么写，全在 [`AGENTS.md`](AGENTS.md)——动手前先读它。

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
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext cargo test -p zedext-host --test real_extensions
```

端到端（真 CLI + 真 wasm + 假 LSP 脚本）：

```sh
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-real.lua
```

实测闭环（真 CLI + 真 wasm + **真 LSP**；toml 要 PATH 里有 `taplo`，php 要 `intelephense`，
ruby 要 `ruby-lsp`，csharp 要 `csharp-ls` 与 `dotnet`）：

```sh
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-php.lua
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-ruby.lua
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-csharp.lua
```

## 许可

本项目以 MIT 或 Apache-2.0 双许可发布（与 `Cargo.toml` 的
`license = "MIT OR Apache-2.0"` 一致）：

- `LICENSE-MIT`：MIT 全文；
- `LICENSE-APACHE`：Apache License 2.0 全文；
- `NOTICE`：第三方来源汇总。

`crates/host/wit/` 下的 WIT 接口定义与同目录 `LICENSE-APACHE` 来自 Zed Industries
的 `crates/extension_api`（Apache-2.0，详见 `NOTICE`）；本项目不含 Zed 的 GPL 代码，
`zed/` 是本地只读源码副本，不随仓库分发。
