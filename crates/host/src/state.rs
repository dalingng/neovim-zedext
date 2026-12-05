//! 宿主状态：资源（worktree/project/key-value-store）、WASI 上下文，
//! 以及 0.6.0 世界所有 import 的实现。
//!
//! 第一版的取舍：只实现"能解析出 LSP 启动命令"所需的最小能力。凡是会把
//! 控制权交给网络或外部进程的 import（下载、GitHub、HTTP、npm、run-command、
//! DAP）一律返回 `unsupported host import: <name>`，扩展会把这个字符串当作
//! 自己的错误抛回来，`resolve` 再据此区分"需要下载 LSP"。

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

use wasmtime::component::{Resource, ResourceTable};
use wasmtime_wasi::{WasiCtx, WasiCtxView, WasiView};

use crate::bindings::zed::extension::common::EnvVars;
use crate::bindings::zed::extension::{
    common, context_server, dap, github, http_client, lsp, nodejs, platform, process, slash_command,
};
use crate::bindings::{
    DownloadedFileType, ExtensionImports, HostKeyValueStore, HostProject, HostWorktree,
    LanguageServerInstallationStatus, SettingsLocation,
};

/// `worktree` 资源：一次 resolve 只对应一个 worktree。
pub struct WorktreeState {
    pub id: u64,
    pub root: PathBuf,
}

/// `project` 资源：第一版只有一个 worktree。
pub struct ProjectState {
    pub worktree_ids: Vec<u64>,
}

/// `key-value-store` 资源：内存表足够（第一版没有 `index-docs`）。
pub struct KeyValueStoreState {
    pub entries: BTreeMap<String, String>,
}

/// `Store<HostState>` 里的全部宿主状态。
pub struct HostState {
    pub table: ResourceTable,
    pub wasi: WasiCtx,
    pub worktree_id: u64,
    pub root: PathBuf,
    /// `worktree.shell-env` 返回的变量。默认取当前进程环境。
    pub shell_env: Vec<(String, String)>,
    /// `worktree.which` 用的 PATH。`None` 表示读进程环境；测试可注入。
    pub path_var: Option<OsString>,
    pub logs: Vec<String>,
}

impl HostState {
    pub fn new(root: PathBuf, wasi: WasiCtx, path_var: Option<OsString>) -> Self {
        Self {
            table: ResourceTable::new(),
            wasi,
            worktree_id: 1,
            root,
            shell_env: current_env(),
            path_var,
            logs: Vec::new(),
        }
    }

    /// 把 worktree 资源塞进资源表，返回值给扩展调用用。
    pub fn push_worktree(&mut self) -> wasmtime::Result<Resource<WorktreeState>> {
        Ok(self.table.push(WorktreeState {
            id: self.worktree_id,
            root: self.root.clone(),
        })?)
    }
}

impl WasiView for HostState {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

fn current_env() -> Vec<(String, String)> {
    std::env::vars_os()
        .map(|(key, value)| {
            (
                key.to_string_lossy().into_owned(),
                value.to_string_lossy().into_owned(),
            )
        })
        .collect()
}

/// 在 PATH 里找可执行文件；语义与 `zdext verify` 的检查一致。
pub fn which_in(binary: &str, path: Option<&OsString>) -> Option<PathBuf> {
    let path = match path {
        Some(path) => path.clone(),
        None => std::env::var_os("PATH")?,
    };
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(binary);
        if is_executable(&candidate) {
            return Some(candidate);
        }
        #[cfg(windows)]
        for suffix in ["exe", "cmd", "bat"] {
            let candidate = dir.join(format!("{binary}.{suffix}"));
            if is_executable(&candidate) {
                return Some(candidate);
            }
        }
    }
    None
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    path.metadata()
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

/// 只允许读 worktree 内的文件，避免扩展借 `read-text-file` 读宿主任意文件。
fn read_within_root(root: &Path, requested: &str) -> Result<String, String> {
    let root = root
        .canonicalize()
        .map_err(|err| format!("worktree root unavailable: {err}"))?;
    let candidate = root.join(requested);
    let resolved = candidate
        .canonicalize()
        .map_err(|err| format!("cannot read {requested}: {err}"))?;
    if !resolved.starts_with(&root) {
        return Err(format!("path escapes worktree: {requested}"));
    }
    std::fs::read_to_string(&resolved).map_err(|err| format!("cannot read {requested}: {err}"))
}

impl HostWorktree for HostState {
    fn id(&mut self, self_: Resource<WorktreeState>) -> u64 {
        self.table
            .get(&self_)
            .map(|worktree| worktree.id)
            .unwrap_or(0)
    }

