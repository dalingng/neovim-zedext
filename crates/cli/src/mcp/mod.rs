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
    file 传绝对路径，line/column 从 1 开始；diagnostics / symbols 只传 file，rename 多传 new_name。\
    改文件不在这里做：rename / code_action 只返回 edits，由调用方决定是否应用。\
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
    let file_only = json!({
        "type": "object",
        "properties": { "file": { "type": "string", "description": "文件的绝对路径" } },
        "required": ["file"],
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
            "inputSchema": file_only,
        },
        {
            "name": "symbols",
            "description": "列出一个文件的符号树（textDocument/documentSymbol），返回符号名、种类、嵌套层级与 1-based 行列。",
            "inputSchema": file_only,
        },
        {
            "name": "type_definition",
            "description": "查某个位置符号的类型定义（textDocument/typeDefinition）。",
            "inputSchema": position,
        },
        {
            "name": "implementation",
            "description": "查某个位置符号的实现（textDocument/implementation），接口/抽象方法跳到实现。",
            "inputSchema": position,
        },
        {
            "name": "rename",
            "description": "重命名某个位置的符号（textDocument/rename）。只返回跨文件的编辑列表与被改文件，不落盘——由调用方应用 edits。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "file": { "type": "string", "description": "文件的绝对路径" },
                    "line": { "type": "integer", "minimum": 1, "description": "行号（1-based）" },
                    "column": { "type": "integer", "minimum": 1, "description": "列号（1-based，按字节）" },
                    "new_name": { "type": "string", "description": "新名字（合法标识符）" },
                },
                "required": ["file", "line", "column", "new_name"],
            },
        },
        {
            "name": "code_action",
            "description": "列出某个位置/行的代码动作（textDocument/codeAction），如 quickfix、整理 import。带 edits 的动作可直接应用；needsCommand 的动作需要客户端执行 command（本服务不执行）。",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "file": { "type": "string", "description": "文件的绝对路径" },
                    "line": { "type": "integer", "minimum": 1, "description": "行号（1-based）" },
                    "column": { "type": "integer", "minimum": 1, "description": "列号（1-based，按字节）" },
                    "end_line": { "type": "integer", "minimum": 1, "description": "范围结束行（1-based，缺省 = line）" },
                    "end_column": { "type": "integer", "minimum": 1, "description": "范围结束列（1-based 字节，缺省 = 该行行尾）" },
                },
                "required": ["file", "line", "column"],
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
        "definition" => location_query(&arguments, sessions, "textDocument/definition"),
        "references" => location_query(&arguments, sessions, "textDocument/references"),
        "hover" => tool_hover(&arguments, sessions),
        "diagnostics" => tool_diagnostics(&arguments, sessions),
        "symbols" => tool_symbols(&arguments, sessions),
        "type_definition" => location_query(&arguments, sessions, "textDocument/typeDefinition"),
        "implementation" => location_query(&arguments, sessions, "textDocument/implementation"),
        "rename" => tool_rename(&arguments, sessions),
        "code_action" => tool_code_action(&arguments, sessions),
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

