# zedext {{VERSION}}

预编译二进制。插件默认按 `<插件目录>/bin/zedext` 探测 CLI，也可以用
`require("zedext").setup({ bin = "..." })` 指定路径。

## Linux / macOS

```sh
# 以 x86_64 Linux 为例，其它平台换下载文件名即可
curl -fsSLO https://github.com/{{REPOSITORY}}/releases/download/{{TAG}}/zedext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz
tar -xzf zedext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz -C <插件目录>/bin/
```

## 校验 sha256

```sh
curl -fsSLO https://github.com/{{REPOSITORY}}/releases/download/{{TAG}}/sha256sums.txt
sha256sum -c sha256sums.txt   # macOS：shasum -a 256 -c sha256sums.txt
```

## 平台对照

| 目标 | 包 |
|---|---|
| x86_64-unknown-linux-gnu | `zedext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz` |
| aarch64-unknown-linux-gnu | `zedext-{{VERSION}}-aarch64-unknown-linux-gnu.tar.gz` |
| x86_64-apple-darwin | `zedext-{{VERSION}}-x86_64-apple-darwin.tar.gz` |
| aarch64-apple-darwin | `zedext-{{VERSION}}-aarch64-apple-darwin.tar.gz` |

> **Windows 原生不支持**（本版不产 Windows 包），Windows 用户请在 WSL 里按 Linux 装。
