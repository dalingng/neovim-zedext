#!/usr/bin/env bash
# install.sh 的端到端测试：不联网、不装东西，夹具全在临时目录里造。
# 跑法：bash tests/shell/install_test.sh
# 覆盖：语法/禁用构造静态检查、--help、四种平台的 --dry-run、不支持平台、
# 真装（file:// 夹具，固定版本与 latest 两条路径）、幂等、嵌套 bin-dir、PATH 提示、
# 校验不符（含旧版本不被替换）、缺资产、shasum 兜底、两个校验工具都没有、未知参数。
set -uo pipefail

# 这个脚本里的断言按中文文案写的：CI 的 LANG 常常是 C 或没设，不钉死语言就会全变英文。
# 语言相关的用例自己显式传 ZEDEXT_LANG=en 或 env -u ZEDEXT_LANG ... 验 auto。
export ZEDEXT_LANG=${ZEDEXT_LANG:-zh}

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT="$ROOT/install.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/zedext-install-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

passed=0
failed=0

ok() {
  passed=$((passed + 1))
  printf 'ok - %s\n' "$1"
}

no() {
  failed=$((failed + 1))
  printf 'not ok - %s\n' "$1"
  if [ $# -gt 1 ]; then
    printf '    %s\n' "$2"
  fi
}

assert_eq() { # 名字 实际 期望
  if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "期望 [$3]，实际 [$2]"; fi
}

assert_contains() { # 名字 输出 片段
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) no "$1" "输出里没有 [$3]：[${2}]" ;;
  esac
}

assert_not_contains() { # 名字 输出 片段
  case "$2" in
    *"$3"*) no "$1" "输出里不该有 [$3]：[${2}]" ;;
    *) ok "$1" ;;
  esac
}

# 跑一条命令，捕获合并输出到 $out、退出码到 $code（不因非 0 退出测试脚本）。
run() {
  out=$("$@" 2>&1)
  code=$?
}

# 夹具：造一个假 release（下载目录 + latest 目录各一份），包内是一个打印版本号的 stub。
sum_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

make_fixture() { # 基目录 版本 target
  local base=$1 version=$2 target=$3 dir="$1/releases/download/v$2"
  mkdir -p "$dir" "$WORK/pkg-$2-$3"
  printf '#!/bin/sh\necho "zedext %s"\n' "$version" >"$WORK/pkg-$2-$3/zedext"
  chmod +x "$WORK/pkg-$2-$3/zedext"
  tar -czf "$dir/zedext-$version-$target.tar.gz" -C "$WORK/pkg-$2-$3" zedext
  printf '%s  %s\n' "$(sum_of "$dir/zedext-$version-$target.tar.gz")" "zedext-$version-$target.tar.gz" \
    >"$dir/sha256sums.txt"
  mkdir -p "$base/releases/latest/download"
  cp "$dir/zedext-$version-$target.tar.gz" "$base/releases/latest/download/"
  cp "$dir/sha256sums.txt" "$base/releases/latest/download/"
}

# 造一个只含部分工具的 PATH 目录（模拟 macOS 没有 sha256sum / 模拟两个都没有）。
tool_path() { # 要排除的工具名（空格分隔）
  local exclude=$1 dir="$WORK/path-$RANDOM$RANDOM" tool path
  mkdir -p "$dir"
  for tool in bash sh env uname mktemp mkdir cp chmod mv rm tar gzip awk cat grep sed curl wget sha256sum shasum; do
    case " $exclude " in
      *" $tool "*) continue ;;
    esac
    path=$(command -v "$tool" 2>/dev/null) || continue
    ln -s "$path" "$dir/$tool"
  done
  printf '%s\n' "$dir"
}

# ---- 静态检查 -------------------------------------------------------------

run bash -n "$SCRIPT"
assert_eq "install.sh 语法（bash -n）" "$code" "0"

forbidden='mapfile|readarray|declare -A|\$\{[A-Za-z_]+,,\}|\$\{[A-Za-z_]+\^\^\}|\[\[ -v '
if grep -nE "$forbidden" "$SCRIPT" >/dev/null 2>&1; then
  no "bash 3.2 兼容：无禁用构造" "$(grep -nE "$forbidden" "$SCRIPT" | head -3)"
else
  ok "bash 3.2 兼容：无禁用构造（mapfile/readarray/declare -A/大小写展开/[[ -v ]]）"
fi

