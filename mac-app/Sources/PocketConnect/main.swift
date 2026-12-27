import AppKit
import PocketConnectKit

// Pocket — macOS menu-bar app.
//
// 2026-10-21 更正:這段原本寫「Supervises the local bridge + Cloudflare
// tunnel」,但同一個檔案 30 行後就寫著「這個 App **不**自己 spawn
// bridge/cloudflared」。檔頭跟內文互相打架,而檔頭是新人會先讀的那一段。
//
// 實際分工:bridge 由 **launchd** 管(`BridgeBootstrap` 裝 LaunchAgent ——
// 直接 spawn 會跟 launchd 搶埠,而且 App 一關服務就死);cloudflared 由
// `TunnelManager` 管。這個 App 做的是:探測通不通、顯示下載 iOS App 的 QR、
// 用 Apple 登入並鑄一張綁定帳號的配對 QR,讓手機配到**這台**桌機。
// Built as a plain AppKit agent (LSUIElement) so it packages into a .app/.dmg
// without Xcode.

// MARK: - Config (the installer/first-run will eventually fill these in)
struct Config {
    // Public connect URL the phone points at (the Cloudflare tunnel hostname).
    // Also the base for all bridge app-API calls (auth/apple, pair/new).
    var connectURL = "https://connect.pocketone.app"
    /// 上面那個預設值的 host。
    ///
    /// 它是**所有安裝共用的後備網域**(維護者的主機),只該用在「還沒有自己的
    /// 網址」的過渡期 —— 絕不可以出現在配對 QR、host 候選、雲端註冊裡。
    /// 正本在 `HostCandidates.sharedFallbackHost`(Kit,測試守得到 ——
    /// 工單 #98 把這顆常數從這裡搬過去,消滅「刻意重寫一次」的影本);
    /// UI 層守門見 `PairingCodeController.refresh()`。
    static let sharedFallbackHost = HostCandidates.sharedFallbackHost
    /// Fixed Apple web-auth broker. Unlike connectURL/tunnel discovery, Apple's
    /// registered return URL cannot change per user or per launch.
    ///
    /// **這裡刻意不是 `sharedFallbackHost`。** 2026-12-26 以前它跟 connectURL
    /// 同值,也就是說**每個使用者的桌面端登入都要經過維護者那台 Mac**
    /// (connect.pocketone.app → cloudflared → 他家裡的 bridge:8081)。
    /// 那台一關機、一斷網、一換 IP,全體新使用者就登不進來 —— 而且症狀是
    /// 「登入轉圈圈」,看不出跟別人的個人電腦有關。
    ///
    /// broker 已搬到 id 中心(`pocket_id/apple_web.py`,2026-12-26 上線並驗過
    /// 完整授權網址:client_id=com.pocketagent.web、redirect_uri 指向
    /// id.pocketone.app)。**不要為了「統一網域」把它改回 connectURL。**
    ///
    /// ⚠️ 這條不變量**沒有測試守著**,只有這段註解。原因:`Config` 住在
    /// executableTarget `PocketConnect`,而 `Package.swift` 裡唯一的 testTarget
    /// 只依賴 `PocketConnectKit` —— 測試碼讀不到這個型別。隔壁
    /// `SharedFallbackHostTests` 之所以是「刻意重寫一次常數」而不是 import,
    /// 就是同一個限制。改這一行的人請自己想一次上面那段。
    ///
    /// 路徑沿用 `/app/v1/...`:id 中心那邊收了相容別名(pocket-id PR #15),
    /// 所以這次只換網域、不動 `Bridge.swift` 裡的路徑。
    var webAuthURL = "https://id.pocketone.app"
    // Where users download the iOS app (App Store).
    var downloadURL = "https://apps.apple.com/app/id6787644476"
    // UserDefaults flag marking first-run onboarding as complete.
    let onboardedKey = "pocketConnectOnboarded"
    // Local bridge port — CloudKit hostCandidates (tailnet/LAN URLs) point the
    // phone straight at it. Kept in sync with BridgeInstallLayout so the app,
    // the LaunchAgent and the QR payload all agree on one port.
    var bridgePort = BridgeInstallLayout.resolve(
        home: NSHomeDirectory(),
        environment: ProcessInfo.processInfo.environment).port
}

