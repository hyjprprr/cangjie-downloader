#!/usr/bin/env bash
# 单文件打包（Windows x64）：产出 dist-single/CangjieDL.exe，双击即用。
#
# 四件事：
#   ① 仓颉运行时 / std / stdx 静态链接（--static --static-std --static-libs + stdx 静态包）
#   ② C 桥编成 libcjtbridge.a 直接链进 exe（不再需要 libcjtbridge.dll）
#   ③ WebView2Loader.dll 字节编进桥，首次运行释放到 %TEMP%\cj-tauri-loader 再加载
#   ④ 页面 / 能力清单 base64 编进 exe；aria2c.exe 与 ico 作为 RT_RCDATA 资源，
#      运行时释放到 %LOCALAPPDATA%\CangjieDL\runtime（见 pack-assets.txt）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

die() { echo "[pack-single] $*" >&2; exit 1; }

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ;;
  *) die "本脚本只做 Windows 单文件包" ;;
esac

to_posix() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then cygpath -u "$p"; else printf '%s' "$p" | sed 's|\\|/|g; s|^\([A-Za-z]\):|/\L\1|'; fi
}
to_win() { printf '%s' "$1" | sed -e 's|^/\([A-Za-z]\)/|\U\1:/|'; }

# 优先用已知的 SDK 目录：环境里的 CANGJIE_HOME 可能指向旧版安装，
# 与 static/stdx 的版本不匹配时 cjpm 会解析 .cjo 失败
SDK_PICK=""
for c in "/d/tools/cangjie/sdk" "/d/Program Files (x86)/Cangjie"; do
  [ -d "$c" ] && { SDK_PICK="$c"; break; }
done
[ -n "$SDK_PICK" ] || SDK_PICK="${CANGJIE_HOME:-}"
[ -n "$SDK_PICK" ] || die "找不到仓颉 SDK，请设置 CANGJIE_HOME"
CANGJIE_HOME="$(to_posix "$SDK_PICK")"
SDK_LIB="$CANGJIE_HOME/runtime/lib/windows_x86_64_cjnative"

STDX_ROOT="$(to_posix "${CANGJIE_STDX_ROOT:-/d/tools/cangjie/stdx/windows_x86_64_cjnative}")"
STDX_STATIC="$STDX_ROOT/static/stdx"
[ -d "$STDX_STATIC" ] || die "缺 stdx 静态包: $STDX_STATIC（设 CANGJIE_STDX_ROOT）"

WEBVIEW2_SDK_ROOT="${WEBVIEW2_SDK_ROOT:-/d/tools/cangjie/webview2sdk/sdk-1.0.2365.46}"
WEBVIEW2_SDK_ROOT="$(to_posix "$WEBVIEW2_SDK_ROOT")"
WEBVIEW2_INCLUDE="$WEBVIEW2_SDK_ROOT/build/native/include"
[ -f "$WEBVIEW2_INCLUDE/WebView2.h" ] || die "缺 WebView2 头文件: $WEBVIEW2_INCLUDE/WebView2.h"

NATIVE="$ROOT/vendor/cj-tauri/native"
[ -f "$NATIVE/platforms/windows/bridge_win.c" ] || die "缺 C 桥源码"
LOADER_DLL="$NATIVE/webview2/WebView2Loader.dll"
[ -f "$LOADER_DLL" ] || die "缺 $LOADER_DLL"

for t in gcc ar objdump base64 strip windres od; do
  command -v "$t" >/dev/null 2>&1 || die "缺工具 $t（mingw-w64 与 Git Bash coreutils）"
done

OUT="$ROOT/dist-single"
WORK="$OUT/work"
APP="$WORK/app"
rm -rf "$WORK" "$OUT/CangjieDL.exe"
mkdir -p "$WORK/bridge" "$APP/src" "$OUT"

# ---------- ① 静态桥 + 内嵌 WebView2Loader ----------
LOADER_BYTES="$(stat -c%s "$LOADER_DLL")"
echo "[pack-single] 内嵌 WebView2Loader.dll（$LOADER_BYTES 字节）"
{
  printf '#define CJ_WV2_LOADER_SIZE %su\n' "$LOADER_BYTES"
  printf 'static const unsigned char CJ_WV2_LOADER_BYTES[CJ_WV2_LOADER_SIZE] = {\n'
  od -An -v -tu1 "$LOADER_DLL" | awk '{for (i = 1; i <= NF; i++) printf "0x%02x,", $i; printf "\n"}'
  printf '};\n'
} > "$WORK/bridge/webview2_loader_embed.h"

