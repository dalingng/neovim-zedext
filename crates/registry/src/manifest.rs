//! 已解包扩展自带的 manifest：`extension.toml` 与 `languages/*/config.toml`。
//!
//! 只读 `<data_dir>/extensions/<id>/<version>/` 下的本地文件，不联网。字段子集与 Zed
//! `crates/extension/src/extension_manifest.rs` 对齐（`[lib]`、`[language_servers.*]`
//! 的 `language`/`languages`/`opt_in_languages`、`debug_adapters`、`snippets`）。

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::Deserialize;

/// 扩展包自带的 `extension.toml`；用不到的字段一律忽略。
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ExtensionManifest {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub lib: LibManifest,
    /// 语言配置目录，如 `languages/toml`。
    #[serde(default)]
    pub languages: Vec<String>,
    #[serde(default)]
    pub language_servers: BTreeMap<String, LanguageServerManifest>,
    #[serde(default)]
    pub debug_adapters: BTreeMap<String, toml::Value>,
    #[serde(default)]
    pub snippets: Option<SnippetsManifest>,
}

/// `[lib]`：`kind`（Rust 或空）与 wasm ABI `version`。
#[derive(Debug, Clone, Default, Deserialize)]
pub struct LibManifest {
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
}

/// `[language_servers.<name>]`。`language` 是 Zed 的旧字段，与 `languages` 二选一。
#[derive(Debug, Clone, Default, Deserialize)]
pub struct LanguageServerManifest {
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub languages: Vec<String>,
    /// 列在这里的语言默认不启用该 server，要用户显式 opt-in。
    #[serde(default)]
    pub opt_in_languages: Vec<String>,
}

/// `snippets` 可以是单个路径，也可以是路径数组。
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum SnippetsManifest {
    Single(String),
    Multiple(Vec<String>),
}

impl SnippetsManifest {
    pub fn paths(&self) -> Vec<&str> {
        match self {
            Self::Single(path) => vec![path.as_str()],
            Self::Multiple(paths) => paths.iter().map(String::as_str).collect(),
        }
    }
}

/// `languages/<name>/config.toml` 里我们关心的字段。
#[derive(Debug, Clone, Default, Deserialize)]
pub struct LanguageConfig {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub grammar: Option<String>,
    #[serde(default)]
    pub path_suffixes: Vec<String>,
    #[serde(default)]
    pub line_comments: Vec<String>,
}

/// 一个语言目录的读取结果：成功带配置，失败带原因（不中断其它目录）。
#[derive(Debug, Clone)]
pub struct LanguageConfigEntry {
    pub dir: String,
    pub config: Result<LanguageConfig, String>,
}

impl ExtensionManifest {
    /// 从安装目录读 `extension.toml`。
    pub fn load(install_dir: &Path) -> Result<Self> {
        let path = install_dir.join("extension.toml");
        let text = std::fs::read_to_string(&path)
            .with_context(|| format!("读取 {} 失败", path.display()))?;
        toml::from_str(&text).with_context(|| format!("解析 {} 失败", path.display()))
    }

    /// 扩展声明的 wasm ABI（`[lib] version`）；纯语法扩展没有。
    pub fn abi(&self) -> Option<&str> {
        self.lib.version.as_deref()
    }

    /// 默认语言服务器：表里第一个 `opt_in_languages` 为空的（表是 BTreeMap，即字典序）。
    /// 全部都要 opt-in 时返回 `None`，由调用方给出明确文案。
    pub fn default_server(&self) -> Option<&str> {
        self.language_servers
            .iter()
            .find(|(_, server)| server.opt_in_languages.is_empty())
            .map(|(name, _)| name.as_str())
    }

    /// 逐个读 `languages/*/config.toml`；目录不存在也算一条失败记录。
    pub fn language_configs(&self, install_dir: &Path) -> Vec<LanguageConfigEntry> {
        self.languages
            .iter()
            .map(|dir| {
                let path = install_dir.join(dir).join("config.toml");
                let config = std::fs::read_to_string(&path)
                    .map_err(|err| format!("读取 {} 失败: {err}", path.display()))
                    .and_then(|text| {
                        toml::from_str::<LanguageConfig>(&text)
                            .map_err(|err| format!("解析 {} 失败: {err}", path.display()))
                    });
                LanguageConfigEntry {
                    dir: dir.clone(),
                    config,
                }
            })
            .collect()
    }

