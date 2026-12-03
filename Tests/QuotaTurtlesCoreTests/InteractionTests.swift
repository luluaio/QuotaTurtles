import XCTest
@testable import QuotaTurtlesCore

final class ReminderTests: XCTestCase {
    func testRecoveryCountdown() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(ChineseFormat.recoveryCountdown(until: now.addingTimeInterval(3 * 3600 + 12 * 60), now: now), "⏳ 3小时12分后重生")
        XCTAssertEqual(ChineseFormat.recoveryCountdown(until: now.addingTimeInterval(-5), now: now), "⏳ 即将重生")
        XCTAssertEqual(ChineseFormat.countdown(until: now.addingTimeInterval(3 * 3600 + 10 * 60), now: now), "3 小时 10 分后重生")
    }

    func testUseItOrLoseItTiers() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let weekly = spec(name: "每周", remaining: 62, resets: now.addingTimeInterval(18 * 3600), seconds: 604_800)
        let soon = ReminderEngine.consider(spec: weekly, now: now, policy: .default, log: ReminderLog(), notify: true)
        XCTAssertEqual(soon?.tier, .soon)
        XCTAssertEqual(soon?.message, "快用掉！还剩 62%，18小时后重生")

        let urgentSpec = spec(name: "每月", remaining: 30, resets: now.addingTimeInterval(5 * 3600), seconds: 2_592_000)
        let urgent = ReminderEngine.consider(spec: urgentSpec, now: now, policy: .default, log: ReminderLog(), notify: true)
        XCTAssertEqual(urgent?.tier, .urgent)
        XCTAssertTrue(urgent?.message.contains("马上用掉") == true)

        let session = spec(name: "5小时", remaining: 90, resets: now.addingTimeInterval(2 * 3600), seconds: 18_000)
        XCTAssertNil(ReminderEngine.consider(spec: session, now: now, policy: .default, log: ReminderLog(), notify: true))

        let usedUp = spec(name: "每周", remaining: 10, resets: now.addingTimeInterval(2 * 3600), seconds: 604_800)
        XCTAssertNil(ReminderEngine.consider(spec: usedUp, now: now, policy: .default, log: ReminderLog(), notify: true))
    }

    func testReminderFiresOncePerCycleAndSnoozes() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let weekly = spec(name: "每周", remaining: 62, resets: now.addingTimeInterval(18 * 3600), seconds: 604_800)
        let first = ReminderEngine.consider(spec: weekly, now: now, policy: .default, log: ReminderLog(), notify: true)
        var log = ReminderLog()
        log.markFired(first!.cycleKey)
        XCTAssertNil(ReminderEngine.consider(spec: weekly, now: now, policy: .default, log: log, notify: true))
        log.snooze(specID: weekly.id, until: now.addingTimeInterval(3600))
        let other = spec(name: "每周", remaining: 80, resets: now.addingTimeInterval(3 * 3600), seconds: 604_800)
        var snoozed = ReminderLog()
        snoozed.snooze(specID: other.id, until: now.addingTimeInterval(3600))
        XCTAssertNil(ReminderEngine.consider(spec: other, now: now, policy: .default, log: snoozed, notify: false))
    }

    private func spec(name: String, remaining: Double, resets: Date, seconds: Int) -> TurtleSpec {
        TurtleSpec(
            id: "acct|\(name)",
            accountID: "acct",
            providerID: "codex",
            title: "Codex · alice",
            windowName: name,
            remainingPercent: remaining,
            resetsAt: resets,
            stale: false,
            tucked: false,
            shell: ShellPalette.codex,
            meter: .percent,
            credits: nil,
            limitWindowSeconds: seconds,
            accountLabel: "alice"
        )
    }
}

