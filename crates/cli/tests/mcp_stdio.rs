//! `zedext mcp` 的 stdio 端到端测试：起真实子进程，按 JSON-lines 说话。
//!
//! 大半不需要语言服务器（握手、工具列表、参数校验、EOF 退出）；文档同步
//! （`didOpen` / `didChange` / `didClose`）用 `tests/fixtures/fake_lsp.js` 当服务端，
//! 它把收到的每条帧按行记进日志文件，测试断言帧序列与文本长度。语言服务器的真实
//! 语义仍留给 `zedext mcp --lsp` 的手工探针。

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use serde_json::{Value, json};

struct Mcp {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl Mcp {
    fn start() -> Self {
        Self::start_with(&[])
    }

    fn start_with(args: &[&str]) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_zedext"))
            .arg("mcp")
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("起 zedext mcp");
        let stdin = child.stdin.take().expect("stdin");
        let stdout = BufReader::new(child.stdout.take().expect("stdout"));
        Self {
            child,
            stdin,
            stdout,
        }
    }

    fn send(&mut self, message: &Value) {
        writeln!(self.stdin, "{message}").expect("写请求");
        self.stdin.flush().expect("flush");
    }

    fn recv(&mut self) -> Value {
        let mut line = String::new();
        self.stdout.read_line(&mut line).expect("读响应");
        serde_json::from_str(&line).expect("响应应为 JSON")
    }

    fn call(&mut self, id: u64, method: &str, params: Value) -> Value {
        self.send(&json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }));
        self.recv()
    }

    fn close(mut self) -> i32 {
        drop(self.stdin);
        self.child.wait().expect("等退出").code().unwrap_or(-1)
    }
}

/// 假语言服务器脚本（Node，CI 的 runner 自带）。
fn fake_lsp_script() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/fake_lsp.js")
}

/// `--lsp` 只按空白切分命令行，路径里不能有空格；工作区路径带空格时直接说清楚。
fn fake_lsp_cmd(log: &Path) -> String {
    let script = fake_lsp_script();
    assert!(script.is_file(), "找不到假语言服务器：{}", script.display());
    for path in [&script, log] {
        assert!(
            !path.to_string_lossy().contains(char::is_whitespace),
            "--lsp 按空白切分，路径里不能有空格：{}",
            path.display()
        );
    }
    format!("node {} {}", script.display(), log.display())
}

fn workdir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("zedext-mcp-{tag}-{}", std::process::id()));
    std::fs::remove_dir_all(&dir).ok();
    std::fs::create_dir_all(&dir).expect("建临时目录");
    dir
}

fn log_lines(log: &Path) -> Vec<String> {
    std::fs::read_to_string(log)
        .unwrap_or_default()
        .lines()
        .map(str::to_string)
        .collect()
}

/// 日志里只留文档同步帧（`didOpen` / `didChange` / `didClose`）。
fn sync_frames(log: &Path) -> Vec<String> {
    log_lines(log)
        .into_iter()
        .filter(|line| {
            line.starts_with("didOpen")
                || line.starts_with("didChange")
                || line.starts_with("didClose")
        })
        .collect()
}

