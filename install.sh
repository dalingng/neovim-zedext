#!/usr/bin/env bash
# zedext CLI 安装脚本（Linux / macOS，bash 3.2 起）。
#
# 用法：
#   curl -fsSL https://raw.githubusercontent.com/dalingng/neovim-zedext/main/install.sh | bash
#   ./install.sh [--version <X>] [--bin-dir <目录>] [--dry-run] [--help]
#
# 做什么：探测 OS / 架构 → 从 GitHub Release 下 zedext-<版本>-<target>.tar.gz →
# 用同目录的 sha256sums.txt 校验 → 把 zedext 放到 <bin-dir>（缺省 ~/.local/bin）。
# 不 sudo、不写系统目录、不改 shell 配置文件（PATH 提示只打印，不落盘）。
#
# 支持的平台（与 .github/workflows/release.yml 的产物一一对应）：
#   Linux x86_64        -> x86_64-unknown-linux-gnu
#   Linux arm64         -> aarch64-unknown-linux-gnu
#   macOS Intel         -> x86_64-apple-darwin
#   macOS Apple Silicon -> aarch64-apple-darwin
#
# 卸载：rm <bin-dir>/zedext
# 装完 CLI 还要装 Neovim 插件（本脚本只管 CLI）：插件用 lazy.nvim / vim.pack 装，
# 仓库地址 https://github.com/dalingng/neovim-zedext

set -euo pipefail

# ---- 输出语言 -------------------------------------------------------------

# 输出语言：shell 侧自成一套，跟插件 lua/zedext/gettext.lua 不是同一套口径。
# ZEDEXT_LANG=zh|en 显式指定；没设（或 auto）就按 LC_ALL → LC_MESSAGES → LANG 里第一个
# 有效值判：zh 前缀是中文，其余（含 C / POSIX）是英文。
# 插件那边多读 $LANGUAGE、C / POSIX 跳过继续往后找、都不中回退中文；脚本不读 gettext
# 目录，也不认 $LANGUAGE，两边结论允许不一致。
detect_lang() {
  local value
  for value in "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
    case "$value" in
      '' | C | POSIX) continue ;;
      zh* | ZH*) printf 'zh\n' && return 0 ;;
      *) printf 'en\n' && return 0 ;;
    esac
  done
  printf 'en\n'
}

case "${ZEDEXT_LANG:-auto}" in
  zh | en) lang=$ZEDEXT_LANG ;;
  auto) lang=$(detect_lang) ;;
  *)
    printf 'install.sh: 错误 / error: ZEDEXT_LANG=%s（只认 zh / en / auto）\n' "$ZEDEXT_LANG" >&2
    lang=$(detect_lang)
    ;;
esac

