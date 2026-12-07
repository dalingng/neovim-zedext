//! DAP 传输与状态机：`Content-Length` 帧、请求/事件分开处理。
//!
//! 阶段的划分刻意**不写死事件顺序**：`initialized` 有的适配器（debugpy）在 `launch`
//! 之后才发，规范里则应在 `initialize` 响应之后立刻发；两种都按「收到就处理」对待。
//! 除了等 `terminated`，这里不写「阻塞等某个事件、超时即失败」的分支。

use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use serde_json::Value;

/// 调试链路上的三类失败：适配器起不来、协议/宿主错、超时。
#[derive(Debug)]
pub enum DapError {
    /// 参数不对（`--break` 格式、`--config` 内容）→ 退出码 2。
    Usage(String),
    /// 适配器命令不存在、起不来 → 退出码 7。
    AdapterUnavailable(String),
    /// 协议帧坏了、适配器回了错误响应 → 退出码 3。
    Protocol(String),
    /// 超过 `--timeout` 仍没拿到答案 → 退出码 3。
    Timeout,
}

impl DapError {
    pub fn message(&self) -> String {
        match self {
            Self::Usage(message) | Self::AdapterUnavailable(message) | Self::Protocol(message) => {
                message.clone()
            }
            Self::Timeout => "等待调试适配器超时".to_string(),
        }
    }

    pub fn exit_code(&self) -> i32 {
        match self {
            Self::Usage(_) => 2,
            Self::AdapterUnavailable(_) => 7,
            Self::Protocol(_) | Self::Timeout => 3,
        }
    }
}

/// 一次「跑到停下或结束」的结果。
#[derive(Debug, PartialEq)]
pub enum StopOutcome {
    /// 停在断点/单步上，带线程号与停下原因。
    Stopped { thread_id: i64, reason: String },
    /// 被调试程序已经结束。
    Exited,
}

/// 适配器进程的抽象：真实实现是 stdio 子进程，测试里换成脚本化的假适配器。
pub trait Transport {
    fn send(&mut self, message: &Value) -> Result<(), DapError>;
    fn recv(&mut self) -> Result<Value, DapError>;
}

/// stdio 传输：写 `Content-Length` 帧到适配器 stdin，读线程把帧送到 channel。
pub struct StdioTransport {
    child: Child,
    /// 需要能主动 drop 掉来给适配器发 EOF，所以是 `Option`。
    stdin: Option<ChildStdin>,
    frames: Receiver<Result<Value, String>>,
    deadline: Instant,
    stderr_tail: Arc<Mutex<String>>,
    command_line: String,
}