# ---------- ② 随包外部资源（aria2c / ico）----------
RC_FILE="$WORK/bridge/pack_assets.rc"
MAP_HDR="$WORK/bridge/pack_assets_map.h"
ASSET_COUNT=0
ASSET_NEXT_ID=1001
: > "$RC_FILE"
# 资源管理器里的 exe 文件图标（运行期窗口图标走 cjdl.ico 的 RCDATA 释放）
printf '1 ICON "%s"\n' "$(to_win "$ROOT/assets/icons/cjdl.ico")" >> "$RC_FILE"
{
  printf '/* 打包器生成：资源 ID -> 释放文件名 */\n'
  printf 'typedef struct {\n  int id;\n  const char *name;\n} CjPackAsset;\n'
  printf 'static const CjPackAsset CJ_PACK_ASSETS[] = {\n'
} > "$MAP_HDR"
if [ -f "$ROOT/pack-assets.txt" ]; then
  while IFS= read -r line; do
    line="$(printf '%s' "$line" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$line" in ''|'#'*) continue ;; esac
    src="$ROOT/$line"
    [ -f "$src" ] || die "pack-assets.txt 指向的资产不存在: $src"
    printf '%d RCDATA "%s"\n' "$ASSET_NEXT_ID" "$(to_win "$src")" >> "$RC_FILE"
    printf '  { %d, "%s" },\n' "$ASSET_NEXT_ID" "$(basename "$src")" >> "$MAP_HDR"
    ASSET_COUNT=$((ASSET_COUNT + 1))
    ASSET_NEXT_ID=$((ASSET_NEXT_ID + 1))
  done < "$ROOT/pack-assets.txt"
fi
printf '};\n' >> "$MAP_HDR"
[ "$ASSET_COUNT" -gt 0 ] || die "pack-assets.txt 为空"
echo "[pack-single] 内嵌随包资源 $ASSET_COUNT 个"
( cd "$WORK/bridge" && windres -O coff -i pack_assets.rc -o pack_assets.o ) || die "windres 编译资源失败"

echo "[pack-single] 编译静态桥 libcjtbridge.a"
( cd "$WORK/bridge" && gcc -c -O2 -fstack-protector-all \
    -DCJ_EMBED_WEBVIEW2_LOADER -DCJ_PACK_ASSETS_EMBEDDED \
    -I"$(to_win "$WORK/bridge")" -I"$(to_win "$NATIVE/core")" -I"$(to_win "$WEBVIEW2_INCLUDE")" \
    "$(to_win "$NATIVE/core/bridge_core.c")" "$(to_win "$NATIVE/platforms/windows/bridge_win.c")" && \
  ar rcs libcjtbridge.a bridge_core.o bridge_win.o ) || die "静态桥编译失败"
BRIDGE_LIB="$WORK/bridge/libcjtbridge.a"

# ---------- ③ 生成内嵌页面 / 能力清单 / 启动器 ----------
b64() { base64 -w0 "$1" 2>/dev/null || base64 "$1" | tr -d '\n'; }
UI_B64="$(b64 "$ROOT/assets/ui/index.html")"
CAPS_B64=""
CAPS_N=0
for f in "$ROOT"/assets/capabilities/*.json; do
  [ -f "$f" ] || continue
  piece="$(b64 "$f")"
  if [ -z "$CAPS_B64" ]; then CAPS_B64="$piece"; else CAPS_B64="$CAPS_B64,$piece"; fi
  CAPS_N=$((CAPS_N + 1))
done
[ "$CAPS_N" -ge 1 ] || die "assets/capabilities 下没有 json"

{
  printf 'package cjdl_single\n\n'
  printf '/* 打包器生成：base64 内嵌资源，勿手改 */\n'
  printf 'public let PACKED_UI_B64: String = "%s"\n' "$UI_B64"
  printf 'public let PACKED_CAPS_B64: String = "%s"\n' "$CAPS_B64"
} > "$APP/src/packed_assets.cj"

cat > "$APP/src/packed_resources.cj" <<'CJ'
package cjdl_single

import std.collection.*

func base64Value(b: UInt8): Int64 {
    if (b >= 65u8 && b <= 90u8) { return Int64(b - 65u8) }
    if (b >= 97u8 && b <= 122u8) { return Int64(b - 97u8) + 26 }
    if (b >= 48u8 && b <= 57u8) { return Int64(b - 48u8) + 52 }
    if (b == 43u8) { return 62 }
    if (b == 47u8) { return 63 }
    return -1
}

func decodeBase64(s: String): String {
    let out = ArrayList<Byte>()
    var acc: Int64 = 0
    var bits: Int64 = 0
    for (b in s) {
        let v = base64Value(b)
        if (v < 0) { continue }
        acc = (acc << 6) | v
        bits += 6
        if (bits >= 8) {
            bits -= 8
            out.add(UInt8((acc >> bits) & 0xFF))
        }
    }
    return String.fromUtf8(out.toArray())
}

func splitBy(s: String, sep: UInt8): ArrayList<String> {
    let out = ArrayList<String>()
    var buf = ArrayList<Byte>()
    for (b in s) {
        if (b == sep) {
            out.add(String.fromUtf8(buf.toArray()))
            buf = ArrayList<Byte>()
            continue
        }
        buf.add(b)
    }
    out.add(String.fromUtf8(buf.toArray()))
    return out
}
CJ

cat > "$APP/src/main.cj" <<'CJ'
package cjdl_single

import cjTauri.*
import cjTauri.platform.*
import cjDownloader.*
import std.env.*
import std.fs.*

