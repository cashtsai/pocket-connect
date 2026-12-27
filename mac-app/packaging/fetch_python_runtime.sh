#!/bin/zsh
set -euo pipefail
# 準備「內附 Python 執行環境」—— 讓乾淨的 Mac 不必自己先裝 Python。
#
# ## 為什麼要有這支(2026-12-27)
#
# 在這之前,一台全新的 Mac 裝完 Pocket.app 是**走不完**的:bridge 需要
# Python 3.10 以上,而 macOS 不管多新,內建的 `/usr/bin/python3` 永遠是
# 3.9.6(實測到 macOS 27.2.1 仍是)。於是:
#
#   ① Python 紅 → bridge 裝不起來 → ② 紅 → 登入被擋 → 拿不到配對 QR
#
# 使用者看到的是「bridge error」,而真正要他做的事是「請自己去裝 Python」。
# 官網寫「下載、拖進應用程式、打開」,中間卻藏著一個開發者才看得懂的前提。
# 2026-12-27 有真實使用者卡在這裡。
#
# 這支把那個前提**整個拿掉**:下載 python-build-standalone 的可重定位
# CPython(兩個架構各一份),把 bridge 需要的依賴**預先裝進去**,
# 然後由 build_dmg.sh 放進 `Pocket.app/Contents/Resources/python/<arch>/`。
# 使用者端因此:不需要 Homebrew、不需要 python.org、**安裝時也不需要連網裝套件**。
#
# ## 為什麼兩個架構各一份,而不是 lipo 成 universal
#
# python-build-standalone 不出 universal2,而一個 CPython 安裝樹裡有上百個
# Mach-O(直譯器、libpython、lib-dynload/*.so)。逐檔 lipo 合併可行但脆弱 ——
# 任何一個漏合併都要到使用者那台 Intel Mac 上才會發現。兩份獨立的樹各自完整、
# 各自可驗證,執行期照 `uname -m` 挑一份,錯不了。代價是體積。
#
#   ⚠️ 不要「只放 arm64」。本 repo 的 build_dmg.sh 早有一條教訓:
#      v0.9.2 把 cloudflared/frpc lipo 成 universal,主程式卻還是 arm64-only,
#      那個修正等於空轉。半套的 universal 是自相矛盾的。
#
# ## 用法
#
#   ./packaging/fetch_python_runtime.sh            # 產出 build/pyruntime/
#   PYRT_REFRESH=1 ./packaging/fetch_python_runtime.sh   # 無視快取重抓
#   PYRT_RECORD_SHA=1 ./packaging/fetch_python_runtime.sh # 首次釘雜湊時用
#
# 輸出:build/pyruntime/{arm64,x86_64}/  (各自是一棵完整的 python 安裝樹)

cd "$(dirname "$0")/.."   # mac-app/

# ── 釘住的版本 ────────────────────────────────────────────────────────────
# 升版步驟:改這兩行 → 跑 PYRT_RECORD_SHA=1 重新釘雜湊 → commit 新的
# packaging/python-runtime.sha256 → 跑一次 smoke_dmg.sh。
PBS_TAG="20261215"
PY_VERSION="3.13.18"
# bridge 的執行期依賴。
#   ⚠️ 這份清單是 deploy/install-local-bridge.sh 裡那份的**第三個抄本**
#      (另外兩份是該腳本與 bridge 的 requirements.txt)。2026-10-10 已經因為
#      兩份不同步出過事(漏了 httpx)。改這裡請一併確認另外兩份。
#      verify_python_runtime.py 會 import 每一個,對不上就擋在發行前。
PY_DEPS=(fastapi uvicorn 'httpx[http2]' PyJWT cryptography websockets python-multipart eval_type_backport qrcode truststore)

SHA_FILE="packaging/python-runtime.sha256"
CACHE="build/pyrt-cache"
OUT="build/pyruntime"
BASE="https://github.com/astral-sh/python-build-standalone/releases/download/$PBS_TAG"

