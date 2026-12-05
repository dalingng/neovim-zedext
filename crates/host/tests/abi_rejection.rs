//! 离线覆盖「ABI 不兼容必须明确拒绝」：不依赖任何真实扩展或网络。
//!
//! ABI 检查发生在实例化之前，所以一个只带 `zed:api-version` 自定义段的最小
//! 组件二进制就够——它甚至不是合法的组件，但足够把 resolve 走到拒绝分支。

use std::time::Duration;

use zedext_host::{HostError, ResolveRequest, resolve_extension};

fn push_uleb(out: &mut Vec<u8>, mut value: u64) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            return;
        }
    }
}

fn push_section(out: &mut Vec<u8>, id: u8, payload: &[u8]) {
    out.push(id);
    push_uleb(out, payload.len() as u64);
    out.extend_from_slice(payload);
}

/// 组件模型二进制：`zed:api-version` 段嵌在 core module（section 1）里，
/// 与真实扩展的结构一致。
fn component_with_abi(major: u16, minor: u16, patch: u16) -> Vec<u8> {
    let name = b"zed:api-version";
    let mut custom = Vec::new();
    push_uleb(&mut custom, name.len() as u64);
    custom.extend_from_slice(name);
    for part in [major, minor, patch] {
        custom.extend_from_slice(&part.to_be_bytes());
    }

    let mut module = b"\0asm\x01\0\0\0".to_vec();
    push_section(&mut module, 0, &custom);

    let mut component = b"\0asm\x0d\0\x01\0".to_vec();
    push_section(&mut component, 1, &module);
    component
}

#[test]
fn rejects_unsupported_abi_before_instantiation() {
    let dir = tempfile::tempdir().unwrap();
    let wasm_path = dir.path().join("extension.wasm");
    std::fs::write(&wasm_path, component_with_abi(0, 0, 6)).unwrap();
    let worktree = tempfile::tempdir().unwrap();

    let err = resolve_extension(
        &ResolveRequest {
            id: "lua",
            version: "0.0.1",
            wasm_path: &wasm_path,
            worktree_root: worktree.path(),
            language_server: "lua-language-server",
            settings: serde_json::json!({}),
        },
        Duration::from_secs(1),
    )
    .unwrap_err();

    assert_eq!(
        err,
        HostError::UnsupportedAbi {
            got: "0.0.6".into(),
            supported: vec!["0.6.0-0.7.0".into()],
        }
    );
    // CLI 与 Lua 侧看到的是这个 JSON（README「如何复现 ABI 拒绝」贴的就是它）。
    let json = err.to_json();
    assert_eq!(json["error"], "unsupported_abi");
    assert_eq!(json["got"], "0.0.6");
    assert_eq!(json["supported"][0], "0.6.0-0.7.0");
    assert_eq!(
        err.to_string(),
        "unsupported_abi: got 0.0.6, supported 0.6.0-0.7.0"
    );
}
