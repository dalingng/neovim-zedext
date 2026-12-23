# neovim-zedext User Guide

[中文](user-guide.md) · [English](user-guide.en.md)

neovim-zedext turns Zed's language extensions (wasm) into Neovim LSP configuration: it downloads an
extension, instantiates it inside wasmtime, calls the `language-server-command` the extension
exports, and writes the result into `vim.lsp.config("zedext-<id>")`.
It only handles the long-tail **non-native** language extensions from the marketplace; Zed built-in
languages such as Rust / Go / Python / TS ship no extension — use nvim-lspconfig, or the plugin's
built-in native presets (currently Go / Rust / TS / Vue / YAML / JSON / CSS, see "Native presets").

Requirements: Neovim ≥ 0.11; the LSP binaries an extension depends on must be installed by you
(this plugin does not download them).

Note: the `zedext` CLI's own messages are currently Chinese; the console blocks below show their
meaning in English. The plugin UI and `install.sh` follow the system language instead, see
[Language (Chinese / English)](#language-chinese--english).

Development docs: [development.en.md](development.en.md).

## Install

Two things: the Lua plugin + the `zedext` CLI.

The plugin is installed as a **whole repository**: every manager clones the full repository, whose
tracked files weigh only 1.1 MB, and there is no lua-only branch or sub-repository. The CLI is not in
the package and is installed separately. The plugin finds the CLI **relative to its own directory**
(`lua/zedext/config.lua:89`): `<plugin dir>/bin/zedext` →
`<plugin dir>/target/release/zedext` → `zedext` on `PATH` (last resort). The first two sit inside the
plugin directory and win over `PATH`, so a local `target/release` build is not shadowed by an older
version installed system-wide. Where it was installed and by whom therefore does not matter; you
don't need to set `bin` by hand — unless the binary is in neither the plugin directory nor `PATH`, in
which case use `require("zedext").setup({ bin = "/path/to/zedext" })`.

The LSP an extension needs (e.g. `csharp-ls`, `taplo`) is **not installed by this plugin**:
`zedext plugin check <id>` lists what is missing; while it is missing, enabling reports
`lsp_missing` (exit code 6) and the user installs it with one command (e.g.
`cargo install taplo-cli --locked`), see "The LSP an extension needs: install it yourself".

On the first Neovim start, when the plugin finds no CLI it opens a floating window asking how to
install it (see "CLI: bootstrap").

### Plugin: whole-repo install via a manager

Pick one of lazy.nvim / vim.pack / vim-plug / dein.vim / mini.deps. After installing the CLI,
`install.sh` prints five init.lua snippets you can paste as-is (each calls
`require("zedext").setup()`). The vim-plug snippet includes `call plug#begin()/end()`; when your
init.vim already has that pair, copy only the `Plug` line and the final `lua` line. With lazy.nvim,
for example (create
`~/.config/nvim/lua/plugins/zedext.lua`):

```lua
return {
  "dalingng/neovim-zedext",
  config = function()
    require("zedext").setup()
  end,
}
```

Plugin directories per manager: lazy.nvim `~/.local/share/nvim/lazy/neovim-zedext`; vim.pack
`stdpath("data")/site/pack/core/opt/neovim-zedext`; vim-plug
`~/.local/share/nvim/plugged/neovim-zedext` (change the root with
`plug#begin('~/.vim/plugged')`); mini.deps `stdpath("data")/site/pack/deps/opt/neovim-zedext`;
dein.vim `~/.cache/dein/repos/github.com/dalingng/neovim-zedext`.

`plugin/zedext.lua` only registers the `:ZedExt` command, nothing else: keymaps, automatic per-filetype
extension enabling, completion, the `native` language presets and Zed colors all take effect only
after you call `setup()` — so the normal usage is to call `setup()` once. Out of the box that wires
up the native presets installed on this machine (Go / Rust / TS …) and Zed's syntax colors; pass
`setup({ native = false, colors = false })` to opt out. Make sure it runs before the first `FileType`
(don't lazy-load it to `event = "VeryLazy"`), otherwise the first file you open will not be
auto-enabled; without `setup()`, `:checkhealth zedext` warns about exactly this.

Validation scope: a plain clone into `start/` and `vim.pack` were really installed in
`tests/lua/e2e-install-methods.lua`; the lazy.nvim / mini.deps Lua snippets were parsed; the
vim-plug / dein vimscript was checked by hand (the plugin is independent of the package manager,
`:ZedExt` does not rely on them).

### Plugin: use a local clone directory

If you already ran `git clone` on this repository (or you are working inside its checkout), there is
no need to have a plugin manager fetch a second copy. Pick one of three ways:

**1. Add the repository root to `runtimepath`** — edits and rebuilds take effect immediately:

```lua
vim.opt.rtp:prepend("<clone path>")
require("zedext").setup({})
```

**2. Drop the whole repository into `pack/`** — Neovim's native packpath, so `plugin/`, `doc/` and
`lua/` all apply and `init.lua` needs nothing at all:

```sh
mkdir -p ~/.config/nvim/pack/local/start
ln -s <clone path> ~/.config/nvim/pack/local/start/neovim-zedext
```

For a fresh install that is one
`git clone https://github.com/dalingng/neovim-zedext ~/.config/nvim/pack/local/start/neovim-zedext`;
`~/.local/share/nvim/site/pack/local/start/` is equivalent (both are on the default packpath).

**3. lazy.nvim with `dir`** — a local directory must be given as `dir`:

```lua
{ dir = "<clone path>", config = function() require("zedext").setup({}) end }
```

Writing `"dalingng/neovim-zedext"` instead fetches the published copy from the remote, so your local
changes do not take effect.

All three only load the Lua plugin. `<clone path>` *is* the plugin root, and the CLI is looked up as
`<plugin root>/bin/zedext` → `<plugin root>/target/release/zedext` → `PATH`, so after
`cargo build --release -p zedext-cli` there is **no `PATH` setup and no `install.sh` to run**.

**Don't copy just `lua/zedext/`**: copying it into `~/.config/nvim/lua/` loses three things —
`plugin/zedext.lua` is missing, so the whole `:ZedExt` command does not exist (that file only
registers it; the logic lives in `lua/`), and `refresh/info/colors` are gone with it; `plugin_root()`
in `config.lua` counts two levels up from its own path, so once copied it resolves to
`~/.config/nvim` and looks for `~/.config/nvim/{bin,target/release}/zedext` (neither exists), falling
back to `PATH` only; and `doc/zedext.txt` is not under `doc/`, so `:help zedext` is gone. None of the
three ways above has this problem.

### CLI: bootstrap (on by default, recommended)

On the first Neovim start, when the plugin finds no CLI it opens a floating window asking how to
install it (asked once per session, after startup finishes, so it never blocks the first screen):

- **A Download from Releases** (default, fast): runs the repository's own `install.sh` and installs
  into `<plugin dir>/bin/zedext`, which the plugin picks up immediately;
- **B Build locally with cargo** (only offered when cargo is installed): runs
  `cargo build --release --locked -p zedext-cli` in the plugin root; the artifact lands in
  `<plugin dir>/target/release/zedext`, which is already the second lookup slot, so nothing to copy;
- **C Skip for now**: not asked again this session.

When one route fails it first offers the other (for example a failed download with cargo present
offers the local build); only when both fail do you get copy-pasteable commands. Run `:ZedExt cli`
any time to try again. To disable the window:

```lua
require("zedext").setup({ cli = { auto_install = false } })
```

The bootstrap runs `install.sh`, which downloads from GitHub Releases; see "What if the network is
unavailable" for offline options.

### CLI: install.sh

```sh
curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
```

The script detects the OS / architecture, downloads `zedext-<version>-<target>.tar.gz` from this
repository's Releases, verifies it against the `sha256sums.txt` in the same directory (on macOS
without `sha256sum` it uses `shasum -a 256`), then puts `zedext` into
`${ZEDEXT_BIN_DIR:-$HOME/.local/bin}`. No sudo, no system directories, no shell rc edits. After
installing it prints five paste-ready init.lua snippets (lazy.nvim / vim.pack / vim-plug / dein.vim /
mini.deps).

- Only the four targets `release.yml` actually builds are supported: Linux x86_64 / arm64, macOS
  Intel / Apple Silicon. **Windows is not supported natively**; Windows users should install under
  WSL the Linux way.
- `--version <X>` (both `1.2.3` and `v1.2.3` are accepted), `--bin-dir <dir>`, `--dry-run` (print
  the resolved plan only), `--help`; piping args looks like `... | bash -s -- --version 0.1.0`.
- The default location is `~/.local/bin`: as long as that directory is on `PATH` the plugin finds
  the binary (`PATH` is the last fallback); to move it use `setup({ bin = ... })`, or install the
  CLI into the plugin directory:
  `... | bash -s -- --bin-dir ~/.local/share/nvim/lazy/neovim-zedext/bin`.
- Uninstall: `rm <bin-dir>/zedext`.

### CLI: build from source

Requires Rust 1.85+ (`edition 2024`):

```sh
cargo build --release -p zedext-cli
```

The binary lands in `<repo>/target/release/zedext`: the plugin's second probe path picks it up with
no `PATH` setup. Or let Cargo install it into `~/.cargo/bin` (the plugin finds it there too, when
that directory is on `PATH`):

```sh
cargo install --path crates/cli
```

(Already cloned the repository and only need Neovim to load it? See "Plugin: use a local clone
directory" above.)

### CLI: manual prebuilt package

Download the archive for your platform from this repository's Releases
(`zedext-<version>-<target>.tar.gz`) and unpack `zedext` into the plugin's `bin/` directory:

```sh
tar -xzf zedext-<version>-x86_64-unknown-linux-gnu.tar.gz -C <plugin dir>/bin/
```

Supported artifacts: `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`, `x86_64-apple-darwin`,
`aarch64-apple-darwin`. Linux builds require glibc ≥ 2.35, macOS builds require macOS 11+; older
distributions should build from source, this release does not ship musl static binaries. Each
release also carries `sha256sums.txt`, verify first:

```sh
sha256sum -c sha256sums.txt          # macOS: shasum -a 256 -c sha256sums.txt
```

### What if the network is unavailable

- Downloads go to GitHub; to use a mirror set `ZEDEXT_BASE_URL` (read directly by `install.sh`, and
  passed through by the plugin's bootstrap):

  ```sh
  ZEDEXT_BASE_URL=https://<mirror>/dalingng/neovim-zedext bash install.sh
  ```

  The floating window also accepts `setup({ cli = { base_url = "https://<mirror>/dalingng/neovim-zedext" } })`.
- With Rust installed you don't need to download a binary: pick B in the window, or run
  `cargo build --release -p zedext-cli` by hand (same target directory, picked up by the second
  lookup slot).
- You can also download a release archive manually and put it into `<plugin dir>/bin/` (previous
  section).

### How the plugin finds the CLI

When `bin` is not given it probes in order (`lua/zedext/config.lua:89`), matching the table at the
end of the README install section:

| order | location |
|---|---|
| 0 | `setup({ bin = "/path/to/zedext" })` (explicit, beats everything) |
| 1 | `<plugin dir>/bin/zedext` |
| 2 | `<plugin dir>/target/release/zedext` |
| 3 | `zedext` on `PATH` (`vim.fn.exepath`, last resort) |

### How `data_dir` is chosen

- The **plugin** only reads `stdpath("data")/zedext` (on Linux `~/.local/share/nvim/zedext`);
  `setup({ data_dir })` overrides it;
- The **CLI** given no `--data-dir` picks in order: the CLI default directory `XDG_DATA_HOME/zedext`
  (use it when it has `extensions/`) → the Neovim side `stdpath("data")/zedext` (extensions
  installed by the plugin live here) → if neither exists, the CLI default directory again;
- When it falls back to the Neovim side it prints one stderr hint (once per process); an explicit
  `--data-dir` probes nothing and prints nothing.

So running `zedext plugin list` / `zedext dap run <id>` straight from a shell normally sees the
copy the plugin installed, without passing `--data-dir` by hand; the probe only chooses a
directory — it never creates, migrates or deletes any installed extension.

## Quick start

```lua
require("zedext").setup()
```

Minimal flow:

1. `:ZedExt` (or `<leader>zx`) opens the install window: `<Tab>` or `1/2/3` switches between
   `language` / `dap` / `snippets`, and typing filters live (matches `id` or name, case-insensitive);
2. `<C-e>` cycles "all / installed only / not installed only"; `<CR>` on a not-installed entry
   installs it (download the wasm, verify sha256, unpack into `data_dir`) — the row turns `✓` and the
   window stays open;
3. `<CR>` on an installed entry opens the action menu: enable / disable / update (enable = resolve the
   LSP command and write `vim.lsp.config("zedext-<id>")`);
4. open the matching file → the client attaches, completion / diagnostics come from the LSP the
   extension declared.

The LSP an extension needs must already be on `PATH`: for example install `taplo` before using the
`toml` extension (`cargo install taplo-cli --locked`). With the LSP missing, `enable` reports
`lsp_missing` (exit code 6); once installed, `:ZedExt refresh` clears the cache and try again.

The flow above is the **extension** path. Zed's built-in languages such as Go / Rust / TS / YAML have
no marketplace extension and go through the "native language presets": `setup({})` turns them on by
default, so `gopls` / `rust-analyzer` / `ts_ls` / `yaml-language-server` and the other presets are
registered and enabled (a missing executable is not intercepted either; it is left to Neovim / the
language server). **Opening a `.go` file with no LSP** has only two causes: `native` was explicitly set
to `false`, or `gopls` is not installed (`:checkhealth zedext` lists `gopls` as enabled; for a missing
command check `:LspLog`). C/C++, Bash, and Python are in the presets too (`clangd` /
`bash-language-server` / `basedpyright`, using the former when basedpyright is not installed); just
install the matching binary.

## Configuration

Defaults of `require("zedext").setup(opts)` (`lua/zedext/config.lua:6-81`); repeated calls merge
idempotently:

| option | default | description |
|---|---|---|
| `bin` | `nil` | path to `zedext`; `nil` probes `bin/zedext` → `target/release/zedext` → `PATH` |
| `data_dir` | `nil` | extension install root; `nil` uses `stdpath("data")/zedext` |
| `conflict` | `"warn"` | clash with an existing `vim.lsp.config["zedext-<id>"]`: `warn` / `skip` / `force` |
| `lsp_autostart` | `true` | whether to `vim.lsp.enable` right after enabling an extension |
| `completion` | `true` | completion while typing; `false` touches neither options nor autocmds; steps aside when nvim-cmp / blink.cmp is detected |
| `auto_enable` | `true` | auto-enable matching `parsable` extensions by filetype when a file opens |
| `picker` | `nil` | `nil` = auto (telescope → fzf-lua → snacks → built-in floating window); or `"telescope"` / `"fzf-lua"` / `"snacks"` / `"builtin"` / `"ui_select"` |
| `native` | `true` | native language LSP presets: on by default (only what is installed); `false` turns them off, a table picks by language / client name, see "Native presets" |
| `diagnostics` | `{ pull = {} }` | extension ids whose client must pull diagnostics, see "Pull diagnostics" |
| `cli` | `{ auto_install = true }` | CLI bootstrap: asks once on startup when no CLI is found; `auto_install = false` disables it; `base_url` overrides the download base, see "CLI: bootstrap" |
| `colors` | `"syntax"` | colorscheme: `"syntax"` by default (Zed syntax colors only, terminal colors kept); `false` leaves everything alone; `true` / `"theme name"` applies the whole Zed theme, see "Theme" |
| `keymaps` | three `<leader>z*` + seven `lsp` | keymaps, see "Keymaps"; `false` turns all off |
| `lang` | `"auto"` | UI language: `auto` follows `$LANGUAGE` / `vim.v.lang` / `LC_ALL` / `LC_MESSAGES` / `LANG` (a `zh` prefix means Chinese; anything else falls back to Chinese too); or `"zh"` / `"en"`; switch at runtime with `:ZedExt lang`, see "Language (Chinese / English)" |

`keymaps.lsp` defaults to `{ references = "grr", code_action = "gra" }`; the other LSP keymaps
(`gd` / `gD` / `K` / `gl` / `<C-s>`) are fixed. `theme` / `zed_data` / `config_dir` in the `colors`
table are defined at `lua/zedext/colors.lua:26`.

Example:

```lua
require("zedext").setup({
  data_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "zedext"),
  conflict = "skip",
  picker = "fzf-lua",
  auto_enable = false,
  keymaps = {
    lsp = { references = false }, -- don't bind grr
  },
  diagnostics = { pull = { "csharp" } },
  colors = { theme = true, zed_data = "/mnt/data/zed" },
})
```

The two defaults that are on (`native` / `colors`), one line each as needed:

```lua
require("zedext").setup({})                          -- default: native presets + Zed syntax colors
require("zedext").setup({ native = false })          -- no Go / Rust / TS native presets
require("zedext").setup({ colors = false })          -- leave colors completely alone
require("zedext").setup({ colors = true })           -- the whole Zed theme (background included)
require("zedext").setup({ colors = "LazyVim Moon" }) -- a specific Zed theme, whole theme too
```

## Language (Chinese / English)

The UI text (notifications, keymap descriptions, float titles and prompts, `:checkhealth`,
the `:ZedExt` command description) comes from a gettext catalog shipped with the plugin,
defaulting to `lang = "auto"`.

The translations live at the plugin root: `locale/en/LC_MESSAGES/zedext.po` is the source and
`zedext.mo` next to it is generated; both are committed. **The msgid is the Chinese text used in the
source and the msgstr is the English one** — Chinese needs no extra file, and a miss falls back to
the msgid (Chinese). Neovim has no `bindtextdomain()`, and `.mo` files are only honoured under
`$VIMRUNTIME`, so the plugin locates its own root and reads the `.mo` itself.

auto resolves like libintl does: `$LANGUAGE` (a colon-separated list, the first one it knows) →
`vim.v.lang` (what `:language messages` changes) → `$LC_ALL` → `$LC_MESSAGES` → `$LANG`. Locale
names are stripped of `.codeset` and `@modifier`: a `zh` prefix (`zh_CN.UTF-8` / `zh_TW` / `zh-Hans`)
means Chinese, an `en` prefix means English, and `C` / `POSIX` / empty count as unset so the chain
keeps going; when nothing usable is left the UI stays Chinese (the msgid).

```lua
require("zedext").setup({ lang = "auto" }) -- default: follow the system
require("zedext").setup({ lang = "zh" })   -- always Chinese
require("zedext").setup({ lang = "en" })   -- always English
```

An invalid value (say a typo like `"zn"`) falls back to `auto` and warns you about the typo.

Switch at runtime; it takes effect immediately, no restart:

```vim
:ZedExt lang        " print the current language (including what auto resolved to)
:ZedExt lang en     " switch to English; keymaps are rebuilt on the spot
:ZedExt lang zh     " switch to Chinese
:ZedExt lang auto   " hand it back to the system language
```

Switching rebuilds the global keymaps, the LSP buffer-local keymaps, `]c`/`[c`, the snippet `<Tab>`
and the `:ZedExt` description; **autocmd descriptions** change on the next `setup()` (next start), so
`:verbose autocmd` still shows the old language until then.

What is deliberately not translated:

- command names and subcommands (`:ZedExt install` / `refresh` / `info` / `colors` / `snippets` /
  `git` / `cli` / `lang`);
- the keys themselves (`gd` / `K` / `<leader>zx` …);
- items and status words produced by the language server (the `parsable` / `language-only` / `broken`
  column of the `:ZedExt` list, code-action titles returned by LSP, …) — that is server output, and
  translating it is both impossible and wrong;
- Neovim's builtin mapping descriptions (`grn` / `grr` / `gra` when the plugin did not take them over).

`install.sh` output follows the language too, same rules, plus `ZEDEXT_LANG` (`zh` / `en` / `auto`)
to pin it:

```sh
ZEDEXT_LANG=en bash install.sh      # English output and English snippet comments
ZEDEXT_LANG=zh bash install.sh      # Chinese
ZEDEXT_LANG=auto bash install.sh    # default: LC_ALL → LC_MESSAGES → LANG
```

To change a translation: edit the `msgstr` in the `.po`, regenerate the `.mo`, and commit both. The
generator is plain Lua (`scripts/po2mo.lua`, no `msgfmt` needed):

```sh
nvim --headless -u NONE -l scripts/po2mo.lua   # reads locale/en/LC_MESSAGES/zedext.{po,mo}
```

`tests/lua/gettext.lua` regenerates the catalog from the `.po` and compares it byte for byte with the
committed `.mo`, so a stale `.mo` turns red. One word with several senses is split with `msgctxt`:
the "Definition" float title uses `msgctxt "float-title"`, while "definition" inside a sentence has no
context, and the two are translated separately.

## Language support: `zedext plugin`

Installing extensions, installed versions and the status of required LSPs all belong to
`zedext plugin`; MCP and DAP are unrelated.

### `zedext plugin list`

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

Only extensions **actually installed** in that data_dir are listed; with none installed you get the
header alone and `--json` prints `[]`. (The header and the legend lines above are translated for
readability; the CLI prints Chinese there.)

- `installed`: the version actually present in that data_dir (only installed ones are listed, so it
  always has a value);
- `status`: one of the three values derived statically, see the end of this section;
- `needs LSP`: the key of the extension's `[language_servers.<name>]` table (a `-` when that key is the
  language name itself — only `check`, which runs a real resolve, can tell the real binary then);
- `local` is resolved exactly like `resolve` / `check`: first `<extension install dir>/<binary name>` (where
  an extension downloads its own binaries), then the basename on `PATH`; a hit prints the absolute path.
  `✗` = the statically guessed binary name is found in neither place (**it does not mean the extension is
  unusable** — only `check` tells the real name); `?` = the command is decided by the extension wasm
  (e.g. the `cmake` key of `neocmake`) and cannot be told statically — run `zedext plugin check <id>`;
  `-` = the extension declares no server (syntax only), so LSP does not apply.
  The lines under the table are that legend (this command downloads nothing);
- `--json`: the field set is fixed (`id` / `name` / `version` / `abi` / `archive_sha256` / `status` /
  `capabilities` / `language_servers` / `needs_lsp_binary` / `known_limits` / `host_imports` /
  `filetypes` / `installed` / `lsp{binary,path,required}`); unknown values are `null` / empty arrays and
  no key is ever dropped;
- `filetypes` are synthesized from `path_suffixes` in the bundled `languages/*/config.toml`, which is what
  the plugin maps to Neovim filetypes — so `sql` or `neocmake` work with no Lua change.

`status` values: `parsable` (manifest readable + ABI inside 0.6.0–0.7.0 + a default server; only this one
is picked up by auto-enable), `language-only` (manifest readable, no `language_servers` — syntax only:
highlighting, no LSP) and `broken` (manifest unreadable / ABI out of range / every server behind
`opt_in_languages`). The repository keeps no allowlist any more: which extension and which version to
install is up to the marketplace and the user, and the status is computed from the installed
`extension.toml`.

### `zedext plugin install <id>`

```console
$ zedext plugin install csharp --data-dir ~/.local/share/nvim/zedext
installed /home/dng/.local/share/nvim/zedext/extensions/csharp/1.3.0
LSP csharp-ls: /home/dng/.local/bin/csharp-ls
```

No extension is off limits, and the latest marketplace version is always what gets installed:

- the endpoint is `https://api.zed.dev/extensions/<id>/download`, and the measured sha256 is printed after
  unpacking;
- to pin a version, write that sha256 down and pass `--sha256 <hex>` next time (a mismatch fails, reporting
  expected vs measured);
- **pinning "version + sha256" is gone for good**: the endpoint only ever serves the latest version and a
  sha256 describes exactly one version, so the repository keeps no version table any more.

```console
$ zedext plugin install sql --data-dir /tmp/zedext-readme-56
sha256 6a27b9f4a9b6db34612d31aded30594d9ee69745ba470cd6e7fb12562faec393
installed /tmp/zedext-readme-56/extensions/sql/1.1.8
```

The version never has to be known up front: it is read from the extension's own `extension.toml` after
unpacking, and the result lands in `<data_dir>/extensions/<id>/<version>/`. An LSP that cannot be
resolved (neither the extension dir nor `PATH` has it) does not upgrade to a failure (the extension
really is installed, exit code stays 0); it only reports which binary is missing and the command to check
it.

### `zedext plugin check <id>`

Self-check: is the LSP there, can the extension resolve a command. Any **installed** extension can be
checked (the server comes from the installed manifest, the command from one real resolution); a
syntax-only extension has no external dependency and passes outright:

```console
$ zedext plugin check csharp --data-dir ~/.local/share/nvim/zedext
{"command":"/home/dng/.local/bin/csharp-ls","id":"csharp","ok":true}
```

There is no binary field in the manifest, so `check` first guesses one from the "server key = binary
name" convention — as a hint only: a missing guess no longer short-circuits, the wasm still runs and the
real command decides (the scss extension's `scss-lsp` actually launches
`vscode-css-language-server`). To pick which server to resolve, pass `--server <id>` (the key under
`[language_servers.<id>]`); an unknown id lists the available names. `resolve` takes the same flag.

The old names `list` / `install` / `verify` are kept until 1.0; they print a one-line migration
hint to stderr, and `--help` only shows `plugin`.

The LSP command an extension declares is resolved the way Zed's `path_from_extension` does it (`resolve` /
`check` / `preflight` / MCP share this one decision point):

1. **relative path** (e.g. `languages/neocmakelsp`): first try `<extension install dir>/<command>` — that is
   where an extension puts the binary it downloads itself; use it when the file is there and executable;
2. otherwise fall back to `PATH` by **basename** (more lenient than Zed: a user who installed the same LSP
   themselves still works, so `languages/neocmakelsp` looks for `neocmakelsp` on `PATH`);
3. **absolute path** is checked as-is and never looked up on `PATH`;
4. only when none of that works does it report `lsp_missing` (exit code 6), with a hint in one of three
   shapes: a relative path explains it should have been downloaded by the extension itself through
   github / download-file (not implemented in this host) and names the path it expected; an absolute path
   says that file does not exist; a bare name asks you to install it and keep it on `PATH`. When the
   extension directory holds a file of that name without the execute bit, the hint adds `chmod +x`.

### `zedext plugin preflight <id>`: static check (never instantiates the wasm)

```console
$ zedext plugin preflight sql --data-dir /tmp/zedext-readme-56
extension sql 1.1.8 (/tmp/zedext-readme-56/extensions/sql/1.1.8)
language: ok (1 language, 1 filetype; grammar: sql)
lsp: unavailable: no extension.wasm (syntax-only extension, no LSP)
dap: unavailable: no debug_adapters declared
snippets: unavailable: not declared or files missing
```

It only reads files inside the extension and the wasm import table (wasmtime compiles it once and never runs
`init-extension`), so there is no side effect and no LSP has to be installed. `--json` reports four verdicts:
`{"language":{"ok","languages","filetypes","grammars","problems"},"lsp":{"ok","status","reason","servers",
"abi","needs_download"},"dap":{"ok","adapters"},"snippets":{"ok","files"}}`.

`lsp.status` has three values, and scripts reading the JSON should **go by it**:

- `ok`: the static checks find nothing wrong (supported ABI, no imports this host cannot provide, a
  default server, and the command resolves);
- `unavailable`: they confirm it cannot work, and `reason` says why;
- `unknown`: the command is decided by the wasm and the extension would have to download a binary itself,
  so a static check cannot tell — run `zedext plugin check <id>` for a verdict, or pass `--lsp` to name
  the command.

`ok` is `true` only when `status` is `ok`; the `false` of `unavailable` means it really cannot work, while
the `false` of `unknown` does **not** mean unavailable — decide availability from `status`, never from
`ok` alone.

`needs_download` is an **initial static screen**, not a verdict: it only scans the wasm import table and
lists the download / external-process imports the component links against while this host only stubs them
(`github` / `download-file` / `make-file-executable` and the like). A linked import does not mean that path
is ever taken — when the binary is already on `PATH` the PATH branch wins and the download is never touched,
so it **overestimates** (about fifteen percent of the hits never block anything in our measurements). For
example with `taplo` installed, `toml` still lists `github` / `download-file` in `needs_download` while
`status` is `ok`. For a real verdict run `zedext plugin check <id>`.

> Sample output is translated for readability; the CLI prints Chinese.

### `zedext plugin catalog`: marketplace catalog + local install state

```console
$ zedext plugin catalog --data-dir ~/.local/share/nvim/zedext
language (365)
html                     HTML                         0.3.2              no-wasm
toml                     TOML                         1.1.0              parsable
java                     Java                         6.8.30     [installed]  parsable

dap (15)
...

snippets (44)
...
```

Data comes from `https://api.zed.dev/extensions?max_schema_version=1` and is cached in
`<data_dir>/catalog.json`; within 24 hours it is not fetched again (`--refresh` forces it; a network failure
falls back to the stale cache with a hint instead of failing hard). The `--json` contract is
`{"extensions":[{"id","name","version","abi","categories","installed","status","reason"}]}`.

> Sample output is translated for readability; the CLI prints Chinese.

### The LSP an extension needs: install it yourself

| extension | status | required LSP |
|---|---|---|
| `toml` | parsable | `taplo` (`cargo install taplo-cli --locked`) |
| `php` | parsable | `intelephense` (`npm i -g intelephense`) |
| `ruby` | parsable | `ruby-lsp` (`gem install ruby-lsp`) |
| `csharp` | parsable | `csharp-ls` (`dotnet tool install -g csharp-ls`) + .NET SDK; the project must contain a `.csproj` / `.sln` |
| `emmylua` / `zig` | parsable | the corresponding `emmylua_ls` / `zls`, bring your own |
| `lua` | broken | `lua-language-server`; the extension always requests `github.latest-github-release` when resolving the LSP, this host does not implement it, so `resolve` always reports `requires_download` |

## MCP: for agents

`zedext mcp` starts a stdio MCP server that exposes the language server's definition / references /
hover / diagnostics / symbol / go-to-implementation / rename / code-action capabilities to agents,
**no Neovim needed**. Prerequisites: the extension is installed, `zedext plugin check <id>` passes,
`--data-dir` points at the right place.

```console
$ zedext mcp --help
$ zedext mcp --data-dir ~/.local/share/nvim/zedext
```

Client configuration (standard `mcpServers` shape):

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

Nine tools. Position-based tools take `{ file, line, column }` (1-based, `column` in bytes);
`symbols` / `diagnostics` only need `file`, `rename` adds `new_name`, and `code_action` accepts
`end_line` / `end_column` to widen the range (by default it stops at the end of the current line):

| tool | LSP request it calls |
|---|---|
| `definition` | `textDocument/definition` |
| `references` | `textDocument/references` (including the declaration itself) |
| `hover` | `textDocument/hover` |
| `diagnostics` | `textDocument/diagnostic` (pull; push-style servers read the delivered cache) |
| `symbols` | `textDocument/documentSymbol` (both hierarchical DocumentSymbol and flat SymbolInformation) |
| `type_definition` | `textDocument/typeDefinition` |
| `implementation` | `textDocument/implementation` |
| `rename` | `textDocument/rename` (returns cross-file edits only, **never writes to disk**) |
| `code_action` | `textDocument/codeAction` (returns edits / `needsCommand` / `disabled`, never executes) |

- **Frame format**: the MCP stdio transport is **one JSON per line** (JSON-lines), not LSP's
  `Content-Length` header; we write JSON-lines only and accept both when reading.
- Language servers are started lazily per "client + project root" and reused; on stdin EOF all
  child processes are closed before exiting.
- `definition` / `references` / `hover` / `symbols` / `type_definition` / `implementation`
  wait up to 3 s and retry when the first query on a cold server is empty (2 attempts, 1.5 s
  apart); `diagnostics` has a 30 s budget (read the `publishDiagnostics` cache first, pull only if
  empty); `rename` / `code_action` do not retry.
- **Write operations never touch disk**: `rename` / `code_action` return edits (1-based line, byte
  column) and command markers only; applying them is the caller's job, and the server always
  answers `workspace/applyEdit` with `applied: false`.
- When the extension is missing it offers two ways out: install into the current `--data-dir`, or
  point `--data-dir` at the Neovim side `stdpath("data")/zedext`.

`--lsp` is a **debug footnote**: skip extension resolution and hand the command straight to this
MCP process (`zedext mcp --lsp "csharp-ls"`); it affects this process only and is not an
installation method.

## Debugging (DAP)

`zedext dap` has two entry points: `zedext dap <id>` only resolves the adapter launch command the
extension declares (starts no process), `zedext dap run` really runs one debug session. Neither is
an interactive debugging UI.

### Resolve the adapter command only: `zedext dap <id>`

`zedext dap` resolves the debug adapter the extension declares (`[debug_adapters.*]`, falling back
to file names under `debug_adapter_schemas/*.json`); **resolves only — starts no process, opens no
connection**.

```sh
zedext dap <id> --worktree <root> \
  [--adapter <name>] [--config '<json>'] [--adapter-path <exe>] [--json]
```

- `--adapter` defaults to the first adapter the extension declares;
- `--config` defaults to `{"request":"launch","program":"","args":[],"cwd":"<worktree>"}`;
- In `get-dap-binary` the extension **only honours** an adapter path given through
  `user-installed-path`; without it the extension downloads from GitHub (unsupported by the host).
  So the CLI by default looks the adapter name up on `PATH` once, or you pass `--adapter-path`
  explicitly;
- Failure to resolve is `dap_unavailable` (exit code 7); on success `--json` prints
  `{ command, arguments, envs, cwd, connection, requestArgs }`.

Example: the csharp extension declares `netcoredbg`; with it installed locally:

```sh
zedext dap csharp --worktree . --adapter netcoredbg --adapter-path ~/.local/bin/netcoredbg --json
```

### Run a debug session: `zedext dap run`

The use case is **one-shot batch**: set breakpoints → run to them → print the stack and locals →
exit, with the exit code saying whether there is a snapshot. It serves agent-style loops (edit code
→ run → stop at a breakpoint and look at variables → edit again), not a UI for stepping by hand:
sessions do not survive across commands, there is no continue / step-in / breakpoint add or remove.
For interactive debugging use nvim-dap; this plugin does not provide it.

#### Parameters

| argument | why it is needed |
|---|---|
| `--break <file>:<line>` | Breakpoints must all be given before the session starts (an adapter only allows setting them after the `initialized` event), and a run never adds breakpoints interactively; repeatable, relative paths resolve against `--worktree` |
| `--steps <N>` | After stopping at a breakpoint, step N times automatically before taking the snapshot, saving the "stop once, run again" loop; if the program ends within N steps that is a normal exit (`state: running`) |
| `--print <expression>` | The variables list is one level deep, so it cannot show results like `len(values)`; repeatable, each one is one REPL evaluation |
| `--adapter-cmd <command>` | Use an existing adapter directly: given this, no extension resolution happens and the extension need not be installed (the `zedext dap run <id>` path requires `zedext plugin install` first); split shell-style, paired quotes work |
| `--config <JSON>` | For `attach` or extra launch parameters (`cwd`, `args`, `env`…); the `request` field selects launch/attach, the other fields go to the adapter unchanged |
| `--program <path>` | Overrides `program` from `--config`; `launch` needs a program under debug, missing it is a usage error (exit code 2) |
| `--timeout <seconds>` | Total timeout of the whole session (default 30), kills the adapter when it fires; leave headroom for slow starters, and it is the agent-side anti-hang backstop |
| `--json` | Structured output that scripts/agents parse directly: `state` + `adapter` + `stop` / `stack` / `variables` / `prints` |

#### Example 1: text mode (stopped at a breakpoint)

Prepare a debuggable program and debugpy (`python -m venv <venv> && <venv>/bin/pip install debugpy`):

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
Adapter: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
Stopped at /tmp/dap-demo/sample.py:2 (breakpoint)
Stack:
  #0 add  /tmp/dap-demo/sample.py:2
  #1 main  /tmp/dap-demo/sample.py:9
  #2 <module>  /tmp/dap-demo/sample.py:13
Locals:
  a = 6 (int)
  b = 5 (int)
$ echo $?
10
```

Replace `$VENV` with your own venv path. Paths in the output are the absolute paths the adapter
reports.

#### Example 2: `--json` (same run, structured)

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

`stack` / `variables` appear only when `stopped`; `prints` appears only when `--print` is given.

#### Example 3: `--steps` + `--print` (step twice, then evaluate)

Stop at `sample.py:7` (where `values` is not assigned yet), step 2 times to line 9, then evaluate:

```console
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" \
    --program sample.py --break sample.py:7 --steps 2 \
    --print 'values' --print 'total' --print 'len(values)' --print 'values[9]' \
    --worktree .
Adapter: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
Stopped at /tmp/dap-demo/sample.py:9 (breakpoint)
Stack:
  #0 main  /tmp/dap-demo/sample.py:9
  #1 <module>  /tmp/dap-demo/sample.py:13
Locals:
  total = 6 (int)
  values = [1, 2, 3] (list)
values = [1, 2, 3] (list)
total = 6 (int)
len(values) = 3 (int)
values[9] = evaluation failed: Traceback (most recent call last):
  File "<string>", line 1, in <module>
  IndexError: list index out of range
(13)
$ echo $?
10
```

Two visible behaviours: `values` as a list only gets a one-line summary (elements are not
expanded); a failed evaluation of `values[9]` **does not affect** the exit code or the first three
prints — the error lands only on that entry (`prints[].error` in `--json`).

With no breakpoint, or `--steps` running the program to the end, there is no snapshot but it is not
an error:

```console
$ zedext dap run --adapter-cmd "$VENV/bin/python -m debugpy.adapter" --program sample.py --worktree .
Adapter: /home/dng/.cache/zedext-dap-probe/venv/bin/python -m debugpy.adapter
Program finished without stopping at a breakpoint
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

#### Exit codes

| code | meaning | what the agent should do |
|---|---|---|
| 0 | the program finished: ran to the end (`state: exited`) or `--steps` exhausted (`state: running`) | no snapshot to read; for variables add a breakpoint or raise `--steps` and rerun |
| 10 | still stopped at a breakpoint, `state: stopped` with stack and variables | read `stop` / `stack` / `variables` / `prints`, edit the code and rerun |
| 7 | adapter unavailable: the command won't start, the extension is not installed, the extension declares no `debug_adapters` | install the adapter or change `--adapter-cmd`; retrying the same command is pointless |
| 3 | timeout, or a bad protocol frame/response (the adapter answered `success: false`) | for a timeout raise `--timeout`; for protocol errors read "adapter stderr" at the end of stderr |
| 2 | bad arguments: `--break` is not `<file>:<line>`, `--config` is not a JSON object, `request` is not launch/attach, `program` is missing | fix the arguments and rerun |

#### Three semantics worth knowing

- **`--steps` runs first, `--print` after**: step N times with `next` to the new location, then take
  the snapshot and evaluate on that frame; so prints see the state after stepping.
- **`--print` expressions go to the adapter verbatim**: debugpy interprets them as Python, dlv as
  Go; the CLI does not translate or rewrite anything. A failed evaluation is not fatal: the error
  goes into `prints[].error` (text mode prints "evaluation failed: …"), the other prints and the
  exit code are unaffected.
- **`variables` is one level only**: the scope is picked from "name is `Locals`" → "`presentationHint`
  is `locals`" → "the first", and only that level's variables are listed: the value string is the
  adapter's summary (`[1, 2, 3]`), the `(list)` after it is DAP's `type` field; members are not
  expanded recursively — that keeps the output from growing from 2 KB to 8 KB.

#### How to make a language debuggable

| language | adapter | install | `--adapter-cmd` |
|---|---|---|---|
| C# | netcoredbg | unpack [netcoredbg releases](https://github.com/Samsung/netcoredbg/releases) into `PATH` | `netcoredbg --interpreter=vscode` |
| Rust / C / C++ | lldb-dap | ships with the LLVM toolchain (`lldb-dap`); or the `lldb-dap` bundled with the codelldb extension | `lldb-dap` |
| Go | dlv | `go install github.com/go-delve/delve/cmd/dlv@latest` | see below |
| Python | debugpy | `python -m venv <venv> && <venv>/bin/pip install debugpy` | `<venv>/bin/python -m debugpy.adapter` |

- The transport is **stdio only**: the adapter must exchange `Content-Length` frames on
  stdin/stdout. dlv's `dap` subcommand listens on a TCP port by default (not stdio), so
  `--adapter-cmd "dlv dap"` gets no frames and eventually times out; this release does not
  implement a TCP transport.
- Only debugpy has really been verified locally (1.8.22 / Python 3.14); the other three rows are
  each tool's documented usage and **have not been run here**.
- With `--adapter-cmd` given, the extension need not be installed. On the extension-resolution
  path (`zedext dap run <id>`), the extension requires the adapter to be on `PATH`
  (`worktree.which`) or declared in the extension schema; otherwise it falls back to downloading
  from GitHub, which the host does not support, ending in exit code 7.

#### Known limitations

- Sessions do not persist across commands: one `dap run` starts one adapter process and exits when
  done (after `disconnect` it closes stdin and kills it if it has not exited within 2 s). No
  continue, step-in, breakpoint add/remove, variable expansion — those need an interactive
  frontend.
- `zedext dap run <id>` without `--data-dir` falls back as described in "How `data_dir` is chosen":
  use the CLI default directory if it has `extensions/`, otherwise the plugin side
  `stdpath("data")/zedext` with a one-line stderr hint. On this machine the plugin side has csharp
  installed but not `netcoredbg`, so it fails at the adapter (not "extension not installed"):

  ```console
  $ zedext dap run csharp --program sample.py --worktree .
  Hint: no --data-dir given, using the Neovim-side extension directory /home/dng/.local/share/nvim/zedext (extensions installed by the plugin live here)
  Error: dap_unavailable: adapter netcoredbg unavailable: the extension requires the host to provide github.latest-github-release (not implemented in this release); no executable named netcoredbg found on PATH — put it on PATH or point --adapter-path at it
  You can also pick the debug adapter command directly with --adapter-cmd
  $ echo $?
  7
  ```
- After `--steps` the `stop.reason` is still **the reason of the first** stop (`breakpoint` in the
  example) and is not updated by stepping; `stop.file` / `stop.line` / `stack` are the current
  frame.

## Theme: Zed → Neovim colors

Maps `style.syntax` (39 tokens) and the `editor.*` UI colors of Zed theme JSON onto Neovim
highlights: classic syntax groups, treesitter captures (`@keyword` / `@function` / `@type` …), LSP
semantic groups (`@lsp.type.*`), base UI (`Normal` / `LineNr` / `Pmenu` / `Diagnostic*` …). Alpha in
`#rrggbbaa` is dropped (Neovim only understands `#rrggbb`); `font_style` italic / bold is carried
over.

Three levels (`setup({ colors = ... })`):

| value | behaviour |
|---|---|
| `"syntax"` (default) | Zed syntax / semantic colors only (`Keyword` / `String` / `Comment` / `@function` / `@lsp.type.*` …): the fg and bg of `Normal` / `NormalNC` / `NormalFloat` are never touched, so the terminal's own background and foreground survive |
| `false` | leaves the current colors completely alone |
| `true` | the whole Zed theme: clears existing highlights, writes the UI groups (including the `Normal` background) and follows the theme with `vim.o.background` |
| `"<theme name>"` | one specific Zed theme, behaves like `true` |

Picking light or dark: when `settings.json` sets `theme.mode` to `"light"` / `"dark"` that wins; for
`"system"` (or no `mode`) Neovim cannot see the OS appearance, so `$COLORFGBG` (xterm / konsole and
friends set it to `foreground;background`; a background index near 0 means dark) is used, then
`vim.o.background`, then dark. `:set background=light` triggers a re-apply through
`OptionSet background`, so following the system / terminal light-dark switch needs no restart.

Theme sources (`lua/zedext/colors.lua`):

- `<zed_data>/extensions/installed/*/themes/*.json` (default `~/.local/share/zed`);
- `<config_dir>/themes/*.json` and `<config_dir>/settings.json` (default `~/.config/zed`).

Discovery results are cached in `stdpath('cache')/zedext/themes-index.json`: each theme file
contributes only its `name / appearance / index`, keyed by mtime / size, so later startups do not
parse theme files at all. Editing, adding or removing a theme file rebuilds its entry, and deleting
the cache file forces a full rescan. Theme bodies are never cached; applying a theme reads the
original file.

Usage:

```lua
require("zedext").setup({})                                 -- default: syntax colors only, terminal colors kept
require("zedext").setup({ colors = false })                 -- leave colors completely alone
require("zedext").setup({ colors = true })                  -- the whole Zed theme (background included)
require("zedext").setup({ colors = "LazyVim Moon" })        -- one specific Zed theme
require("zedext").setup({ colors = {                         -- table form: override directories
  theme = "syntax",
  zed_data = "/mnt/data/zed",
  config_dir = "/mnt/config/zed",
} })
```

```vim
:ZedExt colors                 " list all themes in a floating window, pick to apply (whole theme)
:ZedExt colors LazyVim Moon    " apply directly
```

In whole-theme mode, `vim.g.colors_name = the theme name lowercased with hyphens` (e.g.
`lazyvim-moon`) and a `ColorScheme` event is broadcast; `"syntax"` sets neither and never runs
`highlight clear`, so your current colorscheme stays in place. When no Zed theme can be read (no Zed
installed, no theme in `settings.json`) it quietly keeps the current colors and emits at most one
info. The plugin does not take over treesitter: Neovim 0.12 turns treesitter highlighting off by
default, enable it in your own config.

## Keymaps

`setup()` creates three default keymaps (all with `desc`):

| key | effect |
|---|---|
| `<leader>zx` | install window (categories / type-to-filter / installed filter) |
| `<leader>zr` | clear the resolution cache |
| `<leader>zh` | `:checkhealth zedext` |

When LSP attaches to a buffer it adds seven buffer-local mappings:

| key | effect |
|---|---|
| `gd` | go to definition (floating list when there are several) |
| `gD` | go to declaration (floating list when there are several) |
| `K` | hover docs |
| `gl` | diagnostics floating window |
| `<C-s>` | function signature |
| `gra` | code actions (floating window, Chinese annotations) |
| `grr` | references list (floating window) |

- An existing mapping with the same name is skipped (`K` is usually mapped by Neovim itself); but
  `gra` / `grr` are Neovim built-in default mappings, so the built-ins are overridden by the
  plugin while ones the user `set` are kept.
- When a focusable floating window (`K` / `gl`) appears, the plugin adds buffer-local
  `<Esc>` / `q` / `<C-c>` to the buffer current at that moment; with no floating window it passes
  them through unchanged.
- Turn off the whole group: `setup({ keymaps = { lsp = false } })`;
- Touch only references / code actions:

```lua
setup({ keymaps = { lsp = { references = false } } })       -- unbind grr
setup({ keymaps = { lsp = { references = "gr" } } })        -- rebind (gr is a prefix, needs timeoutlen)
setup({ keymaps = { lsp = { code_action = false } } })      -- unbind gra
setup({ keymaps = { lsp = { code_action = "ga" } } })       -- rebind gra
```

- Turn off everything: `setup({ keymaps = false })`; change one entry:

```lua
setup({ keymaps = { ["<leader>zx"] = { rhs = "<cmd>ZedExt<cr>", desc = "..." } } })
```

Keymaps are only created in `setup()` and repeated calls are idempotent; `plugin/zedext.lua` never
overrides user mappings when it loads.

### Keys inside the install window

In the window opened by `:ZedExt` (or `<leader>zx`) every mapping is buffer-local
(`maparg(..., true).buffer == 1`):

| key | effect |
|---|---|
| `<Tab>` | cycle category: `language` → `dap` → `snippets` |
| `1` `2` `3` | jump to a category (in list mode) |
| type directly | live filter: matches `id` or `name`, substring, case-insensitive; `<BS>` deletes |
| `<C-e>` | three-state installed filter: all → installed only → not installed only (shown in the status line) |
| `<C-n>` / `<C-p>` (or `↑` / `↓`) | move the selection |
| `<CR>` | not installed: install and refresh that row; installed: action menu (enable / disable / update) |
| `<Esc>` | leave the input line, back to list mode |
| `<Esc>` / `q` (list mode) | close the window |
| `(none)` | placeholder text when the category has no entries |

> The installed filter is `<C-e>`, not `<C-i>`: `<C-i>` and `<Tab>` are the same key code (0x09) in a
> terminal, so one cannot bind two different actions to them.

Rows are colored by status: installed green (`ZedExtInstalled`), unavailable red (`ZedExtUnavailable`,
i.e. `incompatible` / `broken`), install-me yellow (`ZedExtPending`, not installed and `parsable`); the
three groups link to `DiagnosticOk` / `DiagnosticError` / `DiagnosticWarn` by default and can be
overridden. Catalog data comes from
`zedext plugin catalog --json`; when the CLI is too old for that command the window falls back to
`plugin list --json`, the categories shrink to `language`, and installed state is read from
`data_dir/extensions/<id>`.

### References list, go to definition, and code actions

- `gd` / `gD`: go to definition / declaration. A single result jumps straight there (`<C-o>` brings
  you back, no window opens); multiple results open the floating list instead of the quickfix window
  Neovim's built-in opens at the bottom. With no result it notifies "no definition / declaration
  found" and says to wait for indexing or check `:LspInfo`.
- `grr`: references / calls of the symbol under the cursor, each line `relative/path:line: code`,
  definitions first, the rest sorted by file → line number; `↑`/`↓` (or `<C-n>`/`<C-p>`) move,
  `<CR>` jumps and closes, `<Esc>`/`<C-c>`/`q` closes. With no LSP client or no references it only
  notifies instead of opening an empty window.
- Location lists (`gd` / `gD` / `grr`) show a preview: moving through the entries shows ten lines
  around the target line on the right (terminals with at least 100 columns) or below the list, with
  the current line highlighted; on a very small terminal you only get the list, without an error.
  In the list `<CR>` jumps, `<C-v>` opens a vertical split, `<C-x>` a horizontal split.
- `gra`: list of code actions, each line `Chinese annotation (the server's English name)`; disabled
  actions are marked "(unavailable)". Execution (apply / resolve / disabled) goes entirely through
  Neovim's original logic; the dictionary lives in `lua/zedext/code_action.lua`, you can extend or
  trim it yourself.

## Auto-enable

`setup()` installs a `FileType` autocmd by default: when a file opens it resolves and enables installed
extensions **whose status is `parsable`** by the `filetypes` they declare, so startup no longer spawns
everything. Each extension is resolved at most once per session (success and failure are both
recorded), a failure is reported only once; filetypes no extension claims (`text` / `markdown` …)
spawn no child process at all, and `language-only` / `broken` extensions are never auto-enabled. After
installing an LSP, `:ZedExt refresh` (or `<leader>zr`) resets the failure records and retries.

A filetype already claimed by a `native` preset (the preset is `enabled`, or you configured a
same-named client yourself in `vim.lsp.config`) never takes the extension path: one client per
filetype, and no more "needs an automatic LSP download" red text. A `native` preset with status
`enabled` claims its filetype even if the executable is missing, so the extension path no longer runs.

Disable with `setup({ auto_enable = false })`; manual `:ZedExt` enable / disable still works.

`enable(id)` immediately attaches to already-open matching buffers, no `:e` needed. `root_dir`
searches upward from the buffer for `.git` / `Cargo.toml` / `composer.json` / `Gemfile` /
`package.json`, falls back to the file's own directory, and finally to cwd.

## Native presets

Auto-enable only translates Zed extensions. Go / Rust / TypeScript and the like are Zed built-in
languages with no marketplace extension; the plugin ships a separate built-in preset table
(`lua/zedext/native.lua`) that is **on by default**: every preset is registered and enabled, missing
dependencies are not intercepted (they are handled by Neovim / the language server), and a client you
already configured yourself is never overwritten:

| client | command | filetypes |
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
| `basedpyright` | `basedpyright-langserver --stdio` (first installed wins; the former when neither is) | `python` |
| `tailwindcss` | `tailwindcss-language-server --stdio` | `astro` / `css` / `eruby` / `heex` / `html` / `javascript` / `javascriptreact` / `php` / `svelte` / `typescript` / `typescriptreact` / `vue` |

```lua
setup({})                                                 -- default: all presets
setup({ native = false })                                 -- turn them all off
setup({ native = { go = true, rust = false } })           -- pick by language / client name
setup({ native = { gopls = { cmd = { "/opt/gopls" } } } }) -- override fields such as the command
```

With `native` on, every preset gets `vim.lsp.config` + `vim.lsp.enable`; missing executables /
dependencies / failed initialization are not intercepted and are handled by Neovim / the language
server itself. A same-named client you already configured is never overwritten. `basedpyright` takes
candidate commands: `basedpyright-langserver` and `pyright-langserver` are tried in that order and the
first installed one wins (with neither installed the former is used and still enabled, so Neovim
handles it). Install: `clangd` from your distribution's package manager (`apt install clangd` /
`brew install llvm`), `bash-language-server` / `basedpyright` (or `pyright`) from npm.
`:checkhealth zedext` shows the result on its `native=` line (enabled / your own config); `:ZedExt info`
does the same per buffer.

