//! WASM 宿主：把 Zed 语言类扩展（ABI 0.6.0–0.7.0）的 `language-server-command`
//! 翻译成 Neovim 的 LSP 配置。
//!
//! 只复用 Zed 的 WIT（Apache-2.0），宿主本身用 wasmtime 自研实现。

pub mod abi;
pub mod bindings;
pub mod state;

use std::fmt;
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use wasmtime::component::{HasSelf, Linker};
use wasmtime::{Config, Engine, Store};
use wasmtime_wasi::WasiCtxBuilder;
use wasmtime_wasi::p2::add_to_linker_sync;

use crate::bindings::Extension;
use crate::state::{HostState, which_in};

/// 一次解析所需的上下文。`host` 不依赖 `registry`，扩展元数据由 CLI 提供。
#[derive(Debug, Clone)]
pub struct ResolveRequest<'a> {
    pub id: &'a str,
    /// 已装扩展的版本（写进结果，便于排查）。
    pub version: &'a str,
    /// 已解包的 `extension.wasm` 路径。
    pub wasm_path: &'a Path,
    /// Neovim 传进来的项目根（`language-server-command` 需要）。
    pub worktree_root: &'a Path,
    /// 扩展 `extension.toml` 里声明的 language server 名（不是扩展 id）。
    pub language_server: &'a str,
    /// 用户 LSP settings（`{"<server>": ...}`），扩展用 `get-settings` 查询它。
    pub settings: Value,
}

/// 宿主给 Lua 侧的结构化结果，字段即 JSON schema。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ResolvedConfig {
    pub id: String,
    /// 可直接执行的文件（绝对路径或 PATH 里的名字）。
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    /// 有序的 `[key, value]` 列表；同名变量后者覆盖前者。
    #[serde(default)]
    pub env: Vec<(String, String)>,
    #[serde(default)]
    pub init_options: Option<Value>,
    #[serde(default)]
    pub workspace_configuration: Option<Value>,
    /// 扩展声明的 ABI 版本。
    pub abi: String,
    pub extension: ExtensionRef,
}

/// 结果里带上扩展标识，Lua 侧打日志时不用再拼。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExtensionRef {
    pub id: String,
    pub version: String,
}

/// 一次 DAP 解析所需的上下文。与 [`ResolveRequest`] 同源，只换掉语言服务器。
#[derive(Debug, Clone)]
pub struct DapRequest<'a> {
    pub id: &'a str,
    /// 已装扩展的版本（写进结果，便于排查）。
    pub version: &'a str,
    /// 已解包的 `extension.wasm` 路径。
    pub wasm_path: &'a Path,
    /// 扩展 `extension.toml` 里 `[debug_adapters.<name>]` 的名字（不是扩展 id）。
    pub adapter: &'a str,
    /// `debug-task-definition.config`：按调试适配器 schema 填的 JSON 字符串。
    pub config: String,
    /// 用户已经装好的适配器路径（Zed 的 `user-installed-path`）；`None` 时扩展会
    /// 退回「自己下载」的道路，宿主就只会拿到 `github.*` / `download-file` 未实现。
    pub user_installed_path: Option<String>,
    /// 扩展实例化时用的 worktree（`worktree.which` 等靠它）。
    pub worktree_root: &'a Path,
}

/// 扩展 `get-dap-binary` 的结果，字段即 `zedext dap --json` 的 schema。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedDapBinary {
    /// 已解析成绝对路径的调试适配器命令。
    pub command: String,
    pub arguments: Vec<String>,
    /// 有序的 `[key, value]`；转 JSON 时合成对象。
    pub envs: Vec<(String, String)>,
    pub cwd: Option<String>,
    pub connection: Option<TcpArgumentsOut>,
    pub request_args: RequestArgsOut,
}

/// `dap.tcp-arguments`：`host` 是 `u32` 形态的 IPv4（`127.0.0.1` = `0x7f000001`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TcpArgumentsOut {
    pub port: u16,
    pub host: u32,
    pub timeout: Option<u64>,
}

/// `dap.start-debugging-request-arguments`：`request` 只有 launch / attach。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequestArgsOut {
    pub configuration: String,
    pub request: String,
}

