//! `zedext plugin …` 的子进程级测试：`--json` 字段只增不改、旧名仍可用并提示迁移。
//!
//! 清单全部来自已装目录的 manifest，所以用临时 data-dir 造夹具，
//! 不看本机实际装了什么。

use std::path::{Path, PathBuf};
use std::process::Command;

fn zedext(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args(args)
        .output()
        .expect("跑 zedext")
}

/// 旧名 `list` 没有 `--data-dir`，只能靠 `XDG_DATA_HOME` 把数据目录指走。
fn zedext_with_xdg(args: &[&str], xdg: &Path) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args(args)
        .env("XDG_DATA_HOME", xdg)
        .output()
        .expect("跑 zedext")
}

/// 造一条已装扩展：`extension.toml` + `languages/<dir>/config.toml`（后缀 = id）。
fn write_extension(data_dir: &Path, id: &str, version: &str, manifest: &str) {
    let dir = data_dir.join("extensions").join(id).join(version);
    std::fs::create_dir_all(dir.join("languages").join(id)).expect("建已装目录");
    std::fs::write(dir.join("extension.toml"), manifest).expect("写 extension.toml");
    std::fs::write(
        dir.join("languages").join(id).join("config.toml"),
        format!("name = \"{id}\"\ngrammar = \"demo\"\npath_suffixes = [\"{id}\"]\n"),
    )
    .expect("写 config.toml");
}

/// 两条夹具：sql 是纯语法（language-only），csharp 有默认 server（parsable）。
fn fixture_root(tag: &str) -> (PathBuf, Vec<&'static str>) {
    let root = std::env::temp_dir().join(format!("zedext-plugin-cli-{tag}-{}", std::process::id()));
    std::fs::remove_dir_all(&root).ok();
    write_extension(
        &root,
        "sql",
        "0.0.1",
        "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
    );
    write_extension(
        &root,
        "csharp",
        "1.3.0",
        "id = \"csharp\"\nname = \"C#\"\nversion = \"1.3.0\"\nlanguages = [\"languages/csharp\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.csharp-ls]\nlanguages = [\"CSharp\"]\n",
    );
    (root, vec!["csharp", "sql"])
}

fn list_json(data_dir: &Path) -> serde_json::Value {
    let out = zedext(&[
        "plugin",
        "list",
        "--json",
        "--data-dir",
        data_dir.to_str().expect("路径"),
    ]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).expect("stdout 是 JSON")
}

