use std::io::Read;
use std::time::{Duration, Instant};

use anyhow::Result;
use sha2::{Digest, Sha256};

/// 官方扩展下载入口（`GET` 返回 tar.gz）。
pub const DOWNLOAD_BASE_URL: &str = "https://api.zed.dev/extensions";

/// 单次下载的总尝试次数（含首次）。有界，绝不无限重试。
pub const MAX_ATTEMPTS: u32 = 3;

/// 第 1、2 次失败后的退避（毫秒）；剩余预算不够退避时直接放弃。
const BACKOFF_MS: [u64; 2] = [300, 600];

/// 最新版下载入口（`<id>/download`，服务端 307 到当前版本）。
pub fn download_url(id: &str) -> String {
    format!("{DOWNLOAD_BASE_URL}/{id}/download")
}

/// 指定版本下载入口（`<id>/<version>/download`）。清单里的 pinned sha256 只对
/// 按版本下载成立：`<id>/download` 永远是最新版，上游一发版就会与 pinned 值不符。
pub fn download_version_url(id: &str, version: &str) -> String {
    format!("{DOWNLOAD_BASE_URL}/{id}/{version}/download")
}

/// 下载指定版本的归档。
pub fn fetch_archive_version(id: &str, version: &str, timeout: Duration) -> Result<Vec<u8>> {
    fetch_archive_url(&download_version_url(id, version), timeout)
}

/// 下载扩展归档到内存。
///
/// `timeout` 是**整次下载的总预算**（含每次尝试与之间的退避），不是单次请求超时：
/// 每次尝试最多用掉总预算的一半（见 [`attempt_budget`]），一次停顿不会吃掉整个
/// 预算，至少留出一次重试机会；总耗时不突破 `timeout`。
///
/// 传输层可重试错误（连接提前关闭、响应体短读、超时、空响应）最多试
/// [`MAX_ATTEMPTS`] 次；HTTP 4xx/5xx 与 URL 类错误（拼错、未知 scheme、DNS）
/// 立即返回。失败信息带尝试次数与逐次原因。
pub fn fetch_archive(id: &str, timeout: Duration) -> Result<Vec<u8>> {
    fetch_archive_url(&download_url(id), timeout)
}

fn fetch_archive_url(url: &str, timeout: Duration) -> Result<Vec<u8>> {
    let started = Instant::now();
    let mut reasons: Vec<String> = Vec::with_capacity(MAX_ATTEMPTS as usize);
    let mut attempts = 0;

    for attempt in 1..=MAX_ATTEMPTS {
        let remaining = timeout.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            break;
        }
        attempts = attempt;
        match fetch_once(url, attempt_budget(timeout, remaining)) {
            Ok(bytes) => return Ok(bytes),
            Err(err) => {
                reasons.push(format!("第 {attempt} 次: {}", err.reason));
                if !err.retryable {
                    return Err(fetch_error(url, attempts, &reasons, false));
                }
                let Some(backoff_ms) = BACKOFF_MS.get((attempt - 1) as usize).copied() else {
                    break;
                };
                let backoff = Duration::from_millis(backoff_ms);
                // 退避也算进总预算；不够就别睡了，直接收尾。
                if timeout.saturating_sub(started.elapsed()) <= backoff {
                    break;
                }
                std::thread::sleep(backoff);
            }
        }
    }

    Err(fetch_error(url, attempts, &reasons, true))
}

/// 一次尝试最多用剩余预算的一半：实测一次完整下载要 40–75 s（819 KB、本机到 CDN
/// 约 20 KB/s），所以调用方给的 180 s 预算里每次尝试留 90 s，停顿被砍断后仍有一次
/// 完整机会。剩余预算不足一半时直接用剩余值。
fn attempt_budget(total: Duration, remaining: Duration) -> Duration {
    remaining.min(total / 2)
}

