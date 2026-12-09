//! WASM 宿主：把 Zed 语言类扩展（ABI 0.6.0–0.7.0）的 `language-server-command`
//! 翻译成 Neovim 的 LSP 配置。
//!
//! 只复用 Zed 的 WIT（Apache-2.0），宿主本身用 wasmtime 自研实现。

pub mod abi;
pub mod bindings;
pub mod state;

use std::ffi::{OsStr, OsString};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use wasmtime::component::{Component, HasSelf, Linker};
use wasmtime::{Config, Engine, OptLevel, Store};
use wasmtime_wasi::WasiCtxBuilder;
use wasmtime_wasi::p2::add_to_linker_sync;

use crate::bindings::Extension;
use crate::state::{HostState, is_executable, which_in};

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

    let install_dir = request
        .wasm_path
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    let command_path =
        resolve_command(&command.command, &install_dir, None).map_err(lsp_missing)?;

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
    let install_dir = request
        .wasm_path
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    let command = resolve_dap_command(request.adapter, &command, &install_dir)?;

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

/// 准备注入扩展进程的环境变量。
///
/// 跳两类：`PWD`（下面统一设成扩展目录，宿主的 cwd 会让扩展拼错绝对路径）和
/// 非 UTF-8 的键值（`WasiCtxBuilder` 的 `inherit_env` 会对它 `unwrap` panic，
/// 丢掉一个怪变量比整个 `resolve` 崩掉好）。
fn inherited_env<I>(vars: I) -> Vec<(String, String)>
where
    I: IntoIterator<Item = (OsString, OsString)>,
{
    vars.into_iter()
        .filter(|(key, _)| key != "PWD")
        .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
        .collect()
}

/// 扩展目录的 WASI preopen 列表：`(宿主目录, guest 路径)`。
///
/// 扩展在 guest 里可能用相对路径（`.` 覆盖）或**绝对路径**读自己的目录，所以 Zed
/// 会挂两条（`zed/crates/extension_host/src/wasm_host.rs`）。绝对路径那条必须是 guest
/// 眼里的真路径，`wasm_path.parent()` 为相对路径时先 `canonicalize`；拿不到绝对路径
/// 就只留 `.` 一条——少挂一条不该让解析整个失败。
fn preopen_dirs(install_dir: &Path) -> Vec<(PathBuf, String)> {
    let absolute = install_dir
        .canonicalize()
        .unwrap_or_else(|_| install_dir.to_path_buf());
    let mut preopens = vec![(absolute.clone(), ".".to_string())];
    if absolute.is_absolute() {
        preopens.push((absolute.clone(), absolute.to_string_lossy().into_owned()));
    }
    preopens
}

/// 进程内唯一的 wasmtime [`Engine`]：AOT 缓存里的 cwasm 只能在与预编译时同一份
/// 配置的 engine 上反序列化，新建 engine 还要重算一遍编译配置。配置只在这里改。
static ENGINE: OnceLock<Result<Engine, String>> = OnceLock::new();

fn engine() -> Result<&'static Engine, HostError> {
    let cached = ENGINE.get_or_init(|| {
        let mut config = Config::new();
        config.epoch_interruption(true);
        // 扩展只在 resolve / check 时编译一次，要编译质量不要编译速度；写明是为了
        // 别在默认值变化时悄悄换掉缓存指纹（`AOT_CACHE_FINGERPRINT`）。
        config.cranelift_opt_level(OptLevel::Speed);
        Engine::new(&config).map_err(|err| format!("engine: {err:#}"))
    });
    cached.as_ref().map_err(|message| HostError::Wasm {
        message: message.clone(),
    })
}

/// AOT 缓存键的编译侧指纹：改了 engine 配置、wasmtime 主版本或缓存格式就得换一个。
/// 缓存里的成品字节还带着 wasmtime 自己写的版本/配置校验，不符时
/// [`Component::deserialize`] 直接报错，这里只是让换配置后不再复用旧文件名。
const AOT_CACHE_FINGERPRINT: &str = "zedext-aot-v1|wasmtime-51|epoch|speed";

