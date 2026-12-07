# neovim-zedext developer documentation

[中文](development.md) · [English](development.en.md)

For people who want to change this repository: directory layout, how an extension is executed,
adding an allowlisted extension, testing, the debug module, releases, and the rules for making
changes.
Installation and day-to-day use are covered by [user-guide.en.md](user-guide.en.md).

## 1. Project layout

Cargo workspace (`Cargo.toml`: edition 2024, `rust-version = "1.85"`):

| Path | Role |
|---|---|
| `crates/cli` | the `zedext` binary (package name `zedext-cli`), subcommands `plugin` / `resolve` / `mcp` / `dap`; entry point `crates/cli/src/main.rs`, command implementations in `crates/cli/src/commands.rs`, MCP in `crates/cli/src/mcp/`, DAP in `crates/cli/src/dap/` (`mod.rs` orchestrates, `client.rs` handles transport and the state machine) |
| `crates/host` | `zedext-host`: the wasmtime component host and the Zed ABI bindings; `crates/host/src/bindings.rs` generates the bindings, `crates/host/src/lib.rs` instantiates and resolves, `crates/host/src/state.rs` implements the host imports, `crates/host/src/abi.rs` reads the `zed:api-version` custom section |
| `crates/registry` | `zedext-registry`: the `support.toml` model (`model.rs`, embedded at compile time with `include_str!`), download (`download.rs`, `https://api.zed.dev/extensions/<id>/download`), unpack (`unpack.rs`) |
| `crates/host/wit/` | WIT copied from Zed's `crates/extension_api/wit/since_v0.6.0/` (Apache-2.0, see `LICENSE-APACHE` in the same directory); `extension.wit` defines `world extension` |
| `lua/zedext/` | the Neovim plugin: `init.lua` (setup / resolve / enable), `config.lua` (defaults), `completion.lua` (typing completion), `list.lua`, `picker.lua`, `colors.lua`, `diagnostics.lua`, `health.lua`, and so on |
| `plugin/zedext.lua` | plugin entry point: defines the `:ZedExt` command and dispatches `refresh` / `info` / `colors` into `lua/zedext/` |
| `support.toml` | the allowlist (repository root, embedded into the CLI at compile time) |
| `tests/lua/` | Lua headless tests: hand-written runner `run.lua`, fixtures `fake-zedext` and `fake-lsp.js`, `e2e-*.lua` |
| `.github/workflows/` | `ci.yml` (one Rust job and one Lua job) and `release.yml` (release on `v*` tags) |
| `doc/` | this file and the user documentation `user-guide.md`; `zedext.txt` is only the index page for `:h zedext` |

Dependency boundary on the Rust side: `crates/host` does not depend on `crates/registry`; the CLI
reads the allowlist and passes the extension metadata in as a `ResolveRequest`
(`crates/host/src/lib.rs:24-38`).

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

## 3. Adding an allowlisted extension

Admission criteria (five of them; miss one and the extension has to stay `pending`, see the
allowlist record in the README): `zedext plugin check <id>` passes, the LSP starts, completion
produces real candidates, diagnostics are actually delivered, and no processes are left behind on
exit.

Fields of one `[[extension]]` entry in `support.toml` (types in
`crates/registry/src/model.rs:15-41`):

| Field | Meaning |
|---|---|
| `id` / `name` / `version` | extension identifier, display name, and **the version we tested** (which is also the installation directory name) |
| `abi` | major version of the `zed:api-version` the wasm declares; this version accepts `0.6.0`–`0.7.0` only |
| `archive_sha256` | sha256 of the archive; non-empty for `supported`, and when left empty `install` only prints the measured value |
| `status` | `pending` / `supported` / `rejected` (`rejected` is for negative cases that were tested and are incompatible) |
| `capabilities` | only `["lsp"]` in this version |
| `language_servers` | server names declared in the extension's `extension.toml`; `resolve` takes the first |
| `needs_lsp_binary` | the LSP executable name that really has to be on `PATH`; used by `plugin list` / `check` / health |
| `known_limits` | known limitations, recorded for documentation only (the code does not branch on them) |
| `host_imports` | the host imports the extension actually uses, recorded only (the code does not branch on them) |
| `filetypes` | the `[extension.filetypes]` table: Zed language name → Neovim filetype; auto-enable matches on these values |

Workflow for a new extension:

1. Append an entry to `support.toml` with `archive_sha256 = ""` left empty for now;
2. Run `zedext plugin install <id> --data-dir /tmp/zedext-admission`: it downloads and prints the
   measured `sha256 <hex>`, **without unpacking**, exit code 0;
3. Put that sha256 back into `archive_sha256` and run the same command again; this time it unpacks
   into `<data-dir>/extensions/<id>/<version>/` (`extension.toml` + `extension.wasm`);
4. With the LSP installed, run `zedext plugin check <id> --data-dir /tmp/zedext-admission`, then
   exercise the whole LSP loop with `tests/lua/e2e-admission*.lua` (see section 4);
5. The allowlist is **embedded at compile time** (`crates/registry/src/model.rs:6`, `include_str!`),
   so after changing it you must rebuild the CLI: `cargo build --release -p zedext-cli`. Editing the
   file without rebuilding still runs the old allowlist.