- `tailwindcss` only attaches when the project **actually uses** it: a root
  `tailwind.config.{js,cjs,mjs,ts}`, or `tailwindcss` in the root `package.json`'s `dependencies` /
  `devDependencies`. Projects without that signal (plain TS / JS / Vue projects included) never start
  it (otherwise `gd` picks up the unrelated tailwindcss client and reports no definition support).
- `scss` / `sass` (indented syntax) goes to `some_sass`: Zed's scss extension declares two
  servers, and the default one (`scss-lsp`) actually wraps `vscode-css-language-server`; the second
  (`some-sass-lsp`) is the real some-sass server. Install it with
  `npm i -g some-sass-language-server`; `.css` / `.less` stay on `cssls`. The preset ships
  `settings = { somesass = {} }`: the server asks for that configuration during initialization,
  and when Neovim answers null for an unconfigured section it skips the workspace scan, leaving
  cross-file jumps (`gd` / `grr`) to variables and mixins via `@use` / `@forward` empty.
- `vue_ls` / `ts_ls` missing `typescript` (tsdk) is no longer intercepted up front: when no tsdk is
  resolved the plugin injects neither tsdk nor `fallbackPath` and still enables the preset, leaving
  the error to the language server itself (e.g. TypeScript 7's
  `Could not find a valid TypeScript installation...`); the `native=` line of `:checkhealth zedext`
  and `:ZedExt info` remain the full list (enabled / your own config).