final class DelegationTests: XCTestCase {
    func testEventAcceptsAnyProviderAndCreatesGuestTurtles() throws {
        let raw = """
        {"type":"delegate","from":{"provider":"Claude Code","account":"work"},"to":{"provider":"openclaw","account":"main"},"text":"去把测试补上","ts":"2026-12-01T07:00:00Z"}
        """.data(using: .utf8)!
        let event = try XCTUnwrap(TurtleEventParser.parse(raw))
        XCTAssertEqual(event.from?.provider, "claude")
        XCTAssertEqual(event.to?.provider, "openclaw")
        XCTAssertEqual(event.text, "去把测试补上")
        let specs = TurtleRoster.including(actors: [event.from!, event.to!], base: [])
        XCTAssertEqual(specs.count, 2)
        XCTAssertEqual(specs[0].providerID, "claude")
        XCTAssertEqual(specs[1].shell.red, ShellPalette.generic.red)
        XCTAssertTrue(specs[1].title.contains("openclaw"))
    }

    func testManyToOneQueueAndChain() {
        let now = Date(timeIntervalSince1970: 10_000)
        let specs = [
            guest("antigravity", "a"),
            guest("codex", "c"),
            guest("grok-bot", "g"),
            guest("gemini", "m"),
        ]
        var board = DelegationBoard()
        board.receive(event("delegate", from: ("antigravity", "a"), to: ("codex", "c"), text: "先改 Codex", now: now), specs: specs, now: now)
        board.receive(event("delegate", from: ("grok-bot", "g"), to: ("codex", "c"), text: "我也要改", now: now), specs: specs, now: now)
        board.receive(event("delegate", from: ("codex", "c"), to: ("gemini", "m"), text: "接着问 Gemini", now: now.addingTimeInterval(1)), specs: specs, now: now)
        XCTAssertEqual(board.jobs.count, 3)
        XCTAssertEqual(Set(board.jobs.filter { $0.workerSpecID.contains("codex") }.map(\.bossSpecID)), Set([
            specs[0].id, specs[2].id,
        ]))
        XCTAssertTrue(board.jobs.contains { $0.bossSpecID == specs[1].id && $0.workerSpecID == specs[3].id })

        board.advance(to: now.addingTimeInterval(5))
        let codexJobs = board.jobs.filter { $0.workerSpecID == specs[1].id }
        XCTAssertEqual(codexJobs.filter { $0.phase == .speaking }.count, 1)
        XCTAssertEqual(codexJobs.filter { $0.phase == .waiting }.count, 1)
        let chain = board.jobs.first { $0.workerSpecID == specs[3].id }
        XCTAssertEqual(chain?.phase, .speaking)

        board.receive(event("done", from: nil, to: ("codex", "c"), text: "", now: now.addingTimeInterval(8)), specs: specs, now: now.addingTimeInterval(8))
        XCTAssertTrue(board.jobs.contains { $0.workerSpecID == specs[1].id && $0.phase == .succeeded })
        board.advance(to: now.addingTimeInterval(12))
        XCTAssertTrue(board.jobs.contains { $0.workerSpecID == specs[1].id && $0.phase == .speaking })
    }

    func testProcessTreeWalksPastShellsAndSupportsManyChildren() {
        let text = """
        10 1 ?? /usr/local/bin/claude
        15 10 ?? /bin/zsh
        20 15 ttys001 /opt/homebrew/bin/codex
        30 20 ?? /opt/homebrew/bin/agy --sandbox
        31 20 ?? /usr/bin/codexbar
        40 10 ?? /Applications/Antigravity.app/language_server --app_data_dir antigravity
        50 40 ?? /usr/local/bin/gemini
        60 1 ttys002 /Applications/Terminal.app
        61 60 ttys002 /usr/local/bin/codex
        70 1 ?? /Applications/Gemini.app/Contents/MacOS/Gemini
        71 70 ?? /Applications/Gemini.app/Contents/Helpers/agy --hub
        """
        let processes = ProcessTree.parse(text)
        let edges = ProcessTree.delegations(processes)
        XCTAssertTrue(edges.contains { $0.fromProvider == "claude" && $0.toProvider == "codex" && $0.workerPID == 20 })
        XCTAssertTrue(edges.contains { $0.fromProvider == "codex" && $0.toProvider == "antigravity" && $0.workerPID == 30 })
        XCTAssertTrue(edges.contains { $0.fromProvider == "antigravity" && $0.toProvider == "gemini" && $0.workerPID == 50 })
        XCTAssertFalse(edges.contains { $0.workerPID == 31 })
        XCTAssertFalse(edges.contains { $0.workerPID == 61 })
        XCTAssertFalse(edges.contains { $0.workerPID == 71 })

        var tracker = EdgeTracker()
        let first = tracker.update(edges)
        XCTAssertEqual(first.started.count, edges.count)
        XCTAssertTrue(first.ended.isEmpty)
        let again = tracker.update(edges)
        XCTAssertTrue(again.started.isEmpty)
        let dropped = tracker.update(edges.filter { $0.workerPID != 30 })
        XCTAssertEqual(dropped.ended.map(\.workerPID), [30])
        XCTAssertEqual(dropped.ended.first?.toProvider, "antigravity")
    }

