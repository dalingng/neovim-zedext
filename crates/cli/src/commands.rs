use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::time::Duration;

use clap::{Parser, Subcommand};
use serde_json::{Value, json};
use zedext_host::state::which_in;
use zedext_host::{
    DapRequest, Host, HostError, ResolveRequest, WasmtimeHost, ensure_lsp_available,
};
use zedext_registry::{catalog, download, manifest, unpack};

pub const EXIT_OK: i32 = 0;
/// 用法错误、manifest 不支持、参数不合法。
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
    /// 管理语言支持：看已装扩展、装扩展、自检（`zedext plugin list|install|check`）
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
        /// 指定 language server（`[language_servers.<id>]` 的键名）；缺省取扩展声明的第一个
        #[arg(long, value_name = "ID")]
        server: Option<String>,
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
    /// 列出已装扩展：版本与本机 LSP 状态
    List {
        /// 输出 JSON（Lua 插件与脚本使用；在 `list` 的字段上追加 installed / lsp）
        #[arg(long)]
        json: bool,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 安装扩展：清单内按 pinned 版本 + sha256；清单外装最新版（可选 --sha256 校验）
    Install {
        id: String,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 清单外扩展的可选校验和（64 位十六进制）；清单内仍以 pinned 值为准
        #[arg(long, value_name = "HEX")]
        sha256: Option<String>,
    },
    /// 准入自检：LSP 二进制 + 宿主解析
    Check {
        id: String,
        /// 项目根，默认当前目录
        #[arg(long)]
        worktree: Option<PathBuf>,
        #[arg(long)]
        data_dir: Option<PathBuf>,
        /// 指定 language server（`[language_servers.<id>]` 的键名）；缺省取扩展声明的第一个
        #[arg(long, value_name = "ID")]
        server: Option<String>,
    },
    /// 拉市场目录 + 本地已装状态（安装窗口的数据源；缓存 24 h）
    Catalog {
        /// 输出 JSON（安装窗口与脚本用）
        #[arg(long)]
        json: bool,
        /// 忽略 24 h 缓存，强制重新拉取
        #[arg(long)]
        refresh: bool,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
    /// 静态自检：不实例化 wasm，只报 language / lsp / dap / snippets 四类判定
    Preflight {
        id: String,
        /// 输出 JSON
        #[arg(long)]
        json: bool,
        /// 扩展安装根目录，默认 XDG data 目录下的 zedext
        #[arg(long)]
        data_dir: Option<PathBuf>,
    },
}

pub fn run(cli: Cli) -> i32 {
    match cli.command {
        Command::Plugin { command } => match command {
            PluginCommand::List { json, data_dir } => cmd_list(json, data_dir.as_deref()),
            PluginCommand::Install {
                id,
                data_dir,
                sha256,
            } => cmd_install(&id, data_dir.as_deref(), sha256.as_deref()),
            PluginCommand::Check {
                id,
                worktree,
                data_dir,
                server,
            } => cmd_verify(
                &id,
                worktree.as_deref(),
                data_dir.as_deref(),
                server.as_deref(),
            ),
            PluginCommand::Catalog {
                json,
                refresh,
                data_dir,
            } => cmd_catalog(json, refresh, data_dir.as_deref()),
            PluginCommand::Preflight { id, json, data_dir } => {
                cmd_preflight(&id, json, data_dir.as_deref())
            }
        },
        Command::Resolve {
            id,
            worktree,
            data_dir,
            settings,
            server,
            json,
        } => cmd_resolve(
            &id,
            &worktree,
            data_dir.as_deref(),
            settings.as_deref(),
            server.as_deref(),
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
            cmd_install(&id, data_dir.as_deref(), None)
        }
        Command::Verify {
            id,
            worktree,
            data_dir,
        } => {
            eprintln!("{MIGRATED_CHECK}");
            cmd_verify(&id, worktree.as_deref(), data_dir.as_deref(), None)
        }
    }
}

const MIGRATED_LIST: &str = "提示: 已迁移到 `zedext plugin list`（旧名 `list` 保留到 1.0）";
const MIGRATED_INSTALL: &str =
    "提示: 已迁移到 `zedext plugin install`（旧名 `install` 保留到 1.0）";
const MIGRATED_CHECK: &str = "提示: 已迁移到 `zedext plugin check`（旧名 `verify` 保留到 1.0）";

fn cmd_list(as_json: bool, data_dir: Option<&Path>) -> i32 {
    let data_dir = resolve_data_dir(data_dir);
    let entries = list_entries(&data_dir);
    if as_json {
        let items: Vec<Value> = entries.iter().map(list_entry_json).collect();
        match serde_json::to_string_pretty(&items) {
            Ok(out) => println!("{out}"),
            Err(err) => {
                eprintln!("错误: 序列化扩展清单失败: {err}");
                return EXIT_USAGE;
            }
        }
    } else {
        print!("{}", render_plugin_list_text(&entries));
    }
    EXIT_OK
}

/// `plugin list` 的一行：全部来自已装目录的 manifest，状态是静态判定的。
#[derive(Debug, Clone)]
struct ListEntry {
    id: String,
    name: Option<String>,
    version: Option<String>,
    abi: Option<String>,
    archive_sha256: String,
    status: String,
    capabilities: Vec<String>,
    language_servers: Vec<String>,
    needs_lsp_binary: Option<String>,
    known_limits: Vec<String>,
    host_imports: Vec<String>,
    filetypes: BTreeMap<String, String>,
    installed: Option<String>,
    lsp_path: Option<String>,
    /// 已装目录里真实存在的 snippet 文件绝对路径（声明顺序）。
    snippets: Vec<String>,
}

impl ListEntry {
    /// 已装扩展：manifest 能读就读，读不到的字段给 null / 空数组，键不删。
    fn from_installed(data_dir: &Path, id: &str) -> Option<Self> {
        let version = manifest::latest_installed_version(data_dir, id)?;
        let install_dir = manifest::install_dir(data_dir, id, &version);
        let parsed = manifest::ExtensionManifest::load(&install_dir).ok();
        let filetypes = parsed
            .as_ref()
            .map(|ext| filetypes_from_manifest(ext, &install_dir))
            .unwrap_or_default();
        let language_servers = parsed
            .as_ref()
            .map(|ext| {
                ext.server_names()
                    .into_iter()
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        // manifest 没有二进制字段：server 键与语言同名时取不到（见 `default_binary`），
        // 那种条目只有 `plugin check` 跑一次解析才拿得到真名字。
        let needs_lsp_binary = parsed
            .as_ref()
            .and_then(|ext| ext.default_binary().map(str::to_owned));
        // 和 `check` / `preflight` 同一个解析（扩展目录 → PATH），不然两条命令会互相打脸。
        let lsp_path = needs_lsp_binary
            .as_deref()
            .and_then(|binary| ensure_lsp_available(binary, &install_dir).ok());
        let snippets = parsed
            .as_ref()
            .map(|ext| {
                ext.snippet_paths()
                    .into_iter()
                    .map(|relative| install_dir.join(relative))
                    .filter(|path| path.is_file())
                    // manifest 里可能写 `./snippets/x.json`：去掉 `.` 段，给干净的绝对路径。
                    .map(|path| path.components().collect::<PathBuf>())
                    .map(|path| path.to_string_lossy().into_owned())
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let status = static_status(parsed.as_ref()).to_string();
        let capabilities = if language_servers.is_empty() {
            Vec::new()
        } else {
            vec!["lsp".to_string()]
        };
        Some(Self {
            id: id.to_string(),
            name: parsed.as_ref().and_then(|ext| ext.name.clone()),
            version: Some(version.clone()),
            abi: parsed.as_ref().and_then(|ext| ext.abi().map(str::to_owned)),
            archive_sha256: String::new(),
            status,
            capabilities,
            language_servers,
            needs_lsp_binary,
            known_limits: Vec::new(),
            host_imports: Vec::new(),
            filetypes,
            installed: Some(version),
            lsp_path,
            snippets,
        })
    }
}

fn list_entries(data_dir: &Path) -> Vec<ListEntry> {
    installed_extension_ids(data_dir)
        .iter()
        .filter_map(|id| ListEntry::from_installed(data_dir, id))
        .collect()
}

/// 静态状态值域（`plugin list --json` 的契约）：`parsable` = manifest 可读 + ABI 在窗口内 +
/// 有默认 server；`language-only` = 没有 `language_servers`（纯语法，有高亮无 LSP）；
/// `broken` = manifest 读不出，或 ABI 越界，或所有 server 都要求用户 opt-in（本版不替用户挑）。
fn static_status(parsed: Option<&manifest::ExtensionManifest>) -> &'static str {
    let Some(ext) = parsed else {
        return "broken";
    };
    if let Some(abi) = ext.abi()
        && !abi_supported(abi)
    {
        return "broken";
    }
    if ext.language_servers.is_empty() {
        return "language-only";
    }
    if ext.default_server().is_none() {
        return "broken";
    }
    "parsable"
}

/// ABI 是否落在宿主支持的窗口内（0.6.0–0.7.0）。
fn abi_supported(abi: &str) -> bool {
    zedext_host::abi::AbiVersion::parse(abi).is_some_and(|version| version.is_supported_world())
}

/// `<data_dir>/extensions/*` 的目录名（已装过的扩展 id），字典序。
pub(crate) fn installed_extension_ids(data_dir: &Path) -> Vec<String> {
    let mut ids: Vec<String> = std::fs::read_dir(data_dir.join("extensions"))
        .map(|entries| {
            entries
                .flatten()
                .filter(|entry| entry.path().is_dir())
                .filter_map(|entry| entry.file_name().to_str().map(str::to_owned))
                .filter(|name| !name.starts_with('.'))
                .collect()
        })
        .unwrap_or_default();
    ids.sort();
    ids
}

/// 与清单 JSON 完全相同的字段集；取不到值的字段给 null / 空数组，键一个不少。
fn list_entry_json(entry: &ListEntry) -> Value {
    json!({
        "id": entry.id,
        "name": entry.name,
        "version": entry.version,
        "abi": entry.abi,
        "archive_sha256": entry.archive_sha256,
        "status": entry.status,
        "capabilities": entry.capabilities,
        "language_servers": entry.language_servers,
        "needs_lsp_binary": entry.needs_lsp_binary,
        "known_limits": entry.known_limits,
        "host_imports": entry.host_imports,
        "filetypes": entry.filetypes,
        "installed": entry.installed,
        "snippets": entry.snippets,
        "lsp": {
            "binary": entry.needs_lsp_binary,
            "path": entry.lsp_path,
            // 声明了 server 却取不到二进制名（键同名语言）时也标出来，免得读成「不需要 LSP」。
            "required": entry.needs_lsp_binary.is_some() || !entry.language_servers.is_empty(),
        },
    })
}

/// `本机` 列：解析到 → 绝对路径；有二进制名但解析不到 → `✗`；命令由扩展 wasm 决定 → `?`；
/// 扩展没声明 server（纯语法，或 manifest 读不出的 `broken`）→ `-`。
fn lsp_path_cell(entry: &ListEntry) -> &str {
    match (&entry.needs_lsp_binary, &entry.lsp_path) {
        (_, Some(path)) => path,
        (Some(_), None) => "✗",
        (None, None) if entry.language_servers.is_empty() => "-",
        (None, None) => "?",
    }
}

fn render_plugin_list_text(entries: &[ListEntry]) -> String {
    let mut out = format!(
        "{:<14} {:<16} {:<14} {:<10} {:<21} {}\n",
        "id", "name", "status", "installed", "needs LSP", "本机"
    );
    for entry in entries {
        let name = entry.name.as_deref().unwrap_or("-");
        let installed = entry.installed.as_deref().unwrap_or("-");
        let needs = entry.needs_lsp_binary.as_deref().unwrap_or("-");
        out.push_str(&format!(
            "{:<14} {:<16} {:<14} {:<10} {:<21} {}\n",
            entry.id,
            name,
            entry.status,
            installed,
            needs,
            lsp_path_cell(entry)
        ));
    }
    if !entries.is_empty() {
        out.push_str(
            "`?` = 命令由扩展 wasm 决定，本命令静态判不了，跑 `zedext plugin check <id>` 看结果\n\
             `-` = 扩展没声明要 LSP；`✗` = 按 manifest 的 server 键当二进制名没找到\n\
             `needs LSP` 与 `✗` 都是静态推断（manifest 没有二进制字段，server 键只是社区惯例）：\n\
             `✗` 不代表这扩展用不了，真命令由 wasm 决定，跑 `zedext plugin check <id>` 看结果\n",
        );
    }
    out
}

/// 从已装目录的 `languages/*/config.toml` 合成 `{Zed 语言名: Neovim filetype}`；
/// `plugin list`（清单外扩展）与 `plugin preflight` 共用这一处。
fn filetypes_from_manifest(
    ext: &manifest::ExtensionManifest,
    install_dir: &Path,
) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for entry in ext.language_configs(install_dir) {
        let Ok(config) = entry.config else { continue };
        let name = config.name.unwrap_or(entry.dir);
        if let Some(filetype) = nvim_filetype(&name, &config.path_suffixes) {
            out.entry(name).or_insert(filetype);
        }
    }
    out
}

/// 选 Neovim filetype：优先与语言名同名的后缀（TOML → toml），否则取最短的后缀
/// （CSharp → cs，MSBuild File → proj）。
fn nvim_filetype(language: &str, suffixes: &[String]) -> Option<String> {
    let lower = language.to_lowercase();
    if let Some(hit) = suffixes
        .iter()
        .find(|suffix| suffix.to_lowercase() == lower)
    {
        return Some(hit.to_lowercase());
    }
    suffixes
        .iter()
        .min_by_key(|suffix| (suffix.len(), (*suffix).clone()))
        .map(|suffix| suffix.to_lowercase())
}

/// 扩展 id / 版本号直接拼进目录名，只允许单个路径分量。
fn validate_path_component(value: &str, kind: &str) -> Result<(), String> {
    if value.is_empty()
        || value == "."
        || value == ".."
        || value.contains('/')
        || value.contains('\\')
    {
        return Err(format!("{kind} 不合法: {value}"));
    }
    Ok(())
}

fn cmd_install(id: &str, data_dir: Option<&Path>, expected_sha: Option<&str>) -> i32 {
    if let Err(err) = validate_path_component(id, "扩展 id") {
        eprintln!("错误: {err}");
        return EXIT_USAGE;
    }
    let data_dir = resolve_data_dir(data_dir);
    install_extension(id, &data_dir, expected_sha)
}

/// 装最新版（`<id>/download`）：打印实测 sha256，`--sha256` 给了才校验；版本号从解包后的
/// `extension.toml` 取，先落到临时目录再改名（同 id 覆盖安装时也走这条路，全程原子）。
fn install_extension(id: &str, data_dir: &Path, expected_sha: Option<&str>) -> i32 {
    eprintln!("下载 {}", download::download_url(id));
    let bytes = match download::fetch_archive(id, Duration::from_secs(180)) {
        Ok(bytes) => bytes,
        Err(err) => {
            eprintln!("错误: 下载失败: {err:#}");
            return EXIT_DOWNLOAD;
        }
    };
    let sha = download::sha256_hex(&bytes);
    if let Some(expected) = expected_sha
        && !download::verify_sha256(&bytes, expected)
    {
        eprintln!("错误: --sha256 校验失败: 期望 {expected}，实测 {sha}");
        return EXIT_DOWNLOAD;
    }
    println!("sha256 {sha}");
    let parent = data_dir.join("extensions").join(id);
    let staging = parent.join(format!(".unpack-{}", std::process::id()));
    let staged = (|| -> Result<PathBuf, String> {
        std::fs::create_dir_all(&parent)
            .map_err(|err| format!("创建安装目录 {} 失败: {err}", parent.display()))?;
        if staging.exists() {
            std::fs::remove_dir_all(&staging)
                .map_err(|err| format!("清理临时目录 {} 失败: {err}", staging.display()))?;
        }
        std::fs::create_dir_all(&staging)
            .map_err(|err| format!("创建临时目录 {} 失败: {err}", staging.display()))?;
        unpack::extract_tar_gz(&bytes, &staging).map_err(|err| format!("解包失败: {err:#}"))?;
        if !staging.join("extension.toml").is_file() {
            return Err("解包后缺少 extension.toml（归档不是 Zed 扩展？）".to_string());
        }
        let ext = manifest::ExtensionManifest::load(&staging)
            .map_err(|err| format!("读取 extension.toml 失败: {err:#}"))?;
        let version = ext.version.trim().to_string();
        validate_path_component(&version, "扩展版本号")?;
        let dest = parent.join(&version);
        if dest.exists() {
            std::fs::remove_dir_all(&dest)
                .map_err(|err| format!("清理旧安装目录 {} 失败: {err}", dest.display()))?;
        }
        std::fs::rename(&staging, &dest)
            .map_err(|err| format!("移动安装目录到 {} 失败: {err}", dest.display()))?;
        Ok(dest)
    })();
    let _ = std::fs::remove_dir_all(&staging);
    match staged {
        Ok(dest) => {
            println!("installed {}", dest.display());
            print_lsp_status(&dest, id, data_dir);
            EXIT_OK
        }
        Err(err) => {
            eprintln!("错误: {err}");
            EXIT_DOWNLOAD
        }
    }
}

/// 装完扩展报它默认 server 要的 LSP 状态：缺了只提示，退出码不变（扩展确实装成功了）。
/// manifest 里没有二进制字段，键与语言同名时取不到（见 `default_binary`），那种情况静默跳过，
/// 交给 `zedext plugin check` 跑一次真实解析。
fn print_lsp_status(install_dir: &Path, id: &str, data_dir: &Path) {
    let Ok(ext) = manifest::ExtensionManifest::load(install_dir) else {
        return;
    };
    let Some(binary) = ext.default_binary() else {
        return;
    };
    print!("{}", lsp_status_text(binary, install_dir, id, data_dir));
}

/// 装完的 LSP 提示：命中就报解析到的绝对路径（扩展目录或 `PATH`），没命中就说清两处都没有。
/// 解析与 `check` / `list` 共用 `ensure_lsp_available`，不在这儿另写一份。
fn lsp_status_text(binary: &str, install_dir: &Path, id: &str, data_dir: &Path) -> String {
    match ensure_lsp_available(binary, install_dir) {
        Ok(path) => format!("LSP {binary}: {path}\n"),
        Err(_) => format!(
            "LSP {binary}: ✗ 本机没有\n缺少 LSP 二进制 {binary}：装进 PATH，或放进扩展目录 {}；装好后用 `zedext plugin check {id} --data-dir {}` 复核（安装方式见 README「管理语言支持」）\n",
            install_dir.display(),
            data_dir.display()
        ),
    }
}

fn cmd_resolve(
    id: &str,
    worktree: &Path,
    data_dir: Option<&Path>,
    settings: Option<&str>,
    server: Option<&str>,
    as_json: bool,
) -> i32 {
    let data_dir = resolve_data_dir(data_dir);
    let Some(version) = manifest::latest_installed_version(&data_dir, id) else {
        eprintln!(
            "错误: 扩展 {id} 未安装（找不到 {}），先跑 `zedext plugin install {id}`",
            data_dir.join("extensions").join(id).display()
        );
        return EXIT_DOWNLOAD;
    };
    let install_dir = manifest::install_dir(&data_dir, id, &version);
    let ext = match manifest::ExtensionManifest::load(&install_dir) {
        Ok(ext) => ext,
        Err(err) => {
            eprintln!("错误: 读取扩展 manifest 失败: {err:#}");
            return EXIT_DOWNLOAD;
        }
    };
    let language_server = match choose_server(id, &ext, server) {
        Ok(name) => name,
        Err(message) => {
            eprintln!("错误: {message}");
            return EXIT_USAGE;
        }
    };
    let wasm_path = install_dir.join("extension.wasm");
    if !wasm_path.is_file() {
        if ext.abi().is_some() {
            return report_missing_wasm(id, &wasm_path);
        }
        eprintln!("错误: 扩展 {id} 没有 extension.wasm（纯语法扩展，不提供 LSP）");
        return EXIT_USAGE;
    }
    let settings = match parse_settings(settings) {
        Ok(settings) => settings,
        Err(err) => {
            eprintln!("错误: {err}");
            return EXIT_USAGE;
        }
    };
    let request = ResolveRequest {
        id,
        version: &version,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        language_server,
        settings,
    };
    print_resolve_result(&request, as_json)
}

fn print_resolve_result(request: &ResolveRequest<'_>, as_json: bool) -> i32 {
    let host = WasmtimeHost::default();
    match host.resolve(request) {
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

/// 「已装但缺 `extension.wasm`」的统一出口：`check` / `resolve` / `preflight` 共用一条文案
/// 与一个退出码（`EXIT_DOWNLOAD`），免得同一个残缺安装给出三种错误。
fn report_missing_wasm(id: &str, wasm_path: &Path) -> i32 {
    eprintln!(
        "错误: 扩展未安装（缺少 {}），先跑 `zedext plugin install {id}`",
        wasm_path.display()
    );
    EXIT_DOWNLOAD
}

fn cmd_verify(
    id: &str,
    worktree: Option<&Path>,
    data_dir: Option<&Path>,
    server: Option<&str>,
) -> i32 {
    let data_dir = resolve_data_dir(data_dir);
    let worktree = worktree.unwrap_or_else(|| Path::new("."));
    verify_installed(id, &data_dir, worktree, server)
}

/// 选要解析的 language server：`--server` 指定的必须是 manifest 里声明过的（未知 id 列出可用的），
/// 缺省取 `default_server()`——全部要求用户 opt-in 的扩展没有默认值，本版不替用户挑。
fn choose_server<'a>(
    id: &str,
    ext: &'a manifest::ExtensionManifest,
    wanted: Option<&'a str>,
) -> Result<&'a str, String> {
    if let Some(name) = wanted {
        if ext.language_servers.contains_key(name) {
            return Ok(name);
        }
        let available = ext.server_names();
        return Err(if available.is_empty() {
            format!("扩展 {id} 的 extension.toml 没有 language_servers，不提供 LSP（纯语法扩展？）")
        } else {
            format!(
                "扩展 {id} 没有 language server `{name}`；可用：{}",
                available.join(", ")
            )
        });
    }
    if let Some(name) = ext.default_server() {
        return Ok(name);
    }
    Err(if ext.language_servers.is_empty() {
        format!("扩展 {id} 的 extension.toml 没有 language_servers，不提供 LSP（纯语法扩展？）")
    } else {
        format!(
            "扩展 {id} 的所有 language server 都要求用户 opt-in（opt_in_languages），本版无法替用户选择；用 --server 显式指定"
        )
    })
}

/// 静态预检只是提示，不是判据。
///
/// `extension.toml` 没有二进制字段，社区惯例是拿 `[language_servers.<name>]` 的键当二进制名
/// （csharp-ls / taplo 成立），但 scss 扩展的 `scss-lsp` 实际包的是
/// `vscode-css-language-server`（#89）。猜错不该短路——真名字只有跑 wasm 才知道，
/// 所以这里只返回一句 note，是否可用交给下面的真实解析结果。
fn static_binary_hint(ext: &manifest::ExtensionManifest, install_dir: &Path) -> Option<String> {
    let binary = ext.default_binary()?;
    ensure_lsp_available(binary, install_dir).err()?;
    Some(format!(
        "静态推断的 LSP 名 `{binary}` 本机没有（server 键只是社区惯例，manifest 没有二进制字段）；已按扩展 wasm 解析出的真实命令判定"
    ))
}

/// 纯语法扩展没有外部依赖，直接算通过。
fn verify_installed(id: &str, data_dir: &Path, worktree: &Path, server: Option<&str>) -> i32 {
    let Some(version) = manifest::latest_installed_version(data_dir, id) else {
        eprintln!(
            "错误: 扩展 {id} 没装在 {}，先跑 `zedext plugin install {id}`",
            data_dir.join("extensions").join(id).display()
        );
        return EXIT_DOWNLOAD;
    };
    let install_dir = manifest::install_dir(data_dir, id, &version);
    let ext = match manifest::ExtensionManifest::load(&install_dir) {
        Ok(ext) => ext,
        Err(err) => {
            eprintln!("错误: 读取扩展 manifest 失败: {err:#}");
            return EXIT_DOWNLOAD;
        }
    };
    if ext.language_servers.is_empty() {
        println!(
            "{}",
            json!({
                "id": id,
                "ok": true,
                "command": null,
                "note": "纯语法扩展，不提供 LSP，没有外部二进制依赖",
            })
        );
        return EXIT_OK;
    }
    let language_server = match choose_server(id, &ext, server) {
        Ok(name) => name,
        Err(message) => {
            eprintln!("错误: {message}");
            return EXIT_USAGE;
        }
    };
    // 缺 wasm 先于缺二进制报：残缺安装先修好，再谈外部二进制。
    let wasm_path = install_dir.join("extension.wasm");
    if !wasm_path.is_file() {
        if ext.abi().is_some() {
            return report_missing_wasm(id, &wasm_path);
        }
        eprintln!("错误: 扩展 {id} 没有 extension.wasm（纯语法扩展，不提供 LSP）");
        return EXIT_USAGE;
    }
    // 静态名只在用默认 server 时才有意义（`--server` 指定的是别的键，别拿它猜二进制名）。
    let static_hint = if server.is_none() {
        static_binary_hint(&ext, &install_dir)
    } else {
        None
    };
    let request = ResolveRequest {
        id,
        version: &version,
        wasm_path: &wasm_path,
        worktree_root: worktree,
        language_server,
        settings: json!({}),
    };
    match WasmtimeHost::default().resolve(&request) {
        Ok(config) => {
            let mut out = json!({ "id": id, "ok": true, "command": config.command });
            if let Some(note) = static_hint
                && let Some(object) = out.as_object_mut()
            {
                object.insert("note".to_string(), json!(note));
            }
            println!("{out}");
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
    let data_dir = resolve_data_dir(data_dir);
    let Some(version) = manifest::latest_installed_version(&data_dir, id) else {
        eprintln!(
            "错误: 扩展 {id} 未安装（找不到 {}），先跑 `zedext plugin install {id}`",
            data_dir.join("extensions").join(id).display()
        );
        return EXIT_DOWNLOAD;
    };
    let install_dir = manifest::install_dir(&data_dir, id, &version);
    let wasm_path = install_dir.join("extension.wasm");
    if !wasm_path.is_file() {
        eprintln!(
            "错误: 扩展未安装（缺少 {}），先跑 `zedext plugin install {}`",
            wasm_path.display(),
            id
        );
        return EXIT_DOWNLOAD;
    }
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
                        id,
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
                        id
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
        id,
        version: &version,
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

fn cmd_preflight(id: &str, as_json: bool, data_dir: Option<&Path>) -> i32 {
    let data_dir = resolve_data_dir(data_dir);
    let Some(version) = manifest::latest_installed_version(&data_dir, id) else {
        eprintln!(
            "错误: 扩展 {id} 未安装（找不到 {}），先跑 `zedext plugin install {id}`",
            data_dir.join("extensions").join(id).display()
        );
        return EXIT_DOWNLOAD;
    };
    let install_dir = manifest::install_dir(&data_dir, id, &version);
    let ext = match manifest::ExtensionManifest::load(&install_dir) {
        Ok(ext) => ext,
        Err(err) => {
            eprintln!("错误: 读取扩展 manifest 失败: {err:#}");
            return EXIT_DOWNLOAD;
        }
    };
    // 声明了 lib 却没有 wasm，是安装残缺而不是「纯语法扩展」：与 check / resolve 同码同文案。
    let wasm_path = install_dir.join("extension.wasm");
    if ext.abi().is_some() && !wasm_path.is_file() {
        return report_missing_wasm(id, &wasm_path);
    }
    let report = preflight_report(&install_dir, &ext);
    if as_json {
        match serde_json::to_string_pretty(&report.to_json()) {
            Ok(out) => println!("{out}"),
            Err(err) => {
                eprintln!("错误: 序列化 preflight 结果失败: {err}");
                return EXIT_USAGE;
            }
        }
    } else {
        print!("{}", report.to_text(id, &version, &install_dir));
    }
    EXIT_OK
}

/// `plugin preflight` 的四类判定；只读文件，不实例化 wasm。
#[derive(Debug, Clone)]
struct Preflight {
    language: PreflightLanguage,
    lsp: PreflightLsp,
    dap: PreflightDap,
    snippets: PreflightSnippets,
}

#[derive(Debug, Clone)]
struct PreflightLanguage {
    ok: bool,
    languages: usize,
    filetypes: usize,
    grammars: Vec<String>,
    problems: Vec<String>,
}

#[derive(Debug, Clone)]
struct PreflightLsp {
    /// 只有 `status == "ok"` 时为 true：`unknown` 表示静态判不了、不是「可用」，
    /// 读 JSON 的脚本应以 `status` 为准，别把这个字段当三态。
    ok: bool,
    /// `ok` / `unknown`（静态判不了，要跑 `check`）/ `unavailable`。
    status: &'static str,
    reason: Option<String>,
    servers: Vec<String>,
    abi: Option<String>,
    /// 组件声明了、但宿主只留 stub 的下载/外部进程接口（本机没装二进制才会走到）。
    needs_download: Vec<String>,
}

#[derive(Debug, Clone)]
struct PreflightDap {
    ok: bool,
    adapters: Vec<String>,
}

#[derive(Debug, Clone)]
struct PreflightSnippets {
    ok: bool,
    files: usize,
}

impl Preflight {
    fn to_json(&self) -> Value {
        json!({
            "language": {
                "ok": self.language.ok,
                "languages": self.language.languages,
                "filetypes": self.language.filetypes,
                "grammars": self.language.grammars,
                "problems": self.language.problems,
            },
            "lsp": {
                "ok": self.lsp.ok,
                "status": self.lsp.status,
                "reason": self.lsp.reason,
                "servers": self.lsp.servers,
                "abi": self.lsp.abi,
                "needs_download": self.lsp.needs_download,
            },
            "dap": { "ok": self.dap.ok, "adapters": self.dap.adapters },
            "snippets": { "ok": self.snippets.ok, "files": self.snippets.files },
        })
    }

    fn to_text(&self, id: &str, version: &str, install_dir: &Path) -> String {
        let mut out = format!("扩展 {id} {version}（{}）\n", install_dir.display());
        out.push_str(&format!(
            "language: {}\n",
            if self.language.ok {
                let mut details = format!(
                    "{} 个语言、{} 个 filetype",
                    self.language.languages, self.language.filetypes
                );
                if !self.language.grammars.is_empty() {
                    details.push_str(&format!("；grammar: {}", self.language.grammars.join(", ")));
                }
                format!("通过（{details}）")
            } else {
                format!("不可用：{}", self.language.problems.join("；"))
            }
        ));
        out.push_str(&format!(
            "lsp: {}\n",
            match (&self.lsp.reason, self.lsp.status) {
                (Some(reason), "unknown") => format!("未知：{reason}"),
                (Some(reason), _) => format!("不可用：{reason}"),
                (None, "ok") => {
                    let servers = if self.lsp.servers.is_empty() {
                        "-".to_string()
                    } else {
                        self.lsp.servers.join(", ")
                    };
                    let abi = self.lsp.abi.as_deref().unwrap_or("-");
                    format!("通过（server: {servers}；ABI {abi}）")
                }
                (None, _) => "不可用".to_string(),
            }
        ));
        out.push_str(&format!(
            "dap: {}\n",
            if self.dap.ok {
                format!("通过（适配器: {}）", self.dap.adapters.join(", "))
            } else {
                "不可用：未声明 debug_adapters".to_string()
            }
        ));
        out.push_str(&format!(
            "snippets: {}\n",
            if self.snippets.ok {
                format!("通过（{} 个文件）", self.snippets.files)
            } else {
                "不可用：未声明或文件缺失".to_string()
            }
        ));
        out
    }
}

fn preflight_report(install_dir: &Path, ext: &manifest::ExtensionManifest) -> Preflight {
    let entries = ext.language_configs(install_dir);
    let mut problems = Vec::new();
    let mut filetypes = 0usize;
    let mut grammars: Vec<String> = Vec::new();
    for entry in &entries {
        match &entry.config {
            Ok(config) => {
                filetypes += config.path_suffixes.len();
                if let Some(grammar) = &config.grammar
                    && !grammars.contains(grammar)
                {
                    grammars.push(grammar.clone());
                }
            }
            Err(err) => problems.push(err.clone()),
        }
    }
    if entries.is_empty() {
        problems.push("extension.toml 没声明 languages".to_string());
    }
    let language = PreflightLanguage {
        ok: !entries.is_empty() && problems.is_empty(),
        languages: entries.len(),
        filetypes,
        grammars,
        problems,
    };
    let lsp = preflight_lsp(install_dir, ext);
    let dap = PreflightDap {
        ok: !ext.debug_adapters.is_empty(),
        adapters: ext.debug_adapters.keys().cloned().collect(),
    };
    let paths = ext.snippet_paths();
    let files = paths
        .iter()
        .filter(|path| install_dir.join(path).is_file())
        .count();
    let snippets = PreflightSnippets {
        ok: !paths.is_empty() && files == paths.len(),
        files,
    };
    Preflight {
        language,
        lsp,
        dap,
        snippets,
    }
}

fn lsp_fail(reason: String, servers: Vec<String>, abi: Option<String>) -> PreflightLsp {
    lsp_verdict("unavailable", reason, servers, abi)
}

/// `unknown`：静态判不了（命令由 wasm 决定），要跑 `zedext plugin check <id>`。
fn lsp_unknown(reason: String, servers: Vec<String>, abi: Option<String>) -> PreflightLsp {
    lsp_verdict("unknown", reason, servers, abi)
}

fn lsp_verdict(
    status: &'static str,
    reason: String,
    servers: Vec<String>,
    abi: Option<String>,
) -> PreflightLsp {
    PreflightLsp {
        ok: status == "ok",
        status,
        reason: Some(reason),
        servers,
        abi,
        needs_download: Vec::new(),
    }
}

/// LSP 判定：ABI 在 0.6/0.7、组件不依赖宿主没实现的导入、声明了默认 server。
/// 导入检查用 wasmtime 编译组件后读导入表（只编译、不实例化）。
fn preflight_lsp(install_dir: &Path, ext: &manifest::ExtensionManifest) -> PreflightLsp {
    let servers: Vec<String> = ext.server_names().into_iter().map(str::to_owned).collect();
    let wasm_path = install_dir.join("extension.wasm");
    if !wasm_path.is_file() {
        return lsp_fail(
            "没有 extension.wasm（纯语法扩展，不提供 LSP）".to_string(),
            servers,
            None,
        );
    }
    let bytes = match std::fs::read(&wasm_path) {
        Ok(bytes) => bytes,
        Err(err) => {
            return lsp_fail(format!("读取 extension.wasm 失败: {err}"), servers, None);
        }
    };
    let abi = match zedext_host::abi::read_abi_version(&bytes) {
        Ok(version) if version.is_supported_world() => version.to_string(),
        Ok(version) => {
            return lsp_fail(
                format!("ABI {version} 不在宿主支持的 0.6.0–0.7.0"),
                servers,
                Some(version.to_string()),
            );
        }
        Err(err) => {
            return lsp_fail(format!("读取 ABI 失败: {err}"), servers, None);
        }
    };
    let imports = match zedext_host::component_import_names(&wasm_path) {
        Ok(imports) => imports,
        Err(err) => {
            return lsp_fail(format!("读取组件导入失败: {err}"), servers, Some(abi));
        }
    };
    let report = zedext_host::import_report(&imports);
    if !report.unsupported.is_empty() {
        return lsp_fail(
            format!("导入了宿主没链接的包: {}", report.unsupported.join(", ")),
            servers,
            Some(abi),
        );
    }
    if ext.default_server().is_none() {
        let reason = if servers.is_empty() {
            "extension.toml 没有 language_servers".to_string()
        } else {
            "所有 language server 都要求用户 opt-in（opt_in_languages）".to_string()
        };
        let mut failed = lsp_fail(reason, servers, Some(abi));
        failed.needs_download = report.needs_download;
        return failed;
    }
    // 二进制可用性用和 `resolve` / `check` 同一个解析（PATH + 扩展安装目录），
    // 免得这里说「通过」、那边说「缺」。
    let download_hint = if report.needs_download.is_empty() {
        String::new()
    } else {
        format!(
            "（扩展本可由自己下载：{}，本版宿主不实现）",
            report.needs_download.join(", ")
        )
    };
    match ext.default_binary() {
        Some(binary) => match zedext_host::ensure_lsp_available(binary, install_dir) {
            Ok(_) => PreflightLsp {
                ok: true,
                status: "ok",
                reason: None,
                servers,
                abi: Some(abi),
                needs_download: report.needs_download,
            },
            Err(_) => {
                let mut failed = lsp_fail(
                    format!(
                        "本机找不到 {binary}{download_hint}：装进 PATH，或用 --lsp 直接指定 LSP 命令"
                    ),
                    servers,
                    Some(abi),
                );
                failed.needs_download = report.needs_download;
                failed
            }
        },
        None if report.needs_download.is_empty() => PreflightLsp {
            ok: true,
            status: "ok",
            reason: None,
            servers,
            abi: Some(abi),
            needs_download: report.needs_download,
        },
        // server 键不是二进制名（如 neocmake 的 `cmake`）：命令只有 wasm 知道，
        // 而拿到它要靠扩展自下载——静态就说不可用，别让用户以为能用。
        None => {
            let mut failed = lsp_unknown(
                format!(
                    "命令由 wasm 决定且要靠扩展自己下载二进制（{}，本版宿主不实现），静态确认不了本机有没有；跑 `zedext plugin check` 看结果，或用 --lsp 直接指定",
                    report.needs_download.join(", ")
                ),
                servers,
                Some(abi),
            );
            failed.needs_download = report.needs_download;
            failed
        }
    }
}

fn cmd_catalog(as_json: bool, refresh: bool, data_dir: Option<&Path>) -> i32 {
    let data_dir = resolve_data_dir(data_dir);
    let cache_path = data_dir.join(catalog::CACHE_FILE);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0);
    let mut entries: Option<Vec<catalog::CatalogEntry>> = None;
    if !refresh
        && let Some(cache) = catalog::read_cache(&cache_path)
        && catalog::is_fresh(cache.fetched_at, now)
    {
        entries = Some(cache.data);
    }
    if entries.is_none() {
        match catalog::fetch(Duration::from_secs(120)) {
            Ok(fetched) => {
                if let Err(err) = catalog::write_cache(&cache_path, &fetched) {
                    eprintln!("提示: 市场目录缓存写入失败（不影响本次输出）: {err:#}");
                }
                entries = Some(fetched);
            }
            Err(err) => match catalog::read_cache(&cache_path) {
                Some(cache) => {
                    eprintln!(
                        "提示: 拉取市场目录失败（{err:#}），改用 {} 的旧缓存（{} 小时前）",
                        cache_path.display(),
                        catalog::age_hours(cache.fetched_at, now)
                    );
                    entries = Some(cache.data);
                }
                None => {
                    eprintln!("错误: 拉取市场目录失败（无缓存可退）: {err:#}");
                    return EXIT_DOWNLOAD;
                }
            },
        }
    }
    let entries = entries.expect("上面两个分支都会赋值");
    let installed = installed_extension_ids(&data_dir);
    let items: Vec<CatalogItem> = entries
        .iter()
        .map(|entry| CatalogItem::new(entry, &installed))
        .collect();
    if as_json {
        let value = json!({
            "extensions": items.iter().map(CatalogItem::to_json).collect::<Vec<_>>(),
        });
        match serde_json::to_string_pretty(&value) {
            Ok(out) => println!("{out}"),
            Err(err) => {
                eprintln!("错误: 序列化市场目录失败: {err}");
                return EXIT_USAGE;
            }
        }
    } else {
        print!("{}", render_catalog_text(&items));
    }
    EXIT_OK
}

/// 市场目录里的一行（`catalog --json` 的 `extensions[]`）。
#[derive(Debug, Clone)]
struct CatalogItem {
    id: String,
    name: String,
    version: String,
    abi: Option<String>,
    categories: Vec<&'static str>,
    installed: bool,
    status: String,
    reason: Option<String>,
}

impl CatalogItem {
    fn new(entry: &catalog::CatalogEntry, installed: &[String]) -> Self {
        // 市场目录里的扩展可能还没装，读不到 manifest，所以状态只按目录自己带的
        // `wasm_api_version` 判定：`no-wasm`（纯语法）/ `incompatible`（ABI 越界）/ `parsable`。
        let status = match entry.wasm_api_version.as_deref() {
            None => "no-wasm".to_string(),
            Some(abi) if !abi_supported(abi) => "incompatible".to_string(),
            Some(_) => "parsable".to_string(),
        };
        Self {
            id: entry.id.clone(),
            name: entry.name.clone(),
            version: entry.version.clone(),
            abi: entry.wasm_api_version.clone(),
            categories: catalog_categories(&entry.provides),
            installed: installed.iter().any(|id| id == &entry.id),
            status,
            reason: catalog_reason(entry),
        }
    }

    fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "version": self.version,
            "abi": self.abi,
            "categories": self.categories,
            "installed": self.installed,
            "status": self.status,
            "reason": self.reason,
        })
    }
}

/// `provides` → 三类；一个扩展可以同时属于多类。
fn catalog_categories(provides: &[String]) -> Vec<&'static str> {
    let has = |name: &str| provides.iter().any(|item| item == name);
    let mut categories = Vec::new();
    if has("languages") || has("language-servers") {
        categories.push("language");
    }
    if has("debug-adapters") {
        categories.push("dap");
    }
    if has("snippets") {
        categories.push("snippets");
    }
    categories
}

/// 能静态判定的不可用原因：ABI 越界。`null` 表示没发现问题。
fn catalog_reason(entry: &catalog::CatalogEntry) -> Option<String> {
    let abi = entry.wasm_api_version.as_deref()?;
    if abi_supported(abi) {
        return None;
    }
    Some(format!("ABI {abi} 不在宿主支持的 0.6.0–0.7.0"))
}

fn render_catalog_text(items: &[CatalogItem]) -> String {
    let mut out = String::new();
    for (key, title) in [
        ("language", "language"),
        ("dap", "dap"),
        ("snippets", "snippets"),
    ] {
        let group: Vec<&CatalogItem> = items
            .iter()
            .filter(|item| item.categories.contains(&key))
            .collect();
        out.push_str(&format!("{title} ({})\n", group.len()));
        if group.is_empty() {
            out.push_str("(none)\n");
        } else {
            for item in group {
                // `[已装]` 是 6 列宽（中文占两格），format 的宽度按字符数算，手动补满 8。
                let installed = if item.installed {
                    "[已装]  "
                } else {
                    "        "
                };
                out.push_str(&format!(
                    "{:<24} {:<28} {:<10} {}{}\n",
                    item.id, item.name, item.version, installed, item.status
                ));
            }
        }
        out.push('\n');
    }
    out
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
        let data_dir =
            std::env::temp_dir().join(format!("zedext-plugin-list-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "sql",
            "0.0.1",
            "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
        );
        let text = render_plugin_list_text(&list_entries(&data_dir));
        assert!(
            text.starts_with("id             name             status"),
            "{text}"
        );
        for column in ["installed", "needs LSP", "本机", "✗"] {
            assert!(text.contains(column), "{text}");
        }
        let row = text.lines().nth(1).unwrap();
        for want in ["sql", "SQL", "language-only", "0.0.1"] {
            assert!(row.contains(want), "{row}");
        }
        // 一条都没装时只输出表头。
        let empty =
            std::env::temp_dir().join(format!("zedext-plugin-list-empty-{}", std::process::id()));
        std::fs::remove_dir_all(&empty).ok();
        assert_eq!(
            render_plugin_list_text(&list_entries(&empty))
                .lines()
                .count(),
            1
        );
        std::fs::remove_dir_all(&data_dir).ok();
    }

    #[test]
    fn plugin_list_json_reports_manifest_fields() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-plugin-json-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "csharp",
            "1.3.0",
            "id = \"csharp\"\nname = \"C#\"\nversion = \"1.3.0\"\nlanguages = [\"languages/csharp\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.csharp-ls]\nlanguages = [\"CSharp\"]\n",
        );
        let entries = list_entries(&data_dir);
        let entry = entries
            .iter()
            .find(|entry| entry.id == "csharp")
            .expect("已装扩展要出现在列表里");
        let value = list_entry_json(entry);
        // 字段集一个不少（Lua 侧按这些键读）。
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
            assert!(value.get(key).is_some(), "缺 {key}: {value}");
        }
        assert_eq!(value["status"], "parsable");
        assert_eq!(value["capabilities"], json!(["lsp"]));
        assert_eq!(value["abi"], "0.7.0");
        assert_eq!(value["installed"], "1.3.0");
        assert_eq!(value["filetypes"]["csharp"], "csharp");
        assert_eq!(value["lsp"]["binary"], "csharp-ls");
        assert_eq!(value["lsp"]["required"], true);
        assert!(value["lsp"].as_object().unwrap().contains_key("path"));
        std::fs::remove_dir_all(&data_dir).ok();
    }

    /// 扩展目录里放一个 0755 脚本当 LSP 二进制（`demo-*` 保证 PATH 里不会有同名的）。
    fn write_extension_binary(install_dir: &Path, name: &str) -> PathBuf {
        let path = install_dir.join(name);
        std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        path
    }

    /// `本机` 列要和 `check` 走同一份解析：扩展自己目录里的二进制也算「有」。
    #[test]
    fn plugin_list_resolves_binary_inside_extension_dir() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-list-extdir-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "demo",
            "0.1.0",
            "id = \"demo\"\nname = \"Demo\"\nversion = \"0.1.0\"\nlanguages = [\"languages/demo\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.demo-ls]\nlanguages = [\"Demo\"]\n",
        );
        let install_dir = data_dir.join("extensions/demo/0.1.0");
        let binary = write_extension_binary(&install_dir, "demo-ls");
        let binary = binary.to_string_lossy().into_owned();

        let entries = list_entries(&data_dir);
        let entry = entries.iter().find(|entry| entry.id == "demo").unwrap();
        assert_eq!(entry.lsp_path.as_deref(), Some(binary.as_str()));
        let text = render_plugin_list_text(&entries);
        assert!(text.contains(&binary), "{text}");
        // `--json` 的 `lsp.path` 跟着说同一个路径，键集不变。
        let value = list_entry_json(entry);
        assert_eq!(value["lsp"]["path"], binary.as_str());
        assert_eq!(value["lsp"]["binary"], "demo-ls");
        assert_eq!(value["lsp"]["required"], true);
        std::fs::remove_dir_all(&data_dir).ok();
    }

    /// 三态：解析到给路径，有名字没解析到给 `✗`，命令由 wasm 决定给 `?`，不提供 LSP 给 `-`。
    #[test]
    fn plugin_list_local_column_keeps_unknown_apart_from_missing() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-list-tri-state-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "demo",
            "0.1.0",
            "id = \"demo\"\nname = \"Demo\"\nversion = \"0.1.0\"\nlanguages = [\"languages/demo\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.demo-missing-ls]\nlanguages = [\"Demo\"]\n",
        );
        // server 键就是语言名：二进制名只有 wasm 知道。
        write_demo_extension(
            &data_dir,
            "neocmake",
            "0.2.0",
            "id = \"neocmake\"\nname = \"CMake\"\nversion = \"0.2.0\"\nlanguages = [\"languages/neocmake\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.cmake]\nlanguages = [\"CMake\"]\n",
        );
        // 纯语法：根本没有 language_servers。
        write_demo_extension(
            &data_dir,
            "sql",
            "0.0.1",
            "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
        );

        let text = render_plugin_list_text(&list_entries(&data_dir));
        let last_column = |id: &str| {
            let row = text
                .lines()
                .find(|line| line.starts_with(&format!("{id:<14}")))
                .unwrap_or_else(|| panic!("没有 {id} 那行：{text}"));
            row.split_whitespace().last().unwrap().to_string()
        };
        assert_eq!(last_column("demo"), "✗");
        assert_eq!(last_column("neocmake"), "?");
        assert_eq!(last_column("sql"), "-");
        assert!(
            text.contains("`?` = 命令由扩展 wasm 决定"),
            "缺 `?` 的图例：{text}"
        );
        std::fs::remove_dir_all(&data_dir).ok();
    }

    /// `plugin install` 的 LSP 提示也走同一份解析：扩展目录里有时报绝对路径，不再是「不在 PATH」。
    #[test]
    fn install_status_text_reports_extension_dir_hit() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-install-status-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "demo",
            "0.1.0",
            "id = \"demo\"\nname = \"Demo\"\nversion = \"0.1.0\"\nlanguages = [\"languages/demo\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.demo-ls]\nlanguages = [\"Demo\"]\n",
        );
        let install_dir = data_dir.join("extensions/demo/0.1.0");
        let binary = write_extension_binary(&install_dir, "demo-ls");
        assert_eq!(
            lsp_status_text("demo-ls", &install_dir, "demo", &data_dir),
            format!("LSP demo-ls: {}\n", binary.display())
        );

        let missing = lsp_status_text("demo-missing-ls", &install_dir, "demo", &data_dir);
        assert!(
            missing.starts_with("LSP demo-missing-ls: ✗ 本机没有\n"),
            "{missing}"
        );
        assert!(!missing.contains("不在 PATH"), "{missing}");
        assert!(
            missing.contains(&install_dir.display().to_string()),
            "{missing}"
        );
        std::fs::remove_dir_all(&data_dir).ok();
    }

    fn write_demo_extension(data_dir: &Path, id: &str, version: &str, manifest: &str) {
        let dir = data_dir.join("extensions").join(id).join(version);
        std::fs::create_dir_all(dir.join("languages").join(id)).unwrap();
        std::fs::write(dir.join("extension.toml"), manifest).unwrap();
        std::fs::write(
            dir.join("languages").join(id).join("config.toml"),
            format!("name = \"{id}\"\ngrammar = \"demo\"\npath_suffixes = [\"{id}\"]\n"),
        )
        .unwrap();
    }

    #[test]
    fn list_entries_cover_all_static_statuses() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-list-status-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        // 纯语法：没有 language_servers。
        write_demo_extension(
            &data_dir,
            "sql",
            "0.0.1",
            "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
        );
        // 有默认 server：parsable。
        write_demo_extension(
            &data_dir,
            "neocmake",
            "0.2.0",
            "id = \"neocmake\"\nname = \"CMake\"\nversion = \"0.2.0\"\nlanguages = [\"languages/neocmake\"]\n[lib]\nversion = \"0.7.0\"\n[language_servers.cmake]\nlanguages = [\"CMake\"]\n",
        );
        // 目录在但 extension.toml 读不出：broken。
        std::fs::create_dir_all(data_dir.join("extensions/gone/0.1.0")).unwrap();
        // ABI 越界：broken。
        write_demo_extension(
            &data_dir,
            "old",
            "0.1.0",
            "id = \"old\"\nversion = \"0.1.0\"\n[lib]\nversion = \"0.4.0\"\n[language_servers.old-ls]\nlanguages = [\"Old\"]\n",
        );
        let entries = list_entries(&data_dir);
        let status = |id: &str| {
            entries
                .iter()
                .find(|entry| entry.id == id)
                .unwrap_or_else(|| panic!("缺 {id}"))
                .status
                .clone()
        };
        assert_eq!(status("sql"), "language-only");
        assert_eq!(status("neocmake"), "parsable");
        assert_eq!(status("gone"), "broken");
        assert_eq!(status("old"), "broken");
        // 键同名语言时取不到二进制名，但仍标 required，免得读成「不需要 LSP」。
        let neocmake = entries.iter().find(|entry| entry.id == "neocmake").unwrap();
        let value = list_entry_json(neocmake);
        assert_eq!(value["needs_lsp_binary"], Value::Null);
        assert_eq!(value["lsp"]["required"], true);
        std::fs::remove_dir_all(&data_dir).ok();
    }

    /// 造一个只带 `zed:api-version` 自定义段的最小 wasm（与 host::abi 的测试同形）。
    fn wasm_with_abi(major: u16, minor: u16, patch: u16) -> Vec<u8> {
        let mut payload = Vec::new();
        payload.extend_from_slice(&major.to_be_bytes());
        payload.extend_from_slice(&minor.to_be_bytes());
        payload.extend_from_slice(&patch.to_be_bytes());
        let mut section = vec![b"zed:api-version".len() as u8];
        section.extend_from_slice(b"zed:api-version");
        section.extend_from_slice(&payload);
        let mut out = b"\0asm\x01\0\0\0".to_vec();
        out.push(0);
        out.push(section.len() as u8);
        out.extend_from_slice(&section);
        out
    }

    /// 「已装但缺 extension.wasm」是同一个残缺安装：三个子命令必须同码同文案。
    #[test]
    fn missing_wasm_install_uses_one_exit_code_everywhere() {
        let base = std::env::temp_dir().join(format!("zedext-missing-wasm-{}", std::process::id()));
        std::fs::remove_dir_all(&base).ok();
        let worktree = std::env::temp_dir();
        // 版本取安装目录名（toml 1.1.0）。
        write_demo_extension(
            &base,
            "toml",
            "1.1.0",
            "id = \"toml\"\nversion = \"1.1.0\"\n[lib]\nversion = \"0.7.0\"\n[language_servers.taplo]\nlanguages = [\"TOML\"]\n",
        );
        // 清单外：同一形状的另一份。
        write_demo_extension(
            &base,
            "demo",
            "0.1.0",
            "id = \"demo\"\nversion = \"0.1.0\"\n[lib]\nversion = \"0.7.0\"\n[language_servers.demo-ls]\nlanguages = [\"Demo\"]\n",
        );
        for id in ["toml", "demo"] {
            assert_eq!(
                cmd_verify(id, Some(&worktree), Some(&base), None),
                EXIT_DOWNLOAD,
                "{id}: check 缺 wasm 应与 resolve 同码"
            );
            assert_eq!(
                cmd_resolve(id, &worktree, Some(&base), None, None, false),
                EXIT_DOWNLOAD,
                "{id}: resolve 缺 wasm"
            );
            assert_eq!(
                cmd_preflight(id, false, Some(&base)),
                EXIT_DOWNLOAD,
                "{id}: preflight 缺 wasm 应与 resolve 同码"
            );
        }
        // 不带 `[lib] version` 的才是真纯语法扩展，不算残缺安装。
        write_demo_extension(
            &base,
            "syntax",
            "0.0.1",
            "id = \"syntax\"\nversion = \"0.0.1\"\nlanguages = [\"languages/syntax\"]\n[lib]\n",
        );
        assert_eq!(
            cmd_verify("syntax", Some(&worktree), Some(&base), None),
            EXIT_OK
        );
        assert_eq!(cmd_preflight("syntax", false, Some(&base)), EXIT_OK);
        std::fs::remove_dir_all(&base).ok();
    }

    /// `--server` 选择：缺省取字典序第一个非 opt-in 的 server，显式指定的必须是 manifest 里的。
    #[test]
    fn choose_server_honours_the_flag_and_lists_available_names() {
        let base =
            std::env::temp_dir().join(format!("zedext-choose-server-{}", std::process::id()));
        std::fs::remove_dir_all(&base).ok();
        // 与 scss 扩展同形：`scss-lsp` 在前、`some-sass-lsp` 在后。
        write_demo_extension(
            &base,
            "scss",
            "0.2.1",
            "id = \"scss\"\nversion = \"0.2.1\"\n[lib]\nversion = \"0.7.0\"\n\
             [language_servers.scss-lsp]\nlanguages = [\"SCSS\"]\n\
             [language_servers.some-sass-lsp]\nlanguages = [\"SCSS\"]\n",
        );
        let install_dir = manifest::install_dir(&base, "scss", "0.2.1");
        let ext = manifest::ExtensionManifest::load(&install_dir).expect("manifest 可读");

        assert_eq!(
            choose_server("scss", &ext, None),
            Ok("scss-lsp"),
            "缺省仍取第一个声明的 server"
        );
        assert_eq!(
            choose_server("scss", &ext, Some("some-sass-lsp")),
            Ok("some-sass-lsp"),
            "显式 id 原样透传给 wasm"
        );
        let unknown = choose_server("scss", &ext, Some("nope")).expect_err("未知 id 必须报错");
        assert!(
            unknown.contains("scss-lsp") && unknown.contains("some-sass-lsp"),
            "错误要列出可用的 server 名: {unknown}"
        );
        std::fs::remove_dir_all(&base).ok();
    }

    /// 全部 server 都要 opt-in 时没有默认值，错误信息要指路到 `--server`。
    #[test]
    fn choose_server_without_a_default_points_at_the_flag() {
        let base = std::env::temp_dir().join(format!("zedext-choose-optin-{}", std::process::id()));
        std::fs::remove_dir_all(&base).ok();
        write_demo_extension(
            &base,
            "scss",
            "0.2.1",
            "id = \"scss\"\nversion = \"0.2.1\"\n[lib]\nversion = \"0.7.0\"\n\
             [language_servers.scss-lsp]\nlanguages = [\"SCSS\"]\n\
             opt_in_languages = [\"SCSS\"]\n",
        );
        let install_dir = manifest::install_dir(&base, "scss", "0.2.1");
        let ext = manifest::ExtensionManifest::load(&install_dir).expect("manifest 可读");
        let err = choose_server("scss", &ext, None).expect_err("没有默认 server");
        assert!(
            err.contains("opt_in_languages") && err.contains("--server"),
            "错误要说明 opt-in 并指路 --server: {err}"
        );
        std::fs::remove_dir_all(&base).ok();
    }

    /// 静态预检只出提示、不参与判定：猜出来的二进制名本机没有时给一句 note，有就不出声。
    #[test]
    fn static_binary_hint_only_speaks_when_the_guess_is_missing() {
        let base = std::env::temp_dir().join(format!("zedext-static-hint-{}", std::process::id()));
        std::fs::remove_dir_all(&base).ok();
        // 键与语言不同名，`default_binary()` 才会把它当二进制名（scss-lsp 就是这种）。
        write_demo_extension(
            &base,
            "demo",
            "0.1.0",
            "id = \"demo\"\nversion = \"0.1.0\"\n[lib]\nversion = \"0.7.0\"\n\
             [language_servers.zedext-demo-guess-ls]\nlanguages = [\"Demo\"]\n",
        );
        let install_dir = manifest::install_dir(&base, "demo", "0.1.0");
        let ext = manifest::ExtensionManifest::load(&install_dir).expect("manifest 可读");
        let hint = static_binary_hint(&ext, &install_dir).expect("猜的名字本机没有时应有提示");
        assert!(
            hint.contains("zedext-demo-guess-ls") && hint.contains("wasm"),
            "提示要说清猜的是谁、结果按 wasm 判定: {hint}"
        );
        write_extension_binary(&install_dir, "zedext-demo-guess-ls");
        assert!(
            static_binary_hint(&ext, &install_dir).is_none(),
            "扩展目录里有这个二进制就不该再提示"
        );
        std::fs::remove_dir_all(&base).ok();
    }

    #[test]
    fn preflight_pure_syntax_extension() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-preflight-syntax-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "sql",
            "0.0.1",
            "id = \"sql\"\nname = \"SQL\"\nversion = \"0.0.1\"\nlanguages = [\"languages/sql\"]\n",
        );
        let install_dir = data_dir.join("extensions/sql/0.0.1");
        let ext = manifest::ExtensionManifest::load(&install_dir).unwrap();
        let report = preflight_report(&install_dir, &ext);
        assert!(report.language.ok, "语言配置可读即通过");
        assert_eq!(report.language.languages, 1);
        assert_eq!(report.language.filetypes, 1);
        assert_eq!(report.language.grammars, vec!["demo".to_string()]);
        assert!(!report.lsp.ok);
        assert!(
            report
                .lsp
                .reason
                .as_deref()
                .unwrap()
                .contains("没有 extension.wasm"),
            "{:?}",
            report.lsp.reason
        );
        assert!(!report.dap.ok);
        assert!(!report.snippets.ok);
        let value = report.to_json();
        assert!(value["language"]["ok"].as_bool().unwrap());
        assert!(value["lsp"]["reason"].is_string());
        assert!(value["dap"]["adapters"].as_array().unwrap().is_empty());
        std::fs::remove_dir_all(&data_dir).ok();
    }

    #[test]
    fn preflight_rejects_unsupported_abi() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-preflight-abi-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "old",
            "0.1.0",
            "id = \"old\"\nversion = \"0.1.0\"\nlanguages = [\"languages/old\"]\n[lib]\nversion = \"0.4.0\"\n[language_servers.old-ls]\nlanguages = [\"Old\"]\n",
        );
        let install_dir = data_dir.join("extensions/old/0.1.0");
        std::fs::write(install_dir.join("extension.wasm"), wasm_with_abi(0, 4, 0)).unwrap();
        let ext = manifest::ExtensionManifest::load(&install_dir).unwrap();
        let report = preflight_report(&install_dir, &ext);
        assert!(!report.lsp.ok);
        assert!(
            report.lsp.reason.as_deref().unwrap().contains("0.4.0 不在"),
            "{:?}",
            report.lsp.reason
        );
        std::fs::remove_dir_all(&data_dir).ok();
    }

    #[test]
    fn catalog_items_map_categories_status_and_reason() {
        let entry = |id: &str, provides: &[&str], abi: Option<&str>| catalog::CatalogEntry {
            id: id.to_string(),
            name: id.to_uppercase(),
            version: "0.1.0".to_string(),
            wasm_api_version: abi.map(str::to_owned),
            provides: provides.iter().map(|item| item.to_string()).collect(),
            download_count: Some(1),
            published_at: None,
        };
        let entries = [
            entry("toml", &["languages", "language-servers"], Some("0.7.0")),
            entry("sql", &["languages", "snippets"], None),
            entry("xdebug", &["debug-adapters"], Some("0.7.0")),
            entry("old", &["languages"], Some("0.4.0")),
        ];
        let installed = vec!["toml".to_string()];
        let items: Vec<CatalogItem> = entries
            .iter()
            .map(|entry| CatalogItem::new(entry, &installed))
            .collect();
        assert_eq!(items[0].categories, vec!["language"]);
        assert_eq!(items[0].status, "parsable");
        assert!(items[0].installed);
        assert_eq!(items[1].categories, vec!["language", "snippets"]);
        assert_eq!(items[1].status, "no-wasm");
        assert!(items[1].reason.is_none(), "纯语法扩展没有 ABI 不算不可用");
        assert_eq!(items[2].categories, vec!["dap"]);
        assert_eq!(items[2].status, "parsable");
        assert_eq!(items[3].status, "incompatible");
        assert!(
            items[3].reason.as_deref().unwrap().contains("0.4.0 不在"),
            "{:?}",
            items[3].reason
        );
        let text = render_catalog_text(&items);
        assert!(text.contains("language (3)"), "{text}");
        assert!(text.contains("dap (1)"), "{text}");
        assert!(text.contains("snippets (1)"), "{text}");
        assert!(text.contains("[已装]"), "{text}");
        let empty = render_catalog_text(&[]);
        assert_eq!(empty.matches("(none)").count(), 3, "{empty}");
    }

    #[test]
    fn nvim_filetype_prefers_language_name_then_shortest() {
        assert_eq!(
            nvim_filetype(
                "TOML",
                &["Cargo.lock".into(), "toml".into(), "Pipfile".into()]
            ),
            Some("toml".to_string())
        );
        assert_eq!(
            nvim_filetype("CSharp", &["cs".into()]),
            Some("cs".to_string())
        );
        assert_eq!(
            nvim_filetype(
                "MSBuild File",
                &["proj".into(), "props".into(), "targets".into()]
            ),
            Some("proj".to_string())
        );
        assert_eq!(nvim_filetype("Empty", &[]), None);
    }

    #[test]
    fn extension_id_must_be_a_single_path_component() {
        assert!(validate_path_component("sql", "扩展 id").is_ok());
        for bad in ["", ".", "..", "../evil", "a/b", "a\\b"] {
            assert!(
                validate_path_component(bad, "扩展 id").is_err(),
                "{bad:?} 应被拒绝"
            );
        }
    }

    #[test]
    fn parses_plugin_catalog_and_preflight() {
        let cli =
            Cli::try_parse_from(["zedext", "plugin", "catalog", "--json", "--refresh"]).unwrap();
        let Command::Plugin {
            command: PluginCommand::Catalog { json, refresh, .. },
        } = cli.command
        else {
            panic!("应解析成 plugin catalog");
        };
        assert!(json);
        assert!(refresh);

        let cli = Cli::try_parse_from(["zedext", "plugin", "preflight", "sql", "--json"]).unwrap();
        let Command::Plugin {
            command: PluginCommand::Preflight { id, json, .. },
        } = cli.command
        else {
            panic!("应解析成 plugin preflight");
        };
        assert_eq!(id, "sql");
        assert!(json);

        let cli = Cli::try_parse_from(["zedext", "plugin", "install", "sql", "--sha256", "abc123"])
            .unwrap();
        let Command::Plugin {
            command: PluginCommand::Install { sha256, .. },
        } = cli.command
        else {
            panic!("应解析成 plugin install");
        };
        assert_eq!(sha256.as_deref(), Some("abc123"));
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
    fn static_status_covers_three_values() {
        let data_dir =
            std::env::temp_dir().join(format!("zedext-static-status-{}", std::process::id()));
        std::fs::remove_dir_all(&data_dir).ok();
        write_demo_extension(
            &data_dir,
            "syntax",
            "0.1.0",
            "id = \"syntax\"\nversion = \"0.1.0\"\nlanguages = [\"languages/syntax\"]\n",
        );
        write_demo_extension(
            &data_dir,
            "lsp",
            "0.1.0",
            "id = \"lsp\"\nversion = \"0.1.0\"\n[lib]\nversion = \"0.7.0\"\n[language_servers.lsp-ls]\nlanguages = [\"Lsp\"]\n",
        );
        write_demo_extension(
            &data_dir,
            "old",
            "0.1.0",
            "id = \"old\"\nversion = \"0.1.0\"\n[lib]\nversion = \"0.4.0\"\n[language_servers.old-ls]\nlanguages = [\"Old\"]\n",
        );
        // 所有 server 都要 opt-in：拿不到默认 server，只能算 broken。
        write_demo_extension(
            &data_dir,
            "optin",
            "0.1.0",
            "id = \"optin\"\nversion = \"0.1.0\"\n[language_servers.optin-ls]\nlanguages = [\"OptIn\"]\nopt_in_languages = [\"OptIn\"]\n",
        );
        let status = |id: &str| {
            let dir = data_dir.join("extensions").join(id).join("0.1.0");
            let parsed = manifest::ExtensionManifest::load(&dir).ok();
            static_status(parsed.as_ref())
        };
        assert_eq!(status("syntax"), "language-only");
        assert_eq!(status("lsp"), "parsable");
        assert_eq!(status("old"), "broken");
        assert_eq!(status("optin"), "broken");
        assert_eq!(static_status(None), "broken");
        std::fs::remove_dir_all(&data_dir).ok();
    }
}