`tailwindcss` is the Tailwind support Zed ships built in (a built-in adapter, not an extension): the
plugin does not install the LSP for you (install it with `npm i -g @tailwindcss/language-server`);
without it the preset is still registered and enabled, and Neovim handles the failure. It only attaches
to a buffer when the project actually uses tailwind (signal
above). It is an add-on server that runs alongside that language's own LSP (`.vue` gets `vue_ls` and
this one at once), so it never takes over a filetype: `.php` still goes through the `zedext-php`
extension.

`vue_ls` additionally requires typescript installed here: during `initialize` it reads
`initializationOptions.typescript.tsdk` **unconditionally**. The plugin searches upward from the
current buffer / cwd for `node_modules/typescript`, then upward from the `vue-language-server`
directory; when found the tsdk is injected, and when neither has it the preset is still enabled with
nothing injected so the server reports the initialization error itself. An explicit
`native = { vue_ls = { init_options = { typescript = { tsdk = "..." } } } }` wins.

`ts_ls` works the same way: `typescript-language-server` throws
`Could not find a valid TypeScript installation...` during `initialize` when it cannot find a
typescript install. The plugin resolves tsdk in the same order and writes it into
`initializationOptions.tsserver.fallbackPath` (a project-provided typescript still wins); when none
is found nothing is injected and the preset is still enabled, so the server reports the error itself
(the plugin neither intercepts it nor supplies an install hint). An explicit
`native = { ts_ls = { init_options = { tsserver = { path = "..." } } } }` (or `fallbackPath`) wins.

