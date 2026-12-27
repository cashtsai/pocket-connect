#!/bin/zsh
set -euo pipefail
# Build Pocket.app and package it into a distributable .dmg installer.
# Usage:  ./packaging/build_dmg.sh
# Output: build/Pocket.app  and  build/dist/Pocket-<ver>.dmg
cd "$(dirname "$0")/.."   # mac-app/

APP="Pocket"
VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" packaging/Info.plist 2>/dev/null || echo 0.1.0)
OUT=build
APPDIR="$OUT/$APP.app"

# ⚠️ 一次只准跑一個。兩個 build 同時跑會互相覆蓋 build/,而且**症狀出現得很晚
# 又不像併發**:2026-10-28 的實例是第二個 run 在第一個 run 正在公證時重寫了
# bundle 內容,錯誤訊息是 `cp: cloudflared: Permission denied`(撞到剛簽完變唯讀
# 的檔),看起來像權限問題。更糟的情況是沒撞上、靜默跑完 —— 覆寫已簽名 bundle
# 裡的檔案會讓簽章失效,而那要到使用者下載後才會發現。
# 鎖放 TMPDIR 不放 build/,因為下一行就把 build/ 刪了。
LOCK="${TMPDIR:-/tmp}/pocket-connect-build_dmg.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "✗ 另一個 build_dmg.sh 正在跑(鎖:$LOCK)"
  echo "  兩個同時跑會互相覆蓋 build/,產出的簽章可能靜默失效。"
  echo "  確定沒有其他 build 在跑的話,手動 rmdir 那個目錄再重試。"
  exit 1
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

rm -rf "$OUT"; mkdir -p "$OUT"

# ⚠️ `--arch` 兩個都要給,否則 SwiftPM 只建**本機**架構 —— 在 Apple Silicon 上
# 產出 arm64-only,Intel Mac 連 app 都開不起來。
# 2026-10-29 發現:v0.9.2 把 cloudflared/frpc 都 lipo 成 universal 了,理由寫的是
# 「Intel Mac 使用者的免費 tunnel 會靜默不啟動」—— 但主程式自己是 arm64-only,
# Intel 使用者根本走不到那一步,那個修正等於空轉。要嘛整包 universal,要嘛別宣稱
# 支援 Intel;兩個架構分開對待是自相矛盾的。
SWIFT_ARCHS=(--arch x86_64 --arch arm64)
echo "▸ swift build (release, universal)"
swift build -c release "${SWIFT_ARCHS[@]}"
BIN=$(swift build -c release "${SWIFT_ARCHS[@]}" --show-bin-path)/PocketConnect
# 真的是兩個架構才繼續 —— `swift build` 對不支援的 --arch 組合可能退回單架構
# 而**不是**報錯,靜默產出 arm64-only 再簽名公證,下游完全看不出來。
_archs=$(lipo -archs "$BIN" 2>/dev/null || echo "")
case "$_archs" in
  *x86_64*arm64*|*arm64*x86_64*) echo "  PocketConnect universal: $_archs" ;;
  *) echo "✗ 主程式不是 universal(實際:${_archs:-讀不到})—— 中止,不要出一包宣稱支援 Intel 卻開不了的"; exit 1 ;;
esac