impl ResolvedDapBinary {
    /// CLI 与 Lua 侧共用的 JSON 形状。
    pub fn to_json(&self) -> Value {
        let envs: serde_json::Map<String, Value> = self
            .envs
            .iter()
            .map(|(key, value)| (key.clone(), Value::String(value.clone())))
            .collect();
        json!({
            "command": self.command,
            "arguments": self.arguments,
            "envs": envs,
            "cwd": self.cwd,
            "connection": self.connection.as_ref().map(|conn| json!({
                "port": conn.port,
                "host": conn.host,
                "timeout": conn.timeout,
            })),
            "requestArgs": {
                "configuration": self.request_args.configuration,
                "request": self.request_args.request,
            },
        })
    }
}

/// 宿主层失败，CLI 负责映射退出码与 JSON。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostError {
    /// wasm 声明的 `zed:api-version` 不在支持范围。
    UnsupportedAbi { got: String, supported: Vec<String> },
    /// 扩展要求第一版不实现的宿主 import（如 `download-file`）。
    RequiresDownload { import: String },
    /// LSP 二进制不在 PATH。
    LspMissing { binary: String, hint: String },
    /// 调试适配器解析不出来（扩展报错、适配器不存在、命令不在 PATH）。
    DapUnavailable { message: String },
    /// wasm 实例化或调用失败。
    Wasm { message: String },
}

impl HostError {
    /// 稳定的 JSON 错误 schema，Lua 侧据此分支。
    pub fn to_json(&self) -> Value {
        match self {
            Self::UnsupportedAbi { got, supported } => json!({
                "error": "unsupported_abi",
                "got": got,
                "supported": supported,
            }),
            Self::RequiresDownload { import } => json!({
                "error": "requires_download",
                "import": import,
            }),
            Self::LspMissing { binary, hint } => json!({
                "error": "lsp_missing",
                "binary": binary,
                "hint": hint,
            }),
            Self::DapUnavailable { message } => json!({
                "error": "dap_unavailable",
                "message": message,
            }),
            Self::Wasm { message } => json!({
                "error": "host_failed",
                "message": message,
            }),
        }
    }
}

impl fmt::Display for HostError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnsupportedAbi { got, supported } => write!(
                f,
                "unsupported_abi: got {got}, supported {}",
                supported.join(", ")
            ),
            Self::RequiresDownload { import } => {
                write!(f, "requires_download: unsupported host import {import}")
            }
            Self::LspMissing { binary, hint } => {
                write!(f, "lsp_missing: {binary} ({hint})")
            }
            Self::DapUnavailable { message } => write!(f, "dap_unavailable: {message}"),
            Self::Wasm { message } => write!(f, "host_failed: {message}"),
        }
    }
}

impl std::error::Error for HostError {}

/// 宿主抽象：CLI 只依赖它，测试可替换。
pub trait Host {
    fn resolve(&self, request: &ResolveRequest<'_>) -> Result<ResolvedConfig, HostError>;
}

/// ABI 支持范围（catalog、`plugin list` 的静态状态与错误信息共用这一处）。
pub const SUPPORTED_WORLDS: &[&str] = &["0.6.0-0.7.0"];

/// 真实 wasmtime 宿主。只做 0.6.0 一个世界。
#[derive(Debug, Clone, Copy)]
pub struct WasmtimeHost {
    pub timeout: Duration,
}

impl Default for WasmtimeHost {
    fn default() -> Self {
        Self {
            timeout: Duration::from_secs(5),
        }
    }
}

impl WasmtimeHost {
    pub fn new(timeout: Duration) -> Self {
        Self { timeout }
    }

