//! 从扩展 wasm 的自定义段 `zed:api-version` 读取它声明的 ABI 版本。
//!
//! Zed 在编译扩展时写入一个 6 字节的自定义段：major/minor/patch 各一个
//! 大端 `u16`。宿主必须按这个版本选择对应的 WIT 世界，因为组件模型的世界
//! 是静态类型化的，版本不匹配时实例化会直接失败（没有宽容降级）。

use std::fmt;

/// 扩展声明的 ABI 版本（语义化版本三元组）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct AbiVersion {
    pub major: u16,
    pub minor: u16,
    pub patch: u16,
}

impl AbiVersion {
    pub const fn new(major: u16, minor: u16, patch: u16) -> Self {
        Self {
            major,
            minor,
            patch,
        }
    }

    /// 是否落在 `[0.6.0, 0.7.0]` 这个我们实现了的世界里。
    pub fn is_supported_world(self) -> bool {
        self.major == 0 && (6..=7).contains(&self.minor)
    }

    pub fn parse(text: &str) -> Option<Self> {
        let mut parts = text.split('.');
        let major = parts.next()?.parse().ok()?;
        let minor = parts.next()?.parse().ok()?;
        let patch = parts.next()?.parse().ok()?;
        if parts.next().is_some() {
            return None;
        }
        Some(Self::new(major, minor, patch))
    }
}

impl fmt::Display for AbiVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)
    }
}

/// 解析失败的原因，全部是格式问题，不是版本问题。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AbiError {
    TooShort,
    BadMagic,
    BadSection,
    BadName,
    MissingSegment,
}

impl fmt::Display for AbiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self {
            Self::TooShort => "wasm 文件过短",
            Self::BadMagic => "不是 wasm 二进制（magic 不符）",
            Self::BadSection => "wasm 段长度非法",
            Self::BadName => "自定义段名非法",
            Self::MissingSegment => "缺少 zed:api-version 自定义段",
        };
        f.write_str(text)
    }
}

impl std::error::Error for AbiError {}

const ABI_SEGMENT_NAME: &str = "zed:api-version";

/// 读 wasm 里 `zed:api-version` 段声明的版本。
///
/// 扩展是组件模型二进制：自定义段不在顶层，而是嵌在 core module（section 1）
/// 或嵌套 component（section 4）里，所以必须递归下去。见 Zed 的
/// `crates/extension/src/extension.rs`（用 wasmparser 遍历所有 payload）。
pub fn read_abi_version(wasm: &[u8]) -> Result<AbiVersion, AbiError> {
    scan(wasm, 0)?.ok_or(AbiError::MissingSegment)
}

fn scan(wasm: &[u8], depth: usize) -> Result<Option<AbiVersion>, AbiError> {
    if wasm.len() < 8 {
        return Err(AbiError::TooShort);
    }
    if &wasm[0..4] != b"\0asm" {
        return Err(AbiError::BadMagic);
    }
    // 4..8 是 wasm 的格式版本（组件模型是 0x0d 0x00 0x01 0x00），与扩展 ABI 无关。
    let mut cursor = 8;
    while cursor < wasm.len() {
        let section_id = wasm[cursor];
        cursor += 1;
        let (size, used) = read_uleb(wasm, cursor).ok_or(AbiError::BadSection)?;
        cursor += used;
        let end = cursor
            .checked_add(usize::try_from(size).map_err(|_| AbiError::BadSection)?)
            .filter(|end| *end <= wasm.len())
            .ok_or(AbiError::BadSection)?;
        let payload = &wasm[cursor..end];
        match section_id {
            0 => {
                let (name_len, used) = read_uleb(payload, 0).ok_or(AbiError::BadName)?;
                let name_start = used;
                let name_end = name_start
                    .checked_add(usize::try_from(name_len).map_err(|_| AbiError::BadName)?)
                    .filter(|name_end| *name_end <= payload.len())
                    .ok_or(AbiError::BadName)?;
                let name = std::str::from_utf8(&payload[name_start..name_end])
                    .map_err(|_| AbiError::BadName)?;
                if name == ABI_SEGMENT_NAME {
                    let data = &payload[name_end..];
                    if data.len() != 6 {
                        return Err(AbiError::BadSection);
                    }
                    return Ok(Some(AbiVersion::new(
                        u16::from_be_bytes([data[0], data[1]]),
                        u16::from_be_bytes([data[2], data[3]]),
                        u16::from_be_bytes([data[4], data[5]]),
                    )));
                }
            }
            // 1 = core module，4 = 嵌套 component；两者都以 wasm magic 开头。
            1 | 4 if depth < 8 && payload.starts_with(b"\0asm") => {
                if let Some(version) = scan(payload, depth + 1)? {
                    return Ok(Some(version));
                }
            }
            _ => {}
        }
        cursor = end;
    }
    Ok(None)
}

