//! `zedext mcp`：stdio MCP server，把语言服务器的语义能力交给 agent。
//!
//! 帧格式是 MCP 规范的 stdio transport：**每行一个 JSON**（JSON-lines），
//! 不是 LSP 的 `Content-Length` 头。读的时候两种都接受（防手脚），写只写 JSON-lines。
//!
//! 工具四个：`definition` / `references` / `hover` / `diagnostics`，
//! 参数 `{ file, line, column }`（1-based，column 按字节）。
//!
//! LSP 命令来自 Zed 扩展解析（`zedext-host::resolve_extension`，也就是 `zedext resolve`
//! 那条路），`--lsp` 可手动覆盖；进程按「客户端名 + 项目根」懒启动并复用。

mod lsp;

use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use zedext_host::{Host, ResolveRequest, WasmtimeHost, installed_wasm_path};
use zedext_registry::manifest;

use lsp::{LspCommand, Server};

/// 启动参数，由 clap 子命令提供。
#[derive(Debug, Clone, Default)]
pub struct Options {
    pub data_dir: Option<PathBuf>,
    /// `--lsp "csharp-ls --stdio"`：跳过 Zed 扩展解析，直接起这个命令。
    pub lsp: Option<String>,
    /// `--settings`：JSON，既当扩展的 LSP settings，也当 `--lsp` 的 initializationOptions。
    pub settings: Option<String>,
}

/// 诊断的重试预算：只做 pull 的服务端冷启动要载入工程。
const DIAGNOSTICS_TIMEOUT: Duration = Duration::from_secs(30);
const DIAGNOSTICS_INTERVAL: Duration = Duration::from_millis(500);

/// 三个查询工具的冷启动重试：语言服务器索引没建完时会**静默回空**（不是报错），
/// 只在会话第一次查询、且结果为空时重试，最多 2 次、间隔 1.5 s（合计 ≤ 3 s）。
const COLD_RETRY_ATTEMPTS: usize = 2;
const COLD_RETRY_INTERVAL: Duration = Duration::from_millis(1500);

/// 一条工具的完整执行结果，由 `tools/call` 包成 MCP 的 content。
type ToolResult = Result<Value, String>;

pub fn run(options: Options) -> i32 {
    let mut sessions = match Sessions::new(options) {
        Ok(sessions) => sessions,
        Err(err) => {
            eprintln!("错误: {err}");
            return 2;
        }
    };
    let stdin = std::io::stdin();
    let mut reader = stdin.lock();
    let stdout = std::io::stdout();
    let mut writer = std::io::BufWriter::new(stdout.lock());
    loop {
        match read_message(&mut reader) {
            Ok(Some(message)) => {
                if let Some(reply) = respond(&message, &mut sessions)
                    && let Err(err) = write_message(&mut writer, &reply)
                {
                    eprintln!("错误: 写 stdout 失败: {err}");
                    break;
                }
            }
            Ok(None) => break,
            Err(err) => {
                eprintln!("错误: 读 stdin 失败: {err}");
                break;
            }
        }
    }
    // EOF：MCP 客户端要走了，把 LSP 子进程都收干净再退。
    sessions.shutdown();
    0
}

/// 读一条 MCP 消息。规范是每行一个 JSON；`Content-Length` 头也认（宽松输入）。
fn read_message(reader: &mut impl BufRead) -> Result<Option<Value>, String> {
    loop {
        let mut line = String::new();
        let read = reader.read_line(&mut line).map_err(|err| err.to_string())?;
        if read == 0 {
            return Ok(None);
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("Content-Length:") {
            let length: usize = rest
                .trim()
                .parse()
                .map_err(|_| format!("Content-Length 不是数字: {rest:?}"))?;
            let mut blank = String::new();
            reader
                .read_line(&mut blank)
                .map_err(|err| err.to_string())?;
            let mut body = vec![0u8; length];
            reader
                .read_exact(&mut body)
                .map_err(|err| err.to_string())?;
            return serde_json::from_slice(&body)
                .map(Some)
                .map_err(|err| format!("请求不是合法 JSON: {err}"));
        }
        return serde_json::from_str(line)
            .map(Some)
            .map_err(|err| format!("请求不是合法 JSON: {err}"));
    }
}

fn write_message(writer: &mut impl Write, message: &Value) -> std::io::Result<()> {
    serde_json::to_writer(&mut *writer, message)?;
    writer.write_all(b"\n")?;
    writer.flush()
}

/// 处理一条消息；通知与响应返回 None。
fn respond(message: &Value, sessions: &mut Sessions) -> Option<Value> {
    let id = message.get("id")?.clone();
    let method = message.get("method")?.as_str()?;
    let params = message.get("params").cloned().unwrap_or(Value::Null);
    let result = match method {
        "initialize" => Ok(initialize_result(&params)),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tools() })),
        "tools/call" => Ok(tools_call(&params, sessions)),
        other => Err((-32601, format!("未知方法：{other}"))),
    };
    match result {
        Ok(result) => Some(json!({ "jsonrpc": "2.0", "id": id, "result": result })),
        Err((code, message)) => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": code, "message": message },
        })),
    }
}