impl StdioTransport {
    /// 起适配器进程。命令不存在在这里就报 `AdapterUnavailable`（对应退出码 7）。
    pub fn spawn(command: &str, arguments: &[String], deadline: Instant) -> Result<Self, DapError> {
        let mut child = Command::new(command)
            .args(arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|err| {
                DapError::AdapterUnavailable(format!("调试适配器起不来（{command}）: {err}"))
            })?;
        let stdin = child.stdin.take().expect("刚设为 piped");
        let stdout = child.stdout.take().expect("刚设为 piped");
        let stderr = child.stderr.take().expect("刚设为 piped");

        let (tx, frames) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                match read_frame(&mut reader) {
                    Ok(Some(value)) => {
                        if tx.send(Ok(value)).is_err() {
                            return;
                        }
                    }
                    // EOF：适配器正常退出。
                    Ok(None) => return,
                    Err(err) => {
                        let _ = tx.send(Err(err));
                        return;
                    }
                }
            }
        });

        // 适配器的报错都在 stderr，留最后 4 KiB 供出错时回显。
        let stderr_tail = Arc::new(Mutex::new(String::new()));
        let tail = Arc::clone(&stderr_tail);
        std::thread::spawn(move || {
            let mut reader = BufReader::new(stderr);
            let mut buf = [0u8; 4096];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) => return,
                    Ok(n) => {
                        let text = String::from_utf8_lossy(&buf[..n]).into_owned();
                        let mut tail = tail.lock().expect("stderr 锁");
                        tail.push_str(&text);
                        if tail.len() > 4096 {
                            let cut = tail.len() - 4096;
                            let cut = tail
                                .char_indices()
                                .map(|(i, _)| i)
                                .find(|i| *i >= cut)
                                .unwrap_or(0);
                            tail.drain(..cut);
                        }
                    }
                    Err(_) => return,
                }
            }
        });

        let command_line = std::iter::once(command.to_string())
            .chain(arguments.iter().cloned())
            .collect::<Vec<_>>()
            .join(" ");
        Ok(Self {
            child,
            stdin: Some(stdin),
            frames,
            deadline,
            stderr_tail,
            command_line,
        })
    }

    /// 收尾：关 stdin（适配器读到 EOF 会自己退），短期等不到就杀掉。
    pub fn shutdown(&mut self) {
        if let Some(mut stdin) = self.stdin.take() {
            let _ = stdin.flush();
            drop(stdin);
        }
        let wait_until = Instant::now() + std::time::Duration::from_secs(2);
        while Instant::now() < wait_until {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => std::thread::sleep(std::time::Duration::from_millis(20)),
                Err(_) => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    fn remaining(&self) -> Result<std::time::Duration, DapError> {
        let now = Instant::now();
        if now >= self.deadline {
            return Err(DapError::Timeout);
        }
        Ok(self.deadline - now)
    }

    /// 起适配器时用的完整命令行，写进输出以便复现。
    pub fn command_line(&self) -> String {
        self.command_line.clone()
    }

    pub fn stderr_tail(&self) -> String {
        self.stderr_tail
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }
}

impl Drop for StdioTransport {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Transport for StdioTransport {
    fn send(&mut self, message: &Value) -> Result<(), DapError> {
        let body = serde_json::to_vec(message)
            .map_err(|err| DapError::Protocol(format!("请求序列化失败: {err}")))?;
        let stdin = self
            .stdin
            .as_mut()
            .ok_or_else(|| DapError::Protocol("适配器 stdin 已经关闭".to_string()))?;
        stdin
            .write_all(format!("Content-Length: {}\r\n\r\n", body.len()).as_bytes())
            .and_then(|_| stdin.write_all(&body))
            .and_then(|_| stdin.flush())
            .map_err(|err| DapError::Protocol(format!("写适配器失败: {err}{}", self.stderr_hint())))
    }

    fn recv(&mut self) -> Result<Value, DapError> {
        let wait = self.remaining()?;
        match self.frames.recv_timeout(wait) {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(err)) => Err(DapError::Protocol(format!("读适配器失败: {err}"))),
            Err(RecvTimeoutError::Timeout) => Err(DapError::Timeout),
            Err(RecvTimeoutError::Disconnected) => Err(DapError::Protocol(format!(
                "适配器没有响应就退出了{}",
                self.stderr_hint()
            ))),
        }
    }
}

impl StdioTransport {
    fn stderr_hint(&self) -> String {
        let tail = self.stderr_tail();
        let tail = tail.trim();
        if tail.is_empty() {
            String::new()
        } else {
            format!("\n适配器 stderr:\n{tail}")
        }
    }
}

/// 读一条 `Content-Length` 帧；EOF 返回 `None`。
pub fn read_frame<R: BufRead>(reader: &mut R) -> Result<Option<Value>, String> {
    let mut length = None;
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .map_err(|err| format!("读帧头失败: {err}"))?;
        if n == 0 {
            return Ok(None);
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            break;
        }
        if line.len() >= 15 && line[..15].eq_ignore_ascii_case("content-length:") {
            let value = &line[15..];
            length = Some(
                value
                    .trim()
                    .parse::<usize>()
                    .map_err(|err| format!("Content-Length 不是数字: {err}"))?,
            );
        }
    }
    let length = length.ok_or_else(|| "帧缺少 Content-Length 头".to_string())?;
    let mut body = vec![0u8; length];
    reader
        .read_exact(&mut body)
        .map_err(|err| format!("读帧体失败（期望 {length} 字节）: {err}"))?;
    serde_json::from_slice(&body)
        .map(Some)
        .map_err(|err| format!("帧体不是合法 JSON: {err}"))
}

/// 一次 DAP 会话：发请求（记 seq）、按需收帧。
pub struct Session<T: Transport> {
    transport: T,
    seq: i64,
    deferred: VecDeque<Value>,
}