#[test]
fn plugin_list_json_reports_installed_manifest_fields() {
    let (root, want) = fixture_root("json");
    let value = list_json(&root);
    let items = value.as_array().expect("plugin list --json 是数组");
    let ids: Vec<&str> = items
        .iter()
        .map(|item| item["id"].as_str().expect("id"))
        .collect();
    assert_eq!(ids, want, "只列已装扩展，按 id 字典序");
    for item in items {
        for key in [
            "id",
            "name",
            "version",
            "abi",
            "archive_sha256",
            "status",
            "capabilities",
            "language_servers",
            "needs_lsp_binary",
            "known_limits",
            "host_imports",
            "filetypes",
            "installed",
            "lsp",
        ] {
            assert!(item.get(key).is_some(), "字段 {key} 不能少: {item}");
        }
        let lsp = item["lsp"].as_object().expect("lsp 是对象");
        assert!(lsp.contains_key("binary"), "缺 lsp.binary: {item}");
        assert!(lsp.contains_key("path"), "缺 lsp.path: {item}");
        assert!(lsp.contains_key("required"), "缺 lsp.required: {item}");
    }
    let by_id = |id: &str| {
        items
            .iter()
            .find(|item| item["id"] == id)
            .unwrap_or_else(|| panic!("缺 {id}"))
    };
    assert_eq!(by_id("sql")["status"], "language-only");
    assert_eq!(by_id("sql")["capabilities"], serde_json::json!([]));
    assert_eq!(by_id("csharp")["status"], "parsable");
    assert_eq!(by_id("csharp")["capabilities"], serde_json::json!(["lsp"]));
    assert_eq!(by_id("csharp")["installed"], "1.3.0");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn plugin_list_text_has_six_columns() {
    let (root, _) = fixture_root("text");
    let out = zedext(&["plugin", "list", "--data-dir", root.to_str().expect("路径")]);
    assert!(out.status.success());
    let stdout = String::from_utf8_lossy(&out.stdout);
    let header = stdout.lines().next().expect("有表头");
    for column in ["id", "name", "status", "installed", "needs LSP", "本机"] {
        assert!(header.contains(column), "表头缺 {column}: {header}");
    }
    assert_eq!(
        stdout.lines().count(),
        7,
        "2 条 + 表头 + 四行图例:\n{stdout}"
    );
    assert!(stdout.contains("language-only"), "{stdout}");
    assert!(stdout.contains("parsable"), "{stdout}");
    // 纯语法扩展不提供 LSP：`本机` 列给 `-`，不是表示「没找到」的 `✗`。
    let sql_row = stdout
        .lines()
        .find(|line| line.starts_with("sql "))
        .expect("有 sql 那行");
    assert_eq!(sql_row.split_whitespace().last(), Some("-"), "{sql_row}");
    assert!(
        stdout.contains("`?` = 命令由扩展 wasm 决定"),
        "表下要有图例:\n{stdout}"
    );
    // `needs LSP` 与 `✗` 都是按 server 键猜的：图例要说清这是静态推断，真名由 wasm 决定。
    assert!(
        stdout.contains("都是静态推断") && stdout.contains("真命令由 wasm 决定"),
        "图例要点明静态推断:\n{stdout}"
    );
    std::fs::remove_dir_all(&root).ok();
}

/// 扩展自己目录里的二进制也算「有」：`list` 的 `本机` 列与 `lsp.path` 都报那个绝对路径。
/// 用临时 PATH（不含该名字）把「PATH 里刚好装了」这条路堵死。
#[test]
fn plugin_list_resolves_binary_inside_extension_dir() {
    let (root, _) = fixture_root("extdir");
    write_extension(
        &root,
        "demo",
        "0.1.0",
        "id = \"demo\"\nname = \"Demo\"\nversion = \"0.1.0\"\nlanguages = [\"languages/demo\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.demo-ls]\nlanguages = [\"Demo\"]\n",
    );
    let binary = root.join("extensions/demo/0.1.0/demo-ls");
    std::fs::write(&binary, "#!/bin/sh\nexit 0\n").expect("写假二进制");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755))
            .expect("加执行位");
    }
    let binary = binary.to_str().expect("路径").to_string();
    let empty_path = root.join("empty-bin");
    std::fs::create_dir_all(&empty_path).expect("建空 PATH 目录");

    let out = Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args(["plugin", "list", "--data-dir", root.to_str().expect("路径")])
        .env("PATH", &empty_path)
        .output()
        .expect("跑 zedext");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    let demo_row = stdout
        .lines()
        .find(|line| line.starts_with("demo "))
        .expect("有 demo 那行");
    assert!(demo_row.ends_with(&binary), "{demo_row}");

    let out = Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args([
            "plugin",
            "list",
            "--json",
            "--data-dir",
            root.to_str().expect("路径"),
        ])
        .env("PATH", &empty_path)
        .output()
        .expect("跑 zedext");
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).expect("stdout 是 JSON");
    let demo = value
        .as_array()
        .expect("数组")
        .iter()
        .find(|item| item["id"] == "demo")
        .expect("有 demo");
    assert_eq!(demo["lsp"]["path"], serde_json::json!(binary));
    assert_eq!(demo["lsp"]["binary"], "demo-ls");
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn legacy_list_still_works_and_prints_migration_notice() {
    // `list` 没有 `--data-dir`：把 XDG_DATA_HOME 指到临时目录，数据目录就是它下面的 zedext/。
    let (root, _) = fixture_root("legacy");
    let xdg = root
        .parent()
        .unwrap()
        .join(format!("zedext-plugin-cli-xdg-{}", std::process::id()));
    std::fs::remove_dir_all(&xdg).ok();
    std::fs::create_dir_all(xdg.join("zedext")).expect("建 XDG 目录");
    let data_dir = xdg.join("zedext");
    write_extension(
        &data_dir,
        "sql",
        "0.0.1",
        "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
    );
    write_extension(
        &data_dir,
        "csharp",
        "1.3.0",
        "id = \"csharp\"\nname = \"C#\"\nversion = \"1.3.0\"\nlanguages = [\"languages/csharp\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.csharp-ls]\nlanguages = [\"CSharp\"]\n",
    );
    let out = zedext_with_xdg(&["list", "--json"], &xdg);
    assert!(out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains("已迁移到 `zedext plugin list`"),
        "旧名要提示迁移: {stderr}"
    );
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).expect("stdout 是 JSON");
    assert_eq!(value.as_array().expect("数组").len(), 2);
    std::fs::remove_dir_all(&root).ok();
    std::fs::remove_dir_all(&xdg).ok();
}

#[test]
fn empty_data_dir_lists_nothing() {
    let root = std::env::temp_dir().join(format!("zedext-plugin-cli-empty-{}", std::process::id()));
    std::fs::remove_dir_all(&root).ok();
    std::fs::create_dir_all(&root).expect("建临时目录");
    assert_eq!(list_json(&root), serde_json::json!([]));
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn plugin_list_json_exposes_existing_snippet_files_only() {
    let (root, _) = fixture_root("snippets");
    let dir = root.join("extensions").join("sql").join("0.0.1");
    std::fs::create_dir_all(dir.join("snippets")).expect("建 snippets 目录");
    std::fs::write(dir.join("snippets").join("sql.json"), "{}").expect("写 snippet 文件");
    std::fs::write(
        dir.join("extension.toml"),
        "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n\
         snippets = [\"snippets/sql.json\", \"snippets/gone.json\"]\n",
    )
    .expect("写 extension.toml");

    let value = list_json(&root);
    let items = value.as_array().expect("数组");
    let sql = items
        .iter()
        .find(|item| item["id"] == "sql")
        .expect("有 sql");
    let snippets = sql["snippets"].as_array().expect("snippets 是数组");
    assert_eq!(snippets.len(), 1, "只报真实存在的文件: {sql}");
    let want = dir.join("snippets").join("sql.json");
    assert_eq!(
        snippets[0].as_str().expect("路径字符串"),
        want.to_string_lossy()
    );
    // 没声明 snippets 的扩展也有这个键，值为空数组。
    let csharp = items
        .iter()
        .find(|item| item["id"] == "csharp")
        .expect("有 csharp");
    assert_eq!(csharp["snippets"], serde_json::json!([]));
    std::fs::remove_dir_all(&root).ok();
}

// ---- #89：`plugin check` 的静态预检不再短路 + `--server` 选 server ----

fn push_uleb(out: &mut Vec<u8>, mut value: u64) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            return;
        }
    }
}