/// 四个位置查询工具共用：definition / references / type_definition / implementation。
/// 结果都走 `to_locations`，冷启动首查为空时按有界策略重试。
fn location_query(args: &Value, sessions: &mut Sessions, method: &str) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let position = to_position(&file, line, column)?;
    let cold = server.take_cold_query();
    let client = server.name.clone();
    let items = first_query_retry(
        cold,
        COLD_RETRY_INTERVAL,
        || {
            let mut params = json!({ "textDocument": { "uri": uri }, "position": position });
            if method == "textDocument/references" {
                params["context"] = json!({ "includeDeclaration": true });
            }
            server
                .request(method, params, Duration::from_secs(30))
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

/// 一个文件的符号树（textDocument/documentSymbol）。
///
/// DocumentSymbol 有层级、SymbolInformation 是扁平列表，两种都收：拍平后靠 depth
/// 保留嵌套关系，位置统一成 1-based 字节列。
fn tool_symbols(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let file = file_arg(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let cold = server.take_cold_query();
    let client = server.name.clone();
    let mut cache = LineCache::new();
    let items = first_query_retry(
        cold,
        COLD_RETRY_INTERVAL,
        || {
            server
                .request(
                    "textDocument/documentSymbol",
                    json!({ "textDocument": { "uri": uri } }),
                    Duration::from_secs(30),
                )
                .map(|result| flatten_symbols(&file, &result, &mut cache))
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

/// 重命名（textDocument/rename）：只把 WorkspaceEdit 翻成可读的 edits，**不写盘**。
/// 这与读线程对 workspace/applyEdit 一律回 applied=false 是同一个策略：改文件由调用方决定。
fn tool_rename(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let new_name = args
        .get("new_name")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少 new_name（新名字）".to_string())?;
    if new_name.is_empty() {
        return Err("new_name 不能为空".to_string());
    }
    let (server, uri) = sessions.server_for(&file)?;
    let position = to_position(&file, line, column)?;
    let client = server.name.clone();
    let result = server
        .request(
            "textDocument/rename",
            json!({
                "textDocument": { "uri": uri },
                "position": position,
                "newName": new_name,
            }),
            Duration::from_secs(30),
        )
        .map_err(|err| format!("{err}（服务端可能不支持重命名，或该位置不是可重命名的符号）"))?;
    if result.is_null() {
        return Ok(json!({
            "found": false,
            "editCount": 0,
            "files": [],
            "edits": [],
            "resourceOperations": [],
            "client": client,
            "reason": "服务端拒绝了这次重命名（位置不是可重命名符号，或语言不支持）",
        }));
    }
    let mut cache = LineCache::new();
    let (edits, files, resources) = workspace_edit_parts(&result, &mut cache);
    Ok(json!({
        "found": !edits.is_empty() || !resources.is_empty(),
        "editCount": edits.len(),
        "files": files,
        "edits": edits,
        "resourceOperations": resources,
        "client": client,
        "hint": "这些编辑还没有写入磁盘：按 edits 逐条替换（line/column 1-based，column 按字节）",
    }))
}

/// 代码动作（textDocument/codeAction）：range 缺省为当前整行；context 带上该文件已送达的诊断，
/// quickfix 类动作用得着它。只返回动作，不执行 command、不应用 edits。
fn tool_code_action(args: &Value, sessions: &mut Sessions) -> ToolResult {
    let (file, line, column) = position_args(args)?;
    let (server, uri) = sessions.server_for(&file)?;
    let range = code_action_range(args, &file, line, column)?;
    let diagnostics = server.pushed_diagnostics(&uri);
    let client = server.name.clone();
    let result = server
        .request(
            "textDocument/codeAction",
            json!({
                "textDocument": { "uri": uri },
                "range": range,
                "context": { "diagnostics": diagnostics },
            }),
            Duration::from_secs(30),
        )
        .map_err(|err| format!("{err}（服务端可能不支持 code action）"))?;
    let mut cache = LineCache::new();
    let items = code_action_items(&result, &mut cache);
    Ok(json!({
        "found": !items.is_empty(),
        "count": items.len(),
        "items": items,
        "client": client,
        "hint": "带 needsCommand 的动作需要客户端执行 command；本服务只返回编辑与命令，不执行、不落盘",
    }))
}

// -----------------------------------------------------------------------------
// 符号、工作区编辑与代码动作
// -----------------------------------------------------------------------------

/// 一次工具调用内按文件缓存行文本。重命名的编辑可能几十上百条、集中在少数文件里，
/// 逐条重读会让复杂度变成「编辑数 × 文件大小」。
struct LineCache {
    lines: HashMap<PathBuf, Vec<String>>,
}

impl LineCache {
    fn new() -> Self {
        Self {
            lines: HashMap::new(),
        }
    }

    /// 0-based 行号 → 行文本；读不到就是空串，列换算会退化成 1。
    fn line(&mut self, path: &Path, line0: usize) -> String {
        let lines = self.lines.entry(path.to_path_buf()).or_insert_with(|| {
            std::fs::read_to_string(path)
                .map(|text| text.lines().map(str::to_string).collect())
                .unwrap_or_default()
        });
        lines.get(line0).cloned().unwrap_or_default()
    }
}

/// LSP range（0-based line、UTF-16 character）→ 1-based 行与字节列。
fn range_positions(
    path: &Path,
    range: Option<&Value>,
    cache: &mut LineCache,
) -> (usize, usize, usize, usize) {
    let start_line = range
        .and_then(|range| range["start"]["line"].as_u64())
        .unwrap_or(0) as usize;
    let start_character = range
        .and_then(|range| range["start"]["character"].as_u64())
        .unwrap_or(0) as usize;
    let end_line = range
        .and_then(|range| range["end"]["line"].as_u64())
        .unwrap_or(0) as usize;
    let end_character = range
        .and_then(|range| range["end"]["character"].as_u64())
        .unwrap_or(0) as usize;
    let start_text = cache.line(path, start_line);
    let end_text = cache.line(path, end_line);
    (
        start_line + 1,
        column_from_character(&start_text, start_character),
        end_line + 1,
        column_from_character(&end_text, end_character),
    )
}

/// DocumentSymbol 与 SymbolInformation 都拍平；顶层 depth 为 0。
fn flatten_symbols(file: &Path, result: &Value, cache: &mut LineCache) -> Vec<Value> {
    let Some(entries) = result.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries {
        flatten_symbol(entry, file, 0, cache, &mut out);
    }
    out
}

fn flatten_symbol(
    symbol: &Value,
    file: &Path,
    depth: usize,
    cache: &mut LineCache,
    out: &mut Vec<Value>,
) {
    let name = symbol["name"].as_str().unwrap_or("");
    let kind = symbol_kind(symbol["kind"].as_u64());
    // DocumentSymbol 属于当前文件；SymbolInformation 自带 location，可能指向别的文件。
    let (path, range) = match symbol.get("location") {
        Some(location) => match location["uri"].as_str().and_then(uri_to_path) {
            Some(path) => (path, location.get("range").cloned()),
            None => (file.to_path_buf(), location.get("range").cloned()),
        },
        None => (file.to_path_buf(), symbol.get("range").cloned()),
    };
    let (line, column, end_line, end_column) = range_positions(&path, range.as_ref(), cache);
    let text = cache.line(&path, line.saturating_sub(1));
    out.push(json!({
        "name": name,
        "kind": kind,
        "depth": depth,
        "line": line,
        "column": column,
        "endLine": end_line,
        "endColumn": end_column,
        "text": text.trim(),
    }));
    if let Some(children) = symbol.get("children").and_then(Value::as_array) {
        for child in children {
            flatten_symbol(child, file, depth + 1, cache, out);
        }
    }
}

/// LSP SymbolKind（1..26）→ 稳定的小写英文名，与诊断 severity 的风格一致。
fn symbol_kind(kind: Option<u64>) -> &'static str {
    match kind {
        Some(1) => "file",
        Some(2) => "module",
        Some(3) => "namespace",
        Some(4) => "package",
        Some(5) => "class",
        Some(6) => "method",
        Some(7) => "property",
        Some(8) => "field",
        Some(9) => "constructor",
        Some(10) => "enum",
        Some(11) => "interface",
        Some(12) => "function",
        Some(13) => "variable",
        Some(14) => "constant",
        Some(15) => "string",
        Some(16) => "number",
        Some(17) => "boolean",
        Some(18) => "array",
        Some(19) => "object",
        Some(20) => "key",
        Some(21) => "null",
        Some(22) => "enum_member",
        Some(23) => "struct",
        Some(24) => "event",
        Some(25) => "operator",
        Some(26) => "type_parameter",
        _ => "unknown",
    }
}

/// WorkspaceEdit → （扁平 edits, 每文件计数, 资源操作）。changes 与 documentChanges 都认。
fn workspace_edit_parts(
    edit: &Value,
    cache: &mut LineCache,
) -> (Vec<Value>, Vec<Value>, Vec<Value>) {
    let mut edits = Vec::new();
    let mut resources = Vec::new();
    if let Some(changes) = edit.get("changes").and_then(Value::as_object) {
        for (uri, text_edits) in changes {
            collect_text_edits(uri, text_edits, cache, &mut edits);
        }
    }
    if let Some(document_changes) = edit.get("documentChanges").and_then(Value::as_array) {
        for change in document_changes {
            let text_document = change
                .get("textDocument")
                .and_then(|document| document.get("uri"))
                .and_then(Value::as_str);
            if let (Some(uri), Some(text_edits)) = (text_document, change.get("edits")) {
                collect_text_edits(uri, text_edits, cache, &mut edits);
                continue;
            }
            // 其余是建/改名/删文件的资源操作，原样报给调用方，不自行执行。
            let kind = change.get("kind").and_then(Value::as_str).unwrap_or("");
            if !kind.is_empty() {
                resources.push(json!({
                    "kind": kind,
                    "uri": change.get("uri").and_then(Value::as_str),
                    "oldUri": change.get("oldUri").and_then(Value::as_str),
                    "newUri": change.get("newUri").and_then(Value::as_str),
                }));
            }
        }
    }
    edits.sort_by_key(edit_key);
    let files = edit_files(&edits);
    (edits, files, resources)
}

fn edit_key(edit: &Value) -> (String, u64, u64, u64, u64) {
    (
        edit["file"].as_str().unwrap_or("").to_string(),
        edit["line"].as_u64().unwrap_or(0),
        edit["column"].as_u64().unwrap_or(0),
        edit["endLine"].as_u64().unwrap_or(0),
        edit["endColumn"].as_u64().unwrap_or(0),
    )
}

fn collect_text_edits(uri: &str, text_edits: &Value, cache: &mut LineCache, out: &mut Vec<Value>) {
    let Some(path) = uri_to_path(uri) else {
        return;
    };
    let Some(items) = text_edits.as_array() else {
        return;
    };
    for item in items {
        let (line, column, end_line, end_column) = range_positions(&path, item.get("range"), cache);
        out.push(json!({
            "file": path.display().to_string(),
            "line": line,
            "column": column,
            "endLine": end_line,
            "endColumn": end_column,
            "newText": item.get("newText").and_then(Value::as_str).unwrap_or(""),
        }));
    }
}

fn edit_files(edits: &[Value]) -> Vec<Value> {
    let mut counts: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
    for edit in edits {
        if let Some(file) = edit["file"].as_str() {
            *counts.entry(file.to_string()).or_default() += 1;
        }
    }
    counts
        .into_iter()
        .map(|(file, count)| json!({ "file": file, "count": count }))
        .collect()
}

/// CodeAction[] / Command[] → 统一 items，三种形态：带编辑、需客户端执行 command、被禁用。
fn code_action_items(result: &Value, cache: &mut LineCache) -> Vec<Value> {
    let Some(actions) = result.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for action in actions {
        let (edits, _files, resources) = match action.get("edit") {
            Some(edit) => workspace_edit_parts(edit, cache),
            None => (Vec::new(), Vec::new(), Vec::new()),
        };
        let command = action.get("command").map(|command| {
            json!({
                "title": command["title"].as_str(),
                "command": command["command"].as_str(),
            })
        });
        out.push(json!({
            "title": action["title"].as_str().unwrap_or(""),
            "kind": action.get("kind").and_then(Value::as_str),
            "isPreferred": action["isPreferred"].as_bool().unwrap_or(false),
            "disabled": action
                .get("disabled")
                .and_then(|disabled| disabled.get("reason"))
                .and_then(Value::as_str),
            "needsCommand": command.is_some(),
            "command": command,
            "editCount": edits.len(),
            "edits": edits,
            "resourceOperations": resources,
        }));
    }
    out
}

/// codeAction 的 range：end 缺省到同一行行尾（1-based 字节列 = 行字节数 + 1）。
fn code_action_range(
    args: &Value,
    file: &Path,
    line: usize,
    column: usize,
) -> Result<Value, String> {
    let end_line = args
        .get("end_line")
        .and_then(Value::as_u64)
        .map(|value| value as usize)
        .unwrap_or(line);
    let end_column = match args.get("end_column").and_then(Value::as_u64) {
        Some(value) => value as usize,
        None => line_text(file, end_line)
            .map(|text| text.len() + 1)
            .unwrap_or(1),
    };
    if end_line < 1 || end_column < 1 {
        return Err("end_line / end_column 必须 >= 1（1-based）".to_string());
    }
    let start = to_position(file, line, column)?;
    let end = to_position(file, end_line, end_column)?;
    Ok(json!({ "start": start, "end": end }))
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
            Ok(_) => {}
            Err(err) => {
                let pushed = server.pushed_diagnostics(&uri);
                if !pushed.is_empty() {
                    return Ok(diagnostics_payload(&file, &pushed, "push", &server.name));
                }
                // 只吞「服务端不支持 pull」这一种：push 型服务端会回 -32601，
                // 冷启动时它的诊断可能稍后才推到缓存，继续等。其他错误原样返回。
                let unsupported =
                    err.contains("-32601") || err.to_ascii_lowercase().contains("method not found");
                if !unsupported {
                    return Err(err);
                }
            }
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
        assert_eq!(
            names,
            [
                "definition",
                "references",
                "hover",
                "diagnostics",
                "symbols",
                "type_definition",
                "implementation",
                "rename",
                "code_action",
            ]
        );
    }

    #[test]
    fn maps_symbol_kinds() {
        assert_eq!(symbol_kind(Some(5)), "class");
        assert_eq!(symbol_kind(Some(12)), "function");
        assert_eq!(symbol_kind(Some(26)), "type_parameter");
        assert_eq!(symbol_kind(Some(99)), "unknown");
        assert_eq!(symbol_kind(None), "unknown");
    }

    #[test]
    fn flattens_document_symbols_and_symbol_information() {
        let file = std::env::temp_dir().join(format!("zedext-symbols-{}.cs", std::process::id()));
        std::fs::write(&file, "class A { void M() {} }\n").unwrap();
        let uri = file_uri(&file);
        let result = json!([
            {
                "name": "A",
                "kind": 5,
                "range": { "start": { "line": 0, "character": 0 }, "end": { "line": 0, "character": 7 } },
                "selectionRange": { "start": { "line": 0, "character": 6 }, "end": { "line": 0, "character": 7 } },
                "children": [{
                    "name": "M",
                    "kind": 6,
                    "range": { "start": { "line": 0, "character": 10 }, "end": { "line": 0, "character": 19 } },
                    "selectionRange": { "start": { "line": 0, "character": 10 }, "end": { "line": 0, "character": 11 } }
                }]
            },
            {
                "name": "other",
                "kind": 12,
                "location": {
                    "uri": uri,
                    "range": { "start": { "line": 0, "character": 0 }, "end": { "line": 0, "character": 5 } }
                }
            }
        ]);
        let mut cache = LineCache::new();
        let items = flatten_symbols(&file, &result, &mut cache);
        assert_eq!(items.len(), 3);
        assert_eq!(items[0]["name"], "A");
        assert_eq!(items[0]["kind"], "class");
        assert_eq!(items[0]["depth"], 0);
        assert_eq!(items[0]["line"], 1);
        assert_eq!(items[0]["column"], 1);
        assert_eq!(items[1]["name"], "M");
        assert_eq!(items[1]["depth"], 1);
        assert_eq!(items[1]["column"], 11);
        assert_eq!(items[2]["name"], "other");
        assert_eq!(items[2]["kind"], "function");
        assert_eq!(items[2]["text"], "class A { void M() {} }");
        let _ = std::fs::remove_file(&file);
    }

    #[test]
    fn collects_workspace_edit_edits_and_resources() {
        let dir = std::env::temp_dir().join(format!("zedext-edit-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let a = dir.join("a.cs");
        let b = dir.join("b.cs");
        std::fs::write(&a, "class A {}\n").unwrap();
        std::fs::write(&b, "class B {}\n").unwrap();
        let mut changes = serde_json::Map::new();
        changes.insert(
            file_uri(&a),
            json!([{ "range": { "start": { "line": 0, "character": 6 }, "end": { "line": 0, "character": 7 } }, "newText": "X" }]),
        );
        let edit = json!({
            "changes": Value::Object(changes),
            "documentChanges": [
                {
                    "textDocument": { "uri": file_uri(&b), "version": 2 },
                    "edits": [{ "range": { "start": { "line": 0, "character": 6 }, "end": { "line": 0, "character": 7 } }, "newText": "Y" }]
                },
                { "kind": "create", "uri": file_uri(&dir.join("c.cs")) }
            ]
        });
        let mut cache = LineCache::new();
        let (edits, files, resources) = workspace_edit_parts(&edit, &mut cache);
        assert_eq!(edits.len(), 2);
        assert_eq!(edits[0]["file"], a.display().to_string());
        assert_eq!(edits[0]["line"], 1);
        assert_eq!(edits[0]["column"], 7);
        assert_eq!(edits[0]["endColumn"], 8);
        assert_eq!(edits[0]["newText"], "X");
        assert_eq!(edits[1]["file"], b.display().to_string());
        assert_eq!(files.len(), 2);
        assert_eq!(files[0]["count"], 1);
        assert_eq!(resources.len(), 1);
        assert_eq!(resources[0]["kind"], "create");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_code_action_edit_command_and_disabled() {
        let dir = std::env::temp_dir().join(format!("zedext-code-action-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("a.cs");
        std::fs::write(&file, "class A {}\n").unwrap();
        let mut changes = serde_json::Map::new();
        changes.insert(
            file_uri(&file),
            json!([{ "range": { "start": { "line": 0, "character": 6 }, "end": { "line": 0, "character": 7 } }, "newText": "B" }]),
        );
        let result = json!([
            {
                "title": "Rename to B",
                "kind": "quickfix",
                "isPreferred": true,
                "edit": { "changes": Value::Object(changes) }
            },
            { "title": "Run", "command": { "title": "Run", "command": "fake.run" } },
            { "title": "Off", "disabled": { "reason": "unsupported" } }
        ]);
        let mut cache = LineCache::new();
        let items = code_action_items(&result, &mut cache);
        assert_eq!(items.len(), 3);
        assert_eq!(items[0]["editCount"], 1);
        assert_eq!(items[0]["edits"][0]["newText"], "B");
        assert_eq!(items[0]["isPreferred"], true);
        assert_eq!(items[1]["needsCommand"], true);
        assert_eq!(items[1]["command"]["command"], "fake.run");
        assert_eq!(items[2]["disabled"], "unsupported");
        assert_eq!(items[2]["needsCommand"], false);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn code_action_range_defaults_to_line_end() {
        let file = std::env::temp_dir().join(format!("zedext-range-{}.cs", std::process::id()));
        std::fs::write(&file, "class A {}\n").unwrap();
        let range = code_action_range(&json!({}), &file, 1, 1).unwrap();
        assert_eq!(range["start"]["line"], 0);
        assert_eq!(range["start"]["character"], 0);
        assert_eq!(range["end"]["line"], 0);
        assert_eq!(range["end"]["character"], 10);
        let range =
            code_action_range(&json!({ "end_line": 1, "end_column": 7 }), &file, 1, 1).unwrap();
        assert_eq!(range["end"]["character"], 6);
        assert!(code_action_range(&json!({ "end_line": 0 }), &file, 1, 1).is_err());
        let _ = std::fs::remove_file(&file);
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