/// 一次尝试。`timeout` 是这次尝试可用的预算。
fn fetch_once(url: &str, timeout: Duration) -> std::result::Result<Vec<u8>, AttemptError> {
    let response = ureq::get(url)
        .timeout(timeout)
        .call()
        .map_err(|err| classify(url, err))?;
    let mut bytes = Vec::new();
    if let Err(err) = response.into_reader().read_to_end(&mut bytes) {
        return Err(AttemptError {
            retryable: is_retryable_io(err.kind()),
            reason: format!("读取 {url} 响应失败: {err}"),
        });
    }
    if bytes.is_empty() {
        return Err(AttemptError {
            retryable: true,
            reason: format!("{url} 返回空响应"),
        });
    }
    Ok(bytes)
}

struct AttemptError {
    retryable: bool,
    reason: String,
}

fn classify(url: &str, err: ureq::Error) -> AttemptError {
    match err {
        // 服务端明确给了状态码：4xx/5xx 都是确定答复，重试只会拖慢报错。
        ureq::Error::Status(code, _) => AttemptError {
            retryable: false,
            reason: format!("GET {url} 返回 HTTP {code}"),
        },
        ureq::Error::Transport(transport) => AttemptError {
            retryable: is_retryable_transport(&transport),
            reason: format!("GET {url} 失败: {transport}"),
        },
    }
}

/// 连接层/读取层的瞬时故障：连接建不起来（EOF、RST）、TLS 提前关闭、读写超时。
/// URL 拼错、未知 scheme、DNS 不存在归为不可重试。
fn is_retryable_transport(transport: &ureq::Transport) -> bool {
    matches!(
        transport.kind(),
        ureq::ErrorKind::ConnectionFailed | ureq::ErrorKind::Io
    )
}

/// 响应体读到一半连接断掉（包括 rustls 的 `UnexpectedEof`）与读超时都算瞬时故障。
fn is_retryable_io(kind: std::io::ErrorKind) -> bool {
    use std::io::ErrorKind;
    matches!(
        kind,
        ErrorKind::UnexpectedEof
            | ErrorKind::ConnectionReset
            | ErrorKind::ConnectionAborted
            | ErrorKind::BrokenPipe
            | ErrorKind::TimedOut
            | ErrorKind::Interrupted
            | ErrorKind::WouldBlock
    )
}

