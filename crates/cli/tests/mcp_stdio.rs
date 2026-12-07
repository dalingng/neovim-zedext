//! `zedext mcp` 的 stdio 端到端测试：起真实子进程，按 JSON-lines 说话。
//!
//! 只覆盖不需要语言服务器的部分（握手、工具列表、参数校验、EOF 退出）；
//! 四个工具的真实语义留给 `zedext mcp --lsp` 的手工探针，CI 里不拉 LSP。

use std::io::{BufRead, BufReader, Write};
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
    assert_eq!(names, ["definition", "references", "hover", "diagnostics"]);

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