echo "▸ assemble $APP.app"
mkdir -p "$APPDIR/Contents/MacOS" "$APPDIR/Contents/Resources"
cp "$BIN" "$APPDIR/Contents/MacOS/PocketConnect"
cp packaging/Info.plist "$APPDIR/Contents/Info.plist"
# Optional: bundle the helper binaries so users need nothing pre-installed.
#   cp "$(command -v cloudflared)" "$APPDIR/Contents/Resources/cloudflared"
#   (bridge runtime would be bundled here too — see README "Bundling deps")
# App icon (denim cowboy-pocket brand icon, pocket_macos_* full-size set from
# the brand repo, built with iconutil) → bundled into Resources so Finder/Dock show it.
# 本地化資源(2026-10-18)。桌面端在這之前**只有繁中**,而它是必經步驟 ——
# 英語使用者下載英文 iOS App、被告知要裝桌面端,裝完打開全部是中文。
# key = 繁中原字串(與 iOS 的 L10n 一致),所以漏譯時自動回退成中文,
# 不會變成畫面上一串識別碼。產生方式:packaging/l10n_extract.py --sync
for LPROJ in packaging/Resources/*.lproj; do
  [ -d "$LPROJ" ] || continue
  cp -R "$LPROJ" "$APPDIR/Contents/Resources/"
done
cp packaging/AppIcon.icns "$APPDIR/Contents/Resources/"
# Menu bar glyph: monochrome pocket-outline template mark (menubar_36 from the
# same brand set), not a system-font placeholder. isTemplate=true in code
# handles the light/dark recoloring; this is just the source art.
cp packaging/MenuBarIcon.png "$APPDIR/Contents/Resources/"
# v005 dual-state menu bar (statusbar_on/off_36 from pocket-brand 3c0b221):
# connected = on, offline = off; MenuBarIcon.png stays as legacy fallback.
cp packaging/MenuBarIconOn.png "$APPDIR/Contents/Resources/"
cp packaging/MenuBarIconOff.png "$APPDIR/Contents/Resources/"
# Brand assets for the onboarding/login screen — use the FINALIZED assets, never
# a homemade stand-in: the real POCKET wordmark (Luckiest Guy, red) + the Luckiest
# Guy font itself (registered at runtime for the rainbow slogan). Same art the iOS
# login uses. See docs/BRAND_CLOUD_BACKGROUND.md + brand CIS.
cp packaging/pocket-wordmark.png "$APPDIR/Contents/Resources/"
cp packaging/LuckiestGuy-Regular.ttf "$APPDIR/Contents/Resources/"
cp packaging/LICENSE-LuckiestGuy.txt "$APPDIR/Contents/Resources/" 2>/dev/null || true

# 免費零設定連線用的 cloudflared（自動臨時 tunnel）。打包進去讓使用者不用自己裝；
# TunnelManager.resolveCloudflaredPath() 會優先找這個打包版。
#
# ⚠️ 以前是 `cp -L /opt/homebrew/bin/cloudflared` —— 抄**開發機**的 binary，
# 所以在 Apple Silicon 上產出的是 arm64-only。2026-10-28 實測 v0.9.1 那顆
# DMG：frpc 是 x86_64+arm64，cloudflared 只有 arm64。Intel Mac 使用者的
# 免費 tunnel 會**靜默不啟動**（TunnelManager.swift 的 spawn 失敗是
# `catch { process = nil }`，不吭聲）。改成下載雙架構 lipo，跟 frpc 同一套。
CF_VER="${CF_VER:-2026.8.3}"
# ⚠️ cloudflare 的 release **沒有**發布 checksums 檔（frp 有，那邊是跟上游對過的）。
# 這兩個值是 2026-10-28 下載當下算的，屬於 trust-on-first-use，不是上游背書。
# 比原本「抄開發機上不知哪來的 binary」強，但換版時要自己重新確認。
CF_SHA256_amd64="61e1316266a00fd70ce40da011d612badc805367fb65293dd1925f938f704c99"
CF_SHA256_arm64="40c9144d86df8937c5b43293a1f7d2d2107029aa74725023dd46b1b27154352f"

# 下載 → 驗 sha256 → 解壓 → lipo 成 universal。frpc 與 cloudflared 共用，
# 因為「少一個架構 = 安靜地只對一半使用者壞掉」這個病兩邊一模一樣。
#   $1=名稱  $2=版本  $3=快取目錄  $4=amd64 sha  $5=arm64 sha  $6=URL 樣板
#   URL 樣板用 %ARCH% 當佔位；解壓後的執行檔路徑用 %DIR% 當佔位。
build_universal_helper() {
  local name="$1" ver="$2" cache="$3" sha_amd="$4" sha_arm="$5" url_tpl="$6" inner="$7"
  local out="$APPDIR/Contents/Resources/$name"
  local slices=() arch tgz sha want dir url bin
  # ⚠️ 佔位符放在**變數**裡再拿來當 pattern。這支是 #!/bin/zsh，而 zsh 的
  # `${var//%ARCH%/x}` **不會替換**（bash 會）—— 字面 `%` 開頭的 pattern 在
  # zsh 底下要轉義才認得。2026-10-28 第一版就是這樣把 `%ARCH%` 原封不動送進
  # URL，GitHub 回 400。用變數當 pattern 在 bash/zsh 行為一致，不必靠轉義。
  local PH_ARCH='%ARCH%' PH_DIR='%DIR%'
  mkdir -p "$cache"
  for arch in amd64 arm64; do
    tgz="$cache/${name}_${ver}_darwin_${arch}.tgz"
    [[ "$arch" == amd64 ]] && want="$sha_amd" || want="$sha_arm"
    url="${url_tpl//$PH_ARCH/$arch}"
    if [[ ! -f "$tgz" ]]; then
      echo "  下載 $name $ver darwin/$arch"
      curl -fsSL --retry 3 -o "$tgz" "$url" || { echo "✗ $name 下載失敗（$arch）"; return 1; }
    fi
    sha="$(shasum -a 256 "$tgz" | awk '{print $1}')"
    if [[ "$sha" != "$want" ]]; then
      echo "✗ $name $arch sha256 不符"
      echo "    期待 $want"
      echo "    實得 $sha"
      rm -f "$tgz"        # 不留毒快取，下次重下
      return 1
    fi
    dir="$cache/x_${name}_${arch}"
    rm -rf "$dir"; mkdir -p "$dir"
    tar -xzf "$tgz" -C "$dir" || return 1
    bin="${inner//$PH_DIR/$dir}"; bin="${bin//$PH_ARCH/$arch}"
    [[ -f "$bin" ]] || { echo "✗ $name $arch 壓縮檔裡找不到 $bin"; return 1; }
    slices+=("$bin")
  done
  lipo -create -output "$out" "${slices[@]}" || return 1
  chmod 0755 "$out"
  echo "  $name universal: $(lipo -archs "$out")"
}

if ! build_universal_helper cloudflared "$CF_VER" \
      "${CF_CACHE:-$HOME/.cache/pocket-connect/cloudflared}" \
      "$CF_SHA256_amd64" "$CF_SHA256_arm64" \
      "https://github.com/cloudflare/cloudflared/releases/download/${CF_VER}/cloudflared-darwin-%ARCH%.tgz" \
      "%DIR%/cloudflared"; then
  echo "✗ 無法準備 cloudflared，中止（要跳過請設 ALLOW_NO_CLOUDFLARED=1）"
  [[ "${ALLOW_NO_CLOUDFLARED:-0}" == "1" ]] || exit 1
  echo "⚠️  ALLOW_NO_CLOUDFLARED=1：這顆建置**不含免費自動 tunnel**"
fi

# ── frpc（中繼隧道客戶端）─────────────────────────────────────────────────────
# 付費中繼走 frp：bridge 當子程序把它帶起來，把本機 8081 打進 pocket-id 授權過
# 的子網域。伺服器端是 frps，版本必須對得上（協定會隨版本改）。
FRP_VER="${FRP_VER:-0.61.1}"
# 這兩個值跟上游的 frp_sha256_checksums.txt 核對過（2026-10-28）——
# 跟 cloudflared 不同，frp 有發布 checksums 檔，所以這裡是上游背書而非 TOFU。
FRP_SHA256_amd64="403a0ee5e92f083a863d984b7af1e9d70ba2aaa28e87f42f1fe085adf76b8491"
FRP_SHA256_arm64="3e65f13a17a284bd6013e6bb6856bc2720074cea6094cc446c1f4c3932154c2d"

if ! build_universal_helper frpc "$FRP_VER" \
      "${FRPC_CACHE:-$HOME/.cache/pocket-connect/frpc}" \
      "$FRP_SHA256_amd64" "$FRP_SHA256_arm64" \
      "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_${FRP_VER}_darwin_%ARCH%.tar.gz" \
      "%DIR%/frp_${FRP_VER}_darwin_%ARCH%/frpc"; then
  # 中止而不是略過：略過的話會發出一顆「看起來正常、但中繼功能安靜地不存在」
  # 的正式版 —— 跟 v0.3/v0.4/v0.9 那三次沒帶 bridge 的事故同一個病。
  echo "✗ 無法準備 frpc，中止（要跳過請設 ALLOW_NO_FRPC=1）"
  [[ "${ALLOW_NO_FRPC:-0}" == "1" ]] || exit 1
  echo "⚠️  ALLOW_NO_FRPC=1：這顆建置**不含中繼功能**"
fi

# ── Bridge payload（M3：全新 Mac 的一鍵安裝）──────────────────────────────────
# 預設**關閉**。開啟後會把 bridge 原始碼放進 Resources/bridge，App 首次啟動偵測到
# 環境沒就緒時，就能用它裡面的 deploy/install-local-bridge.sh 完成 per-user 安裝
# （裝到 ~/Library/Application Support/PocketConnect，label com.pocketconnect.bridge，
# 絕不碰 production 的 ai.studio.hermes-bridge）。
#
#   BUNDLE_BRIDGE=1 ./packaging/build_dmg.sh
#   BUNDLE_BRIDGE=1 BRIDGE_SOURCE=/path/to/bridge ./packaging/build_dmg.sh
#
# ⚠️ 要不要把 bridge 一起發出去是**發行決策**（授權、體積、secrets 稽核），所以不
# 預設開。沒開的話，一台全新的 Mac 會在「執行環境」清單看到「找不到 Bridge 程式」
# 這條 blocked 項目 + 說明連結，而不是無聲失敗。
BUNDLE_BRIDGE="${BUNDLE_BRIDGE:-0}"
BRIDGE_SOURCE="${BRIDGE_SOURCE:-$HOME/apps/hermes-openwebui-bridge}"
# 正式(公證)建置不開 bridge = 乾淨 Mac 裝完就是死路。v0.3、v0.4、v0.9 同一個事故
# 發生了三次,每次都是「預設值安靜地少一個必要的東西」,靠發版後驗證才抓到。
# 預設關閉對煙霧測試是對的,對正式發行是陷阱 —— 所以正式發行時把它變成硬錯誤。
# 真的要出不含 bridge 的公證版(例如只驗簽章流程),明講 ALLOW_NO_BRIDGE=1。
if [[ "${NOTARIZE:-0}" == "1" && "$BUNDLE_BRIDGE" != "1" && "${ALLOW_NO_BRIDGE:-0}" != "1" ]]; then
  echo "✗ NOTARIZE=1 但沒開 BUNDLE_BRIDGE=1 —— 這會出一顆沒有 bridge 的正式版。" >&2
  echo "  正式發行請用:NOTARIZE=1 BUNDLE_BRIDGE=1 ./packaging/build_dmg.sh" >&2
  echo "  (刻意不含 bridge 才設 ALLOW_NO_BRIDGE=1)" >&2
  exit 1
fi
if [[ "$BUNDLE_BRIDGE" == "1" ]]; then
  if [[ ! -f "$BRIDGE_SOURCE/bridge.py" ]]; then
    echo "✗ BUNDLE_BRIDGE=1 但 $BRIDGE_SOURCE 不像 bridge 原始碼（沒有 bridge.py）" >&2
    exit 1
  fi
  if [[ ! -x "$BRIDGE_SOURCE/deploy/install-local-bridge.sh" ]]; then
    echo "✗ $BRIDGE_SOURCE/deploy/install-local-bridge.sh 不存在或不可執行" >&2
    exit 1
  fi
  echo "▸ bundle bridge payload ← $BRIDGE_SOURCE"
  mkdir -p "$APPDIR/Contents/Resources/bridge"
  # 排除 .git / venv / 快取 / 日誌 / 本機環境檔 —— 日誌動輒數十 MB，且可能含對話內容。
  #
  # 2026-09-21 補剪(v0.3,首次真的 BUNDLE_BRIDGE 出貨前盤查):
  #   · deploy/ai.studio.*.plist —— **裡面有真 BRIDGE_TOKEN**(production
  #     launchd plist 的副本被 commit 進 repo)。舊守門只抓 PEM 私鑰,
  #     這顆會原樣進 DMG = 把 production 鑰匙發給全世界。install 需要的
  #     只有 install-local-bridge.sh,plist 由它產生。
  #   · CLAUDE.md / AGENTS.md / docs/ / HANDOFF* —— 內部操作紅線、交接
  #     文件、內部主機與架構細節,不屬於發行物。
  #   · *.bak* / *.pre-* —— 手動備份檔(bridge.py.pre-sunset-* 之類)。
  #
  # 2026-12-15 補剪(v1.0.4):production repo 多了 secrets/(FCM
  # service-account 私鑰;gitignored,但 rsync 不看 gitignore)→ 私鑰
  # 守門中止打包。守門立功,但正解是 secrets/ 根本不進 payload。
  rsync -a --delete \
    --exclude ".git" --exclude ".git/" \
    --exclude "__pycache__" --exclude "*.pyc" \
    --exclude ".pytest_cache" --exclude "tests" \
    --exclude "venv" --exclude ".venv" \
    --exclude "*.log" --exclude "*.log.*" \
    --exclude ".env" --exclude "*.db" --exclude "*.sqlite*" \
    --exclude "secrets" \
    --exclude "deploy/*.plist" \
    --exclude "CLAUDE.md" --exclude "AGENTS.md" \
    --exclude "docs" --exclude "HANDOFF*" \
    --exclude "*.bak*" --exclude "*.pre-*" \
    "$BRIDGE_SOURCE/" "$APPDIR/Contents/Resources/bridge/"
  # ── payload 消毒(2026-10-06,v0.4.1)─────────────────────────────
  # v0.4 盤查:bridge 原始碼的註解/docstring/機器特定預設帶著開發者的
  # persona 名、tailnet IP、私有網域與本機路徑出了門(~117 筆)。bridge
  # repo 是 production、一律不動 —— 消毒只改 payload 複本(顯式替換表,
  # 功能性字面值對使用者行為等價:那些 persona 在使用者機器上本來就不存在)。
  # README 換成出貨版(repo 版是內部運維文件,含拓撲細節)。
  cp packaging/BRIDGE_README.md "$APPDIR/Contents/Resources/bridge/README.md"
  python3 packaging/sanitize_bridge_payload.py "$APPDIR/Contents/Resources/bridge"
  # 消毒後硬守門:任何私人識別殘留 = 打包失敗。寧可不出貨,不可把私人資訊
  # 再裝進發行物。
  #
  # 2026-10-23:這裡原本是一行 `grep -rniIE '<把所有識別明文列出來>'`。
  # 那行 grep 自己就是那份資訊**最集中、最好找**的清單 —— 而這是公開 repo。
  # 改成 verify_payload_clean.py:形狀規則(不含識別)+ salted SHA-256,
  # 兩層都不揭露任何東西,而且形狀那層連**別人的** tailnet 也擋得到。
  if ! python3 packaging/verify_payload_clean.py "$APPDIR/Contents/Resources/bridge"; then
    echo "✗ bridge payload 消毒後仍有私人資訊殘留,中止打包" >&2
    exit 1
  fi
  # 消毒不可破壞 Python 語法(替換表只動字串,不動結構;這裡釘死)。
  if ! python3 -m compileall -q "$APPDIR/Contents/Resources/bridge" >/dev/null 2>&1; then
    echo "✗ 消毒後 bridge payload 編譯失敗,中止打包" >&2
    exit 1
  fi
  find "$APPDIR/Contents/Resources/bridge" -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
  # 安全網:payload 裡不該出現任何私鑰或真 token。
  if grep -rqlE 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY' "$APPDIR/Contents/Resources/bridge" 2>/dev/null; then
    echo "✗ bridge payload 裡有私鑰，中止打包" >&2
    exit 1
  fi
  # token 形狀守門:BRIDGE_TOKEN/TELEGRAM_BOT_TOKEN 後面跟著 ≥20 字的實值
  # (env 讀取、空值、佔位符不會中)。抓到就列檔中止 —— 寧可打包失敗,
  # 不可把鑰匙裝進發行物。
  # `.env.example` 是佔位模板(change-me-…)刻意放行;其餘檔案一律嚴查。
  if grep -rlE '(BRIDGE_TOKEN|TELEGRAM_BOT_TOKEN|API_KEY)["'"'"'>= ]+[A-Za-z0-9_:-]{20,}' \
       "$APPDIR/Contents/Resources/bridge" 2>/dev/null \
       | grep -v '\.env\.example$' | head -5 | grep .; then
    echo "✗ bridge payload 裡疑似有真 token(上列檔案),中止打包" >&2
    exit 1
  fi
  # ── 記錄打包進去的是哪一版 bridge(2026-10-31)────────────────────
  #
  # 在這之前**完全沒有記錄**:DMG 出門之後,沒有任何人(包括我們自己)能判斷
  # 某一顆裡裝的是哪一版 bridge。2026-10-31 盤查官網/DMG/iOS build 三方是否
  # 對齊時,只能靠「本機 build 目錄的 mtime」去猜 —— 那不是查證,是推論。
  #
  # 為什麼這件事會變貴:bridge 與 iOS app 是**有協定相依**的。付費中繼那批
  # 需要 bridge 的 `/app/v1/relay/enroll`;使用者手上的 DMG 若是舊的,
  # 付款流程會在綁主機那一步 404,而 app 端刻意 fail-safe **不顯示任何錯誤**。
  # 也就是「付了錢沒東西用,而且沒有錯誤訊息」—— 最難被回報的那種壞法。
  # 有了這個檔,事後至少查得出來是哪一顆的問題。
  BRIDGE_GIT_SHA=$(git -C "$BRIDGE_SOURCE" rev-parse --short HEAD 2>/dev/null || echo unknown)
  BRIDGE_GIT_DATE=$(git -C "$BRIDGE_SOURCE" log -1 --format=%cI 2>/dev/null || echo unknown)
  BRIDGE_DIRTY=no
  [ -n "$(git -C "$BRIDGE_SOURCE" status --porcelain 2>/dev/null)" ] && BRIDGE_DIRTY=yes
  cat > "$APPDIR/Contents/Resources/bridge/BRIDGE_VERSION.txt" <<VERSTAMP
commit=$BRIDGE_GIT_SHA
commit_date=$BRIDGE_GIT_DATE
dirty=$BRIDGE_DIRTY
bundled_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
VERSTAMP
  echo "  bridge: $BRIDGE_GIT_SHA ($BRIDGE_GIT_DATE) dirty=$BRIDGE_DIRTY"

  # 正式發行時,原始碼不乾淨 = 打包失敗。
  #
  # 沿用本檔既有的立場(見上面 NOTARIZE + BUNDLE_BRIDGE 那道守門):
  # **預設值對煙霧測試是對的,對正式發行是陷阱。** 一顆 dirty 的 payload
  # 對應不到任何 commit,出事時連「使用者手上是什麼」都重現不了。
  # 真的要用未提交的改動出正式版,明講 ALLOW_DIRTY_BRIDGE=1。
  if [[ "${NOTARIZE:-0}" == "1" && "$BRIDGE_DIRTY" == "yes" \
        && "${ALLOW_DIRTY_BRIDGE:-0}" != "1" ]]; then
    echo "✗ NOTARIZE=1 但 $BRIDGE_SOURCE 有未提交的改動。" >&2
    echo "  這顆 DMG 裡的 bridge 對應不到任何 commit,事後無法重現。" >&2
    echo "  先提交,或明講 ALLOW_DIRTY_BRIDGE=1。" >&2
    exit 1
  fi

  echo "  payload: $(du -sh "$APPDIR/Contents/Resources/bridge" | cut -f1)"
fi

# ── 內附 Python 執行環境(2026-12-27)──────────────────────────────────────
#
# 沒有這一段,一台乾淨的 Mac 是**走不完**的:bridge 要 Python 3.10+,而 macOS
# 內建的 `/usr/bin/python3` 到 macOS 27.2.1 都還是 3.9.6。使用者看到的是
# 「bridge error」,而真正要他做的是「請自己去裝 Python」——官網卻寫「下載、
# 拖進應用程式、打開」。2026-12-27 有真實使用者卡在這裡。
#
# 守門的寫法刻意**比照 BUNDLE_BRIDGE**:預設關(煙霧測試不必每次抓 40MB),
# 但 NOTARIZE=1 沒開就是硬錯誤。理由同上面那段 —— 本檔已經有三次
# 「預設值安靜地少一個必要的東西」的事故(v0.3/v0.4/v0.9),不要有第四次。
BUNDLE_PYTHON="${BUNDLE_PYTHON:-0}"
if [[ "${NOTARIZE:-0}" == "1" && "$BUNDLE_PYTHON" != "1" && "${ALLOW_NO_PYTHON:-0}" != "1" ]]; then
  echo "✗ NOTARIZE=1 但沒開 BUNDLE_PYTHON=1 —— 這會出一顆要使用者自己裝 Python 的正式版。" >&2
  echo "  正式發行請用:NOTARIZE=1 BUNDLE_BRIDGE=1 BUNDLE_PYTHON=1 ./packaging/build_dmg.sh" >&2
  echo "  (刻意不含 Python 才設 ALLOW_NO_PYTHON=1)" >&2
  exit 1
fi
if [[ "$BUNDLE_PYTHON" == "1" ]]; then
  echo "▸ 準備內附 Python 執行環境"
  ./packaging/fetch_python_runtime.sh
  # 驗過才放進 bundle —— 架構放錯只有 Intel 使用者會爆,而我們手上沒有 Intel Mac。
  python3 packaging/verify_python_runtime.py build/pyruntime
  mkdir -p "$APPDIR/Contents/Resources/python"
  # -R 保留符號連結(bin/python3 → python3.13 之類),不要展開成重複的二進位。
  cp -R build/pyruntime/arm64 "$APPDIR/Contents/Resources/python/arm64"
  cp -R build/pyruntime/x86_64 "$APPDIR/Contents/Resources/python/x86_64"
  # 簽名前最後一刀:bundle 裡不准有 __pycache__。
  # 任何「跑一下看看」的動作(包含我們自己的驗證腳本)都會在樹裡寫出位元碼,
  # 而那會讓已簽名的 bundle 變成 "a sealed resource is missing or invalid"。
  # 2026-12-27 實際踩到一次 —— 驗證動作自己破壞了被驗證的東西。
  find "$APPDIR/Contents/Resources/python" -type d -name "__pycache__" -prune -exec rm -rf {} + 2>/dev/null || true
  echo "  python: $(du -sh "$APPDIR/Contents/Resources/python" | cut -f1)"
fi

# Sign so it launches locally. Restricted entitlements always come from the
# matching provisioning profile; never add them to a distribution signature by
# hand.
#   - SIGN_IDENTITY unset  → ad-hoc (local dev; Apple login won't work, Gatekeeper
#     will warn on other Macs — see README).
#   - SIGN_IDENTITY=<Apple Development sha1/name tied to Team 4F8B93R3SH> → a
#     Development build that can complete real Sign in with Apple on registered
#     Macs. Also embed the matching provisioning profile so the restricted
#     applesignin entitlement is authorized.
#   - NOTARIZE=1 + Developer ID Application → public distribution. The matching
#     Developer ID profile enables Production CloudKit, but Apple does not allow
#     the native Sign in with Apple entitlement on Developer ID profiles.
# ── CI 簽章模式(2026-11-03)──────────────────────────────────────────────────
# 觸發條件:MACOS_CERTIFICATE_P12_BASE64 有值(GitHub Actions 把 secrets 餵進
# 環境變數;見 .github/workflows/release-macos.yml 與 docs/CI_RELEASE.md)。
# 本機發版流程不會設這個變數,所以整塊在本機是死碼 —— 本機行為一字不變,
# 憑證照舊從登入 keychain 找。
#
# 做法抄 t3code(MIT;.github/workflows/release-desktop.yml 的
# 「Import macOS signing certificate」步驟 + scripts/sign-macos.ts 管線):
#   ephemeral keychain → 匯入 p12 → set-key-partition-list 讓 codesign 免互動
#   → 結束時整個 keychain 刪掉,runner 上不留東西。
# identity 名稱從 keychain 裡挖出來而不是寫死 —— 憑證換發時名稱會變。
if [[ -n "${MACOS_CERTIFICATE_P12_BASE64:-}" ]]; then
  : "${MACOS_CERTIFICATE_PASSWORD:?CI 簽章模式需要 MACOS_CERTIFICATE_PASSWORD}"
  CI_SIGN_TMP="$(mktemp -d)"
  CI_KEYCHAIN="$CI_SIGN_TMP/pocket-ci-signing.keychain-db"
  CI_KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"
  # keychain 搜尋清單是**持久狀態**,不是行程狀態 —— 先記下原樣,結束時還原,
  # 不然在開發機上重現 CI 模式會把登入 keychain 從清單裡擠掉。
  CI_OLD_KEYCHAINS=("${(@f)$(security list-keychains -d user | sed 's/^ *"//; s/"$//')}")
  CI_OLD_KEYCHAINS=(${CI_OLD_KEYCHAINS:#})   # zsh:空輸出會變一個空元素,濾掉
  # ⚠️ zsh 的 trap EXIT 會**取代**前面那個(上面清 build 鎖的那個),不是疊加,
  # 所以鎖的清理要在這裡重寫一次。
  trap 'security delete-keychain "$CI_KEYCHAIN" >/dev/null 2>&1 || true; { [[ ${#CI_OLD_KEYCHAINS[@]} -gt 0 ]] && security list-keychains -d user -s "${CI_OLD_KEYCHAINS[@]}"; } >/dev/null 2>&1 || true; rm -rf "$CI_SIGN_TMP"; rmdir "$LOCK" 2>/dev/null || true' EXIT
  echo "▸ CI 簽章模式:匯入憑證到 ephemeral keychain"
  printf '%s' "$MACOS_CERTIFICATE_P12_BASE64" | base64 --decode > "$CI_SIGN_TMP/cert.p12"
  security create-keychain -p "$CI_KEYCHAIN_PASSWORD" "$CI_KEYCHAIN"
  security set-keychain-settings -lut 21600 "$CI_KEYCHAIN"
  security unlock-keychain -p "$CI_KEYCHAIN_PASSWORD" "$CI_KEYCHAIN"
  security import "$CI_SIGN_TMP/cert.p12" -k "$CI_KEYCHAIN" \
    -P "$MACOS_CERTIFICATE_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
  security set-key-partition-list -S apple-tool:,apple: -s \
    -k "$CI_KEYCHAIN_PASSWORD" "$CI_KEYCHAIN" >/dev/null
  security list-keychains -d user -s "$CI_KEYCHAIN" "${CI_OLD_KEYCHAINS[@]}"
  rm -f "$CI_SIGN_TMP/cert.p12"
  SIGN_IDENTITY="$(security find-identity -v -p codesigning "$CI_KEYCHAIN" \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "✗ p12 裡找不到 Developer ID Application 身分" >&2
    exit 1
  fi
  echo "  identity: $SIGN_IDENTITY"
  # Developer ID provisioning profile(base64 → 檔案;下面既有的 profile 守門照常跑)
  if [[ -n "${DEVELOPER_ID_PROFILE_BASE64:-}" ]]; then
    DESKTOP_PROFILE="$CI_SIGN_TMP/pocket-desktop-developer-id.provisionprofile"
    printf '%s' "$DEVELOPER_ID_PROFILE_BASE64" | base64 --decode > "$DESKTOP_PROFILE"
    chmod 600 "$DESKTOP_PROFILE"
  fi
  # notarytool 的 ASC API key(base64 → 檔案;餵給既有的 resolve_notary_auth)
  if [[ -n "${APPLE_NOTARY_KEY_P8_BASE64:-}" ]]; then
    : "${APPLE_NOTARY_KEY_ID:?有 APPLE_NOTARY_KEY_P8_BASE64 就要有 APPLE_NOTARY_KEY_ID}"
    : "${APPLE_NOTARY_ISSUER_ID:?有 APPLE_NOTARY_KEY_P8_BASE64 就要有 APPLE_NOTARY_ISSUER_ID}"
    ASC_KEY_PATH="$CI_SIGN_TMP/AuthKey_${APPLE_NOTARY_KEY_ID}.p8"
    printf '%s' "$APPLE_NOTARY_KEY_P8_BASE64" | base64 --decode > "$ASC_KEY_PATH"
    chmod 600 "$ASC_KEY_PATH"
    ASC_KEY_ID="$APPLE_NOTARY_KEY_ID"
    ASC_ISSUER_ID="$APPLE_NOTARY_ISSUER_ID"
  fi
fi

REQUESTED_SIGN_IDENTITY="${SIGN_IDENTITY:-}"
REQUESTED_PROFILE="${PROFILE:-}"
REQUESTED_DESKTOP_PROFILE="${DESKTOP_PROFILE:-}"
SCRIPT_OUT="$OUT"
SCRIPT_APPDIR="$APPDIR"
SCRIPT_VER="$VER"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"   # default: ad-hoc "-"

# ── Public-distribution track (Developer ID + notarization) ──────────────────
# Off by default; the whole block below is gated on NOTARIZE=1 so ad-hoc and
# Development builds are untouched. The release certificate and Developer ID
# profile are documented in docs/M4_DEVELOPER_ID_SIGNING_SPEC.md.
#
# Then:  cp packaging/pocket-release.env.example ~/.pocket-release.env  and fill it
#        NOTARIZE=1 ./packaging/build_dmg.sh
#
# ~/.pocket-release.env (never committed) supplies EITHER of two auth paths
# for notarytool (API key preferred — reuses the same ASC key asc.py already
# uses for TestFlight uploads, no extra Apple-ID app-specific-password needed):
#   SIGN_IDENTITY="Developer ID Application: <name> (4F8B93R3SH)"
#   DESKTOP_PROFILE="$HOME/Library/MobileDevice/Provisioning Profiles/pocket-desktop-developer-id.provisionprofile"
#   TEAM_ID="4F8B93R3SH"
#   # Path A (preferred): App Store Connect API key
#   ASC_KEY_ID="..."  ASC_ISSUER_ID="..."  ASC_KEY_PATH="~/.appstoreconnect/private_keys/AuthKey_....p8"
#   # Path B (fallback): Apple ID + app-specific password
#   APPLE_ID="you@apple.id"          APP_SPECIFIC_PASSWORD="xxxx-xxxx-xxxx-xxxx"
NOTARIZE="${NOTARIZE:-0}"
# CI 簽章模式不吃本機的 ~/.pocket-release.env —— runner 上本來就沒有,而在
# 開發機上重現 CI 模式時,讓它讀進來會把 CI 的 ASC_* 蓋掉,變成「測的是
# 本機憑證路徑,不是 CI 路徑」。
[[ -f "$HOME/.pocket-release.env" && -z "${MACOS_CERTIFICATE_P12_BASE64:-}" ]] && source "$HOME/.pocket-release.env"
OUT="$SCRIPT_OUT"
APPDIR="$SCRIPT_APPDIR"
VER="$SCRIPT_VER"
[[ -n "$REQUESTED_SIGN_IDENTITY" ]] && SIGN_IDENTITY="$REQUESTED_SIGN_IDENTITY"
RELEASE_DESKTOP_PROFILE="${DESKTOP_PROFILE:-}"
# ~/.pocket-release.env is a SHARED file across projects (also used by the
# pocketagent iOS release lane, which sets its own PROFILE="Pocket iOS
# AppStore" for a completely different app). If this script's caller didn't
# explicitly pass PROFILE, don't let a same-named var leaked in from sourcing
# that shared file silently hijack the desktop app's provisioning profile.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"   # re-resolve in case the env file set it
TEAM_ID="${TEAM_ID:-4F8B93R3SH}"

# Embed a matching provisioning profile for every real-signed build. PROFILE on
# the command line wins. DESKTOP_PROFILE is the release-env-safe setting because
# the shared PROFILE variable belongs to the iOS release lane.
DEV_PROFILE="$HOME/Library/MobileDevice/Provisioning Profiles/bcd619b6-c187-49d5-8e53-085e02a79f79.provisionprofile"
DEVELOPER_ID_PROFILE="$HOME/Library/MobileDevice/Provisioning Profiles/pocket-desktop-developer-id.provisionprofile"
if [[ -n "$REQUESTED_PROFILE" ]]; then
  PROFILE="$REQUESTED_PROFILE"
elif [[ -n "$REQUESTED_DESKTOP_PROFILE" ]]; then
  PROFILE="$REQUESTED_DESKTOP_PROFILE"
elif [[ "$NOTARIZE" == "1" ]]; then
  PROFILE="${RELEASE_DESKTOP_PROFILE:-$DEVELOPER_ID_PROFILE}"
else
  PROFILE="$DEV_PROFILE"
fi
PROFILE="${PROFILE/#\~/$HOME}"

SIGN_ENTITLEMENTS=""
# Development and Developer ID builds both embed a profile when they claim
# restricted capabilities. Only Development receives get-task-allow.
if [[ "$SIGN_IDENTITY" != "-" && -f "$PROFILE" ]]; then
  echo "▸ embed provisioning profile: $(basename "$PROFILE")"
  cp "$PROFILE" "$APPDIR/Contents/embedded.provisionprofile"
  DERIVED="$OUT/derived.entitlements"
  PROFILE_PLIST="$OUT/profile.plist"
  security cms -D -i "$PROFILE" > "$PROFILE_PLIST"
  PROFILE_NAME=$(/usr/libexec/PlistBuddy -c 'Print :Name' "$PROFILE_PLIST")
  PROFILE_APP_ID=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$PROFILE_PLIST")
  EXPECTED_APP_ID="${TEAM_ID}.com.pocketagent.desktop"
  if [[ "$PROFILE_APP_ID" != "$EXPECTED_APP_ID" ]]; then
    echo "✗ provisioning profile App ID 不符：$PROFILE_APP_ID（預期 $EXPECTED_APP_ID）" >&2
    exit 1
  fi

  PROVISIONS_ALL_DEVICES=$(/usr/libexec/PlistBuddy -c 'Print :ProvisionsAllDevices' "$PROFILE_PLIST" 2>/dev/null || true)
  if [[ "$NOTARIZE" == "1" && "$PROVISIONS_ALL_DEVICES" != "true" ]]; then
    echo "✗ NOTARIZE=1 必須使用 Developer ID provisioning profile；目前是：$PROFILE_NAME" >&2
    exit 1
  fi
  if [[ "$NOTARIZE" == "1" ]]; then
    PROFILE_CLOUD_CONTAINER=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-identifiers:0' "$PROFILE_PLIST" 2>/dev/null || true)
    PROFILE_CLOUD_ENV=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$PROFILE_PLIST" 2>/dev/null || true)
    if [[ "$PROFILE_CLOUD_CONTAINER" != "iCloud.com.pocketagent" || "$PROFILE_CLOUD_ENV" != "Production" ]]; then
      echo "✗ Developer ID profile 缺少 iCloud.com.pocketagent / Production CloudKit 授權" >&2
      exit 1
    fi
  fi

  /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' "$PROFILE_PLIST" > "$DERIVED"
  if [[ "$NOTARIZE" != "1" ]]; then
    /usr/libexec/PlistBuddy -c 'Add :com.apple.security.get-task-allow bool true' "$DERIVED" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c 'Set :com.apple.security.get-task-allow true' "$DERIVED"
  fi

  # A provisioning profile hands CloudKit entitlements back in wildcard forms
  # that CKContainer rejects at launch with CKException("malformed entitlements"):
  #   · icloud-services arrives as the string "*" — must be an array of strings
  #     (["CloudKit"]).
  #   · a Development profile returns [Production, Development] for the container
  #     environment — its signed entitlement must be the single string Development.
  #     A Developer ID profile already returns the single string Production.
  # Coerce both, or the app SIGABRTs during applicationDidFinishLaunching.
  if /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-services' "$DERIVED" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.icloud-services' "$DERIVED"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.developer.icloud-services array' "$DERIVED"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.developer.icloud-services:0 string CloudKit' "$DERIVED"
  fi
  if [[ "$NOTARIZE" != "1" ]] && /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-environment' "$DERIVED" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.icloud-container-environment' "$DERIVED"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.developer.icloud-container-environment string Development' "$DERIVED"
  fi
  # Profiles may grant wildcard groups, but the app signature must carry
  # concrete values. Leaving `4F8B93R3SH.*` in the signed entitlements makes
  # macOS report "invalid entitlements blob" and ignore them, which breaks the
  # Keychain access-group lookup used by Keychain.swift.
  if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups' "$DERIVED" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Delete :keychain-access-groups' "$DERIVED"
  fi
  /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$DERIVED"
  /usr/libexec/PlistBuddy -c "Add :keychain-access-groups:0 string ${TEAM_ID}.com.pocketagent.desktop" "$DERIVED"
  if /usr/libexec/PlistBuddy -c 'Print :com.apple.developer.ubiquity-kvstore-identifier' "$DERIVED" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :com.apple.developer.ubiquity-kvstore-identifier ${TEAM_ID}.com.pocketagent.desktop" "$DERIVED"
  fi
  SIGN_ENTITLEMENTS="$DERIVED"
  if [[ "$NOTARIZE" == "1" ]]; then
    echo "  profile: $PROFILE_NAME (Developer ID, Production CloudKit)"
    echo "  注意：Apple 不允許 Developer ID profile 使用原生 Sign in with Apple entitlement"
  else
    echo "  profile: $PROFILE_NAME (Development + get-task-allow)"
  fi
elif [[ "$SIGN_IDENTITY" != "-" ]]; then
  echo "✗ 找不到 provisioning profile：$PROFILE" >&2
  echo "  請安裝對應 profile，或用 PROFILE / DESKTOP_PROFILE 指定路徑。" >&2
  exit 1
fi

# Hardened runtime is REQUIRED for notarization; only add it on the Developer ID
# path (it conflicts with the Development build's get-task-allow entitlement).
CODESIGN_OPTS=(--force --generate-entitlement-der)
[[ "$NOTARIZE" == "1" ]] && CODESIGN_OPTS+=(--options runtime --timestamp)

# Must use the same CODESIGN_OPTS as the main app (incl. --options runtime on
# the notarize path) — notarytool rejects the whole archive if ANY embedded
# executable lacks the hardened runtime, even if the app itself has it.
#
# 這裡**掃出來簽**而不是逐個檔名寫死。原本是 `if [[ -x .../cloudflared ]]` 一塊，
# 加 frpc 時就得再複製一塊 —— 而主 app 的 codesign 沒有 --deep（下面那行
# `--verify --deep --strict` 只驗不補簽），所以任何一支漏簽的巢狀執行檔都會在
# 公證階段整包被退，而且是跑完整個建置之後才爆。掃描讓「之後再加一支 binary」
# 不需要記得改這裡。
# 只簽 Mach-O —— 公證在意的是執行檔，不是剛好有 +x 的文字檔。
#
# ⚠️ 2026-12-27:這裡原本是 `-maxdepth 1`,只掃 Resources/ 的第一層。
#    內附 Python 執行環境之後那個假設就破了 —— 一棵 CPython 安裝樹裡有
#    150 個 Mach-O(直譯器、libpython*.dylib、lib-dynload/*.so),全部在
#    子目錄裡。漏簽的下場正是本段原註解警告過的那種:跑完整個建置、公證
#    階段才整包被退。而且 `.so` 不帶執行位元,所以 `-perm -111` 也抓不到。
#    改成遞迴 + 不看執行位元,一律靠 `file` 判斷是不是 Mach-O。
#
#    簽的順序也有意義:**巢狀的先簽、外層後簽**。所以這一段在主 app 的
#    codesign 之前(本來就是),而且 find 的輸出用深度排序,先簽最裡面的。
HELPER_SIGNED=0
while IFS= read -r helper; do
  file -b "$helper" | grep -q 'Mach-O' || continue
  codesign "${CODESIGN_OPTS[@]}" --sign "$SIGN_IDENTITY" "$helper"
  HELPER_SIGNED=$((HELPER_SIGNED + 1))
done < <(find "$APPDIR/Contents/Resources" -type f ! -type l -print | awk '{print gsub(/\//,"/"), $0}' | sort -rn | cut -d' ' -f2-)
echo "▸ codesign nested Mach-O: $HELPER_SIGNED 個"

if [[ "$NOTARIZE" == "1" ]]; then
  echo "▸ codesign (identity: $SIGN_IDENTITY, hardened runtime)"
else
  echo "▸ codesign (identity: $SIGN_IDENTITY)"
fi
if [[ -n "$SIGN_ENTITLEMENTS" ]]; then
  codesign "${CODESIGN_OPTS[@]}" \
    --entitlements "$SIGN_ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" "$APPDIR"
else
  codesign "${CODESIGN_OPTS[@]}" \
    --sign "$SIGN_IDENTITY" "$APPDIR"
fi
codesign --verify --deep --strict --verbose=2 "$APPDIR"

# 公證認證解析。抽成函式是因為現在要公證**兩次**(app 與 dmg),
# 兩邊共用同一組憑證,不該各寫一份。
resolve_notary_auth() {
  [[ ${#NOTARY_AUTH[@]} -gt 0 ]] && return 0
  NOTARY_AUTH=()
  if [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" && -n "${ASC_KEY_PATH:-}" ]]; then
    KEY_PATH_EXPANDED="${ASC_KEY_PATH/#\~/$HOME}"
    if [[ ! -f "$KEY_PATH_EXPANDED" ]]; then
      echo "✗ ASC_KEY_PATH 指的檔案不存在：$KEY_PATH_EXPANDED" >&2
      exit 1
    fi
    echo "▸ notarytool 認證方式：App Store Connect API key ($ASC_KEY_ID)"
    NOTARY_AUTH=(--key "$KEY_PATH_EXPANDED" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
  elif [[ -n "${APPLE_ID:-}" && -n "${APP_SPECIFIC_PASSWORD:-}" ]]; then
    echo "▸ notarytool 認證方式：Apple ID + App 專用密碼"
    NOTARY_AUTH=(--apple-id "$APPLE_ID" --team-id "$TEAM_ID" --password "$APP_SPECIFIC_PASSWORD")
  else
    echo "✗ 缺公證認證資訊（放 ~/.pocket-release.env）。二選一：" >&2
    echo "  A) ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH（建議，沿用既有 ASC API key）" >&2
    echo "  B) APPLE_ID / APP_SPECIFIC_PASSWORD（https://account.apple.com → 登入與安全 → App 專用密碼）" >&2
    exit 1
  fi
}
NOTARY_AUTH=()

# ── 先公證並 staple **app 本身**,再做 DMG ──────────────────────────────────
#
# 2026-10-21 修:這支腳本一直只 staple DMG,**從來沒 staple 過 app**。
# 兩者是分開的票據,而使用者拖進 Applications 之後執行的是**那顆 app**:
# DMG 有票據只保證「下載下來的映像檔驗得過」,app 沒票據時第一次啟動仍要
# 連得到 Apple 的公證服務才驗得過 —— 離線或公司網路擋掉就跳
# 「Apple 無法檢查是否含有惡意軟體」。
#
# 這正是 v0.5.1 那個病的下半身。當時只看到 DMG 缺票據,補了 DMG 卻沒發現
# app 也要。**有網路的人兩種都不會遇到,所以本機怎麼測都測不出來。**
#
# 正確順序(Apple 文件的作法)是兩次提交:
#   app → zip → notarytool → staple app → 用 staple 過的 app 做 DMG
#       → notarytool → staple DMG
# 把 app 放進 DMG 之後才 staple app 沒有用:DMG 裡那份是複本。
if [[ "$NOTARIZE" == "1" ]]; then
  resolve_notary_auth
  # staple 會打 Apple 的票據服務(api.apple-cloudkit.com),CI runner 上瞬斷
# 出了名(2026-11-04 乾跑實錄:公證 Accepted 後 staple 吃 -1005 連線中斷,
# Error 68)。公證已過,票據一定在 —— 失敗幾乎都是網路,重試就好。
staple_retry() {
  local target="$1" i
  for i in 1 2 3 4 5; do
    if xcrun stapler staple "$target"; then return 0; fi
    echo "  staple 第 $i 次失敗,${i}5 秒後重試…" >&2
    sleep $((i * 15))
  done
  echo "✗ staple 重試 5 次仍失敗:$target" >&2
  return 1
}

echo "▸ notarytool submit(app;共兩次公證,這是第一次)"
  APP_ZIP="$OUT/Pocket-app-notarize.zip"
  rm -f "$APP_ZIP"
  /usr/bin/ditto -c -k --keepParent "$APPDIR" "$APP_ZIP"
  xcrun notarytool submit "$APP_ZIP" "${NOTARY_AUTH[@]}" --wait
  rm -f "$APP_ZIP"
  echo "▸ stapler staple(app)"
  staple_retry "$APPDIR"
  xcrun stapler validate "$APPDIR"
fi

echo "▸ create .dmg"
DIST="$OUT/dist"; mkdir -p "$DIST"   # 發行產物統一落 build/dist/
DMG="$DIST/Pocket-$VER.dmg"
STAGE="$OUT/dmg"; mkdir -p "$STAGE"
cp -R "$APPDIR" "$STAGE/"
ln -s /Applications "$STAGE/Applications"   # drag-to-install affordance
hdiutil create -volname "Pocket" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

# 簽 DMG 本身。
#
# 2026-10-21:這支腳本簽 app、簽 cloudflared,就是**沒簽 DMG**。公證與 staple
# 都做了,但那是兩回事 —— `spctl -a -t install <dmg>` 要的是**簽章**,沒簽就回
# `no usable signature`。
#
# v0.5.1 當時的排查訊息其實就寫著 `no usable signature`,但被整個歸因成
# 「缺 staple 票據」。票據確實也缺,所以補了票據之後看起來像修好了 ——
# 直到 v0.8.0 發出去,`verify_release.sh` 在**下載回來的那顆**上又抓到同一行。
# 一個診斷對了一半,比完全沒診斷更容易讓人收手。
#
# 順序必須是:做 DMG → 簽 DMG → 公證 → staple。簽章會改動檔案內容,
# 公證之後再簽會讓票據對不上。
if [[ "$NOTARIZE" == "1" ]]; then
  echo "▸ codesign (dmg)"
  codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
  codesign --verify --verbose=2 "$DMG"
fi

# ── Notarization (public-distribution track) ─────────────────────────────────
# Submit the .dmg to Apple and staple the ticket so any Mac's Gatekeeper accepts
# a double-click with no "unidentified developer" prompt. Gated on NOTARIZE=1.
if [[ "$NOTARIZE" == "1" ]]; then
  if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "✗ NOTARIZE=1 但 SIGN_IDENTITY 還是 ad-hoc(-)。要用 Developer ID Application 憑證。" >&2
    echo "  在 ~/.pocket-release.env 設 SIGN_IDENTITY，並提供 ASC_KEY_ID/ASC_ISSUER_ID/ASC_KEY_PATH" >&2
    echo "  （或 APPLE_ID/APP_SPECIFIC_PASSWORD 作為備援）。" >&2
    exit 1
  fi
  # Path A (preferred): App Store Connect API key — same key asc.py already
  # uses for TestFlight uploads, no separate Apple-ID app-specific password.
  # Path B (fallback): Apple ID + app-specific password.
  resolve_notary_auth
  echo "▸ notarytool submit（dmg;第二次)"
  xcrun notarytool submit "$DMG" "${NOTARY_AUTH[@]}" --wait
  echo "▸ stapler staple"
  staple_retry "$DMG"
  echo "▸ 驗收:兩張票據都要在"
  #
  # 刻意分開驗 app 與 dmg。2026-10-21 之前這裡只驗 app 的 spctl,而 app 的
  # spctl 在有網路時**即使沒有票據也會過**(它會上網查)—— 所以「少了票據」
  # 這件事在這一關是看不出來的。要看就得用 stapler validate,而且兩個都要看。
  ok=1
  if xcrun stapler validate "$APPDIR" >/dev/null 2>&1; then
    echo "  ✅ app 有 staple 票據"
  else
    echo "  ❌ app **沒有** staple 票據 —— 離線/受限網路的使用者第一次開會被擋"; ok=0
  fi
  if xcrun stapler validate "$DMG" >/dev/null 2>&1; then
    echo "  ✅ dmg 有 staple 票據"
  else
    echo "  ❌ dmg **沒有** staple 票據"; ok=0
  fi
  # 這一項是 v0.8.0 發出去之後才被 verify_release.sh 抓到的 —— 本機驗收
  # 當時只看票據,沒看簽章,所以一顆 `no usable signature` 的 DMG 一路過關。
  # 本機該擋的就在本機擋,不要讓它跑到 releases 上才被攔。
  if spctl -a -t install "$DMG" >/dev/null 2>&1; then
    echo "  ✅ dmg 簽章通過 spctl"
  else
    echo "  ❌ dmg **沒簽章**(spctl: no usable signature)"; ok=0
  fi
  spctl -a -vvv "$APPDIR" 2>&1 | sed 's/^/  /' || true
  [[ "$ok" == "1" ]] || { echo "✗ 票據不齊 —— 不要發這顆。" >&2; exit 1; }
fi

# 校驗碼。**一定要在 staple 之後算** —— staple 會改動 DMG 的內容,
# 先算就對不上。
#
# 2026-10-21 補:`cut_release.sh` 印的發行指令一直引用
# `Pocket-<版本>.dmg.sha256`,但**沒有任何東西產生它**(舊的 CI 流程會,
# 本機流程不會)。照著貼 `gh release create` 會因為找不到檔案而失敗。
( cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256" )
echo "▸ sha256: $(cut -d' ' -f1 < "$DMG.sha256")"

echo "✓ done:"
echo "  app: $APPDIR"
echo "  dmg: $DMG"
echo "  sha: $DMG.sha256"
if [[ "$NOTARIZE" != "1" && "$SIGN_IDENTITY" == "-" ]]; then
  echo "  ⚠ ad-hoc 簽章 — 別台 Mac 會被 Gatekeeper 擋，需右鍵→打開（見 docs/INSTALL_FAQ.md）。"
fi