/** 单文件包的随包资源释放目录：%LOCALAPPDATA%\CangjieDL\runtime */
func runtimeDir(): String {
    match (getVariable("LOCALAPPDATA")) {
        case Some(p) =>
            if (p.size > 0) {
                return p + "\\CangjieDL\\runtime"
            }
        case None => ()
    }
    return getWorkingDirectory().toString() + "\\cjdl-runtime"
}

func prepareRuntime(): Unit {
    let dir = runtimeDir()
    try {
        Directory.create(Path(dir), recursive: true)
    } catch (e: Exception) {
    }
    let n = extractEmbeddedAssets(dir)
    eprintln("[CangjieDL] 随包资源就绪 ${n} 个：${dir}")
    let aria = dir + "\\aria2c.exe"
    if (exists(Path(aria))) {
        setVariable("CJDL_ARIA2", aria)
    }
    let ico = dir + "\\cjdl.ico"
    if (exists(Path(ico))) {
        setVariable("CJDL_ICON", ico)
    }
}

main(): Int64 {
    prepareRuntime()
    let spec = build()
        .page(PageSource.Inline(decodeBase64(PACKED_UI_B64)))
    for (part in splitBy(PACKED_CAPS_B64, 44u8)) {
        if (part.size > 0) {
            spec.capabilityJson(decodeBase64(part))
        }
    }
    launch(spec)
    return 0
}
CJ

# ---------- ④ 静态 cjpm.toml ----------
# 依赖用相对路径：业务包里的 cjTauri 是相对路径，绝对路径会与它解析成两个模块而报冲突
DEP_TAURI="../../../vendor/cj-tauri"
DEP_BIZ="../../.."
BRIDGE_ARG="$(to_win "$BRIDGE_LIB")"
ASSET_ARG="$(to_win "$WORK/bridge/pack_assets.o")"
STDX_ARG="$(to_win "$STDX_STATIC")"

cat > "$APP/cjpm.toml" <<TOML
[package]
  cjc-version = "1.0.5"
  name = "cjdl_single"
  version = "0.1.0"
  output-type = "executable"
  compile-option = "--static --static-std --static-libs"

[dependencies]
  cjTauri = { path = "$DEP_TAURI" }
  cjDownloader = { path = "$DEP_BIZ" }

[target.x86_64-w64-mingw32]
  link-option = "$BRIDGE_ARG $ASSET_ARG -lole32 -loleaut32 -luuid -luser32 -lgdi32 -ladvapi32 -lcomdlg32 -lshell32 -lcrypt32 --subsystem=windows"

[target.x86_64-w64-mingw32.bin-dependencies]
  path-option = ["$STDX_ARG"]
TOML

# ---------- ⑤ 构建 + strip + 自检 ----------
# cjTauri / cjDownloader 的 cjpm.toml 用 ${CANGJIE_STDX} 解析 stdx，静态包必须经此环境变量注入
export CANGJIE_STDX="$STDX_STATIC"
export PATH="$SDK_LIB:$CANGJIE_HOME/bin:$CANGJIE_HOME/tools/bin:$CANGJIE_HOME/tools/lib:$STDX_STATIC:$PATH"
echo "[pack-single] 静态构建 $APP"
( cd "$APP" && cjpm build ) || die "cjpm build 失败"

BUILT="$APP/target/release/bin/main.exe"
[ -f "$BUILT" ] || die "没找到产物: $BUILT"
EXE="$OUT/CangjieDL.exe"
cp "$BUILT" "$EXE"
SIZE_RAW="$(stat -c%s "$EXE")"
EXE_W="$(to_win "$EXE")"
if strip "$EXE_W" 2>/dev/null; then
  echo "[pack-single] strip: $SIZE_RAW -> $(stat -c%s "$EXE") 字节"
elif [ -f "$CANGJIE_HOME/third_party/llvm/bin/llvm-objcopy.exe" ] && \
     "$CANGJIE_HOME/third_party/llvm/bin/llvm-objcopy.exe" --strip-all "$EXE_W" 2>/dev/null; then
  echo "[pack-single] strip(llvm-objcopy): $SIZE_RAW -> $(stat -c%s "$EXE") 字节"
else
  echo "[pack-single] 警告: strip 失败，保留未裁剪 exe（$SIZE_RAW 字节）" >&2
fi

FORBIDDEN="libcangjie-runtime.dll libcjtbridge.dll WebView2Loader.dll libboundscheck.dll"
BAD=""
for d in $FORBIDDEN; do
  if objdump -p "$EXE_W" | awk '/DLL Name:/ {print $3}' | grep -qi "^$d$"; then BAD="$BAD $d"; fi
done
[ -z "$BAD" ] || die "产物仍依赖:$BAD —— 静态链接没生效"
SUBSYS=$(objdump -p "$EXE_W" | grep -i "^Subsystem" | awk '{print $2}')
[ "$SUBSYS" = "00000002" ] || die "子系统是 $SUBSYS（应为 00000002 GUI）"

echo "[pack-single] 单文件: $EXE（$(du -h "$EXE" | cut -f1)）"
echo "[pack-single] 导入的 DLL（应全是系统库）:"
objdump -p "$EXE_W" | awk '/DLL Name:/ {print "  " $3}'
