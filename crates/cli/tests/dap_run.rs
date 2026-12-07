//! `zedext dap run` 的子进程级集成测试：走真实 stdio `Content-Length` 帧。
//!
//! 两层：
//! - 假适配器层（必跑）：`tests/fake_dap_adapter.py` 由 `--adapter-cmd` 拉起，只要求
//!   PATH 里有 `python3`（ubuntu 与 macos-15 都有）。覆盖三种退出码与坏帧/超时。
//! - 真链路层（条件跑）：`python3 -c "import debugpy"` 探不到就 `SKIP:` 一行返回，
//!   和 `tests/lua/e2e-real.lua` 同一约定。**CI 上没有 debugpy，所以 CI 只覆盖假适配器
//!   层**——skip 不等于覆盖，真链路只在本地（或显式装了 debugpy 的环境）验过。

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use serde_json::Value;

/// 被调试的假程序；假适配器不执行它，真 debugpy 会执行它。
const SAMPLE: &str =
    "def main():\n    count = 6\n    count = count * 2\n    return count\n\n\nmain()\n";

fn workdir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("zedext-dap-it-{tag}-{}", std::process::id()));
    std::fs::remove_dir_all(&dir).ok();
    std::fs::create_dir_all(&dir).expect("建临时目录");
    std::fs::write(dir.join("sample.py"), SAMPLE).expect("写 sample.py");
    dir
}

fn fake_adapter() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fake_dap_adapter.py")
}

/// `--adapter-cmd` 给的是命令行字符串；路径加引号，避免工作区路径带空格时被拆坏。
fn fake_adapter_cmd(mode: &str) -> String {
    format!("python3 \"{}\" --mode {mode}", fake_adapter().display())
}

fn run(dir: &Path, adapter_cmd: &str, extra: &[String]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args(["dap", "run", "--adapter-cmd", adapter_cmd, "--worktree"])
        .arg(dir)
        .arg("--program")
        .arg(dir.join("sample.py"))
        .args(extra)
        .output()
        .expect("拉起 zedext 子进程")
}

fn breakpoint(dir: &Path) -> String {
    format!("{}:3", dir.join("sample.py").display())
}