fn initialize_result(params: &Value) -> Value {
    let requested = params
        .get("protocolVersion")
        .and_then(Value::as_str)
        .filter(|version| !version.is_empty());
    json!({
        "protocolVersion": requested.unwrap_or("2024-11-05"),
        "capabilities": { "tools": {} },
        "serverInfo": { "name": "zedext", "version": env!("CARGO_PKG_VERSION") },
        "instructions": "语义能力来自本机语言服务器（由 Zed 扩展解析出命令）。\
    file 传绝对路径，line/column 从 1 开始；diagnostics 只传 file。\
    调试不在本服务内：用 shell 跑 `zedext dap run`，一条命令跑完一次调试。",
    })
}

fn tools() -> Value {
    let position = json!({
        "type": "object",
        "properties": {
            "file": { "type": "string", "description": "文件的绝对路径" },
            "line": { "type": "integer", "minimum": 1, "description": "行号（1-based）" },
            "column": { "type": "integer", "minimum": 1, "description": "列号（1-based，按字节）" },
        },
        "required": ["file", "line", "column"],
    });
    json!([
        {
            "name": "definition",
            "description": "查某个位置的符号定义（textDocument/definition）。返回定义所在的文件、1-based 行列与该行文本。",
            "inputSchema": position,
        },
        {
            "name": "references",
            "description": "查某个位置的符号引用（textDocument/references，含声明本身）。",
            "inputSchema": position,
        },
        {
            "name": "hover",
            "description": "取某个位置的悬浮文档（textDocument/hover），返回纯文本。",
            "inputSchema": position,
        },
        {
            "name": "diagnostics",
            "description": "取一个文件的诊断。只做 pull 的语言服务器（如 csharp-ls）会显式发 textDocument/diagnostic。",
            "inputSchema": {
                "type": "object",
                "properties": { "file": { "type": "string", "description": "文件的绝对路径" } },
                "required": ["file"],
            },
        }
    ])
}

fn tools_call(params: &Value, sessions: &mut Sessions) -> Value {
    // 打开过但已被删除的文件：先让服务端 `didClose`，否则它会拿旧文本答这次请求；
    // 工具参数校验也会先撞上「文件不存在」，那是另一条更早的错误。
    sessions.close_gone_documents();
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
    let outcome: ToolResult = match name {
        "definition" => tool_definition(&arguments, sessions),
        "references" => tool_references(&arguments, sessions),
        "hover" => tool_hover(&arguments, sessions),
        "diagnostics" => tool_diagnostics(&arguments, sessions),
        other => Err(format!("未知工具：{other}")),
    };
    match outcome {
        Ok(value) => json!({
            "content": [{ "type": "text", "text": value.to_string() }],
            "isError": false,
        }),
        Err(message) => json!({
            "content": [{ "type": "text", "text": message }],
            "isError": true,
        }),
    }
}

// -----------------------------------------------------------------------------
// 工具实现
// -----------------------------------------------------------------------------

/// 冷启动首包为空时的有界重试：`cold` 为真且第一次结果为空才补发请求，
/// 命中非空立刻返回。`interval` 由调用方给（单测传 0，避免真睡）。
fn first_query_retry<T>(
    cold: bool,
    interval: Duration,
    mut query: impl FnMut() -> Result<T, String>,
    is_empty: impl Fn(&T) -> bool,
) -> Result<T, String> {
    let mut value = query()?;
    if !cold || !is_empty(&value) {
        return Ok(value);
    }
    for _ in 0..COLD_RETRY_ATTEMPTS {
        std::thread::sleep(interval);
        value = query()?;
        if !is_empty(&value) {
            break;
        }
    }
    Ok(value)
}

fn tool_definition(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let position = to_position(&file, line, column)?;
    let cold = server.take_cold_query();
    let client = server.name.clone();
    let items = first_query_retry(
        cold,
        COLD_RETRY_INTERVAL,
        || {
            let params = json!({ "textDocument": { "uri": uri }, "position": position });
            server
                .request("textDocument/definition", params, Duration::from_secs(30))
                .map(|result| to_locations(&result))
        },
        |items: &Vec<Value>| items.is_empty(),
    )?;
    Ok(json!({
        "found": !items.is_empty(),
        "count": items.len(),
        "items": items,
        "client": client,
    }))
}