/// 缓存目录：`<data_dir>/cache/components`。由已装扩展的路径反推
/// （`<data_dir>/extensions/<id>/<version>/extension.wasm`），这样 `--data-dir`
/// 换到哪缓存就跟到哪；不是这个布局（测试夹具、外来的 wasm）就不缓存。
fn aot_cache_dir(wasm_path: &Path) -> Option<PathBuf> {
    let mut ancestors = wasm_path.ancestors();
    let _wasm = ancestors.next()?;
    let _version = ancestors.next()?;
    let _id = ancestors.next()?;
    let extensions = ancestors.next()?;
    if extensions.file_name()? != OsStr::new("extensions") {
        return None;
    }
    Some(extensions.parent()?.join("cache").join("components"))
}

/// 缓存文件名：wasm 内容 + 编译侧指纹的 sha256。内容变（换版本、重装）就换文件。
fn aot_cache_key(wasm: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(AOT_CACHE_FINGERPRINT.as_bytes());
    hasher.update([0u8]);
    hasher.update(wasm);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// 读组件：命中 cwasm 缓存就反序列化（不编译），否则 `precompile_component` 编译一次
/// 并把成品写进缓存。坏缓存（截断、跨版本、配置不符）回退重编并覆盖；缓存读写的任何
/// 失败都不致命——缓存只是省时间，不能让它把解析弄挂。
fn load_component(engine: &Engine, wasm_path: &Path, wasm: &[u8]) -> Result<Component, HostError> {
    let cache_dir = aot_cache_dir(wasm_path);
    let cached_path = cache_dir.map(|dir| dir.join(format!("{}.cwasm", aot_cache_key(wasm))));
    if let Some(path) = &cached_path
        && let Ok(bytes) = std::fs::read(path)
    {
        // SAFETY: 这些字节是本进程（或同版本同配置的 `zedext`）用
        // `Engine::precompile_component` 写出来的；反序列化前 wasmtime 会校验版本、
        // 配置与长度，坏字节返回 Err 而不是执行。
        match unsafe { Component::deserialize(engine, &bytes) } {
            Ok(component) => return Ok(component),
            Err(_) => {
                let _ = std::fs::remove_file(path);
            }
        }
    }
    let bytes = engine
        .precompile_component(wasm)
        .map_err(|err| HostError::Wasm {
            message: format!("component: {err:#}"),
        })?;
    // SAFETY: 同上，字节就是刚刚由本 engine 预编译出来的。
    let component =
        unsafe { Component::deserialize(engine, &bytes) }.map_err(|err| HostError::Wasm {
            message: format!("component: {err:#}"),
        })?;
    if let Some(path) = &cached_path {
        write_aot_cache(path, &bytes);
    }
    Ok(component)
}

/// 原子落盘：先写同目录临时文件再 rename，别的进程读到的要么没有、要么是完整文件。
fn write_aot_cache(path: &Path, bytes: &[u8]) {
    let Some(dir) = path.parent() else {
        return;
    };
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    let Some(name) = path.file_name() else {
        return;
    };
    let tmp = dir.join(format!(
        ".{}.{}.tmp",
        name.to_string_lossy(),
        std::process::id()
    ));
    if std::fs::write(&tmp, bytes).is_ok() && std::fs::rename(&tmp, path).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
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

    let engine = engine()?;

    let mut linker = Linker::new(engine);
    add_to_linker_sync(&mut linker).map_err(|err| HostError::Wasm {
        message: format!("wasi linker: {err:#}"),
    })?;
    Extension::add_to_linker::<HostState, HasSelf<HostState>>(&mut linker, |state| state).map_err(
        |err| HostError::Wasm {
            message: format!("host linker: {err:#}"),
        },
    )?;

    let component = load_component(engine, wasm_path, &wasm)?;

    let mut wasi = WasiCtxBuilder::new();
    // 扩展要读 shell 环境（`worktree.shell-env` 之外，有些扩展直接看 WASI 环境）。
    for (key, value) in inherited_env(std::env::vars_os()) {
        wasi.env(key, value);
    }
    if let Some(ext_dir) = wasm_path.parent() {
        // Zed 会设 PWD 指向扩展目录，有些扩展（如 zig）在 init 里读它，缺了就 panic。
        wasi.env("PWD", ext_dir.to_string_lossy().as_ref());
        wasi.env("RUST_BACKTRACE", "full");
        // 没实现 download-file 之前一律只读；挂载失败不致命（扩展很少直接读文件）。
        for (dir, guest_path) in preopen_dirs(ext_dir) {
            let _ = wasi.preopened_dir(dir, guest_path, wasmtime_wasi::FsPerms::ReadOnly);
        }
    }
    let wasi = wasi.build();

    let state = HostState::new(worktree_root.to_path_buf(), wasi, None, settings);
    let mut store = Store::new(engine, state);
    ensure_epoch_ticker(engine);
    store.set_epoch_deadline(epoch_ticks(timeout));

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
///
/// engine 现在全进程一份，epoch 计数器也跟着全局唯一：不能再用「每次实例化起一个
/// `sleep(timeout)` 线程、到点自增一次」——那样各个 store 的自增会互相把对方推向
/// deadline。改成一个后台心跳按固定步长自增，每个 store 按自己的 `timeout` 设
/// `timeout / EPOCH_TICK` 个 tick 的 deadline（deadline 是相对当前 epoch 的）。
const EPOCH_TICK: Duration = Duration::from_millis(10);
static EPOCH_TICKER: OnceLock<()> = OnceLock::new();

fn ensure_epoch_ticker(engine: &'static Engine) {
    EPOCH_TICKER.get_or_init(|| {
        std::thread::spawn(move || {
            loop {
                std::thread::sleep(EPOCH_TICK);
                engine.increment_epoch();
            }
        });
    });
}

/// `timeout` 折成 tick 数，至少一个（0 会让 wasmtime 立刻 trap）。
fn epoch_ticks(timeout: Duration) -> u64 {
    let millis = u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX);
    let tick = EPOCH_TICK.as_millis() as u64;
    millis.div_ceil(tick).max(1)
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

/// 扩展声明的命令解析不到可执行文件时的三种情形，供 LSP / DAP 各自换成自己的错误类型。
#[derive(Debug)]
enum CommandProblem {
    /// 相对路径：按 Zed 的 `path_from_extension` 语义应该在扩展安装目录里，但那里没有。
    RelativeInExtension { command: String, expected: PathBuf },
    /// 扩展给的是绝对路径，但文件不存在。
    AbsoluteMissing { command: String },
    /// 裸名字在 PATH 里找不到。
    NotOnPath { command: String },
}

/// 扩展声明的命令 → 可执行文件绝对路径。三处入口（`resolve` / `plugin check` /
/// `plugin preflight`、MCP 的 `command_for`、DAP 的 `adapter_command`）都走这里。
///
/// 语义对齐 Zed 的 `path_from_extension`：相对路径先拼 `<install_dir>/<command>`
/// （扩展自下载二进制的落点），文件存在且可执行就用它；没有再按 basename 回退 PATH
/// （比 Zed 宽松，用户自己装了同款 LSP 也能用）。绝对路径原样校验。
///
/// `path_var` 是 PATH 覆盖（测试注入用；生产一律 `None` = 读进程环境），
/// 这样回退查找可测且不用改进程全局环境。
fn resolve_command(
    command: &str,
    install_dir: &Path,
    path_var: Option<&OsString>,
) -> Result<String, CommandProblem> {
    let path = Path::new(command);
    if path.is_absolute() {
        if is_executable(path) {
            return Ok(command.to_string());
        }
        return Err(CommandProblem::AbsoluteMissing {
            command: command.to_string(),
        });
    }
    let expected = install_dir.join(path);
    if is_executable(&expected) {
        return Ok(expected.to_string_lossy().into_owned());
    }
    let basename = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| command.to_string());
    match which_in(&basename, path_var) {
        Some(found) => Ok(found.to_string_lossy().into_owned()),
        None => {
            if path.components().count() == 1 {
                Err(CommandProblem::NotOnPath {
                    command: command.to_string(),
                })
            } else {
                Err(CommandProblem::RelativeInExtension {
                    command: command.to_string(),
                    expected,
                })
            }
        }
    }
}

/// 扩展目录里已经有同名文件、但没有执行位时补一句——不然用户看着文件在那儿会困惑。
fn not_executable_note(expected: &Path) -> &'static str {
    if expected.is_file() {
        "（该路径已有文件但没有执行位，`chmod +x` 即可）"
    } else {
        ""
    }
}

