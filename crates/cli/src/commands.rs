use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Parser, Subcommand};
use serde_json::json;
use zedext_host::{Host, HostError, ResolveRequest, UnsupportedHost, installed_wasm_path};
use zedext_registry::{Extension, SupportList, download, unpack};

pub const EXIT_OK: i32 = 0;
/// 用法错误、扩展不在白名单、内嵌白名单损坏。
pub const EXIT_USAGE: i32 = 2;
/// ABI 不支持 / 宿主未实现 / wasm 失败。
pub const EXIT_HOST: i32 = 3;
/// 下载失败 / sha256 不符 / 解包失败 / 安装缺失。
pub const EXIT_DOWNLOAD: i32 = 4;
/// 扩展要求宿主自动下载 LSP（第一版不支持）。
pub const EXIT_REQUIRES_DOWNLOAD: i32 = 5;
/// LSP 二进制不在 PATH。
pub const EXIT_LSP_MISSING: i32 = 6;

#[derive(Debug, Parser)]
#[command(
    name = "zdext",
    version,
    about = "Zed 扩展白名单宿主（阶段 1：外壳与真实下载）"
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Command,
}

#[derive(Debug, Subcommand)]
pub enum Command {
    /// 列出白名单条目
    List {
        /// 输出 JSON（Lua 插件与脚本使用）
        #[arg(long)]
        json: bool,
    },
    /// 下载并安装白名单扩展
    Install {
        id: String,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 解析扩展的 LSP 启动命令（阶段 1 恒为 host_not_implemented）
    Resolve {
        id: String,
        #[arg(long)]
        worktree: PathBuf,
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 输出 JSON（错误也以 JSON 输出）
        #[arg(long)]
        json: bool,
    },
    /// 准入自检：LSP 二进制 + 宿主解析
    Verify {
        id: String,
        /// 项目根，默认当前目录
        #[arg(long)]
        worktree: Option<PathBuf>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
}

pub fn run(cli: Cli) -> i32 {
    match cli.command {
        Command::List { json } => cmd_list(json),
        Command::Install { id, data_dir } => cmd_install(&id, data_dir.as_deref()),
        Command::Resolve {
            id,
            worktree,
            data_dir,
            json,
        } => cmd_resolve(&id, &worktree, data_dir.as_deref(), json),
        Command::Verify {
            id,
            worktree,
            data_dir,
        } => cmd_verify(&id, worktree.as_deref(), data_dir.as_deref()),
    }
}

fn cmd_list(as_json: bool) -> i32 {
    let list = match SupportList::embedded() {
        Ok(list) => list,
        Err(err) => {
            eprintln!("错误: 内嵌 support.toml 解析失败: {err}");
            return EXIT_USAGE;
        }
    };
    if as_json {
        match serde_json::to_string_pretty(&list.extension) {
            Ok(out) => println!("{out}"),
            Err(err) => {
                eprintln!("错误: 序列化白名单失败: {err}");
                return EXIT_USAGE;
            }
        }
    } else {
        print!("{}", render_list_text(&list.extension));
    }
    EXIT_OK
}

fn render_list_text(extensions: &[Extension]) -> String {
    let mut out = format!(
        "{:<14} {:<16} {:<10} {}\n",
        "id", "name", "version", "status"
    );
    for ext in extensions {
        out.push_str(&format!(
            "{:<14} {:<16} {:<10} {}\n",
            ext.id, ext.name, ext.version, ext.status
        ));
    }
    out
}

fn cmd_install(id: &str, data_dir: Option<&Path>) -> i32 {
    let list = match SupportList::embedded() {
        Ok(list) => list,
        Err(err) => {
            eprintln!("错误: 内嵌 support.toml 解析失败: {err}");
            return EXIT_USAGE;
        }
    };
    let Some(ext) = list.find(id) else {
        eprintln!("错误: 扩展 {id} 不在白名单 support.toml 中");
        return EXIT_USAGE;
    };
    let data_dir = data_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(default_data_dir);
    eprintln!("下载 {}", download::download_url(id));
    let bytes = match download::fetch_archive(id, Duration::from_secs(120)) {
        Ok(bytes) => bytes,
        Err(err) => {
            eprintln!("错误: 下载失败: {err:#}");
            return EXIT_DOWNLOAD;
        }
    };
    let sha = download::sha256_hex(&bytes);
    if ext.archive_sha256.is_empty() {
        // 白名单里还没有固化校验和：打印实测值供回填，本轮不解包。
        println!("sha256 {sha}");
        eprintln!(
            "support.toml 中 {} 的 archive_sha256 为空；已打印实测值，回填后重跑 install 才会解包。",
            ext.id
        );
        return EXIT_OK;
    }
    if !download::verify_sha256(&bytes, &ext.archive_sha256) {
        eprintln!(
            "错误: sha256 校验失败: 期望 {}，实测 {sha}",
            ext.archive_sha256
        );
        return EXIT_DOWNLOAD;
    }
    let dest = install_dest(&data_dir, ext);
    if dest.exists() {
        if let Err(err) = std::fs::remove_dir_all(&dest) {
            eprintln!("错误: 清理旧安装目录 {} 失败: {err}", dest.display());
            return EXIT_DOWNLOAD;
        }
    }
    if let Err(err) = std::fs::create_dir_all(&dest) {
        eprintln!("错误: 创建安装目录 {} 失败: {err}", dest.display());
        return EXIT_DOWNLOAD;
    }
    if let Err(err) = unpack::extract_tar_gz(&bytes, &dest) {
        eprintln!("错误: 解包失败: {err:#}");
        return EXIT_DOWNLOAD;
    }
    for required in ["extension.toml", "extension.wasm"] {
        if !dest.join(required).is_file() {
            eprintln!("错误: 解包后缺少 {required}（目录 {}）", dest.display());
            return EXIT_DOWNLOAD;
        }
    }
    println!("installed {}", dest.display());
    EXIT_OK
}

fn cmd_resolve(id: &str, worktree: &Path, data_dir: Option<&Path>, as_json: bool) -> i32 {
    let list = match SupportList::embedded() {
        Ok(list) => list,
        Err(err) => {
            eprintln!("错误: 内嵌 support.toml 解析失败: {err}");
            return EXIT_USAGE;
        }
    };
    let Some(ext) = list.find(id) else {
        eprintln!("错误: 扩展 {id} 不在白名单 support.toml 中");
        return EXIT_USAGE;
    };
    let data_dir = data_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(default_data_dir);
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    let request = ResolveRequest {
        id: &ext.id,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        data_dir: &data_dir,
    };
    let host = UnsupportedHost::new();
    match host.resolve(&request) {
        Ok(config) => {
            if as_json {
                match serde_json::to_string_pretty(&config) {
                    Ok(out) => println!("{out}"),
                    Err(err) => {
                        eprintln!("错误: 序列化 resolved 结果失败: {err}");
                        return EXIT_HOST;
                    }
                }
            } else {
                println!("{}", config.command.join(" "));
            }
            EXIT_OK
        }
        Err(err) => {
            if as_json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&err.to_json())
                        .expect("HostError JSON 序列化不应失败")
                );
            }
            eprintln!("错误: {err}");
            exit_code_for(&err)
        }
    }
}