    /// 声明了的 snippets 文件（相对安装目录）。
    pub fn snippet_paths(&self) -> Vec<&str> {
        self.snippets
            .as_ref()
            .map(SnippetsManifest::paths)
            .unwrap_or_default()
    }

    /// 默认 server 要的 LSP 二进制名。
    ///
    /// `extension.toml` 里没有二进制字段，社区惯例是 `[language_servers.<name>]` 的键就用
    /// 二进制名（`csharp-ls` / `taplo` / `ocamllsp`）。但这个键也可能就是个语言名
    /// （neocmake 的键是 `cmake`、要装的却是 `neocmakelsp`），所以键与它声明的语言同名
    /// 时返回 `None`——此时只有跑解析（`check` / `resolve`）才拿得到真名字。
    pub fn default_binary(&self) -> Option<&str> {
        let name = self.default_server()?;
        let server = self.language_servers.get(name)?;
        let mut served = server.languages.clone();
        if let Some(language) = &server.language {
            served.push(language.clone());
        }
        if served
            .iter()
            .any(|language| language.eq_ignore_ascii_case(name))
        {
            return None;
        }
        Some(name)
    }

    /// 语言服务器名（字典序），供 preflight 报告与排障。
    pub fn server_names(&self) -> Vec<&str> {
        self.language_servers.keys().map(String::as_str).collect()
    }
}

/// `<data_dir>/extensions/<id>/<version>/`；版本号由调用方决定。
pub fn install_dir(data_dir: &Path, id: &str, version: &str) -> PathBuf {
    data_dir.join("extensions").join(id).join(version)
}

/// `<data_dir>/extensions/<id>/` 下已装版本里最新的一个：按数字段比较，
/// 同 id 的 `0.10.0` 要排在 `0.9.0` 后面。
pub fn latest_installed_version(data_dir: &Path, id: &str) -> Option<String> {
    let id_dir = data_dir.join("extensions").join(id);
    let mut versions: Vec<String> = std::fs::read_dir(id_dir)
        .ok()?
        .flatten()
        .filter(|entry| entry.path().is_dir())
        .filter_map(|entry| entry.file_name().to_str().map(str::to_owned))
        .filter(|name| !name.starts_with('.'))
        .collect();
    versions.sort_by_key(|version| version_key(version));
    versions.pop()
}

