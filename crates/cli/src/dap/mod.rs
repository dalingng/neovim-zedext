//! `zdext dap run`：把一次调试压成一条一次性命令——设断点、跑到停下、打印栈与变量、退出。
//!
//! 设计上只有「一次运行」，没有跨命令的状态：agent 的调试循环是「改代码 → 跑 → 停在断点
//! 看变量 → 改」，不是人的「停下 → 反复单步」。所以这里起适配器、设断点、跑、打印、退出
//! 全在一条命令里完成，退出码区分「有快照 / 程序已结束 / 适配器不可用」。

mod client;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use zedext_host::state::which_in;
use zedext_host::{DapRequest, WasmtimeHost, installed_wasm_path};
use zedext_registry::SupportList;

use crate::commands::{
    EXIT_OK, EXIT_STOPPED, default_data_dir, discover_adapters, install_dest, parse_dap_config,
};
use client::{DapError, RunPlan, Session, StdioTransport, StopOutcome};

/// 启动参数，由 clap 的 `dap run` 子命令提供。
#[derive(Debug, Clone)]
pub struct Options {
    /// 扩展 id；`--adapter-cmd` 给了就不需要。
    pub id: Option<String>,
    pub worktree: PathBuf,
    /// `--break <文件>:<行>`，可重复。
    pub breaks: Vec<String>,
    /// `--steps <n>`：停下后自动单步 n 次。
    pub steps: Option<u32>,
    /// `--print <表达式>`，可重复。
    pub prints: Vec<String>,
    pub config: Option<String>,
    pub program: Option<PathBuf>,
    pub adapter_cmd: Option<String>,
    pub data_dir: Option<PathBuf>,
    pub timeout: Duration,
    pub json: bool,
}

pub fn run(options: Options) -> i32 {
    match execute(&options) {
        Ok(code) => code,
        Err(err) => {
            eprintln!("错误: {}", err.message());
            err.exit_code()
        }
    }
}

fn execute(options: &Options) -> Result<i32, DapError> {
    let (command, arguments) = adapter_command(options)?;
    let (request_command, launch_arguments) = launch_config(options)?;
    let breakpoints = breakpoint_groups(options)?;

    let deadline = Instant::now() + options.timeout;
    let transport = StdioTransport::spawn(&command, &arguments, deadline)?;
    let mut session = Session::new(transport);
    let plan = RunPlan {
        command: &request_command,
        arguments: launch_arguments,
        breakpoints: &breakpoints,
    };
    let result = run_session(&mut session, options, &plan);
    let tail = session.transport().stderr_tail();
    session.transport_mut().shutdown();
    match result {
        Ok(code) => Ok(code),
        Err(err) => Err(with_stderr(err, &tail)),
    }
}

fn run_session(
    session: &mut Session<StdioTransport>,
    options: &Options,
    plan: &RunPlan<'_>,
) -> Result<i32, DapError> {
    let adapter = json!({
        "command": session.transport().command_line(),
    });
    match client::run_to_first_stop(session, plan)? {
        StopOutcome::Exited => {
            disconnect(session, false);
            render(
                options,
                &adapter,
                &Report {
                    state: "exited",
                    ..Report::default()
                },
            );
            Ok(EXIT_OK)
        }
        StopOutcome::Stopped {
            mut thread_id,
            reason,
        } => {
            if let Some(steps) = options.steps {
                for _ in 0..steps {
                    match client::step_once(session, thread_id)? {
                        StopOutcome::Stopped {
                            thread_id: next, ..
                        } => thread_id = next,
                        StopOutcome::Exited => {
                            // 步进中程序自己结束了：没有快照，但这不是错误。
                            disconnect(session, false);
                            render(
                                options,
                                &adapter,
                                &Report {
                                    state: "running",
                                    ..Report::default()
                                },
                            );
                            return Ok(EXIT_OK);
                        }
                    }
                }
            }
            let snapshot = collect_snapshot(session, thread_id, &reason)?;
            let prints = evaluate_prints(session, snapshot.frame_id, &options.prints);
            disconnect(session, true);
            render(
                options,
                &adapter,
                &Report {
                    state: "stopped",
                    stop: Some(snapshot.stop),
                    stack: snapshot.stack,
                    variables: snapshot.variables,
                    prints,
                },
            );
            Ok(EXIT_STOPPED)
        }
    }
}

