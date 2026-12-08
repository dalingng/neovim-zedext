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

DEFAULT_BASE_URL="https://github.com/dalingng/neovim-zedext"

die() {
  printf 'install.sh: 错误：%s\n' "$1" >&2
  exit 1
}

usage() {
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

测试用（不是用户功能，别写进自己的脚本）:
  ZEDEXT_OS       覆盖 uname -s 的探测结果（如 Linux / Darwin）
  ZEDEXT_ARCH     覆盖 uname -m 的探测结果（如 x86_64 / arm64）
  ZEDEXT_BASE_URL 覆盖下载基址（本地夹具可给 file:///path/to/fixture）
EOF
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
    printf 'install.sh: 错误：找不到 curl 或 wget，无法下载 %s\n' "$url" >&2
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
  die "没有 sha256sum 也没有 shasum，无法校验下载的包；请先装 coreutils（Linux）或 Perl（macOS 自带 shasum）"
}

sha256_of() {
  local file=$1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    die "没有 sha256sum 也没有 shasum，无法校验下载的包"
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
      [ $# -ge 2 ] || die "--version 后面要跟版本号"
      version=$2
      shift 2
      ;;
    --version=*)
      version=${1#--version=}
      shift
      ;;
    --bin-dir)
      [ $# -ge 2 ] || die "--bin-dir 后面要跟目录"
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
      die "未知参数：$1（--help 看用法）"
      ;;
  esac
done

# 1.2.3 与 v1.2.3 都认。
version=${version#v}

os="${ZEDEXT_OS:-$(uname -s)}"
arch="${ZEDEXT_ARCH:-$(uname -m)}"
target=$(target_for "$os" "$arch") || {
  printf 'install.sh: 错误：不支持的平台 %s/%s；只支持：\n' "$os" "$arch" >&2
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
  sums_text=$(fetch_text "$sums_url") || die "取不到 $sums_url；确认仓库有 release，或用 --version 指定版本"
  asset=$(asset_for_target "$sums_text" "$target")
  if [ -z "$asset" ]; then
    printf 'install.sh: 错误：最新 release 里没有 target=%s 的包（看了 %s）；只支持：\n' "$target" "$sums_url" >&2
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
  printf 'install.sh: 错误：下载校验文件失败：%s（版本 %s，target=%s）；\n这个版本没有发布产物，或网络不通。只支持：\n' \
    "$sums_url" "$version" "$target" >&2
  supported_platforms >&2
  exit 1
fi
sums_text=$(cat "$tmpdir/sha256sums.txt")

asset=$(asset_for_target "$sums_text" "$target")
if [ -z "$asset" ]; then
  printf 'install.sh: 错误：%s 里没有 target=%s 的包（版本 %s）；只支持：\n' "$sums_url" "$target" "$version" >&2
  supported_platforms >&2
  exit 1
fi
expected=$(expected_sum "$sums_text" "$asset")
if [ -z "$expected" ]; then
  printf 'install.sh: 错误：%s 里没有 %s 的 sha256 记录，不跳过校验\n' "$sums_url" "$asset" >&2
  exit 1
fi
asset_url="$release_base/$asset"

fetch_file "$asset_url" "$tmpdir/$asset" ||
  die "下载失败：$asset_url（target=$target）"

actual=$(sha256_of "$tmpdir/$asset")
if [ "$actual" != "$expected" ]; then
  printf 'install.sh: 错误：sha256 校验不符：%s\n  期望 %s\n  实际 %s\n' "$asset" "$expected" "$actual" >&2
  exit 1
fi

tar -xzf "$tmpdir/$asset" -C "$tmpdir" ||
  die "解包失败：$asset（不是有效的 tar.gz？）"
[ -f "$tmpdir/zedext" ] || die "包里没有 zedext 可执行文件：$asset"

mkdir -p "$bin_dir"
staged="$bin_dir/.zedext.$$"
cp "$tmpdir/zedext" "$staged"
chmod +x "$staged"
mv -f "$staged" "$bin_dir/zedext"

printf '已安装：%s（zedext %s，target=%s）\n' "$bin_dir/zedext" "$version" "$target"

in_path=0
case ":$PATH:" in
  *":$bin_dir:"*) in_path=1 ;;
  *)
    printf '\n%s 不在 PATH 里，加一行（按你的 shell 选）：\n' "$bin_dir"
    printf '  export PATH="%s:$PATH"\n' "$bin_dir"
    ;;
esac

printf '\n下一步：把 Neovim 插件加进 init.lua（五选一，片段里的 setup() 不能省）\n'

# 片段里的仓库地址用真 GitHub；ZEDEXT_BASE_URL 只影响二进制下载，不写进插件配置。
cat <<EOF

-- lazy.nvim（~/.config/nvim/lua/plugins/zedext.lua）
return {
  "$DEFAULT_BASE_URL",
  config = function()
    require("zedext").setup()
  end,
}

-- vim.pack（Neovim 0.12+，init.lua）
vim.pack.add({ "$DEFAULT_BASE_URL" })
require("zedext").setup()

" vim-plug（init.vim；已有 plug#begin/end 就只抄 Plug 行和最后的 lua 行）
call plug#begin()
Plug 'dalingng/neovim-zedext'
call plug#end()
lua require("zedext").setup()

" dein.vim（init.vim，最后一行是 lua 代码）
call dein#add('dalingng/neovim-zedext')
lua require("zedext").setup()

-- mini.deps（init.lua）
MiniDeps.add({ source = "$DEFAULT_BASE_URL" })
require("zedext").setup()

EOF

printf '插件依次找 <插件目录>/bin/zedext、<插件目录>/target/release/zedext，最后才是 PATH 里的 zedext：\n'
if [ "$in_path" = 1 ]; then
  printf '  %s 已在 PATH 里，插件自己就能找到，setup() 就够。\n' "$bin_dir"
else
  printf '  %s 不在 PATH 里，插件找不到它——三选一：\n' "$bin_dir"
  printf '    1) 把上面那行 export 写进 shell 配置，重开 shell\n'
  printf '    2) 显式指定：config = function() require("zedext").setup({ bin = "%s" }) end\n' \
    "$bin_dir/zedext"
  printf '    3) 装进插件目录：install.sh --bin-dir <插件目录>/bin\n'
fi
printf '  文档: https://github.com/dalingng/neovim-zedext\n'