`vue_ls` also gets `init_options.vue.hybridMode = false`: with its default `true` the server hands
`<script>` TypeScript features to a client-side tsserver (in VS Code, `@vue/typescript-plugin`);
Neovim has no such mechanism, so hover / `gd` / `grr` silently come back empty. To switch it back,
write `native = { vue_ls = { init_options = { vue = { hybridMode = true } } } }` yourself.

## Git gutter (on by default)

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

## Completion (on by default)

LSP candidates used to stop at the "data layer": `vim.lsp.completion.enable` was never called and
0.12's `'autocomplete'` defaults off, so typing popped nothing. `setup()` now wires it up itself
(`lua/zedext/completion.lua`):

- **0.12**: turn on `'autocomplete'`, append the missing
  `menu` / `menuone` / `noselect` / `popup` to `'completeopt'`, append `o` to `'complete'` so every
  character asks omnifunc once — **typing ordinary letters pops up**, the candidate window floats at
  the cursor, no leading `.` needed.
- **0.11**: there is no `'autocomplete'` (writing it gives `E539` / `Unknown option`), so it only
  pops on the server's `triggerCharacters`; gopls only triggers on `.`, so **on 0.11 it is still
  "dot to pop"**.
- The three trigger options (`'autocomplete'` / `'complete'` / `'completeopt'`) are set **only on
  buffers with an attached LSP** (global-local / buffer-local) and the global values stay untouched:
  a global `'autocomplete'` made typing in the `:ZedExt` install window pop candidates taken from the
  buffer text; `disable()` clears those buffer-local values again.
