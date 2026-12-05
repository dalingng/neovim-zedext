use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Parser, Subcommand};
use serde_json::{Value, json};
use zedext_host::{
    Host, HostError, ResolveRequest, WasmtimeHost, ensure_lsp_available, installed_wasm_path,
};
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
    about = "Zed 扩展宿主：下载扩展并把语言类扩展翻译成 Neovim LSP 配置"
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
    /// 实例化扩展 wasm，解析出 LSP 启动命令（ABI 0.6.0–0.7.0）
    Resolve {
        id: String,
        #[arg(long)]
        worktree: PathBuf,
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 用户 LSP settings：JSON 字符串，或 `@<文件路径>`。默认 {}
        #[arg(long)]
        settings: Option<String>,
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
            settings,
            json,
        } => cmd_resolve(
            &id,
            &worktree,
            data_dir.as_deref(),
            settings.as_deref(),
            json,
        ),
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

fn cmd_resolve(
    id: &str,
    worktree: &Path,
    data_dir: Option<&Path>,
    settings: Option<&str>,
    as_json: bool,
) -> i32 {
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
    let Some(language_server) = ext.language_servers.first() else {
        eprintln!(
            "错误: 扩展 {} 在 support.toml 里没有 language_servers",
            ext.id
        );
        return EXIT_USAGE;
    };
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    if !wasm_path.is_file() {
        eprintln!(
            "错误: 扩展未安装（缺少 {}），先跑 `zdext install {}`",
            wasm_path.display(),
            ext.id
        );
        return EXIT_DOWNLOAD;
    }
    let settings = match parse_settings(settings) {
        Ok(settings) => settings,
        Err(err) => {
            eprintln!("错误: {err}");
            return EXIT_USAGE;
        }
    };
    let request = ResolveRequest {
        id: &ext.id,
        version: &ext.version,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        language_server,
        settings,
    };
    let host = WasmtimeHost::default();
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
                let mut line = config.command.clone();
                for arg in &config.args {
                    line.push(' ');
                    line.push_str(arg);
                }
                println!("{line}");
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
        && let Err(err) = ensure_lsp_available(binary)
    {
        println!(
            "{}",
            serde_json::to_string_pretty(&err.to_json()).expect("HostError JSON 序列化不应失败")
        );
        eprintln!("错误: {err}");
        return EXIT_LSP_MISSING;
    }
    let Some(language_server) = ext.language_servers.first() else {
        eprintln!(
            "错误: 扩展 {} 在 support.toml 里没有 language_servers",
            ext.id
        );
        return EXIT_USAGE;
    };
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    let request = ResolveRequest {
        id: &ext.id,
        version: &ext.version,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        language_server,
        settings: json!({}),
    };
    match WasmtimeHost::default().resolve(&request) {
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
        HostError::UnsupportedAbi { .. } | HostError::Wasm { .. } => EXIT_HOST,
        HostError::RequiresDownload { .. } => EXIT_REQUIRES_DOWNLOAD,
        HostError::LspMissing { .. } => EXIT_LSP_MISSING,
    }
}

/// `--settings`：内联 JSON，或 `@<文件路径>`；默认空对象。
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
    fn resolve_accepts_settings_flag() {
        let cli = Cli::try_parse_from([
            "zdext",
            "resolve",
            "php",
            "--worktree",
            "/tmp",
            "--settings",
            r#"{"intelephense":{"licenceKey":"demo"}}"#,
        ])
        .unwrap();
        let Command::Resolve { settings, .. } = cli.command else {
            panic!("应解析成 resolve");
        };
        assert_eq!(
            settings.as_deref(),
            Some(r#"{"intelephense":{"licenceKey":"demo"}}"#)
        );
    }

    #[test]
    fn parse_settings_defaults_to_empty_object() {
        assert_eq!(parse_settings(None).unwrap(), json!({}));
        assert_eq!(
            parse_settings(Some(r#"{"intelephense":{"licenceKey":"demo"}}"#)).unwrap(),
            json!({ "intelephense": { "licenceKey": "demo" } })
        );
        assert!(parse_settings(Some("[]")).is_err());
        assert!(parse_settings(Some("{oops")).is_err());
    }

    #[test]
    fn parse_settings_reads_at_file() {
        let path = std::env::temp_dir().join(format!("zdext-settings-{}.json", std::process::id()));
        std::fs::write(&path, r#"{"demo":{"x":1}}"#).unwrap();
        let settings = parse_settings(Some(&format!("@{}", path.display()))).unwrap();
        assert_eq!(settings, json!({ "demo": { "x": 1 } }));
        std::fs::remove_file(&path).ok();
        assert!(
            parse_settings(Some("@/nonexistent/settings.json")).is_err(),
            "读不到文件要报错"
        );
    }

    #[test]
    fn host_errors_map_to_exit_codes() {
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
}