fn cmd_verify(id: &str, worktree: Option<&Path>, data_dir: Option<&Path>) -> i32 {
    let list = match SupportList::embedded() {
        Ok(list) => list,
        Err(err) => {
            eprintln!("错误: 内嵌 support.toml 解析失败: {err}");
            return EXIT_USAGE;
        }
    };
    let Some(ext) = list.find(id) else {
        eprintln!("错误: 扩展 {id} 不在白名单 support.toml 中");
        return EXIT_USAGE;
    };
    let data_dir = data_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(default_data_dir);
    let worktree = worktree.unwrap_or_else(|| Path::new("."));
    if let Some(binary) = &ext.needs_lsp_binary
        && which(binary).is_none()
    {
        let err = HostError::LspMissing {
            binary: binary.clone(),
            hint: format!("请安装 {binary} 并确保在 PATH 中，然后重试"),
        };
        println!(
            "{}",
            serde_json::to_string_pretty(&err.to_json()).expect("HostError JSON 序列化不应失败")
        );
        eprintln!("错误: {err}");
        return EXIT_LSP_MISSING;
    }
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    let request = ResolveRequest {
        id: &ext.id,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        data_dir: &data_dir,
    };
    match UnsupportedHost::new().resolve(&request) {
        Ok(config) => {
            println!(
                "{}",
                json!({ "id": ext.id, "ok": true, "command": config.command })
            );
            EXIT_OK
        }
        Err(err) => {
            println!(
                "{}",
                serde_json::to_string_pretty(&err.to_json())
                    .expect("HostError JSON 序列化不应失败")
            );
            eprintln!("错误: {err}");
            exit_code_for(&err)
        }
    }
}

pub fn exit_code_for(err: &HostError) -> i32 {
    match err {
        HostError::NotImplemented | HostError::UnsupportedAbi { .. } | HostError::Wasm { .. } => {
            EXIT_HOST
        }
        HostError::RequiresDownload { .. } => EXIT_REQUIRES_DOWNLOAD,
        HostError::LspMissing { .. } => EXIT_LSP_MISSING,
    }
}