- The install window and the built-in picker (both accept typing) switch completion off themselves
  (`'complete'` / `'completeopt'` empty, `'autocomplete'` off), so no future global trigger leaks in.
- Both versions call `vim.lsp.completion.enable(true, client.id, bufnr,
  { autotrigger = true })` on `LspAttach`: snippets expand and `textEdit` / `command` run only when
  accepted with `<C-y>`.
- Only **missing entries are appended**, your existing values are never overwritten; `omnifunc` /
  `completefunc` are left alone (0.12 sets them itself to `v:lua.vim.lsp.omnifunc` on attach).

Usage: type to get candidates → `<C-n>` / `<C-p>` to move up/down → `<C-y>` to accept (`<CR>` does
not work, built-in completion only accepts `<C-y>`); `<C-e>` closes the popup and you keep typing.

- Turn off: `setup({ completion = false })`; the three options `'autocomplete'` / `'completeopt'` /
  `'complete'` and the autocmd are all left alone.
- With **nvim-cmp** or **blink.cmp** installed it steps aside: if `vim.fn.exists(":CmpStatus") == 2`
  or `require("blink.cmp")` succeeds it skips taking over and reports it once (INFO, not repeated by
  later `setup()` calls); for lazy.nvim setups that load at `InsertEnter`, it checks again on the first
  insert-mode entry and restores the options it changed once it detects one.

