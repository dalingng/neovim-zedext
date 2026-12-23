# neovim-zedext

[中文](README.md) · [English](README.en.md)

A Neovim plugin that uses Neovim as the UI and translates [Zed](https://zed.dev) **language extensions**
into native Neovim LSP configurations. It ships with a CLI, `zedext`, that downloads extensions, verifies
them, unpacks them, and resolves the LSP launch command with a home-grown wasmtime host; apart from
`zedext mcp` (a stdio MCP server for agents, started by hand when needed) it **runs no long-lived service**.

**No language is enabled by default**: any extension in the Zed marketplace can be installed — the
latest version is fetched and its measured sha256 printed; pass `--sha256` if you want to pin it yourself.
Once installed, the status is derived statically from the bundled `extension.toml` (`parsable` /
`language-only` / `broken`). You pick extensions in `:ZedExt` and enable them there; only the ones you
enable take effect (the same gesture as installing extensions in Zed).

> **Status: stage 2 (real wasmtime host, 0.6.0 component world only).**
> Supports extension-declared ABI **0.6.0–0.7.0** (0.7.0 is ~59% of the ecosystem, ~68% combined).
> Other versions return `unsupported_abi` (exit code 3). Status is computed live by `plugin list`
> (`parsable` / `language-only` / `broken`); "what we have measured" is only a record and carries no
> admission promise.

## Quick start (three steps)

**1. Install the plugin with your plugin manager** (using [lazy.nvim](https://github.com/folke/lazy.nvim)
as an example; create `~/.config/nvim/lua/plugins/zedext.lua`):

```lua
return {
  "dalingng/neovim-zedext",
  -- lazy.nvim is lazy by default; this plugin must be active on FileType, so do not delay it past VeryLazy
  config = function()
    require("zedext").setup({})
  end,
}
```

The CLI needs no manual step: on the first start the plugin notices it is missing and asks (next
step). Restart nvim; if `neovim-zedext` shows up in `:Lazy` it is installed (run `:Lazy sync` to sync
manually).

**2. Install the `zedext` CLI** (the plugin does not bundle the binary; it lives on its own):

The easiest route is to let the plugin ask: on the first start it opens a floating window — pick
"A download from Releases" to install into `<plugin dir>/bin/zedext`, or "B build locally with cargo"
when cargo is installed. Run `:ZedExt cli` any time; `setup({ cli = { auto_install = false } })` turns
the window off.

Or install it into `PATH` with one command on Linux / macOS (no Rust needed; installs into
`${ZEDEXT_BIN_DIR:-$HOME/.local/bin}`):

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
```

The plugin looks for `<plugin-dir>/bin/zedext`, then `<plugin-dir>/target/release/zedext`, then `zedext`
on `PATH` (`vim.fn.exepath`). If the binary is in `~/.local/bin` and that directory is on `PATH`, it just
works; to pin a specific binary use `setup({ bin = ... })`, or install the CLI straight into the plugin
directory:

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh \
  | bash -s -- --bin-dir ~/.local/share/nvim/lazy/neovim-zedext/bin
```

For manual release downloads, the platform table and checksum verification, see [Install](#install). To
confirm the plugin can find the binary (printing `nil` means it cannot):

```sh
nvim --headless "+lua print(vim.inspect(require('zedext.config').find_bin()))" +qa
```

**3. Open the picker and install a language extension**:

```
:ZedExt          " or the default <leader>zx keymap
```

This opens a fuzzy-filterable list (telescope.nvim / fzf-lua / snacks.nvim when installed, otherwise the
built-in floating window; type a keyword such as `php` to filter) → `<CR>` to select an extension → choose
"Install / Update" → open it again and choose "Enable". Opening a `.php` file then gives you completion and
diagnostics (install the LSP binary first, see Usage).

## Managing language support (`zedext plugin`)

Language support (extensions, the LSP binaries they need, self-checks) is all managed by
`zedext plugin`, unrelated to MCP and DAP. The plugin always uses `stdpath("data")/zedext`
(`~/.local/share/nvim/zedext` on Linux); when the CLI is not given `--data-dir` it first looks at
`~/.local/share/zedext`, and if no extension is installed there it falls back to the plugin's directory
and prints one line on stderr.

### `zedext plugin list`: installed extensions + versions + local LSPs

```console
$ zedext plugin list --data-dir ~/.local/share/nvim/zedext
id             name             status          installed  needs LSP             local
csharp         C#               parsable        1.3.0      csharp-ls             /home/dng/.local/bin/csharp-ls
php            PHP              parsable        0.5.4      intelephense          /home/dng/.local/bin/intelephense
ruby           Ruby             parsable        0.16.22    ruby-lsp              /home/dng/.local/bin/ruby-lsp
sql            SQL              language-only   1.1.8      -                     -
toml           TOML             parsable        1.1.0      taplo                 /home/dng/.local/bin/taplo
`?` = the command is decided by the extension wasm; this command cannot tell, run `zedext plugin check <id>`
`-` = the extension declares no LSP; `✗` = no binary found under the manifest's server-key name
`needs LSP` and `✗` are static guesses (the manifest has no binary field; the server key is convention):
`✗` does not mean the extension is unusable; the real command comes from the wasm — run `zedext plugin check <id>`
```

- Only extensions **actually installed in this data-dir** are listed (`installed` is the version); an
  empty data-dir prints an empty table.
- `status` is derived statically and takes three values: `parsable` (manifest readable + ABI inside
  0.6.0–0.7.0 + a default, non-opt-in server), `language-only` (syntax only: highlighting, no LSP) and
  `broken` (manifest unreadable, ABI out of range, or every server behind `opt_in_languages`).
- `needs LSP` is the key of the extension's `[language_servers.<name>]` table (a `-` when that key is the
  language name itself — only `check`, which runs a real resolve, can tell the real binary then).
- `local` is resolved exactly like `resolve` / `check`: first `<extension install dir>/<binary name>` (where
  an extension downloads its own binaries), then the basename on `PATH`; a hit prints the absolute path.
  `✗` = the statically guessed binary name is found in neither place (**it does not mean the extension is
  unusable** — only `check` tells the real name); `?` = the command is decided by the extension wasm
  (e.g. the `cmake` key of `neocmake`) and cannot be told statically — run `zedext plugin check <id>`;
  `-` = the extension declares no server (syntax only), so LSP does not apply.
  The lines under the table are that legend (this command downloads nothing).
- `--json` is meant for the plugin and scripts and the field set is fixed (`id` / `name` / `version` /
  `abi` / `archive_sha256` / `status` / `capabilities` / `language_servers` / `needs_lsp_binary` /
  `known_limits` / `host_imports` / `filetypes` / `installed` / `lsp{binary,path,required}`); values
  that cannot be known are `null` / empty arrays, and no key is ever dropped.
- `filetypes` are synthesized from `path_suffixes` in the bundled `languages/*/config.toml`, which is what
  the plugin maps to Neovim filetypes, so installing `sql` or `neocmake` needs no Lua change at all.

> Sample output above is translated for readability; the CLI currently prints Chinese.

### `zedext plugin install <id>`: install an extension and report what the LSP is missing

```console
$ zedext plugin install csharp --data-dir ~/.local/share/nvim/zedext
installed /home/dng/.local/share/nvim/zedext/extensions/csharp/1.3.0
LSP csharp-ls: /home/dng/.local/bin/csharp-ls
```

An LSP that cannot be resolved (neither the extension dir nor `PATH` has it) does not turn into a
failure (the extension really is installed; the exit code stays 0); the missing binary and the re-check
command are printed instead:

```console
$ zedext plugin install php --data-dir /tmp/zedext-readme-68
installed /tmp/zedext-readme-68/extensions/php/0.5.4
LSP intelephense: ✗ not found locally
LSP binary intelephense is missing: put it on `PATH`, or drop it into the extension dir /tmp/zedext-readme-68/extensions/php/0.5.4; once installed re-check with `zedext plugin check php --data-dir /tmp/zedext-readme-68` (see “managing language support” in the README for install methods)
```

No extension is off limits and the latest marketplace version is what gets installed:

- the download endpoint is `https://api.zed.dev/extensions/<id>/download`, and the measured sha256 is
  printed after unpacking;
- to pin a version, write that sha256 down and pass `--sha256 <hex>` next time (a mismatch fails and reports
  expected vs measured);
- **pinning "version + sha256" is gone for good**: the download endpoint always serves the latest version and
  a sha256 only ever describes one exact version, so the repository keeps no version table anymore.

```console
$ zedext plugin install sql --data-dir /tmp/zedext-readme-56
sha256 6a27b9f4a9b6db34612d31aded30594d9ee69745ba470cd6e7fb12562faec393
installed /tmp/zedext-readme-56/extensions/sql/1.1.8
```

You never need to know the version up front: it is read from the extension's own `extension.toml` after
unpacking, and the result lands in `<data_dir>/extensions/<id>/<version>/`.

### `zedext plugin check <id>`: self-check

Equivalent to the old `verify` (the old name is kept until 1.0); the output and JSON shape are unchanged
(whether the LSP exists, whether the extension resolves to a command). Any installed extension can be
checked: the server comes from the installed manifest and the command from one real resolution, and a
syntax-only extension has no external dependency at all, so it passes with `ok` true and `command` null
(plus a `note`):

```console
$ zedext plugin check csharp --data-dir ~/.local/share/nvim/zedext
{"command":"/home/dng/.local/bin/csharp-ls","id":"csharp","ok":true}
```

A relative command an extension declares (e.g. `languages/neocmakelsp`) is resolved against
`<extension install dir>/<command>` first, then by basename on `PATH`; the order is in the
`plugin check` section of `doc/user-guide.md`.

There is no binary field in the manifest, so `check` first guesses one from the "server key = binary
name" convention — as a **hint only**: a missing guess no longer short-circuits, the wasm still runs and
the real command decides (that is exactly the scss extension, whose `scss-lsp` actually launches
`vscode-css-language-server`). To pick which declared server to resolve, pass `--server <id>` (the key
under `[language_servers.<id>]`); an unknown id lists the available names.

### `zedext plugin preflight <id>`: static check (never instantiates the wasm)

```console
$ zedext plugin preflight sql --data-dir /tmp/zedext-readme-56
extension sql 1.1.8 (/tmp/zedext-readme-56/extensions/sql/1.1.8)
language: ok (1 language, 1 filetype; grammar: sql)
lsp: unavailable: no extension.wasm (syntax-only extension, no LSP)
dap: unavailable: no debug_adapters declared
snippets: unavailable: not declared or files missing
```

It only reads files inside the extension and the wasm import table (wasmtime compiles it once and never
runs `init-extension`), so it has no side effects and does not need any LSP on the machine. `--json`
reports four verdicts: `{"language":{"ok","languages","filetypes","grammars","problems"},
"lsp":{"ok","status","reason","servers","abi","needs_download"},"dap":{"ok","adapters"},
"snippets":{"ok","files"}}`.

`lsp.status` has three values and scripts reading the JSON should go by it: `ok` (the static checks say it
works), `unavailable` (they say it cannot work, `reason` says why), and `unknown` (the command is decided by
the wasm and the extension would have to download a binary itself, so a static check cannot tell). The `ok`
field is `true` only when `status` is `ok`; the `false` of `unknown` does **not** mean unavailable, and a
real verdict needs `zedext plugin check <id>`. `needs_download` is an initial static screen, not a verdict:
it only scans the import table, so it overestimates — when the binary is already on `PATH` that download
path is never taken. The full story is in the `preflight` section of `doc/user-guide.md`.

> Sample output is translated for readability; the CLI prints Chinese.

### `zedext plugin catalog`: marketplace catalog + local install state

```console
$ zedext plugin catalog --data-dir ~/.local/share/nvim/zedext
language (365)
html                     HTML                         0.3.2              unknown
toml                     TOML                         1.1.0              supported
java                     Java                         6.8.30     [installed]  unknown

dap (15)
...

snippets (44)
...
```

Data comes from `https://api.zed.dev/extensions?max_schema_version=1` and is cached in
`<data_dir>/catalog.json`; within 24 hours it is not fetched again (`--refresh` forces it, and a network
failure falls back to the stale cache with a hint instead of failing hard). The `--json` contract is
`{"extensions":[{"id","name","version","abi","categories","installed","status","reason"}]}`: `categories`
is a subset of `["language","dap","snippets"]` derived from `provides`, `status` is `parsable`,
`incompatible` (ABI out of range) or `no-wasm` (syntax-only extension without a wasm component), and
`reason` carries whatever can be decided statically, or `null`.

> Sample output is translated for readability; the CLI prints Chinese.

### LSPs extensions need: install them yourself

This repository **does not download LSPs for you** (there is no stable download-source table), and the
key an extension declares is the binary name:

| Extension | Status | LSP you must install |
|---|---|---|
| `toml` | parsable | `taplo` (`cargo install taplo-cli` / npm / distro package) |
| `php` | parsable | `intelephense` (`npm i -g intelephense`) |
| `ruby` | parsable | `ruby-lsp` (`gem install ruby-lsp`) |
| `csharp` | parsable | `csharp-ls` (`dotnet tool install -g csharp-ls`) + .NET SDK; diagnostics need `diagnostics = { pull = { "csharp" } }` |
| `emmylua` | parsable | bring your own `emmylua_ls` (the extension supports auto-downloading the LSP when missing from PATH; v1 does not) |
| `zig` | parsable | bring your own `zls` (same as above) |
| `lua` | broken | bring your own `lua-language-server`; the extension always requests `github.latest-github-release` when resolving the LSP, and the v1 host does not implement that import, so `resolve` always fails with `requires_download` |

The old names `zedext list` / `zedext install` / `zedext verify` are kept until 1.0 and print a one-time
migration hint on stderr; `zedext --help` only shows `plugin`.

## For agents: MCP (`zedext mcp`)

`zedext mcp` starts a stdio MCP server that hands the language server's semantic capabilities
(definition / references / hover / diagnostics / symbols / go-to-implementation / rename /
code actions) to an agent. **The agent does not need Neovim**: it shares the same `zedext` and the
same extension directory as the plugin.

There is only one precondition: install the extension as described above and make
`zedext plugin check <id>` pass (the LSP binary is on `PATH`, the extension resolves to a command); point
`--data-dir` at the directory holding the extension.

### 1. Install `zedext`

```sh
cargo install --path crates/cli    # needs Rust 1.85+; or download a release binary and put it on PATH
zedext mcp --help                   # self-check after installing
```

### 2. Configure your MCP client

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

Nine tools. Position-based tools take `{ file, line, column }` (1-based; `column` is in bytes);
`symbols` / `diagnostics` only need `file`, `rename` adds `new_name`, and `code_action` accepts
`end_line` / `end_column` to widen the range (by default it stops at the end of the current line):

| Tool | LSP request it makes |
|---|---|
| `definition` | `textDocument/definition` |
| `references` | `textDocument/references` (including the declaration itself) |
| `hover` | `textDocument/hover` |
| `diagnostics` | `textDocument/diagnostic` (active pull; for push-style servers it reads the delivered cache) |
| `symbols` | `textDocument/documentSymbol` |
| `type_definition` | `textDocument/typeDefinition` |
| `implementation` | `textDocument/implementation` |
| `rename` | `textDocument/rename` (returns cross-file edits only, never writes to disk) |
| `code_action` | `textDocument/codeAction` (edits / needsCommand / disabled; never executes) |

**Write operations never touch disk**: `rename` / `code_action` return edits and command markers
only; applying them is the caller's job, and the server always answers `workspace/applyEdit` with
`applied: false`.

**Framing**: MCP's stdio transport is **one JSON per line** (JSON-lines), not LSP's `Content-Length`
headers. Writes are JSON-lines only; reads accept both (see "MCP measured locally").

Language servers are started lazily and reused per (client, project root): ten files in the same project
share one process. The project root is found upwards from the file by `*.csproj` / `composer.json` /
`Cargo.toml` / `package.json` / `go.mod` / `pyproject.toml` / `Gemfile` / `.git`. On stdin EOF all child
processes are stopped before exiting.

**Debugging footnote**: `--lsp` skips extension resolution and hands the command straight to this MCP
process (`zedext mcp --lsp "csharp-ls"`). It affects only this one process and **is not an installation
method**; to install extensions and LSPs, use `zedext plugin` as above.

## Which languages are covered, and which are not

Zed splits language support into two categories, and this split defines the plugin's boundaries:

- **Built into Zed** (Zed invokes the LSP itself from Rust code in `crates/languages/src/`, **not through
  extensions**): Bash, C, C++, CSS, Diff, Env, Go, JavaScript, JSON, Markdown, Python, Rust, Tailwind CSS,
  TypeScript, YAML. Source: the entries marked with `*` in
  [zed.dev/docs/languages](https://zed.dev/docs/languages.md).
- **Language support shipped as marketplace extensions** (what this plugin can translate): PHP, Java,
  Kotlin, Zig, Lua, Swift, C#, Dart, Elixir, Haskell, Ruby, Scala, Nix, Terraform, Dockerfile, TOML, etc.

Therefore:

- **Mainstream languages do not go through extensions.** Rust/Go/Python/TS have no language-server extension
  in the marketplace at all (`api.zed.dev/extensions/rust` returns an empty array), so this plugin cannot
  make them appear. Go / Rust / TS use the plugin's built-in "native presets" (on by default after
  `setup()`, see "Native presets"); C/C++, Bash, and Python are in that table too (`clangd` /
  `bash-language-server` / `basedpyright`, or `pyright`).
- This plugin covers **long-tail language extensions** — languages where the community wraps an LSP into a
  Zed extension via `zed_extension_api`. `toml` works precisely because TOML is not on the native list.

## What else Zed extensions can ship

Categories a Zed extension manifest can declare (`zed/crates/extension/src/extension_manifest.rs`):

| Category | Purpose | This plugin |
|---|---|---|
| `language_servers` | LSP command, initialization arguments, settings | **supported** — the only thing this plugin does |
| `languages` + `grammars` | Language definitions and tree-sitter grammars (highlighting) | not done (Neovim needs compiled parsers; see nvim-treesitter above) |
| `themes` / `icon_themes` | Editor colors / file icons | colors **done** (Zed theme JSON → highlight, see "Colors"); icons not done |
| `snippets` | Code snippets | not done (could map to `vim.snippet` / LuaSnip; not yet) |
| `debug_adapters` / `debug_locators` | Debug adapters (DAP) | **done**: `zedext dap <id>` resolves the launch command, `zedext dap run` runs one session (breakpoints/stepping/evaluate); an interactive frontend (nvim-dap) is not wired |
| `context_servers` | MCP context servers | not done (Zed assistant protocol; no counterpart) |
| `slash_commands` | Assistant slash commands | not done (no Neovim counterpart) |
| `language_model_providers` | AI model providers | not done (no counterpart) |

So "a Zed plugin works" means, in this plugin, "the LSPs inside Zed language extensions work"; the other
categories either have no Neovim counterpart or need a separate adapter layer, which this version does not
do.

## Composition

| Part | Role |
|---|---|
| Lua plugin | `:ZedExt` installed-extension list, install/enable/disable, writes `vim.lsp.config` / `vim.lsp.enable` |
| `zedext` CLI | `list` / `install` / `resolve` / `verify`; each call is start-stop |
| `crates/host` | wasmtime component host: instantiates extension wasm, implements all imports of the 0.6.0 world, resolves the LSP command |

## Install

Two things: the Lua plugin (**whole-repo install**: managers clone the full repository, whose tracked
files weigh 1.1 MB, with no lua-only branch or sub-repository) + the `zedext` CLI (not in the package,
installed separately). On the first start, when the plugin finds no CLI it opens a floating window
asking how to install it.

### ① Plugin (whole-repo install via a manager)

```lua
-- lazy.nvim
{ "dalingng/neovim-zedext", config = function() require("zedext").setup() end }
```

```lua
-- vim.pack (0.12+)
vim.pack.add({ "https://github.com/dalingng/neovim-zedext" })
require("zedext").setup()
```

```vim
" vim-plug
Plug 'dalingng/neovim-zedext'
lua require("zedext").setup()
```

After installing the CLI, `install.sh` prints five paste-ready snippets (lazy.nvim / vim.pack /
vim-plug / dein.vim / mini.deps); for vim-plug, when init.vim already has `plug#begin()/end()`, copy
only the `Plug` line and the final `lua` line. The plugin only depends on Neovim ≥ 0.11's
`vim.lsp.config`;
`plugin/zedext.lua` only registers `:ZedExt` — keymaps, automatic per-filetype enabling, completion,
the `native` presets and Zed colors all need `setup()` — so call `setup({})` once before the first
`FileType`, i.e. do not lazy-load past `VeryLazy`; without `setup()`, `:checkhealth zedext` warns.

mini.deps / dein.vim and a local clone directory (`rtp` / `pack/` / lazy `dir`, pick one) are covered
in the [user guide · install](doc/user-guide.en.md#install).

### ② CLI (four options)

- **Bootstrap** (on by default): the first Neovim start with no CLI opens a floating window — A
  download from Releases (runs `install.sh` into `<plugin dir>/bin/zedext`), B build locally with
  cargo (only when cargo is installed; artifact in `target/release/zedext`), C skip for now; a failed
  route first offers the other. Run `:ZedExt cli` any time;
  `setup({ cli = { auto_install = false } })` turns it off.
- **install.sh** (shortest path, installs into `PATH`):

  ```sh
  curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
  ```

- **Build from source** (Rust 1.85+; the `target/release/zedext` artifact is picked up by the second
  lookup slot, no `PATH` needed):

  ```sh
  cargo build --release -p zedext-cli
  ```

- **Manual release archive** into `<plugin dir>/bin/`; platform table and checksums in the
  [user guide · install](doc/user-guide.en.md#install).

The UI is bilingual and follows the system language (notifications / keymap descriptions / float text /
`:checkhealth`); `:ZedExt lang en` switches at any time. Translations are a standard gettext catalog
(`locale/en/LC_MESSAGES/zedext.po`, with the `.mo` generated by a plain-Lua script); see
[User guide · Language](doc/user-guide.en.md#language-chinese--english).

No network: set `ZEDEXT_BASE_URL=<mirror>` to override the download base (read by `install.sh` and by
the bootstrap window), or build from source. Linux x86_64 / arm64 and macOS Intel / Apple Silicon are
supported; **Windows is not supported natively** (install inside WSL as Linux).

After that `setup({})` two things are on out of the box: the native presets installed here (`gopls` /
`rust-analyzer` / `ts_ls` …) are wired up, and colors use only Zed's syntax colors, **keeping your
terminal's background and foreground**. To change that:

```lua
require("zedext").setup({})                          -- default: native presets + Zed syntax colors
require("zedext").setup({ native = false })          -- no native presets
require("zedext").setup({ colors = false })          -- leave colors completely alone
require("zedext").setup({ colors = true })           -- the whole Zed theme (background included)
require("zedext").setup({ colors = "LazyVim Moon" }) -- one specific Zed theme
```

The plugin probes for the CLI in this order (details in the
[user guide · install](doc/user-guide.en.md#install)):

| Order | Location |
|---|---|
| 0 | `setup({ bin = "/path/to/zedext" })` (explicit, wins over everything) |
| 1 | `<plugin-dir>/bin/zedext` (where bootstrap / `install.sh --bin-dir ./bin` puts it) |
| 2 | `<plugin-dir>/target/release/zedext` (build-from-source artifact) |
| 3 | `zedext` on `PATH` (where the script installs by default, `~/.local/bin`) |


## Usage

### Install a language extension (full flow)

```
1) :ZedExt (or <leader>zx)      → install window: <Tab> or 1/2/3 switches category, type to filter live
2) pick one that is not installed, <CR> → install it: download wasm, verify sha256, unpack (the row turns ✓, window stays)
3) <CR> on that installed row   → action menu: enable / disable / update (enable = resolve the LSP command and enable)
4) open a matching file         → the client attaches; completion/diagnostics come from the extension-declared LSP
```

Some extensions depend on an LSP you have to install yourself (a non-`-` value in the `needs LSP`
column of `plugin list` means exactly that); the full extension → LSP table is in "Managing language
support (`zedext plugin`)".

When the LSP command does not resolve, `enable` reports `lsp_missing` (exit code 6) and names the
missing command (a relative command is looked up in the extension install dir first, then on `PATH`).
Once installed, run `:ZedExt refresh` to clear the resolve cache, or restart nvim.

### Commands and API

- `:ZedExt` (`:ZedExt install` is the same) — install window: category tabs / type-to-filter / three-state
  installed filter (`<C-e>`); `<CR>` installs an uninstalled extension, and opens the action menu (enable /
  disable / update) on an installed one. Keys: see "Keys inside the install window" in the user guide.
- `:ZedExt colors [theme]` — apply a Zed theme to Neovim: with no argument it opens a theme floating
  window (selecting applies immediately); with a name it applies that theme; see "Colors".
- `:ZedExt refresh` — clear the resolved-result cache (use after installing an LSP or updating extensions).
- `:ZedExt info` — language status of the current buffer (who owns this file), one line:
  `ft=go · extension: - · LSP: gopls · native preset: gopls enabled`. Run it first when "opening a file
  does nothing"; for reference/call lists press `grr` (floating window, see "Keymaps").
- `:checkhealth zedext` — whether the CLI is executable, the data_dir, the enabled list, whether the
  required LSPs are on PATH; run this first when troubleshooting.
- Lua API: `require("zedext").install(id)`, `.enable(id, { settings = ... })`, `.disable(id)`,
  `.list_extensions()`, `.resolve(id, worktree)`, `.refresh()`, `.explain_error(err, ext)`.
- `enable(id)` attaches to matching buffers that are **already open** immediately: whether enabled at
  startup or by hand after nvim starts, you do not need to `:e` the file again.
- `root_dir` follows the buffer: from the file's directory upwards it looks for `.git` / `Cargo.toml` /
  `composer.json` / `Gemfile` / `package.json`; when nothing is found it falls back to the file's directory
  and finally to cwd. `enable` uses the same root-finding function (on the current buffer). Files opened
  from other directories are not marked as excluded by the LSP.

### Auto-enable by filetype

After installing an extension and enabling it in `:ZedExt`, you do not have to turn it on per buffer:
`setup()` installs a `FileType` autocmd, and only **when a file is opened** does it resolve the
`filetypes` declared by installed extensions whose status is `parsable` and enable the matching language;
startup no longer spawns everything.

- Each extension is resolved **at most once per session** (success or failure is recorded, so opening
  another file does not spawn again); failures are reported once, and `:ZedExt refresh` (or `<leader>zr`)
  retries after you install the LSP.
- Filetypes no extension claims (`text` / `markdown` etc.) **spawn no subprocess at all**; extensions with
  status `language-only` / `broken` are never auto-enabled.
- A filetype already claimed by a `native` preset (preset `enabled`, or you configured a same-named
  client yourself) never runs the extension path: one client per filetype, no misleading
  "needs an automatic LSP download" message.
- Turn it off entirely: `setup({ auto_enable = false })`; manual enable/disable in `:ZedExt` is unaffected.

### Native presets (Go / Rust / TS — languages without extensions)

The path above only translates **Zed extensions**. Go / Rust / TypeScript are built into Zed, have no
marketplace extension — so the plugin offers a second path **that is not a Zed extension**: a built-in
filetype → common LSP table; every configured preset is registered and enabled, and missing
dependencies / startup failures are not intercepted — they are handled by Neovim / the language server.

On by **default**: `setup({})` registers and enables every preset. To turn them off, pick a subset, or
override a command:

```lua
require("zedext").setup({
  -- native = true,                        -- the default: all presets
  -- native = false,                       -- turn them all off
  -- native = { go = true, rust = false },          -- pick by language / client name
  -- native = { gopls = { cmd = { "/opt/gopls" } } }, -- also override fields such as the command
})
```

| Preset (client name) | Command | filetypes | root markers |
|---|---|---|---|
| `gopls` | `gopls` | go / gomod / gowork / gotmpl | `go.work`, `go.mod`, `.git` |
| `rust_analyzer` | `rust-analyzer` | rust | `Cargo.toml`, `.git` |
| `ts_ls` | `typescript-language-server --stdio` | js / jsx / ts / tsx | `tsconfig.json`, `jsconfig.json`, `package.json`, `.git` |
| `vue_ls` | `vue-language-server --stdio` | vue | `package.json`, `.git` |
| `yaml_ls` | `yaml-language-server --stdio` | yaml | `.git` |
| `jsonls` | `vscode-json-language-server --stdio` | json / jsonc | `.git` |
| `cssls` | `vscode-css-language-server --stdio` | css / less | `.git` |
| `some_sass` | `some-sass-language-server --stdio` | scss / sass | `.git` |
| `clangd` | `clangd` | c / cpp | `compile_commands.json`, `compile_flags.txt`, `CMakeLists.txt`, `.clangd`, `.git` |
| `bashls` | `bash-language-server start` | sh | `.git` |
| `basedpyright` | `basedpyright-langserver --stdio` (first installed wins; the former when neither is) | python | `pyproject.toml`, `setup.py`, `setup.cfg`, `requirements.txt`, `pyrightconfig.json`, `.git` |
| `tailwindcss` | `tailwindcss-language-server --stdio` | astro / css / eruby / heex / html / js / jsx / php / svelte / ts / tsx / vue | `tailwind.config.{js,cjs,mjs,ts}`, `package.json`, `.git` |

- Installing the three servers: `clangd` comes from your distribution's package manager
  (`apt install clangd` / `brew install llvm`); `bash-language-server` and `basedpyright` come from npm:
  `npm i -g bash-language-server`, `npm i -g basedpyright` (the Neovim-common `pyright` works too,
  `npm i -g pyright`; basedpyright wins when both are installed).
- With `native` on, every preset gets `vim.lsp.config` + `vim.lsp.enable` (including missing binaries):
  the plugin neither pre-checks executables nor intercepts startup errors; a missing command /
  dependency / failed initialization is handled by Neovim / the language server itself (Neovim logs a
  missing executable to the LSP log).
- `tailwindcss` only attaches when the project **actually uses** it: a root
  `tailwind.config.{js,cjs,mjs,ts}`, or `tailwindcss` in the root `package.json`'s `dependencies` /
  `devDependencies`. Projects without that signal (plain TS / JS / Vue projects included) never start
  it (otherwise `gd` picks up the unrelated tailwindcss client and reports no definition support).
- `scss` / `sass` (indented syntax) goes to `some_sass`: Zed's scss extension declares two
  servers, and the default one (`scss-lsp`) actually wraps `vscode-css-language-server`; the second
  (`some-sass-lsp`) is the real some-sass server. Install it with
  `npm i -g some-sass-language-server`; `.css` / `.less` stay on `cssls`.
  The preset ships `settings = { somesass = {} }`: the server asks for that configuration during
  initialization, and when Neovim answers null for an unconfigured section it skips the workspace
  scan, leaving cross-file jumps (`gd` / `grr`) to variables and mixins via `@use` / `@forward`
  empty. To override the command:
  `setup({ native = { scss = { cmd = { "/opt/some-sass-language-server", "--stdio" } } } })`
  (keyed by filetype, which lands on the `some_sass` preset).
- `vue_ls` / `ts_ls` missing `typescript` (tsdk) is no longer intercepted up front: when no tsdk is
  resolved the plugin injects neither tsdk nor `fallbackPath` and still enables the preset, leaving
  the error to the language server itself (e.g. TypeScript 7's
  `Could not find a valid TypeScript installation...`); the `native=` line of `:checkhealth zedext`
  and `:ZedExt info` remain the full list (enabled / your own config).
- `vue_ls` also needs typescript installed here: the server reads
  `initializationOptions.typescript.tsdk` **unconditionally** during `initialize`. The plugin searches
  upward from the current buffer / cwd for `node_modules/typescript`, then upward from the
  `vue-language-server` directory; when found the tsdk is injected, and when neither has it the
  preset is still enabled with nothing injected so the server reports the initialization error
  itself. An explicit `tsdk` you pass wins.
- `ts_ls` also needs typescript in the project or next to the server:
  `typescript-language-server` throws `Could not find a valid TypeScript installation...` during
  `initialize` when it cannot find one. The plugin resolves tsdk in the same order, writes it into
  `initializationOptions.tsserver.fallbackPath` (a workspace TypeScript still wins), and when none
  is found injects nothing while still enabling the preset, so the server reports the error itself
  (the plugin neither intercepts it nor supplies an install hint). Explicit
  `init_options.tsserver.path` or `fallbackPath` you pass wins.
- `vue_ls` also gets `init_options.vue.hybridMode = false`: with its default `true` the server hands
  `<script>` TypeScript features to a client-side tsserver (in VS Code, `@vue/typescript-plugin`);
  Neovim has no such mechanism, so hover / `gd` / `grr` silently come back empty. To switch it back,
  write `native = { vue_ls = { init_options = { vue = { hybridMode = true } } } }` yourself.
- `tailwindcss` is the Tailwind support Zed ships **built in** (a built-in adapter, not an
  extension): the plugin does not install the LSP for you (install it with
  `npm i -g @tailwindcss/language-server`); without it the preset is still registered and enabled, and
  Neovim handles the failure. It only attaches to a buffer when the project actually uses tailwind
  (signal above). It is an **add-on** server — it runs alongside that
  language's own LSP (`.vue` gets `vue_ls` and this one at once), so it never takes over a filetype:
  `.php` still goes through the `zedext-php` extension and `:ZedExt info` still attributes the buffer
  to the main preset.
- If you already configured a client with the same name in `vim.lsp.config` (your own `gopls`, say), it is
  **not overridden**; the two do not fight.
- `root_dir` uses a function: project markers → file directory → cwd, so even a single file (no `go.mod`)
  works.
- The two paths do not interfere: `.toml` is still owned by `zedext-toml`, `.go` by native presets.

### Git gutter (on by default)

- `+` / `~` / `_` appear in the sign column for lines added / changed / deleted relative to `HEAD`;
  only **tracked files** are marked — untracked files are left alone.
- Markers refresh on open, save, insert-leave and text changes (throttled to one update per 300 ms
  while typing); **unsaved edits count too**. Files over 1 MB are skipped and keep their previous
  markers.
- `setup({ git = { gutter = false } })` turns off the signs only; `git = { debounce = 100 }` delays
  refreshes by 100 ms (default 0); `git = false` or `git.enabled = false` disables everything — no
  autocmds, no signs.
- The `git=` line in `:checkhealth zedext` says whether git runs and whether the current directory
  is a repository; outside a repo or without git it degrades silently (no signs, no errors, no
  notifications).

### Completion (on by default)

Previously LSP candidates stopped at the "data layer": `vim.lsp.completion.enable` was never called and
0.12's `'autocomplete'` is off by default, so typing popped nothing. `setup()` now wires it up:

- **0.12**: turns on `'autocomplete'` (built-in completion), appends the missing
  `menu`/`menuone`/`noselect`/`popup` to `'completeopt'`, and adds `o` to `'complete'` so every character
  asks the omnifunc — **typing a regular letter pops the menu**, with the candidate window floating at the
  cursor; no need to type `.` first.
- **0.11**: has no `'autocomplete'` (setting it raises `E539`/`Unknown option`), so the menu only pops on
  server `triggerCharacters` (gopls uses `.`); on 0.11 it is still "type a dot to pop".
- The three trigger options (`'autocomplete'` / `'complete'` / `'completeopt'`) are set **only on
  buffers with an attached LSP** (they are global-local / buffer-local) and the global values are left
  alone: with a global `'autocomplete'`, typing in the `:ZedExt` install window popped candidates taken
  from the buffer text. `disable()` clears those buffer-local values again.
- The install window and the built-in picker (both accept typing) switch completion off themselves
  (`'complete'` and `'completeopt'` empty, `'autocomplete'` off), so no future global trigger leaks in.
- Both versions call `vim.lsp.completion.enable(true, client.id, bufnr, { autotrigger = true })` on
  `LspAttach`: only `<C-y>` confirms expands snippets and runs `textEdit` / `command`.
- It only **appends missing entries** and never overrides your values; `omnifunc` / `completefunc` are
  untouched (0.12 sets them to `v:lua.vim.lsp.omnifunc` on attach by itself).

Usage: type to get candidates → `<C-n>` / `<C-p>` to move → `<C-y>` to confirm (`<CR>` does not work;
built-in completion only accepts `<C-y>`); `<C-e>` closes the menu and you keep typing.

- Turn it off: `setup({ completion = false })`, which touches neither the three options nor the autocmd.
- With **nvim-cmp** or **blink.cmp** installed the plugin steps aside: if `vim.fn.exists(":CmpStatus") == 2`
  or `require("blink.cmp")` succeeds, it skips taking over and reports it once (INFO, not repeated by
  later `setup()` calls); for plugins lazy-loaded on `InsertEnter` it decides again on the first insert
  mode entry, and restores whatever it touched.

### Snippets (shipped by extensions, on by default)

With an extension that ships snippets installed (say `vue-snippets`), `setup()` reads its VSCode-style
snippet files and wires them up:

- In insert mode `<Tab>` expands only when the word right before the cursor is **exactly** a `prefix`
  (the typed word is removed first); otherwise `<Tab>` is returned untouched, so indentation and the
  completion menu behave as before (it never steals a key while the popup is open).
- The `<Tab>` mapping is created only in buffers that actually have usable snippets; snippets are
  cached per filetype, so no CLI call happens on the key path.
- `:ZedExt snippets` lists the current buffer's snippets (`prefix  name — description`) and expands
  the one you pick.
- File names are Zed language names (`vue.js.json` / `typescript.json`), not filetypes: built-in
  aliases cover `vue.js → vue`, `typescript → typescript/typescriptreact`,
  `javascript → javascript/javascriptreact`, `shell script → sh`, `c++ → cpp`, `c# → cs`; anything
  else matches by identical name.
- Turn it off / change the key: `setup({ snippets = false })` /
  `setup({ snippets = { keys = { expand = "<C-j>" } } })`.

### Inline blame and the changed-files list (on by default)

Display only — there is no stage / commit / checkout entry point:

- Wherever the cursor sits, the end of that line shows `author · 3 days ago` (relative time, the
  same as Zed's `inline_blame.date_style = "relative"`). It renders once **300 ms** after the cursor
  stops moving — Zed's `inline_blame.delay_ms` defaults to 0, but we deliberately debounce so a
  cursor move never forks a `git blame` each time.
- Turn it off: `setup({ git = { inline_blame = false } })`; `setup({ git = false })` also turns off
  the change markers.
- `:ZedExt git status` lists changed files through the same picker backends (telescope / fzf-lua /
  snacks / built-in float), one entry per file: `M  path` (modified), `A` (added), `D` (deleted),
  `R` (renamed), `U` (conflict), `?` (untracked); staged entries are marked `(staged)`. `<CR>` opens
  the file, and on the built-in float `<C-v>` / `<C-x>` open it in a vertical / horizontal split.
- `require("zedext").git_branch()`: the current branch name, the 7-character short sha on a detached
  HEAD, and `nil` outside a repository. lualine example:

```lua
require("lualine").setup({
  sections = { lualine_b = { function() return require("zedext").git_branch() or "" end } },
})
```

### Looking at git changes: `]c`/`[c`, expanded old lines, `:ZedExt git diff`

This section only **reads** — nothing is staged or committed:

- `]c` / `[c`: jump to the next / previous change. The mappings are **bound only in buffers that live
  in a git repository**; files outside one get nothing. When the cursor already sits inside a change,
  `]c` goes to the next one instead of back to its start; at the last change it stays put, no wrap-around.
- `<leader>zp`: expand / collapse the **old lines** of the change under the cursor — the `HEAD` side is
  shown as **virtual lines** prefixed `- ` with the `DiffDelete` colour above the changed block, without
  touching real buffer lines or `modifiable`. A pure addition has no old lines and the key does nothing;
  after the buffer changes the expansion is kept by matching the change start line. A pure deletion has no new-side line, so `]c` / `[c` and `<leader>zp` both use the line the
  marker sits on, and the old lines go right below it (after the end when it is the last line).
- `<leader>zg` (or `:ZedExt git diff [path]`): open a read-only `diff` buffer holding the current file
  (or the given path) against `HEAD`, line for line what a real `git diff -- <path>` prints; `nofile`
  with `modifiable=false`.

Overrides follow the same rules as every other default keymap:

```lua
setup({
  keymaps = {
    hunks = { next_hunk = "]c", prev_hunk = "[c" }, -- false disables the pair, or name other keys
    ["<leader>zp"] = false,                        -- a single false leaves it unbound
  },
})
```

The data layer and the gutter signs live in the "Git gutter" section; both actions only have content
inside a repository and for tracked files.

### Pull diagnostics (off by default)

Some LSPs only do **pull diagnostics**: the server declares `textDocument/diagnostic` via dynamic
registration, and once the client advertises that capability the server stops pushing (`csharp-ls` is such
a case). The Neovim client advertises the capability but does not accept the server's dynamic
registration: `client.server_capabilities.diagnosticProvider` is `nil`, `supports_method("textDocument/
diagnostic")` is `false` — so neither push nor pull works, and you get zero diagnostics.

The plugin adds a channel: for extensions listed in the config, after attach it actively sends
`textDocument/diagnostic` via `client:request` (the low-level API skips capability checks) and hands the
report to Neovim's own `vim.lsp.diagnostic.on_diagnostic`. There are three triggers: after a `$/progress`
`end`, after `BufWritePost` / `TextChanged` (500 ms debounce), and once right after attach (on a cold
start that returns an empty report it retries with a bounded 2 s interval, at most 6 times — no infinite
polling). `previousResultId` is included so the server can answer `kind = "unchanged"` and save traffic.

The default list is empty — push-style servers (taplo / intelephense / ruby-lsp) are not pulled twice. To
enable it for csharp:

```lua
require("zedext").setup({
  diagnostics = { pull = { "csharp" } },
})
```

Once enabled, csharp's syntax/semantic diagnostics (produced by the real csharp-ls) show up in
`vim.diagnostic` normally. On a cold start the server needs a few seconds to load the project and the
plugin retries by itself; measured cold start takes **4.3–11.4 s** to get 4 diagnostics, versus 20 s with
zero diagnostics when pull is off (see `tests/lua/e2e-csharp-pull.lua`). csharp's status is computed
automatically: 1.3.0 installed with an ABI inside the window means `parsable`, nobody marks it by hand.

### Colors (Zed themes, syntax colors only by default)

A Zed theme is JSON (`themes[].style.syntax` has 39 tokens plus UI colors such as `editor.foreground` /
`editor.background`); the plugin reads it directly and maps it to Neovim highlight groups: classic syntax
groups (`Comment`/`Keyword`/`Type`…), treesitter captures (`@keyword`/`@function`/`@type`…), LSP semantic
highlights (`@lsp.type.*`) and base UI (`Normal`/`LineNr`/`Pmenu`/`Diagnostic*`…). The alpha channel of
`#rrggbbaa` is truncated (Neovim highlights do not accept alpha), and `font_style = italic` /
`font_weight >= 700` become `italic` / `bold`.

The default is `"syntax"`: only syntax / semantic colors are written and **the fg and bg of
`Normal`/`NormalNC`/`NormalFloat` are never touched**, so the terminal's background, foreground and
transparency survive — this is the "follow your terminal colors" level.

```lua
require("zedext").setup({
  -- colors = "syntax",         -- default: syntax colors only, terminal colors kept
  -- colors = false,            -- leave your current colors alone
  -- colors = true,             -- the whole Zed theme (background and Normal included)
  -- colors = "LazyVim Moon",   -- one specific Zed theme, whole theme too
  -- colors = { theme = "syntax", zed_data = "/mnt/data/zed" }, -- table form: override the Zed data/config dirs
})
```

- Light or dark: `theme.mode` in `settings.json` wins when it says `"light"` / `"dark"`; `"system"` (or
  no `mode`) uses `$COLORFGBG` (terminals set it to `foreground;background`) as an approximation, then
  `vim.o.background`, then dark. `:set background=light` triggers a re-apply, no restart needed.
- Where themes come from: `<zed-data>/extensions/installed/*/themes/*.json` (installed Zed theme
  extensions; `~/.local/share/zed` by default) and `~/.config/zed/themes/*.json` (themes you placed
  yourself); multiple themes in one file are all expanded. When no theme can be read (no Zed, no theme
  in `settings.json`) it quietly keeps the current colors and emits at most one info. Discovery results
  are cached in `stdpath('cache')/zedext/themes-index.json`, invalidated per file by mtime/size, so
  later startups do not parse theme files; deleting it forces a rescan. Theme bodies are not cached.
- `:ZedExt colors` with no argument → floating window listing all themes (name + dark/light); selecting
  applies immediately (whole theme). `:ZedExt colors LazyVim Moon` applies directly. In whole-theme mode
  `vim.g.colors_name` is the lowercased hyphenated theme name (`lazyvim-moon`), and a `ColorScheme` event
  is broadcast (lualine and similar recolor automatically); the `"syntax"` level sets neither.
- Colors only: it does not take over treesitter. Neovim 0.12 disables treesitter highlighting by default;
  enable it in your own config (`vim.treesitter.start()` or nvim-treesitter's `highlight.enable`).

### FAQ

**`:ZedExt` says "cannot find the zedext CLI"** — the binary is not in the plugin's `bin/` and the path is
wrong: run `nvim --headless "+lua print(vim.inspect(require('zedext.config').find_bin()))" +qa` to see what
it looks for, then set it with `setup({ bin = ... })`.

**Installing an extension reports `download failed`** — network flakiness (TLS early disconnect) is now
retried 3 times with the reason for each attempt printed; `sha256 mismatch` means a truncated download or a
rewriting proxy: delete that extension's directory under data_dir and install again.

**Installed but completion/diagnostics never arrive** — check in order: `:checkhealth zedext` (is the LSP on
PATH) → `:LspInfo` (did the client attach, is `root_dir` right) → `:ZedExt refresh` and reopen the file.

**An extension reports `requires_download` (exit code 5)** — this extension asks the host to download the
LSP for it, which this version does not do (`java` / `kotlin` / `lua` are such cases). Installing the LSP on
PATH yourself does not help: the extension's LSP lookup code path itself contains a GitHub download call, so
`resolve` fails outright.

**Why are mainstream languages (Rust/Go/Python/TS…) missing** — those are built into Zed and do not go
through extensions; use nvim-lspconfig. See "Which languages are covered, and which are not" above.

## Keymaps

### Plugin keymaps

`setup()` creates three default keymaps (all with `desc`, queryable via `maparg`):

| Keymap | Action |
|---|---|
| `<leader>zx` | Install window: categories / type-to-filter / installed filter (`:ZedExt`) |
| `<leader>zr` | Clear the resolve cache (`:ZedExt refresh`) |
| `<leader>zh` | `:checkhealth zedext` |

### LSP keymaps

Any LSP attached to a buffer gets the keys below (native presets count too). **The top half ships with
Neovim 0.11+**, **the bottom half is added by this plugin** (buffer-local, effective only in that buffer,
never overriding a mapping of the same name you set yourself):

| Keymap | Action | Source |
|---|---|---|
| `[d` / `]d` | previous / next diagnostic | built into Neovim |
| `grn` | rename | built into Neovim |
| `gri` | go to implementations | built into Neovim |
| `grt` | go to type definition | built into Neovim |
| `gO` | document symbols | built into Neovim |
| `grx` | run codelens | built into Neovim |
| `grr` | find references — **the plugin replaces it with a floating list** (the built-in one fills quickfix) | plugin (overrides the built-in default) |
| `gra` | code action — **the plugin replaces it with a bilingual floating window** (action names in Chinese and English) | plugin (overrides the built-in default) |
| `gd` | go to definition — **multiple results become a floating list** (the built-in one fills quickfix) | plugin |
| `gD` | go to declaration — **multiple results become a floating list** | plugin |
| `K` | hover documentation | plugin |
| `gl` | diagnostic floating window | plugin |
| `<C-s>` | signature help | plugin |

The `grr` floating window uses the same component as `:ZedExt`: the title reads "references to <symbol
under cursor> (count)", each entry is `relative-path:line: code`, the definition comes first, `↑/↓` (or
`<C-n>/<C-p>`) moves, `<CR>` jumps and closes, `<Esc>` / `<C-c>` / `q` closes. Without an LSP, or when the
symbol has no references, it shows a single message instead of an empty window. `grr` is a built-in Neovim
default mapping and the plugin **overrides it**; if `grr` is something you set yourself with
`vim.keymap.set`, the plugin skips it and keeps yours. `gr` alone is a prefix (it responds only after
`timeoutlen`) and the plugin does not bind it; see `keymaps.lsp.references` below to rebind.

Pressing `gr` alone does nothing (it is only a prefix and does nothing incomplete after `timeoutlen`), `grn`
is rename and `grr` is references — these three are the easiest to mix up.

`gd` / `gD` are taken over by the plugin as well: a single result jumps straight there (`<C-o>` brings you
back, no window opens), while multiple results **open the floating list** instead of the quickfix window
Neovim's built-in opens at the bottom of the screen. The lists of `gd` / `gD` / `grr` all have a preview:
moving through the entries shows ten lines around the target line on the right (terminals with at least 100
columns) or below the list, with the current line highlighted; on a very small terminal it degrades to a
plain list without an error. In the list `<CR>` jumps, `<C-v>` opens a vertical split, `<C-x>` a horizontal
split, and `<Esc>` / `q` closes it.

`gra` now opens a plugin floating window titled "Code action", each entry being `Chinese annotation
(server's English name)`, e.g. `Organize Imports` / `Add test for target`. The Chinese annotations only cover
common actions (the dictionary lives in `lua/zedext/code_action.lua`); uncovered actions show the raw
English title — the server returns whatever it returns and the client cannot translate dynamic titles.
**Executing** an action still goes entirely through Neovim's original logic (apply / resolve / disabled
hints are unchanged); the plugin only swaps the selection UI. `gra` is also a built-in default mapping and
the override/keep rules are the same as `grr`; rebind with `keymaps.lsp.code_action`.

The floating windows opened by `K` (documentation) and `gl` (diagnostics) are focusable, but Neovim does not
give them focus when creating them (you stay in the original buffer), nor does it add `<Esc>`: the plugin
adds buffer-local `<Esc>` / `q` / `<C-c>` to the buffer you were in when the window appears — close it if
present, otherwise pass through; the window's own buffer gets a copy too, so you can close it from inside.
The cursor does not move after closing, and those keys are removed right away. Existing same-name mappings
are not overridden, terminal floating windows are not taken over, and this group shares the LSP keymap
switch (`keymaps.lsp = false` turns them off together).

On Neovim 0.12, `K` is mapped to `vim.lsp.buf.hover()` by Neovim itself on attach; the plugin skips it under
"do not override existing mappings" and says nothing about it (a DEBUG-level notice would still be
printed, so there is none), so the `desc` shown by `:verbose map K` may not come from this plugin.

`keymaps = false` turns off `:ZedExt`'s three keymaps as well; to disable only the plugin-added group use
`setup({ keymaps = { lsp = false } })`. To touch only the references or code-action mappings:

```lua
require("zedext").setup({
  keymaps = {
    lsp = {
      references = false, -- do not bind (keep Neovim's built-in quickfix grr)
      -- references = "gr", -- rebind; ⚠️ gr is a prefix, it fires only after timeoutlen
      code_action = false, -- do not bind (gra returns to Neovim's built-in English UI)
      -- code_action = "ga", -- rebind
    },
  },
})
```

Turn everything off: `require("zedext").setup({ keymaps = false })`; disable or change a single one:

```lua
require("zedext").setup({
  keymaps = {
    ["<leader>zx"] = { rhs = "<cmd>ZedExt<cr>", desc = "zedext: extension list" },
    ["<leader>zr"] = false, -- drop this one
  },
})
```

Keymaps are created only in `setup()` (repeated `setup` is idempotent); loading `plugin/` never overrides
your own mappings.

## CLI

```text
zedext plugin list [--json] [--data-dir P]             # installed extensions + versions + local LSP status
zedext plugin install <id> [--sha256 HEX] [--data-dir P]  # install: latest version, optional sha256 check
zedext plugin check <id> [--server ID] [--worktree P] [--data-dir P] # self-check: LSP binary + host resolution
zedext plugin preflight <id> [--json] [--data-dir P]   # static check: language / lsp / dap / snippets
zedext plugin catalog [--json] [--refresh] [--data-dir P]  # catalog + install state (24 h cache)
zedext resolve <id> --worktree <root> [--server ID] [--json] [--settings J]  # instantiate the extension for real, get the LSP command
zedext dap <id> --worktree <root> [--adapter N] [--config J] [--adapter-path P] [--json]
                                                      # resolve the debug adapter launch command (starts no process)
zedext dap run [--break F:L]... [--steps N] [--print E]... [--adapter-cmd CMD] [--program P]
                                                      # run one debug session: breakpoints/stepping/evaluate; exit code says whether a snapshot exists
zedext mcp [--data-dir P] [--lsp CMD] [--settings J]   # stdio MCP server (see "For agents")
```

`mcp` is the only long-lived subcommand: it runs until stdin EOF. `--lsp` skips extension resolution and
hands the command straight in (`--lsp "csharp-ls"`); `--settings` serves both as the extension's LSP
settings and as `--lsp`'s `initializationOptions`. Outside `find_bin()` it reads no Neovim state, so the
agent side does not need nvim.

`plugin install` always prints the measured sha256; to pin a version, pass `--sha256` and it verifies for
you; a successful install unpacks into `<data_dir>/extensions/<id>/<version>/`.
After installing it reports the LSP status (missing ones are warnings only; the exit code is unchanged).

> Without `--data-dir` the CLI falls back in order: `~/.local/share/zedext` (when it has `extensions/`) →
> Neovim's `stdpath("data")/zedext`, printing one line on stderr when it falls back; **the plugin always
> passes `--data-dir` explicitly when calling the CLI** (`stdpath("data")/zedext`, i.e.
> `~/.local/share/nvim/zedext`). An explicit value is not probed and prints nothing; to make
> `zedext plugin install` land where the plugin can see it, pass
> `--data-dir ~/.local/share/nvim/zedext` (Linux; `~/Library/Application Support/nvim/zedext` on macOS), or
> simply install from `:ZedExt`.

`resolve --settings` passes user LSP settings (inline JSON or `@<file>`, default `{}`); the host treats it
as the answer to the extension's `get-settings`, and the extension splices it into its own
`workspace_configuration`: with `category = "lsp"` it answers in Zed's `LspSettings` shape (reading
`lsp.<server>.{binary, initialization_options, settings}`; without `lsp.<server>` it wraps
`"<server>": {…}` as `{"settings": {…}}` in Neovim's shape), other categories are looked up by `.` in the
JSON and missing keys give `{}`. On the Lua side `enable(id, { settings = … })` takes the same path and
deep-merges user settings over the extension template.

`zedext dap <id>` translates the debug adapters declared by an extension (`[debug_adapters.<name>]`) into a
launch command and **only resolves, never starts a process** (to actually run a session use
`zedext dap run`, see the user guide's "Debugging (DAP)"):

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

- `--adapter` defaults to the first declared by the extension (`[debug_adapters.*]` in `extension.toml`,
  falling back to filenames under `debug_adapter_schemas/*.json`); if it cannot be inferred you must pass it
  explicitly.
- `--config` is the debug configuration JSON; default
  `{"request":"launch","program":"","args":[],"cwd":"<worktree>"}`.
- Extensions only accept a user-installed adapter through `user-installed-path`; without it they fall back
  to a GitHub download (unsupported by the host). So by default the adapter name is looked up once on
  `PATH`; `--adapter-path` overrides it. Not found means `dap_unavailable` (exit code 7), with the adapter
  name and advice in the message.
- Non-JSON mode prints one command line and one argument summary. **It is not a debug frontend**: on the
  Neovim side you need `nvim-dap`, which is not wired up yet.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | success |
| 2 | usage error / unsupported manifest |
| 3 | unsupported ABI / wasm instantiation or call failure |
| 4 | download failed / sha256 mismatch / unpack failed / install missing |
| 5 | the extension asks the host to download the LSP (unsupported in v1) |
| 6 | the LSP command does not resolve (neither the extension dir nor PATH) |
| 7 | debug adapter cannot be resolved (extension error / adapter missing / command not on PATH) |
| 10 | `zedext dap run` still stopped at a breakpoint with a snapshot to inspect |

### `resolve` JSON schema

Success (`command` and `args` are separate; `env` is an ordered `[key, value]` list):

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

Failure:

```json
{ "error": "unsupported_abi", "got": "0.0.6", "supported": ["0.6.0-0.7.0"] }
{ "error": "requires_download", "import": "github.latest-github-release" }
{ "error": "lsp_missing", "binary": "zls", "hint": "..." }
{ "error": "host_failed", "message": "..." }
```

The Lua side joins `command + args` into `vim.lsp.config.cmd`, turns the `env` list into a map, and maps
`workspace_configuration` to `settings`.

## Host implementation (0.6.0 component world)

- **ABI detection**: reads the wasm custom section `zed:api-version` (6 bytes; major/minor/patch as big-endian
  u16 each). Extensions are component-model binaries and the custom section is embedded in the core module
  (section 1), so the parser recurses. A declaration within 0.6.0–0.7.0 → use the 0.6.0 world; otherwise
  `unsupported_abi`.
- **WIT**: copied from the Zed repo's `crates/extension_api/wit/since_v0.6.0/` (Apache-2.0; license in
  `crates/host/wit/LICENSE-APACHE`, third-party sources summarized in `NOTICE`). Only the WIT and guest SDK
  type definitions are reused; **no GPL crate from the zed repo is included** (`extension_host` is GPL and
  depends on gpui, so it cannot be reused).
- **WASI**: p2, no inherited stdio (`resolve` stdout must be pure JSON), environment variables passed
  through, the extension directory preopened read-only (and `PWD` set, which some extensions read at init).
- **Timeouts**: epoch interruption, 5s by default; a timeout comes back as `host_failed` (exit code 3).
- **Explicitly unsupported** (returns `unsupported host import: <name>`, which extensions then report):
  `download-file`, `make-file-executable`, `github.*`, `http-client.*`, `nodejs.*`,
  `process.run-command`. `dap.resolve-tcp-template` is implemented (defaults only: `port = 0`,
  `host = 127.0.0.1`, `timeout = none`), and `zedext dap` relies on it.

### Measured numbers (local x86_64 Linux, release build)

| Metric | Value |
|---|---|
| `zedext` release binary | 30.9 MB |
| one `resolve` (including wasm compilation; one-shot process, no cache) | 0.33–0.40 s (5 runs) |
| peak RSS of one `resolve` | 22.2–22.4 MB |
| extension wasm size (emmylua 0.20.2 / zig 0.4.2) | 387 KB / 366 KB |

## MCP measured locally

Local x86_64 Linux, release build (`cargo install --path crates/cli` into a separate directory, `env -i`
with only `PATH`, confirming no repo dependency); fixtures under `.agent/probes/mcp/fixtures/`:

| Scenario | First response (including LSP cold start) | Later requests in the same process | server RSS | LSP child RSS | idle CPU |
|---|---|---|---|---|---|
| csharp (csharp-ls 0.28.0 + .NET SDK 10) | 5.2 s (definition) | 0.1–0.5 s | 23 MB | 197 MB | 0.0% |
| php (intelephense) | 1.7 s (definition) | 0.02–0.5 s | 23 MB | 159 MB | 0.0% |

- The `initialize` response is < 10 ms. The first response is dominated by the language server loading the
  project: with `--lsp` directly against csharp-ls the first response is 4.2 s, while extension resolution
  accounts for only 0.44 s.
- Process reuse: within one server process LSPs are started lazily per (extension, project root); ten files
  in the same project share one LSP. Mixing csharp and php starts one each (the second first response takes
  +1.4 s, then each is in the 0.02 s range).
- Both diagnostic channels were measured: csharp-ls only pulls (explicit `textDocument/diagnostic`,
  returning CS0103 + CS8019), intelephense pushes (reading the `publishDiagnostics` cache, returning
  P1008).
- When a language server fails to start, returns an `initialize` error, or exits while running, the tool
  error carries its raw stderr (for example `Could not find a valid TypeScript installation...`; a missing
  executable includes the spawn OS error), so the agent gets the real cause and can install or debug the
  LSP itself.

**Framing**: MCP's stdio transport is one JSON per line, with no `Content-Length` header — that one is LSP's.
The official Rust SDK `rmcp`'s `AsyncRwTransport` splits on `\n` with a 16 MiB per-line cap; writing with
`Content-Length` cannot connect to a real client. Here writes are JSON-lines only and reads accept both
(so hand-debugging with LSP frames does not stall).

**Known limitations**: `--settings` is only forwarded to the extension's `get-settings` and to `--lsp`'s
`initializationOptions`; it does not perform the Neovim-side deep merge. Project roots are found with a
fixed marker table, and a multi-root workspace uses only the one the file is in.

**Cold start**: when the language server has not finished indexing it does not error but silently returns
empty (measured: intelephense answers `found:false` 0.7 s into the first query, and only the second query
on the same file is right). So `definition` / `references` / `hover` are re-sent when the **first query of a
session** comes back empty: 1.5 s apart, at most 2 retries (≤ 3 s total, returning immediately on a
non-empty hit); afterwards an empty result really means empty. Diagnostics have a separate 30 s budget: it
reads the `publishDiagnostics` cache first and only pulls when empty (push-style servers that deliver late
still return an empty result first; just wait for the next round).

## Status derivation

**The repository keeps no allowlist any more** (the old `support.toml` is gone): which extension and which
version to install is up to the marketplace and the user; `zedext` only reads the `extension.toml` in the
install directory and derives the status statically, reported as `status` in `plugin list --json`:

- `parsable`: manifest readable + `[lib] version` inside the host's `0.6.0–0.7.0` window + a default
  server that does not require opt-in. Only these are picked up by auto-enable.
- `language-only`: manifest readable, no `language_servers` — a syntax-only extension: highlighting, no LSP.
- `broken`: manifest unreadable, ABI out of range, or every server declared under `opt_in_languages` (this
  version does not pick one for the user).

The marketplace catalog (`plugin catalog`) uses a different domain: `parsable` / `incompatible` (ABI out of
range) / `no-wasm` (syntax-only, no wasm component) — a catalog entry may not be installed yet, so its
manifest cannot be read and only the catalog's own `wasm_api_version` is available.

The path "an incompatible ABI must be rejected" is covered by the offline test
`crates/host/tests/abi_rejection.rs` (it synthesizes a minimal wasm declaring `0.0.6` and asserts
`UnsupportedAbi{got:"0.0.6"}`), so no old extension and no network are needed.

## Measured records

These are the extensions we ran ourselves (real CLI + real wasm + **real LSPs**). The records are no longer
a gate — their value is "what you should see after installing", plus the pitfalls we hit; the status is
computed by `plugin list`, not marked by hand in this document.

### Measured: toml 1.1.0

`wasm_api_version` 0.7.0; the LSP is upstream `taplo lsp stdio`.

| Item | Evidence |
|---|---|
| `zedext plugin check toml` | `{"command":"…/taplo","id":"toml","ok":true}` |
| resolved LSP command | `/home/dng/.local/bin/taplo lsp stdio` |
| completion (real candidates) | `port`, `host` (from the JSON Schema the document's `#:schema` points to) |
| diagnostics (really delivered to Neovim) | `expected "]"` @ 1:8 (syntax-error file) |
| exit | no leftover `taplo lsp stdio` process after `stop_client` |

Reproduce (first `cargo install taplo-cli --locked`, then install the extension):

```sh
target/release/zedext plugin install toml --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve toml --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
```

`tests/lua/e2e-admission.lua` SKIPs and exits 0 if any of `ZEDEXT_BIN` / the extension / `taplo` is missing.

Measured timing (local x86_64 Linux, release build):

| Metric | Value |
|---|---|
| `zedext plugin install toml` (from scratch; downloads a 141 KB archive + unpacks 424 KB) | 14–20 s |
| `zedext resolve toml` (including wasm instantiation) | 0.28–0.29 s, peak RSS ~26 MB |
| `enable` inside Neovim (including the resolve subprocess) | 0.3–0.6 s |
| open buffer → taplo client attaches | 5–11 s (taplo pulls the schemastore catalog at startup, longer on restricted networks) |
| attach → first diagnostic | 2–28 ms |
| one completion round trip | 1–9 ms |

Known environment factor: `taplo`'s cold start requests the catalog at `https://www.schemastore.org`, and on
a restricted network attach waits for it to time out (failures only log a warning and do not affect local
`#:schema` validation and completion); once the process is reused the request is not repeated.

A real defect fixed along the way: the `vim.lsp.config` generated by `enable` used to omit `root_dir`, so
Neovim did not send `workspaceFolders` and `taplo` marked the document as `excluded` — no validation, no
completion. It now always uses the same worktree root that `resolve` used.

### Measured: php 0.5.4

`wasm_api_version` 0.7.0; the LSP is `intelephense --stdio` (the first language server declared by the
extension).

| Item | Evidence |
|---|---|
| `zedext resolve php --json` | `{"command":"…/intelephense","args":["--stdio"],"abi":"0.7.0"}` |
| completion (real candidates) | `STREAM_BUFFER_FULL`, `STREAM_BUFFER_LINE`… (prefix `str`) |
| diagnostics (really delivered to Neovim) | `[intelephense] Undefined function 'unknown_function_zz'.` @ 2:1 |
| exit | no leftover `intelephense` process after `stop_client` |

Reproduce (first `npm i -g intelephense`, then install the extension):

```sh
target/release/zedext plugin install php --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve php --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-php.lua
```

Measured timing (same machine, release): `enable` **0.37 s**; `enable → attach` **0.71 s**; attach → first
diagnostic **0.10 s**; completion round trip **42 ms**. `intelephense`'s cold start is an order of magnitude
faster than `taplo` — it does not fetch a remote catalog, so attach takes 0.7 s instead of 5–11 s.

#### `get-settings` behavior (measured with php)

The extension splices the answer to `get-settings` into `workspace_configuration`. With no settings passed
(default `{}`) the result is:

```json
"workspace_configuration": { "intelephense": null }
```

In which case `intelephense` uses its default config (completion/diagnostics are unaffected). To override
it, both shapes were measured to work:

```sh
# Zed shape: lsp.<server>.settings becomes the extension's workspace_configuration directly
zedext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"lsp":{"intelephense":{"settings":{"intelephense.environment.includePaths":["/tmp/vendor"]}}}}'
# → "workspace_configuration": {"intelephense": {"intelephense.environment.includePaths": ["/tmp/vendor"]}}

# Neovim shape: the package's "intelephense" key is wrapped as {"settings": …}
zedext resolve php --worktree . --data-dir ~/.local/share/nvim/zedext \
  --settings '{"intelephense":{"files":{"associations":["*.php"]}}}'
# → "workspace_configuration": {"intelephense": {"files": {"associations": ["*.php"]}}}
```

On the Neovim side `require("zedext").enable("php", { settings = … })` takes the same path; user settings
are deep-merged over the extension template and `init_options` still contains only what the extension
generated.

### Measured: ruby 0.16.22

`wasm_api_version` 0.7.0. The extension declares 8 language servers (fuzzy-ruby-server / herb / kanayago /
rubocop / ruby-lsp / solargraph / sorbet / steep); only `ruby-lsp` is recognised, so `zedext resolve`
returns the result of `which("ruby-lsp")`.

| Item | Evidence |
|---|---|
| `zedext resolve ruby --json` | `{"command":"/home/dng/.local/bin/ruby-lsp","args":[],"abi":"0.7.0"}` |
| completion (real candidates) | after `"world".up`: `upcase`, `upcase!`, `upto` |
| diagnostics (really delivered to Neovim) | `[Prism] unexpected end-of-input; expected a ) to close the parameters` @ 1:12 (`def broken(`) |
| exit | no leftover `ruby-lsp` process after `stop_client` |

Reproduce (first `gem install ruby-lsp`, then install the extension):

```sh
target/release/zedext plugin install ruby --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve ruby --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-ruby.lua
```

Measured timing (same machine, release): `resolve` **1.17–1.25 s** (peak RSS 63.6 MB, higher than toml's
26 MB — the extension runs `worktree.shell-env` every time and passes the whole environment (83 entries
here) through into `resolve`'s `env` field); `enable` inside Neovim **1.2 s**; attach **1.8 s**; first
diagnostic **1 ms**; completion round trip **3.0 s** (the first one waits for ruby-lsp to build its index,
then milliseconds).

Two real boundaries:

- **Probe bundler first, fall back on failure**: the extension's first step asks `bundle` via
  `process.run-command`, we reject that import, and it only takes the `worktree.which("ruby-lsp")` branch
  after landing in `Err`. So as long as `ruby-lsp` is present locally, the project needs no Gemfile.
- **ruby-lsp writes `.ruby-lsp/` at the project root**: the first start prepares a composed bundle and runs
  `bundle install` / `bundle update` in the background (tens of seconds on a restricted network). It does
  not affect completion/diagnostics, but leaves an extra directory in the project, and `client:stop` does
  not reach the bundle subprocesses it spawns — `tests/lua/e2e-admission-ruby.lua` cleans up by PID and
  then asserts "no leftovers". The test's worktree root is fixed to the Neovim cache directory
  (`stdpath("cache")/zedext-e2e-ruby`), so the bundle cache is reused without writing into the repository.

### Measured: csharp 1.3.0 (completion + pull diagnostics)

`wasm_api_version` 0.7.0. The extension declares 3 language servers (csharp-ls / omnisharp / roslyn), all
bound to language `CSharp`; only `csharp-ls` is recognised. The LSP lookup order is
`lsp.csharp-ls.binary.path` → `worktree.which("csharp-ls")` → download from NuGet, so with `csharp-ls`
installed locally the download path is never reached.

| Item | Result |
|---|---|
| `zedext resolve csharp --json` | `{"command":"/home/dng/.local/bin/csharp-ls","args":[],"abi":"0.7.0"}` |
| completion (real candidates) | typing `s.ToU` on `string s` gives `ToUpper` (sample: `Clone, CompareTo, Contains`) |
| diagnostics (really delivered to Neovim) | `[lsp] expected )` @ 3:13 (4 of them; channel: plugin-side pull, `diagnostics = { pull = { "csharp" } }`) |
| exit | no leftover `csharp-ls` process after `stop_client` |

Reproduce (first `dotnet tool install -g csharp-ls`; 0.28.0 + .NET SDK 10 here; the script enables
`diagnostics.pull = { "csharp" }` by itself and FAILs if no diagnostics arrive):

```sh
target/release/zedext plugin install csharp --data-dir "$XDG_DATA_HOME/zedext"
target/release/zedext resolve csharp --worktree . --data-dir "$XDG_DATA_HOME/zedext"
ZEDEXT_TEST_DATA_DIR="$XDG_DATA_HOME/zedext" ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission-csharp.lua
```

Measured timing (same machine; noticeably slower with a brand-new project directory, because csharp-ls
implicitly restores and loads the project):

| Stage | Measured range |
|---|---|
| `zedext resolve` | 0.43–0.46 s, peak RSS ~25 MB |
| `enable` inside Neovim | 0.44–1.1 s (5.6 s on a cold start, including the resolve subprocess) |
| attach | 1.2–3.0 s |
| first diagnostic (plugin-side pull, cold start) | 4.3–11.4 s |
| completion round trip | 0.37–1.2 s |

Three real boundaries:

- **Diagnostics go through pull and plugin-side pull must be enabled**: csharp-ls declares
  `diagnosticProvider` in `initialize` (`workspaceDiagnostics = true`), and once the client advertises
  `textDocument.diagnostic` (Neovim 0.11 does by default) it **stops sending `publishDiagnostics`**, so
  diagnostics only come back in `textDocument/diagnostic` responses. Neovim handles this dynamic
  registration unreliably: after attach `client.server_capabilities.diagnosticProvider = nil` and
  `supports_method("textDocument/diagnostic") = false`, so `vim.lsp.buf_request*` is blocked outright (log:
  `method "textDocument/diagnostic" is not supported by any server activated for this buffer`) and you see
  zero diagnostics. A bare stdio probe (which does not advertise the capability) receives
  `publishDiagnostics` in **5.7 s** — **the difference is the client capability advertisement, not the wait
  time**. The plugin's #17 routes around the capability check with the low-level `client:request` (see
  "Pull diagnostics"); a cold start gets 4 real diagnostics in **4.3–11.4 s**, and 20 s yields zero without
  pull. `tests/lua/e2e-csharp-pull.lua` reproduces the three-way comparison, so this is no longer an
  obstacle.
- **A project file is mandatory**: csharp-ls looks for `.csproj` / `.fsproj` / `.sln` at the workspace root
  and crashes when it finds none (`Unhandled exception: no or .csproj/.fsproj or sln files found on <dir>`,
  process signal 6). A single `.cs` file does not work; the project needs a minimal csproj. The test uses a
  minimal `<Project Sdk="Microsoft.NET.Sdk">` equivalent to `dotnet new console` (no network restore needed;
  csharp-ls restores/builds implicitly).
- **It writes `obj/` and `bin/` into the project directory**: loading the project runs an implicit restore
  and build, with outputs under the project root (not in your home). The project in
  `tests/lua/e2e-admission-csharp.lua` is created under `stdpath("cache")/zedext-e2e-csharp` and deleted
  entirely before each round (to guarantee a cold start), so nothing is written into the repository.

### Not passing: lua 0.1.11 (the extension's LSP lookup cannot avoid GitHub)

`wasm_api_version` 0.7.0, `language_servers = ["lua-language-server"]`. With 3.19.1 at
`~/.local/bin/lua-language-server` locally, `zedext resolve lua` still produces only one failure:

```json
{"error":"requires_download","import":"github.latest-github-release"}
```

The cause is in the extension source (zed-extensions/lua `src/lua.rs`, same code in 0.1.6–0.1.11):

```rust
let path = binary
    .and_then(|binary| binary.path)
    .or_else(|| worktree.which("lua-language-server"))
    .unwrap_or(self.zed_managed_binary_path(language_server_id)?);
```

`unwrap_or`'s argument is **eagerly evaluated**: whether or not `which` hits, `zed_managed_binary_path` runs
first, and its first act is `latest_github_release("LuaLS/lua-language-server")`. Measured locally (with a
temporary trace in the host):

```
which(lua-language-server) = Some("/home/dng/.local/bin/lua-language-server")
latest_github_release(LuaLS/lua-language-server) called      ← right after, still within the same LSP lookup
```

Replacing `unwrap_or` with `unwrap_or_else` would short-circuit; this is the extension's coding style, not a
missing host capability. v1 does not implement `github.*` or `download-file`, so the lua extension installs
but cannot resolve: `install` succeeds, `resolve` always reports `requires_download` (exit code 5), and in
`zedext plugin list` it is `broken`. Real support needs a card implementing
`github.latest-github-release` first (the GitHub API is reachable from here: `api.github.com` measured 200).

## Known limitations (v1)

- **Only ABI 0.6.0–0.7.0 is supported**: 0.0.x and 0.8.0 extensions report `unsupported_abi` outright. The
  component-model world is statically typed; there is no lenient downgrade.
- **Only "LSP already on PATH" is supported, and the extension's LSP lookup must not hard-depend on
  GitHub**: v1 does not implement `github.*` or `download-file`. Measured long-tail extensions split into
  two camps — one calls `worktree.which("…")` first and uses a hit (toml / php / ruby / csharp), the other
  downloads the binary from GitHub inside the LSP lookup path and therefore always gets `requires_download`
  (lua / kotlin / java; `api.github.com` itself is reachable, we deliberately do not download).
  **Eager evaluation also counts as a hard dependency**: `lua 0.1.11` writes its fallback as
  `which(...).unwrap_or(self.zed_managed_binary_path(..)?)`, and `unwrap_or`'s argument runs whether it is
  `Some` or not, so even with `lua-language-server` on PATH it hits `github.latest-github-release` — check
  the LSP lookup call path when writing a card or picking an extension, do not just ask "is the LSP
  installed locally". The reported error code depends on the extension's own translation: `emmylua` / `lua`
  / `kotlin` / `java` report `requires_download` (exit code 5), `toml` reports `host_failed` (exit code 3)
  with the extension's reason in `message`.
- It does not download LSPs, does not run grammars (Zed archives ship tree-sitter wasm, which Neovim cannot
  use without `.so`), does not use nodejs-wrapped extensions, and does not use context servers / DAP /
  slash commands.
- Collisions with nvim-lspconfig are warnings only, never automatic disabling; an existing
  `vim.lsp.config["zedext-<id>"]` is not overridden by default.
- **Pull-only servers must be enabled manually**: no active pull by default; it only takes effect with
  `setup({ diagnostics = { pull = { … } } })` (see "Pull diagnostics"). Without it such servers yield zero
  diagnostics in Neovim.
- settings only echo the JSON you pass (`resolve --settings` / `enable(id, {settings=…})`); **Zed's own
  config files are not read** (`settings.json`, `language_overrides`). Not passing any means `{}`, and
  `init_options` always contains only what the extension generated.

## Release

Pushing a tag triggers `.github/workflows/release.yml` (tags look like `v0.1.0`):

```sh
git tag v0.1.0 && git push origin v0.1.0
```

The workflow builds `zedext-<version>-<target>.tar.gz` for four platforms, collects `sha256sums.txt`, and
publishes a GitHub Release; the body template is `.github/release-notes.md`.

## Development

How to split code, verify, commit and write docs lives in [`AGENTS.md`](AGENTS.md) — read it before touching
the repo.

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace                       # unit tests + optional real-extension integration tests
luacheck lua plugin tests/lua
stylua --check lua plugin tests/lua
nvim --headless -u NONE -l tests/lua/run.lua
```

Real-extension integration tests are skipped by default; with an extension installed locally, point at its
data directory:

```sh
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext cargo test -p zedext-host --test real_extensions
```

End to end (real CLI + real wasm + a fake LSP script):

```sh
ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext ZEDEXT_BIN=target/release/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-real.lua
```

The measured loop (real CLI + real wasm + **real LSPs**; toml needs `taplo` on PATH, php needs
`intelephense`, ruby needs `ruby-lsp`, csharp needs `csharp-ls` and `dotnet`):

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

## License

This project is dual-licensed under MIT or Apache-2.0 (matching `license = "MIT OR Apache-2.0"` in
`Cargo.toml`):

- `LICENSE-MIT`: the full MIT text;
- `LICENSE-APACHE`: the full Apache License 2.0 text;
- `NOTICE`: a summary of third-party sources.

The WIT interface definitions under `crates/host/wit/` and the adjacent `LICENSE-APACHE` come from Zed
Industries' `crates/extension_api` (Apache-2.0; see `NOTICE`); this project contains no Zed GPL code, and
`zed/` is a local read-only source copy that is not distributed with the repository.
