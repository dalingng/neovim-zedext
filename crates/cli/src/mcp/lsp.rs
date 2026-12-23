//! 最小 LSP 客户端：`Content-Length` 帧的 JSON-RPC over stdio。
//!
//! 只用阻塞 IO 加一个读线程，不引 tokio / tower-lsp：MCP 客户端一次问一个工具，
//! 串行足够，省掉一整个 async 运行时栈。唯一并发的是「读线程收消息」——
//! 响应转给请求方，通知（`publishDiagnostics`）进缓存，服务端发来的请求就地回。

use std::collections::HashMap;
use std::hash::{Hash, Hasher};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{Value, json};

/// 初始化握手的上限：csharp-ls 载入工程可能要十几秒。
const INIT_TIMEOUT: Duration = Duration::from_secs(60);
/// 单个语义请求的上限。
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// 关闭一个子进程最多等多久。
const SHUTDOWN_WAIT: Duration = Duration::from_millis(500);
/// 错误里最多带多少字节的语言服务器 stderr（保留尾部，前面的进度噪音不要）。
const STDERR_TAIL_LIMIT: usize = 8 * 1024;

/// 一次 LSP 启动所需的信息：来自 Zed 扩展解析（`resolve_extension`）或 `--lsp`。
#[derive(Debug, Clone)]
pub struct LspCommand {
    pub command: String,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    pub init_options: Option<Value>,
    pub workspace_configuration: Option<Value>,
}

/// 已 `didOpen` 的一个文档：只留版本与内容指纹，正文不常驻。
struct OpenedDoc {
    path: PathBuf,
    version: i64,
    hash: u64,
}

/// 背景线程持续读干子进程 stderr，只在内存里留尾部，出错时原样交给调用方。
struct StderrCapture {
    data: Mutex<Vec<u8>>,
    done: Mutex<bool>,
    done_cv: Condvar,
}

impl StderrCapture {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            data: Mutex::new(Vec::new()),
            done: Mutex::new(false),
            done_cv: Condvar::new(),
        })
    }

    fn push(&self, chunk: &[u8]) {
        let mut data = self.data.lock().unwrap_or_else(|err| err.into_inner());
        data.extend_from_slice(chunk);
        if data.len() > STDERR_TAIL_LIMIT {
            let cut = data.len() - STDERR_TAIL_LIMIT;
            data.drain(..cut);
        }
    }

    fn finish(&self) {
        *self.done.lock().unwrap_or_else(|err| err.into_inner()) = true;
        self.done_cv.notify_all();
    }

    /// 等 stderr 读到 EOF（最多等 wait），返回去掉首尾空白后的内容。
    fn tail(&self, wait: Duration) -> String {
        let deadline = std::time::Instant::now() + wait;
        let mut done = self.done.lock().unwrap_or_else(|err| err.into_inner());
        while !*done {
            let now = std::time::Instant::now();
            if now >= deadline {
                break;
            }
            let (guard, _) = self
                .done_cv
                .wait_timeout(done, deadline - now)
                .unwrap_or_else(|err| err.into_inner());
            done = guard;
        }
        drop(done);
        let data = self.data.lock().unwrap_or_else(|err| err.into_inner());
        String::from_utf8_lossy(&data).trim().to_string()
    }
}

