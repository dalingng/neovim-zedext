//! 0.6.0 世界的 wasmtime 组件绑定。
//!
//! WIT 来自 Zed 的 `crates/extension_api/wit/since_v0.6.0/`（Apache-2.0，见
//! `wit/LICENSE-APACHE`）。只有 WIT 与 guest SDK 的类型定义可复用，不得引入
//! zed 仓库里任何 GPL crate。`zed:api-version` 在 0.6.0–0.7.0 的扩展都用这
//! 一个世界实例化。
//!
//! 三个 host 资源映射到本 crate 自己的状态类型，宿主用 `ResourceTable`
//! 管理它们的生命周期（不映射的话 bindgen 会生成不可构造的空枚举）。

wasmtime::component::bindgen!({
    path: "wit",
    world: "extension",
    with: {
        "worktree": crate::state::WorktreeState,
        "project": crate::state::ProjectState,
        "key-value-store": crate::state::KeyValueStoreState,
    },
});
