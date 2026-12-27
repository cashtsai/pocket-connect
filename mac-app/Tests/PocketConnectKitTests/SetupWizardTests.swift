import XCTest
@testable import PocketConnectKit

// 首次安裝引導精靈的決策層測試。
//
// 這幾條就是「掃上去馬上用」的保證,壞一條就是使用者配對成功卻看到空殼:
//   • 兩個引擎都沒登入 → QR 必須被擋
//   • 只有 Claude Code 登入 → 放行
//   • bridge 沒跑 → 擋在 ② ,而且**不會**去問引擎(問不準,不能冤枉使用者)
final class SetupWizardTests: XCTestCase {

    private let home = "/Users/tester"
    private var layout: BridgeInstallLayout {
        BridgeInstallLayout.resolve(home: home, environment: [:])
    }

    /// 一台 bridge 已經跑起來、python 也有的機器(① ② 綠)。
    private var healthyProbe: BridgeEnvironmentProbe {
        BridgeEnvironmentProbe(pythonPath: "/opt/homebrew/bin/python3",
                               bridgeSource: .installed("\(home)/bridge"),
                               launchAgentInstalled: true,
                               tokenSource: .pocketLaunchAgent,
                               health: .ok)
    }

    private var lanOnly: ReachabilityReport {
        ReachabilityReport.make(localIPv4: ["192.168.1.20"], bridgePort: 8081, tunnelURL: nil)
    }

    private func plan(bridgeState: BridgeEnvironmentState?,
                      probe: BridgeEnvironmentProbe? = nil,
                      agents: AgentAuthSnapshot?,
                      reach: ReachabilityReport? = nil) -> SetupWizardPlan {
        SetupWizardPlanner.plan(bridgeState: bridgeState,
                                probe: probe ?? healthyProbe,
                                layout: layout,
                                agents: agents,
                                reach: reach ?? lanOnly)
    }

    private func agent(installed: Bool, loggedIn: Bool? = nil, account: String? = nil)
        -> AgentAuthSnapshot.Agent {
        .init(installed: installed, loggedIn: loggedIn, account: account)
    }

    /// 「我只要檔案和終端機」按過之後的同一組輸入。
    private func planOptedOut(bridgeState: BridgeEnvironmentState?,
                              probe: BridgeEnvironmentProbe? = nil,
                              agents: AgentAuthSnapshot?,
                              reach: ReachabilityReport? = nil) -> SetupWizardPlan {
        SetupWizardPlanner.plan(bridgeState: bridgeState,
                                probe: probe ?? healthyProbe,
                                layout: layout,
                                agents: agents,
                                reach: reach ?? lanOnly,
                                allowsNoAgent: true)
    }

    // MARK: - 硬規則:QR 擋放