/// 收尾：断开并尽量把响应读掉；读不到不算失败（有的适配器直接退出）。
fn disconnect(session: &mut Session<StdioTransport>, terminate_debuggee: bool) {
    let Ok(seq) = session.request(
        "disconnect",
        Some(json!({ "terminateDebuggee": terminate_debuggee })),
    ) else {
        return;
    };
    let _ = session.wait_response(seq);
}

fn with_stderr(err: DapError, stderr: &str) -> DapError {
    let stderr = stderr.trim();
    if stderr.is_empty() {
        return err;
    }
    match err {
        DapError::AdapterUnavailable(message) => {
            DapError::AdapterUnavailable(format!("{message}\n适配器 stderr:\n{stderr}"))
        }
        DapError::Protocol(message) => {
            DapError::Protocol(format!("{message}\n适配器 stderr:\n{stderr}"))
        }
        other => other,
    }
}

// ---- 适配器解析 ----------------------------------------------------------

/// 调试适配器命令：`--adapter-cmd` 优先（不走扩展、不要求扩展已安装），否则从扩展声明解析。
fn adapter_command(options: &Options) -> Result<(String, Vec<String>), DapError> {
    if let Some(raw) = &options.adapter_cmd {
        return split_command(raw).map_err(DapError::Usage);
    }
    let id = options.id.as_deref().ok_or_else(|| {
        DapError::Usage(
            "缺扩展 id：`zdext dap run <id>`，或用 --adapter-cmd 直接指定调试适配器".into(),
        )
    })?;
    let list = SupportList::embedded()
        .map_err(|err| DapError::Protocol(format!("内嵌 support.toml 解析失败: {err}")))?;
    let Some(ext) = list.find(id) else {
        return Err(DapError::AdapterUnavailable(format!(
            "扩展 {id} 不在白名单 support.toml 中"
        )));
    };
    let data_dir = options.data_dir.clone().unwrap_or_else(default_data_dir);
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    if !wasm_path.is_file() {
        return Err(DapError::AdapterUnavailable(format!(
            "扩展 {} 未安装（缺少 {}），先跑 `zdext plugin install {}`；或直接用 --adapter-cmd 指定适配器",
            ext.id,
            wasm_path.display(),
            ext.id
        )));
    }
    let install_dir = install_dest(&data_dir, ext);
    let declared = discover_adapters(&install_dir);
    let Some(adapter) = declared.first() else {
        return Err(DapError::AdapterUnavailable(format!(
            "扩展 {} 没有声明 debug_adapters，也没有 debug_adapter_schemas；用 --adapter-cmd 直接指定",
            ext.id
        )));
    };
    let config =
        parse_dap_config(options.config.as_deref(), &options.worktree).map_err(DapError::Usage)?;
    let user_installed_path =
        which_in(adapter, None).map(|path| path.to_string_lossy().into_owned());
    let request = DapRequest {
        id: &ext.id,
        version: &ext.version,
        wasm_path: &wasm_path,
        adapter,
        config,
        user_installed_path,
        worktree_root: &options.worktree,
    };
    match WasmtimeHost::default().resolve_dap(&request) {
        Ok(binary) => Ok((binary.command, binary.arguments)),
        // 报错里会提 --adapter-path，但 `dap run` 没有这个参数；补一句可操作的替代。
        Err(err) => Err(DapError::AdapterUnavailable(format!(
            "{err}\n也可以用 --adapter-cmd 直接指定调试适配器命令"
        ))),
    }
}