/// LSP 命令解析失败 → `lsp_missing`，hint 要能指路（尤其是相对路径那种「本该扩展自己下载」）。
fn lsp_missing(problem: CommandProblem) -> HostError {
    match problem {
        CommandProblem::RelativeInExtension { command, expected } => {
            let basename = Path::new(&command)
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_else(|| command.clone());
            HostError::LspMissing {
                binary: command.clone(),
                hint: format!(
                    "扩展声明的命令 {command} 是相对路径，按 Zed 语义指它自己目录下的 {}{}；这个二进制本该由扩展通过 github / download-file 自己下载，本版宿主不实现这两个 import。替代办法：把 {basename} 装进 PATH，或用 --lsp \"<命令>\" 直接指定 LSP",
                    expected.display(),
                    not_executable_note(&expected)
                ),
            }
        }
        CommandProblem::AbsoluteMissing { command } => HostError::LspMissing {
            binary: command.clone(),
            hint: format!("扩展给出的路径不存在：{command}"),
        },
        CommandProblem::NotOnPath { command } => HostError::LspMissing {
            binary: command.clone(),
            hint: format!("请安装 {command} 并确保在 PATH 中，然后重试"),
        },
    }
}

/// 调试适配器命令同样按 `resolve_command` 解析，只是错误类型换成 `dap_unavailable`。
fn resolve_dap_command(
    adapter: &str,
    command: &str,
    install_dir: &Path,
) -> Result<String, HostError> {
    resolve_command(command, install_dir, None).map_err(|problem| {
        let message = match problem {
            CommandProblem::RelativeInExtension { command, expected } => format!(
                "适配器 {adapter} 的命令 {command} 是相对路径，按 Zed 语义指 {}{}；由扩展自己下载，本版宿主不支持，可用 --adapter-path 直接指定",
                expected.display(),
                not_executable_note(&expected)
            ),
            CommandProblem::AbsoluteMissing { command } => {
                format!("适配器 {adapter} 的命令 {command} 不存在")
            }
            CommandProblem::NotOnPath { command } => format!(
                "适配器 {adapter} 的命令 {command} 不在 PATH，请先安装 {command} 再重试"
            ),
        };
        HostError::DapUnavailable { message }
    })
}