/// 读一个无符号 LEB128，返回值和消耗的字节数。
fn read_uleb(data: &[u8], start: usize) -> Option<(u64, usize)> {
    let mut result: u64 = 0;
    let mut shift = 0;
    let mut used = 0;
    loop {
        let byte = *data.get(start + used)?;
        used += 1;
        result |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Some((result, used));
        }
        shift += 7;
        if shift >= 64 {
            return None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 造一个只含一个自定义段的最小 wasm。
    fn wasm_with_segment(name: &str, payload: &[u8]) -> Vec<u8> {
        let mut section = Vec::new();
        section.push(name.len() as u8);
        section.extend_from_slice(name.as_bytes());
        section.extend_from_slice(payload);
        let mut out = b"\0asm\x01\0\0\0".to_vec();
        out.push(0);
        out.push(section.len() as u8);
        out.extend_from_slice(&section);
        out
    }

    #[test]
    fn reads_version_from_custom_section() {
        let wasm = wasm_with_segment("zed:api-version", &[0, 0, 0, 7, 0, 0]);
        assert_eq!(read_abi_version(&wasm).unwrap(), AbiVersion::new(0, 7, 0));
    }

    #[test]
    fn skips_other_sections_and_custom_segments() {
        let mut out = b"\0asm\x01\0\0\0".to_vec();
        // 一个普通段（id=1，内容 2 字节）
        out.extend_from_slice(&[1, 2, 0xaa, 0xbb]);
        // 一个无关的自定义段
        let other = wasm_with_segment("producers", &[1, 2]);
        out.extend_from_slice(&other[8..]);
        // 目标段
        let target = wasm_with_segment("zed:api-version", &[0, 0, 0, 6, 0, 5]);
        out.extend_from_slice(&target[8..]);
        assert_eq!(read_abi_version(&out).unwrap(), AbiVersion::new(0, 6, 5));
    }

    #[test]
    fn reads_version_from_nested_core_module() {
        // 组件模型二进制：自定义段嵌在 section 1（core module）里。
        let inner = wasm_with_segment("zed:api-version", &[0, 0, 0, 7, 0, 0]);
        let mut section = vec![1u8]; // section id = core module
        section.push(inner.len() as u8);
        section.extend_from_slice(&inner);
        let mut out = b"\0asm\x0d\0\x01\0".to_vec();
        out.extend_from_slice(&section);
        assert_eq!(read_abi_version(&out).unwrap(), AbiVersion::new(0, 7, 0));
    }

    #[test]
    fn rejects_missing_segment() {
        let wasm = wasm_with_segment("producers", &[0, 0, 0, 0, 0, 0]);
        assert_eq!(read_abi_version(&wasm), Err(AbiError::MissingSegment));
    }

    #[test]
    fn rejects_bad_payload_length() {
        let wasm = wasm_with_segment("zed:api-version", &[0, 7, 0]);
        assert_eq!(read_abi_version(&wasm), Err(AbiError::BadSection));
    }

    #[test]
    fn rejects_truncated_and_bad_magic() {
        assert_eq!(read_abi_version(&[0, 1]), Err(AbiError::TooShort));
        assert_eq!(
            read_abi_version(b"notawasm\x01\0\0\0"),
            Err(AbiError::BadMagic)
        );
    }

    #[test]
    fn rejects_section_size_past_end() {
        let mut wasm = b"\0asm\x01\0\0\0".to_vec();
        wasm.extend_from_slice(&[0, 200]);
        assert_eq!(read_abi_version(&wasm), Err(AbiError::BadSection));
    }

    #[test]
    fn parses_and_formats_version() {
        assert_eq!(AbiVersion::parse("0.7.0"), Some(AbiVersion::new(0, 7, 0)));
        assert_eq!(AbiVersion::parse("0.7"), None);
        assert_eq!(AbiVersion::parse("0.7.0.1"), None);
        assert_eq!(AbiVersion::parse("x.y.z"), None);
        assert_eq!(AbiVersion::new(0, 7, 0).to_string(), "0.7.0");
    }

    #[test]
    fn supported_world_covers_0_6_and_0_7_only() {
        assert!(AbiVersion::new(0, 6, 0).is_supported_world());
        assert!(AbiVersion::new(0, 7, 0).is_supported_world());
        assert!(!AbiVersion::new(0, 0, 6).is_supported_world());
        assert!(!AbiVersion::new(0, 8, 0).is_supported_world());
        assert!(!AbiVersion::new(1, 0, 0).is_supported_world());
    }
}