## Snippets (on by default)

Once an extension that ships snippets is installed (`plugin list --json` exposes the absolute file
paths under `snippets`), the plugin reads those VSCode-style files
(`{ "<name>": { prefix, body, description } }`) and maps their **file-name stem (a Zed language
name)** to Neovim filetypes:

| stem (Zed language name) | filetype |
|---|---|
| `vue.js` | `vue` |
| `typescript` | `typescript` / `typescriptreact` |
| `javascript` | `javascript` / `javascriptreact` |
| `shell script` | `sh` |
| `c++` | `cpp` |
| `c#` | `cs` |

A stem not listed above matches only when it equals the filetype (`go.json` → `go`).

- In insert mode `<Tab>` expands only when the word right before the cursor is **exactly** a
  `prefix` (the typed word is removed first); otherwise it returns the original `<Tab>` and never
  steals the key while the completion popup is open (`pumvisible()` non-zero).
- A buffer-local mapping is created only in buffers that actually have usable snippets; snippets
  are cached per filetype, so typing never spawns the CLI. Installing an extension clears the cache,
  so reopening the file is enough.
- `:ZedExt snippets` lists the current buffer's entries (`prefix  name — description`) and expands
  the one you pick; with no entries it tells you to install an extension that ships snippets.
- Broken files / entries are skipped silently (extension code is not written by the user).
- Turn it off: `setup({ snippets = false })`; change the key:
  `setup({ snippets = { keys = { expand = "<C-j>" } } })`.