// MARK: - Reachability prober
// 這個 App **不**自己 spawn bridge/cloudflared:bridge 由 launchd 管
// (見 BridgeBootstrap — 裝 LaunchAgent 才是正確做法,直接 spawn 會跟 launchd 搶埠、
// 且 App 一關服務就死),cloudflared 由 TunnelManager 管。這裡只剩「通不通」的探測。
final class Supervisor {
    var onChange: (() -> Void)?
    private let cfg: Config
    init(_ cfg: Config) { self.cfg = cfg }

    // Reachability check: is the public URL answering? (bridge returns 401/403 w/o
    // a token, which still proves the pipe is up.)
    func probe(_ url: String, _ done: @escaping (Bool) -> Void) {
        probeLatency(url) { ok, _ in done(ok) }
    }

    // Same probe, also timing the round trip — dashboard §5 M2c 驗收 ① wants
    // "bridge 存活/延遲" at a glance. latencyMs is nil when unreachable.
    func probeLatency(_ url: String, _ done: @escaping (Bool, Double?) -> Void) {
        guard let u = Self.healthURL(for: url) else { return done(false, nil) }
        var r = URLRequest(url: u, timeoutInterval: 6)
        r.setValue("PocketConnect/1.0", forHTTPHeaderField: "User-Agent")
        let start = DispatchTime.now()
        URLSession.shared.dataTask(with: r) { _, resp, _ in
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200..<300).contains(status)
            DispatchQueue.main.async { done(ok, ok ? elapsedMs : nil) }
        }.resume()
    }

    private static func healthURL(for baseURL: String) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = "/health"
        } else if trimmedPath != "health" {
            components.path = components.path.hasSuffix("/") ? components.path + "health" : components.path + "/health"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }
}

// MARK: - App
final class AppDelegate: NSObject, NSApplicationDelegate, OnboardingDelegate {
    let cfg = Config()
    lazy var supervisor = Supervisor(cfg)
    // 連線網址：使用者自訂（進階）> 自動臨時 tunnel（免費）> 內建 fallback。
    private let customURLKey = "pocketCustomConnectURL"
    var customConnectURL: String? {
        let s = UserDefaults.standard.string(forKey: customURLKey)
        return (s?.isEmpty ?? true) ? nil : s
    }
    var autoTunnelURL: String?
    var effectiveConnectURL: String { customConnectURL ?? autoTunnelURL ?? cfg.connectURL }
    var localBridgeURL: String { "http://127.0.0.1:\(cfg.bridgePort)" }
    /// 配對 API 的基底:配對是對**使用者自己的 bridge** 發的。公網網址退到
    /// 共用後備(維護者的機器)時,改打本機 —— 不然 pair/new 會把配對 token
    /// 送到別人的主機(工單 #98,與 QR 守門同一條不變量)。
    var pairingBaseURL: String {
        HostCandidates.isSharedFallback(effectiveConnectURL) ? localBridgeURL : effectiveConnectURL
    }
    lazy var bridge = BridgeClient(baseURL: localBridgeURL, pairingBaseURL: pairingBaseURL)
    lazy var webAuthBridge = BridgeClient(baseURL: cfg.webAuthURL)
    lazy var tunnelManager = TunnelManager(localPort: cfg.bridgePort,
                                           cloudflaredPath: TunnelManager.resolveCloudflaredPath())
    var statusItem: NSStatusItem!
    var downloadQRWindow: NSWindow?
    var reachable = false

    // Onboarding + pairing state.
    private var onboarding: OnboardingWindowController?
    private var webAppleSignIn: WebAppleSignInCoordinator?

    // M2 — Claude/Codex account linking window (retained so it isn't deallocated
    // while open; recreated on demand from the menu).
    private var accountLinking: AccountLinkingWindowController?

    // M3 — 執行環境偵測 + bridge bootstrap。
    lazy var bridgeBootstrap = BridgeBootstrap()
    private var environmentModel: BridgeEnvironmentModel?
    /// 最近一次偵測的結果（選單顯示 + 登入前的把關）。
    private(set) var environmentState: BridgeEnvironmentState?

    // 首次安裝引導精靈(六列檢查清單)。QR 的閘門住在這裡 —— 見 SetupWizard.swift。
    private var wizardModel: SetupWizardModel?
    private var wizardAgents: AgentConnectModel?
    /// 最近一次算出來的 QR 閘門。選單的「配對新裝置」也要吃這個,
    /// 不然使用者關掉引導視窗、從選單繞進去,就又能掃到一個沒引擎的空殼。
    private(set) var qrGate: QRGate = .waitingBridge
    /// 使用者在「這台電腦還沒檢查完」的時候就按了 Apple 登入。
    /// 不能默默吞掉(那就是 1.0.4「按了沒反應」的樣子),也不該用一個還沒算完的
    /// 判決去擋他 —— 記下來,定論一到就替他把登入接著走完。
    private var pendingSignIn = false