fn json_stdout(out: &Output) -> Value {
    serde_json::from_slice(&out.stdout).unwrap_or_else(|err| {
        panic!(
            "stdout 不是 JSON: {err}\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        )
    })
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

#[test]
fn fake_adapter_runs_to_completion_exits_zero() {
    let dir = workdir("normal");
    // normal 模式：configurationDone 之后直接 terminated，没有断点可停。
    let out = run(&dir, &fake_adapter_cmd("normal"), &["--json".to_string()]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "exited", "{value}");
    assert!(value.get("stop").is_none(), "程序跑完不该有 stop: {value}");
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn fake_adapter_stops_at_breakpoint_with_snapshot() {
    let dir = workdir("breakpoint");
    let out = run(
        &dir,
        &fake_adapter_cmd("breakpoint"),
        &[
            "--json".to_string(),
            "--break".to_string(),
            breakpoint(&dir),
        ],
    );
    assert_eq!(out.status.code(), Some(10), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "stopped", "{value}");
    assert_eq!(value["stop"]["reason"], "breakpoint", "{value}");
    assert!(
        value["stop"]["file"]
            .as_str()
            .unwrap_or_default()
            .ends_with("sample.py"),
        "{value}"
    );
    assert_eq!(value["stop"]["line"], 3, "{value}");
    assert_eq!(value["stop"]["function"], "main", "{value}");
    let stack = value["stack"].as_array().expect("stack 数组");
    assert_eq!(stack.len(), 2, "{value}");
    assert_eq!(stack[0]["function"], "main", "{value}");
    assert_eq!(stack[0]["line"], 3, "{value}");
    let variables = value["variables"].as_array().expect("variables 数组");
    assert_eq!(
        variables,
        &vec![serde_json::json!({"name": "count", "value": "6", "type": "int"})],
        "{value}"
    );
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn fake_adapter_steps_to_program_end_exits_zero() {
    let dir = workdir("steps-end");
    // steps-end：next 之后适配器发 terminated，步进中程序自己结束 -> 退出码 0。
    let out = run(
        &dir,
        &fake_adapter_cmd("steps-end"),
        &[
            "--json".to_string(),
            "--break".to_string(),
            breakpoint(&dir),
            "--steps".to_string(),
            "1".to_string(),
        ],
    );
    assert_eq!(out.status.code(), Some(0), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "running", "{value}");
    assert!(value.get("stop").is_none(), "{value}");
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn stepped_stop_reason_stays_first_reason() {
    let dir = workdir("steps-stop");
    // 已知缺陷（#35 遗留，未在 #49 修复）：适配器第二次 stopped 报的是 "step"，
    // 但 `run_session` 只更新 thread_id、沿用首次停下的 reason，所以这里仍是
    // "breakpoint"。按现状断言、不按正确行为断言；修好后这里应改成 "step"。
    let out = run(
        &dir,
        &fake_adapter_cmd("steps-stop"),
        &[
            "--json".to_string(),
            "--break".to_string(),
            breakpoint(&dir),
            "--steps".to_string(),
            "1".to_string(),
        ],
    );
    assert_eq!(out.status.code(), Some(10), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "stopped", "{value}");
    assert_eq!(
        value["stop"]["reason"], "breakpoint",
        "已知缺陷：步进后仍是首次停下原因（适配器报的是 step）: {value}"
    );
    assert_eq!(value["stop"]["line"], 3, "{value}");
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn fake_adapter_handles_non_ascii_program_path() {
    // 路径里放中文：客户端 `send` 的 Content-Length 必须按字节算，按字符算会
    // 把 launch/setBreakpoints 帧写短，假适配器立刻读到坏 JSON。这是帧层最脆的地方。
    let dir = workdir("中文路径");
    assert!(
        dir.to_string_lossy().contains('中'),
        "临时目录应含非 ASCII：{dir:?}"
    );
    let out = run(
        &dir,
        &fake_adapter_cmd("breakpoint"),
        &[
            "--json".to_string(),
            "--break".to_string(),
            breakpoint(&dir),
        ],
    );
    assert_eq!(out.status.code(), Some(10), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "stopped", "{value}");
    assert_eq!(value["stop"]["reason"], "breakpoint", "{value}");
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn fake_adapter_silence_hits_timeout_and_exits_three() {
    let dir = workdir("timeout");
    // 只断退出码与错误文案，不断言耗时：CI 慢机器上断言时长会 flaky。
    let out = run(
        &dir,
        &fake_adapter_cmd("no-response"),
        &["--timeout".to_string(), "1".to_string()],
    );
    assert_eq!(out.status.code(), Some(3), "stderr: {}", stderr(&out));
    assert!(
        stderr(&out).contains("等待调试适配器超时"),
        "stderr: {}",
        stderr(&out)
    );
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn fake_adapter_bad_frames_fail_fast() {
    // 两类坏帧都不走超时：header 解析失败、body 截断，客户端都应立刻按协议错退出 3。
    for mode in ["bad-header", "bad-body"] {
        let dir = workdir(mode);
        let out = run(
            &dir,
            &fake_adapter_cmd(mode),
            &["--timeout".to_string(), "5".to_string()],
        );
        assert_eq!(
            out.status.code(),
            Some(3),
            "{mode} 应退出 3: {}",
            stderr(&out)
        );
        assert!(
            stderr(&out).contains("读适配器失败"),
            "{mode} 的 stderr 应指向帧读取失败: {}",
            stderr(&out)
        );
        std::fs::remove_dir_all(&dir).ok();
    }
}

#[test]
fn real_debugpy_stops_at_breakpoint_or_skips() {
    let probe = Command::new("python3")
        .args(["-c", "import debugpy"])
        .output();
    let installed = matches!(&probe, Ok(out) if out.status.success());
    if !installed {
        eprintln!(
            "SKIP: python3 里没有 debugpy，真链路层跳过（CI 上预期 SKIP；假适配器层仍覆盖帧协议）"
        );
        return;
    }
    let dir = workdir("debugpy");
    let program = dir.join("sample.py");
    let out = run(
        &dir,
        "python3 -m debugpy.adapter",
        &[
            "--json".to_string(),
            "--timeout".to_string(),
            "60".to_string(),
            "--break".to_string(),
            breakpoint(&dir),
            "--print".to_string(),
            "count".to_string(),
        ],
    );
    assert_eq!(out.status.code(), Some(10), "stderr: {}", stderr(&out));
    let value = json_stdout(&out);
    assert_eq!(value["state"], "stopped", "{value}");
    assert_eq!(value["stop"]["reason"], "breakpoint", "{value}");
    assert!(
        value["stop"]["file"]
            .as_str()
            .unwrap_or_default()
            .ends_with("sample.py"),
        "stop.file 应是 {program:?}: {value}"
    );
    let prints = value["prints"].as_array().expect("prints 数组");
    assert_eq!(prints.len(), 1, "{value}");
    assert_eq!(prints[0]["expression"], "count", "{value}");
    assert_eq!(prints[0]["value"], "6", "{value}");
    assert!(prints[0]["error"].is_null(), "{value}");
    std::fs::remove_dir_all(&dir).ok();
}