run "$SCRIPT" --help
assert_eq "--help 退出码" "$code" "0"
assert_contains "--help 列出四种 target" "$out" "aarch64-apple-darwin"
assert_contains "--help 列出 --bin-dir" "$out" "--bin-dir"
assert_contains "--help 写卸载方法" "$out" "rm <bin-dir>/zedext"
assert_contains "--help 交代测试钩子" "$out" "ZEDEXT_BASE_URL"
assert_contains "--help 交代装完打印 init.lua 片段" "$out" "init.lua 片段"
assert_contains "--help 交代输出语言开关" "$out" "ZEDEXT_LANG"

# ---- 输出语言（#87）：ZEDEXT_LANG 显式指定，或按 LC_ALL → LC_MESSAGES → LANG 自动判 ------

run env ZEDEXT_LANG=en "$SCRIPT" --help
assert_eq "ZEDEXT_LANG=en 的 --help 退出码" "$code" "0"
assert_contains "ZEDEXT_LANG=en 的 --help 是英文" "$out" "zedext CLI installer (Linux / macOS)"
assert_not_contains "ZEDEXT_LANG=en 的 --help 里没有中文标题" "$out" "安装脚本（Linux"
assert_contains "英文 --help 也写 ZEDEXT_LANG" "$out" "Output language"

run env ZEDEXT_LANG=zh "$SCRIPT" --help
assert_contains "ZEDEXT_LANG=zh 的 --help 是中文" "$out" "zedext CLI 安装脚本（Linux / macOS）"

# auto：LC_ALL 优先于 LANG；C / POSIX 当没设，继续往下找
run env -u ZEDEXT_LANG -u LC_ALL -u LC_MESSAGES LANG=zh_TW.UTF-8 "$SCRIPT" --help
assert_contains "LANG=zh_TW.UTF-8 自动走中文" "$out" "zedext CLI 安装脚本"
run env -u ZEDEXT_LANG -u LC_ALL -u LC_MESSAGES LANG=en_US.UTF-8 "$SCRIPT" --help
assert_contains "LANG=en_US.UTF-8 自动走英文" "$out" "zedext CLI installer"
run env -u ZEDEXT_LANG -u LC_ALL -u LC_MESSAGES LANG=C "$SCRIPT" --help
assert_contains "LANG=C 走英文" "$out" "zedext CLI installer"
run env -u ZEDEXT_LANG -u LC_MESSAGES LC_ALL=zh_CN.UTF-8 LANG=en_US.UTF-8 "$SCRIPT" --help
assert_contains "LC_ALL 压过 LANG" "$out" "zedext CLI 安装脚本"

# ---- --dry-run：四种平台 --------------------------------------------------

FIX="$WORK/fixture"
make_fixture "$FIX" 9.9.9 x86_64-unknown-linux-gnu
FIX_URL="file://$FIX"

dry_run() { # os arch
  ZEDEXT_OS=$1 ZEDEXT_ARCH=$2 ZEDEXT_BASE_URL=$FIX_URL "$SCRIPT" --version 9.9.9 \
    --bin-dir "$WORK/bin-dry" --dry-run
}

run dry_run Linux x86_64
assert_eq "dry-run Linux/x86_64 退出码" "$code" "0"
assert_contains "dry-run Linux/x86_64 target" "$out" "target:   x86_64-unknown-linux-gnu"
assert_contains "dry-run Linux/x86_64 URL" "$out" \
  "url:      file://$FIX/releases/download/v9.9.9/zedext-9.9.9-x86_64-unknown-linux-gnu.tar.gz"
assert_contains "dry-run 打印安装路径" "$out" "binary:   $WORK/bin-dry/zedext"

run dry_run Linux arm64
assert_contains "dry-run Linux/arm64 target" "$out" "target:   aarch64-unknown-linux-gnu"
run dry_run Darwin x86_64
assert_contains "dry-run Darwin/x86_64 target" "$out" "target:   x86_64-apple-darwin"
run dry_run Darwin arm64
assert_contains "dry-run Darwin/arm64 target" "$out" "target:   aarch64-apple-darwin"

run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" --dry-run
assert_eq "dry-run 不带 --version 退出码" "$code" "0"
assert_contains "dry-run latest 从 sha256sums.txt 解出版本" "$out" "version:  9.9.9"

run env ZEDEXT_OS=FreeBSD ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" --dry-run
assert_not_contains "dry-run 不打印插件安装片段" "$out" "MiniDeps.add"
if [ "$code" -ne 0 ]; then ok "不支持的平台退出码非 0"; else no "不支持的平台退出码非 0" "退出码 $code"; fi
assert_contains "不支持的平台点名支持列表" "$out" "x86_64-unknown-linux-gnu"

# ---- 真装：固定版本 -------------------------------------------------------

