//! 白名单读取、归档下载、sha256 校验与解包；市场目录与扩展自带 manifest 的读取。

pub mod catalog;
pub mod download;
pub mod manifest;
pub mod model;
pub mod unpack;

pub use model::{Extension, SupportList};
