//! 市场目录（`api.zed.dev/extensions`）的抓取与本地缓存。
//!
//! 目录一次返回 1000 条（`max_schema_version=1`），缓存到 `<data_dir>/catalog.json`，
//! 默认 24 h 内不重复拉网；网络失败时调用方可以退回旧缓存。

use std::io::Read;
use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

/// 市场目录入口；`max_schema_version=1` 只要 manifest schema v1 的扩展。
pub const CATALOG_URL: &str = "https://api.zed.dev/extensions?max_schema_version=1";

/// 缓存文件名（放在 `<data_dir>` 下）。
pub const CACHE_FILE: &str = "catalog.json";

/// 缓存有效期：24 h。
pub const CACHE_TTL_SECS: u64 = 24 * 60 * 60;

/// 市场目录里的一条扩展（只留我们用到的字段）。
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CatalogEntry {
    pub id: String,
    pub name: String,
    pub version: String,
    /// wasm ABI 版本；纯语法扩展是 `null`。
    #[serde(default)]
    pub wasm_api_version: Option<String>,
    /// 如 `["languages", "grammars", "language-servers"]`。
    #[serde(default)]
    pub provides: Vec<String>,
    #[serde(default)]
    pub download_count: Option<u64>,
    #[serde(default)]
    pub published_at: Option<String>,
}

#[derive(Debug, Deserialize)]
struct CatalogResponse {
    data: Vec<CatalogEntry>,
}

/// 缓存文件形状：抓取时间 + 原始条目。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CatalogCache {
    pub fetched_at: u64,
    pub data: Vec<CatalogEntry>,
}

/// 抓一次完整目录。`timeout` 是整次请求的预算。
pub fn fetch(timeout: Duration) -> Result<Vec<CatalogEntry>> {
    let response = ureq::get(CATALOG_URL)
        .timeout(timeout)
        .call()
        .with_context(|| format!("GET {CATALOG_URL} 失败"))?;
    let mut body = Vec::new();
    response
        .into_reader()
        .read_to_end(&mut body)
        .context("读取市场目录响应失败")?;
    let parsed: CatalogResponse =
        serde_json::from_slice(&body).context("市场目录响应不是合法 JSON")?;
    if parsed.data.is_empty() {
        anyhow::bail!("市场目录返回 0 条");
    }
    Ok(parsed.data)
}

/// 读缓存；文件缺失或损坏都返回 `None`（缓存坏了不算错误，重新拉一次即可）。
pub fn read_cache(path: &Path) -> Option<CatalogCache> {
    let text = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&text).ok()
}

/// 写缓存；目录不存在时先建（`<data_dir>` 可能还没被安装过程创建）。
pub fn write_cache(path: &Path, entries: &[CatalogEntry]) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("创建缓存目录 {} 失败", parent.display()))?;
    }
    let cache = CatalogCache {
        fetched_at: now_secs(),
        data: entries.to_vec(),
    };
    let text = serde_json::to_string_pretty(&cache).context("序列化市场目录缓存失败")?;
    std::fs::write(path, text).with_context(|| format!("写 {} 失败", path.display()))
}

/// 缓存是否还在有效期内。
pub fn is_fresh(fetched_at: u64, now: u64) -> bool {
    now >= fetched_at && now - fetched_at < CACHE_TTL_SECS
}

/// 缓存年龄（小时，向下取整），用于「用了旧缓存」的提示。
pub fn age_hours(fetched_at: u64, now: u64) -> u64 {
    now.saturating_sub(fetched_at) / 3600
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str, provides: &[&str]) -> CatalogEntry {
        CatalogEntry {
            id: id.to_string(),
            name: id.to_uppercase(),
            version: "0.1.0".to_string(),
            wasm_api_version: Some("0.7.0".to_string()),
            provides: provides.iter().map(|item| item.to_string()).collect(),
            download_count: Some(1),
            published_at: None,
        }
    }

    #[test]
    fn cache_roundtrip_and_ttl() {
        let dir = std::env::temp_dir().join(format!("zedext-catalog-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        let path = dir.join(CACHE_FILE);
        let entries = vec![entry("sql", &["languages"])];
        write_cache(&path, &entries).unwrap();
        let cache = read_cache(&path).expect("刚写的缓存要能读回");
        assert_eq!(cache.data.len(), 1);
        assert_eq!(cache.data[0].id, "sql");
        let now = cache.fetched_at + 60;
        assert!(is_fresh(cache.fetched_at, now));
        assert!(!is_fresh(
            cache.fetched_at,
            cache.fetched_at + CACHE_TTL_SECS
        ));
        assert_eq!(age_hours(cache.fetched_at, cache.fetched_at + 3 * 3600), 3);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn broken_cache_reads_as_none() {
        let path =
            std::env::temp_dir().join(format!("zedext-catalog-bad-{}.json", std::process::id()));
        std::fs::write(&path, "{not json").unwrap();
        assert!(read_cache(&path).is_none());
        std::fs::remove_file(&path).ok();
        assert!(read_cache(Path::new("/nonexistent/catalog.json")).is_none());
    }

    #[test]
    fn cache_serializes_expected_fields() {
        let cache = CatalogCache {
            fetched_at: 42,
            data: vec![entry("sql", &["languages"])],
        };
        let value: serde_json::Value = serde_json::to_value(&cache).unwrap();
        assert_eq!(value["fetched_at"], 42);
        let item = &value["data"][0];
        for key in ["id", "name", "version", "wasm_api_version", "provides"] {
            assert!(item.get(key).is_some(), "缺 {key}: {item}");
        }
    }
}
