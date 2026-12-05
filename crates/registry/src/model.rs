use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// 编译期嵌入的仓库根 `support.toml`。
pub const SUPPORT_TOML: &str = include_str!("../../../support.toml");

/// 白名单根结构。
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct SupportList {
    #[serde(default)]
    pub extension: Vec<Extension>,
}

/// 白名单中的一条扩展记录。
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Extension {
    pub id: String,
    pub name: String,
    /// 我们测过的扩展版本，也是安装目录名。
    pub version: String,
    /// wasm 自定义段 `zed:api-version` 声明的主版本。
    pub abi: String,
    #[serde(default)]
    pub archive_sha256: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub capabilities: Vec<String>,
    #[serde(default)]
    pub language_servers: Vec<String>,
    #[serde(default)]
    pub needs_lsp_binary: Option<String>,
    #[serde(default)]
    pub known_limits: Vec<String>,
    #[serde(default)]
    pub host_imports: Vec<String>,
    /// Zed language name -> Neovim filetype。
    #[serde(default)]
    pub filetypes: BTreeMap<String, String>,
}

impl SupportList {
    pub fn parse(src: &str) -> Result<Self, toml::de::Error> {
        toml::from_str(src)
    }

    pub fn embedded() -> Result<Self, toml::de::Error> {
        Self::parse(SUPPORT_TOML)
    }

    pub fn find(&self, id: &str) -> Option<&Extension> {
        self.extension.iter().find(|ext| ext.id == id)
    }
}

impl Extension {
    /// 去重后的 Neovim filetype 列表，供 `vim.lsp.config` 使用。
    pub fn filetypes(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for ft in self.filetypes.values() {
            if !out.contains(ft) {
                out.push(ft.clone());
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"
[[extension]]
id = "demo"
name = "Demo"
version = "1.2.3"
abi = "0.8.0"
archive_sha256 = "abc"
status = "pending"
capabilities = ["lsp"]
language_servers = ["demo-ls"]
needs_lsp_binary = "demo_ls"
known_limits = ["x"]
host_imports = ["worktree.which"]

[extension.filetypes]
Demo = "demo"
Other = "demo"
"#;

    #[test]
    fn parses_extension_entries() {
        let list = SupportList::parse(SAMPLE).unwrap();
        assert_eq!(list.extension.len(), 1);
        let ext = &list.extension[0];
        assert_eq!(ext.id, "demo");
        assert_eq!(ext.version, "1.2.3");
        assert_eq!(ext.status, "pending");
        assert_eq!(ext.filetypes(), vec!["demo".to_string()]);
        assert_eq!(ext.needs_lsp_binary.as_deref(), Some("demo_ls"));
    }

    #[test]
    fn embedded_support_toml_is_valid_and_seeded() {
        let list = SupportList::embedded().unwrap();
        assert!(list.find("emmylua").is_some());
        assert!(list.find("zig").is_some());
        for ext in &list.extension {
            // pending = 待准入；supported = 已用真 LSP 验过；rejected = 已测但不兼容（负例样本）。
            assert!(
                ext.status == "pending" || ext.status == "supported" || ext.status == "rejected",
                "{} 的状态必须是 pending、supported 或 rejected，实际 {}",
                ext.id,
                ext.status
            );
            // 宣称 supported 必须有可复现的归档校验和，否则别人装不到同一份字节。
            assert!(
                ext.status != "supported" || !ext.archive_sha256.is_empty(),
                "{} 已标 supported 却没有 archive_sha256",
                ext.id
            );
            assert!(
                ext.archive_sha256.is_empty()
                    || (ext.archive_sha256.len() == 64
                        && ext.archive_sha256.chars().all(|c| c.is_ascii_hexdigit())),
                "{} 的 sha256 必须是 64 位十六进制或留空",
                ext.id
            );
        }
    }

    #[test]
    fn missing_optional_fields_default() {
        let list = SupportList::parse(
            r#"
[[extension]]
id = "min"
name = "Min"
version = "0.0.0"
abi = "0.8.0"
"#,
        )
        .unwrap();
        let ext = &list.extension[0];
        assert!(ext.archive_sha256.is_empty());
        assert!(ext.filetypes().is_empty());
        assert_eq!(ext.status, "");
    }
}