fn push_section(out: &mut Vec<u8>, id: u8, payload: &[u8]) {
    out.push(id);
    push_uleb(out, payload.len() as u64);
    out.extend_from_slice(payload);
}

/// 只带 `zed:api-version` 段的最小组件：宿主在实例化之前就会按它拒绝（同
/// `crates/host/tests/abi_rejection.rs`）。用它就能证明 `check` 真的走到了 wasm。
fn component_with_abi(major: u16, minor: u16, patch: u16) -> Vec<u8> {
    let name = b"zed:api-version";
    let mut custom = Vec::new();
    push_uleb(&mut custom, name.len() as u64);
    custom.extend_from_slice(name);
    for part in [major, minor, patch] {
        custom.extend_from_slice(&part.to_be_bytes());
    }
    let mut module = b"\0asm\x01\0\0\0".to_vec();
    push_section(&mut module, 0, &custom);
    let mut component = b"\0asm\x0d\0\x01\0".to_vec();
    push_section(&mut component, 1, &module);
    component
}

/// scss 扩展同形夹具：两个 server，`scss-lsp` 在前（静态预检会把它当二进制名猜）。
fn scss_fixture(tag: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("zedext-plugin-cli-{tag}-{}", std::process::id()));
    std::fs::remove_dir_all(&root).ok();
    write_extension(
        &root,
        "scss",
        "0.2.1",
        "id = \"scss\"\nname = \"SCSS & SASS\"\nversion = \"0.2.1\"\n\
         languages = [\"languages/scss\"]\n[lib]\nversion = \"0.7.0\"\n\
         [language_servers.scss-lsp]\nlanguages = [\"SCSS\"]\n\
         [language_servers.some-sass-lsp]\nlanguages = [\"SCSS\", \"SASS\"]\n",
    );
    let dir = root.join("extensions").join("scss").join("0.2.1");
    std::fs::write(dir.join("extension.wasm"), component_with_abi(9, 9, 9)).expect("写 wasm");
    root
}

#[test]
fn plugin_check_no_longer_short_circuits_on_the_static_binary_guess() {
    let root = scss_fixture("check-static");
    let data_dir = root.to_str().expect("路径");
    // 旧行为：静态预检拿 `scss-lsp` 查 PATH 失败就退出 6（lsp_missing），wasm 根本没跑。
    // 现在必须跑到 wasm，于是拿到的是 ABI 9.9.9 的拒绝（退出码 3）。
    for args in [
        vec!["plugin", "check", "scss", "--data-dir", data_dir],
        vec![
            "plugin",
            "check",
            "scss",
            "--data-dir",
            data_dir,
            "--server",
            "some-sass-lsp",
        ],
    ] {
        let out = zedext(&args);
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert_eq!(
            out.status.code(),
            Some(3),
            "{args:?} 应走到 wasm 的 ABI 判定: stdout={stdout} stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
        let value: serde_json::Value = serde_json::from_str(&stdout).expect("stdout 是 JSON");
        assert_eq!(value["error"], "unsupported_abi", "{args:?}");
        assert_eq!(value["got"], "9.9.9", "{args:?}");
    }
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn check_and_resolve_list_available_servers_for_an_unknown_id() {
    let root = scss_fixture("server-unknown");
    let data_dir = root.to_str().expect("路径");
    let worktree = std::env::temp_dir().to_str().expect("路径").to_string();
    let cases: Vec<Vec<&str>> = vec![
        vec![
            "plugin",
            "check",
            "scss",
            "--data-dir",
            data_dir,
            "--server",
            "nope",
        ],
        vec![
            "resolve",
            "scss",
            "--worktree",
            &worktree,
            "--data-dir",
            data_dir,
            "--server",
            "nope",
        ],
    ];
    for args in cases {
        let out = zedext(&args);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(
            out.status.code(),
            Some(2),
            "{args:?} 应是用法错误: {stderr}"
        );
        assert!(
            stderr.contains("scss-lsp") && stderr.contains("some-sass-lsp"),
            "{args:?} 的报错要列出可用 server: {stderr}"
        );
    }
    std::fs::remove_dir_all(&root).ok();
}