/// 数字段比较键；`1.2.3` → `[1, 2, 3]`，非数字段按 0 记（保证可排序且不 panic）。
fn version_key(version: &str) -> Vec<u64> {
    version
        .split(['.', '-', '+'])
        .map(|part| part.parse::<u64>().unwrap_or(0))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("zedext-manifest-{name}-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// ① 有 server 且无 opt_in：默认取它，语言配置可读。
    #[test]
    fn default_binary_is_the_server_key_unless_it_names_a_language() {
        let dir = fixture("binary");
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "demo"
version = "0.3.0"

[lib]
version = "0.7.0"

[language_servers.csharp-ls]
language = "CSharp"
languages = []
"#,
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.default_binary(), Some("csharp-ls"));

        // 键就是语言名（neocmake 那种）时不可当二进制名，交给 `plugin check` 解析。
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "demo"
version = "0.3.1"

[lib]
version = "0.7.0"

[language_servers.cmake]
language = "CMake"
languages = []
"#,
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.default_binary(), None);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn picks_first_server_without_opt_in() {
        let dir = fixture("plain");
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "demo"
name = "Demo"
version = "0.2.0"
languages = ["languages/demo"]

[lib]
kind = "Rust"
version = "0.7.0"

[language_servers.demo-ls]
languages = ["Demo"]

[language_servers.other-ls]
languages = ["Other"]
"#,
        )
        .unwrap();
        std::fs::create_dir_all(dir.join("languages/demo")).unwrap();
        std::fs::write(
            dir.join("languages/demo/config.toml"),
            r##"
name = "Demo"
grammar = "demo"
path_suffixes = ["demo", "demo2"]
line_comments = ["# "]
"##,
        )
        .unwrap();

        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.abi(), Some("0.7.0"));
        assert_eq!(manifest.default_server(), Some("demo-ls"));
        assert_eq!(manifest.server_names(), vec!["demo-ls", "other-ls"]);
        let configs = manifest.language_configs(&dir);
        assert_eq!(configs.len(), 1);
        let config = configs[0].config.as_ref().unwrap();
        assert_eq!(config.name.as_deref(), Some("Demo"));
        assert_eq!(config.grammar.as_deref(), Some("demo"));
        assert_eq!(config.path_suffixes, vec!["demo", "demo2"]);
        assert_eq!(config.line_comments, vec!["# "]);
        std::fs::remove_dir_all(&dir).ok();
    }

    /// ② 只有 opt_in server：默认取不到，调用方给文案。
    #[test]
    fn skips_opt_in_servers() {
        let dir = fixture("optin");
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "demo"
version = "0.1.0"

[language_servers.tailwind-ls]
languages = ["Demo"]
opt_in_languages = ["Demo"]

[language_servers.rust-ls]
languages = ["Rust"]
opt_in_languages = ["Rust"]
"#,
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.default_server(), None);
        assert_eq!(manifest.server_names(), vec!["rust-ls", "tailwind-ls"]);
        std::fs::remove_dir_all(&dir).ok();
    }

    /// ③ 无 wasm lib 的纯语法扩展：有语言配置、无 server、无 ABI。
    #[test]
    fn pure_syntax_extension_has_languages_and_no_lib() {
        let dir = fixture("syntax");
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "sql"
name = "SQL"
version = "0.0.1"
languages = ["languages/sql"]
"#,
        )
        .unwrap();
        std::fs::create_dir_all(dir.join("languages/sql")).unwrap();
        std::fs::write(
            dir.join("languages/sql/config.toml"),
            "name = \"SQL\"\ngrammar = \"sql\"\npath_suffixes = [\"sql\"]\n",
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.abi(), None);
        assert_eq!(manifest.default_server(), None);
        assert!(manifest.language_servers.is_empty());
        assert_eq!(
            manifest.language_configs(&dir)[0]
                .config
                .as_ref()
                .unwrap()
                .name
                .as_deref(),
            Some("SQL")
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn reads_legacy_language_field_and_debug_adapters_and_snippets() {
        let dir = fixture("legacy");
        std::fs::write(
            dir.join("extension.toml"),
            r#"
id = "demo"
version = "0.3.0"
snippets = ["snippets/a.json", "snippets/b.json"]

[language_servers.legacy-ls]
language = "CSharp"
languages = []

[debug_adapters.netcoredbg]
"#,
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        let server = &manifest.language_servers["legacy-ls"];
        assert_eq!(server.language.as_deref(), Some("CSharp"));
        assert!(server.languages.is_empty());
        assert_eq!(manifest.default_server(), Some("legacy-ls"));
        assert_eq!(
            manifest.debug_adapters.keys().collect::<Vec<_>>(),
            vec!["netcoredbg"]
        );
        assert_eq!(
            manifest.snippet_paths(),
            vec!["snippets/a.json", "snippets/b.json"]
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn single_snippet_path_is_accepted() {
        let dir = fixture("snippet");
        std::fs::write(
            dir.join("extension.toml"),
            "id = \"demo\"\nversion = \"0.1.0\"\nsnippets = \"snippets.json\"\n",
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        assert_eq!(manifest.snippet_paths(), vec!["snippets.json"]);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn reports_unreadable_language_config() {
        let dir = fixture("broken");
        std::fs::write(
            dir.join("extension.toml"),
            "id = \"demo\"\nversion = \"0.1.0\"\nlanguages = [\"languages/missing\"]\n",
        )
        .unwrap();
        let manifest = ExtensionManifest::load(&dir).unwrap();
        let entry = &manifest.language_configs(&dir)[0];
        assert!(entry.config.is_err(), "目录不存在要报错而不是静默");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn latest_version_sorts_numerically() {
        let dir = fixture("versions");
        for version in ["0.9.0", "0.10.0", "0.2.0"] {
            std::fs::create_dir_all(dir.join("extensions/demo").join(version)).unwrap();
        }
        assert_eq!(
            latest_installed_version(&dir, "demo").as_deref(),
            Some("0.10.0")
        );
        assert_eq!(latest_installed_version(&dir, "missing"), None);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn install_dir_is_data_dir_id_version() {
        assert_eq!(
            install_dir(Path::new("/data"), "demo", "1.2.3"),
            Path::new("/data/extensions/demo/1.2.3")
        );
    }
}