# t <key> [printf 参数...]：按当前语言取文案再 printf（格式串在表里，参数照传）。
t() {
  local key=$1
  shift
  local text
  case "$lang:$key" in
    zh:err_prefix) text='install.sh: 错误：%s\n' ;;
    en:err_prefix) text='install.sh: error: %s\n' ;;
    zh:no_sha) text='没有 sha256sum 也没有 shasum，无法校验下载的包；请先装 coreutils（Linux）或 Perl（macOS 自带 shasum）' ;;
    en:no_sha) text='neither sha256sum nor shasum found; install coreutils (Linux) or Perl (macOS ships shasum) to verify the download' ;;
    zh:no_sha_short) text='没有 sha256sum 也没有 shasum，无法校验下载的包' ;;
    en:no_sha_short) text='neither sha256sum nor shasum found; cannot verify the download' ;;
    zh:no_fetch) text='找不到 curl 或 wget，无法下载 %s' ;;
    en:no_fetch) text='neither curl nor wget found; cannot download %s' ;;
    zh:arg_version) text='--version 后面要跟版本号' ;;
    en:arg_version) text='--version needs a version after it' ;;
    zh:arg_bin_dir) text='--bin-dir 后面要跟目录' ;;
    en:arg_bin_dir) text='--bin-dir needs a directory after it' ;;
    zh:arg_unknown) text='未知参数：%s（--help 看用法）' ;;
    en:arg_unknown) text='unknown argument: %s (see --help)' ;;
    zh:platform_unsupported) text='install.sh: 错误：不支持的平台 %s/%s；只支持：\n' ;;
    en:platform_unsupported) text='install.sh: error: unsupported platform %s/%s; supported:\n' ;;
    zh:latest_fetch_failed) text='取不到 %s；确认仓库有 release，或用 --version 指定版本' ;;
    en:latest_fetch_failed) text='cannot fetch %s; check that the repository has a release, or pass --version' ;;
    zh:latest_no_asset) text='install.sh: 错误：最新 release 里没有 target=%s 的包（看了 %s）；只支持：\n' ;;
    en:latest_no_asset) text='install.sh: error: the latest release has no package for target=%s (looked at %s); supported:\n' ;;
    zh:sums_fetch_failed) text='install.sh: 错误：下载校验文件失败：%s（版本 %s，target=%s）；\n这个版本没有发布产物，或网络不通。只支持：\n' ;;
    en:sums_fetch_failed) text='install.sh: error: cannot download the checksum file: %s (version %s, target=%s);\nthis version has no release assets, or the network is down. supported:\n' ;;
    zh:sums_no_asset) text='install.sh: 错误：%s 里没有 target=%s 的包（版本 %s）；只支持：\n' ;;
    en:sums_no_asset) text='install.sh: error: %s has no package for target=%s (version %s); supported:\n' ;;
    zh:sums_no_record) text='install.sh: 错误：%s 里没有 %s 的 sha256 记录，不跳过校验\n' ;;
    en:sums_no_record) text='install.sh: error: %s has no sha256 entry for %s; the check is not skipped\n' ;;
    zh:download_failed) text='下载失败：%s（target=%s）' ;;
    en:download_failed) text='download failed: %s (target=%s)' ;;
    zh:sha_mismatch) text='install.sh: 错误：sha256 校验不符：%s\n  期望 %s\n  实际 %s\n' ;;
    en:sha_mismatch) text='install.sh: error: sha256 mismatch: %s\n  expected %s\n  actual   %s\n' ;;
    zh:untar_failed) text='解包失败：%s（不是有效的 tar.gz？）' ;;
    en:untar_failed) text='cannot unpack: %s (not a valid tar.gz?)' ;;
    zh:no_binary) text='包里没有 zedext 可执行文件：%s' ;;
    en:no_binary) text='the package has no zedext executable: %s' ;;
    zh:installed) text='已安装：%s（zedext %s，target=%s）\n' ;;
    en:installed) text='installed: %s (zedext %s, target=%s)\n' ;;
    zh:not_in_path) text='\n%s 不在 PATH 里，加一行（按你的 shell 选）：\n' ;;
    en:not_in_path) text='\n%s is not on PATH; add one line (pick your shell):\n' ;;
    zh:next_step) text='\n下一步：把 Neovim 插件加进 init.lua（五选一，片段里的 setup() 不能省）\n' ;;
    en:next_step) text='\nNext: add the Neovim plugin to init.lua (pick one of five; keep setup())\n' ;;
    zh:snippet_lazy) text='-- lazy.nvim（~/.config/nvim/lua/plugins/zedext.lua）\n' ;;
    en:snippet_lazy) text='-- lazy.nvim (~/.config/nvim/lua/plugins/zedext.lua)\n' ;;
    zh:snippet_vim_pack) text='-- vim.pack（Neovim 0.12+，init.lua）\n' ;;
    en:snippet_vim_pack) text='-- vim.pack (Neovim 0.12+, init.lua)\n' ;;
    zh:snippet_vim_plug) text='" vim-plug（init.vim；已有 plug#begin/end 就只抄 Plug 行和最后的 lua 行）\n' ;;
    en:snippet_vim_plug) text='" vim-plug (init.vim; if you already have plug#begin/end, copy only the Plug line and the last lua line)\n' ;;
    zh:snippet_dein) text='" dein.vim（init.vim，最后一行是 lua 代码）\n' ;;
    en:snippet_dein) text='" dein.vim (init.vim; the last line is lua code)\n' ;;
    zh:snippet_mini_deps) text='-- mini.deps（init.lua）\n' ;;
    en:snippet_mini_deps) text='-- mini.deps (init.lua)\n' ;;
    zh:search_order) text='插件依次找 <插件目录>/bin/zedext、<插件目录>/target/release/zedext，最后才是 PATH 里的 zedext：\n' ;;
    en:search_order) text='the plugin looks for <plugin dir>/bin/zedext, then <plugin dir>/target/release/zedext, and only then zedext on PATH:\n' ;;
    zh:in_path_ok) text='  %s 已在 PATH 里，插件自己就能找到，setup() 就够。\n' ;;
    en:in_path_ok) text='  %s is on PATH, so the plugin finds it by itself; setup() is enough.\n' ;;
    zh:not_in_path_head) text='  %s 不在 PATH 里，插件找不到它——三选一：\n' ;;
    en:not_in_path_head) text='  %s is not on PATH so the plugin cannot find it — pick one:\n' ;;
    zh:not_in_path_1) text='    1) 把上面那行 export 写进 shell 配置，重开 shell\n' ;;
    en:not_in_path_1) text='    1) put that export line into your shell config and reopen the shell\n' ;;
    zh:not_in_path_2) text='    2) 显式指定：config = function() require("zedext").setup({ bin = "%s" }) end\n' ;;
    en:not_in_path_2) text='    2) pass it explicitly: config = function() require("zedext").setup({ bin = "%s" }) end\n' ;;
    zh:not_in_path_3) text='    3) 装进插件目录：install.sh --bin-dir <插件目录>/bin\n' ;;
    en:not_in_path_3) text='    3) install into the plugin directory: install.sh --bin-dir <plugin dir>/bin\n' ;;
    zh:docs) text='  文档: https://github.com/dalingng/neovim-zedext\n' ;;
    en:docs) text='  docs: https://github.com/dalingng/neovim-zedext\n' ;;
    *) text="%s" ;;
  esac
  # 带参数的走格式串；不带参数的整行文案可能以 `--` 开头（vim 注释行），
  # 那种当格式串会被 printf 当成选项，所以按 %b 只展开 \n 这类转义。
  if [ $# -eq 0 ]; then
    printf '%b' "$text"
  else
    printf "$text" "$@"
  fi
}