    fn root_path(&mut self, self_: Resource<WorktreeState>) -> String {
        self.table
            .get(&self_)
            .map(|worktree| worktree.root.to_string_lossy().into_owned())
            .unwrap_or_default()
    }

    fn read_text_file(
        &mut self,
        self_: Resource<WorktreeState>,
        path: String,
    ) -> Result<String, String> {
        let root = self
            .table
            .get(&self_)
            .map(|worktree| worktree.root.clone())
            .map_err(|err| err.to_string())?;
        read_within_root(&root, &path)
    }

    fn which(&mut self, _self_: Resource<WorktreeState>, binary_name: String) -> Option<String> {
        which_in(&binary_name, self.path_var.as_ref())
            .map(|path| path.to_string_lossy().into_owned())
    }

    fn shell_env(&mut self, _self_: Resource<WorktreeState>) -> EnvVars {
        self.shell_env.clone()
    }

    fn drop(&mut self, rep: Resource<WorktreeState>) -> wasmtime::Result<()> {
        self.table.delete(rep)?;
        Ok(())
    }
}

impl HostProject for HostState {
    fn worktree_ids(&mut self, self_: Resource<ProjectState>) -> Vec<u64> {
        self.table
            .get(&self_)
            .map(|project| project.worktree_ids.clone())
            .unwrap_or_default()
    }

    fn drop(&mut self, rep: Resource<ProjectState>) -> wasmtime::Result<()> {
        self.table.delete(rep)?;
        Ok(())
    }
}

impl HostKeyValueStore for HostState {
    fn insert(
        &mut self,
        self_: Resource<KeyValueStoreState>,
        key: String,
        value: String,
    ) -> Result<(), String> {
        let store = self.table.get_mut(&self_).map_err(|err| err.to_string())?;
        store.entries.insert(key, value);
        Ok(())
    }

    fn drop(&mut self, rep: Resource<KeyValueStoreState>) -> wasmtime::Result<()> {
        self.table.delete(rep)?;
        Ok(())
    }
}

/// 统一的不支持错误。扩展把它原样抛回来，`resolve` 靠前缀识别。
pub fn unsupported_import(name: &str) -> String {
    format!("unsupported host import: {name}")
}

impl ExtensionImports for HostState {
    fn get_settings(
        &mut self,
        _path: Option<SettingsLocation>,
        _category: String,
        _key: Option<String>,
    ) -> Result<String, String> {
        // 第一版不映射 Zed settings；返回空对象让扩展的 JSON 解析不失败。
        Ok("{}".to_string())
    }

    fn download_file(
        &mut self,
        _url: String,
        _file_path: String,
        _file_type: DownloadedFileType,
    ) -> Result<(), String> {
        Err(unsupported_import("download-file"))
    }

    fn make_file_executable(&mut self, _filepath: String) -> Result<(), String> {
        Err(unsupported_import("make-file-executable"))
    }

