//! 真实扩展的集成测试：用本机已 `install` 的扩展 wasm 跑完整宿主流程。
//!
//! 需要 `ZDEXT_TEST_DATA_DIR` 指向 `zdext install --data-dir` 用的目录（例如
//! `/tmp/ze-test2`），且扩展已装好；未设置或缺文件时整组跳过，CI 无网络也能跑。
//! 测试会用临时目录伪造 LSP 可执行文件并前置到 PATH，断言 resolve 真的解析到了它。

#![cfg(unix)]

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use zedext_host::{Host, HostError, ResolveRequest, WasmtimeHost};

fn data_dir() -> Option<PathBuf> {
    std::env::var_os("ZDEXT_TEST_DATA_DIR").map(PathBuf::from)
}

fn wasm_path(data_dir: &Path, id: &str, version: &str) -> PathBuf {
    data_dir
        .join("extensions")
        .join(id)
        .join(version)
        .join("extension.wasm")
}

/// 在临时目录造一个可执行的假 LSP。
fn fake_lsp(dir: &Path, name: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(dir).unwrap();
    let path = dir.join(name);
    std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

fn path_with(dir: &Path) -> OsString {
    let mut out = dir.as_os_str().to_os_string();
    if let Some(old) = std::env::var_os("PATH") {
        out.push(":");
        out.push(old);
    }
    out
}

fn request<'a>(
    id: &'a str,
    version: &'a str,
    wasm_path: &'a Path,
    worktree: &'a Path,
    language_server: &'a str,
) -> ResolveRequest<'a> {
    ResolveRequest {
        id,
        version,
        wasm_path,
        worktree_root: worktree,
        language_server,
    }
}

/// 一个测试串行跑完所有真实扩展场景：PATH 是进程级状态，并行会互相干扰。
#[test]
fn real_extensions_end_to_end() {
    let Some(data_dir) = data_dir() else {
        eprintln!("skip: 未设置 ZDEXT_TEST_DATA_DIR");
        return;
    };
    let emmylua = wasm_path(&data_dir, "emmylua", "0.20.2");
    let zig = wasm_path(&data_dir, "zig", "0.4.2");
    if !emmylua.is_file() || !zig.is_file() {
        eprintln!(
            "skip: 需要先安装 emmylua 0.20.2 与 zig 0.4.2 到 {}",
            data_dir.display()
        );
        return;
    }

    let worktree = tempfile::tempdir().unwrap();
    let bin_dir = tempfile::tempdir().unwrap();
    let fake_emmylua = fake_lsp(bin_dir.path(), "emmylua_ls");
    let fake_zls = fake_lsp(bin_dir.path(), "zls");

    let old_path = std::env::var_os("PATH");
    let old_marker = std::env::var_os("ZDEXT_MARKER");
    // SAFETY: 整个测试函数独占进程环境（只有一个 #[test]）。
    unsafe {
        std::env::set_var("PATH", path_with(bin_dir.path()));
        std::env::set_var("ZDEXT_MARKER", "hello-from-test");
    }

    let host = WasmtimeHost::default();
    let root = worktree.path();

    let config = host
        .resolve(&request("emmylua", "0.20.2", &emmylua, root, "emmylua"))
        .expect("emmylua resolve 应成功");
    assert_eq!(config.command, fake_emmylua.to_string_lossy());
    assert_eq!(config.abi, "0.7.0");
    assert_eq!(config.extension.version, "0.20.2");
    assert!(
        config
            .env
            .iter()
            .any(|(k, v)| k == "ZDEXT_MARKER" && v == "hello-from-test"),
        "env 里应能看到注入的标记变量"
    );

    let zig_config = host
        .resolve(&request("zig", "0.4.2", &zig, root, "zls"))
        .expect("zig resolve 应成功");
    assert_eq!(zig_config.command, fake_zls.to_string_lossy());
    assert_eq!(zig_config.abi, "0.7.0");

    // 没有 LSP 时扩展会去 GitHub 找发布版：第一版明确报 requires_download。
    unsafe {
        std::env::set_var("PATH", "/nonexistent");
    }
    let err = host
        .resolve(&request("zig", "0.4.2", &zig, root, "zls"))
        .unwrap_err();
    assert!(
        matches!(err, HostError::RequiresDownload { .. }),
        "期望 requires_download，实际 {err:?}"
    );

    // lua 0.0.1 声明 ABI 0.0.6，必须被明确拒绝。
    let lua = wasm_path(&data_dir, "lua", "0.0.1");
    if lua.is_file() {
        let err = host
            .resolve(&request("lua", "0.0.1", &lua, root, "lua-language-server"))
            .unwrap_err();
        assert_eq!(
            err,
            HostError::UnsupportedAbi {
                got: "0.0.6".into(),
                supported: vec!["0.6.0-0.7.0".into()],
            }
        );
    } else {
        eprintln!("skip lua 负例：未安装 lua 0.0.1");
    }

    unsafe {
        match old_path {
            Some(path) => std::env::set_var("PATH", path),
            None => std::env::remove_var("PATH"),
        }
        match old_marker {
            Some(value) => std::env::set_var("ZDEXT_MARKER", value),
            None => std::env::remove_var("ZDEXT_MARKER"),
        }
    }
}
