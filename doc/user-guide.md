# neovim-zedext 用户指南

[中文](user-guide.md) · [English](user-guide.en.md)

neovim-zedext 把 Zed 的语言类扩展（wasm）翻译成 Neovim 的 LSP 配置：下载扩展、在 wasmtime 里实例化、
调用扩展导出的 `language-server-command`，再把结果写进 `vim.lsp.config("zedext-<id>")`。
它只管 marketplace 里的**非原生**长尾语言扩展；Rust / Go / Python / TS 这类 Zed 内置语言
没有扩展，请用 nvim-lspconfig，或本插件内置的原生语言预设（目前是 Go / Rust / TS / Vue / YAML /
JSON / CSS，见「原生语言预设」）。

要求：Neovim ≥ 0.11；扩展依赖的 LSP 二进制要自己装（本插件不代下载）。

开发文档见 [development.md](development.md)。

## 安装

两样东西：Lua 插件 + `zedext` CLI。

插件是**整仓安装**的：管理器都整仓 clone，仓库跟踪文件只有 1.1 MB，没有 lua-only 分支或子仓库。
CLI 不在包里，单独装。插件按自己所在的目录找 CLI（`lua/zedext/config.lua:89`）：
`<插件目录>/bin/zedext` → `<插件目录>/target/release/zedext` → `PATH` 里的 `zedext`（兜底）。
前两档在插件目录内，优先于 `PATH`，本地开发时 `target/release` 不会被系统里装过的旧版本抢走。
所以装在哪、谁装的都行，不用手设 `bin`，除非二进制既不在插件目录、也不在 `PATH`——那就
`require("zedext").setup({ bin = "/path/to/zedext" })`。

扩展依赖的 LSP（如 `csharp-ls`、`taplo`）**不由本插件安装**：`zedext plugin check <id>` 会列出缺哪个，
缺时启用报 `lsp_missing`（退出码 6），用户按提示自己装一条命令（如 `cargo install taplo-cli --locked`），
见「扩展要用的 LSP：得自己装」。

第一次启动 Neovim 时插件发现找不到 CLI，会弹一个浮窗问装法（见「CLI：自举」）。

### 插件：管理器整仓安装

lazy.nvim / vim.pack / vim-plug / dein.vim / mini.deps 任选其一。`install.sh` 装完 CLI 会打印五段
可以直接粘贴的 init.lua 片段（每段都带 `require("zedext").setup()`），复制即可。vim-plug 那段带了
`call plug#begin()/end()`，init.vim 里已经有这对调用时只抄 `Plug` 行和最后的 `lua` 行。以 lazy.nvim 为例
（新建 `~/.config/nvim/lua/plugins/zedext.lua`）：

```lua
return {
  "dalingng/neovim-zedext",
  config = function()
    require("zedext").setup()
  end,
}
```

插件管理器各自的插件目录：lazy.nvim `~/.local/share/nvim/lazy/neovim-zedext`；vim.pack
`stdpath("data")/site/pack/core/opt/neovim-zedext`；vim-plug
`~/.local/share/nvim/plugged/neovim-zedext`（`plug#begin('~/.vim/plugged')` 可改）；mini.deps
`stdpath("data")/site/pack/deps/opt/neovim-zedext`；dein.vim
`~/.cache/dein/repos/github.com/dalingng/neovim-zedext`。

`plugin/zedext.lua` 只注册 `:ZedExt` 命令，**不做别的**：键位、按 filetype 自动启用扩展、补全、
`native` 原生语言预设、Zed 配色都只在你调用 `setup()` 之后生效——所以正常用法是调一次 `setup()`。
默认就会接上本机装了的原生预设（Go / Rust / TS 等）与 Zed 的语法配色；不想要就写
`setup({ native = false, colors = false })`。调了就要让它赶在第一次 `FileType` 之前跑（别
lazy-load 到 `event = "VeryLazy"` 之后），否则打开的第一个文件不会被自动启用；不调 `setup()`
时 `:checkhealth zedext` 会直接警告这一点。

验证范围：纯 clone 进 `start/` 与 `vim.pack` 在 `tests/lua/e2e-install-methods.lua` 里真装过；
lazy.nvim / mini.deps 的 Lua 片段解析过；vim-plug / dein 的 vimscript 人工核对（插件与包管理器无关，
`:ZedExt` 不依赖它们）。

### 插件：用本地 clone 目录

已经 `git clone` 过本仓库（或你手上就是它的工作副本）时，不用再让插件管理器从远端装一份。三条路任选：

**一、把仓库根加进 `runtimepath`**——改代码、重编即生效：

```lua
vim.opt.rtp:prepend("<clone 路径>")
require("zedext").setup({})
```

**二、整个仓库放进 `pack/`**——Neovim 原生 packpath，`plugin/`、`doc/`、`lua/` 全生效，`init.lua` 一行都不用写：

```sh
mkdir -p ~/.config/nvim/pack/local/start
ln -s <clone 路径> ~/.config/nvim/pack/local/start/neovim-zedext
```

新装就是一条 `git clone https://github.com/dalingng/neovim-zedext ~/.config/nvim/pack/local/start/neovim-zedext`；
`~/.local/share/nvim/site/pack/local/start/` 等价（两者都在默认 packpath 里）。

**三、lazy.nvim 用 `dir`**——本地目录必须写 `dir`：

```lua
{ dir = "<clone 路径>", config = function() require("zedext").setup({}) end }
```

写成 `"dalingng/neovim-zedext"` 会去远端拉已发布的那份，本地改动不生效。

三条都只解决「加载 Lua 插件」。`<clone 路径>` 就是插件根，CLI 按 `<插件根>/bin/zedext` →
`<插件根>/target/release/zedext` → `PATH` 找，所以 `cargo build --release -p zedext-cli` 之后
**不用配 `PATH`、不用跑 `install.sh`**。

**别只拷 `lua/zedext/`**：把它复制进 `~/.config/nvim/lua/` 会丢三样——`plugin/zedext.lua` 不在，
`:ZedExt` 整条命令都不存在（该文件只做命令注册，逻辑在 `lua/`），`refresh/info/colors` 自然也都没有；
`config.lua` 的 `plugin_root()` 从自身路径往上数两级，拷进去后它推出 `~/.config/nvim`，于是去找
`~/.config/nvim/{bin,target/release}/zedext`（都不存在），只能退到 `PATH`；`doc/zedext.txt` 不在
`doc/` 下，`:help zedext` 没有。上面三条路都不存在这个问题。

### CLI：自举（默认开，推荐）

第一次启动 Neovim 时插件发现找不到 CLI，会弹一个浮窗问怎么装（每会话只问一次，启动完成后再问，
不挡首屏）：

- **A 从 Releases 下载**（默认，快）：调仓库自带的 `install.sh` 装到 `<插件目录>/bin/zedext`，
  装完插件立刻就能找到；
- **B 用 cargo 本地编译**（本机有 cargo 才出现）：在插件根跑
  `cargo build --release --locked -p zedext-cli`，产物落在 `<插件目录>/target/release/zedext`，
  本来就在第二档探测里，不用再拷；
- **C 这次先算了**：本会话不再问。

一条路失败会先提示另一条（例如下载失败且本机有 cargo，会再问要不要本地编译）；两条都走不通才给
可复制的命令。之后随时可以 `:ZedExt cli` 手动重来。不想要这个浮窗：

```lua
require("zedext").setup({ cli = { auto_install = false } })
```

自举走的 `install.sh` 从 GitHub Release 下包；网络不通见「网络不通怎么办」。