BIN="$WORK/bin"
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$BIN"
assert_eq "固定版本安装退出码" "$code" "0"
if [ -x "$BIN/zedext" ]; then ok "装出可执行的 $BIN/zedext"; else no "装出可执行的 $BIN/zedext" "$out"; fi
run "$BIN/zedext"
assert_eq "装出来的二进制能跑" "$out" "zedext 9.9.9"

run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$WORK/bin-snippets"
assert_eq "装完打印片段的安装退出码" "$code" "0"
assert_contains "片段覆盖 lazy.nvim" "$out" "lazy.nvim"
assert_contains "片段覆盖 vim.pack" "$out" "vim.pack.add"
assert_contains "片段覆盖 vim-plug" "$out" "Plug 'dalingng/neovim-zedext'"
assert_contains "vim-plug 片段提醒已有 plug#begin/end 时只抄 Plug 行" "$out" \
  "已有 plug#begin/end 就只抄 Plug 行和最后的 lua 行"
assert_contains "片段覆盖 dein.vim" "$out" "dein#add"
assert_contains "片段覆盖 mini.deps" "$out" "MiniDeps.add"
assert_contains "片段里的仓库地址是真 GitHub" "$out" "https://github.com/dalingng/neovim-zedext"
assert_eq "五段片段各带一行 require(\"zedext\").setup()" \
  "$(printf '%s\n' "$out" | grep -c 'require("zedext")\.setup()')" "5"
assert_contains "bin 不在 PATH 的三选一提示保留" "$out" "三选一"

# 装完的五段 init.lua 片段：注释跟语言走，代码两种语言一样
run env ZEDEXT_LANG=en ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" \
  "$SCRIPT" --version 9.9.9 --bin-dir "$WORK/bin-en"
assert_eq "ZEDEXT_LANG=en 的安装退出码" "$code" "0"
assert_contains "英文装完提示是英文" "$out" "Next: add the Neovim plugin to init.lua"
assert_contains "英文 vim-plug 片段注释" "$out" \
  "vim-plug (init.vim; if you already have plug#begin/end, copy only the Plug line"
assert_contains "英文 dein 片段注释" "$out" "dein.vim (init.vim; the last line is lua code)"
assert_contains "英文 lazy.nvim 片段注释" "$out" "lazy.nvim (~/.config/nvim/lua/plugins/zedext.lua)"
assert_contains "英文 vim.pack 片段注释" "$out" "vim.pack (Neovim 0.12+, init.lua)"
assert_contains "英文 mini.deps 片段注释" "$out" "mini.deps (init.lua)"
assert_eq "英文输出里五段还是五行 setup()" \
  "$(printf '%s\n' "$out" | grep -c 'require("zedext")\.setup()')" "5"
for word in 已安装 下一步 插件依次 文档: 三选一; do
  assert_not_contains "英文输出里没有中文「$word」" "$out" "$word"
done

run env ZEDEXT_LANG=zh ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" \
  "$SCRIPT" --version 9.9.9 --bin-dir "$WORK/bin-zh"
assert_eq "ZEDEXT_LANG=zh 的安装退出码" "$code" "0"
assert_contains "中文装完提示是中文" "$out" "下一步：把 Neovim 插件加进 init.lua"
assert_contains "中文 vim-plug 片段注释" "$out" \
  "vim-plug（init.vim；已有 plug#begin/end 就只抄 Plug 行和最后的 lua 行）"
assert_eq "中文输出里五段还是五行 setup()" \
  "$(printf '%s\n' "$out" | grep -c 'require("zedext")\.setup()')" "5"

# 版本号带 v 也认
BINV="$WORK/bin-v"
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version v9.9.9 --bin-dir "$BINV"
assert_eq "--version v9.9.9 也认" "$code" "0"

# 幂等：重复装同一个版本不报错
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$BIN"
assert_eq "重复安装幂等" "$code" "0"

# 不带 --version：走 latest 目录，版本从 sha256sums.txt 解出来
BINL="$WORK/bin-latest"
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" --bin-dir "$BINL"
assert_eq "latest 安装退出码" "$code" "0"
run "$BINL/zedext"
assert_eq "latest 安装解出版本" "$out" "zedext 9.9.9"

# 嵌套 bin-dir 自动创建
BINN="$WORK/deep/a/b"
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$BINN"
assert_eq "嵌套 bin-dir 自动创建" "$code" "0"
if [ -x "$BINN/zedext" ]; then ok "嵌套 bin-dir 里装上二进制"; else no "嵌套 bin-dir 里装上二进制" "$out"; fi

