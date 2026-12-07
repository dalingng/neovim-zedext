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
    assert_eq!(stdout.lines().count(), 3, "2 条 + 表头:\n{stdout}");
    assert!(stdout.contains("language-only"), "{stdout}");
    assert!(stdout.contains("parsable"), "{stdout}");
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