/// `--adapter-cmd "python -m debugpy.adapter"`：按 shell 习惯切分，支持成对引号。
fn split_command(raw: &str) -> Result<(String, Vec<String>), String> {
    let mut parts: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    let mut has_token = false;
    for ch in raw.chars() {
        match quote {
            Some(active) => {
                if ch == active {
                    quote = None;
                } else {
                    current.push(ch);
                }
            }
            None => match ch {
                '"' | '\'' => {
                    quote = Some(ch);
                    has_token = true;
                }
                ch if ch.is_whitespace() => {
                    if has_token {
                        parts.push(std::mem::take(&mut current));
                        has_token = false;
                    }
                }
                ch => {
                    current.push(ch);
                    has_token = true;
                }
            },
        }
    }
    if let Some(active) = quote {
        return Err(format!("--adapter-cmd 的引号没有闭合: {active}"));
    }
    if has_token {
        parts.push(current);
    }
    let mut parts = parts.into_iter();
    let command = parts
        .next()
        .ok_or_else(|| "--adapter-cmd 不能为空".to_string())?;
    Ok((command, parts.collect()))
}

// ---- 调试配置 ------------------------------------------------------------

/// 从 `--config` 取 DAP 请求：`request` 字段决定 launch/attach，其余字段原样作为参数。
fn launch_config(options: &Options) -> Result<(String, Value), DapError> {
    let raw =
        parse_dap_config(options.config.as_deref(), &options.worktree).map_err(DapError::Usage)?;
    let mut value: Value = serde_json::from_str(&raw)
        .map_err(|err| DapError::Usage(format!("--config 解析失败: {err}")))?;
    let object = value
        .as_object_mut()
        .ok_or_else(|| DapError::Usage("--config 必须是 JSON 对象".into()))?;
    let command = match object.remove("request") {
        Some(Value::String(command)) => command,
        Some(other) => {
            return Err(DapError::Usage(format!(
                "--config 的 request 必须是字符串，现在是 {other}"
            )));
        }
        None => "launch".to_string(),
    };
    if command != "launch" && command != "attach" {
        return Err(DapError::Usage(format!(
            "--config 的 request 只能是 launch 或 attach，现在是 {command}"
        )));
    }
    if let Some(program) = &options.program {
        object.insert(
            "program".to_string(),
            json!(program.to_string_lossy().into_owned()),
        );
    }
    let has_program = object
        .get("program")
        .and_then(Value::as_str)
        .is_some_and(|program| !program.is_empty());
    if command == "launch" && !has_program {
        return Err(DapError::Usage(
            "launch 需要被调试的程序：给 --program <路径>，或在 --config 里写 program".into(),
        ));
    }
    Ok((command, value))
}

/// 断点按文件分组：`--break src/a.cs:12` 的相对路径按项目根解析。
fn breakpoint_groups(options: &Options) -> Result<Vec<(PathBuf, Vec<i64>)>, DapError> {
    let mut groups: BTreeMap<PathBuf, Vec<i64>> = BTreeMap::new();
    for raw in &options.breaks {
        let (file, line) = parse_breakpoint(raw, &options.worktree)?;
        groups.entry(file).or_default().push(line);
    }
    Ok(groups.into_iter().collect())
}

fn parse_breakpoint(raw: &str, root: &Path) -> Result<(PathBuf, i64), DapError> {
    let (file, line) = raw
        .rsplit_once(':')
        .ok_or_else(|| DapError::Usage(format!("--break 要写成 <文件>:<行>，收到 {raw}")))?;
    let line: i64 = line
        .parse()
        .map_err(|_| DapError::Usage(format!("--break 的行号不是数字: {raw}")))?;
    if line < 1 {
        return Err(DapError::Usage(format!("--break 的行号从 1 开始: {raw}")));
    }
    let path = Path::new(file);
    let path = if path.is_absolute() {
        path.to_path_buf()
    } else {
        root.join(path)
    };
    Ok((path, line))
}

// ---- 快照 ----------------------------------------------------------------

