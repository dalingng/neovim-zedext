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
    /// 白名单里的扩展版本（写进结果，便于排查）。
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

/// 宿主层失败，CLI 负责映射退出码与 JSON。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostError {
    /// wasm 声明的 `zed:api-version` 不在支持范围。
    UnsupportedAbi { got: String, supported: Vec<String> },
    /// 扩展要求第一版不实现的宿主 import（如 `download-file`）。
    RequiresDownload { import: String },
    /// LSP 二进制不在 PATH。
    LspMissing { binary: String, hint: String },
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
            Self::Wasm { message } => write!(f, "host_failed: {message}"),
        }
    }
}

impl std::error::Error for HostError {}

/// 宿主抽象：CLI 只依赖它，测试可替换。
pub trait Host {
    fn resolve(&self, request: &ResolveRequest<'_>) -> Result<ResolvedConfig, HostError>;
}

/// ABI 支持范围（`support.toml` 与错误信息共用这一处）。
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
    let wasm = std::fs::read(request.wasm_path).map_err(|err| HostError::Wasm {
        message: format!("cannot read {}: {err}", request.wasm_path.display()),
    })?;
    let abi = abi::read_abi_version(&wasm).map_err(|err| HostError::Wasm {
        message: format!("{}: {err}", request.wasm_path.display()),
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
        wasmtime::component::Component::from_file(&engine, request.wasm_path).map_err(|err| {
            HostError::Wasm {
                message: format!("component: {err:#}"),
            }
        })?;

    let mut wasi = WasiCtxBuilder::new();
    // 扩展要读 shell 环境（`worktree.shell-env` 之外，有些扩展直接看 WASI 环境）。
    wasi.inherit_env();
    if let Some(ext_dir) = request.wasm_path.parent() {
        // Zed 会设 PWD 指向扩展目录，有些扩展（如 zig）在 init 里读它，缺了就 panic。
        wasi.env("PWD", ext_dir.to_string_lossy().as_ref());
        wasi.env("RUST_BACKTRACE", "full");
        // 扩展目录只读挂载；失败不致命（扩展很少直接读文件）。
        let _ = wasi.preopened_dir(ext_dir, ".", wasmtime_wasi::FsPerms::ReadOnly);
    }
    let wasi = wasi.build();

    let state = HostState::new(
        request.worktree_root.to_path_buf(),
        wasi,
        None,
        request.settings.clone(),
    );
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