fn spawn_stderr(mut stderr: ChildStderr, capture: Arc<StderrCapture>) {
    thread::spawn(move || {
        let mut buf = [0u8; 4096];
        loop {
            match stderr.read(&mut buf) {
                Ok(0) => break,
                Ok(read) => capture.push(&buf[..read]),
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        capture.finish();
    });
}

fn attach_stderr(message: String, tail: &str) -> String {
    if tail.is_empty() {
        message
    } else {
        format!("{message}\n语言服务器 stderr：\n{tail}")
    }
}

/// 正文指纹。跨进程稳定不是需求（只在一次 MCP 会话里比前后两次读），用标准库即可。
fn content_hash(text: &str) -> u64 {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

/// 一个常驻的语言服务器进程。
pub struct Server {
    pub name: String,
    pub root: PathBuf,
    child: Child,
    stdin: Arc<Mutex<ChildStdin>>,
    stderr: Arc<StderrCapture>,
    rx: Receiver<Value>,
    diagnostics: Arc<Mutex<HashMap<String, Vec<Value>>>>,
    opened: HashMap<String, OpenedDoc>,
    next_id: i64,
    /// 本会话还没发过查询类请求（definition / references / hover）。索引没建完时服务端
    /// 静默回空，所以第一次查询要允许重试，之后不再等。
    cold_query_pending: bool,
    /// initialize 回来的能力表（记录用，暂不参与决策）。
    pub capabilities: Value,
}

impl Server {
    /// 起进程并完成 initialize / initialized 握手。
    pub fn start(name: &str, command: &LspCommand, root: &Path) -> Result<Self, String> {
        let mut cmd = Command::new(&command.command);
        cmd.args(&command.args);
        for (key, value) in &command.env {
            cmd.env(key, value);
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = cmd.spawn().map_err(|err| {
            format!(
                "启动语言服务器 {} 失败: {err}（检查是否在 PATH 里）",
                command.command
            )
        })?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "子进程没有 stdin".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "子进程没有 stdout".to_string())?;
        let child_stderr = child
            .stderr
            .take()
            .ok_or_else(|| "子进程没有 stderr".to_string())?;
        let stderr = StderrCapture::new();
        spawn_stderr(child_stderr, Arc::clone(&stderr));
        let stdin = Arc::new(Mutex::new(stdin));
        let diagnostics = Arc::new(Mutex::new(HashMap::new()));
        let (tx, rx) = mpsc::channel();
        spawn_reader(
            stdout,
            Arc::clone(&stdin),
            tx,
            Arc::clone(&diagnostics),
            command.workspace_configuration.clone(),
        );
        let mut server = Self {
            name: name.to_string(),
            root: root.to_path_buf(),
            child,
            stdin,
            stderr,
            rx,
            diagnostics,
            opened: HashMap::new(),
            next_id: 0,
            cold_query_pending: true,
            capabilities: Value::Null,
        };
        if let Err(err) = server.initialize(command.init_options.clone()) {
            return Err(server.with_stderr(err, Duration::from_millis(300)));
        }
        Ok(server)
    }

    fn with_stderr(&self, message: String, wait: Duration) -> String {
        let tail = self.stderr.tail(wait);
        attach_stderr(message, &tail)
    }

    /// 取走「冷启动首查」标记：只有本会话第一个查询类请求拿到 true。
    pub fn take_cold_query(&mut self) -> bool {
        std::mem::take(&mut self.cold_query_pending)
    }

    fn initialize(&mut self, init_options: Option<Value>) -> Result<(), String> {
        let root_uri = crate::mcp::file_uri(&self.root);
        let name = self
            .root
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| self.root.display().to_string());
        let mut params = json!({
            "processId": std::process::id(),
            "clientInfo": { "name": "zedext", "version": env!("CARGO_PKG_VERSION") },
            "rootUri": root_uri,
            "workspaceFolders": [{ "uri": root_uri, "name": name }],
            "capabilities": {
                "textDocument": {
                    "synchronization": { "dynamicRegistration": false, "didSave": false },
                    "definition": { "dynamicRegistration": false },
                    "references": { "dynamicRegistration": false },
                    "typeDefinition": { "dynamicRegistration": false },
                    "implementation": { "dynamicRegistration": false },
                    "hover": { "dynamicRegistration": false, "contentFormat": ["markdown", "plaintext"] },
                    "documentSymbol": { "dynamicRegistration": false, "hierarchicalDocumentSymbolSupport": true },
                    "rename": { "dynamicRegistration": false, "prepareSupport": false },
                    "codeAction": {
                        "dynamicRegistration": false,
                        "codeActionLiteralSupport": {
                            "codeActionKind": {
                                "valueSet": [
                                    "quickfix", "refactor", "source",
                                    "refactor.extract", "refactor.inline", "refactor.rewrite",
                                    "source.organizeImports"
                                ]
                            }
                        },
                        "isPreferredSupport": true,
                        "disabledSupport": true,
                        "dataSupport": true
                    },
                    "diagnostic": { "dynamicRegistration": true, "relatedDocumentSupport": false }
                },
                "workspace": { "configuration": true, "workspaceFolders": true }
            }
        });
        // 只有扩展真给了 initializationOptions 才发字段：发 null 有的服务端会拒绝。
        if let Some(options) = init_options {
            params["initializationOptions"] = options;
        }
        let result = self.request("initialize", params, INIT_TIMEOUT)?;
        // 能力表留着备用（例如以后按 diagnosticProvider 决定推/拉），现在只做记录。
        self.capabilities = result;
        if let Err(err) = self.notify("initialized", json!({})) {
            return Err(self.with_stderr(err, Duration::from_millis(100)));
        }
        Ok(())
    }

    /// 同步发一次请求，等到同 id 的响应或超时。
    pub fn request(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        self.next_id += 1;
        let id = self.next_id;
        let message = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        if let Err(err) = self.write(&message) {
            return Err(self.with_stderr(err, Duration::from_millis(100)));
        }
        let deadline = std::time::Instant::now() + timeout;
        loop {
            let remain = deadline.saturating_duration_since(std::time::Instant::now());
            if remain.is_zero() {
                return Err(format!("{method} 超时（{} ms）", timeout.as_millis()));
            }
            match self.rx.recv_timeout(remain) {
                Ok(message) if message.get("id").and_then(Value::as_i64) == Some(id) => {
                    if let Some(error) = message.get("error") {
                        let err = format!("{method} 返回错误: {error}");
                        return Err(self.with_stderr(err, Duration::ZERO));
                    }
                    return Ok(message.get("result").cloned().unwrap_or(Value::Null));
                }
                // 别的响应（多半是之前超时丢弃的请求）与迟到的消息：继续等。
                Ok(_) => continue,
                Err(RecvTimeoutError::Timeout) => {
                    let err = format!("{method} 超时（{} ms）", timeout.as_millis());
                    return Err(self.with_stderr(err, Duration::ZERO));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    let wait = Duration::from_millis(300);
                    let tail = self.stderr.tail(wait);
                    let mut err = format!("语言服务器 {} 已退出", self.name);
                    if tail.is_empty() {
                        err.push_str("（没收到 stderr：检查命令能否在扩展目录或 PATH 里直接跑）");
                    } else {
                        err.push_str("\n语言服务器 stderr：\n");
                        err.push_str(&tail);
                    }
                    return Err(err);
                }
            }
        }
    }

    pub fn notify(&mut self, method: &str, params: Value) -> Result<(), String> {
        let message = json!({ "jsonrpc": "2.0", "method": method, "params": params });
        self.write(&message)
    }

    fn write(&self, message: &Value) -> Result<(), String> {
        let mut stdin = self
            .stdin
            .lock()
            .map_err(|_| "写语言服务器时锁被污染".to_string())?;
        write_frame(&mut *stdin, message).map_err(|err| format!("写语言服务器失败: {err}"))
    }

    /// 保证服务端手里的这份文件是最新的。
    ///
    /// 按**内容**判变化（不按 mtime：同一秒内的写入、`touch` 都不可靠）：
    /// 没打开就 `didOpen`，内容变了就 `didChange` 且版本加一，没变一个字节都不发
    /// ——每次工具调用都无脑 `didChange` 会让服务端反复重算，等于刷屏。
    /// 正文读完即弃，只留内容指纹（hash）与版本，别把整份文件常驻内存。
    pub fn ensure_open(&mut self, path: &Path, language_id: &str) -> Result<String, String> {
        let uri = crate::mcp::file_uri(path);
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(err) => {
                // 打开之后被删/改名：先让服务端关掉，别拿旧文本继续答。
                if self.close(&uri) {
                    return Err(format!(
                        "读不到 {}：{err}（这个文件在打开后被删除或改名，已通知语言服务器关闭它；文件恢复后再查）",
                        path.display()
                    ));
                }
                return Err(format!("读文件 {} 失败: {err}", path.display()));
            }
        };
        let hash = content_hash(&text);
        let previous = self.opened.get(&uri).map(|doc| (doc.hash, doc.version));
        match previous {
            // 内容没变：什么都不发。
            Some((old_hash, _)) if old_hash == hash => Ok(uri),
            Some((_, old_version)) => {
                let version = old_version + 1;
                self.notify(
                    "textDocument/didChange",
                    json!({
                        "textDocument": { "uri": uri, "version": version },
                        // 整份文本（Full sync）：不改增量算 range，省掉一份常驻正文。
                        "contentChanges": [{ "text": text }],
                    }),
                )?;
                if let Some(doc) = self.opened.get_mut(&uri) {
                    doc.version = version;
                    doc.hash = hash;
                }
                Ok(uri)
            }
            None => {
                self.notify(
                    "textDocument/didOpen",
                    json!({
                        "textDocument": {
                            "uri": uri,
                            "languageId": language_id,
                            "version": 1,
                            "text": text,
                        }
                    }),
                )?;
                self.opened.insert(
                    uri.clone(),
                    OpenedDoc {
                        path: path.to_path_buf(),
                        version: 1,
                        hash,
                    },
                );
                Ok(uri)
            }
        }
    }

    /// 打开过但磁盘上已经没有的文件：发 `didClose` 并忘掉它。
    ///
    /// 工具入口在别处就会先报「文件不存在」，那时服务端还不知道，会继续拿旧文本
    /// 答下一次请求；所以每次工具调用前扫一遍已打开的文档。
    pub fn close_gone_documents(&mut self) {
        let gone: Vec<String> = self
            .opened
            .iter()
            .filter(|(_, doc)| !doc.path.is_file())
            .map(|(uri, _)| uri.clone())
            .collect();
        for uri in gone {
            self.close(&uri);
        }
    }

    /// 给服务端发 `didClose` 并从打开集合里移除；没打开过就返回 false。
    fn close(&mut self, uri: &str) -> bool {
        if self.opened.remove(uri).is_none() {
            return false;
        }
        let _ = self.notify(
            "textDocument/didClose",
            json!({ "textDocument": { "uri": uri } }),
        );
        true
    }

    /// push 型服务端送来的诊断（`publishDiagnostics`）。
    pub fn pushed_diagnostics(&self, uri: &str) -> Vec<Value> {
        self.diagnostics
            .lock()
            .map(|map| map.get(uri).cloned().unwrap_or_default())
            .unwrap_or_default()
    }

    /// 主动 pull 诊断；服务端不支持时返回错误，由调用方决定要不要吞掉。
    pub fn pull_diagnostics(&mut self, uri: &str) -> Result<Vec<Value>, String> {
        let result = self.request(
            "textDocument/diagnostic",
            json!({ "textDocument": { "uri": uri } }),
            REQUEST_TIMEOUT,
        )?;
        if result.get("kind").and_then(Value::as_str) == Some("unchanged") {
            return Ok(Vec::new());
        }
        Ok(result
            .get("items")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default())
    }

    /// 关掉服务端：`shutdown` 请求 + `exit` 通知，等不到就 kill。
    pub fn shutdown(&mut self) {
        let _ = self.request("shutdown", Value::Null, Duration::from_secs(2));
        let _ = self.notify("exit", Value::Null);
        let start = std::time::Instant::now();
        while start.elapsed() < SHUTDOWN_WAIT {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(20)),
                Err(_) => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        // 小概率：shutdown() 没走到这里（panic / 提前返回），别留下孤儿进程。
        if let Ok(None) = self.child.try_wait() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

/// 读线程：把响应转给请求方，通知进缓存，服务端请求就地回。
fn spawn_reader(
    stdout: ChildStdout,
    stdin: Arc<Mutex<ChildStdin>>,
    tx: Sender<Value>,
    diagnostics: Arc<Mutex<HashMap<String, Vec<Value>>>>,
    workspace_configuration: Option<Value>,
) {
    thread::spawn(move || {
        let mut reader = BufReader::new(stdout);
        while let Ok(Some(message)) = read_frame(&mut reader) {
            let method = message.get("method").and_then(Value::as_str);
            let has_id = message
                .get("id")
                .map(|id| !id.is_null() && !id.is_string())
                .unwrap_or(false);
            match (method, has_id) {
                (Some(method), true) => {
                    let reply = server_reply(method, &message, workspace_configuration.as_ref());
                    if let Ok(mut writer) = stdin.lock() {
                        let _ = write_frame(&mut *writer, &reply);
                    }
                }
                (Some("textDocument/publishDiagnostics"), false) => {
                    let params = message.get("params");
                    let uri = params.and_then(|p| p.get("uri")).and_then(Value::as_str);
                    let items = params
                        .and_then(|p| p.get("diagnostics"))
                        .and_then(Value::as_array);
                    if let (Some(uri), Some(items)) = (uri, items) {
                        if let Ok(mut map) = diagnostics.lock() {
                            map.insert(uri.to_string(), items.clone());
                        }
                    }
                }
                (Some(_), false) => {}
                (None, _) => {
                    if tx.send(message).is_err() {
                        break;
                    }
                }
            }
        }
    });
}

/// 服务端发来的请求：必须回，否则服务端可能一直等下去。
fn server_reply(method: &str, message: &Value, configuration: Option<&Value>) -> Value {
    let id = message.get("id").cloned().unwrap_or(Value::Null);
    let result = match method {
        "workspace/configuration" => {
            let count = message
                .get("params")
                .and_then(|params| params.get("items"))
                .and_then(Value::as_array)
                .map(|items| items.len())
                .unwrap_or(0);
            let value = configuration.cloned().unwrap_or(Value::Null);
            Value::Array(vec![value; count])
        }
        "workspace/workspaceFolders" => Value::Array(Vec::new()),
        "workspace/applyEdit" => json!({ "applied": false }),
        _ => Value::Null,
    };
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

/// 读一个 LSP 帧；EOF 时返回 `Ok(None)`。
fn read_frame(reader: &mut impl BufRead) -> Result<Option<Value>, String> {
    let mut content_length: Option<usize> = None;
    loop {
        let mut line = String::new();
        let read = reader
            .read_line(&mut line)
            .map_err(|err| format!("读语言服务器失败: {err}"))?;
        if read == 0 {
            return Ok(None);
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            break;
        }
        if let Some(rest) = line.strip_prefix("Content-Length:") {
            content_length = rest.trim().parse().ok();
        }
    }
    let length = content_length.ok_or_else(|| "帧里没有 Content-Length".to_string())?;
    let mut body = vec![0u8; length];
    reader
        .read_exact(&mut body)
        .map_err(|err| format!("读帧体失败: {err}"))?;
    serde_json::from_slice(&body)
        .map(Some)
        .map_err(|err| format!("语言服务器发来的不是合法 JSON: {err}"))
}

fn write_frame(writer: &mut impl Write, message: &Value) -> std::io::Result<()> {
    let body = serde_json::to_vec(message)?;
    write!(writer, "Content-Length: {}\r\n\r\n", body.len())?;
    writer.write_all(&body)?;
    writer.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn reads_content_length_frame() {
        let body = r#"{"jsonrpc":"2.0","id":1,"result":null}"#;
        let raw = format!("Content-Length: {}\r\n\r\n{}", body.len(), body);
        let mut reader = Cursor::new(raw.into_bytes());
        let message = read_frame(&mut reader).unwrap().unwrap();
        assert_eq!(message["id"], 1);
    }

    #[test]
    fn reads_eof_as_none() {
        let mut reader = Cursor::new(Vec::new());
        assert!(read_frame(&mut reader).unwrap().is_none());
    }

    #[test]
    fn rejects_frame_without_length() {
        let raw = b"Content-Type: application/json\r\n\r\n{}".to_vec();
        let mut reader = Cursor::new(raw);
        assert!(read_frame(&mut reader).is_err());
    }

    #[test]
    fn writes_frame_with_length_prefix() {
        let mut out = Vec::new();
        write_frame(&mut out, &json!({ "id": 7 })).unwrap();
        let text = String::from_utf8(out).unwrap();
        assert!(text.starts_with("Content-Length: 8\r\n\r\n"));
        assert!(text.ends_with(r#"{"id":7}"#));
    }

    #[test]
    fn replies_to_server_requests() {
        let reply = server_reply(
            "workspace/configuration",
            &json!({ "id": 3, "params": { "items": [{}, {}] } }),
            Some(&json!({ "a": 1 })),
        );
        assert_eq!(reply["id"], 3);
        assert_eq!(reply["result"].as_array().unwrap().len(), 2);
        let reply = server_reply("workspace/applyEdit", &json!({ "id": "s" }), None);
        assert_eq!(reply["result"]["applied"], false);
    }
}
