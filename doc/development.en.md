# neovim-zedext developer documentation

[中文](development.md) · [English](development.en.md)

For people who want to change this repository: directory layout, how an extension is executed,
wiring up a new extension, testing, the debug module, releases, and the rules for making
changes.
Installation and day-to-day use are covered by [user-guide.en.md](user-guide.en.md).

## 1. Project layout

Cargo workspace (`Cargo.toml`: edition 2024, `rust-version = "1.85"`):

| Path | Role |
|---|---|
| `crates/cli` | the `zedext` binary (package name `zedext-cli`), subcommands `plugin` / `resolve` / `mcp` / `dap`; entry point `crates/cli/src/main.rs`, command implementations in `crates/cli/src/commands.rs`, MCP in `crates/cli/src/mcp/`, DAP in `crates/cli/src/dap/` (`mod.rs` orchestrates, `client.rs` handles transport and the state machine) |
| `crates/host` | `zedext-host`: the wasmtime component host and the Zed ABI bindings; `crates/host/src/bindings.rs` generates the bindings, `crates/host/src/lib.rs` instantiates and resolves, `crates/host/src/state.rs` implements the host imports, `crates/host/src/abi.rs` reads the `zed:api-version` custom section |
| `crates/registry` | `zedext-registry`: reading and judging the installed manifest (`manifest.rs`), the marketplace catalog cache (`catalog.rs`, `https://api.zed.dev/extensions?max_schema_version=1`), download (`download.rs`, `https://api.zed.dev/extensions/<id>/download`), unpack (`unpack.rs`) |
| `crates/host/wit/` | WIT copied from Zed's `crates/extension_api/wit/since_v0.6.0/` (Apache-2.0, see `LICENSE-APACHE` in the same directory); `extension.wit` defines `world extension` |
| `lua/zedext/` | the Neovim plugin: `init.lua` (setup / resolve / enable), `config.lua` (defaults), `completion.lua` (typing completion), `list.lua`, `picker.lua`, `colors.lua`, `diagnostics.lua`, `health.lua`, and so on |
| `plugin/zedext.lua` | plugin entry point: defines the `:ZedExt` command and dispatches `refresh` / `info` / `colors` into `lua/zedext/` |
| `tests/lua/` | Lua headless tests: hand-written runner `run.lua`, fixtures `fake-zedext` and `fake-lsp.js`, `e2e-*.lua` |
| `.github/workflows/` | `ci.yml` (one Rust job and one Lua job) and `release.yml` (release on `v*` tags) |
| `doc/` | this file and the user documentation `user-guide.md`; `zedext.txt` is only the index page for `:h zedext` |

Dependency boundary on the Rust side: `crates/host` does not depend on `crates/registry`; the CLI
reads the `extension.toml` in the install directory and passes the extension metadata in as a
`ResolveRequest` (`crates/host/src/lib.rs:24-38`).

## 2. How an extension is executed

The full chain behind a single `zedext resolve <id> --worktree <root>`:

1. **Bindings**: `crates/host/src/bindings.rs` generates the component bindings with
   `wasmtime::component::bindgen!` (`path: "wit"`, `world: "extension"`); the three resources
   `worktree` / `project` / `key-value-store` map to `crate::state::*State`. There is only one copy
   of the WIT (Zed's `since_v0.6.0`), so the host supports ABI `0.6.0–0.7.0` only
   (`SUPPORTED_WORLDS`, `crates/host/src/lib.rs:212-213`).
2. **ABI verification**: `crates/host/src/abi.rs` recursively scans for the `zed:api-version` wasm
   custom section (6 bytes: major, minor and patch, each a big-endian `u16`); anything outside the
   supported range returns `unsupported_abi` and the CLI exits with code 3.
3. **Instantiation**: `instantiate_extension()` (`crates/host/src/lib.rs:366-437`) reads the wasm,
   builds an `Engine` (epoch interruption, 5 s timeout by default), wires in WASI p2 and the host
   linker, sets `PWD` to the extension directory, mounts that directory read-only, and finally calls
   the extension's exported `init-extension`.
4. **Calling the exports**: `resolve_extension()` (`crates/host/src/lib.rs:246-301`) calls
   `language_server_command`, `language_server_initialization_options` and
   `language_server_workspace_configuration` in turn and builds a `ResolvedConfig`
   (`crates/host/src/lib.rs:41-58`): `command` / `args` / `env` (an ordered `[k,v]` list) /
   `init_options` / `workspace_configuration` / `abi` / `extension{id,version}`.
   `command` is verified for availability: an absolute path is checked as a file, a bare name is
   looked up in `PATH`; not found means `lsp_missing` (exit code 6).
5. **Translation into Neovim configuration**: on the Lua side `M.enable()`
   (`lua/zedext/init.lua:319-392`) turns the result into `vim.lsp.config("zedext-<id>", ...)`:
   `cmd = {command, args...}`, the `env` list becomes a map, `init_options` is passed through,
   `workspace_configuration` serves as the base that user `settings` are deep-merged into; then it
   calls `vim.lsp.enable(name)` and manually triggers `FileType` for buffers that are already open
   and match the filetype (`attach_open_buffers`, `lua/zedext/init.lua:294-306`).

**Host imports that are implemented** (`crates/host/src/state.rs`):

- `worktree`: `id`, `root-path`, `read-text-file` (confined to the worktree to prevent directory
  traversal), `which`, `shell-env`;
- `project`: `worktree-ids`;
- `key-value-store`: `insert` (an in-memory table);
- `get-settings` (turns the user's JSON into the Zed `LspSettings` shape),
  `set-language-server-installation-status` (logs only), `platform.current-platform`;
- `dap.resolve-tcp-template` (fills in defaults only, opens no connection).

**Host imports that are not implemented and return `unsupported host import: <name>`**:
`download-file`, `make-file-executable`, `process.run-command`, `github.*`, `http-client.*`,
`nodejs.*`. When an extension throws that string back, `map_extension_error()`
(`crates/host/src/lib.rs:459-471`) recognises it as `requires_download`, and the CLI exits with
code 5. Note that if the extension catches the error itself and falls back (the ruby extension, for
example, first tries `process.run-command` and then switches to `worktree.which`), resolution can
still succeed.

The `lsp` / `common` / `context-server` / `slash-command` host traits are empty implementations:
they only require the types to exist, and this version provides no actual capability.

## 3. Wiring up a new extension (there is no allowlist any more)

Installing an extension no longer registers anything in this repository: `zedext plugin install <id>`
installs the latest marketplace version, and the status is computed from the `extension.toml` in the
install directory (the rules are in the README's "Status derivation"). The repository only provides the
resolution and judgement logic; all metadata comes from the extension package:

| Source | Use |
|---|---|
| `[lib] version` in `extension.toml` | the wasm ABI (`crates/host/src/abi.rs` checks it again); outside `0.6.0–0.7.0` means `broken` |
| `[language_servers.<name>]` | the default server is the first one whose `opt_in_languages` is empty, and its key becomes the `needs LSP` column of `plugin list` |
| `path_suffixes` in `languages/*/config.toml` | synthesized into Neovim filetypes (`filetypes_from_manifest`); auto-enable matches on these values |
| `wasm_api_version` of a catalog entry | the three catalog states (`parsable` / `incompatible` / `no-wasm`), because a catalog entry may not be installed and has no readable manifest |

To make a new extension actually usable, walk this once:

1. `zedext plugin install <id> --data-dir /tmp/zedext-probe`: it unpacks into
   `<data-dir>/extensions/<id>/<version>/` and prints the measured sha256; to pin a version, write that
   value down and pass `--sha256 <hex>` next time so it verifies for you;
2. with the LSP installed run `zedext plugin check <id> --data-dir /tmp/zedext-probe`; in `plugin list`
   the `status` should be `parsable` and the `local` column should show an absolute path — otherwise work
   through the three `broken` causes one by one;
3. exercise the real LSP loop with `tests/lua/e2e-admission*.lua` (see section 4), adding a new script
   for a new extension by following the existing ones;
4. once it passes, append the evidence to the README's "Measured records" — that is a record, not a gate,
   and **never branch on an id in code**.

When an extension puts the download or an external process on its required path (`download-file`,
`github.*`, `process.run-command`), this host answers `unsupported host import` and `resolve` reports
`requires_download` (exit code 5); such an extension has to wait for that import, see section 2.

## 4. Testing strategy

### Rust: `cargo test --workspace`

Covers the unit and integration tests of all three crates:

- `crates/cli/tests/plugin_cli.rs`, `crates/cli/tests/mcp_stdio.rs`: CLI parsing, `plugin list` status and JSON fields, MCP framing;
- `crates/cli/src/dap/`: fake adapters exercise both `initialized` orders, `--adapter-cmd` splitting, breakpoint grouping, `--config` parsing, exit code mapping;
- `crates/host/tests/abi_rejection.rs`: builds a minimal wasm declaring `0.0.6` and asserts that it is rejected;
- `crates/host/tests/real_extensions.rs`: runs real wasm from extensions installed locally; without `ZEDEXT_TEST_DATA_DIR` or when the extensions are missing the whole group is skipped, so it also runs in CI without network;
- `crates/registry`: `extension.toml` parsing, default server selection, status derivation and the catalog cache (`manifest.rs` / `catalog.rs`).

Measured locally (2026-12-07, repository root at `6daca37`; documentation changes do not affect the
tests):

```console
$ cargo test --workspace
...
test result: ok. 52 passed; 0 failed; 0 ignored; ...  # zedext-cli unit tests (incl. dap / plugin list / catalog)
test result: ok. 8 passed; 0 failed; ...              # dap_run
test result: ok. 6 passed; 0 failed; ...              # mcp_stdio
test result: ok. 4 passed; 0 failed; ...              # plugin_cli (manifest fixtures in a temp data dir)
test result: ok. 25 passed; 0 failed; ...             # zedext-host unit tests
test result: ok. 1 passed; 0 failed; ...              # abi_rejection
test result: ok. 1 passed; 0 failed; ...              # real_extensions (no data dir, skipped internally)
test result: ok. 22 passed; 0 failed; ...             # zedext-registry (manifest / catalog)
```

8 test targets, 119 tests passing.

### Lua: `tests/lua/run.lua` (hand-written runner, no plenary/busted)

```sh
nvim --headless -u NONE -l tests/lua/run.lua
```

It must be run from the **repository root** (the script locates its fixtures with
`vim.fn.getcwd()`, `tests/lua/run.lua:6`). The runner has a single `check(name, cond, detail)`:
success prints `ok - ...`, failure prints `not ok - ...`, and the run ends with `PASSED` and exit
code 0, or with a `FAILED` summary and `os.exit(1)`. It covers list rendering, the install failure
message, resolved → `vim.lsp.config` mapping, settings pass-through and deep merge, default keymaps,
enable taking effect on already-open buffers, the conflict warning, `enabled.json`, `refresh`, the
picker backends and the built-in floating window, colors, the typing completion wiring and backing
off to other plugins, install not freezing the editor (counting `vim.defer_fn` calls and checking
callback ordering), and invalidation of the resolve cache after install.

Fixtures:

- `tests/lua/fake-zedext`: a fake CLI that speaks the same protocol as the real one; it replaces the
  real binary via `setup({ bin = fake })`. Scenarios come from environment variables:
  `FAKE_RESOLVE_ERROR` (`requires_download` / `unsupported_abi` / `lsp_missing` / `host_failed`),
  `FAKE_RESOLVE_COMMAND`, `FAKE_SETTINGS_LOG`, `FAKE_CALL_LOG`, `FAKE_LIST_JSON`,
  `FAKE_INSTALL_SLEEP` (makes install sleep for a few seconds to verify the asynchronous path);
- `tests/lua/fake-lsp.js`: a minimal LSP written in Node (it only handles initialize / initialized /
  shutdown / exit and answers every other request with `null`); the runner generates a shell wrapper
  in a temporary directory and hands that to Neovim, which verifies attaching to a real process and
  that nothing is left behind on exit.

Measured locally: all 182 checks ok on Neovim 0.12.4 (181 on 0.11.6), last line `PASSED`, exit code 0.

Several more standalone scripts, also run with `nvim --headless -u NONE -l`:

- `tests/lua/defaults.lua`: default-value anchors — `native` / `colors` are on by default, the
  observable difference between the three `colors` levels (`"syntax"` / `false` / `true`, judged by
  whether `nvim_get_hl`'s `Normal` changes), light/dark following via `$COLORFGBG` and
  `OptionSet background`, and the quiet degradation when no Zed theme can be read. It points
  `XDG_DATA_HOME` / `XDG_CONFIG_HOME` at a temporary directory, so it never reads the local Zed
  configuration.
- `tests/lua/native-vue.lua`: the tsdk resolution of `vue_ls` — found inside the project, found only
  next to the server executable, not found at all (still enabled, tsdk not injected, error left to the
  server), and a user-supplied `init_options` passed through untouched.
- `tests/lua/native-ts.lua`: the tsdk resolution of `ts_ls` — found inside the project it is written
  to `fallbackPath` (never overriding the workspace), found only next to the server executable, not
  found at all (still enabled, tsserver not injected, error left to the server), and explicit
  `tsserver.path` / `fallbackPath` kept untouched.
- `tests/lua/colors-index.lua`: the theme index cache — a second `discover()` reads no theme file at
  all, editing / adding a file or switching the `zed_data` directory invalidates the matching
  entries, and a garbage cache or a read-only directory neither throws nor notifies; it points
  `XDG_CACHE_HOME` at a temporary directory too.
- `tests/lua/auto-native.lua`: native claims make the extension path step aside — with a preset
  `enabled` or `user-config`, the same filetype is never resolved / notified / registered as
  `zedext-<id>`, `vue_ls` still attaches, and the extension path works as before when
  `native = false`; a thrown error during auto-enable is reported via an ERROR notification and the
  extension is not retried. It uses a fake CLI plus a fake LSP and does not depend on what is installed.
- `tests/lua/health.lua`: the setup check of `:checkhealth zedext` (headless swaps `vim.health` for a
  collector; the real rendering is checked in a TUI).
- `tests/lua/native-scss.lua`: who owns `.scss` / `.sass` — the `some_sass` preset fields (command /
  filetype / settings / root markers), `cssls` no longer claiming scss / sass while
  `.css` / `.less` still go to it; with a real fake LSP the `.scss` / `.sass` client attaches as
  `some_sass` and the buffer-local `gd` / `K` keymaps are installed as before, while a missing
  server is still registered and enabled, and opening a file is left to Neovim (the plugin supplies
  no install hint).
- `tests/lua/locations.lua`: the floating-window takeover for `gd` / `gD` plus the picker preview —
  multiple results open a floating list with an empty `getqflist()` and no `quickfix == 1` window in
  `getwininfo()`, a single result jumps directly and leaves the original position on the jumplist,
  the `<C-v>` / `<C-x>` split direction (`winlayout()`), the preview geometry and highlighted line
  (right of the list on a wide terminal, below it on a narrow one, hidden when too small), and `grr`
  reusing the same preview; the LSP is stubbed through `buf_request_all` / `get_clients` and starts
  no subprocess.
- `tests/lua/git-gutter.lua`: the smallest closed loop of the git display layer — in a real temporary
  repository an unmodified file yields an empty `hunks` table and no sign, editing line 3 yields a
  `change` hunk with `start=3` / `count=1` and a sign on line 3, and deleting one line yields a
  `delete` hunk with `count=0` / `base_start=5` and a sign on the neighbouring line; outside a
  repository, for untracked files, with `git=false` and with git missing, `hunks` is `nil` rather
  than an empty table, with no sign and no notification, and `:checkhealth zedext` prints "disabled"
  or the missing-git hint respectively.
- `tests/lua/git-blame.lua`: inline blame and the changed-files list — the four relative-time buckets
  (just now / minutes / days / author only), one `virt_text_pos="eol"` extmark at the end of the line
  once the cursor settles whose text reads "author · time", the author following the cursor to another
  line, an immediate redraw after `User ZedextGitUpdate`, and never more than one extmark at a time;
  with `inline_blame = false` and with `setup({ git = false })` there are no extmarks, no git calls and
  the autocmds are gone; `:ZedExt git status` entries carry an `M` / `?` prefix, staged entries say so
  in parentheses, and opening the built-in float again shows fresh data.
- `tests/lua/git-diff.lua`: read-only git viewing — in a real temporary repository it pins where
  `]c` / `[c` land (1 to 3 to 15, from the middle line 10 to 15 / 3, and staying put on the last
  change), that the virtual lines expanded by `<leader>zp` carry the `HEAD` side text without touching
  real lines, that a pure addition does nothing, and that `:ZedExt git diff` matches a real
  `git diff -- <path>` line for line; non-git buffers get no `]c` / `[c` and only one Chinese hint.

### e2e scripts

The end-to-end scripts under `tests/lua/` come in two groups:

- `e2e-real.lua` (fake LSP process + real CLI/wasm), `e2e-csharp-pull.lua` (csharp pull diagnostics);
- four real-LSP measurement scripts: `e2e-admission.lua` (toml/taplo), `e2e-admission-php.lua`
  (intelephense), `e2e-admission-ruby.lua` (ruby-lsp), `e2e-admission-csharp.lua`
  (csharp-ls + dotnet); these expect the matching LSP to be on `PATH`.

Both groups rely on two environment variables (when they are unset the script SKIPs itself and exits
0):

- `ZEDEXT_BIN`: the compiled `zedext`;
- `ZEDEXT_TEST_DATA_DIR`: a data directory already populated by `zedext plugin install`
  (`crates/host/tests/real_extensions.rs` reads this variable too).

```sh
cargo build --release -p zedext-cli
ZEDEXT_BIN=target/release/zedext ZEDEXT_TEST_DATA_DIR=$XDG_DATA_HOME/zedext \
  nvim --headless -u NONE -l tests/lua/e2e-admission.lua
```

### lint

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
luacheck lua plugin tests/lua      # config lives in .luacheckrc: std = "lua51"
stylua --check lua plugin tests/lua
```

## 5. Debug module: `zedext dap run`

Two files split the work: `crates/cli/src/dap/mod.rs` orchestrates one run (arguments → adapter
command → session → snapshots → exit code, plus text and JSON rendering), while
`crates/cli/src/dap/client.rs` only does transport and the state machine (frame reading and writing,
request seq bookkeeping, `run_to_first_stop` / `step_once` / `wait_stop`). It knows nothing about CLI
arguments and prints nothing, which is why the whole thing can be tested with fake adapters.

One run through `mod.rs`:

| Step | Function | What it does |
|---|---|---|
| Adapter | `adapter_command()` | `--adapter-cmd` is split as given; otherwise take the installed version directory, look up the wasm, run `discover_adapters` and get the command from `WasmtimeHost::resolve_dap` |
| Config | `launch_config()` | Pulls `request` (launch/attach) out of `--config` and passes the remaining fields through as DAP arguments; `--program` overrides `program` |
| Breakpoints | `breakpoint_groups()` | `--break` entries are grouped by file (`BTreeMap`); relative paths resolve against `--worktree` |
| Session | `StdioTransport::spawn` + `Session::new` | Starts the adapter process; a reader thread sends stdout frames over a channel, stderr keeps the last 4 KiB |
| Run to a stop | `run_to_first_stop` | `initialize` and wait for its response → send launch → enter `wait_stop` |
| Single step | `step_once` | Sends `next` and returns to `wait_stop`, at most `--steps` times |
| Snapshot | `collect_snapshot()` | `stackTrace` → `scopes` → `variables`; `Locals` only goes one level deep |
| Evaluation | `evaluate_prints()` | One `evaluate` per `--print` (`context: repl`); failures are collected under `error` |
| Teardown | `disconnect()` + `StdioTransport::shutdown` | Reads the `disconnect` response if one is readable; closes stdin and kills the process if it does not exit within 2 s |

**Why it is an event-driven state machine**: where `initialized` shows up is a matter of adapter
dialect. The DAP specification sends it right after the `initialize` response; debugpy waits until
after `launch` and even holds back the `launch` response until after `configurationDone`. So
`run_to_first_stop` only does "send `initialize` and wait for its response → send `launch` → enter
the event loop" and never blocks waiting for any event; `wait_stop` dispatches on events:

- `initialized` → set breakpoints + `configurationDone` (guarded by a `configured` flag so it happens once);
- `stopped` → finish and return the thread id and the reason;
- `terminated` → the program ended (`StopOutcome::Exited`);
- `output` / `module` / `thread` / `process` and the rest are ignored;
- a response arriving mid-run with `success: false` → protocol error (exit code 3).

Anyone tempted to "simplify" the state machine into a sequential style ("send launch and then block
until initialized arrives") is only right for debugpy's dialect: adapters that follow the
specification send `initialized` before the `launch` response, so the blocking version necessarily
times out. The two fake-adapter tests in `client.rs` —
`standard_order_initialized_before_launch` / `debugpy_order_initialized_after_launch` — exist to
protect exactly this: break them and they go red, they are not tests you can delete on a whim.

**Frame format**: `Content-Length: N\r\n\r\n{...}`, where N is the number of **UTF-8 bytes** of the
JSON (`read_frame`, `crates/cli/src/dap/client.rs:240-272`). That is a different protocol from MCP's
JSON-lines (`crates/cli/src/mcp/mod.rs`), so do not mix them: writing JSON-lines to a DAP adapter
simply hangs.

**Where the exit codes come from**: `EXIT_STOPPED = 10` is defined in
`crates/cli/src/commands.rs:28` and is returned only when the run stops at a breakpoint and a
snapshot exists; `0` covers the two end states (`exited` / `running`); the four `DapError` variants
map to `2` (Usage), `7` (AdapterUnavailable) and `3` (Protocol / Timeout)
(`crates/cli/src/dap/client.rs:39-45`).

Verified locally (debugpy 1.8.22 / Python 3.14; the sample and its output are in the user guide's
"Debugging (DAP)" section):

```sh
python -m venv /tmp/dap-venv && /tmp/dap-venv/bin/pip install debugpy
target/release/zedext dap run --adapter-cmd "/tmp/dap-venv/bin/python -m debugpy.adapter" \
  --program sample.py --break sample.py:2 --worktree /tmp/dap-demo ; echo "exit=$?"
```

## 6. Debugging and known pitfalls

- `nvim --headless -u NONE -l <script>` does not run filetype detection for you: after
  `:edit foo.py`, `vim.bo.filetype` is still empty, so tests either assign it explicitly or fire
  `nvim_exec_autocmds("FileType")` by hand (`tests/lua/run.lua:212`).
- `vim.lsp.buf.definition()` / `declaration()` on both 0.11 and 0.12 do `setqflist` +
  `botright copen` as soon as there is more than one result (`runtime/lua/vim/lsp/buf.lua`),
  opening a quickfix window at the bottom of the screen. To present a floating list instead you
  cannot call them: `gd` / `gD` issue the request themselves through `locations.show()`
  (`lua/zedext/locations.lua`), sharing item construction and jumping with `grr`. A test for "no
  quickfix" must assert both an empty `getqflist()` and no `quickfix == 1` window in `getwininfo()`.
- `vim.lsp.enable` only goes so far in taking over "already-open buffers": after enabling, the plugin
  walks the buffers itself and triggers `FileType` (`lua/zedext/init.lua:294-306`), otherwise the
  user has to `:e` the file again.
- Inside `setup()` the native presets must run before `setup_auto_enable()`: `setup()` rescans the
  buffers that are already open, and only with native's `state` in place can a claimed filetype make
  the extension path step aside (`lua/zedext/init.lua:585-591`; the decision lives in
  `native.claims`, `lua/zedext/native.lua:265`).
- The stdio framing of `zedext mcp` is **one JSON object per line**, not LSP's `Content-Length`
  header; it writes JSON-lines only but accepts either form when reading
  (`crates/cli/src/mcp/mod.rs:1-4`).
- The DAP extension only honours an adapter path handed to it as `user-installed-path`; without one
  it goes to GitHub to download (which the host does not support). By default the CLI looks the
  adapter up in `PATH` by name once, or `--adapter-path` names it explicitly
  (`crates/cli/src/commands.rs:704-707`).
- Neovim's highlights only understand `#rrggbb`, so `#rrggbbaa` in Zed themes loses its alpha
  channel (`lua/zedext/colors.lua:380-387`).
- Theme discovery goes through an on-disk index cache: `M.discover()` only `uv.fs_stat`s each theme
  file and, on a hit, reuses the `name / appearance / index` kept in
  `stdpath("cache")/zedext/themes-index.json`. The key is the absolute file path (so `zed_data` /
  `config_dir` overrides never collide), the value carries mtime/size, and an unknown `v` is treated
  as no cache at all; entries only survive for paths the current glob returned, and deleting the
  cache file forces a rebuild. Theme bodies are still read on demand by `M.load()` and are never
  cached (`lua/zedext/colors.lua:135-220`). `decode_jsonc` tries `vim.json.decode` first and only
  strips JSONC comments when that fails (`lua/zedext/colors.lua:106-129`), so pure-JSON theme files
  cost no parsing at all.
- The host does not download LSPs: when an extension asks for an automatic download it returns
  `requires_download` (exit code 5), so install `needs_lsp_binary` yourself first.
- The default data_dir is **probed**, not a fixed value: `resolve_data_dir()`
  (`crates/cli/src/commands.rs:884-896`) picks a directory in the order "explicit `--data-dir` → the
  CLI default `XDG_DATA_HOME/zedext` (if it has `extensions/`) → the Neovim side
  `stdpath("data")/zedext` (if it has `extensions/`) → the CLI default", and `pick_data_dir()` is the
  pure function behind it (`crates/cli/src/commands.rs:869-882`); only when it lands on the Neovim
  side does it print one hint to stderr. The plugin side always uses `stdpath("data")/zedext`. Do not
  assume in tests that both sides are the same directory.
- the repository carries no extension metadata at all: `plugin list` only lists the `extension.toml`
  found in the install directory, and with nothing installed you get the header alone. Test fixtures
  must therefore build their own manifest (see `write_extension` in `crates/cli/tests/plugin_cli.rs`).

## 7. Release process

`.github/workflows/release.yml` is triggered by `v*` tags (`on.push.tags`). The matrix has four
targets:

| target | runner | artifact |
|---|---|---|
| `x86_64-unknown-linux-gnu` | `ubuntu-22.04` | `zedext-<version>-x86_64-unknown-linux-gnu.tar.gz` |
| `aarch64-unknown-linux-gnu` | `ubuntu-22.04` (`cross` 0.2.5) | same, with the target swapped |
| `x86_64-apple-darwin` | `macos-15` | `.tar.gz` |
| `aarch64-apple-darwin` | `macos-15` | `.tar.gz` |

Flow: `cargo build --release --locked --target <target> -p zedext-cli` → package (the archive holds
nothing but `zedext`) → upload the artifact; the `release` job then builds `sha256sums.txt`, renders
the release notes from `.github/release-notes.md`, and publishes to GitHub Releases with
`softprops/action-gh-release`. Runners are always pinned to a version; the lower bound for Linux
artifacts is glibc 2.35, and no static musl binary is provided.

Release command:

```sh
git tag v0.1.0
git push origin v0.1.0
```

**Current state**: the remote is `origin = git@github.com:dalingng/neovim-zedext.git` (since
2026-12-07), with the `main` and `develop` branches. CI has actually run 4 times: three of them green
on the ubuntu side; the macOS job in the `develop@e28eb1e` round was cancelled with zero steps
because GitHub retired the `macos-14` image on 2026-11-02. CI now uses `macos-15`, but the new
`ubuntu + macos-15` matrix has not run yet, so there is still no macOS evidence. Release has not
been verified end to end either: no `v*` tag has been pushed yet, and tagging is a public action the
Human decides on.

## 8. Rules when making changes

- Branch model: `main` is the release line (advanced only by the Human) ← `develop` is the
  integration line ← `feat/<task>`; `develop` is never developed on directly, and once a task branch
  is accepted the lead merges it with `git merge --ff-only`.
- One task = one branch = one worktree, with worktrees under
  `/home/dng/work/neovim-plugins/.worktrees/<branch name without feat/>` (covered by `/.worktrees/` in
  `.gitignore`); only one person touches a given file at a time.
- Before committing, run the checks that match the scope of the change; run the full set once before
  pushing or releasing: `cargo fmt --all -- --check`,
  `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace`,
  `luacheck lua plugin tests/lua`, `stylua --check lua plugin tests/lua`,
  `nvim --headless -u NONE -l tests/lua/run.lua`,
  `nvim --headless -u NONE -l tests/lua/defaults.lua`,
  `nvim --headless -u NONE -l tests/lua/health.lua`.
- The Lua job in CI runs both Neovim `stable` and `v0.11.3` (`.github/workflows/ci.yml:20-25`), so
  run it at least once locally on your current version; the plugin requires 0.11 or newer.
- Deliver as "result + changed files:lines + verification evidence + remaining risks"; settle
  cross-module or API changes in a thread before writing code.