fn parse_json(field: &str, raw: &str) -> Result<Value, HostError> {
    serde_json::from_str(raw).map_err(|err| HostError::Wasm {
        message: format!("{field} is not valid JSON: {err}"),
    })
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
    let wasm = std::fs::read(wasm_path).map_err(|err| HostError::Wasm {
        message: format!("读取 {} 失败: {err}", wasm_path.display()),
    })?;
    let engine = engine()?;
    let component = load_component(engine, wasm_path, &wasm)?;
    let ty = component.component_type();
    Ok(ty
        .imports(engine)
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

/// 扩展声明的 LSP 二进制 → 本机可执行文件的绝对路径。`check` / `preflight` / `plugin list` /
/// `plugin install` 共用这一份解析，免得两条命令一个说「有」一个说「没有」。缺了回 `LspMissing`。
pub fn ensure_lsp_available(binary: &str, install_dir: &Path) -> Result<String, HostError> {
    resolve_command(binary, install_dir, None).map_err(lsp_missing)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aot_cache_dir_follows_data_dir_layout() {
        assert_eq!(
            aot_cache_dir(Path::new("/data/extensions/toml/1.0.0/extension.wasm")),
            Some(PathBuf::from("/data/cache/components"))
        );
        // 不在 `<data_dir>/extensions/<id>/<version>/` 下的 wasm（测试夹具、外来文件）不缓存。
        assert_eq!(aot_cache_dir(Path::new("/tmp/foo/extension.wasm")), None);
        assert_eq!(
            aot_cache_dir(Path::new("/data/extensions/toml/extension.wasm")),
            None
        );
    }

    #[test]
    fn aot_cache_key_is_content_addressed() {
        let first = aot_cache_key(b"\0asm-one");
        assert_eq!(first.len(), 64);
        assert!(first.bytes().all(|byte| byte.is_ascii_hexdigit()));
        assert_eq!(
            first,
            aot_cache_key(b"\0asm-one"),
            "同样的内容要命中同一个文件"
        );
        assert_ne!(
            first,
            aot_cache_key(b"\0asm-two"),
            "内容变了就不能复用旧 cwasm"
        );
    }

    #[test]
    fn epoch_ticks_at_least_one() {
        assert_eq!(epoch_ticks(Duration::from_secs(5)), 500);
        assert_eq!(epoch_ticks(Duration::from_millis(10)), 1);
        assert_eq!(epoch_ticks(Duration::ZERO), 1);
    }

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
        let empty = std::env::temp_dir();
        let err =
            resolve_dap_command("netcoredbg", "zedext-definitely-missing-dap", &empty).unwrap_err();
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("zedext-definitely-missing-dap") && message.contains("PATH")),
            "期望 dap_unavailable 并带上命令名，实际 {err:?}"
        );
        let err = resolve_dap_command("x", "/nonexistent/netcoredbg", &empty).unwrap_err();
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("/nonexistent/netcoredbg")),
            "绝对路径不存在也要说清路径，实际 {err:?}"
        );
    }

    #[test]
    fn dap_relative_command_uses_extension_dir_too() {
        let dir = std::env::temp_dir().join(format!("zedext-daprel-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write_script(&dir.join("bin/fake-adapter"));
        assert_eq!(
            resolve_dap_command("fake-adapter", "bin/fake-adapter", &dir)
                .expect("相对路径按安装目录解析"),
            dir.join("bin/fake-adapter").to_string_lossy()
        );
        let err = resolve_dap_command("fake-adapter", "bin/missing-adapter", &dir).unwrap_err();
        assert!(
            matches!(&err, HostError::DapUnavailable { message } if message.contains("相对路径") && message.contains("--adapter-path")),
            "相对路径缺失要说清来由与出路，实际 {err:?}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn extension_dir_is_preopened_relative_and_absolute() {
        let dir = std::env::temp_dir().join(format!("zedext-preopen-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let absolute = dir.canonicalize().unwrap();

        let preopens = preopen_dirs(&dir);
        assert_eq!(
            preopens.len(),
            2,
            "Zed 挂两条：`.` 与扩展目录绝对路径，实际 {preopens:?}"
        );
        assert_eq!(preopens[0], (absolute.clone(), ".".to_string()));
        assert_eq!(
            preopens[1],
            (absolute.clone(), absolute.to_string_lossy().into_owned()),
            "第二条要挂在扩展目录的绝对路径上"
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn inherited_env_skips_pwd_and_non_utf8() {
        use std::os::unix::ffi::OsStringExt;

        let vars = vec![
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
            (OsString::from("PWD"), OsString::from("/home/someone")),
            (
                OsString::from_vec(b"\xff\xfe_bad".to_vec()),
                OsString::from("1"),
            ),
            (
                OsString::from("BAD_VALUE"),
                OsString::from_vec(b"\xff".to_vec()),
            ),
        ];
        assert_eq!(
            inherited_env(vars),
            vec![("PATH".to_string(), "/usr/bin:/bin".to_string())],
            "只保留 UTF-8 且不是 PWD 的变量"
        );
    }

    #[test]
    fn preopen_falls_back_to_dot_when_dir_is_missing() {
        // 扩展目录解析不出来时（例如已被删掉），只挂 `.` 一条，别让解析整个失败。
        let missing = Path::new("zedext-definitely-missing-ext-dir");
        assert_eq!(
            preopen_dirs(missing),
            vec![(missing.to_path_buf(), ".".to_string())]
        );
    }

    /// 造一个临时目录里的可执行脚本（权限 0755）。
    fn write_script(path: &Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
    }

    #[test]
    fn relative_command_resolves_against_extension_dir() {
        let dir = std::env::temp_dir().join(format!("zedext-relcmd-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write_script(&dir.join("bin/fake-lsp"));
        // 空 PATH，避免本机恰好装了同名二进制时结论漂移。
        let no_path = OsString::new();
        let resolved = resolve_command("bin/fake-lsp", &dir, Some(&no_path))
            .expect("扩展目录里的相对命令要解析成功");
        assert_eq!(resolved, dir.join("bin/fake-lsp").to_string_lossy());
        assert!(Path::new(&resolved).is_absolute(), "返回的必须是绝对路径");

        // 没有执行位不算可用（Unix 上）。
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let path = dir.join("bin/fake-lsp");
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
            let problem = resolve_command("bin/fake-lsp", &dir, Some(&no_path)).unwrap_err();
            assert!(matches!(
                problem,
                CommandProblem::RelativeInExtension { .. }
            ));
            // 文件就在那儿、只是没执行位：文案要直接说怎么补。
            let HostError::LspMissing { hint, .. } = lsp_missing(problem) else {
                panic!("期望 lsp_missing");
            };
            assert!(hint.contains("没有执行位"), "{hint}");
            assert!(hint.contains("chmod +x"), "{hint}");
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }

        // 扩展目录里没有时，hint 要指路：不许把相对路径当二进制名念。
        std::fs::remove_file(dir.join("bin/fake-lsp")).unwrap();
        let err = resolve_command("bin/fake-lsp", &dir, Some(&no_path))
            .map_err(lsp_missing)
            .unwrap_err();
        match err {
            HostError::LspMissing { binary, hint } => {
                assert_eq!(binary, "bin/fake-lsp");
                assert!(hint.contains("相对路径"), "{hint}");
                assert!(hint.contains("github / download-file"), "{hint}");
                assert!(hint.contains("--lsp"), "{hint}");
                assert!(!hint.contains("请安装 bin/fake-lsp"), "{hint}");
            }
            other => panic!("期望 lsp_missing，实际 {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn relative_command_falls_back_to_path_by_basename() {
        let dir = std::env::temp_dir().join(format!("zedext-relpath-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write_script(&dir.join("fake-lsp"));
        // 注入 PATH 而不改进程全局环境：`cargo test` 并行跑，`std::env::set_var` 会让
        // 别的测试读到半截 PATH。
        let path_var = dir.clone().into_os_string();
        let resolved = resolve_command(
            "bin/fake-lsp",
            &dir.join("no-such-extension-dir"),
            Some(&path_var),
        )
        .expect("扩展目录没有时按 basename 回退 PATH");
        assert_eq!(resolved, dir.join("fake-lsp").to_string_lossy());
        assert!(
            Path::new(&resolved).is_absolute(),
            "回退命中也要绝对路径: {resolved}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn absolute_command_is_passed_through_unchanged() {
        let dir = std::env::temp_dir().join(format!("zedext-abscmd-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        write_script(&dir.join("fake-lsp"));
        let command = dir.join("fake-lsp");
        assert_eq!(
            resolve_command(&command.to_string_lossy(), Path::new("/nowhere"), None)
                .expect("绝对路径原样透传"),
            command.to_string_lossy()
        );
        let problem = resolve_command("/nowhere/fake-lsp", &dir, None).unwrap_err();
        assert!(matches!(problem, CommandProblem::AbsoluteMissing { .. }));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ensure_lsp_available_hands_back_the_resolved_path() {
        let dir = std::env::temp_dir().join(format!("zedext-ensure-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let install_dir = dir.join("extensions/demo/0.1.0");
        std::fs::create_dir_all(&install_dir).expect("建扩展目录");
        let binary = install_dir.join("demo-ls");
        write_script(&binary);
        // `plugin list` 的 `本机` 列直接用它，所以必须回可执行文件的绝对路径。
        assert_eq!(
            ensure_lsp_available("demo-ls", &install_dir).expect("扩展目录里有就该解析到"),
            binary.to_string_lossy()
        );
        let err = ensure_lsp_available("demo-missing-ls", &install_dir).unwrap_err();
        assert!(matches!(err, HostError::LspMissing { .. }), "{err:?}");
        let _ = std::fs::remove_dir_all(&dir);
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