DEFAULT_BASE_URL="https://github.com/dalingng/neovim-zedext"

die() {
  t err_prefix "$1" >&2
  exit 1
}

usage() {
  if [ "$lang" = zh ]; then
    cat <<'EOF'
zedext CLI 安装脚本（Linux / macOS）

用法:
  install.sh                       装最新 release
  install.sh --version <X>         装指定版本（1.2.3 或 v1.2.3 都认）
  install.sh --bin-dir <目录>      装到哪，缺省 ${ZEDEXT_BIN_DIR:-$HOME/.local/bin}
  install.sh --dry-run             只打印解析结果，不下载二进制、不写盘
  install.sh --help                看这页

选项:
  --version <X>   从 /releases/download/v<X>/ 取包
  --bin-dir <目录> 目标目录，不存在会 mkdir -p；装完不在 PATH 里只打印 export 提示
  --dry-run       打印 os / arch / target / 版本 / 下载 URL / 安装路径
  --help          用法、支持的平台、卸载方法、装完 CLI 之后做什么

支持的平台（只做 release.yml 真产出的四个 target）:
  Linux x86_64         -> x86_64-unknown-linux-gnu
  Linux arm64          -> aarch64-unknown-linux-gnu
  macOS Intel          -> x86_64-apple-darwin
  macOS Apple Silicon  -> aarch64-apple-darwin
  Windows 原生不支持；Windows 用户请在 WSL 里按 Linux 装。

校验:
  优先 sha256sum，macOS 上退回 shasum -a 256；两个都没有就报错退出，不跳过校验。
  下载优先 curl，没有就用 wget；包先落到临时目录，校验通过才挪进 <bin-dir>。

卸载:
  rm <bin-dir>/zedext

装完 CLI 之后:
  Neovim 插件不在本脚本范围，用 lazy.nvim / vim.pack 装
  装完会打印五段可直接粘贴的 init.lua 片段（lazy.nvim / vim.pack /
  vim-plug / dein.vim / mini.deps），都带 setup()，复制即可
  https://github.com/dalingng/neovim-zedext

输出语言:
  ZEDEXT_LANG      zh / en / auto（缺省 auto：按 LC_ALL → LC_MESSAGES → LANG，
                   zh 前缀说中文，其余（含 C / POSIX）说英文）

测试用（不是用户功能，别写进自己的脚本）:
  ZEDEXT_OS       覆盖 uname -s 的探测结果（如 Linux / Darwin）
  ZEDEXT_ARCH     覆盖 uname -m 的探测结果（如 x86_64 / arm64）
  ZEDEXT_BASE_URL 覆盖下载基址（本地夹具可给 file:///path/to/fixture）
  ZEDEXT_LANG     固定输出语言（zh / en / auto），CI 里断言文案用
EOF
  else
    cat <<'EOF'
zedext CLI installer (Linux / macOS)

Usage:
  install.sh                       install the latest release
  install.sh --version <X>         install a specific version (1.2.3 or v1.2.3)
  install.sh --bin-dir <dir>       where to install; defaults to ${ZEDEXT_BIN_DIR:-$HOME/.local/bin}
  install.sh --dry-run             print the resolved values only; no download, no writes
  install.sh --help                this page

Options:
  --version <X>   fetch the package from /releases/download/v<X>/
  --bin-dir <dir> target directory, created with mkdir -p; if it is not on PATH we only print an export hint
  --dry-run       print os / arch / target / version / download URL / install path
  --help          usage, supported platforms, uninstall, what to do after installing the CLI

Supported platforms (the four targets release.yml really publishes):
  Linux x86_64         -> x86_64-unknown-linux-gnu
  Linux arm64          -> aarch64-unknown-linux-gnu
  macOS Intel          -> x86_64-apple-darwin
  macOS Apple Silicon  -> aarch64-apple-darwin
  Native Windows is not supported; Windows users install with Linux steps inside WSL.

Verification:
  sha256sum first, shasum -a 256 on macOS; if neither exists we fail instead of skipping the check.
  curl for downloads, wget as fallback; the package lands in a temp dir and is moved into
  <bin-dir> only after the checksum matches.

Uninstall:
  rm <bin-dir>/zedext

After installing the CLI:
  The Neovim plugin is out of scope for this script; install it with lazy.nvim / vim.pack
  We print five paste-ready init.lua snippets (lazy.nvim / vim.pack /
  vim-plug / dein.vim / mini.deps), each with setup(); copy one and go
  https://github.com/dalingng/neovim-zedext

Output language:
  ZEDEXT_LANG      zh / en / auto (default auto: LC_ALL → LC_MESSAGES → LANG,
                   a zh prefix means Chinese, anything else — C / POSIX included — means English)

Test hooks (not user features; do not put these in your own scripts):
  ZEDEXT_OS       override the uname -s probe (e.g. Linux / Darwin)
  ZEDEXT_ARCH     override the uname -m probe (e.g. x86_64 / arm64)
  ZEDEXT_BASE_URL override the download base (local fixtures can pass file:///path/to/fixture)
  ZEDEXT_LANG     pin the output language (zh / en / auto); CI asserts on the text
EOF
  fi
}

# ---- 平台探测 -------------------------------------------------------------

# $1=os $2=arch；认不出返回 1。
target_for() {
  case "$1/$2" in
    Linux/x86_64) printf '%s\n' 'x86_64-unknown-linux-gnu' ;;
    Linux/aarch64 | Linux/arm64) printf '%s\n' 'aarch64-unknown-linux-gnu' ;;
    Darwin/x86_64) printf '%s\n' 'x86_64-apple-darwin' ;;
    Darwin/arm64) printf '%s\n' 'aarch64-apple-darwin' ;;
    *) return 1 ;;
  esac
}

