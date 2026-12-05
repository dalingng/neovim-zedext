//! 白名单读取、归档下载、sha256 校验与解包。

pub mod download;
pub mod model;
pub mod unpack;

pub use model::{Extension, SupportList};