    func testCodexRolloutAndAntigravityPaths() {
        let jsonl = """
        {"type":"session_meta","payload":{"id":"sess-9","source":"exec"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"把登录修好"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"ignored after first"}]}}
        {"type":"event_msg","payload":{"type":"task_complete"}}
        """
        let turn = CodexRollout.parse(jsonl: jsonl)
        XCTAssertEqual(turn?.sessionID, "sess-9")
        XCTAssertEqual(turn?.prompt, "把登录修好")
        XCTAssertEqual(turn?.phase, .done)
        XCTAssertEqual(turn?.automated, true)
        XCTAssertTrue(AntigravityActivity.isInterestingPath("/Users/a/.gemini/antigravity/conversations/1.db"))
        XCTAssertTrue(AntigravityActivity.isInterestingPath("/Users/a/.gemini/antigravity/brain/note.json"))
        XCTAssertFalse(AntigravityActivity.isInterestingPath("/Users/a/.gemini/oauth_creds.json"))
        XCTAssertTrue(AntigravityActivity.isRunning("99 1 ?? /opt/homebrew/bin/agy\n"))

        let longTail = """
        {"type":"response_item","payload":{"type":"reasoning","summary":[]}}
        {"type":"response_item","payload":{"type":"function_call","name":"exec","arguments":"{}"}}
        """
        let longTurn = CodexRollout.parse(jsonl: longTail, fallbackSessionID: "sess-long")
        XCTAssertEqual(longTurn?.sessionID, "sess-long")
        XCTAssertEqual(longTurn?.phase, .working)
    }

    func testProcessLoadAnalyzerAndLongTaskTracker() {
        let ps = """
        10 1 1.0 /Applications/Antigravity.app/Contents/MacOS/Antigravity
        11 10 88.0 /usr/bin/swift-frontend -c Foo.swift
        20 1 25.0 /Applications/QuotaTurtles.app/Contents/MacOS/QuotaTurtles
        """
        let loads = ProcessLoadAnalyzer.analyze(ProcessLoadAnalyzer.parse(ps))
        XCTAssertGreaterThanOrEqual(loads["antigravity"]?.cpuPercent ?? 0, 87.0)
        XCTAssertEqual(WorkLevel.from(intensity: loads["antigravity"]?.intensity ?? 0), .overdrive)
        XCTAssertNil(loads["custom"])

        var tracker = ActivityTracker()
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        for tick in 0..<120 {
            let t = t0.addingTimeInterval(Double(tick) * 4)
            let res = tracker.update(signals: [
                "antigravity": ActivitySignal(cpuPercent: 50, cpuIntensity: 0.6, fileFreshnessSeconds: 5)
            ], now: t)
            XCTAssertTrue(res["antigravity"]?.isWorking == true)
        }
        let stopped = tracker.update(signals: [:], now: t0.addingTimeInterval(120 * 4 + 20))
        XCTAssertNil(stopped["antigravity"])

        let dupLoads = ProcessLoadAnalyzer.analyze([
            ProcCPUSample(pid: 500, ppid: 1, cpu: 12.0, command: "/opt/homebrew/bin/codex"),
            ProcCPUSample(pid: 500, ppid: 1, cpu: 64.0, command: "/opt/homebrew/bin/codex"),
        ])
        XCTAssertEqual(dupLoads["codex"]?.cpuPercent ?? 0, 64.0, accuracy: 0.01)

        var perAcct = ActivityTracker()
        let acctRes = perAcct.update(signals: [
            "antigravity:alice@example.com": ActivitySignal(cpuPercent: 52, cpuIntensity: 0.7, fileFreshnessSeconds: 2)
        ], now: t0)
        XCTAssertTrue(acctRes["antigravity:alice@example.com"]?.isWorking == true)
        XCTAssertNil(acctRes["antigravity:bob@example.com"])
    }