mkdir -p "$CACHE"
rm -rf "$OUT"
mkdir -p "$OUT"

typeset -A ARCH_SLUG
ARCH_SLUG=(arm64 aarch64 x86_64 x86_64)

# 跑 pip 的那支直譯器 = **這台機器自己架構的那棵樹**。
#
# 刻意不用建置機上現成的 python3:
#   · 它的版本/ABI 不保證等於我們要出貨的那個(第一次跑就撞到 —— PATH 上第一支
#     是 Hermes venv 的 3.14.9,而且那支連 pip 都沒有)。
#   · 用出貨的那棵樹自己跑,版本、ABI、site-packages 版面天生一致。
# 另一個架構靠 `pip --platform --target` 裝(不依賴 Rosetta,CI runner 上沒有)。
BUILD_ARCH="$(uname -m)"
[[ "$BUILD_ARCH" == "arm64" || "$BUILD_ARCH" == "x86_64" ]] || {
  echo "✗ 不支援的建置機架構:$BUILD_ARCH" >&2; exit 1; }

record_lines=()

# 先全部下載 + 驗雜湊 + 解開,再統一裝依賴 —— 這樣 pip 驅動者一定已經就位。
for arch in arm64 x86_64; do
  slug="${ARCH_SLUG[$arch]}"
  file="cpython-${PY_VERSION}+${PBS_TAG}-${slug}-apple-darwin-install_only_stripped.tar.gz"
  tarball="$CACHE/$file"

  if [[ "${PYRT_REFRESH:-0}" == "1" ]]; then rm -f "$tarball"; fi
  if [[ ! -f "$tarball" ]]; then
    echo "▸ 下載 $file"
    curl -fL --retry 3 -o "$tarball.part" "$BASE/$file"
    mv "$tarball.part" "$tarball"
  else
    echo "▸ 快取命中 $file"
  fi

  got="$(shasum -a 256 "$tarball" | awk '{print $1}')"
  if [[ "${PYRT_RECORD_SHA:-0}" == "1" ]]; then
    record_lines+=("$got  $file")
  else
    # 釘雜湊:上游 release 資產理論上不可變,但「理論上」不是驗證。
    # 對不上就停 —— 絕不「下載到什麼就裝什麼」。
    want="$(awk -v f="$file" '$2==f {print $1}' "$SHA_FILE" 2>/dev/null || true)"
    if [[ -z "$want" ]]; then
      echo "✗ $SHA_FILE 裡沒有 $file 的雜湊。" >&2
      echo "  第一次釘或升版:PYRT_RECORD_SHA=1 ./packaging/fetch_python_runtime.sh" >&2
      exit 1
    fi
    if [[ "$got" != "$want" ]]; then
      echo "✗ $file 雜湊不符 —— 拒絕使用。" >&2
      echo "    預期 $want" >&2
      echo "    實際 $got" >&2
      exit 1
    fi
    echo "  ✓ sha256 符合釘住的值"
  fi

  echo "▸ 解開 → $OUT/$arch"
  mkdir -p "$OUT/$arch"
  # 壓縮檔頂層是 python/ —— 剝掉一層,讓 $OUT/$arch/bin/python3 直接可用。
  tar -xzf "$tarball" -C "$OUT/$arch" --strip-components=1
done

if [[ "${PYRT_RECORD_SHA:-0}" == "1" ]]; then
  {
    echo "# python-build-standalone $PBS_TAG / CPython $PY_VERSION"
    echo "# 由 packaging/fetch_python_runtime.sh PYRT_RECORD_SHA=1 產生。"
    printf '%s\n' "${record_lines[@]}"
  } > "$SHA_FILE"
  echo "▸ 已寫入 $SHA_FILE —— 請 commit 它,之後的建置都會比對這份。"
fi

PIP_PY="$OUT/$BUILD_ARCH/bin/python3"
echo "▸ pip 驅動者: $PIP_PY ($("$PIP_PY" --version 2>&1))"

