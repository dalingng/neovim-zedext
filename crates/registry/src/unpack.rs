use std::path::{Component, Path};

use anyhow::{Context, Result};
use flate2::read::GzDecoder;

/// 把 tar.gz 解到 `dest`。只允许普通文件与目录，拒绝绝对路径与 `..`。
pub fn extract_tar_gz(bytes: &[u8], dest: &Path) -> Result<()> {
    let decoder = GzDecoder::new(bytes);
    let mut archive = tar::Archive::new(decoder);
    let entries = archive.entries().context("读取 tar 条目失败")?;
    for entry in entries {
        let mut entry = entry.context("读取 tar 条目失败")?;
        let path = entry.path().context("tar 条目路径非法")?.into_owned();
        if path.is_absolute()
            || path.components().any(|c| {
                matches!(
                    c,
                    Component::ParentDir | Component::RootDir | Component::Prefix(_)
                )
            })
        {
            anyhow::bail!("拒绝越界路径: {}", path.display());
        }
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            std::fs::create_dir_all(dest.join(&path))
                .with_context(|| format!("创建目录 {} 失败", dest.join(&path).display()))?;
        } else if kind.is_file() {
            entry
                .unpack_in(dest)
                .with_context(|| format!("解包 {} 失败", path.display()))?;
        }
        // 链接、设备文件等一律跳过：扩展归档里只应有普通文件与目录。
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::Compression;
    use flate2::write::GzEncoder;
    use tar::{Builder, Header};

    /// 直接写 header 字节：`append_data` 会替我们拒绝 `..` / 绝对路径，
    /// 这里要验证的是解包器自身的防御。
    fn targz(files: &[(&str, &str)]) -> Vec<u8> {
        let mut gz = GzEncoder::new(Vec::new(), Compression::default());
        {
            let mut builder = Builder::new(&mut gz);
            for (name, body) in files {
                let mut header = Header::new_gnu();
                header.set_size(body.len() as u64);
                header.set_mode(0o644);
                header.as_mut_bytes()[..name.len()].copy_from_slice(name.as_bytes());
                header.set_cksum();
                builder.append(&header, body.as_bytes()).unwrap();
            }
            builder.finish().unwrap();
        }
        gz.finish().unwrap()
    }

    #[test]
    fn extracts_files_into_dest() {
        let dir = tempfile::tempdir().unwrap();
        let bytes = targz(&[
            ("extension.toml", "id = \"demo\""),
            ("extension.wasm", "\0asm"),
            ("languages/demo/highlights.scm", "(comment) @comment"),
        ]);
        extract_tar_gz(&bytes, dir.path()).unwrap();
        assert_eq!(
            std::fs::read_to_string(dir.path().join("extension.toml")).unwrap(),
            "id = \"demo\""
        );
        assert!(dir.path().join("extension.wasm").exists());
        assert!(dir.path().join("languages/demo/highlights.scm").exists());
    }

    #[test]
    fn rejects_path_traversal() {
        let dir = tempfile::tempdir().unwrap();
        let bytes = targz(&[("../evil.txt", "nope")]);
        let err = extract_tar_gz(&bytes, dir.path()).unwrap_err();
        assert!(err.to_string().contains("拒绝越界路径"), "{err}");
        assert!(!dir.path().parent().unwrap().join("evil.txt").exists());
    }

    #[test]
    fn rejects_absolute_paths() {
        let dir = tempfile::tempdir().unwrap();
        let bytes = targz(&[("/tmp/evil.txt", "nope")]);
        let err = extract_tar_gz(&bytes, dir.path()).unwrap_err();
        assert!(err.to_string().contains("拒绝越界路径"), "{err}");
    }
}