    /// 解析调试适配器启动命令（与 [`Host::resolve`] 同一套实例化流程）。
    pub fn resolve_dap(&self, request: &DapRequest<'_>) -> Result<ResolvedDapBinary, HostError> {
        resolve_dap_extension(request, self.timeout)
    }
}

impl Host for WasmtimeHost {
    fn resolve(&self, request: &ResolveRequest<'_>) -> Result<ResolvedConfig, HostError> {
        resolve_extension(request, self.timeout)
    }
}

pub fn resolve_extension(
    request: &ResolveRequest<'_>,
    timeout: Duration,
) -> Result<ResolvedConfig, HostError> {
    let (mut store, instance, abi) = instantiate_extension(
        request.wasm_path,
        request.worktree_root,
        request.settings.clone(),
        timeout,
    )?;

    // Resource 不是 Copy，而三个 export 都借用同一个 worktree：各推一个句柄。
    let worktree = push_worktree(&mut store)?;
    let command = instance
        .call_language_server_command(&mut store, request.language_server, worktree)
        .map_err(|err| HostError::Wasm {
            message: format!("language-server-command: {err:#}"),
        })?
        .map_err(map_extension_error)?;

    let worktree = push_worktree(&mut store)?;
    let init_options = instance
        .call_language_server_initialization_options(&mut store, request.language_server, worktree)
        .map_err(|err| HostError::Wasm {
            message: format!("language-server-initialization-options: {err:#}"),
        })?
        .map_err(map_extension_error)?
        .map(|raw| parse_json("initialization-options", &raw))
        .transpose()?;

    let worktree = push_worktree(&mut store)?;
    let workspace_configuration = instance
        .call_language_server_workspace_configuration(&mut store, request.language_server, worktree)
        .map_err(|err| HostError::Wasm {
            message: format!("language-server-workspace-configuration: {err:#}"),
        })?
        .map_err(map_extension_error)?
        .map(|raw| parse_json("workspace-configuration", &raw))
        .transpose()?;

    let command_path = resolve_command_path(&command.command)?;

    Ok(ResolvedConfig {
        id: request.id.to_string(),
        command: command_path,
        args: command.args,
        env: command.env,
        init_options,
        workspace_configuration,
        abi: abi.to_string(),
        extension: ExtensionRef {
            id: request.id.to_string(),
            version: request.version.to_string(),
        },
    })
}

/// 解析扩展声明的调试适配器启动命令。
///
/// 只做解析：不启动进程、不建 TCP 连接。`get-dap-binary` 返回的 `command` 会像
/// LSP 那样校验（绝对路径查文件、裸名字查 PATH），查不到就是 `dap_unavailable`。
pub fn resolve_dap_extension(
    request: &DapRequest<'_>,
    timeout: Duration,
) -> Result<ResolvedDapBinary, HostError> {
    let (mut store, instance, _abi) =
        instantiate_extension(request.wasm_path, request.worktree_root, json!({}), timeout)?;

    let config = crate::bindings::zed::extension::dap::DebugTaskDefinition {
        label: request.adapter.to_string(),
        adapter: request.adapter.to_string(),
        config: request.config.clone(),
        tcp_connection: None,
    };
    let worktree = push_worktree(&mut store)?;
    let binary = instance
        .call_get_dap_binary(
            &mut store,
            request.adapter,
            &config,
            request.user_installed_path.as_deref(),
            worktree,
        )
        .map_err(|err| HostError::Wasm {
            message: format!("get-dap-binary: {err:#}"),
        })?
        .map_err(|message| dap_error_from_extension(request.adapter, message))?;

    let Some(command) = binary.command else {
        return Err(HostError::DapUnavailable {
            message: format!(
                "适配器 {} 没给出启动命令（扩展只返回了连接参数？），本版要求有 command",
                request.adapter
            ),
        });
    };
    let command = resolve_dap_command(request.adapter, &command)?;

    Ok(ResolvedDapBinary {
        command,
        arguments: binary.arguments,
        envs: binary.envs,
        cwd: binary.cwd,
        connection: binary.connection.map(|conn| TcpArgumentsOut {
            port: conn.port,
            host: conn.host,
            timeout: conn.timeout,
        }),
        request_args: RequestArgsOut {
            configuration: binary.request_args.configuration,
            request: match binary.request_args.request {
                crate::bindings::zed::extension::dap::StartDebuggingRequestArgumentsRequest::Launch => "launch".to_string(),
                crate::bindings::zed::extension::dap::StartDebuggingRequestArgumentsRequest::Attach => "attach".to_string(),
            },
        },
    })
}

/// LSP 与 DAP 两条路径共用的 wasm 实例化：读 wasm、验 ABI、建 engine/linker/组件、
/// 装 WASI 上下文、`init-extension`。
fn instantiate_extension(
    wasm_path: &Path,
    worktree_root: &Path,
    settings: Value,
    timeout: Duration,
) -> Result<(Store<HostState>, Extension, abi::AbiVersion), HostError> {
    let wasm = std::fs::read(wasm_path).map_err(|err| HostError::Wasm {
        message: format!("读取 {} 失败: {err}", wasm_path.display()),
    })?;
    let abi = abi::read_abi_version(&wasm).map_err(|err| HostError::Wasm {
        message: format!("{}: {err}", wasm_path.display()),
    })?;
    if !abi.is_supported_world() {
        return Err(HostError::UnsupportedAbi {
            got: abi.to_string(),
            supported: SUPPORTED_WORLDS.iter().map(|s| s.to_string()).collect(),
        });
    }

    let mut config = Config::new();
    config.epoch_interruption(true);
    let engine = Engine::new(&config).map_err(|err| HostError::Wasm {
        message: format!("engine: {err:#}"),
    })?;

    let mut linker = Linker::new(&engine);
    add_to_linker_sync(&mut linker).map_err(|err| HostError::Wasm {
        message: format!("wasi linker: {err:#}"),
    })?;
    Extension::add_to_linker::<HostState, HasSelf<HostState>>(&mut linker, |state| state).map_err(
        |err| HostError::Wasm {
            message: format!("host linker: {err:#}"),
        },
    )?;

    let component =
        wasmtime::component::Component::from_file(&engine, wasm_path).map_err(|err| {
            HostError::Wasm {
                message: format!("component: {err:#}"),
            }
        })?;

    let mut wasi = WasiCtxBuilder::new();
    // 扩展要读 shell 环境（`worktree.shell-env` 之外，有些扩展直接看 WASI 环境）。
    wasi.inherit_env();
    if let Some(ext_dir) = wasm_path.parent() {
        // Zed 会设 PWD 指向扩展目录，有些扩展（如 zig）在 init 里读它，缺了就 panic。
        wasi.env("PWD", ext_dir.to_string_lossy().as_ref());
        wasi.env("RUST_BACKTRACE", "full");
        // 扩展目录只读挂载；失败不致命（扩展很少直接读文件）。
        let _ = wasi.preopened_dir(ext_dir, ".", wasmtime_wasi::FsPerms::ReadOnly);
    }
    let wasi = wasi.build();

    let state = HostState::new(worktree_root.to_path_buf(), wasi, None, settings);
    let mut store = Store::new(&engine, state);
    store.set_epoch_deadline(1);
    arm_timeout(&engine, timeout);

    let instance =
        Extension::instantiate(&mut store, &component, &linker).map_err(|err| HostError::Wasm {
            message: format!("instantiate: {err:#}"),
        })?;

    instance
        .call_init_extension(&mut store)
        .map_err(|err| HostError::Wasm {
            message: format!("init-extension: {err:#}"),
        })?;

    Ok((store, instance, abi))
}

fn push_worktree(
    store: &mut Store<HostState>,
) -> Result<wasmtime::component::Resource<crate::state::WorktreeState>, HostError> {
    store
        .data_mut()
        .push_worktree()
        .map_err(|err| HostError::Wasm {
            message: format!("worktree resource: {err:#}"),
        })
}

/// 超时用 epoch 中断：wasm 侧进入死循环或长时间阻塞时也能收场。
fn arm_timeout(engine: &Engine, timeout: Duration) {
    let engine = engine.clone();
    std::thread::spawn(move || {
        std::thread::sleep(timeout);
        engine.increment_epoch();
    });
}

/// 扩展返回的错误字符串里可能带着我们的 `unsupported host import: <name>`。
fn map_extension_error(message: String) -> HostError {
    const MARKER: &str = "unsupported host import: ";
    if let Some(index) = message.find(MARKER) {
        let import = message[index + MARKER.len()..]
            .split_whitespace()
            .next()
            .unwrap_or("unknown")
            .to_string();
        return HostError::RequiresDownload { import };
    }
    HostError::Wasm { message }
}

/// DAP 路径的扩展错误：一律收成 `dap_unavailable`，并把适配器名带上，
/// 免得 CLI 只得到一句光秃秃的 `host_failed`。
fn dap_error_from_extension(adapter: &str, message: String) -> HostError {
    const MARKER: &str = "unsupported host import: ";
    let mut text = match message.find(MARKER) {
        Some(index) => {
            let import = message[index + MARKER.len()..]
                .split_whitespace()
                .next()
                .unwrap_or("unknown");
            format!("适配器 {adapter} 不可用：扩展要宿主提供 {import}（本版未实现）")
        }
        None => format!("适配器 {adapter} 不可用：{message}"),
    };
    // 事实陈述：PATH 里确实没有这个名字的可执行文件（不推断扩展真正要的是不是它）。
    if which_in(adapter, None).is_none() {
        text.push_str(&format!(
            "；PATH 里找不到名为 {adapter} 的可执行文件，装进 PATH 或用 --adapter-path 指过去"
        ));
    }
    HostError::DapUnavailable { message: text }
}

/// 调试适配器命令的可用性检查：语义与 LSP 一致，错误类型换成 `dap_unavailable`。
fn resolve_dap_command(adapter: &str, command: &str) -> Result<String, HostError> {
    let path = Path::new(command);
    if path.is_absolute() {
        if path.is_file() {
            return Ok(command.to_string());
        }
        return Err(HostError::DapUnavailable {
            message: format!("适配器 {adapter} 的命令 {command} 不存在"),
        });
    }
    match which_in(command, None) {
        Some(found) => Ok(found.to_string_lossy().into_owned()),
        None => Err(HostError::DapUnavailable {
            message: format!(
                "适配器 {adapter} 的命令 {command} 不在 PATH，请先安装 {command} 再重试"
            ),
        }),
    }
}

fn parse_json(field: &str, raw: &str) -> Result<Value, HostError> {
    serde_json::from_str(raw).map_err(|err| HostError::Wasm {
        message: format!("{field} is not valid JSON: {err}"),
    })
}

/// 校验 LSP 二进制可执行：绝对路径检查文件，裸名字查 PATH。
fn resolve_command_path(command: &str) -> Result<String, HostError> {
    let path = Path::new(command);
    if path.is_absolute() {
        if path.is_file() {
            return Ok(command.to_string());
        }
        return Err(HostError::LspMissing {
            binary: command.to_string(),
            hint: format!("扩展给出的路径不存在：{command}"),
        });
    }
    match which_in(command, None) {
        Some(found) => Ok(found.to_string_lossy().into_owned()),
        None => Err(HostError::LspMissing {
            binary: command.to_string(),
            hint: format!("请安装 {command} 并确保在 PATH 中，然后重试"),
        }),
    }
}

/// 宿主只链接 `zed:extension/*`（bindgen 生成的 Extension world）与 wasi 的这几组
/// 接口（`wasmtime_wasi::p2::add_to_linker_sync`）。其余包名一律算没实现。
const SUPPORTED_WASI_PREFIXES: &[&str] = &[
    "wasi:cli/",
    "wasi:clocks/",
    "wasi:filesystem/",
    "wasi:io/",
    "wasi:random/",
    "wasi:sockets/",
];

/// 链接得上、但函数体一律返回 `unsupported host import: <name>` 的接口与函数
/// （见 `state.rs`）：扩展装 LSP / 起进程时会走到，本机没装二进制就会失败。
const DOWNLOAD_INTERFACES: &[&str] = &["github", "nodejs", "http-client"];
const DOWNLOAD_FUNCTIONS: &[&str] = &["download-file", "make-file-executable"];

/// 组件导入表的静态结论（只编译、不实例化）。`preflight` 用它给判定。
pub struct ImportReport {
    /// 宿主没链接的外部包（名字原样），出现即说明实例化会失败。
    pub unsupported: Vec<String>,
    /// 指向网络或外部进程的接口/函数（`github`、`nodejs`、`http-client`、
    /// `download-file`、`make-file-executable`），宿主只留 stub。
    pub needs_download: Vec<String>,
}

/// 组件导入表 → 静态结论。名字形如 `[method]worktree.which`，归一成 `worktree.which`。
pub fn import_report(imports: &[String]) -> ImportReport {
    let mut unsupported = Vec::new();
    let mut needs_download = Vec::new();
    for raw in imports {
        let Some(interface) = raw.strip_prefix("zed:extension/") else {
            if SUPPORTED_WASI_PREFIXES
                .iter()
                .any(|prefix| raw.starts_with(prefix))
            {
                continue;
            }
            if raw.contains(':') {
                unsupported.push(raw.clone());
                continue;
            }
            let base = match raw.strip_prefix('[').and_then(|rest| rest.split_once(']')) {
                Some((_, rest)) => rest,
                None => raw.as_str(),
            };
            if DOWNLOAD_FUNCTIONS.contains(&base) {
                needs_download.push(base.to_string());
            }
            continue;
        };
        if DOWNLOAD_INTERFACES.contains(&interface) {
            needs_download.push(interface.to_string());
        }
    }
    unsupported.sort();
    unsupported.dedup();
    needs_download.sort();
    needs_download.dedup();
    ImportReport {
        unsupported,
        needs_download,
    }
}

/// 组件的导入接口名（只编译、不实例化）：`zed:extension/*` 与 `wasi:*` 之外的
/// 导入说明宿主没实现对应接口。
pub fn component_import_names(wasm_path: &Path) -> Result<Vec<String>, HostError> {
    let engine = Engine::new(&Config::new()).map_err(|err| HostError::Wasm {
        message: format!("engine: {err:#}"),
    })?;
    let component =
        wasmtime::component::Component::from_file(&engine, wasm_path).map_err(|err| {
            HostError::Wasm {
                message: format!("component: {err:#}"),
            }
        })?;
    let ty = component.component_type();
    Ok(ty
        .imports(&engine)
        .map(|(name, _)| name.to_string())
        .collect())
}

/// 安装目录：`<data_dir>/extensions/<id>/<version>/extension.wasm`。
pub fn installed_wasm_path(data_dir: &Path, id: &str, version: &str) -> PathBuf {
    data_dir
        .join("extensions")
        .join(id)
        .join(version)
        .join("extension.wasm")
}

/// 把 LSP 缺失检查单独暴露给 CLI（`verify` 用），避免两处各写一份。
pub fn ensure_lsp_available(binary: &str) -> Result<(), HostError> {
    if which_in(binary, None).is_some() {
        return Ok(());
    }
    Err(HostError::LspMissing {
        binary: binary.to_string(),
        hint: format!("请安装 {binary} 并确保在 PATH 中，然后重试"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn error_json_schema_is_stable() {
        assert_eq!(
            HostError::UnsupportedAbi {
                got: "0.9.0".into(),
                supported: vec!["0.6.0-0.7.0".into()],
            }
            .to_json(),
            json!({ "error": "unsupported_abi", "got": "0.9.0", "supported": ["0.6.0-0.7.0"] })
        );
        assert_eq!(
            HostError::RequiresDownload {
                import: "download-file".into(),
            }
            .to_json(),
            json!({ "error": "requires_download", "import": "download-file" })
        );
        assert_eq!(
            HostError::LspMissing {
                binary: "zls".into(),
                hint: "请安装 zls 后重试".into(),
            }
            .to_json(),
            json!({ "error": "lsp_missing", "binary": "zls", "hint": "请安装 zls 后重试" })
        );
        assert_eq!(
            HostError::Wasm {
                message: "boom".into(),
            }
            .to_json(),
            json!({ "error": "host_failed", "message": "boom" })
        );
        assert_eq!(
            HostError::DapUnavailable {
                message: "netcoredbg 不在 PATH".into(),
            }
            .to_json(),
            json!({ "error": "dap_unavailable", "message": "netcoredbg 不在 PATH" })
        );
    }

    #[test]
    fn import_report_separates_foreign_packages_from_download_stubs() {
        let imports: Vec<String> = [
            "zed:extension/common",
            "zed:extension/github",
            "zed:extension/nodejs",
            "wasi:cli/environment@0.2.3",
            "download-file",
            "worktree",
            "[method]worktree.which",
            "acme:extra/thing",
        ]
        .iter()
        .map(|name| (*name).to_string())
        .collect();
        let report = import_report(&imports);
        assert_eq!(report.unsupported, vec!["acme:extra/thing"]);
        assert_eq!(
            report.needs_download,
            vec!["download-file", "github", "nodejs"]
        );
    }

    #[test]
    fn dap_binary_json_matches_documented_schema() {
        let binary = ResolvedDapBinary {
            command: "/usr/bin/netcoredbg".into(),
            arguments: vec!["--interpreter=vscode".into()],
            envs: vec![("DOTNET_ROOT".into(), "/opt/dotnet".into())],
            cwd: Some("/tmp/proj".into()),
            connection: None,
            request_args: RequestArgsOut {
                configuration: r#"{"request":"launch"}"#.into(),
                request: "launch".into(),
            },
        };
        assert_eq!(
            binary.to_json(),
            json!({
                "command": "/usr/bin/netcoredbg",
                "arguments": ["--interpreter=vscode"],
                "envs": { "DOTNET_ROOT": "/opt/dotnet" },
                "cwd": "/tmp/proj",
                "connection": null,
                "requestArgs": {
                    "configuration": r#"{"request":"launch"}"#,
                    "request": "launch",
                },
            })
        );

        let with_connection = ResolvedDapBinary {
            connection: Some(TcpArgumentsOut {
                port: 0,
                host: 0x7f00_0001,
                timeout: None,
            }),
            ..binary
        };
        assert_eq!(
            with_connection.to_json()["connection"],
            json!({ "port": 0, "host": 2130706433u32, "timeout": null })
        );
    }

    #[test]
    fn dap_command_missing_maps_to_dap_unavailable() {
        let err = resolve_dap_command("netcoredbg", "zedext-definitely-missing-dap").unwrap_err();
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("zedext-definitely-missing-dap") && message.contains("PATH")),
            "期望 dap_unavailable 并带上命令名，实际 {err:?}"
        );
        let err = resolve_dap_command("x", "/nonexistent/netcoredbg").unwrap_err();
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("/nonexistent/netcoredbg")),
            "绝对路径不存在也要说清路径，实际 {err:?}"
        );
    }