fn tool_references(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let position = to_position(&file, line, column)?;
    let cold = server.take_cold_query();
    let client = server.name.clone();
    let items = first_query_retry(
        cold,
        COLD_RETRY_INTERVAL,
        || {
            let params = json!({
                "textDocument": { "uri": uri },
                "position": position,
                "context": { "includeDeclaration": true },
            });
            server
                .request("textDocument/references", params, Duration::from_secs(30))
                .map(|result| to_locations(&result))
        },
        |items: &Vec<Value>| items.is_empty(),
    )?;
    Ok(json!({
        "found": !items.is_empty(),
        "count": items.len(),
        "items": items,
        "client": client,
    }))
}

fn tool_hover(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let position = to_position(&file, line, column)?;
    let cold = server.take_cold_query();
    let client = server.name.clone();
    let text = first_query_retry(
        cold,
        COLD_RETRY_INTERVAL,
        || {
            let params = json!({ "textDocument": { "uri": uri }, "position": position });
            server
                .request("textDocument/hover", params, Duration::from_secs(30))
                .map(|result| hover_text(&result))
        },
        |text: &String| text.is_empty(),
    )?;
    Ok(json!({
        "found": !text.is_empty(),
        "text": text,
        "client": client,
    }))
}

/// 诊断：先看 push 缓存，空的再主动 pull（csharp-ls 这类只做 pull）。
fn tool_diagnostics(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let file = file_arg(args)?;
    let (server, uri) = sessions.server_for(&file)?;

    let pushed = server.pushed_diagnostics(&uri);
    if !pushed.is_empty() {
        return Ok(diagnostics_payload(&file, &pushed, "push", &server.name));
    }

    let deadline = Instant::now() + DIAGNOSTICS_TIMEOUT;
    let mut pulled = Vec::new();
    while Instant::now() < deadline {
        match server.pull_diagnostics(&uri) {
            Ok(items) if !items.is_empty() => {
                pulled = items;
                break;
            }
            // 不支持或暂时失败：等一下再看 push 缓存，冷启动时很常见。
            Ok(_) | Err(_) => {}
        }
        let pushed = server.pushed_diagnostics(&uri);
        if !pushed.is_empty() {
            return Ok(diagnostics_payload(&file, &pushed, "push", &server.name));
        }
        std::thread::sleep(DIAGNOSTICS_INTERVAL);
    }
    if pulled.is_empty() {
        return Ok(json!({
            "found": false,
            "count": 0,
            "items": [],
            "client": server.name,
            "hint": format!(
                "{} 秒内没拿到诊断（服务端可能仍在载入工程）",
                DIAGNOSTICS_TIMEOUT.as_secs()
            ),
        }));
    }
    Ok(diagnostics_payload(&file, &pulled, "pull", &server.name))
}

fn diagnostics_payload(file: &Path, diagnostics: &[Value], source: &str, client: &str) -> Value {
    let items: Vec<Value> = diagnostics
        .iter()
        .map(|item| {
            let line = item["range"]["start"]["line"].as_u64().unwrap_or(0) as usize;
            let character = item["range"]["start"]["character"].as_u64().unwrap_or(0) as usize;
            let text = line_text(file, line + 1).unwrap_or_default();
            json!({
                "line": line + 1,
                "column": column_from_character(&text, character),
                "endLine": item["range"]["end"]["line"].as_u64().unwrap_or(0) + 1,
                "endColumn": column_from_character(
                    &text,
                    item["range"]["end"]["character"].as_u64().unwrap_or(0) as usize,
                ),
                "severity": severity(item["severity"].as_u64()),
                "message": item["message"].as_str().unwrap_or(""),
                "code": item["code"].as_str().map(str::to_string)
                    .or_else(|| item["code"]["value"].as_str().map(str::to_string)),
                "source": item["source"].as_str(),
                "text": text.trim(),
            })
        })
        .collect();
    json!({
        "found": !items.is_empty(),
        "count": items.len(),
        "items": items,
        "source": source,
        "client": client,
    })
}

fn severity(raw: Option<u64>) -> &'static str {
    match raw {
        Some(1) => "error",
        Some(2) => "warning",
        Some(3) => "information",
        Some(4) => "hint",
        _ => "error",
    }
}