    func testBothAgentsLoggedOutBlocksQR() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: false),
                                               codex: agent(installed: true, loggedIn: false)))
        XCTAssertEqual(p.gate, .noUsableAgent)
        XCTAssertFalse(p.gate.allowsQR, "兩個引擎都沒登入還放人掃 QR = 手機那頭是空殼")
        // 兩列都要是紅燈 + 都要給得出可按的動作(紅燈不准只有一句話)。
        for step in [SetupWizardStep.claude, .codex] {
            let row = p.row(step)
            XCTAssertEqual(row?.status, .blocked, "\(step) 應該是紅燈")
            XCTAssertEqual(row?.action, .loginAgent(step == .claude ? .claude : .codex))
        }
        XCTAssertEqual(p.row(.qr)?.status, .blocked)
        // 擋住時不准出現「拿手機掃」的鈕 —— 但一定要有一條出路可按。
        // 2026-12-27 之前這裡是 XCTAssertNil:紅燈那一列完全沒有東西可按,
        // 不需要 AI 引擎的使用者(只想用檔案/終端機)在這裡是死路。
        XCTAssertNotEqual(p.row(.qr)?.action, .openQR)
        XCTAssertEqual(p.row(.qr)?.action, .continueWithoutAgent)
    }

    // MARK: - Gemini 也算一個引擎(2026-12-27)

    /// bridge 從 2026-11-03 就回報 gemini,桌面端一直沒讀 —— 只登入 Gemini 的人
    /// 會被判成「一個引擎都沒有」而被擋在門外。
    func testGeminiAloneAllowsQR() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: false),
                                               codex: agent(installed: false),
                                               gemini: agent(installed: true, loggedIn: true)))
        XCTAssertEqual(p.gate, .ready)
        XCTAssertTrue(p.gate.allowsQR, "Gemini 登入好了就是有引擎可用")
        XCTAssertEqual(p.row(.qr)?.action, .openQR)
        // ④⑤ 會是黃燈,所以 ⑥ 要講出「是誰讓它綠的」,不然使用者以為自己漏做了什麼。
        XCTAssertTrue(p.row(.qr)?.detail.contains("Gemini") == true,
                      "放行的理由要寫出來:\(p.row(.qr)?.detail ?? "")")
    }

    func testUsableAgentNameNamesWhicheverIsUsable() {
        let onlyGemini = AgentAuthSnapshot(claude: agent(installed: false),
                                           codex: agent(installed: false),
                                           gemini: agent(installed: true, loggedIn: true))
        XCTAssertEqual(onlyGemini.usableAgentName, "Gemini")
        let onlyCodex = AgentAuthSnapshot(claude: agent(installed: false),
                                          codex: agent(installed: true, loggedIn: true))
        XCTAssertEqual(onlyCodex.usableAgentName, "Codex")
        let none = AgentAuthSnapshot(claude: agent(installed: false), codex: agent(installed: false))
        XCTAssertNil(none.usableAgentName)
    }

    func testParseAgentAuthReadsGemini() throws {
        let json = """
        {"claude":{"installed":false,"logged_in":null,"account":null},
         "codex":{"installed":false,"logged_in":null,"account":null},
         "gemini":{"installed":true,"logged_in":true,"account":"owner@example.com"}}
        """
        let snap = try XCTUnwrap(AgentAuthSnapshot.parse(Data(json.utf8)))
        XCTAssertTrue(snap.gemini.isUsable)
        XCTAssertTrue(snap.hasUsableAgent)
    }

    /// 舊 bridge 沒有 gemini 這個鍵 —— 不能因此整個解析失敗,也不能被當成「可用」。
    func testParseAgentAuthWithoutGeminiKeyStillWorks() throws {
        let json = """
        {"claude":{"installed":true,"logged_in":true,"account":null},
         "codex":{"installed":false,"logged_in":null,"account":null}}
        """
        let snap = try XCTUnwrap(AgentAuthSnapshot.parse(Data(json.utf8)))
        XCTAssertFalse(snap.gemini.installed)
        XCTAssertFalse(snap.gemini.isUsable)
        XCTAssertTrue(snap.hasUsableAgent, "claude 登入好了就該放行")
        XCTAssertFalse(snap.isStillChecking, "缺鍵不等於還在查")
    }

    // MARK: - 逃生口:「我只要檔案和終端機」(2026-12-27)

    /// Pocket 的第二條腿(Tailscale + 手機看家中電腦的檔案、內建 SSH 終端機)
    /// 一個 AI 引擎都不用。要這種使用者先去裝 Claude Code 才能配對,是把人擋在門外。
    func testOptInLetsSomeoneWithNoAgentPairAnyway() {
        let agents = AgentAuthSnapshot(claude: agent(installed: false),
                                       codex: agent(installed: false))
        XCTAssertEqual(plan(bridgeState: .ready(.pocketLaunchAgent), agents: agents).gate,
                       .noUsableAgent, "沒按逃生口之前照舊擋")

        let p = planOptedOut(bridgeState: .ready(.pocketLaunchAgent), agents: agents)
        XCTAssertEqual(p.gate, .readyWithoutAgent)
        XCTAssertTrue(p.gate.allowsQR)
        XCTAssertEqual(p.row(.qr)?.status, .ok)
        XCTAssertEqual(p.row(.qr)?.action, .openQR)
        // 誠實:要講明手機上的 AI 分頁會是空的,不能假裝一切正常。
        XCTAssertTrue(p.row(.qr)?.detail.contains("空的") == true,
                      "要先講清楚代價:\(p.row(.qr)?.detail ?? "")")
    }

    /// 逃生口只繞過「引擎」,不繞過 bridge —— 沒有 bridge 手機連不上任何東西。
    func testOptInDoesNotBypassTheBridge() {
        let p = planOptedOut(bridgeState: .installedNotRunning,
                             probe: BridgeEnvironmentProbe(pythonPath: "/p"),
                             agents: AgentAuthSnapshot(claude: agent(installed: false),
                                                       codex: agent(installed: false)))
        XCTAssertEqual(p.gate, .waitingBridge)
        XCTAssertFalse(p.gate.allowsQR, "bridge 是硬需求,「我只要檔案」也跳不過去")
    }

    /// 也不繞過「還在查」—— 還沒問到答案就放行,等於放棄判斷。
    func testOptInDoesNotBypassStillChecking() {
        let p = planOptedOut(bridgeState: .ready(.pocketLaunchAgent),
                             agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: nil),
                                                       codex: agent(installed: false)))
        XCTAssertEqual(p.gate, .checkingAgents)
        XCTAssertFalse(p.gate.allowsQR)
    }

    /// 真的有引擎時,逃生口不該改變任何事(判決仍是 .ready,不是 .readyWithoutAgent)。
    func testOptInIsIrrelevantOnceAnAgentIsUsable() {
        let p = planOptedOut(bridgeState: .ready(.pocketLaunchAgent),
                             agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                                       codex: agent(installed: false)))
        XCTAssertEqual(p.gate, .ready)
    }

    /// 紅燈那一列的文案要**同時**給兩條路:去登入引擎、或走逃生口。
    func testBlockedQRMessageOffersBothWaysOut() {
        let msg = QRGate.noUsableAgent.message
        XCTAssertTrue(msg.contains("Claude Code"), "要講得出怎麼補齊引擎")
        XCTAssertTrue(msg.contains("我只要檔案和終端機"), "要講得出逃生口在哪:\(msg)")
    }

    func testBothAgentsMissingBlocksQRAndOffersInstall() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: false, loggedIn: nil),
                                               codex: agent(installed: false, loggedIn: nil)))
        XCTAssertEqual(p.gate, .noUsableAgent, "沒裝就不是「檢查中」—— 不會有人幫你裝完")
        XCTAssertFalse(p.gate.allowsQR)
        XCTAssertEqual(p.row(.claude)?.action, .installAgent(.claude))
        XCTAssertEqual(p.row(.codex)?.action, .installAgent(.codex))
    }

    func testOnlyClaudeLoggedInAllowsQR() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(
                        claude: agent(installed: true, loggedIn: true, account: "owner@example.com · max"),
                        codex: agent(installed: false, loggedIn: nil)))
        XCTAssertEqual(p.gate, .ready)
        XCTAssertTrue(p.gate.allowsQR, "一個引擎登入好就夠用了")
        XCTAssertEqual(p.row(.claude)?.status, .ok)
        XCTAssertTrue(p.row(.claude)?.detail.contains("owner@example.com") == true)
        // Codex 沒裝只是「少一個選擇」→ 黃燈,不是紅燈。
        XCTAssertEqual(p.row(.codex)?.status, .warning)
        XCTAssertEqual(p.row(.qr)?.status, .ok)
        XCTAssertEqual(p.row(.qr)?.action, .openQR)
    }

    func testEnglishCLIAccountStringsAreNotShownRaw() {
        // codex 回的是 "Logged in using ChatGPT" —— 使用者不該看到這串英文。
        XCTAssertEqual(SetupWizardPlanner.prettyAccount("Logged in using ChatGPT"), "ChatGPT 帳號")
        XCTAssertEqual(SetupWizardPlanner.prettyAccount("Logged in using an API key"), "API 金鑰")
        XCTAssertEqual(SetupWizardPlanner.prettyAccount("owner@example.com · max"), "owner@example.com · max")
        XCTAssertNil(SetupWizardPlanner.prettyAccount("some unexpected cli chatter"))
        XCTAssertNil(SetupWizardPlanner.prettyAccount("   "))

        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                               codex: agent(installed: true, loggedIn: true,
                                                            account: "Logged in using ChatGPT")))
        XCTAssertFalse(p.row(.codex)?.detail.contains("Logged in") == true)
        XCTAssertTrue(p.row(.codex)?.detail.contains("ChatGPT 帳號") == true)
    }

    func testOnlyCodexLoggedInAlsoAllowsQR() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: false),
                                               codex: agent(installed: true, loggedIn: true)))
        XCTAssertTrue(p.gate.allowsQR)
        XCTAssertEqual(p.row(.claude)?.status, .warning)
        XCTAssertEqual(p.row(.codex)?.status, .ok)
    }

    func testAgentStillCheckingIsPendingNotBlocked() {
        // bridge 冷啟時 logged_in = null(還在探)。這時候畫紅燈會嚇到使用者。
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: nil),
                                               codex: agent(installed: false, loggedIn: nil)))
        XCTAssertEqual(p.gate, .checkingAgents)
        XCTAssertFalse(p.gate.allowsQR, "還不確定有沒有引擎可用 → 先別放 QR")
        XCTAssertEqual(p.row(.claude)?.status, .pending)
        XCTAssertEqual(p.row(.qr)?.status, .pending)
    }

    // MARK: - bridge 沒跑 → 擋在前面,不問引擎

    func testBridgeNotRunningBlocksBeforeAskingAgents() {
        for state in [BridgeEnvironmentState.needsInstall(.bundled("/x")),
                      .installedNotRunning,
                      .readyButNoToken,
                      .missingPython,
                      .missingBridgeSource,
                      .portBusy(PortOccupant(pid: 42, command: "node"))] {
            // 故意餵一組「兩個引擎都登入好」的資料 —— 就算有,也不該被採信/顯示。
            let p = plan(bridgeState: state,
                         agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                                   codex: agent(installed: true, loggedIn: true)))
            XCTAssertEqual(p.gate, .waitingBridge, "\(state):bridge 沒就緒就該擋在 ②")
            XCTAssertFalse(p.gate.allowsQR)
            XCTAssertEqual(p.row(.claude)?.status, .pending, "\(state):bridge 沒活時問不準,要畫「等前面」")
            XCTAssertEqual(p.row(.codex)?.status, .pending)
            XCTAssertNil(p.row(.claude)?.action, "\(state):還沒問到就不該叫使用者去登入")
            XCTAssertEqual(p.row(.qr)?.status, .pending)
        }
    }

    func testFirstProbeNotBackYetIsAllPendingNotRed() {
        let p = plan(bridgeState: nil, probe: BridgeEnvironmentProbe(),
                     agents: nil, reach: .checking)
        XCTAssertEqual(p.gate, .waitingBridge)
        XCTAssertEqual(p.row(.bridge)?.status, .pending)
        XCTAssertEqual(p.row(.reach)?.status, .pending)
    }

    func testBridgeReadyButAgentsNotFetchedYetIsChecking() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil)
        XCTAssertEqual(p.gate, .checkingAgents)
        XCTAssertFalse(p.gate.allowsQR)
    }

    // MARK: - ① Python 的三種講法

    /// 使用者自己裝的 Homebrew/python.org → 照舊講「有了」。
    func testPythonRowSaysFoundForUserInstalledInterpreter() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                               codex: agent(installed: false)))
        XCTAssertEqual(p.rows[0].status, .ok)
        XCTAssertEqual(p.rows[0].detail, "有了,版本夠新。")
    }

    /// 內附的那份 → 要講明是 Pocket 帶的。不然使用者日後「清掉沒在用的 Python」
    /// 可能連 Pocket 靠的那份一起清掉,而且清完才會發現。
    func testPythonRowCreditsPocketWhenRuntimeIsBundled() {
        for path in ["/Applications/Pocket.app/Contents/Resources/python/arm64/bin/python3",
                     "\(home)/Library/Application Support/PocketConnect/bridge/runtime/bin/python3"] {
            let probe = BridgeEnvironmentProbe(pythonPath: path,
                                               bridgeSource: .installed("\(home)/bridge"),
                                               launchAgentInstalled: true,
                                               tokenSource: .pocketLaunchAgent,
                                               health: .ok)
            let p = plan(bridgeState: .ready(.pocketLaunchAgent), probe: probe,
                         agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                                   codex: agent(installed: false)))
            XCTAssertEqual(p.rows[0].status, .ok, path)
            XCTAssertEqual(p.rows[0].detail, "Pocket 自己帶了,你不用另外安裝。", path)
        }
    }

    /// 名字裡剛好有 python 的別人家路徑不能被誤認成 Pocket 帶的。
    func testPocketOwnedPythonDoesNotMatchUnrelatedPaths() {
        XCTAssertFalse(SetupWizardPlanner.isPocketOwnedPython("/opt/homebrew/bin/python3", layout: layout))
        XCTAssertFalse(SetupWizardPlanner.isPocketOwnedPython(
            "/Applications/Other.app/Contents/Resources/bin/python3", layout: layout))
        // 前綴相同但不是子路徑(…/runtimeX/)不算。
        XCTAssertFalse(SetupWizardPlanner.isPocketOwnedPython(
            layout.pythonRuntimeRoot + "X/bin/python3", layout: layout))
    }

    // MARK: - 六列齊全 + 每個紅燈都有動作

    func testAlwaysSixRowsInFixedOrder() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                               codex: agent(installed: true, loggedIn: true)))
        XCTAssertEqual(p.rows.map(\.step), [.python, .bridge, .reach, .claude, .codex, .qr])
        XCTAssertEqual(p.rows.map(\.number), ["①", "②", "③", "④", "⑤", "⑥"])
    }

    func testEveryBlockedRowHasSomethingToPress() {
        // 掃一遍各種壞法,任何一列紅燈都必須有動作或說明連結可按。
        struct Case {
            var state: BridgeEnvironmentState?
            var probe: BridgeEnvironmentProbe?
            var agents: AgentAuthSnapshot?
        }
        let cases: [Case] = [
            Case(state: .needsInstall(.bundled("/x")), probe: BridgeEnvironmentProbe(pythonPath: "/p")),
            Case(state: .missingPython, probe: BridgeEnvironmentProbe()),
            Case(state: .portBusy(PortOccupant(pid: 1, command: "node")),
                 probe: BridgeEnvironmentProbe(pythonPath: "/p")),
            Case(state: .installedNotRunning, probe: BridgeEnvironmentProbe(pythonPath: "/p")),
            Case(state: .readyButNoToken, probe: BridgeEnvironmentProbe(pythonPath: "/p", health: .ok)),
            Case(state: .missingBridgeSource, probe: BridgeEnvironmentProbe(pythonPath: "/p")),
            Case(state: .ready(.pocketLaunchAgent),
                 agents: AgentAuthSnapshot(claude: .init(installed: false), codex: .init(installed: false))),
            Case(state: .ready(.pocketLaunchAgent),
                 agents: AgentAuthSnapshot(claude: .init(installed: true, loggedIn: false),
                                           codex: .init(installed: true, loggedIn: false))),
        ]

        for (state, probe, agents) in cases.map({ ($0.state, $0.probe ?? healthyProbe, $0.agents) }) {
            let p = plan(bridgeState: state, probe: probe, agents: agents)
            for row in p.rows where row.status == .blocked {
                // ⑥ 是結果不是原因 —— 它的「怎麼辦」寫在 detail,解法鈕在上面那幾列。
                if row.step == .qr {
                    XCTAssertFalse(row.detail.isEmpty)
                    continue
                }
                XCTAssertTrue(row.action != nil || row.helpURL != nil,
                              "\(String(describing: state)) 的 \(row.step) 是紅燈卻沒有任何可按的東西")
            }
        }
    }

    func testNoUserFacingTextLeaksTechnicalNoise() {
        // 文案紅線:不給使用者看 traceback / exit code / 英文技術訊息。
        let noise = ["Traceback", "exit code", "errno", "stderr", "launchctl", "lsof",
                     "127.0.0.1", "LaunchAgent", "plist", "BRIDGE_TOKEN", "HTTP"]
        let states: [BridgeEnvironmentState] = [
            .ready(.pocketLaunchAgent), .readyButNoToken, .installedNotRunning,
            .needsInstall(.bundled("/x")), .portBusy(PortOccupant(pid: 1, command: "node")),
            .missingPython, .missingBridgeSource,
        ]
        for state in states {
            let p = plan(bridgeState: state, probe: BridgeEnvironmentProbe(health: .ok), agents: nil)
            for row in p.rows {
                for word in noise {
                    XCTAssertFalse(row.detail.localizedCaseInsensitiveContains(word),
                                   "\(row.step) 的文案出現技術雜訊「\(word)」:\(row.detail)")
                }
            }
        }
    }

    // MARK: - ③ 對外通道

    func testTailnetAddressIsReportedAsRemoteCapable() {
        let reach = ReachabilityReport.make(localIPv4: ["192.168.1.20", "100.101.102.103"],
                                            bridgePort: 8081, tunnelURL: nil)
        // 優先序:tailnet 在 LAN 前面。
        XCTAssertEqual(reach.channels.first, .tailnet("http://100.101.102.103:8081"))
        let row = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil, reach: reach).row(.reach)
        XCTAssertEqual(row?.status, .ok)
        XCTAssertTrue(row?.detail.contains("100.101.102.103:8081") == true, "要給人看得到的實際位址")
    }

    func testTunnelCountsAsRemoteCapable() {
        let reach = ReachabilityReport.make(localIPv4: ["192.168.1.20"], bridgePort: 8081,
                                            tunnelURL: "https://abc.trycloudflare.com")
        XCTAssertEqual(reach.remoteChannel, .tunnel("https://abc.trycloudflare.com"))
        let row = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil, reach: reach).row(.reach)
        XCTAssertEqual(row?.status, .ok)
        XCTAssertTrue(row?.detail.contains("abc.trycloudflare.com") == true)
    }

    /// 免費臨時通道「能用」,但**位址會變** —— 精靈必須在配對當下就講。
    ///
    /// 不講的代價是把問題延後到最糟的時刻:使用者人在外面、手機在手上、
    /// 連不上、而且不知道為什麼。這是免費層唯一真的會卡住人的情境。
    func testEphemeralTunnelWarnsThatTheAddressChanges() {
        let reach = ReachabilityReport.make(localIPv4: ["192.168.1.20"], bridgePort: 8081,
                                            tunnelURL: "https://abc.trycloudflare.com")
        let row = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil, reach: reach).row(.reach)
        XCTAssertTrue(row?.detail.contains("會換") == true, "必須講明網址會變")
        XCTAssertTrue(row?.detail.contains("Tailscale") == true, "必須給出一勞永逸的那條路")
        XCTAssertEqual(row?.helpURL, "https://tailscale.com/download/mac")
    }

    /// 反過來:固定位址(使用者自填)**不該**出現那段警告 —— 它不會變。
    func testFixedAddressDoesNotWarn() {
        let reach = ReachabilityReport.make(localIPv4: ["192.168.1.20"], bridgePort: 8081,
                                            tunnelURL: "https://pocket.example.com")
        let row = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil, reach: reach).row(.reach)
        XCTAssertFalse(row?.detail.contains("會換") == true, "固定位址不會變,不該嚇人")
        XCTAssertTrue(row?.detail.contains("不會變") == true)
    }

    func testLanOnlyIsHonestWarningAndNeverBlocksQR() {
        let p = plan(bridgeState: .ready(.pocketLaunchAgent),
                     agents: AgentAuthSnapshot(claude: agent(installed: true, loggedIn: true),
                                               codex: agent(installed: false)),
                     reach: lanOnly)
        XCTAssertEqual(p.row(.reach)?.status, .warning)
        XCTAssertTrue(p.row(.reach)?.detail.contains("只能在同一個網路") == true)
        XCTAssertTrue(p.gate.allowsQR, "只有區網照樣能配對,不該擋 QR")
    }

    func testNoAddressAtAllOffersRecheck() {
        let reach = ReachabilityReport.make(localIPv4: [], bridgePort: 8081, tunnelURL: nil)
        let row = plan(bridgeState: .ready(.pocketLaunchAgent), agents: nil, reach: reach).row(.reach)
        XCTAssertEqual(row?.status, .warning)
        XCTAssertEqual(row?.action, .recheck)
    }

    func testPublicIPsAreNotAdvertisedAsLan() {
        let reach = ReachabilityReport.make(localIPv4: ["8.8.8.8"], bridgePort: 8081, tunnelURL: nil)
        XCTAssertTrue(reach.channels.isEmpty, "公網 IP 不是私網候選,不能當成同網路直連")
    }

    // MARK: - ④⑤ JSON 解析(bridge /app/v1/agents/auth)

    func testParseAgentAuthHappyPath() throws {
        let json = """
        {"claude":{"installed":true,"logged_in":true,"account":"owner@example.com · max"},
         "codex":{"installed":true,"logged_in":false,"account":null}}
        """
        let snap = try XCTUnwrap(AgentAuthSnapshot.parse(Data(json.utf8)))
        XCTAssertTrue(snap.claude.isUsable)
        XCTAssertEqual(snap.claude.account, "owner@example.com · max")
        XCTAssertFalse(snap.codex.isUsable)
        XCTAssertNil(snap.codex.account)
        XCTAssertTrue(snap.hasUsableAgent)
    }

    func testParseAgentAuthCheckingShape() throws {
        // bridge 冷啟:logged_in 是 null + checking:true。
        let json = """
        {"claude":{"installed":true,"logged_in":null,"account":null},
         "codex":{"installed":true,"logged_in":null,"account":null},"checking":true}
        """
        let snap = try XCTUnwrap(AgentAuthSnapshot.parse(Data(json.utf8)))
        XCTAssertNil(snap.claude.loggedIn)
        XCTAssertTrue(snap.isStillChecking)
        XCTAssertFalse(snap.hasUsableAgent)
    }

    func testParseAgentAuthRejectsGarbage() {
        XCTAssertNil(AgentAuthSnapshot.parse(Data("not json".utf8)))
        XCTAssertNil(AgentAuthSnapshot.parse(Data("{}".utf8)), "空物件不能當成「兩個都沒裝」")
        XCTAssertNil(AgentAuthSnapshot.parse(Data("[]".utf8)))
    }

    func testParseAgentAuthMissingFieldsDefaultToNotInstalled() throws {
        let snap = try XCTUnwrap(AgentAuthSnapshot.parse(Data("{\"claude\":{}}".utf8)))
        XCTAssertFalse(snap.claude.installed)
        XCTAssertFalse(snap.codex.installed)
        XCTAssertFalse(snap.hasUsableAgent)
        XCTAssertFalse(snap.isStillChecking, "沒裝就不是檢查中")
    }
}
