use std::io::Read;
use std::time::Duration;

use anyhow::{Context, Result};
use sha2::{Digest, Sha256};

/// 官方扩展下载入口（`GET` 返回 tar.gz）。
pub const DOWNLOAD_BASE_URL: &str = "https://api.zed.dev/extensions";

pub fn download_url(id: &str) -> String {
    format!("{DOWNLOAD_BASE_URL}/{id}/download")
}

/// 下载扩展归档到内存。网络错误、非 2xx、超时都变成 `Err`。
pub fn fetch_archive(id: &str, timeout: Duration) -> Result<Vec<u8>> {
    let url = download_url(id);
    let response = ureq::get(&url)
        .timeout(timeout)
        .call()
        .with_context(|| format!("GET {url} 失败"))?;
    let mut bytes = Vec::new();
    response
        .into_reader()
        .read_to_end(&mut bytes)
        .with_context(|| format!("读取 {url} 响应失败"))?;
    if bytes.is_empty() {
        anyhow::bail!("{url} 返回空响应");
    }
    Ok(bytes)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// 大小写不敏感比较；`expected` 为空一律视为不匹配（调用方在此之前处理空值）。
pub fn verify_sha256(bytes: &[u8], expected: &str) -> bool {
    !expected.is_empty() && sha256_hex(bytes).eq_ignore_ascii_case(expected)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_known_vector() {
        // sha256("") 的公开标准值
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"hello"),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        );
    }

    #[test]
    fn verify_sha256_is_case_insensitive_and_rejects_empty() {
        let data = b"hello";
        let upper = sha256_hex(data).to_uppercase();
        assert!(verify_sha256(data, &upper));
        assert!(!verify_sha256(data, "deadbeef"));
        assert!(!verify_sha256(data, ""));
    }

    #[test]
    fn download_url_uses_official_endpoint() {
        assert_eq!(
            download_url("emmylua"),
            "https://api.zed.dev/extensions/emmylua/download"
        );
    }
}