## Inline blame and the changed-files list

Display only — there is no stage / commit / checkout / stash entry point of any kind.

- **Inline blame**: wherever the cursor sits, the end of that line (`virt_text_pos="eol"`) shows
  `author · 3 days ago`; the highlight group `ZedextGitBlame` links to `Comment` by default.
  Relative-time buckets: just now / N minutes ago / N hours ago / N days ago / N months ago /
  N years ago — the same as Zed's `inline_blame.date_style = "relative"`.
- **300 ms debounce**: Zed's `inline_blame.delay_ms` defaults to 0, but we pin it to 300 ms so
  moving the cursor one cell never forks a `git blame`. That is one deliberate difference from Zed.
- Switch it off: `setup({ git = { inline_blame = false } })` turns off blame only (the change
  markers behind `git.gutter` stay); `setup({ git = false })` turns the change markers off too.
  While off there are no extmarks and no autocmds.
- Outside a repository, or for an untracked file: skipped silently, with no notification.
- **`:ZedExt git status`** lists changed files through the same picker backends as `gd` / the
  reference list (telescope / fzf-lua / snacks / built-in float), one entry per file, `mark  path`:

  | Mark | Meaning |
  |---|---|
  | `M` | modified |
  | `A` | added |
  | `D` | deleted |
  | `R` | renamed |
  | `U` | conflicted |
  | `?` | untracked |

  Staged entries carry a trailing `(staged)`. `<CR>` opens the file; on the built-in float
  `<C-v>` / `<C-x>` open it in a vertical / horizontal split (telescope / fzf-lua / snacks use
  their own split keys).