/// hover 的 contents：string / MarkupContent / MarkedString 数组都拍平成纯文本。
fn hover_text(result: &Value) -> String {
    let Some(contents) = result.get("contents") else {
        return String::new();
    };
    match contents {
        Value::String(text) => text.clone(),
        Value::Array(parts) => parts
            .iter()
            .filter_map(|part| match part {
                Value::String(text) => Some(text.clone()),
                Value::Object(map) => map.get("value").and_then(Value::as_str).map(str::to_string),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n\n"),
        Value::Object(map) => map
            .get("value")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        _ => String::new(),
    }
}

/// LSP 的 Location / Location[] / LocationLink[] → 1-based 位置列表。
fn to_locations(result: &Value) -> Vec<Value> {
    let entries: Vec<&Value> = match result {
        Value::Array(items) => items.iter().collect(),
        Value::Object(_) => vec![result],
        _ => return Vec::new(),
    };
    let mut out = Vec::new();
    for entry in entries {
        let target = if entry.get("targetUri").is_some() {
            entry.get("targetUri").and_then(Value::as_str).map(|uri| {
                let range = entry
                    .get("targetSelectionRange")
                    .or_else(|| entry.get("targetRange"));
                (uri, range)
            })
        } else {
            entry
                .get("uri")
                .and_then(Value::as_str)
                .map(|uri| (uri, entry.get("range")))
        };
        let Some((uri, range)) = target else {
            continue;
        };
        let Some(path) = uri_to_path(uri) else {
            continue;
        };
        let line = range
            .and_then(|range| range["start"]["line"].as_u64())
            .unwrap_or(0) as usize;
        let character = range
            .and_then(|range| range["start"]["character"].as_u64())
            .unwrap_or(0) as usize;
        let text = line_text(&path, line + 1).unwrap_or_default();
        out.push(json!({
            "file": path.display().to_string(),
            "line": line + 1,
            "column": column_from_character(&text, character),
            "text": text.trim(),
        }));
    }
    out
}

// -----------------------------------------------------------------------------
// 参数与位置换算
// -----------------------------------------------------------------------------

fn position_args(args: &Value) -> Result<(PathBuf, usize, usize), String> {
    let file = file_arg(args)?;
    let line = args
        .get("line")
        .and_then(Value::as_u64)
        .ok_or_else(|| "缺少 line".to_string())? as usize;
    let column = args
        .get("column")
        .and_then(Value::as_u64)
        .ok_or_else(|| "缺少 column".to_string())? as usize;
    if line < 1 || column < 1 {
        return Err("line / column 必须 >= 1（1-based）".to_string());
    }
    Ok((file, line, column))
}

fn file_arg(args: &Value) -> Result<PathBuf, String> {
    let raw = args
        .get("file")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少 file（需要绝对路径）".to_string())?;
    let path =
        std::fs::canonicalize(raw).map_err(|err| format!("文件不存在或不可读：{raw}（{err}）"))?;
    if !path.is_file() {
        return Err(format!("不是普通文件：{}", path.display()));
    }
    Ok(path)
}

/// 1-based 字节列 → LSP Position（character 按 UTF-16 算：我们不宣告 positionEncodings，
/// 服务端默认就是 utf-16）。
fn to_position(file: &Path, line: usize, column: usize) -> Result<Value, String> {
    let text = line_text(file, line).ok_or_else(|| {
        format!(
            "{} 只有 {} 行，读不到第 {line} 行",
            file.display(),
            count_lines(file)
        )
    })?;
    let byte = column.saturating_sub(1).min(text.len());
    let prefix = text.get(..byte).unwrap_or(&text);
    Ok(json!({
        "line": line - 1,
        "character": prefix.encode_utf16().count(),
    }))
}

/// LSP 的 UTF-16 character → 1-based 字节列。
fn column_from_character(text: &str, character: usize) -> usize {
    let mut units = 0;
    for (byte, ch) in text.char_indices() {
        if units >= character {
            return byte + 1;
        }
        units += ch.len_utf16();
    }
    text.len() + 1
}

fn line_text(file: &Path, line: usize) -> Option<String> {
    let text = std::fs::read_to_string(file).ok()?;
    text.lines().nth(line.checked_sub(1)?).map(str::to_string)
}

fn count_lines(file: &Path) -> usize {
    std::fs::read_to_string(file)
        .map(|text| text.lines().count())
        .unwrap_or(0)
}

// -----------------------------------------------------------------------------
// uri
// -----------------------------------------------------------------------------

/// 路径 → `file://` URI（percent-encode 非保留字符，中文路径也安全）。
pub(crate) fn file_uri(path: &Path) -> String {
    let text = path.to_string_lossy().replace('\\', "/");
    let text = if text.starts_with('/') {
        text
    } else {
        format!("/{text}")
    };
    let mut out = String::from("file://");
    for byte in text.bytes() {
        match byte {
            b'/' | b'-' | b'_' | b'.' | b'~' => out.push(byte as char),
            byte if byte.is_ascii_alphanumeric() => out.push(byte as char),
            byte => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

/// `file://` URI → 路径。
pub(crate) fn uri_to_path(uri: &str) -> Option<PathBuf> {
    let rest = uri.strip_prefix("file://")?;
    let raw = rest.as_bytes();
    let mut bytes = Vec::with_capacity(raw.len());
    let mut index = 0;
    while index < raw.len() {
        if raw[index] == b'%' && index + 2 < raw.len() {
            let hex = std::str::from_utf8(&raw[index + 1..index + 3]).ok()?;
            bytes.push(u8::from_str_radix(hex, 16).ok()?);
            index += 3;
        } else {
            bytes.push(raw[index]);
            index += 1;
        }
    }
    Some(PathBuf::from(String::from_utf8(bytes).ok()?))
}

// -----------------------------------------------------------------------------
// 会话管理
// -----------------------------------------------------------------------------

struct Sessions {
    data_dir: Option<PathBuf>,
    override_lsp: Option<LspCommand>,
    settings: Value,
    servers: HashMap<String, Server>,
    /// (项目根, languageId) → 解析出的客户端名与启动命令。
    /// 缓存是必须的：wasm 扩展解析一次要几秒，不缓存就变成「每个工具调用都重新
    /// 实例化一次扩展 wasm」，实测每请求多 5.5 s。
    commands: HashMap<(PathBuf, String), (String, LspCommand)>,
    /// 已装扩展的语言服务器索引（按 `path_suffixes` 匹配文件名，见 `InstalledServer`）。
    installed: Vec<InstalledServer>,
}

/// 已装扩展的一个语言服务器：`path_suffixes` → 默认 server。
///
/// 仓库里没有「filetype → 扩展」的表，这里扫已装目录：
/// `<data_dir>/extensions/*/*/extension.toml` 与它的 `languages/*/config.toml`：
/// 文件名后缀命中就取这个扩展的默认 server，后面仍走同一个 `ResolveRequest`。
struct InstalledServer {
    id: String,
    version: String,
    install_dir: PathBuf,
    server: String,
    /// 小写后缀，长的排前面（`Cargo.lock` 要压过 `lock`）。
    suffixes: Vec<String>,
}

impl InstalledServer {
    fn matches(&self, file: &Path) -> bool {
        let Some(name) = file.file_name().and_then(|name| name.to_str()) else {
            return false;
        };
        let name = name.to_lowercase();
        self.suffixes.iter().any(|suffix| name.ends_with(suffix))
    }
}

/// 扫已装目录，按「后缀 → 默认 server」建索引；读不出 manifest、或所有 server 都要
/// opt-in 的扩展直接跳过（它们本来也解析不出命令）。
fn installed_servers(data_dir: &Path) -> Vec<InstalledServer> {
    let mut out = Vec::new();
    for id in crate::commands::installed_extension_ids(data_dir) {
        let Some(version) = manifest::latest_installed_version(data_dir, &id) else {
            continue;
        };
        let install_dir = manifest::install_dir(data_dir, &id, &version);
        let Ok(ext) = manifest::ExtensionManifest::load(&install_dir) else {
            continue;
        };
        let Some(server) = ext.default_server() else {
            continue;
        };
        let mut suffixes: Vec<String> = Vec::new();
        for entry in ext.language_configs(&install_dir) {
            let Ok(config) = entry.config else {
                continue;
            };
            suffixes.extend(
                config
                    .path_suffixes
                    .iter()
                    .map(|suffix| suffix.to_lowercase()),
            );
        }
        if suffixes.is_empty() {
            continue;
        }
        suffixes.sort_by(|a, b| b.len().cmp(&a.len()).then(a.cmp(b)));
        suffixes.dedup();
        out.push(InstalledServer {
            id,
            version,
            install_dir,
            server: server.to_string(),
            suffixes,
        });
    }
    out
}

impl Sessions {
    fn new(options: Options) -> Result<Self, String> {
        let installed = installed_servers(&crate::commands::resolve_data_dir(
            options.data_dir.as_deref(),
        ));
        let settings = parse_settings(options.settings.as_deref())?;
        let override_lsp = options.lsp.as_deref().map(|raw| {
            let mut parts = raw.split_whitespace();
            let command = parts.next().unwrap_or(raw).to_string();
            let args: Vec<String> = parts.map(str::to_string).collect();
            LspCommand {
                command,
                args,
                env: Vec::new(),
                init_options: Some(settings.clone()),
                workspace_configuration: None,
            }
        });
        Ok(Self {
            data_dir: options.data_dir,
            override_lsp,
            settings,
            servers: HashMap::new(),
            commands: HashMap::new(),
            installed,
        })
    }

    /// 拿到文件对应的语言服务器（没有就起一个），并保证文件已 didOpen。
    fn server_for(&mut self, file: &Path) -> Result<(&mut Server, String), String> {
        let root = find_root(file);
        let language_id = language_id(file);
        let cache_key = (root.clone(), language_id.clone());
        if !self.commands.contains_key(&cache_key) {
            let resolved = self.command_for(file, &root, &language_id)?;
            self.commands.insert(cache_key.clone(), resolved);
        }
        let (name, command) = self
            .commands
            .get(&cache_key)
            .cloned()
            .ok_or_else(|| "命令缓存状态异常".to_string())?;
        let key = format!("{name}\u{1}{}", root.display());
        if !self.servers.contains_key(&key) {
            let server = Server::start(&name, &command, &root)?;
            self.servers.insert(key.clone(), server);
        }
        let server = self
            .servers
            .get_mut(&key)
            .ok_or_else(|| "会话表状态异常".to_string())?;
        let uri = server.ensure_open(file, &language_id)?;
        Ok((server, uri))
    }

    /// 打开过、但磁盘上已经没有的文件：通知服务端关掉（见 `Server::close_gone_documents`）。
    fn close_gone_documents(&mut self) {
        for server in self.servers.values_mut() {
            server.close_gone_documents();
        }
    }

    /// `--lsp` 优先，否则按扩展的 filetypes 找扩展并解析出命令。
    fn command_for(
        &self,
        file: &Path,
        root: &Path,
        language_id: &str,
    ) -> Result<(String, LspCommand), String> {
        if let Some(command) = &self.override_lsp {
            return Ok((command.command.clone(), command.clone()));
        }
        let data_dir = crate::commands::resolve_data_dir(self.data_dir.as_deref());
        let Some(found) = self.installed.iter().find(|server| server.matches(file)) else {
            return Err(format!(
                "{} 的语言（{language_id}）找不到已装扩展：先 `zedext plugin install <id>`，或用 --lsp 手动指定 LSP 命令",
                file.display()
            ));
        };
        let wasm_path = found.install_dir.join("extension.wasm");
        if !wasm_path.is_file() {
            return Err(missing_extension_message(
                &found.id,
                &found.version,
                &wasm_path,
                &data_dir,
            ));
        }
        let config = self.resolve_extension(found, &wasm_path, root)?;
        Ok((
            found.id.clone(),
            LspCommand {
                command: config.command,
                args: config.args,
                env: config.env,
                init_options: config.init_options,
                workspace_configuration: config.workspace_configuration,
            },
        ))
    }

    fn resolve_extension(
        &self,
        extension: &InstalledServer,
        wasm_path: &Path,
        root: &Path,
    ) -> Result<zedext_host::ResolvedConfig, String> {
        let request = ResolveRequest {
            id: &extension.id,
            version: &extension.version,
            wasm_path,
            worktree_root: root,
            language_server: &extension.server,
            settings: self.settings.clone(),
        };
        WasmtimeHost::default()
            .resolve(&request)
            .map_err(|err| err.to_string())
    }

    fn shutdown(&mut self) {
        for (_, mut server) in self.servers.drain() {
            server.shutdown();
        }
    }
}

/// 扩展没装时的提示：给出两条能直接复制的出路，而不是只让人「再装一份」。
fn missing_extension_message(id: &str, version: &str, wasm_path: &Path, data_dir: &Path) -> String {
    let found = nvim_data_dirs()
        .into_iter()
        .find(|dir| installed_wasm_path(dir, id, version).is_file());
    let already = found.is_some();
    let neovim_dir = found
        .or_else(|| nvim_data_dirs().into_iter().next())
        .unwrap_or_else(|| PathBuf::from("nvim-data/zedext"));
    format!(
        "扩展 {id} 未安装（缺少 {}）。两条出路：\n\
         - 装到这个数据目录：`zedext plugin install {id} --data-dir {}`\n\
         - 扩展已装在 Neovim 侧{marker}：加 `--data-dir {}`，即 `zedext mcp --data-dir {}`",
        wasm_path.display(),
        data_dir.display(),
        neovim_dir.display(),
        neovim_dir.display(),
        marker = if already {
            "（该目录里就有）"
        } else {
            ""
        },
    )
}

/// Neovim 侧插件的数据目录（插件默认 `stdpath("data")/zedext`）候选，按可靠性排序。
/// `stdpath("data")` 只由环境与平台决定，不用真跑一次 nvim。
fn nvim_data_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut add = |dir: PathBuf| {
        if !dirs.contains(&dir) {
            dirs.push(dir);
        }
    };
    if let Some(base) = std::env::var_os("XDG_DATA_HOME") {
        add(PathBuf::from(base).join("nvim").join("zedext"));
    }
    if let Some(home) = std::env::var_os("HOME") {
        let home = PathBuf::from(home);
        if cfg!(target_os = "macos") {
            add(home.join("Library/Application Support/nvim").join("zedext"));
        }
        add(home.join(".local/share/nvim").join("zedext"));
    }
    if let Some(base) = std::env::var_os("LOCALAPPDATA") {
        add(PathBuf::from(base).join("nvim-data").join("zedext"));
    }
    dirs
}

fn parse_settings(raw: Option<&str>) -> Result<Value, String> {
    let Some(raw) = raw else {
        return Ok(json!({}));
    };
    let text = match raw.strip_prefix('@') {
        Some(path) => std::fs::read_to_string(path)
            .map_err(|err| format!("读取 settings 文件 {path} 失败: {err}"))?,
        None => raw.to_string(),
    };
    let settings: Value =
        serde_json::from_str(&text).map_err(|err| format!("settings 不是合法 JSON: {err}"))?;
    if !settings.is_object() {
        return Err("settings 必须是 JSON 对象".to_string());
    }
    Ok(settings)
}

/// 文件后缀 → Neovim filetype（也就是 LSP 的 languageId）。
fn language_id(file: &Path) -> String {
    match file
        .extension()
        .and_then(|ext| ext.to_str())
        .unwrap_or_default()
    {
        "cs" => "cs".to_string(),
        "rb" => "ruby".to_string(),
        other => other.to_string(),
    }
}

/// 从文件向上找项目根：项目文件优先（`.csproj` 这类），其次 `.git`。
fn find_root(file: &Path) -> PathBuf {
    let start = file.parent().unwrap_or_else(|| Path::new("/"));
    const MARKERS: [&str; 7] = [
        "Cargo.toml",
        "package.json",
        "composer.json",
        "go.mod",
        "pyproject.toml",
        "Gemfile",
        ".git",
    ];
    for dir in start.ancestors() {
        if MARKERS.iter().any(|marker| dir.join(marker).exists()) || has_dotnet_project(dir) {
            return dir.to_path_buf();
        }
    }
    start.to_path_buf()
}

fn has_dotnet_project(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return false;
    };
    entries.flatten().any(|entry| {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        name.ends_with(".csproj") || name.ends_with(".sln")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uri_roundtrips_ascii_and_unicode_paths() {
        for path in ["/home/dng/proj/a.cs", "/home/dng/项目/文件.cs"] {
            let uri = file_uri(Path::new(path));
            assert!(uri.starts_with("file:///"), "{uri}");
            assert_eq!(uri_to_path(&uri).unwrap(), PathBuf::from(path));
        }
        assert!(uri_to_path("/no/scheme").is_none());
    }

    #[test]
    fn maps_utf16_characters_to_byte_columns() {
        // "aé漢"：a=1 字节，é=2 字节，漢=3 字节；UTF-16 单元：a=1，é=1，漢=1。
        assert_eq!(column_from_character("aé漢", 0), 1);
        assert_eq!(column_from_character("aé漢", 1), 2);
        assert_eq!(column_from_character("aé漢", 2), 4);
        assert_eq!(column_from_character("aé漢", 3), 7);
    }

    #[test]
    fn finds_project_root_by_marker() {
        let root = std::env::temp_dir().join(format!("zedext-root-{}", std::process::id()));
        let nested = root.join("src");
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::write(root.join("composer.json"), "{}").unwrap();
        let file = nested.join("a.php");
        std::fs::write(&file, "<?php").unwrap();
        assert_eq!(find_root(&file), root);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn flags_non_position_arguments() {
        let err = position_args(&json!({})).unwrap_err();
        assert!(err.contains("缺少 file"), "{err}");
        let err = file_arg(&json!({ "file": "/definitely/not/here.cs" })).unwrap_err();
        assert!(err.contains("文件不存在"), "{err}");

        let file = std::env::temp_dir().join(format!("zedext-pos-{}.cs", std::process::id()));
        std::fs::write(&file, "class A {}\n").unwrap();
        let args = json!({ "file": file.display().to_string() });
        let err = position_args(&args).unwrap_err();
        assert!(err.contains("缺少 line"), "{err}");
        let _ = std::fs::remove_file(&file);
    }

    #[test]
    fn flattens_hover_shapes() {
        assert_eq!(hover_text(&json!({ "contents": "hi" })), "hi");
        assert_eq!(
            hover_text(&json!({ "contents": { "kind": "markdown", "value": "**x**" } })),
            "**x**"
        );
        assert_eq!(
            hover_text(&json!({ "contents": ["a", { "language": "cs", "value": "b" }] })),
            "a\n\nb"
        );
        assert_eq!(hover_text(&json!({})), "");
    }

    #[test]
    fn reads_json_lines_and_content_length_frames() {
        let mut reader = std::io::Cursor::new(b"{\"id\":1}\n".to_vec());
        assert_eq!(read_message(&mut reader).unwrap().unwrap()["id"], 1);

        let raw = b"Content-Length: 8\r\n\r\n{\"id\":2}".to_vec();
        let mut reader = std::io::Cursor::new(raw);
        assert_eq!(read_message(&mut reader).unwrap().unwrap()["id"], 2);
    }

    #[test]
    fn writes_one_json_object_per_line() {
        let mut out = Vec::new();
        write_message(&mut out, &json!({ "id": 3 })).unwrap();
        assert_eq!(String::from_utf8(out).unwrap(), "{\"id\":3}\n");
    }

    #[test]
    fn answers_initialize_and_tools_list() {
        let message = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "protocolVersion": "2025-06-18" },
        });
        let mut sessions = Sessions::new(Options::default()).unwrap();
        let reply = respond(&message, &mut sessions).unwrap();
        assert_eq!(reply["result"]["protocolVersion"], "2025-06-18");
        assert_eq!(reply["result"]["capabilities"]["tools"], json!({}));

        let message = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" });
        let reply = respond(&message, &mut sessions).unwrap();
        let names: Vec<&str> = reply["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["definition", "references", "hover", "diagnostics"]);
    }

    #[test]
    fn retries_cold_empty_query_until_it_has_results() {
        let mut calls = 0;
        let items = first_query_retry(
            true,
            Duration::ZERO,
            || {
                calls += 1;
                Ok::<Vec<Value>, String>(if calls == 1 {
                    vec![]
                } else {
                    vec![json!({ "line": 3 })]
                })
            },
            |items: &Vec<Value>| items.is_empty(),
        )
        .unwrap();
        assert_eq!(calls, 2);
        assert_eq!(items.len(), 1);

        // 一次就非空：不补发。
        let mut calls = 0;
        first_query_retry(
            true,
            Duration::ZERO,
            || {
                calls += 1;
                Ok::<Vec<Value>, String>(vec![json!({})])
            },
            |items: &Vec<Value>| items.is_empty(),
        )
        .unwrap();
        assert_eq!(calls, 1);

        // 会话已热：空结果就是答案，不再等。
        let mut calls = 0;
        first_query_retry(
            false,
            Duration::ZERO,
            || {
                calls += 1;
                Ok::<Vec<Value>, String>(Vec::new())
            },
            |items: &Vec<Value>| items.is_empty(),
        )
        .unwrap();
        assert_eq!(calls, 1);
    }

    #[test]
    fn caps_cold_retries_when_results_stay_empty() {
        let mut calls = 0;
        let items = first_query_retry(
            true,
            Duration::ZERO,
            || {
                calls += 1;
                Ok::<Vec<Value>, String>(Vec::new())
            },
            |items: &Vec<Value>| items.is_empty(),
        )
        .unwrap();
        assert_eq!(calls, 1 + COLD_RETRY_ATTEMPTS);
        assert!(items.is_empty());
    }

    #[test]
    fn missing_extension_message_names_both_ways_out() {
        let message = missing_extension_message(
            "csharp",
            "1.3.0",
            Path::new("/data/extensions/csharp/1.3.0/extension.wasm"),
            Path::new("/data"),
        );
        assert!(
            message.contains("zedext plugin install csharp --data-dir /data"),
            "{message}"
        );
        assert!(message.contains("zedext mcp --data-dir"), "{message}");
        // 指向 Neovim 侧时要给算出来的绝对路径，不能只写 `~`。
        assert!(!message.contains("~/"), "{message}");
    }

    #[test]
    fn unknown_method_and_tool_report_errors() {
        let mut sessions = Sessions::new(Options::default()).unwrap();
        let reply = respond(&json!({ "id": 1, "method": "nope" }), &mut sessions).unwrap();
        assert_eq!(reply["error"]["code"], -32601);
        let reply = respond(
            &json!({ "id": 2, "method": "tools/call", "params": { "name": "nope" } }),
            &mut sessions,
        )
        .unwrap();
        assert_eq!(reply["result"]["isError"], true);
        assert!(
            reply["result"]["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("未知工具")
        );
    }

    #[test]
    fn ignores_notifications() {
        let mut sessions = Sessions::new(Options::default()).unwrap();
        assert!(
            respond(
                &json!({ "method": "notifications/initialized" }),
                &mut sessions
            )
            .is_none()
        );
    }
}