# PATH 提示只打印，不在 PATH 里时出现
assert_contains "bin-dir 不在 PATH 时打印 export 提示" "$out" "export PATH="
assert_contains "装完提示把 bin 指给插件（指向实际安装路径）" "$out" "setup({ bin = \"$BINN/zedext\" })"
run env PATH="$BIN:$PATH" ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" \
  "$SCRIPT" --version 9.9.9 --bin-dir "$BIN"
assert_not_contains "bin-dir 已在 PATH 时不打印提示" "$out" "不在 PATH 里"

# ---- 校验失败：旧版本不能被换掉，也不留半个二进制 -------------------------

FIXBAD="$WORK/fixture-bad"
make_fixture "$FIXBAD" 9.9.9 x86_64-unknown-linux-gnu
mkdir -p "$WORK/pkg-bad"
printf '#!/bin/sh\necho "tampered"\n' >"$WORK/pkg-bad/zedext"
chmod +x "$WORK/pkg-bad/zedext"
tar -czf "$FIXBAD/releases/download/v9.9.9/zedext-9.9.9-x86_64-unknown-linux-gnu.tar.gz" \
  -C "$WORK/pkg-bad" zedext

BINOLD="$WORK/bin-old"
mkdir -p "$BINOLD"
printf '#!/bin/sh\necho "old"\n' >"$BINOLD/zedext"
chmod +x "$BINOLD/zedext"

run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="file://$FIXBAD" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$BINOLD"
if [ "$code" -ne 0 ]; then ok "校验不符退出码非 0"; else no "校验不符退出码非 0" "退出码 $code"; fi
assert_contains "校验不符报错点名 sha256" "$out" "sha256"
run "$BINOLD/zedext"
assert_eq "校验失败时旧二进制原样保留" "$out" "old"

BINFRESH="$WORK/bin-fresh"
run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="file://$FIXBAD" "$SCRIPT" \
  --version 9.9.9 --bin-dir "$BINFRESH"
if [ -e "$BINFRESH/zedext" ]; then no "校验失败不留半个二进制" "$(ls -l "$BINFRESH")"; else ok "校验失败不留半个二进制"; fi

# ---- 缺资产 ---------------------------------------------------------------

run env ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" \
  --version 0.0.0-nope --bin-dir "$WORK/bin-nope"
if [ "$code" -ne 0 ]; then ok "缺资产退出码非 0"; else no "缺资产退出码非 0" "退出码 $code"; fi
assert_contains "缺资产报错点名 target" "$out" "x86_64-unknown-linux-gnu"
assert_contains "缺资产报错列出支持的平台" "$out" "aarch64-apple-darwin"

# ---- 校验工具：shasum 兜底 / 两个都没有 -----------------------------------

BINSHASUM="$WORK/bin-shasum"
run env PATH="$(tool_path sha256sum)" ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 ZEDEXT_BASE_URL="$FIX_URL" \
  "$SCRIPT" --version 9.9.9 --bin-dir "$BINSHASUM"
assert_eq "没有 sha256sum 时用 shasum 兜底" "$code" "0"
run "$BINSHASUM/zedext"
assert_eq "shasum 路径装出的二进制能跑" "$out" "zedext 9.9.9"

run env PATH="$(tool_path 'sha256sum shasum')" ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 \
  ZEDEXT_BASE_URL="$FIX_URL" "$SCRIPT" --version 9.9.9 --bin-dir "$WORK/bin-nosha"
if [ "$code" -ne 0 ]; then ok "两个校验工具都没有时退出码非 0"; else no "两个校验工具都没有时退出码非 0" "退出码 $code"; fi
assert_contains "两个校验工具都没有时报错说明" "$out" "shasum"

# 不给 ZEDEXT_BASE_URL 时默认走 GitHub 真地址（dry-run 不联网）
run env -u ZEDEXT_BASE_URL ZEDEXT_OS=Linux ZEDEXT_ARCH=x86_64 "$SCRIPT" --version 9.9.9 --dry-run
assert_contains "默认下载基址是 GitHub 仓库" "$out" \
  "https://github.com/dalingng/neovim-zedext/releases/download/v9.9.9/"

# ---- 参数与用法 -----------------------------------------------------------

run "$SCRIPT" --nope
if [ "$code" -ne 0 ]; then ok "未知参数退出码非 0"; else no "未知参数退出码非 0" "退出码 $code"; fi
assert_contains "未知参数指向 --help" "$out" "--help"

run "$SCRIPT" --version
if [ "$code" -ne 0 ]; then ok "--version 缺参数退出码非 0"; else no "--version 缺参数退出码非 0" "退出码 $code"; fi

# ---- 汇总 -----------------------------------------------------------------

printf '\n%d passed / %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