    func testIdleCheerAndGreet() {
        let now = Date(timeIntervalSince1970: 5_000)
        let cheer = IdleSocial.consider(
            turtles: [
                (id: "a", x: 0, y: 0, tucked: true),
                (id: "b", x: 40, y: 0, tucked: false),
            ],
            now: now,
            last: nil,
            enabled: true
        )
        XCTAssertEqual(cheer?.kind, .cheer)
        XCTAssertEqual(cheer?.rightID, "a")
        let greet = IdleSocial.consider(
            turtles: [
                (id: "a", x: 0, y: 0, tucked: false),
                (id: "b", x: 30, y: 0, tucked: false),
            ],
            now: now,
            last: nil,
            enabled: true
        )
        XCTAssertEqual(greet?.kind, .greet)
        XCTAssertNil(IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: false), (id: "b", x: 30, y: 0, tucked: false)], now: now, last: now, enabled: true))
        XCTAssertNil(IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: false), (id: "b", x: 30, y: 0, tucked: false)], now: now, last: nil, enabled: false))
    }

    func testGeminiAppAccessibilityParser() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let zhNodes = [
            AXTextNode(role: "AXStaticText", text: "用量限额"),
            AXTextNode(role: "AXStaticText", text: "当前用量"),
            AXTextNode(role: "AXStaticText", text: "已用 28%"),
            AXTextNode(role: "AXStaticText", text: "2小时15分后重置"),
            AXTextNode(role: "AXStaticText", text: "每周限额"),
            AXTextNode(role: "AXStaticText", text: "已用 45%"),
            AXTextNode(role: "AXStaticText", text: "AI 点数"),
            AXTextNode(role: "AXStaticText", text: "1,200 / 2,500")
        ]
        let zh = GeminiAppAccessibilityParser.parse(nodes: zhNodes, now: now)
        XCTAssertEqual(zh?.windows.count, 2)
        XCTAssertEqual(zh?.windows.first?.remainingPercent, 72)
        XCTAssertEqual(zh?.windows.last?.remainingPercent, 55)
        XCTAssertNotNil(zh?.windows.first?.resetsAt)
        XCTAssertTrue(zh?.details.contains(where: { $0.label.contains("AI 点数") || $0.value.contains("1,200 / 2,500") }) == true)

        let enNodes = [
            AXTextNode(role: "AXStaticText", text: "Usage limits"),
            AXTextNode(role: "AXStaticText", text: "Current usage"),
            AXTextNode(role: "AXProgressIndicator", text: "", progressFraction: 0.35),
            AXTextNode(role: "AXStaticText", text: "Weekly limit"),
            AXTextNode(role: "AXStaticText", text: "10% used")
        ]
        let en = GeminiAppAccessibilityParser.parse(nodes: enNodes, now: now)
        XCTAssertEqual(en?.windows.count, 2)
        XCTAssertEqual(en?.windows.first?.remainingPercent, 65)
        XCTAssertEqual(en?.windows.last?.remainingPercent, 90)

        XCTAssertNil(GeminiAppAccessibilityParser.parse(nodes: [AXTextNode(role: "AXStaticText", text: "今天涨了 20%")], now: now))

        let realZh = GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXStaticText", text: "用量限额"),
            AXTextNode(role: "AXStaticText", text: "当前用量"),
            AXTextNode(role: "AXStaticText", text: "已使用 28%"),
            AXTextNode(role: "AXStaticText", text: "重置时间：12月8日14:30"),
            AXTextNode(role: "AXStaticText", text: "每周"),
            AXTextNode(role: "AXStaticText", text: "已使用 45%"),
            AXTextNode(role: "AXStaticText", text: "重置时间：周三14:30"),
            AXTextNode(role: "AXStaticText", text: "AI 点数"),
            AXTextNode(role: "AXStaticText", text: "剩余点数：1200"),
        ], now: now)
        XCTAssertEqual(realZh?.windows.count, 2)
        XCTAssertEqual(realZh?.windows.first?.remainingPercent, 72)
        XCTAssertEqual(realZh?.windows.last?.remainingPercent, 55)
        XCTAssertNotNil(realZh?.windows.first?.resetsAt)
        XCTAssertNotNil(realZh?.windows.last?.resetsAt)

        let realEn = GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXStaticText", text: "Usage limits"),
            AXTextNode(role: "AXStaticText", text: "Current usage"),
            AXTextNode(role: "AXStaticText", text: "28% used"),
            AXTextNode(role: "AXStaticText", text: "Resets Dec 8 at 2:30 PM"),
            AXTextNode(role: "AXStaticText", text: "Weekly"),
            AXTextNode(role: "AXStaticText", text: "10% used"),
            AXTextNode(role: "AXStaticText", text: "1,200 credits remaining"),
        ], now: now)
        XCTAssertEqual(realEn?.windows.count, 2)
        XCTAssertEqual(realEn?.windows.first?.remainingPercent, 72)
        XCTAssertEqual(realEn?.windows.last?.remainingPercent, 90)

        XCTAssertNil(GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXTextArea", text: "用量限额 当前用量 已使用 50% 每周 ai credits 1200"),
            AXTextNode(role: "AXStaticText", text: "这是一段包含 用量限额、当前用量、已使用 50%、每周 以及 ai credits 1200 的长对话消息文本，用来测试会不会误触发解析。"),
        ], now: now))
    }

    func testTurtleFacingHysteresisAndDirectionalWallBounce() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let initial = TurtleFacing.resolve(current: nil, heading: 0.1, now: now)
        XCTAssertFalse(initial.facingLeft)
        // Near-vertical heading holds current facing
        let vertical = TurtleFacing.resolve(current: initial, heading: .pi / 2 + 0.05, now: now.addingTimeInterval(0.05))
        XCTAssertFalse(vertical.facingLeft)
        // Rapid opposite flip within cooldown is ignored
        let tooFast = TurtleFacing.resolve(current: initial, heading: .pi, now: now.addingTimeInterval(0.2))
        XCTAssertFalse(tooFast.facingLeft)
        // After cooldown expires, flip occurs cleanly
        let flipped = TurtleFacing.resolve(current: initial, heading: .pi, now: now.addingTimeInterval(0.6))
        XCTAssertTrue(flipped.facingLeft)

        let wallBody = TurtleBody(id: "w1", position: Vec2(x: 70, y: 200), heading: 0.2, phase: 0)
        let stepped = TurtleSim.step(
            bodies: [wallBody],
            speeds: ["w1": 50],
            bounds: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
            padding: EdgePadding(left: 70, right: 70, top: 150, bottom: 46),
            dt: 0.1
        )
        XCTAssertGreaterThan(cos(stepped[0].heading), 0)
    }

    private func guest(_ provider: String, _ account: String) -> TurtleSpec {
        TurtleRoster.guest(TurtleActor(provider: provider, account: account))
    }

    private func event(_ type: String, from: (String, String)?, to: (String, String)?, text: String, now: Date) -> TurtleEvent {
        TurtleEvent(
            type: TurtleEventType(rawValue: type)!,
            from: from.map { TurtleActor(provider: $0.0, account: $0.1) },
            to: to.map { TurtleActor(provider: $0.0, account: $0.1) },
            text: text,
            timestamp: now
        )
    }
}
