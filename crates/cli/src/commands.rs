use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Parser, Subcommand};
use serde_json::{Value, json};
use zedext_host::state::which_in;
use zedext_host::{
    DapRequest, Host, HostError, ResolveRequest, WasmtimeHost, ensure_lsp_available,
    installed_wasm_path,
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
/// 调试适配器解析不出来（扩展报错 / 适配器不存在 / 命令不在 PATH）。
pub const EXIT_DAP: i32 = 7;
/// `zedext dap run` 结束时程序仍停在断点上，有快照可看。
pub const EXIT_STOPPED: i32 = 10;

#[derive(Debug, Parser)]
#[command(
    name = "zedext",
    version,
    about = "Zed 扩展宿主：下载扩展并把语言类扩展翻译成 Neovim LSP 配置"
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Command,
}

#[derive(Debug, Subcommand)]
pub enum Command {
    /// 管理语言支持：看白名单、装扩展、自检（`zedext plugin list|install|check`）
    Plugin {
        #[command(subcommand)]
        command: PluginCommand,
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
    /// 起一个 stdio MCP server，把语言服务器的语义能力交给 agent
    Mcp {
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 手动指定 LSP 命令（跳过 Zed 扩展解析），如 --lsp "csharp-ls"
        #[arg(long)]
        lsp: Option<String>,
        /// LSP settings / initializationOptions：JSON 字符串，或 `@<文件路径>`
        #[arg(long)]
        settings: Option<String>,
    },
    /// 调试：`zedext dap run` 一条命令跑完一次调试；`zedext dap <id>` 只解析适配器命令
    #[command(args_conflicts_with_subcommands = true)]
    Dap {
        #[command(subcommand)]
        command: Option<Box<DapCommand>>,
        /// 扩展 id：只解析它声明的适配器启动命令，不启动进程
        id: Option<String>,
        /// 项目根（`zedext dap <id>` 必填）
        #[arg(long)]
        worktree: Option<PathBuf>,
        /// 适配器名（`[debug_adapters.<name>]`），缺省取扩展声明的第一个
        #[arg(long)]
        adapter: Option<String>,
        /// 调试配置 JSON，缺省 `{"request":"launch","program":"","args":[],"cwd":"<worktree>"}`
        #[arg(long)]
        config: Option<String>,
        /// 已装好的适配器可执行文件；缺省按适配器名在 PATH 里找
        #[arg(long)]
        adapter_path: Option<PathBuf>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 输出 JSON（错误也以 JSON 输出）
        #[arg(long)]
        json: bool,
    },
    /// 旧名，等价 `zedext plugin list`（保留到 1.0）
    #[command(hide = true)]
    List {
        /// 输出 JSON（Lua 插件与脚本使用）
        #[arg(long)]
        json: bool,
    },
    /// 旧名，等价 `zedext plugin install`（保留到 1.0）
    #[command(hide = true)]
    Install {
        id: String,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 旧名，等价 `zedext plugin check`（保留到 1.0）
    #[command(hide = true)]
    Verify {
        id: String,
        /// 项目根，默认当前目录
        #[arg(long)]
        worktree: Option<PathBuf>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
}

#[derive(Debug, Subcommand)]
pub enum DapCommand {
    /// 把一次调试压成一条命令：设断点、跑到停下、打印栈与变量，然后退出
    Run {
        /// 扩展 id（给了 --adapter-cmd 就不需要）
        id: Option<String>,
        /// 断点 `<文件>:<行>`，可重复；相对路径按项目根解析
        #[arg(long = "break", value_name = "FILE:LINE")]
        breaks: Vec<String>,
        /// 停下后自动单步 N 次，再打印状态
        #[arg(long, value_name = "N")]
        steps: Option<u32>,
        /// 停下后求值并打印，可重复；表达式原样交给调试适配器解释
        #[arg(long = "print", value_name = "EXPR")]
        prints: Vec<String>,
        /// 直接指定调试适配器命令；给了它就不走扩展解析、也不要求扩展已安装
        #[arg(long, value_name = "CMD")]
        adapter_cmd: Option<String>,
        /// 调试配置 JSON（字段同扩展的 debug_adapter_schemas），`request` 决定 launch/attach
        #[arg(long, value_name = "JSON")]
        config: Option<String>,
        /// 被调试程序路径，覆盖 --config 里的 program
        #[arg(long, value_name = "PATH")]
        program: Option<PathBuf>,
        /// 项目根，默认当前目录
        #[arg(long)]
        worktree: Option<PathBuf>,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 总超时（秒），默认 30；超时杀掉适配器
        #[arg(long, value_name = "SECONDS", default_value_t = 30)]
        timeout: u64,
        /// 结构化输出
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
pub enum PluginCommand {
    /// 列出白名单：已装版本与本机 LSP 状态
    List {
        /// 输出 JSON（Lua 插件与脚本使用；在 `list` 的字段上追加 installed / lsp）
        #[arg(long)]
        json: bool,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 下载并安装白名单扩展，装完报它需要的 LSP 状态
    Install {
        id: String,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 准入自检：LSP 二进制 + 宿主解析
    Check {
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
        Command::Plugin { command } => match command {
            PluginCommand::List { json, data_dir } => cmd_list(json, data_dir.as_deref()),
            PluginCommand::Install { id, data_dir } => cmd_install(&id, data_dir.as_deref()),
            PluginCommand::Check {
                id,
                worktree,
                data_dir,
            } => cmd_verify(&id, worktree.as_deref(), data_dir.as_deref()),
        },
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
        Command::Dap {
            command,
            id,
            worktree,
            adapter,
            config,
            adapter_path,
            data_dir,
            json,
        } => match command.map(|command| *command) {
            Some(DapCommand::Run {
                id,
                breaks,
                steps,
                prints,
                adapter_cmd,
                config,
                program,
                worktree,
                data_dir,
                timeout,
                json,
            }) => crate::dap::run(crate::dap::Options {
                id,
                worktree: worktree.unwrap_or_else(|| PathBuf::from(".")),
                breaks,
                steps,
                prints,
                config,
                program,
                adapter_cmd,
                data_dir,
                timeout: Duration::from_secs(timeout),
                json,
            }),
            None => {
                let Some(id) = id else {
                    eprintln!(
                        "错误: `zedext dap <扩展 id> --worktree <项目根>` 只解析适配器命令；要走一次调试用 `zedext dap run`"
                    );
                    return EXIT_USAGE;
                };
                let Some(worktree) = worktree else {
                    eprintln!("错误: `zedext dap <扩展 id>` 需要 --worktree <项目根>");
                    return EXIT_USAGE;
                };
                cmd_dap(
                    &id,
                    &worktree,
                    adapter.as_deref(),
                    config.as_deref(),
                    adapter_path.as_deref(),
                    data_dir.as_deref(),
                    json,
                )
            }
        },
        Command::Mcp {
            data_dir,
            lsp,
            settings,
        } => crate::mcp::run(crate::mcp::Options {
            data_dir,
            lsp,
            settings,
        }),
        // 旧名：行为完全不变，只在真正执行时提醒一次迁移。
        Command::List { json } => {
            eprintln!("{MIGRATED_LIST}");
            cmd_list(json, None)
        }
        Command::Install { id, data_dir } => {
            eprintln!("{MIGRATED_INSTALL}");
            cmd_install(&id, data_dir.as_deref())
        }
        Command::Verify {
            id,
            worktree,
            data_dir,
        } => {
            eprintln!("{MIGRATED_CHECK}");
            cmd_verify(&id, worktree.as_deref(), data_dir.as_deref())
        }
    }
}

const MIGRATED_LIST: &str = "提示: 已迁移到 `zedext plugin list`（旧名 `list` 保留到 1.0）";
const MIGRATED_INSTALL: &str =
    "提示: 已迁移到 `zedext plugin install`（旧名 `install` 保留到 1.0）";
const MIGRATED_CHECK: &str = "提示: 已迁移到 `zedext plugin check`（旧名 `verify` 保留到 1.0）";

fn cmd_list(as_json: bool, data_dir: Option<&Path>) -> i32 {
    let list = match SupportList::embedded() {
        Ok(list) => list,
        Err(err) => {
            eprintln!("错误: 内嵌 support.toml 解析失败: {err}");
            return EXIT_USAGE;
        }
    };
    let data_dir = resolve_data_dir(data_dir);
    if as_json {
        let items: Vec<Value> = list
            .extension
            .iter()
            .map(|ext| extension_json(ext, &data_dir))
            .collect();
        match serde_json::to_string_pretty(&items) {
            Ok(out) => println!("{out}"),
            Err(err) => {
                eprintln!("错误: 序列化白名单失败: {err}");
                return EXIT_USAGE;
            }
        }
    } else {
        print!("{}", render_plugin_list_text(&list.extension, &data_dir));
    }
    EXIT_OK
}

/// 白名单条目 + `installed` / `lsp` 两个附加字段；`list` 原有的字段一个不改。
fn extension_json(ext: &Extension, data_dir: &Path) -> Value {
    let mut value = serde_json::to_value(ext).expect("Extension 序列化不应失败");
    let installed = installed_version(data_dir, ext)
        .map(Value::from)
        .unwrap_or(Value::Null);
    let path = ext
        .needs_lsp_binary
        .as_deref()
        .and_then(|binary| which_in(binary, None))
        .map(|path| Value::from(path.to_string_lossy().into_owned()))
        .unwrap_or(Value::Null);
    let object = value.as_object_mut().expect("Extension 序列化成对象");
    object.insert("installed".into(), installed);
    object.insert(
        "lsp".into(),
        json!({ "binary": ext.needs_lsp_binary, "path": path }),
    );
    value
}

/// data-dir 下这个扩展实际装了哪个版本：白名单版本优先，否则取目录里最高的那个。
fn installed_version(data_dir: &Path, ext: &Extension) -> Option<String> {
    let id_dir = data_dir.join("extensions").join(&ext.id);
    if installed_wasm_path(data_dir, &ext.id, &ext.version).is_file() {
        return Some(ext.version.clone());
    }
    let mut versions: Vec<String> = std::fs::read_dir(&id_dir)
        .ok()?
        .flatten()
        .filter(|entry| entry.path().is_dir())
        .filter_map(|entry| entry.file_name().to_str().map(str::to_owned))
        .collect();
    versions.sort();
    versions.pop()
}

fn render_plugin_list_text(extensions: &[Extension], data_dir: &Path) -> String {
    let mut out = format!(
        "{:<14} {:<16} {:<10} {:<10} {:<21} {}\n",
        "id", "name", "status", "installed", "needs LSP", "本机"
    );
    for ext in extensions {
        let installed = installed_version(data_dir, ext).unwrap_or_else(|| "-".to_string());
        let needs = ext.needs_lsp_binary.as_deref().unwrap_or("-");
        let path = ext
            .needs_lsp_binary
            .as_deref()
            .and_then(|binary| which_in(binary, None))
            .map(|path| path.display().to_string())
            .unwrap_or_else(|| "✗".to_string());
        out.push_str(&format!(
            "{:<14} {:<16} {:<10} {:<10} {:<21} {}\n",
            ext.id, ext.name, ext.status, installed, needs, path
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
    let data_dir = resolve_data_dir(data_dir);
    eprintln!("下载 {}", download::download_url(id));
    let bytes = match download::fetch_archive(id, Duration::from_secs(180)) {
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
    print_lsp_status(ext, &data_dir);
    EXIT_OK
}

/// 装完扩展报它需要的 LSP 状态：缺了只提示，退出码不变（扩展确实装成功了）。
fn print_lsp_status(ext: &Extension, data_dir: &Path) {
    let Some(binary) = ext.needs_lsp_binary.as_deref() else {
        return;
    };
    match which_in(binary, None) {
        Some(path) => println!("LSP {binary}: {}", path.display()),
        None => {
            println!("LSP {binary}: ✗ 不在 PATH");
            println!(
                "缺少 LSP 二进制 {binary}；装好后用 `zedext plugin check {} --data-dir {}` 复核（安装方式见 README「管理语言支持」）",
                ext.id,
                data_dir.display()
            );
        }
    }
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
    let data_dir = resolve_data_dir(data_dir);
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
            "错误: 扩展未安装（缺少 {}），先跑 `zedext plugin install {}`",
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
    let data_dir = resolve_data_dir(data_dir);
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

fn cmd_dap(
    id: &str,
    worktree: &Path,
    adapter: Option<&str>,
    config: Option<&str>,
    adapter_path: Option<&Path>,
    data_dir: Option<&Path>,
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
    let data_dir = resolve_data_dir(data_dir);
    let wasm_path = installed_wasm_path(&data_dir, &ext.id, &ext.version);
    if !wasm_path.is_file() {
        eprintln!(
            "错误: 扩展未安装（缺少 {}），先跑 `zedext plugin install {}`",
            wasm_path.display(),
            ext.id
        );
        return EXIT_DOWNLOAD;
    }
    let install_dir = install_dest(&data_dir, ext);
    let declared = discover_adapters(&install_dir);
    let adapter = match adapter {
        Some(name) => {
            if declared.is_empty() {
                // 推不出声明列表时不做拦截：以扩展自己报错为准。
                name.to_string()
            } else if declared.iter().any(|known| known == name) {
                name.to_string()
            } else {
                return fail_dap(
                    format!(
                        "扩展 {} 没有适配器 {name}；已声明：{}",
                        ext.id,
                        declared.join(", ")
                    ),
                    as_json,
                );
            }
        }
        None => match declared.first() {
            Some(first) => first.clone(),
            None => {
                return fail_dap(
                    format!(
                        "扩展 {} 没有声明 debug_adapters，也没有 debug_adapter_schemas；用 --adapter 显式指定",
                        ext.id
                    ),
                    as_json,
                );
            }
        },
    };
    let config = match parse_dap_config(config, worktree) {
        Ok(config) => config,
        Err(err) => {
            eprintln!("错误: {err}");
            return EXIT_USAGE;
        }
    };
    // 扩展只在 `user-installed-path` 里认用户装好的适配器；不给就会去 GitHub 下载，
    // 而我们不支持下载。--adapter-path 优先，否则按适配器名在 PATH 里找一次。
    let user_installed_path = match adapter_path {
        Some(path) => Some(path.to_string_lossy().into_owned()),
        None => which_in(&adapter, None).map(|path| path.to_string_lossy().into_owned()),
    };
    let request = DapRequest {
        id: &ext.id,
        version: &ext.version,
        wasm_path: &wasm_path,
        adapter: &adapter,
        config,
        user_installed_path,
        worktree_root: worktree,
    };
    match WasmtimeHost::default().resolve_dap(&request) {
        Ok(binary) => {
            if as_json {
                match serde_json::to_string_pretty(&binary.to_json()) {
                    Ok(out) => println!("{out}"),
                    Err(err) => {
                        eprintln!("错误: 序列化 dap 结果失败: {err}");
                        return EXIT_HOST;
                    }
                }
            } else {
                println!("{}", binary.command);
                println!("参数: {}", binary.arguments.join(" "));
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

/// `dap_unavailable` 的早退：适配器名不对、扩展没声明适配器。
fn fail_dap(message: String, as_json: bool) -> i32 {
    let err = HostError::DapUnavailable { message };
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&err.to_json()).expect("HostError JSON 序列化不应失败")
        );
    }
    eprintln!("错误: {err}");
    exit_code_for(&err)
}

/// 扩展声明的调试适配器名：优先 `[debug_adapters.*]`，退化到
/// `debug_adapter_schemas/*.json` 的文件名。都推不出就返回空。
pub(crate) fn discover_adapters(install_dir: &Path) -> Vec<String> {
    let manifest = install_dir.join("extension.toml");
    if let Ok(text) = std::fs::read_to_string(&manifest)
        && let Ok(value) = text.parse::<toml::Value>()
        && let Some(table) = value
            .get("debug_adapters")
            .and_then(|value| value.as_table())
    {
        let mut names: Vec<String> = table.keys().cloned().collect();
        names.sort();
        if !names.is_empty() {
            return names;
        }
    }
    let schema_dir = install_dir.join("debug_adapter_schemas");
    let Ok(entries) = std::fs::read_dir(&schema_dir) else {
        return Vec::new();
    };
    let mut names: Vec<String> = entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            if path.extension() != Some(OsStr::new("json")) {
                return None;
            }
            path.file_stem()
                .map(|stem| stem.to_string_lossy().into_owned())
        })
        .collect();
    names.sort();
    names
}

/// `--config`：内联 JSON；缺省给最短的合法 launch 配置，`cwd` 取 worktree。
pub(crate) fn parse_dap_config(raw: Option<&str>, worktree: &Path) -> Result<String, String> {
    let Some(raw) = raw else {
        return Ok(json!({
            "request": "launch",
            "program": "",
            "args": [],
            "cwd": worktree.to_string_lossy(),
        })
        .to_string());
    };
    let value: Value =
        serde_json::from_str(raw).map_err(|err| format!("--config 不是合法 JSON: {err}"))?;
    if !value.is_object() {
        return Err("--config 必须是 JSON 对象".to_string());
    }
    Ok(value.to_string())
}

pub fn exit_code_for(err: &HostError) -> i32 {
    match err {
        HostError::UnsupportedAbi { .. } | HostError::Wasm { .. } => EXIT_HOST,
        HostError::RequiresDownload { .. } => EXIT_REQUIRES_DOWNLOAD,
        HostError::LspMissing { .. } => EXIT_LSP_MISSING,
        HostError::DapUnavailable { .. } => EXIT_DAP,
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

pub(crate) fn install_dest(data_dir: &Path, ext: &Extension) -> PathBuf {
    data_dir.join("extensions").join(&ext.id).join(&ext.version)
}

pub(crate) fn default_data_dir() -> PathBuf {
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
        return PathBuf::from(xdg).join("zedext");
    }
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join(".local").join("share").join("zedext")
}

/// 插件侧（Neovim）的 zedext 数据目录，等价于 `stdpath("data")/zedext`（`lua/zedext/config.lua:100`）：
/// 跟 `default_data_dir` 同一套 XDG 规则，只把基准目录换成 Neovim 的 data 目录
/// （Windows 上是 `LOCALAPPDATA/nvim-data`）。
fn neovim_data_dir() -> PathBuf {
    #[cfg(windows)]
    if let Some(local) = std::env::var_os("LOCALAPPDATA") {
        return PathBuf::from(local).join("nvim-data").join("zedext");
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME") {
        return PathBuf::from(xdg).join("nvim").join("zedext");
    }
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join(".local")
        .join("share")
        .join("nvim")
        .join("zedext")
}

/// 缺省 data-dir 的回落顺序：显式 `--data-dir` → CLI 缺省 → Neovim 侧 → CLI 缺省。
/// 第二项表示这次是否用了 Neovim 侧（提示交给调用方打，纯函数才好测）。
fn pick_data_dir(explicit: Option<&Path>, cli_default: &Path, neovim: &Path) -> (PathBuf, bool) {
    if let Some(dir) = explicit {
        return (dir.to_path_buf(), false);
    }
    if cli_default.join("extensions").is_dir() {
        return (cli_default.to_path_buf(), false);
    }
    if neovim.join("extensions").is_dir() {
        return (neovim.to_path_buf(), true);
    }
    (cli_default.to_path_buf(), false)
}

/// `--data-dir` 没给时按 `pick_data_dir` 选目录；走到 Neovim 侧就在 stderr 说一句
/// （`zedext mcp` 这种长驻进程只提醒一次）。只决定读写哪个目录，不创建、不迁移、不删除任何已装扩展。
pub(crate) fn resolve_data_dir(explicit: Option<&Path>) -> PathBuf {
    let (data_dir, from_neovim) = pick_data_dir(explicit, &default_data_dir(), &neovim_data_dir());
    if from_neovim {
        static NEOVIM_HINT: std::sync::Once = std::sync::Once::new();
        NEOVIM_HINT.call_once(|| {
            eprintln!(
                "提示: 未指定 --data-dir，改用 Neovim 侧的扩展目录 {}（插件装的扩展在这里）",
                data_dir.display()
            );
        });
    }
    data_dir
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn parses_plugin_list_and_json_flag() {
        let cli = Cli::try_parse_from(["zedext", "plugin", "list"]).unwrap();
        let Command::Plugin {
            command: PluginCommand::List { json, data_dir },
        } = cli.command
        else {
            panic!("应解析成 plugin list");
        };
        assert!(!json);
        assert!(data_dir.is_none());

        let cli = Cli::try_parse_from(["zedext", "plugin", "list", "--json"]).unwrap();
        let Command::Plugin {
            command: PluginCommand::List { json, .. },
        } = cli.command
        else {
            panic!("应解析成 plugin list");
        };
        assert!(json);

        // 旧名仍然可解析（隐藏别名）。
        let cli = Cli::try_parse_from(["zedext", "list", "--json"]).unwrap();
        assert!(matches!(cli.command, Command::List { json: true }));
    }

    #[test]
    fn plugin_subcommands_are_not_visible_in_help() {
        use clap::CommandFactory;
        let help = Cli::command().render_help().to_string();
        assert!(help.contains("plugin"), "{help}");
        assert!(help.contains("resolve"), "{help}");
        assert!(help.contains("mcp"), "{help}");
        assert!(help.contains("dap"), "{help}");
        // 旧名是隐藏别名：不出现在命令列表（描述文字里提到它们不算）。
        for old in ["list", "install", "verify"] {
            let listed = help
                .lines()
                .any(|line| line.trim_start().starts_with(&format!("{old} ")));
            assert!(!listed, "`{old}` 不该出现在 --help 的命令列表里:\n{help}");
        }
    }

    #[test]
    fn resolve_requires_worktree() {
        let err = Cli::try_parse_from(["zedext", "resolve", "emmylua"]).unwrap_err();
        assert_eq!(err.kind(), clap::error::ErrorKind::MissingRequiredArgument);
        let cli = Cli::try_parse_from([
            "zedext",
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
    fn parses_plugin_install_and_check() {
        let cli =
            Cli::try_parse_from(["zedext", "plugin", "install", "zig", "--data-dir", "/tmp/x"])
                .unwrap();
        assert!(matches!(
            cli.command,
            Command::Plugin {
                command: PluginCommand::Install { .. }
            }
        ));
        let cli = Cli::try_parse_from(["zedext", "plugin", "check", "zig", "--worktree", "/tmp"])
            .unwrap();
        let Command::Plugin {
            command: PluginCommand::Check { id, worktree, .. },
        } = cli.command
        else {
            panic!("应解析成 plugin check");
        };
        assert_eq!(id, "zig");
        assert_eq!(worktree.as_deref(), Some(Path::new("/tmp")));

        // 旧名仍可解析。
        assert!(matches!(
            Cli::try_parse_from(["zedext", "install", "zig"])
                .unwrap()
                .command,
            Command::Install { .. }
        ));
        assert!(matches!(
            Cli::try_parse_from(["zedext", "verify", "zig"])
                .unwrap()
                .command,
            Command::Verify { .. }
        ));
    }

    #[test]
    fn resolve_accepts_settings_flag() {
        let cli = Cli::try_parse_from([
            "zedext",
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
        let path =
            std::env::temp_dir().join(format!("zedext-settings-{}.json", std::process::id()));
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
        assert_eq!(
            exit_code_for(&HostError::DapUnavailable {
                message: "netcoredbg 不在 PATH".into(),
            }),
            EXIT_DAP
        );
    }

    #[test]
    fn parses_dap_subcommand() {
        let cli = Cli::try_parse_from([
            "zedext",
            "dap",
            "csharp",
            "--worktree",
            "/tmp/proj",
            "--adapter",
            "netcoredbg",
            "--config",
            r#"{"request":"launch","program":"a.dll"}"#,
            "--json",
        ])
        .unwrap();
        let Command::Dap {
            adapter,
            config,
            json,
            adapter_path,
            ..
        } = cli.command
        else {
            panic!("应解析成 dap");
        };
        assert_eq!(adapter.as_deref(), Some("netcoredbg"));
        assert_eq!(
            config.as_deref(),
            Some(r#"{"request":"launch","program":"a.dll"}"#)
        );
        assert!(adapter_path.is_none());
        assert!(json);

        // 旧的「只解析」用法仍可解析；--worktree 改在运行前校验，好让 run 子命令共用 dap。
        let cli = Cli::try_parse_from(["zedext", "dap", "csharp"]).unwrap();
        let Command::Dap {
            command: None,
            id,
            worktree,
            ..
        } = cli.command
        else {
            panic!("应解析成 dap <id>");
        };
        assert_eq!(id.as_deref(), Some("csharp"));
        assert!(worktree.is_none());

        // 新子命令：run 的参数与旧用法互不冲突。
        let cli = Cli::try_parse_from([
            "zedext",
            "dap",
            "run",
            "csharp",
            "--break",
            "a.cs:3",
            "--steps",
            "2",
            "--print",
            "userCount",
            "--json",
        ])
        .unwrap();
        let Command::Dap { command, .. } = cli.command else {
            panic!("应解析成 dap");
        };
        let Some(DapCommand::Run {
            steps,
            breaks,
            prints,
            json,
            ..
        }) = command.map(|command| *command)
        else {
            panic!("应解析成 dap run");
        };
        assert_eq!(steps, Some(2));
        assert_eq!(breaks, vec!["a.cs:3".to_string()]);
        assert_eq!(prints, vec!["userCount".to_string()]);
        assert!(json);
    }

    #[test]
    fn discover_adapters_prefers_manifest_then_schemas() {
        let dir = std::env::temp_dir().join(format!("zedext-dap-adapters-{}", std::process::id()));
        let schema_dir = dir.join("debug_adapter_schemas");
        std::fs::create_dir_all(&schema_dir).unwrap();

        std::fs::write(
            dir.join("extension.toml"),
            "[debug_adapters.netcoredbg]\nschema_path = \"debug_adapter_schemas/netcoredbg.json\"\n",
        )
        .unwrap();
        assert_eq!(discover_adapters(&dir), vec!["netcoredbg".to_string()]);

        // manifest 没声明 debug_adapters：退化到 schema 文件名
        std::fs::write(dir.join("extension.toml"), "id = \"demo\"\n").unwrap();
        std::fs::write(schema_dir.join("lldb.json"), "{}").unwrap();
        std::fs::write(schema_dir.join("netcoredbg.json"), "{}").unwrap();
        std::fs::write(schema_dir.join("notes.txt"), "").unwrap();
        assert_eq!(
            discover_adapters(&dir),
            vec!["lldb".to_string(), "netcoredbg".to_string()]
        );

        // 两处都没有：返回空，由调用方要求 --adapter
        std::fs::remove_file(dir.join("extension.toml")).unwrap();
        std::fs::remove_dir_all(&schema_dir).unwrap();
        assert!(discover_adapters(&dir).is_empty());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn parse_dap_config_defaults_and_normalizes() {
        let default = parse_dap_config(None, Path::new("/tmp/proj")).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&default).unwrap(),
            json!({
                "request": "launch",
                "program": "",
                "args": [],
                "cwd": "/tmp/proj",
            })
        );
        let normalized = parse_dap_config(
            Some(r#"{"request": "attach", "processId": 42}"#),
            Path::new("/x"),
        )
        .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&normalized).unwrap(),
            json!({ "request": "attach", "processId": 42 })
        );
        assert!(parse_dap_config(Some("[]"), Path::new("/x")).is_err());
        assert!(parse_dap_config(Some("{oops"), Path::new("/x")).is_err());
    }

    #[test]
    fn plugin_list_text_has_header_and_rows() {
        let list = SupportList::embedded().unwrap();
        let data_dir =
            std::env::temp_dir().join(format!("zedext-plugin-list-{}", std::process::id()));
        std::fs::create_dir_all(&data_dir).unwrap();
        let text = render_plugin_list_text(&list.extension, &data_dir);
        assert!(
            text.starts_with("id             name             status"),
            "{text}"
        );
        for column in ["installed", "needs LSP", "本机", "✗"] {
            assert!(text.contains(column), "{text}");
        }
        assert!(text.contains("emmylua"), "{text}");
        assert!(text.contains("pending"), "{text}");
        // 空 data_dir：一个都没装，installed 列是 `-`。
        assert!(text.lines().nth(1).unwrap().contains(" - "), "{text}");
        std::fs::remove_dir_all(&data_dir).ok();
    }

    #[test]
    fn plugin_list_json_appends_installed_and_lsp() {
        let list = SupportList::embedded().unwrap();
        let data_dir =
            std::env::temp_dir().join(format!("zedext-plugin-json-{}", std::process::id()));
        std::fs::create_dir_all(&data_dir).unwrap();
        let ext = list.find("csharp").unwrap();
        let value = extension_json(ext, &data_dir);
        // 旧字段一个不少。
        for key in [
            "id",
            "name",
            "version",
            "abi",
            "status",
            "language_servers",
            "filetypes",
        ] {
            assert!(value.get(key).is_some(), "缺 {key}: {value}");
        }
        assert_eq!(value["installed"], Value::Null);
        assert_eq!(value["lsp"]["binary"], "csharp-ls");
        assert!(value["lsp"].as_object().unwrap().contains_key("path"));

        // 白名单版本装上后 installed 报那个版本；只有别的版本时装最高的那个。
        let pinned = data_dir.join("extensions/csharp/1.3.0");
        std::fs::create_dir_all(&pinned).unwrap();
        std::fs::write(pinned.join("extension.wasm"), b"").unwrap();
        assert_eq!(installed_version(&data_dir, ext).as_deref(), Some("1.3.0"));
        let other = data_dir.join("extensions/zig/0.9.0");
        std::fs::create_dir_all(&other).unwrap();
        let zig = list.find("zig").unwrap();
        assert_eq!(installed_version(&data_dir, zig).as_deref(), Some("0.9.0"));
        std::fs::remove_dir_all(&data_dir).ok();
    }

    fn temp_root(tag: &str) -> PathBuf {
        let root =
            std::env::temp_dir().join(format!("zedext-data-dir-{tag}-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn explicit_data_dir_wins_and_does_not_probe() {
        let root = temp_root("explicit");
        let explicit = root.join("explicit");
        // 两边缺省目录都“有扩展”，显式值仍然原样胜出，且不算探测。
        std::fs::create_dir_all(root.join("cli/extensions")).unwrap();
        std::fs::create_dir_all(root.join("nvim/extensions")).unwrap();
        let (picked, probed) =
            pick_data_dir(Some(&explicit), &root.join("cli"), &root.join("nvim"));
        assert_eq!(picked, explicit);
        assert!(!probed);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn cli_default_wins_when_it_already_has_extensions() {
        let root = temp_root("cli");
        std::fs::create_dir_all(root.join("cli/extensions/csharp/1.3.0")).unwrap();
        std::fs::create_dir_all(root.join("nvim/extensions")).unwrap();
        let (picked, probed) = pick_data_dir(None, &root.join("cli"), &root.join("nvim"));
        assert_eq!(picked, root.join("cli"));
        assert!(!probed);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn neovim_side_is_used_when_cli_default_is_empty() {
        let root = temp_root("nvim");
        std::fs::create_dir_all(root.join("cli")).unwrap();
        std::fs::create_dir_all(root.join("nvim/extensions/csharp/1.3.0")).unwrap();
        let (picked, probed) = pick_data_dir(None, &root.join("cli"), &root.join("nvim"));
        assert_eq!(picked, root.join("nvim"));
        assert!(probed);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn falls_back_to_cli_default_when_neither_side_has_extensions() {
        let root = temp_root("none");
        std::fs::create_dir_all(root.join("cli")).unwrap();
        std::fs::create_dir_all(root.join("nvim")).unwrap();
        let (picked, probed) = pick_data_dir(None, &root.join("cli"), &root.join("nvim"));
        assert_eq!(picked, root.join("cli"));
        assert!(!probed);
        std::fs::remove_dir_all(&root).ok();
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