#[derive(Debug, Default)]
struct StopInfo {
    reason: String,
    file: Option<String>,
    line: Option<i64>,
    function: Option<String>,
}

#[derive(Debug, Default)]
struct StackFrame {
    function: String,
    file: Option<String>,
    line: Option<i64>,
}

#[derive(Debug)]
struct Variable {
    name: String,
    value: String,
    type_name: Option<String>,
}

#[derive(Debug, Default)]
struct PrintResult {
    expression: String,
    value: Option<String>,
    type_name: Option<String>,
    error: Option<String>,
}

struct Snapshot {
    frame_id: i64,
    stop: StopInfo,
    stack: Vec<StackFrame>,
    variables: Vec<Variable>,
}

fn collect_snapshot(
    session: &mut Session<StdioTransport>,
    thread_id: i64,
    reason: &str,
) -> Result<Snapshot, DapError> {
    let seq = session.request("stackTrace", Some(json!({ "threadId": thread_id })))?;
    let stack = session.wait_response(seq)?;
    let frames = stack["body"]["stackFrames"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let stack_frames: Vec<StackFrame> = frames
        .iter()
        .map(|frame| StackFrame {
            function: frame["name"].as_str().unwrap_or("?").to_string(),
            file: frame["source"]["path"].as_str().map(str::to_string),
            line: frame["line"].as_i64(),
        })
        .collect();
    let frame_id = frames
        .first()
        .and_then(|frame| frame["id"].as_i64())
        .unwrap_or(0);
    let stop = StopInfo {
        reason: reason.to_string(),
        file: frames
            .first()
            .and_then(|frame| frame["source"]["path"].as_str())
            .map(str::to_string),
        line: frames.first().and_then(|frame| frame["line"].as_i64()),
        function: frames
            .first()
            .and_then(|frame| frame["name"].as_str())
            .map(str::to_string),
    };

    let variables = if frame_id == 0 {
        Vec::new()
    } else {
        let seq = session.request("scopes", Some(json!({ "frameId": frame_id })))?;
        let scopes = session.wait_response(seq)?;
        let scope = scopes["body"]["scopes"]
            .as_array()
            .and_then(|scopes| {
                scopes
                    .iter()
                    .find(|scope| scope["name"] == "Locals")
                    .or_else(|| {
                        scopes
                            .iter()
                            .find(|scope| scope["presentationHint"] == "locals")
                    })
                    .or_else(|| scopes.first())
            })
            .and_then(|scope| scope["variablesReference"].as_i64());
        match scope {
            Some(reference) if reference > 0 => {
                let seq = session.request(
                    "variables",
                    Some(json!({ "variablesReference": reference })),
                )?;
                let body = session.wait_response(seq)?;
                body["body"]["variables"]
                    .as_array()
                    .map(|variables| {
                        variables
                            .iter()
                            .map(|variable| Variable {
                                name: variable["name"].as_str().unwrap_or("?").to_string(),
                                value: variable["value"].as_str().unwrap_or("").to_string(),
                                type_name: variable["type"].as_str().map(str::to_string),
                            })
                            .collect()
                    })
                    .unwrap_or_default()
            }
            // 只取一层：容器类型不递归展开，避免输出从 2 KB 涨到 8 KB。
            _ => Vec::new(),
        }
    };

    Ok(Snapshot {
        frame_id,
        stop,
        stack: stack_frames,
        variables,
    })
}

fn evaluate_prints(
    session: &mut Session<StdioTransport>,
    frame_id: i64,
    prints: &[String],
) -> Vec<PrintResult> {
    prints
        .iter()
        .map(|expression| {
            let seq = match session.request(
                "evaluate",
                Some(json!({
                    "expression": expression,
                    "frameId": frame_id,
                    "context": "repl",
                })),
            ) {
                Ok(seq) => seq,
                Err(err) => {
                    return PrintResult {
                        expression: expression.clone(),
                        error: Some(err.message()),
                        ..PrintResult::default()
                    };
                }
            };
            match session.wait_response(seq) {
                Ok(response) => PrintResult {
                    expression: expression.clone(),
                    value: response["body"]["result"].as_str().map(str::to_string),
                    type_name: response["body"]["type"].as_str().map(str::to_string),
                    error: None,
                },
                Err(err) => PrintResult {
                    expression: expression.clone(),
                    value: None,
                    type_name: None,
                    error: Some(err.message()),
                },
            }
        })
        .collect()
}

// ---- 输出 ----------------------------------------------------------------

#[derive(Default)]
struct Report {
    state: &'static str,
    stop: Option<StopInfo>,
    stack: Vec<StackFrame>,
    variables: Vec<Variable>,
    prints: Vec<PrintResult>,
}

fn render(options: &Options, adapter: &Value, report: &Report) {
    if options.json {
        let value = render_json(adapter, report);
        match serde_json::to_string_pretty(&value) {
            Ok(text) => println!("{text}"),
            Err(err) => eprintln!("错误: 序列化输出失败: {err}"),
        }
    } else {
        print!("{}", render_text(adapter, report));
    }
}

fn render_json(adapter: &Value, report: &Report) -> Value {
    let mut out = json!({ "state": report.state, "adapter": adapter });
    if let Some(stop) = &report.stop {
        out["stop"] = json!({
            "reason": stop.reason,
            "file": stop.file,
            "line": stop.line,
            "function": stop.function,
        });
        out["stack"] = Value::Array(
            report
                .stack
                .iter()
                .map(|frame| {
                    json!({
                        "function": frame.function,
                        "file": frame.file,
                        "line": frame.line,
                    })
                })
                .collect(),
        );
        out["variables"] = Value::Array(
            report
                .variables
                .iter()
                .map(|variable| {
                    json!({
                        "name": variable.name,
                        "value": variable.value,
                        "type": variable.type_name,
                    })
                })
                .collect(),
        );
    }
    if !report.prints.is_empty() {
        out["prints"] = Value::Array(
            report
                .prints
                .iter()
                .map(|print| {
                    json!({
                        "expression": print.expression,
                        "value": print.value,
                        "type": print.type_name,
                        "error": print.error,
                    })
                })
                .collect(),
        );
    }
    out
}

fn render_text(adapter: &Value, report: &Report) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "适配器: {}\n",
        adapter["command"].as_str().unwrap_or("?")
    ));
    match report.state {
        "stopped" => {
            let stop = report.stop.as_ref();
            let location = match stop {
                Some(stop) => format!(
                    "{}:{}",
                    stop.file.as_deref().unwrap_or("?"),
                    stop.line.unwrap_or(0)
                ),
                None => "?".to_string(),
            };
            out.push_str(&format!(
                "停在 {location}（{}）\n",
                stop.map(|stop| stop.reason.as_str()).unwrap_or("paused")
            ));
            if !report.stack.is_empty() {
                out.push_str("栈:\n");
                for (index, frame) in report.stack.iter().enumerate() {
                    let place = match (&frame.file, frame.line) {
                        (Some(file), Some(line)) => format!("{file}:{line}"),
                        _ => "?".to_string(),
                    };
                    out.push_str(&format!("  #{index} {}  {place}\n", frame.function));
                }
            }
            if !report.variables.is_empty() {
                out.push_str("局部变量:\n");
                for variable in &report.variables {
                    let type_name = variable
                        .type_name
                        .as_deref()
                        .map(|name| format!(" ({name})"))
                        .unwrap_or_default();
                    out.push_str(&format!(
                        "  {} = {}{type_name}\n",
                        variable.name, variable.value
                    ));
                }
            }
        }
        "running" => out.push_str("步进中程序结束，没有快照\n"),
        _ => out.push_str("程序已结束，没有停在断点\n"),
    }
    for print in &report.prints {
        match (&print.value, &print.error) {
            (Some(value), _) => {
                let type_name = print
                    .type_name
                    .as_deref()
                    .map(|name| format!(" ({name})"))
                    .unwrap_or_default();
                out.push_str(&format!("{} = {value}{type_name}\n", print.expression));
            }
            (None, Some(error)) => {
                out.push_str(&format!("{} = 求值失败: {error}\n", print.expression));
            }
            (None, None) => out.push_str(&format!("{} = ?\n", print.expression)),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::{EXIT_DAP, EXIT_HOST, EXIT_USAGE};

    fn options() -> Options {
        Options {
            id: None,
            worktree: PathBuf::from("/proj"),
            breaks: Vec::new(),
            steps: None,
            prints: Vec::new(),
            config: None,
            program: None,
            adapter_cmd: None,
            data_dir: None,
            timeout: Duration::from_secs(30),
            json: false,
        }
    }

    #[test]
    fn split_command_handles_quotes_and_spaces() {
        assert_eq!(
            split_command("python -m debugpy.adapter").unwrap(),
            (
                "python".to_string(),
                vec!["-m".to_string(), "debugpy.adapter".to_string()]
            )
        );
        assert_eq!(
            split_command(r#""/opt/my tools/dbg" --port 1"#).unwrap(),
            (
                "/opt/my tools/dbg".to_string(),
                vec!["--port".to_string(), "1".to_string()]
            )
        );
        assert!(split_command("   ").is_err());
        assert!(split_command(r#""/opt/dbg"#).is_err());
    }

    #[test]
    fn breakpoints_group_by_file_with_relative_paths() {
        let mut options = options();
        options.breaks = vec![
            "src/a.cs:12".to_string(),
            "src/a.cs:40".to_string(),
            "/abs/b.cs:3".to_string(),
        ];
        let groups = breakpoint_groups(&options).unwrap();
        // 分组按文件路径字典序，绝对路径 `/abs` 排在 `/proj` 前面。
        assert_eq!(
            groups,
            vec![
                (PathBuf::from("/abs/b.cs"), vec![3]),
                (PathBuf::from("/proj/src/a.cs"), vec![12, 40]),
            ]
        );
        assert!(parse_breakpoint("no-line", Path::new("/p")).is_err());
        assert!(parse_breakpoint("a.cs:0", Path::new("/p")).is_err());
        assert!(parse_breakpoint("a.cs:x", Path::new("/p")).is_err());
    }

    #[test]
    fn launch_config_takes_request_out_of_arguments() {
        let mut options = options();
        options.config = Some(r#"{"request":"attach","processId":42}"#.to_string());
        let (command, arguments) = launch_config(&options).unwrap();
        assert_eq!(command, "attach");
        assert_eq!(arguments, json!({ "processId": 42 }));

        options.config = Some(r#"{"program":"/x/a.py"}"#.to_string());
        options.program = Some(PathBuf::from("/y/b.py"));
        let (command, arguments) = launch_config(&options).unwrap();
        assert_eq!(command, "launch");
        assert_eq!(arguments["program"], "/y/b.py");

        options.program = None;
        options.config = Some(r#"{"program":""}"#.to_string());
        assert!(launch_config(&options).is_err());
        options.config = Some(r#"{"request":"run","program":"/x"}"#.to_string());
        assert!(launch_config(&options).is_err());
    }

    #[test]
    fn exit_codes_follow_the_three_state_contract() {
        assert_eq!(EXIT_STOPPED, 10);
        assert_eq!(EXIT_OK, 0);
        assert_eq!(DapError::Usage(String::new()).exit_code(), EXIT_USAGE);
        assert_eq!(
            DapError::AdapterUnavailable(String::new()).exit_code(),
            EXIT_DAP
        );
        assert_eq!(DapError::Protocol(String::new()).exit_code(), EXIT_HOST);
        assert_eq!(DapError::Timeout.exit_code(), EXIT_HOST);
        let stopped = Report {
            state: "stopped",
            ..Report::default()
        };
        assert_eq!(render_json(&json!({}), &stopped)["state"], "stopped");
    }
}