impl<T: Transport> Session<T> {
    pub fn new(transport: T) -> Self {
        Self {
            transport,
            seq: 0,
            deferred: VecDeque::new(),
        }
    }

    pub fn transport(&self) -> &T {
        &self.transport
    }

    pub fn transport_mut(&mut self) -> &mut T {
        &mut self.transport
    }

    /// 发一条请求，返回它的 seq；不等待响应。
    pub fn request(&mut self, command: &str, arguments: Option<Value>) -> Result<i64, DapError> {
        self.seq += 1;
        let seq = self.seq;
        let mut message = serde_json::json!({
            "seq": seq,
            "type": "request",
            "command": command,
        });
        if let Some(arguments) = arguments {
            message["arguments"] = arguments;
        }
        self.transport.send(&message)?;
        Ok(seq)
    }

    /// 收下一帧：先吐之前被推迟的帧，再读传输层。
    pub fn next_message(&mut self) -> Result<Value, DapError> {
        if let Some(value) = self.deferred.pop_front() {
            return Ok(value);
        }
        self.transport.recv()
    }

    /// 等某条请求的响应；期间收到的事件先存起来，留给 `next_message`。
    ///
    /// 先扫一遍推迟队列再读传输层：直接 `pop` 再 `push_back` 会在同一个帧上打转。
    pub fn wait_response(&mut self, seq: i64) -> Result<Value, DapError> {
        let mut keep = VecDeque::new();
        while let Some(message) = self.deferred.pop_front() {
            if is_response_to(&message, seq) {
                self.deferred.append(&mut keep);
                return check_response(message, seq);
            }
            keep.push_back(message);
        }
        self.deferred = keep;
        loop {
            let message = self.transport.recv()?;
            if is_response_to(&message, seq) {
                return check_response(message, seq);
            }
            self.deferred.push_back(message);
        }
    }
}

fn is_response_to(message: &Value, seq: i64) -> bool {
    message["type"] == "response" && message["request_seq"].as_i64() == Some(seq)
}

fn check_response(message: Value, seq: i64) -> Result<Value, DapError> {
    if message["success"].as_bool() == Some(false) {
        let msg = message["message"]
            .as_str()
            .or_else(|| message["body"]["error"].as_str())
            .unwrap_or("适配器拒绝了这个请求");
        return Err(DapError::Protocol(format!("{msg}（{seq}）")));
    }
    Ok(message)
}

/// 一次「跑到停下」需要的入参。
pub struct RunPlan<'a> {
    /// `launch` 或 `attach`（来自 `--config` 的 `request` 字段）。
    pub command: &'a str,
    /// 除 `request` 外的全部字段，原样作为 DAP 请求参数。
    pub arguments: Value,
    /// 断点，按文件分组。
    pub breakpoints: &'a [(std::path::PathBuf, Vec<i64>)],
}

/// 握手并跑到第一次停下：`initialize` → `launch` →（收到 `initialized` 就设断点 + `configurationDone`）→ `stopped`/`terminated`。
pub fn run_to_first_stop<T: Transport>(
    session: &mut Session<T>,
    plan: &RunPlan<'_>,
) -> Result<StopOutcome, DapError> {
    let seq = session.request(
        "initialize",
        Some(serde_json::json!({
            "clientID": "zedext",
            "clientName": "zedext",
            "adapterID": "zedext",
            "pathFormat": "path",
            "linesStartAt1": true,
            "columnsStartAt1": true,
            "supportsRunInTerminalRequest": false,
            "supportsVariableType": true,
        })),
    )?;
    session.wait_response(seq)?;
    // 规范里 initialized 在 initialize 响应后立刻发，debugpy 则要等 launch；
    // 这里先发 launch 再进事件循环，两种顺序都能接住。
    session.request(plan.command, Some(plan.arguments.clone()))?;
    let mut configured = false;
    wait_stop(session, &mut configured, plan.breakpoints)
}

/// 单步一次并等下一次停下；返回 `Exited` 表示步进中程序结束了。
pub fn step_once<T: Transport>(
    session: &mut Session<T>,
    thread_id: i64,
) -> Result<StopOutcome, DapError> {
    session.request("next", Some(serde_json::json!({ "threadId": thread_id })))?;
    let mut configured = true;
    wait_stop(session, &mut configured, &[])
}

