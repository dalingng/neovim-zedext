# zdext {{VERSION}}

预编译二进制。插件默认按 `<插件目录>/bin/zdext` 探测 CLI，也可以用
`require("zedext").setup({ bin = "..." })` 指定路径。

## Linux / macOS

```sh
# 以 x86_64 Linux 为例，其它平台换下载文件名即可
curl -fsSLO https://github.com/{{REPOSITORY}}/releases/download/{{TAG}}/zdext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz
tar -xzf zdext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz -C <插件目录>/bin/
```

## Windows

下载 `zdext-{{VERSION}}-x86_64-pc-windows-msvc.zip`，解压后把 `zdext.exe` 放到
`<插件目录>\bin\`。

## 校验 sha256

```sh
curl -fsSLO https://github.com/{{REPOSITORY}}/releases/download/{{TAG}}/sha256sums.txt
sha256sum -c sha256sums.txt   # macOS：shasum -a 256 -c sha256sums.txt
```

## 平台对照

| 目标 | 包 |
|---|---|
| x86_64-unknown-linux-gnu | `zdext-{{VERSION}}-x86_64-unknown-linux-gnu.tar.gz` |
| aarch64-unknown-linux-gnu | `zdext-{{VERSION}}-aarch64-unknown-linux-gnu.tar.gz` |
| x86_64-apple-darwin | `zdext-{{VERSION}}-x86_64-apple-darwin.tar.gz` |
| aarch64-apple-darwin | `zdext-{{VERSION}}-aarch64-apple-darwin.tar.gz` |
| x86_64-pc-windows-msvc | `zdext-{{VERSION}}-x86_64-pc-windows-msvc.zip` |