for arch in arm64 x86_64; do
  site="$OUT/$arch/lib/python${PY_VERSION%.*}/site-packages"
  [[ -d "$site" ]] || { echo "✗ 找不到 site-packages:$site" >&2; exit 1; }

  echo "▸ 預裝依賴($arch)—— 使用者端因此不必在安裝時連網裝套件"
  # --platform 可以重複給;cryptography 之類出 universal2 wheel 的套件要靠
  # universal2 那個標籤才配得到。--only-binary 是硬性的:不准在建置機上編譯,
  # 編出來的會是**宿主架構**的 .so,放進另一個架構的樹裡會在使用者那頭才爆。
  plat_args=(--platform "macosx_11_0_${arch}" --platform "macosx_10_12_universal2" --platform "macosx_10_9_universal2")
  if [[ "$arch" == "x86_64" ]]; then
    plat_args+=(--platform "macosx_10_9_x86_64" --platform "macosx_10_12_x86_64")
  else
    plat_args+=(--platform "macosx_11_0_arm64" --platform "macosx_12_0_arm64")
  fi
  "$PIP_PY" -m pip install --quiet --upgrade --target "$site" \
    --python-version "${PY_VERSION%.*}" --implementation cp --abi "cp${${PY_VERSION%.*}//./}" \
    "${plat_args[@]}" --only-binary=:all: \
    "${PY_DEPS[@]}"

  echo "  $arch 依賴裝好"
done

# ── 瘦身(所有樹都裝完**之後**才做)────────────────────────────────────────
# ⚠️ 順序有意義。第一版是在每個架構的迴圈裡就地瘦身,結果 arm64 的 pip 被自己
#    刪掉,輪到 x86_64 時驅動者已經沒有 pip 了 —— `No module named pip`。
#    「裝完才清」不是風格問題,是正確性問題。
#
# 拿掉 pip 是**刻意的**:出貨的執行環境不該有對外抓套件的能力,那正是這次要
# 消滅的東西(使用者端安裝不再需要連網裝依賴)。
setopt local_options null_glob
for arch in arm64 x86_64; do
  pylib="$OUT/$arch/lib/python${PY_VERSION%.*}"
  site="$pylib/site-packages"
  find "$OUT/$arch" -type d -name "__pycache__" -prune -exec rm -rf {} + 2>/dev/null || true
  rm -rf "$pylib/test" "$pylib/idlelib" "$pylib/tkinter" "$pylib/lib2to3" \
         "$pylib/ensurepip" "$OUT/$arch/share"
  rm -rf "$site/pip" "$site/setuptools" "$site/pkg_resources"
  rm -rf "$site"/pip-*.dist-info "$site"/setuptools-*.dist-info
  rm -f "$OUT/$arch"/bin/pip* "$OUT/$arch"/bin/idle*
  # Tcl/Tk:拿掉 tkinter 之後這些 dylib 就沒人載了,但它們**不會跟著消失** ——
  # 它們住在 lib/ 的頂層,不在 tkinter 套件裡。第一版漏了這一刀,DMG 多了約 30MB,
  # 而且那 10 支 dylib 還要跟著簽名、跟著公證。
  rm -f "$pylib/lib-dynload/_tkinter"*.so
  rm -f "$OUT/$arch"/lib/libtcl*.dylib "$OUT/$arch"/lib/libtk*.dylib
  rm -rf "$OUT/$arch"/lib/tcl8* "$OUT/$arch"/lib/tk8* "$OUT/$arch"/lib/tcl9* \
         "$OUT/$arch"/lib/tk9* "$OUT/$arch"/lib/itcl* "$OUT/$arch"/lib/thread* \
         "$OUT/$arch"/lib/tdbc* "$OUT/$arch"/lib/sqlite3.*
  echo "  $arch 完成:$(du -sh "$OUT/$arch" | awk '{print $1}')"
done

echo "✓ build/pyruntime 準備好($(du -sh "$OUT" | awk '{print $1}'))"