fn wait_stop<T: Transport>(
    session: &mut Session<T>,
    configured: &mut bool,
    breakpoints: &[(std::path::PathBuf, Vec<i64>)],
) -> Result<StopOutcome, DapError> {
    loop {
        let message = session.next_message()?;
        match message["type"].as_str() {
            Some("event") => match message["event"].as_str() {
                Some("initialized") => {
                    if !*configured {
                        set_breakpoints(session, breakpoints)?;
                        let seq =
                            session.request("configurationDone", Some(serde_json::json!({})))?;
                        session.wait_response(seq)?;
                        *configured = true;
                    }
                }
                Some("stopped") => {
                    let thread_id = message["body"]["threadId"].as_i64().unwrap_or(1);
                    let reason = message["body"]["reason"]
                        .as_str()
                        .unwrap_or("paused")
                        .to_string();
                    return Ok(StopOutcome::Stopped { thread_id, reason });
                }
                Some("terminated") => return Ok(StopOutcome::Exited),
                // output / module / thread / process 等一律忽略。
                _ => {}
            },
            Some("response") if message["success"].as_bool() == Some(false) => {
                let text = message["message"]
                    .as_str()
                    .or_else(|| message["body"]["error"].as_str())
                    .unwrap_or("适配器返回失败");
                return Err(DapError::Protocol(format!(
                    "{} 请求失败: {text}",
                    message["command"].as_str().unwrap_or("?")
                )));
            }
            _ => {}
        }
    }
}