supported_platforms() {
  cat <<'EOF'
  Linux x86_64         -> x86_64-unknown-linux-gnu
  Linux arm64          -> aarch64-unknown-linux-gnu
  macOS Intel          -> x86_64-apple-darwin
  macOS Apple Silicon  -> aarch64-apple-darwin
EOF
}

# ---- 下载与校验 -----------------------------------------------------------

# 取文本到 stdout（最新版的版本号要读 sha256sums.txt 才知道）。
fetch_text() {
  local url=$1
  if command -v curl >/dev/null 2>&1; then
    case "$url" in
      http://* | https://*) curl -fsSL --retry 2 "$url" ;;
      *) curl -fsSL "$url" ;;
    esac
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O - "$url"
  else
    t no_fetch "$url" >&2
    printf '\n' >&2
    return 1
  fi
}

# 下载到文件；失败返回非 0（错误信息由调用方补上下文）。
fetch_file() {
  local url=$1 dest=$2
  if command -v curl >/dev/null 2>&1; then
    case "$url" in
      http://* | https://*) curl -fsSL --retry 2 -o "$dest" "$url" ;;
      *) curl -fsSL -o "$dest" "$url" ;;
    esac
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$dest" "$url"
  else
    printf 'install.sh: 错误：找不到 curl 或 wget，无法下载 %s\n' "$url" >&2
    return 1
  fi
}