    fn set_language_server_installation_status(
        &mut self,
        language_server_name: String,
        status: LanguageServerInstallationStatus,
    ) {
        self.logs.push(format!(
            "installation status: {language_server_name} -> {status:?}"
        ));
    }
}

impl platform::Host for HostState {
    fn current_platform(&mut self) -> (platform::Os, platform::Architecture) {
        #[cfg(target_os = "macos")]
        let os = platform::Os::Mac;
        #[cfg(target_os = "windows")]
        let os = platform::Os::Windows;
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        let os = platform::Os::Linux;

        #[cfg(target_arch = "aarch64")]
        let arch = platform::Architecture::Aarch64;
        #[cfg(target_arch = "x86")]
        let arch = platform::Architecture::X86;
        #[cfg(not(any(target_arch = "aarch64", target_arch = "x86")))]
        let arch = platform::Architecture::X8664;

        (os, arch)
    }
}

impl process::Host for HostState {
    fn run_command(&mut self, _command: process::Command) -> Result<process::Output, String> {
        Err(unsupported_import("process.run-command"))
    }
}

impl github::Host for HostState {
    fn latest_github_release(
        &mut self,
        _repo: String,
        _options: github::GithubReleaseOptions,
    ) -> Result<github::GithubRelease, String> {
        Err(unsupported_import("github.latest-github-release"))
    }

    fn github_release_by_tag_name(
        &mut self,
        _repo: String,
        _tag: String,
    ) -> Result<github::GithubRelease, String> {
        Err(unsupported_import("github.github-release-by-tag-name"))
    }
}

impl http_client::HostHttpResponseStream for HostState {
    fn next_chunk(
        &mut self,
        _self_: Resource<http_client::HttpResponseStream>,
    ) -> Result<Option<Vec<u8>>, String> {
        Err(unsupported_import("http-client.fetch-stream"))
    }

    fn drop(&mut self, _rep: Resource<http_client::HttpResponseStream>) -> wasmtime::Result<()> {
        Ok(())
    }
}

impl http_client::Host for HostState {
    fn fetch(
        &mut self,
        _req: http_client::HttpRequest,
    ) -> Result<http_client::HttpResponse, String> {
        Err(unsupported_import("http-client.fetch"))
    }

    fn fetch_stream(
        &mut self,
        _req: http_client::HttpRequest,
    ) -> Result<Resource<http_client::HttpResponseStream>, String> {
        Err(unsupported_import("http-client.fetch-stream"))
    }
}

impl nodejs::Host for HostState {
    fn node_binary_path(&mut self) -> Result<String, String> {
        Err(unsupported_import("nodejs.node-binary-path"))
    }

    fn npm_package_latest_version(&mut self, _package_name: String) -> Result<String, String> {
        Err(unsupported_import("nodejs.npm-package-latest-version"))
    }

    fn npm_package_installed_version(
        &mut self,
        _package_name: String,
    ) -> Result<Option<String>, String> {
        Err(unsupported_import("nodejs.npm-package-installed-version"))
    }

    fn npm_install_package(
        &mut self,
        _package_name: String,
        _version: String,
    ) -> Result<(), String> {
        Err(unsupported_import("nodejs.npm-install-package"))
    }
}

impl dap::Host for HostState {
    fn resolve_tcp_template(
        &mut self,
        _template: dap::TcpArgumentsTemplate,
    ) -> Result<dap::TcpArguments, String> {
        Err(unsupported_import("dap.resolve-tcp-template"))
    }
}

impl lsp::Host for HostState {}

impl common::Host for HostState {}

impl context_server::Host for HostState {}

impl slash_command::Host for HostState {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn which_in_honours_injected_path() {
        let dir = std::env::temp_dir().join(format!("zdext-which-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let exe = dir.join("fake_ls");
        std::fs::write(&exe, "#!/bin/sh\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = dir.as_os_str().to_os_string();
        assert_eq!(which_in("fake_ls", Some(&path)), Some(exe));
        assert_eq!(which_in("missing_ls", Some(&path)), None);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn read_within_root_rejects_escape() {
        let dir = std::env::temp_dir().join(format!("zdext-read-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        std::fs::write(dir.join("sub/file.txt"), "hello").unwrap();
        assert_eq!(read_within_root(&dir, "sub/file.txt").unwrap(), "hello");
        assert!(read_within_root(&dir, "../escape.txt").is_err());
        std::fs::remove_dir_all(&dir).ok();
    }
}
