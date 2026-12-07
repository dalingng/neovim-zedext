# 工程规则

## 代码粒度：按「变更单元」拆，不按「抽象层次」拆

判据不是行数，是**一次变更要打开几块上下文**。

- **拆的依据是「东西是什么」**：一个文件里有两块以上「改动时互不影响、各自能独立说清用途」的代码就拆。反例：按 `types` / `utils` / `service` / `repo` 拆——改一个功能要在五个文件之间跳，import 比逻辑长。
- **过重（占一条就算拆错）**：修一个 bug 要在 ≥3 个文件之间跳；拆出的文件 < 150 行且不能单独测试、说不清管哪个场景；依据是抽象层次而非业务单元。
- **行数只是信号**：> 800 行必须做判断（拆，或在文件头写一句为什么不拆）；400–800 可接受；< 400 默认不动。

## 验证

- 一个完整任务做完跑一次全量：Rust `cargo fmt --all --check` + `cargo clippy --workspace --all-targets -- -D warnings` + `cargo test --workspace`；Lua `luacheck lua plugin tests/lua` + `stylua --check` + `tests/lua/run.lua`。中间态不跑。
- 双版本：Neovim 0.12.4 与 0.11.6 都要过（`tests/lua/*.lua` 用 `nvim --headless -u NONE -l`）。

## 改动的提交

- `develop` 与 `main` 不直接开发：一任务一分支一 worktree（`.worktrees/<分支名去掉 feat/>`，建好先 `codegraph init`）。
- `main` 只由 Human 推进；`feat/*` 不推远端。

## 文档

- 双语：中文留原名，英文 `<原名>.en.md`，两侧顶部加 `[中文](x.md) · [English](x.en.md)`；结构一一对应（标题数、围栏数、表格行数相等）；英文侧除切换行外零汉字。