    #[test]
    fn dap_extension_error_becomes_dap_unavailable() {
        let err = dap_error_from_extension(
            "netcoredbg",
            "failed to start: unsupported host import: download-file".into(),
        );
        let HostError::DapUnavailable { message } = &err else {
            panic!("期望 dap_unavailable，实际 {err:?}");
        };
        assert!(message.contains("netcoredbg"), "要带适配器名: {message}");
        assert!(
            message.contains("download-file"),
            "要带缺哪个 import: {message}"
        );
        assert_ne!(
            err,
            HostError::Wasm {
                message: "x".into()
            }
        );

        let err = dap_error_from_extension("netcoredbg", "adapter exploded".into());
        let HostError::DapUnavailable { message } = &err else {
            panic!("期望 dap_unavailable，实际 {err:?}");
        };
        assert!(
            message.starts_with("适配器 netcoredbg 不可用：adapter exploded"),
            "扩展给的原文要保留: {message}"
        );
    }

    #[test]
    fn resolved_config_roundtrips() {
        let config = ResolvedConfig {
            id: "demo".into(),
            command: "/usr/bin/demo_ls".into(),
            args: vec!["--stdio".into()],
            env: vec![("DEMO".into(), "1".into())],
            init_options: Some(json!({ "a": 1 })),
            workspace_configuration: None,
            abi: "0.7.0".into(),
            extension: ExtensionRef {
                id: "demo".into(),
                version: "1.2.3".into(),
            },
        };
        let json = serde_json::to_string(&config).unwrap();
        let back: ResolvedConfig = serde_json::from_str(&json).unwrap();
        assert_eq!(back, config);
        assert_eq!(back.args, ["--stdio"]);
        assert_eq!(back.env, [("DEMO".to_string(), "1".to_string())]);
    }

    #[test]
    fn installed_wasm_path_layout() {
        assert_eq!(
            installed_wasm_path(Path::new("/data"), "emmylua", "0.20.2"),
            Path::new("/data/extensions/emmylua/0.20.2/extension.wasm")
        );
    }

    #[test]
    fn extension_error_maps_to_requires_download() {
        let err = map_extension_error(
            "failed to find language server: unsupported host import: download-file".into(),
        );
        assert_eq!(
            err,
            HostError::RequiresDownload {
                import: "download-file".into()
            }
        );
        assert_eq!(
            map_extension_error("boom".into()),
            HostError::Wasm {
                message: "boom".into()
            }
        );
    }

    #[test]
    fn missing_wasm_is_host_failure() {
        let err = resolve_extension(
            &ResolveRequest {
                id: "demo",
                version: "1.0.0",
                wasm_path: Path::new("/nonexistent/extension.wasm"),
                worktree_root: Path::new("/tmp"),
                language_server: "demo",
                settings: json!({}),
            },
            Duration::from_secs(1),
        )
        .unwrap_err();
        assert!(matches!(err, HostError::Wasm { .. }));
    }
}
