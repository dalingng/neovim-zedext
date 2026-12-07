//! `zedext plugin …` 的子进程级测试：`--json` 字段只增不改、旧名仍可用并提示迁移。

use std::process::Command;

fn zedext(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_zedext"))
        .args(args)
        .output()
        .expect("跑 zedext")
}

#[test]
fn plugin_list_json_appends_fields_and_keeps_old_ones() {
    let out = zedext(&["plugin", "list", "--json"]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).expect("stdout 是 JSON");
    let items = value.as_array().expect("白名单是数组");
    assert_eq!(items.len(), 7, "白名单应有 7 条");
    for item in items {
        for key in [
            "id",
            "name",
            "version",
            "abi",
            "status",
            "language_servers",
            "filetypes",
        ] {
            assert!(item.get(key).is_some(), "旧字段 {key} 不能少: {item}");
        }
        assert!(item.get("installed").is_some(), "缺 installed: {item}");
        let lsp = item["lsp"].as_object().expect("lsp 是对象");
        assert!(lsp.contains_key("binary"), "缺 lsp.binary: {item}");
        assert!(lsp.contains_key("path"), "缺 lsp.path: {item}");
    }
}

#[test]
fn plugin_list_text_has_six_columns() {
    let out = zedext(&["plugin", "list"]);
    assert!(out.status.success());
    let stdout = String::from_utf8_lossy(&out.stdout);
    let header = stdout.lines().next().expect("有表头");
    for column in ["id", "name", "status", "installed", "needs LSP", "本机"] {
        assert!(header.contains(column), "表头缺 {column}: {header}");
    }
    assert_eq!(stdout.lines().count(), 8, "7 条 + 表头:\n{stdout}");
}

#[test]
fn legacy_list_still_works_and_prints_migration_notice() {
    let out = zedext(&["list", "--json"]);
    assert!(out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        stderr.contains("已迁移到 `zedext plugin list`"),
        "旧名要提示迁移: {stderr}"
    );
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).expect("stdout 是 JSON");
    assert_eq!(value.as_array().expect("数组").len(), 7);
}
