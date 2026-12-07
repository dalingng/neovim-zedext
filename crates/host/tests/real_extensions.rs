//! 真实扩展的集成测试：用本机已 `install` 的扩展 wasm 跑完整宿主流程。
//!
//! 需要 `ZEDEXT_TEST_DATA_DIR` 指向 `zedext plugin install --data-dir` 用的目录（例如
//! `/tmp/ze-test2`），且扩展已装好；未设置或缺文件时整组跳过，CI 无网络也能跑。
//! 测试会用临时目录伪造 LSP 可执行文件并前置到 PATH，断言 resolve 真的解析到了它。

#![cfg(unix)]

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use serde_json::json;
use zedext_host::{DapRequest, Host, HostError, ResolveRequest, WasmtimeHost};

fn data_dir() -> Option<PathBuf> {
    std::env::var_os("ZEDEXT_TEST_DATA_DIR").map(PathBuf::from)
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
        settings: json!({}),
    }
}

fn dap_request<'a>(
    wasm_path: &'a Path,
    user_installed_path: Option<String>,
    worktree: &'a Path,
) -> DapRequest<'a> {
    DapRequest {
        id: "csharp",
        version: "1.3.0",
        wasm_path,
        adapter: "netcoredbg",
        config: r#"{"request":"launch","program":""}"#.to_string(),
        user_installed_path,
        worktree_root: worktree,
    }
}

/// 一个测试串行跑完所有真实扩展场景：PATH 是进程级状态，并行会互相干扰。
#[test]
fn real_extensions_end_to_end() {
    let Some(data_dir) = data_dir() else {
        eprintln!("skip: 未设置 ZEDEXT_TEST_DATA_DIR");
        return;
    };
    let emmylua = wasm_path(&data_dir, "emmylua", "0.20.2");
    let zig = wasm_path(&data_dir, "zig", "0.4.2");

    let worktree = tempfile::tempdir().unwrap();
    let bin_dir = tempfile::tempdir().unwrap();
    let host = WasmtimeHost::default();
    let root = worktree.path();

    if emmylua.is_file() && zig.is_file() {
        let fake_emmylua = fake_lsp(bin_dir.path(), "emmylua_ls");
        let fake_zls = fake_lsp(bin_dir.path(), "zls");

        let old_path = std::env::var_os("PATH");
        let old_marker = std::env::var_os("ZEDEXT_MARKER");
        // SAFETY: 整个测试函数独占进程环境（只有一个 #[test]）。
        unsafe {
            std::env::set_var("PATH", path_with(bin_dir.path()));
            std::env::set_var("ZEDEXT_MARKER", "hello-from-test");
        }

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
                .any(|(k, v)| k == "ZEDEXT_MARKER" && v == "hello-from-test"),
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

        unsafe {
            match old_path {
                Some(path) => std::env::set_var("PATH", path),
                None => std::env::remove_var("PATH"),
            }
            match old_marker {
                Some(value) => std::env::set_var("ZEDEXT_MARKER", value),
                None => std::env::remove_var("ZEDEXT_MARKER"),
            }
        }
    } else {
        eprintln!(
            "skip: 需要先安装 emmylua 0.20.2 与 zig 0.4.2 到 {}",
            data_dir.display()
        );
    }

    // DAP：csharp 扩展声明了 netcoredbg 适配器。与 LSP 段互不依赖，单独判条件。
    let csharp = wasm_path(&data_dir, "csharp", "1.3.0");
    if csharp.is_file() {
        let old_path = std::env::var_os("PATH");
        // 保证 PATH 里没有 netcoredbg：扩展找不到就会去 GitHub 要发布版（宿主没实现），
        // 必须收敛成 dap_unavailable 而不是笼统的 host_failed。
        // SAFETY: 同一测试函数独占进程环境。
        unsafe {
            std::env::set_var("PATH", "/nonexistent");
        }
        let err = host
            .resolve_dap(&dap_request(&csharp, None, root))
            .unwrap_err();
        unsafe {
            match old_path {
                Some(path) => std::env::set_var("PATH", path),
                None => std::env::remove_var("PATH"),
            }
        }
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("netcoredbg")),
            "缺 netcoredbg 时期望 dap_unavailable 且带上适配器名，实际 {err:?}"
        );

        // 指一个假的可执行文件就不该再去下载，直接解析出启动命令。
        let fake_netcoredbg = fake_lsp(bin_dir.path(), "netcoredbg");
        let binary = host
            .resolve_dap(&dap_request(
                &csharp,
                Some(fake_netcoredbg.to_string_lossy().into_owned()),
                root,
            ))
            .expect("给了 user-installed-path 就该解析成功");
        assert_eq!(binary.command, fake_netcoredbg.to_string_lossy());
        assert!(
            binary
                .arguments
                .iter()
                .any(|arg| arg.contains("--interpreter")),
            "netcoredbg 的参数应带 --interpreter，实际 {:?}",
            binary.arguments
        );
        assert_eq!(binary.request_args.request, "launch");
        assert!(
            binary.request_args.configuration.contains("launch"),
            "requestArgs.configuration 应是扩展回填的调试配置，实际 {}",
            binary.request_args.configuration
        );
    } else {
        eprintln!("skip: 未安装 csharp，跳过 DAP 断言");
    }

    // ABI 0.0.6 的负例不在这里跑：它需要额外装一个旧扩展，已改由
    // tests/abi_rejection.rs 用合成 wasm 离线覆盖（不需要网络与外部数据目录）。
}