/// 等某一行出现在日志里（`didClose` 是通知，服务端没有回执，只能等它落盘）。
fn wait_for_line(log: &Path, needle: &str) {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
    while std::time::Instant::now() < deadline {
        if log_lines(log).iter().any(|line| line == needle) {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    panic!("等不到日志行 {needle}: {:?}", log_lines(log));
}

fn query_requests(log: &Path) -> Vec<String> {
    log_lines(log)
        .into_iter()
        .filter(|line| line.starts_with("request textDocument/"))
        .collect()
}

/// 位置类工具的统一调用；`rename` 额外带上 `new_name`。
fn tool_call(mcp: &mut Mcp, id: u64, name: &str, file: &Path) -> Value {
    let mut arguments = json!({
        "file": file.to_str().expect("路径"),
        "line": 1,
        "column": 1,
    });
    if name == "rename" {
        arguments["new_name"] = json!("renamed");
    }
    mcp.call(
        id,
        "tools/call",
        json!({ "name": name, "arguments": arguments }),
    )
}

#[test]
fn handshake_lists_tools_and_exits_cleanly_on_eof() {
    let mut mcp = Mcp::start();
    let reply = mcp.call(1, "initialize", json!({ "protocolVersion": "2025-06-18" }));
    assert_eq!(reply["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(reply["result"]["capabilities"]["tools"], json!({}));
    assert_eq!(reply["result"]["serverInfo"]["name"], "zedext");

    let reply = mcp.call(2, "tools/list", json!({}));
    let names: Vec<&str> = reply["result"]["tools"]
        .as_array()
        .expect("tools 是数组")
        .iter()
        .map(|tool| tool["name"].as_str().expect("name"))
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

    assert_eq!(mcp.close(), 0, "stdin EOF 应当干净退出");
}

#[test]
fn missing_extension_error_names_both_ways_out() {
    // 造一个「manifest 在、wasm 不在」的已装目录：索引能按 .cs 命中 csharp，但解析前就
    // 会撞到「没装 wasm」，正好走到「两条出路」那条错误。
    let dir = std::env::temp_dir().join(format!("zedext-mcp-empty-{}", std::process::id()));
    std::fs::remove_dir_all(&dir).ok();
    let install = dir.join("extensions/csharp/1.0.0");
    std::fs::create_dir_all(install.join("languages/csharp")).expect("建临时目录");
    std::fs::write(
        install.join("extension.toml"),
        "id = \"csharp\"\nname = \"C#\"\nversion = \"1.0.0\"\nlanguages = [\"languages/csharp\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.csharp-ls]\nlanguages = [\"CSharp\"]\n",
    )
    .expect("写 extension.toml");
    std::fs::write(
        install.join("languages/csharp/config.toml"),
        "name = \"CSharp\"\ngrammar = \"c_sharp\"\npath_suffixes = [\"cs\"]\n",
    )
    .expect("写 config.toml");
    let file = dir.join("Main.cs");
    std::fs::write(&file, "class Main {}\n").expect("写临时文件");

    let mut mcp = Mcp::start_with(&["--data-dir", dir.to_str().expect("路径")]);
    let reply = mcp.call(
        1,
        "tools/call",
        json!({
            "name": "definition",
            "arguments": { "file": file.to_str().expect("路径"), "line": 1, "column": 7 },
        }),
    );
    assert_eq!(reply["result"]["isError"], true);
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    // 两条出路都要能被直接复制：装到这里的命令、指到 Neovim 侧的 --data-dir。
    assert!(
        text.contains("zedext plugin install csharp --data-dir"),
        "{text}"
    );
    assert!(text.contains("zedext mcp --data-dir"), "{text}");
    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn unknown_language_says_install_or_override() {
    // 什么都没装：报错要指向「装一个」或 `--lsp`，而不是含糊的「找不到扩展」。
    let dir = std::env::temp_dir().join(format!("zedext-mcp-noserver-{}", std::process::id()));
    std::fs::remove_dir_all(&dir).ok();
    std::fs::create_dir_all(&dir).expect("建临时目录");
    let file = dir.join("hello.zzz");
    std::fs::write(&file, "x\n").expect("写临时文件");
    let mut mcp = Mcp::start_with(&["--data-dir", dir.to_str().expect("路径")]);
    let reply = mcp.call(
        1,
        "tools/call",
        json!({
            "name": "definition",
            "arguments": { "file": file.to_str().expect("路径"), "line": 1, "column": 1 },
        }),
    );
    assert_eq!(reply["result"]["isError"], true);
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(text.contains("zedext plugin install"), "{text}");
    assert!(text.contains("--lsp"), "{text}");
    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn unknown_method_is_a_jsonrpc_error() {
    let mut mcp = Mcp::start();
    let reply = mcp.call(1, "nope/nothing", json!({}));
    assert_eq!(reply["error"]["code"], -32601);
    assert_eq!(mcp.close(), 0);
}

#[test]
fn tool_errors_come_back_as_is_error_content() {
    let mut mcp = Mcp::start();
    let reply = mcp.call(
        1,
        "tools/call",
        json!({ "name": "definition", "arguments": { "file": "/definitely/not/here.cs", "line": 1, "column": 1 } }),
    );
    assert_eq!(reply["result"]["isError"], true);
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(text.contains("文件不存在"), "{text}");
    assert_eq!(mcp.close(), 0);
}

#[test]
fn lsp_startup_error_includes_server_stderr() {
    let dir = workdir("lsp-stderr");
    let file = dir.join("main.ts");
    std::fs::write(&file, "const x = 1\n").expect("写源文件");
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/failing_lsp.js");
    let cmd = format!("node {}", script.display());
    let mut mcp = Mcp::start_with(&["--lsp", &cmd]);

    let reply = tool_call(&mut mcp, 1, "definition", &file);
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(
        text.contains("Could not find a valid TypeScript installation"),
        "错误要原样带回 LSP stderr: {text}"
    );
    assert!(text.contains("语言服务器 stderr"), "{text}");

    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn lsp_exit_during_request_includes_server_stderr() {
    let dir = workdir("lsp-crash");
    let file = dir.join("main.ts");
    std::fs::write(&file, "const x = 1\n").expect("写源文件");
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/crash_lsp.js");
    let cmd = format!("node {}", script.display());
    let mut mcp = Mcp::start_with(&["--lsp", &cmd]);

    let reply = mcp.call(
        1,
        "tools/call",
        json!({ "name": "diagnostics", "arguments": { "file": file.to_str().expect("路径") } }),
    );
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(text.contains("已退出"), "{text}");
    assert!(
        text.contains("diagnostic worker failed"),
        "错误要原样带回 LSP stderr: {text}"
    );

    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn diagnostics_requires_only_file() {
    let mut mcp = Mcp::start();
    // 缺 file：报错走 isError，不会 panic，也不会去起语言服务器。
    let reply = mcp.call(
        1,
        "tools/call",
        json!({ "name": "diagnostics", "arguments": {} }),
    );
    assert_eq!(reply["result"]["isError"], true);
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(text.contains("缺少 file"), "{text}");
    assert_eq!(mcp.close(), 0);
}

#[test]
fn didchange_follows_content_for_every_tool() {
    let dir = workdir("didchange");
    let file = dir.join("main.rs");
    // 13 字节：length 变了才说明发出去的是新文本，不是打开时那份。
    std::fs::write(&file, "fn main() {}\n").expect("写源文件");
    let log = dir.join("lsp.log");
    let mut mcp = Mcp::start_with(&["--lsp", &fake_lsp_cmd(&log)]);
    mcp.call(1, "initialize", json!({ "protocolVersion": "2025-06-18" }));

    let reply = tool_call(&mut mcp, 2, "definition", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    assert_eq!(
        sync_frames(&log),
        ["didOpen version=1 length=13"],
        "第一次查询只该发 didOpen"
    );

    // 内容没变：不许再发 didChange（每次调用都无脑发会让服务端反复重算）。
    let reply = tool_call(&mut mcp, 3, "definition", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    assert_eq!(
        sync_frames(&log),
        ["didOpen version=1 length=13"],
        "{:?}",
        sync_frames(&log)
    );

    // 九个工具走同一条 ensure_open 路径：每改一次内容，version 加一、长度跟着变。
    let mut expected = vec!["didOpen version=1 length=13".to_string()];
    for (index, name) in [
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
    .iter()
    .enumerate()
    {
        let text = format!("fn main() {{}}\n// {name}\n");
        std::fs::write(&file, &text).expect("改源文件");
        let reply = tool_call(&mut mcp, 10 + index as u64, name, &file);
        assert_eq!(reply["result"]["isError"], false, "{name}: {reply}");
        expected.push(format!(
            "didChange version={} length={}",
            index + 2,
            text.len()
        ));
        assert_eq!(sync_frames(&log), expected, "{name} 的帧序列不对");
    }
    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn new_tools_return_machine_readable_results_without_writing_files() {
    let dir = workdir("new-tools");
    let file = dir.join("main.cs");
    std::fs::write(&file, "class A {}\n").unwrap();
    let log = dir.join("lsp.log");
    let mut mcp = Mcp::start_with(&["--lsp", &fake_lsp_cmd(&log)]);
    mcp.call(1, "initialize", json!({ "protocolVersion": "2025-06-18" }));

    // symbols：两个顶层符号 + 一个嵌套符号，depth 保留层级。
    let reply = tool_call(&mut mcp, 2, "symbols", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    let payload: Value = serde_json::from_str(
        reply["result"]["content"][0]["text"]
            .as_str()
            .expect("text"),
    )
    .expect("symbols 结果是 JSON");
    assert_eq!(payload["found"], true);
    assert_eq!(payload["count"], 3);
    assert_eq!(payload["items"][1]["depth"], 1);

    // 跳类型定义与实现：和 definition 同一条位置链路。
    for (id, name) in [(3u64, "type_definition"), (4u64, "implementation")] {
        let reply = tool_call(&mut mcp, id, name, &file);
        assert_eq!(reply["result"]["isError"], false, "{name}: {reply}");
        let payload: Value = serde_json::from_str(
            reply["result"]["content"][0]["text"]
                .as_str()
                .expect("text"),
        )
        .expect("JSON");
        assert_eq!(payload["found"], true, "{name}: {payload}");
    }

    // rename：返回编辑，但不许改磁盘上的文件。
    let before = std::fs::read_to_string(&file).unwrap();
    let reply = tool_call(&mut mcp, 5, "rename", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    let payload: Value = serde_json::from_str(
        reply["result"]["content"][0]["text"]
            .as_str()
            .expect("text"),
    )
    .expect("rename 结果是 JSON");
    assert_eq!(payload["editCount"], 2, "{payload}");
    assert_eq!(payload["files"][0]["count"], 2);
    assert_eq!(
        std::fs::read_to_string(&file).unwrap(),
        before,
        "rename 不许落盘"
    );

    // code_action：一条带编辑的 quickfix、一条需要客户端执行 command。
    let reply = tool_call(&mut mcp, 6, "code_action", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    let payload: Value = serde_json::from_str(
        reply["result"]["content"][0]["text"]
            .as_str()
            .expect("text"),
    )
    .expect("code_action 结果是 JSON");
    assert_eq!(payload["count"], 2, "{payload}");
    assert_eq!(payload["items"][0]["editCount"], 1);
    assert_eq!(payload["items"][1]["needsCommand"], true);

    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn deleted_file_is_closed_and_not_queried() {
    let dir = workdir("didchange-deleted");
    let file = dir.join("main.rs");
    std::fs::write(&file, "fn main() {}\n").expect("写源文件");
    let log = dir.join("lsp.log");
    let mut mcp = Mcp::start_with(&["--lsp", &fake_lsp_cmd(&log)]);
    mcp.call(1, "initialize", json!({ "protocolVersion": "2025-06-18" }));

    let reply = tool_call(&mut mcp, 2, "hover", &file);
    assert_eq!(reply["result"]["isError"], false, "{reply}");
    assert_eq!(sync_frames(&log), ["didOpen version=1 length=13"]);
    let queried_before_deletion = query_requests(&log).len();

    std::fs::remove_file(&file).expect("删文件");
    let reply = tool_call(&mut mcp, 3, "definition", &file);
    assert_eq!(
        reply["result"]["isError"], true,
        "删掉的文件不能拿旧文本去查: {reply}"
    );
    let text = reply["result"]["content"][0]["text"]
        .as_str()
        .expect("text");
    assert!(
        text.contains(file.to_str().expect("路径")),
        "错误里要带路径，人能直接去查: {text}"
    );
    wait_for_line(&log, "didClose");
    let expected = ["didOpen version=1 length=13", "didClose"];
    assert_eq!(
        sync_frames(&log),
        expected,
        "删除后要发 didClose，且只发一次"
    );
    assert_eq!(
        query_requests(&log).len(),
        queried_before_deletion,
        "已删文件不该再发查询: {:?}",
        query_requests(&log)
    );

    // 再问一次：doc 已经关掉，不重复 didClose，也不去查。
    let reply = tool_call(&mut mcp, 4, "definition", &file);
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    // didClose 没有回执，给一拍确认没有第二条在路上。
    std::thread::sleep(std::time::Duration::from_millis(200));
    assert_eq!(sync_frames(&log), expected, "{:?}", sync_frames(&log));
    assert_eq!(
        query_requests(&log).len(),
        queried_before_deletion,
        "已删文件不该再发查询: {:?}",
        query_requests(&log)
    );
    assert_eq!(mcp.close(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}