fn install_dest(data_dir: &Path, ext: &Extension) -> PathBuf {
    data_dir.join("extensions").join(&ext.id).join(&ext.version)
}

fn default_data_dir() -> PathBuf {
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
        return PathBuf::from(xdg).join("zedext");
    }
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join(".local").join("share").join("zedext")
}

/// 在 PATH 中查找可执行文件。`path` 为空时读进程 PATH，便于测试注入。
fn which_in(binary: &str, path: Option<&OsStr>) -> Option<PathBuf> {
    let path = match path {
        Some(path) => path.to_os_string(),
        None => std::env::var_os("PATH")?,
    };
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(binary);
        if is_executable(&candidate) {
            return Some(candidate);
        }
        #[cfg(windows)]
        for suffix in ["exe", "cmd", "bat"] {
            let candidate = dir.join(format!("{binary}.{suffix}"));
            if is_executable(&candidate) {
                return Some(candidate);
            }
        }
    }
    None
}

fn which(binary: &str) -> Option<PathBuf> {
    which_in(binary, None)
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    path.metadata()
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn parses_list_and_json_flag() {
        let cli = Cli::try_parse_from(["zdext", "list"]).unwrap();
        assert!(matches!(cli.command, Command::List { json: false }));
        let cli = Cli::try_parse_from(["zdext", "list", "--json"]).unwrap();
        assert!(matches!(cli.command, Command::List { json: true }));
    }

    #[test]
    fn resolve_requires_worktree() {
        let err = Cli::try_parse_from(["zdext", "resolve", "emmylua"]).unwrap_err();
        assert_eq!(err.kind(), clap::error::ErrorKind::MissingRequiredArgument);
        let cli = Cli::try_parse_from([
            "zdext",
            "resolve",
            "emmylua",
            "--worktree",
            "/tmp",
            "--json",
        ])
        .unwrap();
        assert!(matches!(cli.command, Command::Resolve { json: true, .. }));
    }

    #[test]
    fn parses_install_and_verify() {
        let cli = Cli::try_parse_from(["zdext", "install", "zig", "--data-dir", "/tmp/x"]).unwrap();
        assert!(matches!(cli.command, Command::Install { .. }));
        let cli = Cli::try_parse_from(["zdext", "verify", "zig"]).unwrap();
        assert!(matches!(cli.command, Command::Verify { .. }));
    }

    #[test]
    fn host_errors_map_to_exit_codes() {
        assert_eq!(exit_code_for(&HostError::NotImplemented), EXIT_HOST);
        assert_eq!(
            exit_code_for(&HostError::UnsupportedAbi {
                got: "0.9.0".into(),
                supported: vec![],
            }),
            EXIT_HOST
        );
        assert_eq!(
            exit_code_for(&HostError::RequiresDownload {
                import: "download_file".into(),
            }),
            EXIT_REQUIRES_DOWNLOAD
        );
        assert_eq!(
            exit_code_for(&HostError::LspMissing {
                binary: "zls".into(),
                hint: "hint".into(),
            }),
            EXIT_LSP_MISSING
        );
        assert_eq!(
            exit_code_for(&HostError::Wasm {
                message: "boom".into(),
            }),
            EXIT_HOST
        );
    }

    #[test]
    fn render_list_text_has_header_and_rows() {
        let list = SupportList::embedded().unwrap();
        let text = render_list_text(&list.extension);
        assert!(text.starts_with("id             name             version    status\n"));
        assert!(text.contains("emmylua"));
        assert!(text.contains("pending"));
    }

    #[test]
    fn install_dest_uses_data_dir_id_version() {
        let ext = Extension {
            id: "demo".into(),
            name: "Demo".into(),
            version: "1.2.3".into(),
            abi: "0.8.0".into(),
            archive_sha256: String::new(),
            status: "pending".into(),
            capabilities: vec![],
            language_servers: vec![],
            needs_lsp_binary: None,
            known_limits: vec![],
            host_imports: vec![],
            filetypes: Default::default(),
        };
        assert_eq!(
            install_dest(Path::new("/data"), &ext),
            Path::new("/data/extensions/demo/1.2.3")
        );
    }

    #[cfg(unix)]
    #[test]
    fn which_in_finds_executable_on_injected_path() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("demo_ls");
        std::fs::write(&exe, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = dir.path().as_os_str();
        assert_eq!(which_in("demo_ls", Some(path)), Some(exe));
        assert_eq!(which_in("missing_ls", Some(path)), None);
    }

    #[cfg(unix)]
    #[test]
    fn which_in_rejects_non_executable_file() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("demo_ls"), "no").unwrap();
        assert_eq!(which_in("demo_ls", Some(dir.path().as_os_str())), None);
    }
}