    // CloudKit discovery layer (M2a) — nil until setupCloudSync() runs.
    var cloudSync: CloudSyncController?
    var cloudStatusText = "—"

    // 自動更新(feed = GitHub releases/latest;見 Updater.swift 的安全鏈)。
    let updater = Updater()

    // Dashboard window (M2c) — lazily created on first "儀表板…" click.
    // Foreground refresh timer runs only while the window is open — a
    // fallback for the CKSubscription push (design §3.2 "前景 fetch 兜底").
    var dashboardWindow: NSWindow?
    var dashboardModel: DashboardViewModel?
    var dashboardRefreshTimer: Timer?

    private var isSignedIn: Bool { Keychain.loadSessionToken() != nil }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)   // menu-bar only
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Self.menuBarIcon(connected: false)   // CIS §06 彩色雙態
            button.imagePosition = .imageOnly
            button.toolTip = "Pocket"
        }
        supervisor.onChange = { [weak self] in self?.rebuildMenu() }
        rebuildMenu()
        // periodic reachability poll
        Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in self?.poll() }
        poll()
        updater.startBackgroundChecks()

        // M3 — 每次啟動都跑一次環境健檢（不只首次啟動）。環境會壞掉：使用者可能
        // 砍了 LaunchAgent、升級系統弄掉 python、或另一個程式占走了埠。
        refreshEnvironment()

        // First-run: show onboarding unless already completed.
        if !UserDefaults.standard.bool(forKey: cfg.onboardedKey) {
            presentOnboarding()
        }

        // 開發/自動化驗證用:POCKET_SHOW_DASHBOARD=1 啟動即開控制台
        // (menu-bar app 沒視窗,UI 驗證不用再手點選單)。
        if ProcessInfo.processInfo.environment["POCKET_SHOW_DASHBOARD"] == "1" {
            DispatchQueue.main.async { [weak self] in self?.showDashboard() }
        }

        // CloudKit discovery (M2a) — self-gating: silently off on builds
        // without the iCloud entitlement or when no iCloud account is present.
        setupCloudSync()

        // 免費零設定：沒設自己的固定網址 → 自動開一條臨時 tunnel（trycloudflare），
        // 網址回來就重建 client、刷新畫面。設了自訂網址（進階）就不開。
        if customConnectURL == nil {
            tunnelManager.onURL = { [weak self] url in
                guard let self else { return }
                self.autoTunnelURL = url
                self.onConnectURLChanged()
            }
            tunnelManager.start()
        }
    }

    /// 重跑一次環境健檢並更新選單。
    func refreshEnvironment() {
        bridgeBootstrap.probe { [weak self] _, state in
            guard let self else { return }
            self.environmentState = state
            self.rebuildMenu()
            // QR 閘門要跟著環境走(不只在引導視窗開著時才算)。bridge 沒活就不必問
            // 引擎 —— 問不準,而且擋住的理由本來就在前面那一列。
            guard state.isReady else { return self.qrGate = .waitingBridge }
            self.bridge.fetchAgentAuth { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let snapshot):
                    if snapshot.hasUsableAgent {
                        self.qrGate = .ready
                    } else if snapshot.isStillChecking {
                        self.qrGate = .checkingAgents
                    } else {
                        // 按過「我只要檔案和終端機」就照樣放行(見 QRGate.readyWithoutAgent)。
                        self.qrGate = self.setupWizard().allowsNoAgent
                            ? .readyWithoutAgent : .noUsableAgent
                    }
                case .failure:
                    // 問不到就別改判決(避免網路抖一下就把能用的使用者關在外面)。
                    break
                }
            }
        }
    }

    func poll() {
        // The desktop app's own control path is the local bridge. The public
        // tunnel can churn or fail DNS while local Hermes remains healthy, so
        // do not use it for the menu-bar connection light.
        supervisor.probe(localBridgeURL) { [weak self] ok in
            guard let self else { return }
            self.reachable = ok
            // v005 狀態列雙態:連線/離線各自的 template 圖(系統自動配
            // light/dark);tooltip 保留文字說明。
            self.statusItem.button?.image = Self.menuBarIcon(connected: ok)
            self.statusItem.button?.toolTip = ok ? L10n.t("Pocket — ● 已連線") : L10n.t("Pocket — ○ 離線")
            self.rebuildMenu()
        }
    }

    /// CIS §06 狀態列雙態(彩色,非 template):
    ///   · connected = 貼紙口袋(box logo 貼紙縫上,MenuBarIconOn)
    ///   · offline   = 素口袋(MenuBarIconOff)
    /// 「連上了＝貼紙縫上去了」;彩色 icon 在一排灰 template icon 裡最大聲,
    /// 是刻意的品牌選擇(與 `Pocket macOS` 的 MenuBarExtra 一致,PR #113)。
    /// 因此 **isTemplate=false** —— 若設 true,AppKit 只拿 alpha 當遮罩,填滿的
    /// 彩色口袋就變一坨白方塊(這正是先前的 bug)。Falls back to the legacy
    /// monochrome MenuBarIcon.png(仍 template)when the dual-state assets are
    /// missing from an old bundle.
    private static func menuBarIcon(connected: Bool) -> NSImage {
        let name = connected ? "MenuBarIconOn" : "MenuBarIconOff"
        let coloredURL = Bundle.main.url(forResource: name, withExtension: "png")
        guard let url = coloredURL
                ?? Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            // Fallback so the app never crashes if the asset is missing from
            // an old bundle — draws a plain "P" as a last resort.
            let size = NSSize(width: 18, height: 18)
            let fallback = NSImage(size: size, flipped: false) { rect in
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 15, weight: .bold),
                    .foregroundColor: NSColor.black,
                ]
                let text = "P" as NSString
                let textSize = text.size(withAttributes: attrs)
                text.draw(at: NSPoint(x: rect.midX - textSize.width / 2,
                                      y: rect.midY - textSize.height / 2), withAttributes: attrs)
                return true
            }
            fallback.isTemplate = true
            return fallback
        }
        // Menu bar icons read best around 18pt tall — scale the high-res source.
        image.size = NSSize(width: 18 * (image.size.width / image.size.height), height: 18)
        // Colored dual-state pocket renders as-is (CIS §06); only the legacy
        // monochrome MenuBarIcon.png fallback is a recolorable template.
        image.isTemplate = (coloredURL == nil)
        return image
    }

    func rebuildMenu() {
        let m = NSMenu()
        // 第一行：燈號 + 連線狀態（反白不可點）。
        let status = NSMenuItem(title: reachable ? L10n.t("● 已連線") : L10n.t("○ 未連線"), action: nil, keyEquivalent: "")
        status.isEnabled = false
        m.addItem(status)
        // 第二行：登入狀態（反白不可點）。
        let loginLine = NSMenuItem(title: isSignedIn ? L10n.t("● 已登入") : L10n.t("○ 尚未登入"), action: nil, keyEquivalent: "")
        loginLine.isEnabled = false
        m.addItem(loginLine)
        // M3 — 環境沒就緒時，選單就直接說出原因並給入口，別讓使用者自己猜。
        if let state = environmentState, !state.isReady {
            let envLine = NSMenuItem(title: "⚠ " + Self.environmentSummary(state),
                                     action: #selector(showEnvironmentSetup), keyEquivalent: "")
            m.addItem(envLine)
        }
        m.addItem(.separator())
        // 未登入 → 只能「登入」；登入後才有「控制台」+「帳號連結」。
        if isSignedIn {
            m.addItem(NSMenuItem(title: L10n.t("控制台"), action: #selector(showDashboard), keyEquivalent: "d"))
            m.addItem(NSMenuItem(title: L10n.t("帳號連結…"), action: #selector(showAccountLinking), keyEquivalent: "l"))
        } else {
            m.addItem(NSMenuItem(title: L10n.t("登入…"), action: #selector(showLogin), keyEquivalent: "d"))
        }
        // 啟動路徑的另一半：手機那頭要先有 App。QR 直接掃到 App Store。
        m.addItem(NSMenuItem(title: L10n.t("下載手機 App…"), action: #selector(showDownloadQR), keyEquivalent: ""))
        m.addItem(.separator())
        // 自動更新:手動入口。背景每 24h 也會查一次(applicationDidFinishLaunching)。
        // **先算出來再插值** —— 插值裡放巢狀字串,`.strings` 的 key 會在第一個
        // 內層引號就斷掉(見 packaging/l10n_wrap.py 的檔頭)。
        let verSuffix = Updater.currentVersion.map { " (\($0))" } ?? ""
        m.addItem(NSMenuItem(title: L10n.t("檢查更新…\(verSuffix)"),
                             action: #selector(checkForUpdates), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: L10n.t("狀態列隱藏"), action: #selector(hideStatusBar), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: L10n.t("結束"), action: #selector(quit), keyEquivalent: ""))
        m.items.forEach { $0.target = self }
        statusItem.menu = m
    }

    /// 未登入時選單的「登入…」入口 → 開登入頁。
    @objc func showLogin() { presentOnboarding() }

    /// 選單「檢查更新…」。
    @objc func checkForUpdates() { updater.checkInteractively() }

    /// M3 —「執行環境」入口。已登入就開控制台（那裡有常駐的環境卡），
    /// 還沒登入就開引導視窗的環境頁。
    @objc func showEnvironmentSetup() {
        if isSignedIn {
            showDashboard()
        } else {
            presentOnboarding()
        }
    }

    /// 選單那一行的一句話。
    static func environmentSummary(_ state: BridgeEnvironmentState) -> String {
        switch state {
        case .ready: return L10n.t("執行環境已就緒")
        case .readyButNoToken: return L10n.t("缺 BRIDGE_TOKEN")
        case .installedNotRunning: return L10n.t("Bridge 沒在跑")
        case .needsInstall: return L10n.t("Bridge 尚未安裝")
        case .portBusy: return L10n.t("Bridge 埠被占用")
        case .missingPython: return L10n.t("缺 Python 3.10+")
        case .missingBridgeSource: return L10n.t("找不到 Bridge 程式")
        }
    }

    /// 連線網址變了（拿到臨時 tunnel、或使用者改自訂網址）→ 重建 client、更新畫面。
    func onConnectURLChanged() {
        bridge = BridgeClient(baseURL: localBridgeURL, pairingBaseURL: pairingBaseURL)
        rebuildMenu()
        dashboardModel?.refresh()
        poll()
    }

    /// 使用者設/清自己的固定網址（進階）。填了 → 停臨時 tunnel、用自訂；
    /// 清空 → 回到免費自動 tunnel。
    func setCustomConnectURL(_ url: String?) {
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        UserDefaults.standard.set(value, forKey: customURLKey)
        if value == nil {
            // 回到免費自動 tunnel
            tunnelManager.onURL = { [weak self] u in
                guard let self else { return }
                self.autoTunnelURL = u
                self.onConnectURLChanged()
            }
            tunnelManager.start()
        } else {
            // 用自訂網址 → 不需要臨時 tunnel
            tunnelManager.stop()
            autoTunnelURL = nil
        }
        onConnectURLChanged()
    }

    /// M2 —「帳號連結…」入口 → 開 Claude/Codex 帳號連結視窗（獨立於 Apple 登入
    /// 與 QR 配對流程；開窗即冷啟動偵測兩邊 CLI 狀態）。
    @objc func showAccountLinking() {
        let controller = accountLinking ?? AccountLinkingWindowController()
        accountLinking = controller
        controller.present()
    }

    /// 把登入時的網路錯誤翻成看得懂、可行動的中文（防呆）。
    static func friendlyLoginError(_ e: Error) -> String {
        if let urlErr = e as? URLError {
            switch urlErr.code {
            case .timedOut:
                return L10n.t("連線逾時,請確認網路後再按一次登入。")
            case .notConnectedToInternet, .networkConnectionLost:
                return L10n.t("網路中斷了,確認網路後再試一次。")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return L10n.t("暫時連不到伺服器,請稍後再試。")
            default:
                return L10n.t("登入連線出錯（\(String(urlErr.code.rawValue))）,請再試一次。")
            }
        }
        return L10n.t("登入失敗:\(e.localizedDescription)")
    }

    /// 隱藏選單列圖示（服務照跑）。先跳提醒說明怎麼叫回來，按「確認」才真的隱藏。
    /// 使用者在 Finder / Launchpad 再點一次已經在跑的 App。
    ///
    /// 2026-10-18 一星風險排查:「隱藏選單列圖示」的確認框告訴使用者
    /// 「之後要再顯示圖示,從『應用程式』或 Launchpad 重新開啟 Pocket 就會
    /// 回來」—— 但 App 是 `LSUIElement`(無 Dock 圖示)、而且已經在跑,重新
    /// 開啟只會**啟用既有實例**,沒有任何程式碼把 status item 放回來。
    ///
    /// 結果:使用者照著我們自己寫的指示做,圖示不會回來;App 在背景跑著但他
    /// 沒有任何 UI 可以操作,只能去活動監視器殺掉它。那是一道單向門。
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        if !statusItem.isVisible { statusItem.isVisible = true }
        return true
    }

    @objc func hideStatusBar() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.t("要隱藏選單列圖示嗎？")
        alert.informativeText = L10n.t("Pocket 會繼續在背景執行（配對、連線都照常）。\n\n之後要再顯示圖示，從「應用程式」或 Launchpad 重新開啟 Pocket 就會回來。")
        alert.addButton(withTitle: L10n.t("確認隱藏"))
        alert.addButton(withTitle: L10n.t("取消"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            statusItem.isVisible = false
        }
    }

    /// 結束 App。bridge 由 launchd 管、不隨 App 結束（手機要能一直連得到），
    /// 這裡只收掉 App 自己開的臨時 tunnel。
    @objc func quit() { tunnelManager.stop(); NSApp.terminate(nil) }

    // MARK: Download-app QR (unchanged behaviour, now using shared makeQR).
    @objc func showDownloadQR() {
        let img = makeQR(cfg.downloadURL, size: 320)
        let win = downloadQRWindow ?? makeDownloadQRWindow()
        downloadQRWindow = win
        if let iv = win.contentView?.subviews.compactMap({ $0 as? NSImageView }).first { iv.image = img }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeDownloadQRWindow() -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = L10n.t("下載 Pocket App")
        win.center()
        let content = NSView(frame: win.contentRect(forFrameRect: win.frame))
        let iv = NSImageView(frame: NSRect(x: 20, y: 80, width: 320, height: 320))
        iv.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: L10n.t("用手機相機掃描下載 Pocket App"))
        label.frame = NSRect(x: 0, y: 36, width: 360, height: 20)
        label.alignment = .center; label.textColor = .secondaryLabelColor
        content.addSubview(iv); content.addSubview(label)
        win.contentView = content
        return win
    }

    // MARK: 配對新裝置 — 開控制台並在裡面內嵌產生 QR（不再另開視窗）。
    @objc func showPairingQR() {
        guard isSignedIn else { presentOnboarding(); return }
        // 閘門也守這裡:沒有任何 AI 引擎登入好就別發 QR,否則手機配對「成功」之後
        // 進 Claude Code 分頁是鎖頭,使用者只會覺得產品壞了。改成回引導精靈補齊。
        //
        // 現場重新問一次(不吃快取的舊判決):bridge 端自己有 60s 快取,成本很低。
        // 問不到時 fail-open —— 網路抖一下不該把本來能用的人關在門外。
        //
        // 2026-12-27:按過「我只要檔案和終端機」的人不再走這一關 —— 他已經明確
        // 表示過不需要 AI 引擎,再把他推回清單就是在跟他吵架。
        let optedOut = setupWizard().allowsNoAgent
        bridge.fetchAgentAuth { [weak self] result in
            guard let self else { return }
            if case .success(let snapshot) = result,
               !snapshot.hasUsableAgent, !snapshot.isStillChecking, !optedOut {
                self.qrGate = .noUsableAgent
                return self.presentOnboarding()
            }
            self.qrGate = .ready
            self.showDashboard()
            self.dashboardModel?.startPairing()
        }
    }

    // MARK: Onboarding
    @objc func resetOnboarding() {
        webAppleSignIn?.cancel()
        webAppleSignIn = nil
        Keychain.clearSessionToken()
        UserDefaults.standard.set(false, forKey: cfg.onboardedKey)
        // 登出 → 強制關掉控制台，回到登入頁。
        dashboardModel?.stopPairing()
        dashboardWindow?.close()
        dashboardWindow = nil
        dashboardModel = nil
        rebuildMenu()
        presentOnboarding()
    }

    private func presentOnboarding() {
        let controller = onboarding ?? OnboardingWindowController()
        controller.flowDelegate = self
        onboarding = controller
        controller.present()
        gateOnEnvironment(controller)
    }

    /// 登入前先把關 —— 現在把的不只是 bridge,而是整條「掃上去馬上用」的鏈:
    /// ① python ② bridge ③ 對外通道 ④ Claude Code ⑤ Codex ⑥ QR。
    /// 六列該綠的綠了才放人去登入/掃 QR;還沒好就停在引導精靈上,每一列自己給下一步。
    private func gateOnEnvironment(_ c: OnboardingWindowController) {
        let wizard = setupWizard()
        wizard.onGateOpened = { [weak self] in
            guard let self else { return }
            self.qrGate = .ready
            self.rebuildMenu()
            // 清單剛剛才全部過關 → 不自動跳走,讓使用者看到「準備好了」的收尾,
            // 他自己按 ⑥ 那顆鈕才往下走(onRequestQR)。
        }
        wizard.onRequestQR = { [weak c] in c?.showWelcome() }
        // 先探一次:整條鏈本來就通的機器直接看到登入頁,不要多一個畫面擋路;
        // 只要有一列沒過(含「AI 引擎都沒登入」)就把清單攤開。
        wizard.onFirstEvaluation = { [weak self, weak c] allows in
            guard let self, let c else { return }
            self.qrGate = allows ? .ready : .noUsableAgent
            self.rebuildMenu()
            // 他剛剛在「還在檢查」的時候按了登入 —— 定論到了就照正常路徑把它走完,
            // 不要把他丟回清單(他要的是登入,不是再看一次檢查表)。
            if self.pendingSignIn {
                self.pendingSignIn = false
                self.onboardingDidTapSignIn(c)
                return
            }
            if allows { c.showWelcome() } else { c.showWizard(model: wizard) }
        }
        wizard.evaluateOnce()
    }

    /// 引導精靈的 model(選單與引導視窗共用同一顆,狀態才不會兩邊講不一樣的話)。
    private func setupWizard() -> SetupWizardModel {
        if let wizardModel { return wizardModel }
        let agents = wizardAgents ?? AgentConnectModel()
        wizardAgents = agents
        let environment = environmentModel
            ?? BridgeEnvironmentModel(bootstrap: bridgeBootstrap, agents: agents)
        environmentModel = environment
        environment.onBecameReady = { [weak self] in self?.rebuildMenu() }
        let model = SetupWizardModel(
            environment: environment,
            agentConnect: agents,
            bridgeClient: { [weak self] in
                self?.bridge ?? BridgeClient(baseURL: "http://127.0.0.1:\(BridgeInstallLayout.defaultPort)")
            },
            // ③ 只准報「實測連得上」的公網網址 —— 連不上就老實說只能在同一個網路用。
            //    共用後備網域也不准報:它「連得上」是因為那是**維護者的機器**在回,
            //    不是這台(工單 #98)。
            verifiedTunnelURL: { [weak self] in
                guard let self, self.reachable else { return nil }
                let url = self.effectiveConnectURL
                return HostCandidates.isSharedFallback(url) ? nil : url
            },
            bridgePort: cfg.bridgePort)
        // 精靈每探一次,選單那一行就跟著更新(不然使用者在精靈裡裝好了 bridge,
        // 選單還在說「Bridge 尚未安裝」)。
        model.onBridgeProbed = { [weak self] state in
            guard let self else { return }
            self.environmentState = state
            self.rebuildMenu()
        }
        wizardModel = model
        return model
    }

    // OnboardingDelegate — the delegate owns the actual auth + pairing calls.
    func onboardingDidTapSignIn(_ c: OnboardingWindowController) {
        let wizard = setupWizard()

        // ── ① 還在檢查這台電腦 ────────────────────────────────────────────
        // 絕對不能什麼都不做就 return。先講一句話、把轉圈留著,定論一到就自己接著走。
        guard wizard.hasVerdict else {
            pendingSignIn = true
            c.showSignInNotice(L10n.t("正在檢查這台 Mac 的連線,幾秒就好…"))
            return
        }

        // ── ② 只有「bridge 還沒活」才真的擋登入 ───────────────────────────
        // 登入請求本身是打到這台電腦的 bridge,bridge 沒活就只會拿到看不懂的網路
        // 錯誤 —— 這一關留著是對的。
        //
        // ⚠️ 2026-12-27 事故修正:這裡原本的條件是 `!wizard.plan.gate.allowsQR`,
        // 等於「沒裝好 Claude Code 或 Codex 就不准登入」。而且擋下來時送的是
        // `c.showSignInError("")` —— 空字串會把錯誤列**清空**,畫面上什麼都沒變,
        // 使用者看到的就是「按了 Apple 登入沒反應」。1.0.4 全體新使用者的災情就是
        // 這一段。登入是身分,引擎是環境,兩件事不該綁在一起:引擎那一關由 ⑥ QR
        // 自己擋(而且現在有「我只要檔案和終端機」的逃生口)。
        if wizard.plan.gate == .waitingBridge {
            c.showSignInError(wizard.plan.gate.message)
            c.showWizard(model: wizard)
            return
        }
        if AppleSignInCoordinator.isAvailableForCurrentBuild {
            startNativeAppleSignIn(c)
        } else {
            startWebAppleSignIn(c)
        }
    }

    private func startNativeAppleSignIn(_ c: OnboardingWindowController) {
        guard let window = c.window else { return }
        let coordinator = AppleSignInCoordinator(presentingOver: window)
        coordinator.start { [weak self, weak c] result in
            guard let self, let c else { return }
            switch result {
            case .failure(let error):
                c.showSignInError(Self.friendlyLoginError(error))
            case .success(let credential):
                self.bridge.authApple(
                    appleUserID: credential.userID,
                    identityToken: credential.identityToken,
                    displayName: credential.displayName,
                    email: credential.email
                ) { [weak self, weak c] authResult in
                    guard let self, let c else { return }
                    self.completeAppleSignIn(authResult, controller: c)
                }
            }
        }
    }

    private func startWebAppleSignIn(_ c: OnboardingWindowController) {
        webAppleSignIn?.cancel()
        let coordinator = WebAppleSignInCoordinator(bridge: webAuthBridge)
        webAppleSignIn = coordinator
        coordinator.start { [weak self, weak c] result in
            guard let self, let c else { return }
            self.webAppleSignIn = nil
            switch result {
            case .failure(let error):
                c.showSignInError(Self.friendlyLoginError(error))
            case .success(let identity):
                self.bridge.authApple(
                    appleUserID: identity.appleUserID,
                    identityToken: identity.identityToken,
                    displayName: identity.displayName,
                    email: identity.email
                ) { [weak self, weak c] authResult in
                    guard let self, let c else { return }
                    self.completeAppleSignIn(authResult, controller: c)
                }
            }
        }
    }

    private func completeAppleSignIn(
        _ result: Result<AppleAuthResult, Error>,
        controller c: OnboardingWindowController
    ) {
        switch result {
        case .failure(let error):
            c.showSignInError(Self.friendlyLoginError(error))
        case .success(let session):
            let status = Keychain.saveSessionToken(session.sessionToken)
            guard status == errSecSuccess else {
                return c.showSignInError(L10n.t("無法寫入 Keychain (OSStatus \(String(status)))"))
            }
            UserDefaults.standard.set(true, forKey: cfg.onboardedKey)
            rebuildMenu()
            c.window?.close()
            onboarding = nil
            // M1 spec §2：登入成功後直接看到配對 QR，不要讓使用者自己再去找。
            // 控制台就是 QR 的家，所以開控制台 + 立刻產碼。
            showDashboard()
            dashboardModel?.startPairing()
        }
    }

    func onboardingWindowDidClose(_ c: OnboardingWindowController) {
        webAppleSignIn?.cancel()
        webAppleSignIn = nil
        onboarding = nil
    }
}

// M3 乾跑出口：POCKET_ENV_DOCTOR=1 只跑環境偵測、印出 JSON 就結束，不開 UI。
// 把 POCKET_BRIDGE_* 那組路徑指到一個 TEMP prefix，就能在現有機器上重現
// 「全新 Mac」的每一個分支（缺 python / 缺 bridge / 沒 plist / 已在跑 / 埠被占）。
if BridgeEnvironmentDoctor.isRequested {
    BridgeEnvironmentDoctor.runAndExit()
}

// 引導精靈的畫面乾跑出口:POCKET_WIZARD_SHOT=/path/out.png 把六列清單渲染成 PNG
// 就結束(不開真視窗、不進 Dock)。各種引擎狀態的樣子由 SetupWizardTests 覆蓋 ——
// 假資料覆寫鉤子已從產品碼移除(測試鉤子不該長在出貨路徑上)。
if let shotPath = WizardShot.requestedPath {
    WizardShot.runAndExit(path: shotPath)
}

let app = NSApplication.shared
// 更新鏈無頭自測(見 Updater.runE2E)— 在 AppKit 起來前攔截,直接跑完退出。
if CommandLine.arguments.contains("--update-e2e") {
    exit(Updater.runE2E())
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()