fn set_breakpoints<T: Transport>(
    session: &mut Session<T>,
    breakpoints: &[(std::path::PathBuf, Vec<i64>)],
) -> Result<(), DapError> {
    for (path, lines) in breakpoints {
        let points: Vec<Value> = lines
            .iter()
            .map(|line| serde_json::json!({ "line": line }))
            .collect();
        let seq = session.request(
            "setBreakpoints",
            Some(serde_json::json!({
                "source": { "path": path.to_string_lossy() },
                "breakpoints": points,
            })),
        )?;
        session.wait_response(seq)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// 假适配器：收到请求时按脚本吐出响应/事件，两种 initialized 顺序都能演。
    struct FakeAdapter {
        /// 收到 `initialize` 时额外吐什么（标准顺序会把 `initialized` 放这里）。
        on_initialize: Vec<Value>,
        /// 收到 `launch` 时额外吐什么（debugpy 变体把 `initialized` 放这里）。
        on_launch: Vec<Value>,
        queue: VecDeque<Value>,
        sent: Vec<Value>,
        /// 下一个响应该回给哪个请求：用请求里的 command 反查 seq。
        pending: Vec<i64>,
        stopped_sent: bool,
    }

    impl FakeAdapter {
        fn new(on_initialize: Vec<Value>, on_launch: Vec<Value>) -> Self {
            Self {
                on_initialize,
                on_launch,
                queue: VecDeque::new(),
                sent: Vec::new(),
                pending: Vec::new(),
                stopped_sent: false,
            }
        }

        fn respond(&mut self, seq: i64, body: Value) {
            self.queue.push_back(json!({
                "seq": 0,
                "type": "response",
                "request_seq": seq,
                "success": true,
                "command": "x",
                "body": body,
            }));
        }
    }

    impl Transport for FakeAdapter {
        fn send(&mut self, message: &Value) -> Result<(), DapError> {
            self.sent.push(message.clone());
            let seq = message["seq"].as_i64().unwrap_or(0);
            match message["command"].as_str().unwrap_or("") {
                "initialize" => {
                    self.respond(seq, json!({}));
                    for event in self.on_initialize.clone() {
                        self.queue.push_back(event);
                    }
                }
                "launch" => {
                    // 规范顺序下 launch 响应立刻回；debugpy 变体压到 configurationDone 之后。
                    if self.on_launch.is_empty() {
                        self.respond(seq, json!({}));
                    } else {
                        self.pending.push(seq);
                        for event in self.on_launch.clone() {
                            self.queue.push_back(event);
                        }
                    }
                }
                "configurationDone" => {
                    self.respond(seq, json!({}));
                    for seq in std::mem::take(&mut self.pending) {
                        self.respond(seq, json!({}));
                    }
                    self.queue.push_back(json!({
                        "seq": 0,
                        "type": "event",
                        "event": "stopped",
                        "body": { "reason": "breakpoint", "threadId": 7 },
                    }));
                    self.stopped_sent = true;
                }
                other => self.respond(seq, json!({ "command": other })),
            }
            Ok(())
        }

        fn recv(&mut self) -> Result<Value, DapError> {
            self.queue.pop_front().ok_or_else(|| {
                DapError::Protocol("假适配器没有更多帧（客户端在等不该等的东西）".into())
            })
        }
    }

    fn plan() -> (std::path::PathBuf, Vec<(std::path::PathBuf, Vec<i64>)>) {
        let path = std::path::PathBuf::from("/x/sample.cs");
        (path.clone(), vec![(path, vec![3])])
    }

    #[test]
    fn standard_order_initialized_before_launch() {
        let initialized = json!({ "seq": 0, "type": "event", "event": "initialized" });
        let mut session = Session::new(FakeAdapter::new(vec![initialized], vec![]));
        let (_path, breakpoints) = plan();
        let outcome = run_to_first_stop(
            &mut session,
            &RunPlan {
                command: "launch",
                arguments: json!({ "program": "/x/a" }),
                breakpoints: &breakpoints,
            },
        )
        .unwrap();
        assert_eq!(
            outcome,
            StopOutcome::Stopped {
                thread_id: 7,
                reason: "breakpoint".into()
            }
        );
        let commands: Vec<&str> = session
            .transport()
            .sent
            .iter()
            .map(|m| m["command"].as_str().unwrap_or(""))
            .collect();
        // 断点必须在 configurationDone 之前设好。
        let bp = commands
            .iter()
            .position(|c| *c == "setBreakpoints")
            .unwrap();
        let done = commands
            .iter()
            .position(|c| *c == "configurationDone")
            .unwrap();
        assert!(bp < done, "{commands:?}");
    }

    #[test]
    fn debugpy_order_initialized_after_launch() {
        let initialized = json!({ "seq": 0, "type": "event", "event": "initialized" });
        let mut session = Session::new(FakeAdapter::new(vec![], vec![initialized]));
        let (_path, breakpoints) = plan();
        let outcome = run_to_first_stop(
            &mut session,
            &RunPlan {
                command: "launch",
                arguments: json!({ "program": "/x/a" }),
                breakpoints: &breakpoints,
            },
        )
        .unwrap();
        assert_eq!(
            outcome,
            StopOutcome::Stopped {
                thread_id: 7,
                reason: "breakpoint".into()
            }
        );
        assert!(session.transport().stopped_sent);
    }

    #[test]
    fn terminated_without_stop_reports_exit() {
        /// 断点永不命中的适配器：initialize 响应后一直跑到 terminated。
        struct ExitAdapter {
            queue: Vec<Value>,
        }
        impl Transport for ExitAdapter {
            fn send(&mut self, message: &Value) -> Result<(), DapError> {
                if message["command"] == "initialize" {
                    let seq = message["seq"].as_i64().unwrap_or(0);
                    self.queue.push(json!({
                        "seq": 0,
                        "type": "response",
                        "request_seq": seq,
                        "success": true,
                        "command": "initialize",
                        "body": {},
                    }));
                }
                Ok(())
            }

            fn recv(&mut self) -> Result<Value, DapError> {
                if self.queue.is_empty() {
                    Ok(json!({ "seq": 0, "type": "event", "event": "terminated" }))
                } else {
                    Ok(self.queue.remove(0))
                }
            }
        }
        let mut session = Session::new(ExitAdapter { queue: Vec::new() });
        let outcome = run_to_first_stop(
            &mut session,
            &RunPlan {
                command: "launch",
                arguments: json!({}),
                breakpoints: &[],
            },
        )
        .unwrap();
        assert_eq!(outcome, StopOutcome::Exited);
    }

    #[test]
    fn frame_reader_parses_content_length() {
        let raw = b"Content-Length: 12\r\n\r\n{\"seq\": 1.0}";
        let mut reader = std::io::BufReader::new(&raw[..]);
        let value = read_frame(&mut reader).unwrap().unwrap();
        assert_eq!(value["seq"], 1.0);
        assert!(read_frame(&mut reader).unwrap().is_none());
    }
}