### CLI：install.sh

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
```

脚本探测 OS / 架构，从本仓库 Releases 下 `zedext-<version>-<target>.tar.gz`，按同目录的
`sha256sums.txt` 校验（macOS 没有 `sha256sum` 时用 `shasum -a 256`），再把 `zedext` 放进
`${ZEDEXT_BIN_DIR:-$HOME/.local/bin}`。不 sudo、不写系统目录、不改 shell 配置文件。装完会打印
五段可直接粘贴的 init.lua 片段（lazy.nvim / vim.pack / vim-plug / dein.vim / mini.deps）。

- 只支持 `release.yml` 真产出的四个 target：Linux x86_64 / arm64、macOS Intel / Apple Silicon。
  **Windows 原生不支持**，Windows 用户请在 WSL 里按 Linux 装。
- `--version <X>`（`1.2.3` / `v1.2.3` 都认）、`--bin-dir <目录>`、`--dry-run`（只打印解析结果）、
  `--help`；管道传参写成 `... | bash -s -- --version 0.1.0`。
- 默认装到 `~/.local/bin`：只要这个目录在 `PATH` 里，插件就能找到它（`PATH` 是最后一道兜底）；
  想换位置就 `setup({ bin = ... })`，或者把 CLI 装进插件目录：
  `... | bash -s -- --bin-dir ~/.local/share/nvim/lazy/neovim-zedext/bin`。
- 卸载：`rm <bin-dir>/zedext`。

### CLI：源码编译

需要 Rust 1.85+（`edition 2024`）：

```sh
cargo build --release -p zedext-cli
```

产物在 `<仓库>/target/release/zedext`：插件目录内的第二档直接认，不用配 `PATH`。或者让 Cargo 装进
`~/.cargo/bin`（该目录在 `PATH` 里的话插件也能找到）：

```sh
cargo install --path crates/cli
```

（已经 clone 了本仓库、只差让 Neovim 加载它？见上面的「插件：用本地 clone 目录」。）

### CLI：手动放预编译包

从本仓库 Releases 下载对应平台的包（`zedext-<version>-<target>.tar.gz`），解出 `zedext` 放到插件的
`bin/` 目录：

```sh
tar -xzf zedext-<version>-x86_64-unknown-linux-gnu.tar.gz -C <插件目录>/bin/
```

支持的产物：`x86_64-unknown-linux-gnu`、`aarch64-unknown-linux-gnu`、`x86_64-apple-darwin`、
`aarch64-apple-darwin`。Linux 预编译包要求 glibc ≥ 2.35，macOS 包要求 macOS 11+；更老的
发行版请走源码构建，本版不提供 musl 静态二进制。同一 release 附 `sha256sums.txt`，可先校验：

```sh
sha256sum -c sha256sums.txt          # macOS：shasum -a 256 -c sha256sums.txt
```

### 网络不通怎么办

- 下载走 GitHub；换镜像用 `ZEDEXT_BASE_URL`（`install.sh` 直接认，插件自举会原样传给子进程）：

  ```sh
  ZEDEXT_BASE_URL=https://<镜像>/dalingng/neovim-zedext bash install.sh
  ```

  浮窗里也可以配 `setup({ cli = { base_url = "https://<镜像>/dalingng/neovim-zedext" } })`。
- 本机有 Rust 就不必下二进制：浮窗选 B，或手跑 `cargo build --release -p zedext-cli`（同名目标目录，
  插件第二档直接认）。
- 也可以手动下 release 包放进 `<插件目录>/bin/`（见上一节）。

### 插件如何找到 CLI

不传 `bin` 时按顺序探测（`lua/zedext/config.lua:89`），与 README 安装段末尾的表一致：

| 顺序 | 位置 |
|---|---|
| 0 | `setup({ bin = "/path/to/zedext" })`（显式指定，优先一切） |
| 1 | `<插件目录>/bin/zedext` |
| 2 | `<插件目录>/target/release/zedext` |
| 3 | `PATH` 里的 `zedext`（`vim.fn.exepath`，兜底） |

### data_dir 怎么选

- **插件**只认 `stdpath("data")/zedext`（Linux 上是 `~/.local/share/nvim/zedext`），`setup({ data_dir })`
  可改；
- **CLI** 不给 `--data-dir` 时按顺序挑：CLI 缺省目录 `XDG_DATA_HOME/zedext`（有 `extensions/` 就用它）
  → Neovim 侧 `stdpath("data")/zedext`（插件装的扩展在这里）→ 都没有就还是 CLI 缺省目录；
- 走到 Neovim 侧时 stderr 打一行提示（每进程一次），显式 `--data-dir` 不探测、不提示。

所以从 shell 直接跑 `zedext plugin list` / `zedext dap run <id>` 一般就能看见插件装的那份，不用再手带
`--data-dir`；探测只选目录，不创建、不迁移、不删任何已装扩展。

## 快速上手

```lua
require("zedext").setup()
```

最小流程：

1. `:ZedExt`（或 `<leader>zx`）打开安装窗口：`<Tab>` 或 `1/2/3` 切 `language` / `dap` / `snippets`，
   直接打字实时过滤（匹配 `id` 或名称，大小写不敏感）；
2. `<C-e>` 切「全部 / 只看已装 / 只看未装」，`<CR>` 在未装条目上直接安装（下载 wasm、校验
   sha256、解包到 `data_dir`），装完该行变 `✓`、窗口不关；
3. `<CR>` 在已装条目上进动作菜单：启用 / 停用 / 更新（启用 = 解析 LSP 命令并写
   `vim.lsp.config("zedext-<id>")`）；
4. 打开对应文件 → 客户端 attach，补全 / 诊断来自扩展声明的那个 LSP。

扩展依赖的 LSP 必须已在 `PATH`：比如用 `toml` 扩展前先装 `taplo`
（`cargo install taplo-cli --locked`）。缺 LSP 时 `enable` 报 `lsp_missing`（退出码 6）；
装好后 `:ZedExt refresh` 清缓存再试。

上面是**扩展**这条路。Go / Rust / TS / YAML 这类 Zed 内置语言没有 marketplace 扩展，走「原生
语言预设」：`setup({})` 默认就开，本机装了的 `gopls` / `rust-analyzer` / `ts_ls` /
`yaml-language-server` 会自动接上，没装的自动跳过。**打开 `.go` 没反应**只有两种原因：`native`
被显式写成 `false`，或者本机没装 `gopls`（`:checkhealth zedext` 会写「缺 gopls」）。C/C++、Bash、
Python 也在预设里（`clangd` / `bash-language-server` / `basedpyright`，没装 basedpyright 就退到
`pyright`），装好对应二进制即可。

## 配置项

`require("zedext").setup(opts)` 的默认值（`lua/zedext/config.lua:6-81`），重复调用幂等合并：

| 选项 | 默认 | 说明 |
|---|---|---|
| `bin` | `nil` | `zedext` 路径；`nil` 按 `bin/zedext` → `target/release/zedext` → `PATH` 探测 |
| `data_dir` | `nil` | 扩展安装根目录；`nil` 用 `stdpath("data")/zedext` |
| `conflict` | `"warn"` | 与已有 `vim.lsp.config["zedext-<id>"]` 撞车：`warn` / `skip` / `force` |
| `lsp_autostart` | `true` | 启用扩展后是否立即 `vim.lsp.enable` |
| `completion` | `true` | 打字自动补全；`false` 不碰选项与 autocmd；检测到 nvim-cmp / blink.cmp 时自动让位 |
| `auto_enable` | `true` | 打开文件时按 filetype 自动启用匹配的 `parsable` 扩展 |
| `picker` | `nil` | `nil` 自动（telescope → fzf-lua → snacks → 内置浮窗）；或 `"telescope"` / `"fzf-lua"` / `"snacks"` / `"builtin"` / `"ui_select"` |
| `native` | `true` | 原生语言 LSP 预设：默认开（只接本机装了的）；`false` 关，表按语言 / 客户端名挑，见「原生语言预设」 |
| `diagnostics` | `{ pull = {} }` | 需要客户端主动 pull 诊断的扩展 id 列表，见「pull 诊断」 |
| `cli` | `{ auto_install = true }` | CLI 自举：启动发现没有 CLI 时问一次；`auto_install = false` 不弹；`base_url` 覆盖下载基址，见「CLI：自举」 |
| `colors` | `"syntax"` | 配色：默认只铺 Zed 的语法色（保住终端底色）；`false` 完全不动；`true` / `"主题名"` 整片 Zed 主题，见「主题」 |
| `keymaps` | 三条 `<leader>z*` + `lsp` 七条 | 键位，见「键位」；`false` 关全部 |
| `lang` | `"auto"` | 界面语言：`auto` 跟 `$LANGUAGE` / `vim.v.lang` / `LC_ALL` / `LC_MESSAGES` / `LANG`（`zh` 前缀中文、其余中文回退）；也可 `"zh"` / `"en"`，运行时 `:ZedExt lang` 切，见「语言（中英）」 |

`keymaps.lsp` 默认 `{ references = "grr", code_action = "gra" }`；其余 LSP 键位（`gd` / `gD` /
`K` / `gl` / `<C-s>`）固定。`colors` 表里的 `theme` / `zed_data` / `config_dir` 定义在
`lua/zedext/colors.lua:26`。

示例：

```lua
require("zedext").setup({
  data_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "zedext"),
  conflict = "skip",
  picker = "fzf-lua",
  auto_enable = false,
  keymaps = {
    lsp = { references = false }, -- 不绑 grr
  },
  diagnostics = { pull = { "csharp" } },
  colors = { theme = true, zed_data = "/mnt/data/zed" },
})
```

两个默认开项（`native` / `colors`）的常用写法，按需要抄一行：

```lua
require("zedext").setup({})                          -- 默认：原生预设 + Zed 语法色，终端底色不动
require("zedext").setup({ native = false })          -- 不要 Go / Rust / TS 这些原生预设
require("zedext").setup({ colors = false })          -- 配色完全不动
require("zedext").setup({ colors = true })           -- 整片 Zed 主题（含背景与 Normal）
require("zedext").setup({ colors = "LazyVim Moon" }) -- 指定一个 Zed 主题，同样整片
```

## 语言（中英）

界面文案（通知、键位说明、浮窗标题与提示、`:checkhealth`、`:ZedExt` 的命令说明）来自插件自带的
gettext 目录，默认 `lang = "auto"`。

译文放在插件根：`locale/en/LC_MESSAGES/zedext.po` 是源文件，同目录的 `zedext.mo` 是生成物，两个都提交。
**msgid 就是源码里的中文文案，msgstr 是英文**——中文不需要额外文件，未命中就回退 msgid（中文）。
Neovim 没有 `bindtextdomain()`，`.mo` 也只认 `$VIMRUNTIME` 那一套，所以插件按自己的文件位置找到插件根、
自己读 `.mo`。

auto 的判定顺序跟 libintl 一样：`$LANGUAGE`（冒号分隔的列表，取第一个认得的）→ `vim.v.lang`
（`:language messages` 改的就是它）→ `$LC_ALL` → `$LC_MESSAGES` → `$LANG`。locale 名先去掉
`.codeset` 与 `@modifier`：`zh` 前缀（`zh_CN.UTF-8` / `zh_TW` / `zh-Hans`）用中文，`en` 前缀用英文，
`C` / `POSIX` / 空当没设继续往下找，整条链都没有可用值时用中文（即 msgid）。

```lua
require("zedext").setup({ lang = "auto" }) -- 默认：跟系统
require("zedext").setup({ lang = "zh" })   -- 固定中文
require("zedext").setup({ lang = "en" })   -- 固定英文
```

非法值（比如拼成 `"zn"`）按 `auto` 处理，并 WARN 一句告诉你写错了。

运行时切换，立即生效，不用重启：

```vim
:ZedExt lang        " 打印当前语言（含 auto 解析成什么）
:ZedExt lang en     " 切英文，键位当场重建
:ZedExt lang zh     " 切中文
:ZedExt lang auto   " 交回系统语言
```

切换会重建全局键位、LSP buffer-local 键位、`]c`/`[c`、snippet 的 `<Tab>`，以及 `:ZedExt` 的说明；
**autocmd 的说明**要等下一次 `setup()`（下次启动）才换，运行中 `:verbose autocmd` 看到的还是旧语言。

不翻译的东西（故意留原样）：

- 命令名与子命令（`:ZedExt install` / `refresh` / `info` / `colors` / `snippets` / `git` / `cli` / `lang`）；
- 键位的按键本身（`gd` / `K` / `<leader>zx` …）；
- 语言服务器自己给的条目与状态词（`:ZedExt` 列表里的 `parsable` / `language-only` / `broken`、
  LSP 返回的代码动作标题等）——那是服务端的输出，翻不了也不该翻；
- Neovim 内置映射的说明（`grn` / `grr` / `gra` 在你没让本插件接管时的原生 `desc`）。

`install.sh` 的输出也跟语言走，规则同上，另有 `ZEDEXT_LANG`（`zh` / `en` / `auto`）可以直接钉死：

```sh
ZEDEXT_LANG=en bash install.sh      # 英文输出与英文片段注释
ZEDEXT_LANG=zh bash install.sh      # 中文
ZEDEXT_LANG=auto bash install.sh    # 默认：LC_ALL → LC_MESSAGES → LANG
```

改译文：编辑 `.po` 里的 `msgstr`，重新生成 `.mo`，两个文件一起提交。生成器是纯 Lua
（`scripts/po2mo.lua`，不需要装 `msgfmt`）：

```sh
nvim --headless -u NONE -l scripts/po2mo.lua   # 读 locale/en/LC_MESSAGES/zedext.{po,mo}
```

`tests/lua/gettext.lua` 会照着 `.po` 重新生成一遍再和提交的 `.mo` 逐字节比对，忘了更新 `.mo` 就会红。
同一个词的不同义项用 `msgctxt` 分开：浮窗标题里的「定义」是 `msgctxt "float-title"`，句子里的「定义」
没有上下文，两条各自翻译。

## 语言支持：`zedext plugin`

扩展的安装、已装版本、依赖的 LSP 状态全归 `zedext plugin` 管，与 MCP、DAP 无关。

### `zedext plugin list`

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

（只列这个 data_dir 里真的装着的扩展；一条没装就只有表头，`--json` 是 `[]`。）

- `installed`：该 data_dir 里实际装着的版本（只列已装的，所以总有值）；
- `status`：静态判定的三态，见本节末尾；
- `needs LSP`：扩展 `[language_servers.<name>]` 的键（与它声明的语言同名时给 `-`，那种情况只有
  `check` 跑一次解析才拿得到真名字）；
- `本机` 与 `resolve` / `check` 走同一份解析：先找 `<扩展安装目录>/<二进制名>`（扩展自己下载二进制的
  落点），没有再按 basename 回退 `PATH`，命中就打印绝对路径；`✗` = 按静态推断的二进制名两处都没有找着（**不代表扩展用不了**，真名跑
  `check` 才知道）；`?` = 命令由扩展 wasm 决定（如 `neocmake` 的键 `cmake`），静态判不了，得跑
  `zedext plugin check <id>`；`-` = 扩展没声明 server（纯语法），不涉及 LSP。表格下面那几行就是这份
  图例（这条命令不下载任何东西）；
- `--json`：字段集固定（`id` / `name` / `version` / `abi` / `archive_sha256` / `status` /
  `capabilities` / `language_servers` / `needs_lsp_binary` / `known_limits` / `host_imports` /
  `filetypes` / `installed` / `lsp{binary,path,required}`），取不到的给 `null` / 空数组，键一个不少；
- `filetypes` 从扩展自带 `languages/*/config.toml` 的 `path_suffixes` 合成，插件拿它映射 Neovim
  filetype，所以装了 `sql` / `neocmake` 这类扩展，Lua 侧一行不改就能用。

`status` 取值：`parsable`（manifest 可读 + ABI 在 0.6.0–0.7.0 + 有默认 server，只有这一态会被自动
启用接管）、`language-only`（manifest 可读、没有 `language_servers`——纯语法，有高亮无 LSP）、
`broken`（manifest 读不出 / ABI 越界 / 所有 server 都声明在 `opt_in_languages` 里）。仓库里不再有
任何白名单：装哪个、装什么版本由市场和用户决定，状态只按已装目录里的 `extension.toml` 现算。

### `zedext plugin install <id>`

```console
$ zedext plugin install csharp --data-dir ~/.local/share/nvim/zedext
installed /home/dng/.local/share/nvim/zedext/extensions/csharp/1.3.0
LSP csharp-ls: /home/dng/.local/bin/csharp-ls
```

装哪个扩展都不设门禁，装的一律是市场最新版：

- 下载地址 `https://api.zed.dev/extensions/<id>/download`，解包后打印实测 sha256；
- 想钉版本就把这个 sha256 记下来，下次加 `--sha256 <hex>` 让它自己校验（不符即失败，信息带期望与
  实测）；
- **「版本 + sha 钉死」这套能力已经没有了**：下载端只给最新版，sha256 又只对应某一个具体版本，所以
  仓库里不再维护版本表。

```console
$ zedext plugin install sql --data-dir /tmp/zedext-readme-56
sha256 6a27b9f4a9b6db34612d31aded30594d9ee69745ba470cd6e7fb12562faec393
installed /tmp/zedext-readme-56/extensions/sql/1.1.8
```

版本号不用预先知道：解包后从扩展自带的 `extension.toml` 读，落到
`<data_dir>/extensions/<id>/<version>/`。LSP 解析不到（扩展目录和 `PATH` 都没有）不升级成失败
（扩展确实装好了，退出码仍 0），只提示缺哪个二进制以及复核命令。

### `zedext plugin check <id>`

自检：LSP 在不在、扩展能不能解析出命令。任意**已装**扩展都能自检（server 名从已装 manifest 取，
跑一次解析出命令）；纯语法扩展没有外部依赖，直接算通过：

```console
$ zedext plugin check csharp --data-dir ~/.local/share/nvim/zedext
{"command":"/home/dng/.local/bin/csharp-ls","id":"csharp","ok":true}
```

manifest 没有二进制字段，所以 `check` 会先按「server 键 = 二进制名」猜一个——这只当提示：猜的名字
本机没有不再短路，照样跑 wasm 按真实命令判定（scss 扩展的 `scss-lsp` 实际调的是
`vscode-css-language-server`）。要指定解析哪一台加 `--server <id>`（`[language_servers.<id>]` 的键名），
未知 id 会列出可用的名字；`resolve` 同样认这个参数。

旧名 `list` / `install` / `verify` 保留到 1.0，执行时在 stderr 提示一次迁移，`--help` 里只出现
`plugin`。

扩展声明的 LSP 命令按 Zed 的 `path_from_extension` 语义解析（`resolve` / `check` / `preflight` /
MCP 共用这一个决策点），顺序是：

1. **相对路径**（如 `languages/neocmakelsp`）：先看 `<扩展安装目录>/<命令>`——那是扩展自己下载
   二进制的落点；那里有文件且有执行位就用它；
2. 没有再按 **basename 回退 `PATH`**（比 Zed 宽松：用户自己装了同款 LSP 也能用，`languages/neocmakelsp`
   会去找 `PATH` 里的 `neocmakelsp`）；
3. **绝对路径**原样校验，不看 `PATH`；
4. 都没有才报 `lsp_missing`（退出码 6），hint 分三种指路：相对路径说明它本该由扩展通过
   github / download-file 自己下载（本版宿主不实现）、并给出该放到的路径；绝对路径说那个文件不存在；
   裸名让你装好并确保在 `PATH`。扩展目录里有同名文件但没有执行位时，hint 会补一句 `chmod +x`。

### `zedext plugin preflight <id>`：静态自检（不实例化 wasm）

```console
$ zedext plugin preflight sql --data-dir /tmp/zedext-readme-56
扩展 sql 1.1.8（/tmp/zedext-readme-56/extensions/sql/1.1.8）
language: 通过（1 个语言、1 个 filetype；grammar: sql）
lsp: 不可用：没有 extension.wasm（纯语法扩展，不提供 LSP）
dap: 不可用：未声明 debug_adapters
snippets: 不可用：未声明或文件缺失
```

只读扩展包里的文件与 wasm 导入表（wasmtime 编译一次、不跑 `init-extension`），所以没有副作用、也
不要求本机装好 LSP。`--json` 给四类判定：`{"language":{"ok","languages","filetypes","grammars",
"problems"},"lsp":{"ok","status","reason","servers","abi","needs_download"},"dap":{"ok","adapters"},
"snippets":{"ok","files"}}`。

`lsp.status` 是三态，读 JSON 的脚本**以它为准**：

- `ok`：静态看不出问题（ABI 在支持范围、导入表没有本版宿主不实现的包、有默认 server，命令也解析
  得到）；
- `unavailable`：静态能确认不可用，`reason` 写清为什么；
- `unknown`：命令由 wasm 决定、还得靠扩展自己下载二进制，静态确认不了——判决要跑
  `zedext plugin check <id>`（真跑一次解析），或用 `--lsp` 直接指定命令。

`ok` 字段只在 `status` 为 `ok` 时是 `true`；`unavailable` 的 `false` 是确定的不可用，而 **`unknown`
的 `false` 并不代表不可用**——判可用性看 `status`，别只看 `ok`。

`needs_download` 是**静态初筛**，不是判决：它只扫 wasm 导入表，列出组件 import 了、而本版宿主只留
stub 的下载 / 外部进程接口（`github` / `download-file` / `make-file-executable` 这类）。import 了
不代表那条路径真的会走——`PATH` 里已经有二进制时走的是 `PATH` 分支，根本不碰下载，所以它会**高估**
（实测约一成半的命中并不会真卡住）。例如本机装了 `taplo` 时，`toml` 的 `needs_download` 仍列出
`github` / `download-file`，而 `status` 是 `ok`。要真判决请跑 `zedext plugin check <id>`。

### `zedext plugin catalog`：市场目录 + 本地已装状态

```console
$ zedext plugin catalog --data-dir ~/.local/share/nvim/zedext
language (365)
html                     HTML                         0.3.2              no-wasm
toml                     TOML                         1.1.0              parsable
java                     Java                         6.8.30     [已装]  parsable

dap (15)
...

snippets (44)
...
```

数据源 `https://api.zed.dev/extensions?max_schema_version=1`，缓存在 `<data_dir>/catalog.json`，24 小时
内不重复拉网（`--refresh` 强制刷新；网络失败回落到旧缓存并提示，不硬失败）。`--json` 契约：
`{"extensions":[{"id","name","version","abi","categories","installed","status","reason"}]}`。

### 扩展要用的 LSP：得自己装

| 扩展 | 状态 | 需要装好的 LSP |
|---|---|---|
| `toml` | parsable | `taplo`（`cargo install taplo-cli --locked`） |
| `php` | parsable | `intelephense`（`npm i -g intelephense`） |
| `ruby` | parsable | `ruby-lsp`（`gem install ruby-lsp`） |
| `csharp` | parsable | `csharp-ls`（`dotnet tool install -g csharp-ls`）+ .NET SDK；工程里要有 `.csproj` / `.sln` |
| `emmylua` / `zig` | parsable | 对应 `emmylua_ls` / `zls`，需自备 |
| `lua` | broken | `lua-language-server`，扩展取 LSP 时必然请求 `github.latest-github-release`，本版宿主不实现，`resolve` 必报 `requires_download` |

## MCP：给 agent 用

`zedext mcp` 起一个 stdio MCP server，把 LSP 的定义 / 引用 / 悬浮 / 诊断交给 agent，
**不需要 Neovim**。前置条件：扩展已装、`zedext plugin check <id>` 通过、`--data-dir` 指对。

```console
$ zedext mcp --help
$ zedext mcp --data-dir ~/.local/share/nvim/zedext
```

客户端配置（以标准 `mcpServers` 形状为例）：

```json
{
  "mcpServers": {
    "zedext": {
      "command": "zedext",
      "args": ["mcp", "--data-dir", "/home/me/.local/share/nvim/zedext"]
    }
  }
}
```

九个工具。位置类参数统一 `{ file, line, column }`（1-based，`column` 按字节）；
`symbols` / `diagnostics` 只要 `file`，`rename` 多一个 `new_name`，`code_action` 可用
`end_line` / `end_column` 把范围扩到多行（缺省只到当前行行尾）：

| 工具 | 调用的 LSP 请求 |
|---|---|
| `definition` | `textDocument/definition` |
| `references` | `textDocument/references`（含声明本身） |
| `hover` | `textDocument/hover` |
| `diagnostics` | `textDocument/diagnostic`（主动 pull；push 型服务端读已送达缓存） |
| `symbols` | `textDocument/documentSymbol`（DocumentSymbol 层级与 SymbolInformation 扁平都收） |
| `type_definition` | `textDocument/typeDefinition` |
| `implementation` | `textDocument/implementation` |
| `rename` | `textDocument/rename`（只返回跨文件 edits，**不落盘**） |
| `code_action` | `textDocument/codeAction`（返回 edits / `needsCommand` / `disabled`，不执行） |

- **帧格式**：MCP stdio transport 是**每行一个 JSON**（JSON-lines），不是 LSP 的
  `Content-Length` 头；写入只按 JSON-lines，读取两种都接受。
- 语言服务器按「客户端 + 项目根」懒启动并复用；stdin EOF 时关掉所有子进程再退出。
- `definition` / `references` / `hover` / `symbols` / `type_definition` /
  `implementation` 冷启动首查为空时最多等 3 s 重试（2 次，间隔 1.5 s）；`diagnostics` 有
  30 s 预算（先读 `publishDiagnostics` 缓存，空才主动 pull）；`rename` / `code_action` 不重试。
- **写操作不落盘**：`rename` / `code_action` 只返回 edits（行列 1-based、列按字节）与命令标记，
  改不改文件由调用方决定；服务端的 `workspace/applyEdit` 一律回 `applied: false`。
- 扩展没装时会给出两条出路：装到当前 `--data-dir`，或把 `--data-dir` 指向 Neovim 侧的
  `stdpath("data")/zedext`。

`--lsp` 是**调试脚注**：跳过扩展解析，直接把命令交给这个 MCP 进程
（`zedext mcp --lsp "csharp-ls"`），只影响这一次进程，不是安装方式。

## 调试（DAP）

`zedext dap` 有两个入口：`zedext dap <id>` 只解析扩展声明的适配器启动命令（不起进程），
`zedext dap run` 真的跑一次调试。两者都不是交互式调试界面。

### 只解析适配器命令：`zedext dap <id>`

`zedext dap` 解析扩展声明的调试适配器（`[debug_adapters.*]`，退化到
`debug_adapter_schemas/*.json` 的文件名），**只解析、不启动进程、不建连接**。

```sh
zedext dap <id> --worktree <root> \
  [--adapter <name>] [--config '<json>'] [--adapter-path <exe>] [--json]
```

- `--adapter` 缺省取扩展声明的第一个；
- `--config` 缺省 `{"request":"launch","program":"","args":[],"cwd":"<worktree>"}`；
- 扩展在 `get-dap-binary` 里**只认 `user-installed-path`** 给的适配器路径，不给就会去 GitHub
  下载（宿主不支持）。所以 CLI 缺省按适配器名在 `PATH` 里找一次，或用 `--adapter-path` 显式指定；
- 解析不出来是 `dap_unavailable`（退出码 7）；成功时 `--json` 输出
  `{ command, arguments, envs, cwd, connection, requestArgs }`。

例：csharp 扩展声明了 `netcoredbg`，本机装好后：

```sh
zedext dap csharp --worktree . --adapter netcoredbg --adapter-path ~/.local/bin/netcoredbg --json
```

### 跑一次调试：`zedext dap run`

适用场景是**一次性批处理**：设断点 → 跑到断点 → 打印调用栈与局部变量 → 退出，用退出码说明
「有没有快照」。它服务的是 agent 那种循环（改代码 → 跑 → 停在断点看变量 → 再改），不是给人
反复单步的界面：会话不跨命令保留，没有 continue / step-in / 断点增删。交互式调试请用
nvim-dap，本插件不提供。

#### 参数

| 参数 | 为什么需要 |
|---|---|
| `--break <文件>:<行>` | 断点必须在会话开始前给齐（适配器发 `initialized` 事件后才允许设断点），一次运行不再交互加断点；可重复，相对路径按 `--worktree` 解析 |
| `--steps <N>` | 停在断点后自动单步 N 次再取快照，省掉「停一次、再跑一次」的循环；N 步内程序结束就是正常退出（`state: running`） |
| `--print <表达式>` | 变量列表只有一层，看不到 `len(values)` 这类表达式结果；可重复，每条形如一次 REPL 求值 |
| `--adapter-cmd <命令>` | 直接用现成适配器：给了它就不走扩展解析、不要求扩展已安装（`zedext dap run <id>` 那条路要求先 `zedext plugin install`）；按 shell 习惯切分，成对引号可用 |
| `--config <JSON>` | 需要 `attach` 或额外 launch 参数（`cwd`、`args`、`env`…）时用；`request` 字段决定 launch/attach，其余字段原样交给适配器 |
| `--program <路径>` | 覆盖 `--config` 里的 `program`；`launch` 必须有被调试程序，缺了报用法错（退出码 2） |
| `--timeout <秒>` | 整个会话的总超时（默认 30），到点杀掉适配器；给启动慢的程序留余量，也是 agent 侧防挂死的兜底 |
| `--json` | 结构化输出，脚本/agent 直接解析：`state` + `adapter` + `stop` / `stack` / `variables` / `prints` |

#### 例 1：文本模式（停在断点）

先准备一个可调试的程序和 debugpy（`python -m venv <venv> && <venv>/bin/pip install debugpy`）：

```python
# sample.py
def add(a, b):
    total = a + b
    return total


def main():
    values = [1, 2, 3]
    total = sum(values)
    result = add(total, 5)
    print("result:", result)


main()
```

```console
$ cd /tmp/dap-demo
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" \
    --program sample.py --break sample.py:2 --worktree .
适配器: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
停在 /tmp/dap-demo/sample.py:2（breakpoint）
栈:
  #0 add  /tmp/dap-demo/sample.py:2
  #1 main  /tmp/dap-demo/sample.py:9
  #2 <module>  /tmp/dap-demo/sample.py:13
局部变量:
  a = 6 (int)
  b = 5 (int)
$ echo $?
10
```

`$VENV` 换成自己的 venv 路径。输出里的路径是适配器回报的绝对路径。

#### 例 2：`--json`（同一次运行，结构化）

```console
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" \
    --program sample.py --break sample.py:2 --worktree . --json
{
  "adapter": {
    "command": "/home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter"
  },
  "stack": [
    {
      "file": "/tmp/dap-demo/sample.py",
      "function": "add",
      "line": 2
    },
    {
      "file": "/tmp/dap-demo/sample.py",
      "function": "main",
      "line": 9
    },
    {
      "file": "/tmp/dap-demo/sample.py",
      "function": "<module>",
      "line": 13
    }
  ],
  "state": "stopped",
  "stop": {
    "file": "/tmp/dap-demo/sample.py",
    "function": "add",
    "line": 2,
    "reason": "breakpoint"
  },
  "variables": [
    {
      "name": "a",
      "type": "int",
      "value": "6"
    },
    {
      "name": "b",
      "type": "int",
      "value": "5"
    }
  ]
}
$ echo $?
10
```

`stopped` 时 `stack` / `variables` 才出现；`prints` 只在给了 `--print` 时出现。

#### 例 3：`--steps` + `--print`（单步两步再求值）

在 `sample.py:7` 停下（此时 `values` 还没赋值），单步 2 次到第 9 行，再求值：

```console
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" \
    --program sample.py --break sample.py:7 --steps 2 \
    --print 'values' --print 'total' --print 'len(values)' --print 'values[9]' \
    --worktree .
适配器: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
停在 /tmp/dap-demo/sample.py:9（breakpoint）
栈:
  #0 main  /tmp/dap-demo/sample.py:9
  #1 <module>  /tmp/dap-demo/sample.py:13
局部变量:
  total = 6 (int)
  values = [1, 2, 3] (list)
values = [1, 2, 3] (list)
total = 6 (int)
len(values) = 3 (int)
values[9] = 求值失败: Traceback (most recent call last):
  File "<string>", line 1, in <module>
IndexError: list index out of range
（13）
$ echo $?
10
```

两个可见行为：`values` 作为列表只给一行摘要（不展开元素）；`values[9]` 求值失败**不影响**
退出码与前三条 print——错误只落在这一条上（`--json` 里是 `prints[].error`）。

不给断点、或 `--steps` 把程序走完时，没有快照但也不是错误：

```console
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" --program sample.py --worktree .
适配器: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
程序已结束，没有停在断点
$ echo $?
0

$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" \
    --program sample.py --break sample.py:13 --steps 1 --worktree . --json
{
  "adapter": {
    "command": "/home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter"
  },
  "state": "running"
}
$ echo $?
0
```

#### 退出码

| 码 | 含义 | agent 该怎么处理 |
|---|---|---|
| 0 | 程序已结束：跑完（`state: exited`）或 `--steps` 走完（`state: running`） | 没有快照可看；要变量就加断点或加大 `--steps` 重跑 |
| 10 | 仍停在断点，`state: stopped` 带栈与变量 | 读 `stop` / `stack` / `variables` / `prints`，改代码后重跑 |
| 7 | 适配器不可用：命令起不来、扩展未装、扩展没声明 `debug_adapters` | 装适配器或改 `--adapter-cmd`；同一条命令重试没有意义 |
| 3 | 超时，或协议帧/响应错误（适配器回 `success: false`） | 超时加大 `--timeout`；协议错先看 stderr 尾部的「适配器 stderr」 |
| 2 | 参数错：`--break` 不是 `<文件>:<行>`、`--config` 不是 JSON 对象、`request` 不是 launch/attach、缺 `program` | 改参数重跑 |

#### 语义三条（容易踩的）

- **`--steps` 先执行，`--print` 后执行**：先按 N 次 `next` 走到新位置，再取快照并在那一帧上求值；
  所以 print 看到的是单步之后的状态。
- **`--print` 的表达式原样交给适配器解释**：debugpy 按 Python 语法、dlv 按 Go 语法，CLI 不做任何
  翻译或改写。求值失败不致命：错误进 `prints[].error`（文本模式打「求值失败: …」），其它 print
  与退出码不受影响。
- **`variables` 只取一层**：作用域按「名字是 `Locals`」→「`presentationHint` 是 `locals`」→「第一个」
  依次挑一个，只把它那一层的变量列出来：值串是适配器给的摘要（`[1, 2, 3]`），后面的 `(list)` 是
  DAP 的 `type` 字段；不递归展开成员——避免输出从 2 KB 涨到 8 KB。

#### 怎么让某个语言能调试

| 语言 | 适配器 | 安装 | `--adapter-cmd` |
|---|---|---|---|
| C# | netcoredbg | 从 [netcoredbg releases](https://github.com/Samsung/netcoredbg/releases) 解压进 `PATH` | `netcoredbg --interpreter=vscode` |
| Rust / C / C++ | lldb-dap | 随 LLVM 工具链（`lldb-dap`）；或 codelldb 扩展自带的 `lldb-dap` | `lldb-dap` |
| Go | dlv | `go install github.com/go-delve/delve/cmd/dlv@latest` | 见下 |
| Python | debugpy | `python -m venv <venv> && <venv>/bin/pip install debugpy` | `<venv>/bin/python -m debugpy.adapter` |

- 传输只有 **stdio**：适配器必须在 stdin/stdout 上收发 `Content-Length` 帧。dlv 的 `dap` 子命令
  默认监听 TCP 端口（不是 stdio），直接给 `--adapter-cmd "dlv dap"` 拿不到帧、最终超时；本版
  未实现 TCP 传输。
- 本机只真验过 debugpy（1.8.22 / Python 3.14），其余三行是各自文档的用法，**未在本机跑过**。
- `--adapter-cmd` 给了就不要求扩展已安装。走扩展解析（`zedext dap run <id>`）时，扩展要求适配器
  在 `PATH` 里（`worktree.which`）或在扩展 schema 里声明；否则它会转去 GitHub 下载，宿主不支持，
  结果是退出码 7。

#### 已知限制

- 会话不跨命令：一次 `dap run` 起一个适配器进程，结束就退出（`disconnect` 后关 stdin，2 s 内不
  退就 kill）。没有 continue、step-in、断点增删、变量展开，这些要交互式前端。
- `zedext dap run <id>` 不给 `--data-dir` 时按上一节「data_dir 怎么选」回落：CLI 缺省目录有
  `extensions/` 就用它，否则用插件侧 `stdpath("data")/zedext` 并在 stderr 提示一行。本机插件侧装了
  csharp、没装 `netcoredbg`，于是落到适配器上失败（不是「扩展未安装」）：

  ```console
  $ zedext dap run csharp --program sample.py --worktree .
  提示: 未指定 --data-dir，改用 Neovim 侧的扩展目录 /home/dng/.local/share/nvim/zedext（插件装的扩展在这里）
  错误: dap_unavailable: 适配器 netcoredbg 不可用：扩展要宿主提供 github.latest-github-release（本版未实现）；PATH 里找不到名为 netcoredbg 的可执行文件，装进 PATH 或用 --adapter-path 指过去
  也可以用 --adapter-cmd 直接指定调试适配器命令
  $ echo $?
  7
  ```
- `--steps` 之后 `stop.reason` 仍是**首次**停下的原因（示例里是 `breakpoint`），不随单步更新；
  `stop.file` / `stop.line` / `stack` 是当前帧。

## 主题：Zed → Neovim 配色

把 Zed 主题 JSON 的 `style.syntax`（39 个 token）与 `editor.*` UI 色映射成 Neovim highlight：
传统语法组、treesitter captures（`@keyword` / `@function` / `@type` …）、LSP 语义组
（`@lsp.type.*`）、基础 UI（`Normal` / `LineNr` / `Pmenu` / `Diagnostic*` …）。
`#rrggbbaa` 的 alpha 会截掉（Neovim 只认 `#rrggbb`），`font_style` 的 italic / bold 跟着翻。

三档（`setup({ colors = ... })`）：

| 值 | 行为 |
|---|---|
| `"syntax"`（默认） | 只铺语法 / 语义色（`Keyword` / `String` / `Comment` / `@function` / `@lsp.type.*` …）：`Normal` / `NormalNC` / `NormalFloat` 的 fg、bg 一律不动，终端底色与字色原样保留 |
| `false` | 完全不动现有配色 |
| `true` | 整片 Zed 主题：清现有高亮、写 UI 组（含 `Normal` 的背景）、`vim.o.background` 跟着主题走 |
| `"<主题名>"` | 指定一个 Zed 主题，行为同 `true` |

明暗怎么挑：`settings.json` 里 `theme.mode` 写了 `"light"` / `"dark"` 就照写；写 `"system"`（或
不写 `mode`）时 Neovim 拿不到 OS 的明暗，用 `$COLORFGBG`（xterm / konsole 等会设成 `前景;背景`，
背景值 0 附近算深色、15 附近算浅色）近似，没有就退回 `vim.o.background`，再没有就 dark。切
`:set background=light` 会触发 `OptionSet background` 重刷一次，所以跟随系统 / 终端切明暗不用重启。

主题来源（`lua/zedext/colors.lua`）：

- `<zed_data>/extensions/installed/*/themes/*.json`（默认 `~/.local/share/zed`）；
- `<config_dir>/themes/*.json` 与 `<config_dir>/settings.json`（默认 `~/.config/zed`）。

发现结果缓存在 `stdpath('cache')/zedext/themes-index.json`：每个主题文件只记一遍
`name / appearance / index`，按 mtime / size 失效，所以第二次启动不再解析主题文件；改 / 加 / 删
主题文件会自动重建，删掉这个缓存文件也等于强制重扫。主题正文不缓存，应用时照读原文件。

用法：

```lua
require("zedext").setup({})                                 -- 默认：只上语法色，终端配色不动
require("zedext").setup({ colors = false })                 -- 完全不动配色
require("zedext").setup({ colors = true })                  -- 整片 Zed 主题（含背景）
require("zedext").setup({ colors = "LazyVim Moon" })        -- 指定一个 Zed 主题
require("zedext").setup({ colors = {                         -- 表形式：覆盖目录
  theme = "syntax",
  zed_data = "/mnt/data/zed",
  config_dir = "/mnt/config/zed",
} })
```

```vim
:ZedExt colors                 " 浮窗列全部主题，选中即应用（整片）
:ZedExt colors LazyVim Moon    " 直接应用
```

整片模式应用后 `vim.g.colors_name = 主题名小写连字符`（如 `lazyvim-moon`），并广播 `ColorScheme`；
`"syntax"` 档不设 `vim.g.colors_name`、也不 `highlight clear`，你原来的 colorscheme 不会被顶掉。
读不到 Zed 主题（没装 Zed、settings 里没写主题）时安静保持现状，最多一条 info。
插件不接管 treesitter：Neovim 0.12 默认关 treesitter 高亮，需要自己在配置层打开。

## 键位

`setup()` 建立三条默认键位（都带 `desc`）：

| 键 | 作用 |
|---|---|
| `<leader>zx` | 安装窗口（分类 / 输入过滤 / 已装筛选） |
| `<leader>zr` | 清空解析缓存 |
| `<leader>zh` | `:checkhealth zedext` |

LSP attach 到 buffer 时再建七条 buffer-local 映射：

| 键 | 作用 |
|---|---|
| `gd` | 跳到定义（多条时浮窗列表） |
| `gD` | 跳到声明（多条时浮窗列表） |
| `K` | 悬浮文档 |
| `gl` | 诊断浮窗 |
| `<C-s>` | 函数签名 |
| `gra` | 代码动作（中文浮窗） |
| `grr` | 引用列表（浮窗） |

- 已有同名映射就跳过（`K` 通常是 Neovim 自己挂的）；但 `gra` / `grr` 是 Neovim 内置默认映射，
  内置的会被插件覆盖，用户自己 `set` 过的保留。
- 可聚焦浮窗（`K` / `gl`）出现时，插件在当时所在的 buffer 补 buffer-local 的
  `<Esc>` / `q` / `<C-c>`；没有浮窗时原样放行。
- 关闭整组：`setup({ keymaps = { lsp = false } })`；
- 只动引用 / 代码动作：

```lua
setup({ keymaps = { lsp = { references = false } } })       -- 不绑 grr
setup({ keymaps = { lsp = { references = "gr" } } })        -- 改绑（gr 是前缀，需等 timeoutlen）
setup({ keymaps = { lsp = { code_action = false } } })      -- 不绑 gra
setup({ keymaps = { lsp = { code_action = "ga" } } })       -- 改绑 gra
```

- 关闭全部：`setup({ keymaps = false })`；只改一条：

```lua
setup({ keymaps = { ["<leader>zx"] = { rhs = "<cmd>ZedExt<cr>", desc = "..." } } })
```

键位只在 `setup()` 里建，重复调用幂等；`plugin/zedext.lua` 加载时不会覆盖用户映射。

### 安装窗口内键位

`:ZedExt`（或 `<leader>zx`）打开的窗口里，键位都是 buffer-local
（`maparg(..., true).buffer == 1`）：

| 键 | 作用 |
|---|---|
| `<Tab>` | 循环切分类：`language` → `dap` → `snippets` |
| `1` `2` `3` | 直达对应分类（列表模式下按） |
| 直接输入 | 实时过滤：匹配 `id` 或 `name`，子串、大小写不敏感；`<BS>` 删字符 |
| `<C-e>` | 已装三态筛选：全部 → 只看已装 → 只看未装（状态行显示当前态） |
| `<C-n>` / `<C-p>`（或 `↑` / `↓`） | 移动选中项 |
| `<CR>` | 未装：直接安装并刷新该行；已装：动作菜单（启用 / 停用 / 更新） |
| `<Esc>` | 退出输入，回到列表模式 |
| `<Esc>` / `q`（列表模式） | 关闭窗口 |
| `(none)` | 该分类没有条目时列表区的占位文案 |

> 已装筛选是 `<C-e>` 而不是 `<C-i>`：`<C-i>` 与 `<Tab>` 在终端里是同一个键码（0x09），
> 没法同时绑两个动作。

条目按状态分色：已装绿（`ZedExtInstalled`）、不可用红（`ZedExtUnavailable`，即 `incompatible` /
`broken`）、装得成黄（`ZedExtPending`，未装且状态 `parsable`）；三个组默认链接到 `DiagnosticOk` /
`DiagnosticError` / `DiagnosticWarn`，可自行覆盖。目录数据来自 `zedext plugin catalog --json`；CLI 太旧没有这条命令时回退
`plugin list --json`，分类只剩 `language`，装过哪个用 `data_dir/extensions/<id>` 现判。

### 引用列表、定义跳转与代码动作

- `gd` / `gD`：跳到定义 / 声明。只有一条结果时直接跳（`<C-o>` 能回来，不开窗）；多条结果开
  浮窗列表，不像 Neovim 内置那样在底部开 quickfix 窗口。没有结果时提示「找不到定义 / 声明」，
  并说明先等索引建完或看 `:LspInfo`。
- `grr`：当前符号的引用 / 调用列表，每条 `相对路径:行: 代码`，定义排最前，其余按文件 → 行号
  排序；`↑`/`↓`（或 `<C-n>`/`<C-p>`）移动，`<CR>` 跳转并关窗，`<Esc>`/`<C-c>`/`q` 关闭。
  没有 LSP 客户端或符号无引用时只提示，不弹空窗。
- 位置列表（`gd` / `gD` / `grr`）都带预览：移动条目时在右侧（窗口 ≥ 100 列）或下方显示目标行
  上下 10 行、当前行整行高亮；窗口太小时只有列表，不报错。列表里 `<CR>` 跳转、`<C-v>` 竖分屏、
  `<C-x>` 横分屏。
- `gra`：代码动作列表，每条 `中文注解（服务端英文原名）`；disabled 的动作标「（不可用）」。
  执行（apply / resolve / disabled）完全走 Neovim 原逻辑；词典在 `lua/zedext/code_action.lua`，
  可自行增删。

## 自动启用

`setup()` 默认装一个 `FileType` autocmd：打开文件时按**状态为 `parsable` 的已装扩展**所声明的
`filetypes` 解析并启用，启动阶段不再全量 spawn。每个扩展每会话最多解析一次（成功或失败都记账），
失败只提示一次；没有扩展认领的 filetype（`text` / `markdown` 等）一个子进程都不起，
`language-only` / `broken` 的扩展不会被自动启用。装好 LSP 后 `:ZedExt refresh`（或 `<leader>zr`）
重置失败记录再重试。

已经由 `native` 预设接管的 filetype（预设状态是 `enabled`，或你自己在 `vim.lsp.config` 里配了
同名客户端）不会再走扩展这条路：同一 filetype 只挂一个客户端，也不会再冒「需要自动下载 LSP」。
`native` 没装对应 LSP 时（状态是 `missing:*`）扩展路径照旧。

关闭：`setup({ auto_enable = false })`，不影响手动 `:ZedExt` 启用 / 停用。

`enable(id)` 会对已经打开的匹配 buffer 立即 attach，不需要重新 `:e`。`root_dir` 按 buffer
向上找 `.git` / `Cargo.toml` / `composer.json` / `Gemfile` / `package.json`，找不到退到文件所在
目录，最后才是 cwd。

## 原生语言预设

自动启用只翻译 Zed 扩展。Go / Rust / TypeScript 这些是 Zed 内置语言，marketplace 里没有扩展；
插件另给一份内置预设（`lua/zedext/native.lua`），默认开：装了就接、没装自动跳过，用户自己
在 `vim.lsp.config` 里配过同名客户端的不覆盖。

| 客户端 | 命令 | filetypes |
|---|---|---|
| `gopls` | `gopls` | `go` / `gomod` / `gowork` / `gotmpl` |
| `rust_analyzer` | `rust-analyzer` | `rust` |
| `ts_ls` | `typescript-language-server --stdio` | `javascript` / `javascriptreact` / `typescript` / `typescriptreact` |
| `vue_ls` | `vue-language-server --stdio` | `vue` |
| `yaml_ls` | `yaml-language-server --stdio` | `yaml` |
| `jsonls` | `vscode-json-language-server --stdio` | `json` / `jsonc` |
| `cssls` | `vscode-css-language-server --stdio` | `css` / `less` |
| `some_sass` | `some-sass-language-server --stdio` | `scss` / `sass` |
| `clangd` | `clangd` | `c` / `cpp` |
| `bashls` | `bash-language-server start` | `sh` |
| `basedpyright` | `basedpyright-langserver --stdio`（没装就退到 `pyright-langserver`） | `python` |
| `tailwindcss` | `tailwindcss-language-server --stdio` | `astro` / `css` / `eruby` / `heex` / `html` / `javascript` / `javascriptreact` / `php` / `svelte` / `typescript` / `typescriptreact` / `vue` |

```lua
setup({})                                                 -- 默认：本机装了的全接
setup({ native = false })                                 -- 全关
setup({ native = { go = true, rust = false } })           -- 按语言 / 客户端名挑
setup({ native = { gopls = { cmd = { "/opt/gopls" } } } }) -- 覆盖命令等字段
```

只对 executable 的预设写 `vim.lsp.config` + `vim.lsp.enable`；同名客户端用户已配过就不覆盖。
`basedpyright` 是候选命令：`basedpyright-langserver` 与 `pyright-langserver` 先装哪个用哪个，都没装
就按前者记 missing。装法：`clangd` 走发行版的包管理器（`apt install clangd` / `brew install llvm`），
`bash-language-server` / `basedpyright`（或 `pyright`）走 npm。具体接上了哪个、哪个缺命令，看
`:checkhealth zedext` 的 `native=` 一行，或 `:ZedExt info`。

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
- `vue_ls` / `ts_ls` 缺 `typescript`（tsdk）仍按上面的约定安静跳过、不提示；`:checkhealth zedext` 的
  `native=` 一行与 `:ZedExt info` 仍是完整清单（enabled / 缺命令 / 你自己的配置）。

`tailwindcss` 是 Zed 内置支持的 Tailwind（内置适配器，不是扩展）：插件不代装 LSP，先
`npm i -g @tailwindcss/language-server`；没装就在 `native.state` 里记
`missing:tailwindcss-language-server` 并安静跳过。装了也只在项目真用到 tailwind 时才挂到
buffer（信号见上）。它是附加服务器，和该语言自己的 LSP 并存（`.vue` 上 `vue_ls` 与它一起挂），
所以不占 filetype：`.php` 仍走 `zedext-php` 扩展。

`vue_ls` 还要求本机有 typescript：它在 `initialize` 时**无条件**读
`initializationOptions.typescript.tsdk`。插件从当前 buffer / cwd 向上找 `node_modules/typescript`，
再从 `vue-language-server` 所在目录向上找；两处都找不到就跳过这个预设——打开 `.vue` 安静降级
（不弹 init 错误），`:ZedExt info` 写「缺 typescript」。自己显式给了
`native = { vue_ls = { init_options = { typescript = { tsdk = "..." } } } }` 的以你的为准。

`ts_ls` 也一样：`typescript-language-server` 在 `initialize` 时找不到 typescript 就抛
`Could not find a valid TypeScript installation...`。插件按同一顺序找 tsdk，找到后写进
`initializationOptions.tsserver.fallbackPath`（项目自带 typescript 时仍用项目的），找不到就跳过
这个预设——打开 `.ts` 安静降级（不弹 init 错误），`:ZedExt info` 写「缺 typescript」。自己显式给了
`native = { ts_ls = { init_options = { tsserver = { path = "..." } } } }`（或 `fallbackPath`）的以你的为准。

`vue_ls` 还被设 `init_options.vue.hybridMode = false`：它默认 `true` 时服务器把 `<script>` 里的 TS
功能转交给客户端侧 tsserver（VS Code 由 `@vue/typescript-plugin` 提供），Neovim 没有这个机制，
hover / `gd` / `grr` 就静默返回空。想改回来自己写
`native = { vue_ls = { init_options = { vue = { hybridMode = true } } } }`。

## git 变更标记（默认开）

- `+` / `~` / `_` 落在 sign 列，对应相对 `HEAD` 的新增 / 修改 / 删除行；**只对 tracked 文件**画，
  untracked 不画。
- 打开、保存、退出插入模式、文本变化都会刷新（输入中按 300 ms 节流），**未保存的改动也反映**；
  单文件超过 1 MB 跳过重算、保留上次标记。
- `setup({ git = { gutter = false } })` 只关 sign；`git = { debounce = 100 }` 把刷新推迟 100 ms
  （默认 0）；`git = false` 或 `git.enabled = false` 全关——不装 autocmd、零 sign。
- `:checkhealth zedext` 的 `git=` 一行说明 git 能不能跑、当前目录在不在仓库里；非仓库 / 没装 git
  时安静降级（零 sign、不报错、不通知）。

## 补全（默认开）

LSP 的候选原来只到「数据层」：`vim.lsp.completion.enable` 没被调用、0.12 的 `'autocomplete'`
默认 off，所以打字不弹。`setup()` 现在自己接线（`lua/zedext/completion.lua`）：

- **0.12**：打开 `'autocomplete'`，给 `'completeopt'` 追加缺的
  `menu` / `menuone` / `noselect` / `popup`，给 `'complete'` 追加 `o`，让每个字符都问一次
  omnifunc——**打普通字母就弹**，候选窗浮在光标处，不用先打 `.`。
- **0.11**：没有 `'autocomplete'`（写进去会报 `E539` / `Unknown option`），只按服务端的
  `triggerCharacters` 弹；gopls 的触发字符只有 `.`，所以 **0.11 上仍是「打点才弹」**。
- 三项触发类选项（`'autocomplete'` / `'complete'` / `'completeopt'`）**只设在 attach 了 LSP 的
  buffer 上**（global-local / buffer-local），全局值一个不动——全局一开，`:ZedExt` 的安装窗口里
  打字也会弹候选，候选还是列表里的词；`disable()` 会把这些 buffer-local 值清干净。
- 安装窗口与内置浮窗（能打字的选择器）各自再关一次补全触发（`'complete'` / `'completeopt'`
  置空、`'autocomplete'` off），将来任何全局触发都漏不进这些窗口。
- 两个版本都在 `LspAttach` 时调 `vim.lsp.completion.enable(true, client.id, bufnr,
  { autotrigger = true })`：`<C-y>` 确认时才会展开代码片段、执行 `textEdit` / `command`。
- 只**追加缺的项**，不覆盖你已有的值；不动 `omnifunc` / `completefunc`（0.12 在 attach 时
  自己设成 `v:lua.vim.lsp.omnifunc`）。

用法：打字出候选 → `<C-n>` / `<C-p>` 上下选 → `<C-y>` 确认（`<CR>` 不行，内置补全只认
`<C-y>`）；`<C-e>` 关掉候选窗继续手打。

- 关掉：`setup({ completion = false })`，`'autocomplete'` / `'completeopt'` / `'complete'`
  三项选项与 autocmd 都不碰。
- 装了 **nvim-cmp** 或 **blink.cmp** 会自动让位：`vim.fn.exists(":CmpStatus") == 2` 或
  `require("blink.cmp")` 成功就跳过接管，只提示一次（INFO，重复 `setup()`
  不再刷）；lazy.nvim 拖到 `InsertEnter` 才加载的，第一次进插入模式时再判断一次，探到就
  把动过的选项还原。

## 代码片段（默认开）

装了带 snippets 的扩展以后（`plugin list --json` 的 `snippets` 给出文件绝对路径），插件会读这些
VSCode 风格的文件（`{ "<名字>": { prefix, body, description } }`），按**文件名 stem（Zed 语言名）**
映射到 Neovim filetype：

| stem（Zed 语言名） | filetype |
|---|---|
| `vue.js` | `vue` |
| `typescript` | `typescript` / `typescriptreact` |
| `javascript` | `javascript` / `javascriptreact` |
| `shell script` | `sh` |
| `c++` | `cpp` |
| `c#` | `cs` |

表里没有的 stem 只按「与 filetype 同名」匹配（`go.json` → `go`）。

- 插入模式 `<Tab>`：光标前紧邻的词**精确等于**某条 `prefix` 才展开（展开前把已输入的词删掉）；
  其它情况返回原来的 `<Tab>`，补全菜单开着（`pumvisible()` 非 0）时不抢。
- 只在当前 buffer **真有可用片段**时建 buffer-local 映射；片段按 filetype 缓存，打字路径上不 spawn CLI。
  装完新扩展后缓存会自动清，直接重开文件即可。
- `:ZedExt snippets` 列出当前 buffer 的条目（`prefix  name — description`），选中即展开；没有可用条目时
  提示装一个带 snippets 的扩展。
- 坏文件 / 坏条目跳过，不弹提示（扩展代码不是用户写的）。
- 关掉：`setup({ snippets = false })`；换键：`setup({ snippets = { keys = { expand = "<C-j>" } } })`。

## 光标行 blame 与变更文件列表

只读展示，没有 stage / commit / checkout / stash 的任何入口。

- **光标行 blame**：光标停在哪一行，行末（`virt_text_pos="eol"`）显示 `作者 · 3 天前`，高亮组
  `ZedextGitBlame` 默认 link 到 `Comment`。相对时间的档位：刚刚 / N 分钟前 / N 小时前 / N 天前 /
  N 个月前 / N 年前——和 Zed 的 `inline_blame.date_style = "relative"` 一致。
- **300 ms 防抖**：Zed 的 `inline_blame.delay_ms` 默认 0，我们固定 300 ms，避免光标每动一格就
  fork 一个 `git blame`。这是本项目对 Zed 的一处口径差异。
- 开关：`setup({ git = { inline_blame = false } })` 只关 blame（`git.gutter` 那套变更标记不受影响）；
  `setup({ git = false })` 连变更标记一起关。关掉时零 extmark、不装 autocmd。
- 非 git 仓库 / 未跟踪文件：安静跳过，不弹通知。
- **`:ZedExt git status`**：用和 `gd` / 引用列表同一个选择器后端（telescope / fzf-lua / snacks /
  内置浮窗）列出变更文件，每行 `标记  path`：

  | 标记 | 含义 |
  |---|---|
  | `M` | 修改 |
  | `A` | 新增 |
  | `D` | 删除 |
  | `R` | 重命名 |
  | `U` | 冲突 |
  | `?` | 未跟踪 |

  已暂存的条目在行尾补「（已暂存）」。`<CR>` 打开文件；内置浮窗上 `<C-v>` / `<C-x>` 竖 / 横分屏
  （telescope / fzf-lua / snacks 用它们自己的分屏键位）。
- **`git_branch()`**：`require("zedext").git_branch()` 返回当前分支名，detached HEAD 时返回 7 位
  短 sha，非仓库返回 `nil`。lualine 接入：

```lua
require("lualine").setup({
  sections = { lualine_b = { function() return require("zedext").git_branch() or "" end } },
})
```

## 查看 git 改动：`]c`/`[c`、展开旧版本行、`:ZedExt git diff`

只做**看**：不 stage、不 commit、不改暂存区。

- `]c` / `[c`：跳到下一处 / 上一处改动（buffer-local，只在 git 仓库里的 buffer 建；仓库外的文件不绑）。
  光标在某处改动中间时 `]c` 去下一处、不回本处开头；到头静默停住，不循环。
- `<leader>zp`：展开 / 收起光标所在改动块的旧版本行——`HEAD` 侧的行以 `- ` 前缀、`DiffDelete` 配色的
  虚拟行插在改动块上方，不动真实行也不改 `modifiable`；纯新增的改动块没有旧行，按了不动；buffer 改了
  之后按改动起始行匹配继续保持展开。纯删除的改动块没有新侧行，`]c` / `[c` 与 `<leader>zp` 都认标记所在的那一行，旧行挂在它下方（已经是最后一行就挂在末尾之后）。
- `<leader>zg`（或 `:ZedExt git diff [path]`）：只读 `diff` buffer，内容是当前文件（或指定路径）与
  `HEAD` 的差异，与 `git diff -- <path>` 逐行一致。

```lua
setup({
  keymaps = {
    hunks = { next_hunk = "]c", prev_hunk = "[c" }, -- false 关掉这一对，或写成别的键
    ["<leader>zp"] = false,                        -- 单条 false 不绑
  },
})
```

数据层与侧栏标记见「git 变更标记」一节；两个动作都只在仓库里、文件已跟踪时才有内容。

## pull 诊断

有些 LSP 只做 pull 诊断（如 `csharp-ls`）：服务端动态注册 `textDocument/diagnostic`，客户端
宣告了该能力就不再 push；而 Neovim 客户端宣告能力却不接受动态注册，`server_capabilities`
里没有 `diagnosticProvider`，结果是既不 push 也拉不到。

插件补了一条通道：对 `diagnostics.pull` 里列出的扩展，attach 后用低层 `client:request`
（不做能力检查）主动发 `textDocument/diagnostic`，把报告交给 `vim.lsp.diagnostic.on_diagnostic`。
触发点：`$/progress` 收到 end 后、`BufWritePost` / `TextChanged` 后（500 ms 去抖）、attach 后
先拉一次（冷启动空报告按 2 s 有界补拉，最多 6 次），并带上 `previousResultId`。

默认空列表，push 型服务端（taplo / intelephense / ruby-lsp）不会被多拉。csharp 需要显式开启：

```lua
require("zedext").setup({ diagnostics = { pull = { "csharp" } } })
```

## Lua API

```lua
local zedext = require("zedext")
zedext.install(id)                 -- 安装 / 更新扩展
zedext.enable(id, { settings })    -- 解析并写 vim.lsp.config("zedext-<id>")
zedext.disable(id)                 -- 停用
zedext.list_extensions()           -- 已装扩展数组
zedext.resolve(id, worktree)       -- 宿主解析结果
zedext.refresh()                   -- 清空 resolve 缓存
zedext.explain_error(err, ext)     -- 把宿主错误翻成人话
zedext.git_branch()                -- 分支名 / detached 时的短 sha / 非仓库 nil
require("zedext.picker").select(items, opts, on_choice) -- 用同一选择器选任意列表
```

`resolve` 成功返回：

```lua
{ id, command, args, env = {{k, v}, ...}, init_options,
  workspace_configuration, abi, extension = { id, version } }
```

`enable()` 会拼成 `cmd = {command, args...}`，`env` 转 map，`workspace_configuration` 映射到
`settings`（用户传入的 `settings` 深合并覆盖它）。`enable` 的 `settings` 同时会作为
`--settings` 传给 `resolve`，扩展的 `get-settings` 按 Zed `LspSettings` 形状读取。

## CLI 速查

```console
zedext plugin list [--json] [--data-dir P]
zedext plugin install <id> [--sha256 HEX] [--data-dir P]
zedext plugin check <id> [--server ID] [--worktree P] [--data-dir P]
zedext plugin preflight <id> [--json] [--data-dir P]
zedext plugin catalog [--json] [--refresh] [--data-dir P]
zedext resolve <id> --worktree <root> [--server ID] [--json] [--settings J]
zedext dap <id> --worktree <root> [--adapter N] [--config J] [--adapter-path P] [--json]
zedext dap run [--break F:L]… [--steps N] [--print E]… [--adapter-cmd CMD] \
              [--program P] [--config J] [--timeout S] [--json] [ID]
zedext mcp [--data-dir P] [--lsp CMD] [--settings J]
```

`--settings` 接受内联 JSON 或 `@<文件路径>`。退出码：

| 退出码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 用法错误 / manifest 不支持 |
| 3 | ABI 不支持 / wasm 实例化或调用失败 |
| 4 | 下载、sha256 校验、解包失败 / 扩展未安装 |
| 5 | 扩展要求宿主自动下载 LSP（第一版不支持） |
| 6 | LSP 命令解析不出来（扩展安装目录与 `PATH` 都没有） |
| 7 | 调试适配器解析不出来 |
| 10 | `zedext dap run` 结束时仍停在断点（有快照） |

## 故障排查

- **`requires_download`（退出码 5）**：扩展要宿主替它下载 LSP 或其它文件，本版不实现。
  自己把 `needs_lsp_binary` 装进 `PATH`，再 `:ZedExt refresh`；扩展若把下载写在必经路径上
  （如 `lua` 0.1.11），换版本也绕不过，`plugin list` 里它一直是 `broken`。
- **`lsp_missing`（退出码 6）**：`command` 解析不到可执行文件——相对路径不在扩展安装目录、
  basename 也不在 `PATH`（解析顺序见 `plugin check` 一节）。按 hint 装好后重试；`zedext plugin list`
  的 `本机` 列能直接看到解析结果。
- **`unsupported_abi`（退出码 3）**：扩展声明的 ABI 不在 `0.6.0–0.7.0`。
- **sha256 不符（退出码 4）**：下载被截断或代理改写；删掉该扩展目录重装一次。
- **`zedext` 说扩展没装、插件里却有**：CLI 缺省会先看 `~/.local/share/zedext`，那里有 `extensions/`
  就不回落到插件侧。要么删掉那份旧目录，要么显式 `--data-dir ~/.local/share/nvim/zedext`；
  回落到插件侧时 stderr 会提示用了哪个目录。
- **换掉扩展目录后行为没变**：状态是每次现算的，但 `resolve` 结果缓存在插件进程里；改过扩展目录
  就 `:ZedExt refresh`（或 `<leader>zr`）清一次缓存。
- **csharp 没有诊断**：它默认走 pull，需要 `setup({ diagnostics = { pull = { "csharp" } } })`；
  而且工程里必须有 `.csproj` / `.sln`，单文件 `.cs` 用不了。
- **打开文件没反应**：先 `:ZedExt info` 看当前 filetype、命中的扩展与已 attach 的客户端，
  再 `:checkhealth zedext` 看 CLI、`data_dir`、依赖的 LSP。
- **与 nvim-lspconfig 撞车**：默认只 `warn` 不覆盖；要强制覆盖用 `conflict = "force"`。

## 宿主边界

- 只支持扩展声明 ABI `0.6.0–0.7.0`（0.0.x 与 0.8.0 直接拒绝）；
- 只支持“`PATH` 里已有 LSP”：扩展要求自动下载时返回 `requires_download`；
- 不下载 LSP；不跑 grammar（Zed 归档里是 tree-sitter wasm）；不用 nodejs 包装的扩展；
  不用 context server / slash command；DAP 的 `dap <id>` 只解析启动命令，`dap run` 为一次
  调试起一个适配器进程、结束即退出，不常驻；
- 不读 Zed 自己的设置文件；settings 只回显用户传入的 JSON（`resolve --settings` /
  `enable(id, { settings = … })`）。