fn fetch_error(url: &str, attempts: u32, reasons: &[String], retryable: bool) -> anyhow::Error {
    let mode = if retryable {
        "重试已用尽"
    } else {
        "不可重试"
    };
    anyhow::anyhow!(
        "下载 {url} 失败（{mode}，尝试了 {attempts} 次）；逐次原因: {}",
        reasons.join("；")
    )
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
    use std::io::Write as _;
    use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::thread;

    enum Reply {
        /// 声明 Content-Length 但只发一半就断开（模拟 TLS 断连 / body 短读）。
        Truncated,
        /// 完整响应。
        Full(Vec<u8>),
    }

    /// 本地假服务器：按脚本逐连接回响应，计划外的连接一律 404。
    struct FakeServer {
        addr: SocketAddr,
        requests: Arc<AtomicUsize>,
        stop: Arc<AtomicBool>,
        handle: Option<thread::JoinHandle<()>>,
    }

    impl FakeServer {
        fn start(replies: Vec<Reply>) -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").expect("绑定本地端口");
            listener.set_nonblocking(true).expect("监听改非阻塞");
            let addr = listener.local_addr().expect("取本地地址");
            let requests = Arc::new(AtomicUsize::new(0));
            let stop = Arc::new(AtomicBool::new(false));
            let counter = Arc::clone(&requests);
            let stopped = Arc::clone(&stop);
            let handle = thread::spawn(move || {
                let mut served = 0usize;
                while !stopped.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            let _ = stream.set_nonblocking(false);
                            let mut head = [0u8; 2048];
                            let _ = stream.read(&mut head);
                            let reply = replies.get(served);
                            served += 1;
                            counter.fetch_add(1, Ordering::SeqCst);
                            let _ = write_reply(&mut stream, reply);
                            let _ = stream.shutdown(Shutdown::Both);
                        }
                        Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(5));
                        }
                        Err(_) => break,
                    }
                }
            });
            Self {
                addr,
                requests,
                stop,
                handle: Some(handle),
            }
        }

        fn url(&self) -> String {
            format!("http://{}/extensions/test/download", self.addr)
        }

        fn requests(&self) -> usize {
            self.requests.load(Ordering::SeqCst)
        }
    }

    impl Drop for FakeServer {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Relaxed);
            if let Some(handle) = self.handle.take() {
                let _ = handle.join();
            }
        }
    }

    fn write_reply(stream: &mut TcpStream, reply: Option<&Reply>) -> std::io::Result<()> {
        match reply {
            Some(Reply::Full(body)) => {
                write!(
                    stream,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n",
                    body.len()
                )?;
                stream.write_all(body)?;
            }
            Some(Reply::Truncated) => {
                write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")?;
                stream.write_all(&[b'x'; 50])?;
            }
            // 计划外多出来的请求说明重试没被限住，用 404 暴露出来。
            None => write!(
                stream,
                "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
            )?,
        }
        stream.flush()
    }

    #[test]
    fn attempt_budget_caps_each_attempt_at_half_the_total() {
        // 180 s 总预算 → 单次最多 90 s，停顿后还剩一次完整机会
        assert_eq!(
            attempt_budget(Duration::from_secs(180), Duration::from_secs(179)),
            Duration::from_secs(90)
        );
        // 剩余不足一半时用剩余值，不额外超时
        assert_eq!(
            attempt_budget(Duration::from_secs(180), Duration::from_secs(30)),
            Duration::from_secs(30)
        );
        // 极小预算不 panic，仍按一半收敛
        assert_eq!(
            attempt_budget(Duration::from_millis(10), Duration::from_millis(10)),
            Duration::from_millis(5)
        );
    }

    #[test]
    fn retries_truncated_body_then_succeeds() {
        let server = FakeServer::start(vec![
            Reply::Truncated,
            Reply::Full(b"archive-bytes".to_vec()),
        ]);
        let bytes = fetch_archive_url(&server.url(), Duration::from_secs(5))
            .expect("第一次截断、第二次完整，应重试后成功");
        assert_eq!(bytes, b"archive-bytes");
        assert_eq!(server.requests(), 2, "只应发 2 次请求，不应多试");
    }

    #[test]
    fn gives_up_after_max_attempts_and_reports_each_reason() {
        let server = FakeServer::start(vec![Reply::Truncated, Reply::Truncated, Reply::Truncated]);
        let err = fetch_archive_url(&server.url(), Duration::from_secs(5))
            .expect_err("每次都截断，必须失败");
        let msg = format!("{err:#}");
        assert!(msg.contains("尝试了 3 次"), "错误信息要带尝试次数: {msg}");
        assert!(
            msg.contains("第 1 次") && msg.contains("第 2 次") && msg.contains("第 3 次"),
            "错误信息要带逐次原因: {msg}"
        );
        assert!(msg.contains("响应失败"), "错误信息要写明读取失败: {msg}");
        assert_eq!(server.requests(), 3, "重试次数必须有界（最多 3 次请求）");
    }

    #[test]
    fn does_not_retry_http_404() {
        let server = FakeServer::start(vec![]);
        let err = fetch_archive_url(&server.url(), Duration::from_secs(5))
            .expect_err("404 是确定答复，必须失败");
        let msg = format!("{err:#}");
        assert!(msg.contains("尝试了 1 次"), "4xx 不应重试: {msg}");
        assert!(msg.contains("404"), "错误信息要带状态码: {msg}");
        assert_eq!(server.requests(), 1, "404 只应发 1 次请求");
    }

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
        assert_eq!(
            download_version_url("toml", "1.1.0"),
            "https://api.zed.dev/extensions/toml/1.1.0/download"
        );
    }
}