# 校验工具先确认存在：没有就早失败，别下完才发现校验不了。
require_sha256_tool() {
  if command -v sha256sum >/dev/null 2>&1; then
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    return 0
  fi
  die "$(t no_sha)"
}

sha256_of() {
  local file=$1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    die "$(t no_sha_short)"
  fi
}

# $1=sums 文本 $2=文件名；找不到输出空。
expected_sum() {
  printf '%s\n' "$1" | awk -v f="$2" '($2 == f || $2 == "*" f) { print $1; exit }'
}

# $1=sums 文本 $2=target；按 `zedext-<版本>-<target>.tar.gz` 找资产名，找不到输出空。
asset_for_target() {
  printf '%s\n' "$1" | awk -v suffix="-$2.tar.gz" '
    index($2, "zedext-") == 1 && substr($2, length($2) - length(suffix) + 1) == suffix {
      print $2
      exit
    }'
}

# ---- 主流程 ---------------------------------------------------------------

version=''
bin_dir="${ZEDEXT_BIN_DIR:-$HOME/.local/bin}"
dry_run=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ $# -ge 2 ] || die "$(t arg_version)"
      version=$2
      shift 2
      ;;
    --version=*)
      version=${1#--version=}
      shift
      ;;
    --bin-dir)
      [ $# -ge 2 ] || die "$(t arg_bin_dir)"
      bin_dir=$2
      shift 2
      ;;
    --bin-dir=*)
      bin_dir=${1#--bin-dir=}
      shift
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "$(t arg_unknown "$1")"
      ;;
  esac
done

# 1.2.3 与 v1.2.3 都认。
version=${version#v}

os="${ZEDEXT_OS:-$(uname -s)}"
arch="${ZEDEXT_ARCH:-$(uname -m)}"
target=$(target_for "$os" "$arch") || {
  t platform_unsupported "$os" "$arch" >&2
  supported_platforms >&2
  exit 1
}

base_url="${ZEDEXT_BASE_URL:-$DEFAULT_BASE_URL}"
base_url=${base_url%/}

if [ -n "$version" ]; then
  release_base="$base_url/releases/download/v$version"
  asset="zedext-$version-$target.tar.gz"
else
  release_base="$base_url/releases/latest/download"
  asset=''
fi
sums_url="$release_base/sha256sums.txt"

# 最新版：先读 sha256sums.txt 解出版本与资产名。
if [ -z "$asset" ]; then
  sums_text=$(fetch_text "$sums_url") || die "$(t latest_fetch_failed "$sums_url")"
  asset=$(asset_for_target "$sums_text" "$target")
  if [ -z "$asset" ]; then
    t latest_no_asset "$target" "$sums_url" >&2
    supported_platforms >&2
    exit 1
  fi
  version=${asset#zedext-}
  version=${version%"-"$target".tar.gz"}
fi

asset_url="$release_base/$asset"

if [ "$dry_run" -eq 1 ]; then
  printf 'os:       %s\n' "$os"
  printf 'arch:     %s\n' "$arch"
  printf 'target:   %s\n' "$target"
  printf 'version:  %s\n' "$version"
  printf 'sums:     %s\n' "$sums_url"
  printf 'asset:    %s\n' "$asset"
  printf 'url:      %s\n' "$asset_url"
  printf 'bin-dir:  %s\n' "$bin_dir"
  printf 'binary:   %s\n' "$bin_dir/zedext"
  exit 0
fi

require_sha256_tool

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/zedext-install.XXXXXX")
cleanup() {
  [ -n "${tmpdir:-}" ] && rm -rf "$tmpdir"
}
trap cleanup EXIT INT TERM

if ! fetch_text "$sums_url" >"$tmpdir/sha256sums.txt"; then
  t sums_fetch_failed "$sums_url" "$version" "$target" >&2
  supported_platforms >&2
  exit 1
fi
sums_text=$(cat "$tmpdir/sha256sums.txt")

asset=$(asset_for_target "$sums_text" "$target")
if [ -z "$asset" ]; then
  t sums_no_asset "$sums_url" "$target" "$version" >&2
  supported_platforms >&2
  exit 1
fi
expected=$(expected_sum "$sums_text" "$asset")
if [ -z "$expected" ]; then
  t sums_no_record "$sums_url" "$asset" >&2
  exit 1
fi
asset_url="$release_base/$asset"

fetch_file "$asset_url" "$tmpdir/$asset" ||
  die "$(t download_failed "$asset_url" "$target")"

actual=$(sha256_of "$tmpdir/$asset")
if [ "$actual" != "$expected" ]; then
  t sha_mismatch "$asset" "$expected" "$actual" >&2
  exit 1
fi

tar -xzf "$tmpdir/$asset" -C "$tmpdir" ||
  die "$(t untar_failed "$asset")"
[ -f "$tmpdir/zedext" ] || die "$(t no_binary "$asset")"

mkdir -p "$bin_dir"
staged="$bin_dir/.zedext.$$"
cp "$tmpdir/zedext" "$staged"
chmod +x "$staged"
mv -f "$staged" "$bin_dir/zedext"

t installed "$bin_dir/zedext" "$version" "$target"

in_path=0
case ":$PATH:" in
  *":$bin_dir:"*) in_path=1 ;;
  *)
    t not_in_path "$bin_dir"
    printf '  export PATH="%s:$PATH"\n' "$bin_dir"
    ;;
esac

t next_step

# 片段里的仓库地址用真 GitHub；ZEDEXT_BASE_URL 只影响二进制下载，不写进插件配置。
# 只有注释行跟语言走，代码行两种语言完全一样——所以代码块只写一份，注释用 t 打印。
snippets() {
  printf '\n'
  t snippet_lazy
  cat <<EOF
return {
  "$DEFAULT_BASE_URL",
  config = function()
    require("zedext").setup()
  end,
}

EOF
  t snippet_vim_pack
  cat <<EOF
vim.pack.add({ "$DEFAULT_BASE_URL" })
require("zedext").setup()

EOF
  t snippet_vim_plug
  cat <<'EOF'
call plug#begin()
Plug 'dalingng/neovim-zedext'
call plug#end()
lua require("zedext").setup()

EOF
  t snippet_dein
  cat <<'EOF'
call dein#add('dalingng/neovim-zedext')
lua require("zedext").setup()

EOF
  t snippet_mini_deps
  cat <<EOF
MiniDeps.add({ source = "$DEFAULT_BASE_URL" })
require("zedext").setup()

EOF
}

snippets

t search_order
if [ "$in_path" = 1 ]; then
  t in_path_ok "$bin_dir"
else
  t not_in_path_head "$bin_dir"
  t not_in_path_1
  t not_in_path_2 "$bin_dir/zedext"
  t not_in_path_3
fi
t docs