- **`git_branch()`**: `require("zedext").git_branch()` returns the current branch name, the
  7-character short sha on a detached HEAD, and `nil` outside a repository. lualine example:

```lua
require("lualine").setup({
  sections = { lualine_b = { function() return require("zedext").git_branch() or "" end } },
})
```

## Looking at git changes: `]c`/`[c`, expanded old lines, `:ZedExt git diff`

Read-only: nothing is staged, committed, or otherwise modified.

- `]c` / `[c`: jump to the next / previous change (buffer-local, bound only in buffers inside a git
  repository; files outside one get no mapping). When the cursor sits inside a change, `]c` goes to the
  next one instead of back to its start; at the last change it stays put instead of wrapping.
- `<leader>zp`: expand / collapse the old lines of the change under the cursor — the `HEAD` side is shown
  as virtual lines prefixed `- ` with the `DiffDelete` colour above the changed block, without touching
  real lines or `modifiable`; a pure addition has no old lines so the key does nothing, and the expansion
  survives edits by matching the change start line. A pure deletion has no new-side line, so `]c` / `[c` and `<leader>zp` both use the line the
  marker sits on, and the old lines go right below it (after the end when it is the last line).
- `<leader>zg` (or `:ZedExt git diff [path]`): a read-only `diff` buffer with the current file (or the
  given path) against `HEAD`, line for line what `git diff -- <path>` prints.

```lua
setup({
  keymaps = {
    hunks = { next_hunk = "]c", prev_hunk = "[c" }, -- false disables the pair, or name other keys
    ["<leader>zp"] = false,                        -- a single false leaves it unbound
  },
})
```

The data layer and the gutter signs live in the "git change markers" section; both actions only have
content inside a repository and for tracked files.

## Pull diagnostics

Some LSPs only do pull diagnostics (e.g. `csharp-ls`): the server dynamically registers
`textDocument/diagnostic`, and once the client advertises that capability it no longer pushes; but
Neovim clients advertise the capability without accepting dynamic registration, so
`server_capabilities` has no `diagnosticProvider` — the result is neither push nor pull.

The plugin adds a channel: for extensions listed in `diagnostics.pull`, after attach it sends
`textDocument/diagnostic` proactively through the low-level `client:request` (which skips
capability checks) and hands the report to `vim.lsp.diagnostic.on_diagnostic`. Triggers: after
`$/progress` reports end, after `BufWritePost` / `TextChanged` (500 ms debounce), and once right
after attach (empty cold-start reports are re-pulled with a 2 s bound, at most 6 times), carrying
`previousResultId`.

Empty by default, so push-style servers (taplo / intelephense / ruby-lsp) are not pulled extra.
csharp must be enabled explicitly:

```lua
require("zedext").setup({ diagnostics = { pull = { "csharp" } } })
```

## Lua API

```lua
local zedext = require("zedext")
zedext.install(id)                 -- install / update an extension
zedext.enable(id, { settings })    -- resolve and write vim.lsp.config("zedext-<id>")
zedext.disable(id)                 -- disable
zedext.list_extensions()           -- installed extension array
zedext.resolve(id, worktree)       -- host resolution result
zedext.refresh()                   -- clear the resolve cache
zedext.explain_error(err, ext)     -- turn host errors into plain language
zedext.git_branch()                -- branch name / short sha when detached / nil outside a repo
require("zedext.picker").select(items, opts, on_choice) -- pick any list with the same picker
```

`resolve` returns on success:

```lua
{ id, command, args, env = {{k, v}, ...}, init_options,
  workspace_configuration, abi, extension = { id, version } }
```

`enable()` assembles `cmd = {command, args...}`, turns `env` into a map, maps
`workspace_configuration` onto `settings` (user-supplied `settings` are deep-merged over it). The
`settings` given to `enable` are also passed to `resolve` as `--settings`; the extension's
`get-settings` reads them in Zed's `LspSettings` shape.

## CLI cheatsheet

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

`--settings` accepts inline JSON or `@<file path>`. Exit codes:

| code | meaning |
|---|---|
| 0 | success |
| 2 | usage error / unsupported manifest |
| 3 | ABI unsupported / wasm instantiation or call failed |
| 4 | download, sha256 verification or unpack failed / extension not installed |
| 5 | the extension asks the host to download the LSP (not supported in v1) |
| 6 | the LSP command does not resolve (neither the extension dir nor `PATH`) |
| 7 | debug adapter could not be resolved |
| 10 | `zedext dap run` ended while still stopped at a breakpoint (snapshot available) |

## Troubleshooting

- **`requires_download` (exit code 5)**: the extension asks the host to download the LSP or other
  files for it; not implemented in this release. Install the `needs_lsp_binary` into `PATH`
  yourself, then `:ZedExt refresh`; if the extension puts the download on its required path (e.g.
  `lua` 0.1.11), changing versions doesn't help either and `plugin list` keeps showing `broken`.
- **`lsp_missing` (exit code 6)**: `command` does not resolve to an executable — a relative path is not
  in the extension install dir and its basename is not on `PATH` either (the order is in the `plugin check`
  section). Install it as the hint says and retry; the `local` column of `zedext plugin list` shows the
  resolution result directly.
- **`unsupported_abi` (exit code 3)**: the ABI the extension declares is outside `0.6.0–0.7.0`.
- **sha256 mismatch (exit code 4)**: the download was truncated or rewritten by a proxy; delete
  that extension directory and install again.
- **`zedext` says the extension is not installed while the plugin has it**: the CLI default
  directory `~/.local/share/zedext` is checked first, and if it has `extensions/` there is no
  fallback to the plugin side. Either delete that old directory or pass
  `--data-dir ~/.local/share/nvim/zedext` explicitly; on fallback stderr tells you which directory
  was used.
- **Replacing the extension directory changes nothing**: the status is recomputed every time, but the
  `resolve` result is cached inside the plugin process; after touching an extension directory run
  `:ZedExt refresh` (or `<leader>zr`) once.
- **csharp has no diagnostics**: it uses pull by default, needs
  `setup({ diagnostics = { pull = { "csharp" } } })`; and the project must contain a `.csproj` /
  `.sln`, a single `.cs` file won't work.
- **Opening a file does nothing**: run `:ZedExt info` first to see the current filetype, the
  matched extension and attached clients, then `:checkhealth zedext` for the CLI, `data_dir` and
  required LSPs.
- **Clashes with nvim-lspconfig**: by default it only `warn`s and does not overwrite; use
  `conflict = "force"` to force overwrite.

## Host boundaries

- Only extensions declaring ABI `0.6.0–0.7.0` are supported (0.0.x and 0.8.0 are rejected
  outright);
- Only "LSP already on `PATH`" is supported: extensions that ask for automatic download return
  `requires_download`;
- Does not download LSPs; does not run grammars (Zed archives contain tree-sitter wasm); does not
  use nodejs-wrapped extensions; does not use context servers / slash commands; DAP's `dap <id>`
  only resolves the launch command, `dap run` starts one adapter process per debug session and
  exits when done — nothing stays resident;
- Does not read Zed's own settings files; settings only echo back the JSON the user passed
  (`resolve --settings` / `enable(id, { settings = … })`).
