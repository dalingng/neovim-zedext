//! WASM 宿主接口。阶段 1 只落地 trait、错误码与 JSON schema；
//! 真实 wasmtime 宿主等取证卡的 import 清单回来再实现（不在本卡范围）。

use std::collections::BTreeMap;
use std::fmt;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// 一次解析所需的上下文。`host` 不依赖 `registry`，扩展元数据由 CLI 提供。
#[derive(Debug, Clone)]
pub struct ResolveRequest<'a> {
    pub id: &'a str,
    /// 已解包的 `extension.wasm` 路径。
    pub wasm_path: &'a Path,
    /// Neovim 传进来的项目根（`language-server-command` 需要）。
    pub worktree_root: &'a Path,
    pub data_dir: &'a Path,
}

/// 宿主给 Lua 侧的结构化结果，字段即 JSON schema。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedConfig {
    pub id: String,
    /// 可直接用于 `vim.lsp.config().cmd` 的完整命令行。
    pub command: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub init_options: Option<Value>,
    #[serde(default)]
    pub settings: Option<Value>,
}

/// 宿主层失败，CLI 负责映射退出码与 JSON。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostError {
    /// 宿主未实现（阶段 1 的 `UnsupportedHost`）。
    NotImplemented,
    /// wasm 声明的 `zed:api-version` 不在白名单支持范围。
    UnsupportedAbi { got: String, supported: Vec<String> },
    /// 扩展要求第一版不实现的宿主 import（如 `download_file`）。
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
            Self::NotImplemented => json!({ "error": "host_not_implemented" }),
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
            Self::NotImplemented => f.write_str("host_not_implemented"),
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

/// 宿主抽象：真实 wasmtime 实现将来替换它，CLI 无需改动。
pub trait Host {
    fn resolve(&self, request: &ResolveRequest<'_>) -> Result<ResolvedConfig, HostError>;
}

/// 阶段 1 的桩：明确报告未实现，绝不伪造 resolved 结果。
#[derive(Debug, Default, Clone, Copy)]
pub struct UnsupportedHost;

impl UnsupportedHost {
    pub fn new() -> Self {
        Self
    }
}

impl Host for UnsupportedHost {
    fn resolve(&self, _request: &ResolveRequest<'_>) -> Result<ResolvedConfig, HostError> {
        Err(HostError::NotImplemented)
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

#[cfg(test)]
mod tests {
    use super::*;

    fn request<'a>(id: &'a str) -> ResolveRequest<'a> {
        ResolveRequest {
            id,
            wasm_path: Path::new("/tmp/demo/extension.wasm"),
            worktree_root: Path::new("/tmp"),
            data_dir: Path::new("/tmp/data"),
        }
    }

    #[test]
    fn unsupported_host_reports_not_implemented() {
        let err = UnsupportedHost.resolve(&request("emmylua")).unwrap_err();
        assert_eq!(err, HostError::NotImplemented);
    }

    #[test]
    fn error_json_schema_is_stable() {
        assert_eq!(
            HostError::NotImplemented.to_json(),
            json!({ "error": "host_not_implemented" })
        );
        assert_eq!(
            HostError::UnsupportedAbi {
                got: "0.9.0".into(),
                supported: vec!["0.8.0".into()],
            }
            .to_json(),
            json!({ "error": "unsupported_abi", "got": "0.9.0", "supported": ["0.8.0"] })
        );
        assert_eq!(
            HostError::RequiresDownload {
                import: "download_file".into(),
            }
            .to_json(),
            json!({ "error": "requires_download", "import": "download_file" })
        );
        assert_eq!(
            HostError::LspMissing {
                binary: "zls".into(),
                hint: "请安装 zls 后重试".into(),
            }
            .to_json(),
            json!({ "error": "lsp_missing", "binary": "zls", "hint": "请安装 zls 后重试" })
        );
    }

    #[test]
    fn resolved_config_roundtrips() {
        let config = ResolvedConfig {
            id: "demo".into(),
            command: vec!["demo_ls".into(), "--stdio".into()],
            env: BTreeMap::from([("DEMO".into(), "1".into())]),
            init_options: Some(json!({ "a": 1 })),
            settings: None,
        };
        let json = serde_json::to_string(&config).unwrap();
        let back: ResolvedConfig = serde_json::from_str(&json).unwrap();
        assert_eq!(back, config);
        assert_eq!(back.command, ["demo_ls", "--stdio"]);
    }

    #[test]
    fn installed_wasm_path_layout() {
        assert_eq!(
            installed_wasm_path(Path::new("/data"), "emmylua", "0.21.0"),
            Path::new("/data/extensions/emmylua/0.21.0/extension.wasm")
        );
    }
}