Template for an entry (use the field names that already exist in `support.toml`; do not invent new
ones):

```toml
[[extension]]
id = "demo"
name = "Demo"
version = "1.2.3"
abi = "0.7.0"
archive_sha256 = "<64 hex digits>"
status = "pending"
capabilities = ["lsp"]
language_servers = ["demo-ls"]
needs_lsp_binary = "demo_ls"
known_limits = ["bring your own LSP"]
host_imports = ["worktree.which", "get-settings"]

[extension.filetypes]
Demo = "demo"
```

## 4. Testing strategy

### Rust: `cargo test --workspace`

Covers the unit and integration tests of all three crates:

- `crates/cli/tests/plugin_cli.rs`, `crates/cli/tests/mcp_stdio.rs`: CLI parsing, allowlist output, MCP framing;
- `crates/cli/src/dap/`: fake adapters exercise both `initialized` orders, `--adapter-cmd` splitting, breakpoint grouping, `--config` parsing, exit code mapping;
- `crates/host/tests/abi_rejection.rs`: builds a minimal wasm declaring `0.0.6` and asserts that it is rejected;
- `crates/host/tests/real_extensions.rs`: runs real wasm from extensions installed locally; without `ZEDEXT_TEST_DATA_DIR` or when the extensions are missing the whole group is skipped, so it also runs in CI without network;
- `crates/registry`: `support.toml` parsing and field constraints (`supported` must carry a sha256, and so on).

Measured locally (2026-12-07, repository root at `6daca37`; documentation changes do not affect the
tests):

```console
$ cargo test --workspace
...
test result: ok. 40 passed; 0 failed; 0 ignored; ...  # zedext-cli unit tests (including dap)
test result: ok. 5 passed; 0 failed; ...              # mcp_stdio
test result: ok. 3 passed; 0 failed; ...              # plugin_cli
test result: ok. 24 passed; 0 failed; ...             # zedext-host unit tests
test result: ok. 1 passed; 0 failed; ...              # abi_rejection
test result: ok. 1 passed; 0 failed; ...              # real_extensions (no data dir, skipped internally)
test result: ok. 13 passed; 0 failed; ...             # zedext-registry
```

7 test targets, 87 tests passing.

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

Measured locally: all 155 checks ok, last line `PASSED`, exit code 0.

### e2e scripts

The end-to-end scripts under `tests/lua/` come in two groups:

- `e2e-real.lua` (fake LSP process + real CLI/wasm), `e2e-csharp-pull.lua` (csharp pull diagnostics);
- four real-LSP admission scripts: `e2e-admission.lua` (toml/taplo), `e2e-admission-php.lua`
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
| Adapter | `adapter_command()` | `--adapter-cmd` is split as given; otherwise read the allowlist, look up the installed wasm, run `discover_adapters` and get the command from `WasmtimeHost::resolve_dap` |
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
- `vim.lsp.enable` only goes so far in taking over "already-open buffers": after enabling, the plugin
  walks the buffers itself and triggers `FileType` (`lua/zedext/init.lua:294-306`), otherwise the
  user has to `:e` the file again.
- The stdio framing of `zedext mcp` is **one JSON object per line**, not LSP's `Content-Length`
  header; it writes JSON-lines only but accepts either form when reading
  (`crates/cli/src/mcp/mod.rs:1-4`).
- The DAP extension only honours an adapter path handed to it as `user-installed-path`; without one
  it goes to GitHub to download (which the host does not support). By default the CLI looks the
  adapter up in `PATH` by name once, or `--adapter-path` names it explicitly
  (`crates/cli/src/commands.rs:704-707`).
- Neovim's highlights only understand `#rrggbb`, so `#rrggbbaa` in Zed themes loses its alpha
  channel (`lua/zedext/colors.lua:228-235`).
- The host does not download LSPs: when an extension asks for an automatic download it returns
  `requires_download` (exit code 5), so install `needs_lsp_binary` yourself first.
- The default data_dir is **probed**, not a fixed value: `resolve_data_dir()`
  (`crates/cli/src/commands.rs:884-896`) picks a directory in the order "explicit `--data-dir` → the
  CLI default `XDG_DATA_HOME/zedext` (if it has `extensions/`) → the Neovim side
  `stdpath("data")/zedext` (if it has `extensions/`) → the CLI default", and `pick_data_dir()` is the
  pure function behind it (`crates/cli/src/commands.rs:869-882`); only when it lands on the Neovim
  side does it print one hint to stderr. The plugin side always uses `stdpath("data")/zedext`. Do not
  assume in tests that both sides are the same directory.
- `support.toml` is embedded at compile time: after changing the allowlist you must run
  `cargo build --release -p zedext-cli`, otherwise `zedext` still carries the old list.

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
  `nvim --headless -u NONE -l tests/lua/run.lua`.
- The Lua job in CI runs both Neovim `stable` and `v0.11.3` (`.github/workflows/ci.yml:20-25`), so
  run it at least once locally on your current version; the plugin requires 0.11 or newer.
- Deliver as "result + changed files:lines + verification evidence + remaining risks"; settle
  cross-module or API changes in a thread before writing code.
