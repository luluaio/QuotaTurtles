#if canImport(AppKit)
import Foundation
import QuotaTurtlesCore

enum SelfTest {
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
        var handler: (HTTPRequest) throws -> HTTPResponse
        private let lock = NSLock()
        private var recorded: [HTTPRequest] = []

        init(handler: @escaping (HTTPRequest) throws -> HTTPResponse = { _ in
            HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }) {
            self.handler = handler
        }

        var requests: [HTTPRequest] {
            lock.withLock { recorded }
        }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.withLock { recorded.append(request) }
            return try handler(request)
        }
    }

    private final class ScriptedCommands: CommandRunning, @unchecked Sendable {
        var handler: (String, [String]) -> CommandResult

        init(handler: @escaping (String, [String]) -> CommandResult = { _, _ in
            CommandResult(exitCode: 127, stdout: Data(), stderr: Data("missing".utf8), timedOut: false)
        }) {
            self.handler = handler
        }

        func run(
            executable: String,
            arguments: [String],
            environment: [String: String],
            timeout: TimeInterval,
            workingDirectory: URL?
        ) async -> CommandResult {
            handler(executable, arguments)
        }
    }

    private static func makeJWT(_ payload: [String: Any]) -> String {
        func b64(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64(Data(#"{"alg":"none","typ":"JWT"}"#.utf8))
        let body = b64(try! JSONSerialization.data(withJSONObject: payload))
        return "\(header).\(body).sig"
    }

    private static func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private static func httpJSON(_ object: Any, status: Int = 200) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: jsonData(object))
    }

    private static func withTempFiles(_ body: (LocalFileSystem) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotaturtles-selftest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(LocalFileSystem(home: url))
    }

    private static func context(
        files: any FileSystem,
        transport: ScriptedTransport = ScriptedTransport(),
        commands: ScriptedCommands = ScriptedCommands(),
        config: AppConfig = .default,
        secrets: Secrets = .empty,
        now: Date = Date(timeIntervalSince1970: 1_764_000_000)
    ) -> ProviderContext {
        ProviderContext(
            config: config,
            secrets: secrets,
            transport: transport,
            files: files,
            commands: commands,
            now: now,
            environment: ["PATH": "/usr/bin"],
            sleeper: ImmediateSleeper()
        )
    }

    private static func writeFile(_ files: LocalFileSystem, _ relative: String, _ data: Data) throws {
        let url = files.homeDirectory().appendingPathComponent(relative)
        try files.write(data, to: url)
    }

    static func run(additionalChecks: [(Bool, String)] = []) async -> Bool {
        var passed = 0
        var failed = 0
        func check(_ cond: @autoclosure () -> Bool, _ name: String) {
            if cond() {
                passed += 1
                print("PASS: \(name)")
            } else {
                failed += 1
                print("FAIL: \(name)")
            }
        }

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let savedLanguage = L10n.setting
        for (result, name) in additionalChecks { check(result, name) }
        ActivitySelfTests.run { result, name in check(result, name) }
        GeminiSelfTests.run { result, name in check(result, name) }

        // MARK: - 1. ProcessLoadAnalyzer (attribution, ignore filters, duplicate PIDs)
        let psText = """
        100 1 1.2 /Applications/Antigravity.app/Contents/MacOS/Antigravity
        101 100 22.0 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper --type=gpu-process
        102 100 18.0 /Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer) --type=renderer
        103 100 85.0 /usr/bin/swift-frontend -c Foo.swift
        200 1 2.0 /opt/homebrew/bin/codex
        201 200 32.0 /usr/bin/python3 test_runner.py
        300 1 40.0 /Applications/QuotaTurtles.app/Contents/MacOS/QuotaTurtles
        301 1 55.0 /opt/homebrew/bin/codexbar usage --json
        302 1 12.0 /Applications/Gemini.app/Contents/Helpers/agy -p /usage --output-format json
        303 1 18.0 /System/Library/PrivateFrameworks/TextInputUIMacHelper.framework/Versions/A/XPCServices/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService
        """
        let helperRoot = "/Applications/Antigravity.app/Contents/Frameworks"
        let helperPaths = [
            101: helperRoot + "/Antigravity Helper.app/Contents/MacOS/Antigravity Helper",
            102: helperRoot + "/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)",
        ]
        let samples = ProcessLoadAnalyzer.parse(psText).map { sample in
            ProcCPUSample(pid: sample.pid, ppid: sample.ppid, cpu: sample.cpu, command: sample.command,
                          executablePath: helperPaths[sample.pid])
        }
        let loads = ProcessLoadAnalyzer.analyze(samples)
        check(loads["antigravity"]?.cpuPercent == 85.0, "ProcessLoadAnalyzer counts descendant swift-frontend CPU and ignores Electron GPU and renderer helpers")
        check((loads["antigravity"]?.intensity ?? 0) >= 0.72, "ProcessLoadAnalyzer grades 85% descendant CPU as overdrive")
        check((loads["codex"]?.cpuPercent ?? 0) >= 31.0, "ProcessLoadAnalyzer attributes descendant python3 CPU to codex")
        check(loads["cursor"] == nil, "ProcessLoadAnalyzer ignores CursorUIViewService")
        check(samples.suffix(4).allSatisfy { ProcessLoadAnalyzer.isIgnoredProcess($0.command, executablePath: $0.executablePath) },
              "ProcessLoadAnalyzer ignores actual QuotaTurtles, CodexBar, Antigravity usage probes and system input helpers")
        check(WorkLevel.from(intensity: loads["antigravity"]?.intensity ?? 0) == .overdrive, "WorkLevel maps high CPU intensity to .overdrive")

        let dupSamples = [
            ProcCPUSample(pid: 500, ppid: 1, cpu: 12.0, command: "/opt/homebrew/bin/codex"),
            ProcCPUSample(pid: 500, ppid: 1, cpu: 64.0, command: "/opt/homebrew/bin/codex"),
        ]
        let dupLoads = ProcessLoadAnalyzer.analyze(dupSamples)
        check(abs((dupLoads["codex"]?.cpuPercent ?? 0) - 64.0) < 0.01, "ProcessLoadAnalyzer handles duplicate PIDs without crashing and keeps higher CPU")

        // MARK: - 2. ActivityTracker (long task, smooth decay, per-account isolation)
        var tracker = ActivityTracker()
        var stayedWorkingAllHour = true
        for tick in 0..<900 {
            let t = baseTime.addingTimeInterval(Double(tick) * 4.0)
            let cpuBurst = (tick % 5 != 4) ? 55.0 : 0.0
            let fileAge: TimeInterval? = (tick % 3 == 0) ? 3.0 : 25.0
            let acts = tracker.update(signals: [
                "codex": ActivitySignal(
                    cpuPercent: cpuBurst,
                    cpuIntensity: ProcessLoadAnalyzer.intensityFromCPU(cpuBurst),
                    fileFreshnessSeconds: fileAge,
                    sessionPhase: .working
                )
            ], now: t)
            if acts["codex"]?.isWorking != true {
                stayedWorkingAllHour = false
                break
            }
        }
        check(stayedWorkingAllHour, "ActivityTracker keeps long 60-minute task continuously working across 900 ticks")
        let afterStop1 = tracker.update(signals: [:], now: baseTime.addingTimeInterval(900 * 4.0 + 4.0))
        check(afterStop1["codex"]?.isWorking == true, "ActivityTracker smoothly decays right after signals stop")
        let afterStop2 = tracker.update(signals: [:], now: baseTime.addingTimeInterval(900 * 4.0 + 16.0))
        check(afterStop2["codex"] == nil, "ActivityTracker returns to idle after >12s without signals")

        var accountTracker = ActivityTracker()
        let perAccount = accountTracker.update(signals: [
            "antigravity:alice@example.com": ActivitySignal(cpuPercent: 52, cpuIntensity: 0.7, fileFreshnessSeconds: 2)
        ], now: baseTime)
        check(perAccount["antigravity:alice@example.com"]?.isWorking == true && perAccount["antigravity:bob@example.com"] == nil,
              "ActivityTracker keeps working state isolated per account key")

        // MARK: - 3. CodexRollout
        let longTail = """
        {"type":"response_item","payload":{"type":"reasoning","summary":[]}}
        {"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{}"}}
        {"type":"response_item","payload":{"type":"function_call_output","output":"ok"}}
        """
        let turnWorking = CodexRollout.parse(jsonl: longTail, fallbackSessionID: "rollout-long-1")
        check(turnWorking?.phase == .working && turnWorking?.sessionID == "rollout-long-1", "CodexRollout long tail without user_message stays .working")
        let finishedTail = longTail + "\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}"
        let turnDone = CodexRollout.parse(jsonl: finishedTail, fallbackSessionID: "rollout-long-1")
        check(turnDone?.phase == .done, "CodexRollout tail with task_complete turns .done")

        let rolloutJsonl = """
        {"type":"session_meta","payload":{"id":"sess-9","source":"exec"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"把登录修好"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"ignored after first"}]}}
        {"type":"event_msg","payload":{"type":"task_complete"}}
        """
        let parsedRollout = CodexRollout.parse(jsonl: rolloutJsonl)
        check(parsedRollout?.sessionID == "sess-9" && parsedRollout?.prompt == "把登录修好" && parsedRollout?.phase == .done && parsedRollout?.automated == true,
              "CodexRollout parses session_meta, user_message, task_complete, automated")
        check(AntigravityActivity.isInterestingPath("/Users/a/.gemini/antigravity/conversations/1.db")
              && AntigravityActivity.isInterestingPath("/Users/a/.gemini/antigravity/brain/note.json")
              && !AntigravityActivity.isInterestingPath("/Users/a/.gemini/oauth_creds.json")
              && AntigravityActivity.isRunning("99 1 ?? /opt/homebrew/bin/agy\n"),
              "AntigravityActivity path filters and agy runner detection match")

        // MARK: - 4. DelegationBoard, TurtleEventParser, ProcessTree, IdleSocial
        let specs = [
            TurtleRoster.guest(TurtleActor(provider: "antigravity", account: "main")),
            TurtleRoster.guest(TurtleActor(provider: "codex", account: "work")),
        ]
        let evRaw = """
        {"type":"delegate","from":{"provider":"antigravity","account":"main"},"to":{"provider":"codex","account":"work"},"text":"跑测试","reply":"收到！","intensity":0.9}
        """.data(using: .utf8)!
        let parsedEv = TurtleEventParser.parse(evRaw, fallbackNow: baseTime)
        check(parsedEv?.type == .delegate && parsedEv?.reply == "收到！" && parsedEv?.intensity == 0.9, "TurtleEventParser parses reply and intensity")
        var board = DelegationBoard()
        if let parsedEv { board.receive(parsedEv, specs: specs, now: baseTime) }
        board.advance(to: baseTime.addingTimeInterval(4))
        board.advance(to: baseTime.addingTimeInterval(8))
        check(board.isWorking(specs[1].id), "DelegationBoard transitions delegate -> speaking -> working")
        board.receive(TurtleEvent(type: .done, to: TurtleActor(provider: "codex", account: "work"), text: "完成了", timestamp: baseTime.addingTimeInterval(12)), specs: specs, now: baseTime.addingTimeInterval(12))
        check(board.lastCompleted[specs[1].id]?.bossSpecID == specs[0].id, "DelegationBoard preserves bossSpecID on completion")

        let guestEventRaw = """
        {"type":"delegate","from":{"provider":"Claude Code","account":"work"},"to":{"provider":"openclaw","account":"main"},"text":"去把测试补上","ts":"2026-12-01T07:00:00Z"}
        """.data(using: .utf8)!
        let guestEv = TurtleEventParser.parse(guestEventRaw)
        let guestRoster = guestEv.map { TurtleRoster.including(actors: [$0.from!, $0.to!], base: []) } ?? []
        check(guestEv?.from?.provider == "claude" && guestEv?.to?.provider == "openclaw" && guestRoster.count == 2 && guestRoster[1].shell.red == ShellPalette.generic.red && guestRoster[1].title.contains("openclaw"),
              "TurtleEventParser & TurtleRoster create guest turtles for unknown providers")

        func guest(_ provider: String, _ account: String) -> TurtleSpec {
            TurtleRoster.guest(TurtleActor(provider: provider, account: account))
        }
        func mkEv(_ type: String, from: (String, String)?, to: (String, String)?, text: String, now: Date) -> TurtleEvent {
            TurtleEvent(
                type: TurtleEventType(rawValue: type)!,
                from: from.map { TurtleActor(provider: $0.0, account: $0.1) },
                to: to.map { TurtleActor(provider: $0.0, account: $0.1) },
                text: text,
                timestamp: now
            )
        }
        let qTime = Date(timeIntervalSince1970: 10_000)
        let qSpecs = [guest("antigravity", "a"), guest("codex", "c"), guest("grok-bot", "g"), guest("gemini", "m")]
        var qBoard = DelegationBoard()
        qBoard.receive(mkEv("delegate", from: ("antigravity", "a"), to: ("codex", "c"), text: "先改 Codex", now: qTime), specs: qSpecs, now: qTime)
        qBoard.receive(mkEv("delegate", from: ("grok-bot", "g"), to: ("codex", "c"), text: "我也要改", now: qTime), specs: qSpecs, now: qTime)
        qBoard.receive(mkEv("delegate", from: ("codex", "c"), to: ("gemini", "m"), text: "接着问 Gemini", now: qTime.addingTimeInterval(1)), specs: qSpecs, now: qTime)
        let initialQueueCountOK = qBoard.jobs.count == 3
        qBoard.advance(to: qTime.addingTimeInterval(5))
        let codexJobs = qBoard.jobs.filter { $0.workerSpecID == qSpecs[1].id }
        let chainOK = qBoard.jobs.first { $0.workerSpecID == qSpecs[3].id }?.phase == .speaking
        qBoard.receive(mkEv("done", from: nil, to: ("codex", "c"), text: "", now: qTime.addingTimeInterval(8)), specs: qSpecs, now: qTime.addingTimeInterval(8))
        let succeededOK = qBoard.jobs.contains { $0.workerSpecID == qSpecs[1].id && $0.phase == .succeeded }
        qBoard.advance(to: qTime.addingTimeInterval(12))
        let dequeuedOK = qBoard.jobs.contains { $0.workerSpecID == qSpecs[1].id && $0.phase == .speaking }
        check(initialQueueCountOK && codexJobs.filter { $0.phase == .speaking }.count == 1 && codexJobs.filter { $0.phase == .waiting }.count == 1 && chainOK && succeededOK && dequeuedOK,
              "DelegationBoard many-to-one queue and chain work")

        let treeText = """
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
        let procList = ProcessTree.parse(treeText)
        let treeEdges = ProcessTree.delegations(procList)
        var edgeTracker = EdgeTracker()
        let firstEdges = edgeTracker.update(treeEdges)
        let secondEdges = edgeTracker.update(treeEdges)
        let droppedEdges = edgeTracker.update(treeEdges.filter { $0.workerPID != 30 })
        check(treeEdges.contains { $0.fromProvider == "claude" && $0.toProvider == "codex" && $0.workerPID == 20 }
              && treeEdges.contains { $0.fromProvider == "codex" && $0.toProvider == "antigravity" && $0.workerPID == 30 }
              && treeEdges.contains { $0.fromProvider == "antigravity" && $0.toProvider == "gemini" && $0.workerPID == 50 }
              && !treeEdges.contains { $0.workerPID == 31 || $0.workerPID == 61 || $0.workerPID == 71 }
              && firstEdges.started.count == treeEdges.count && secondEdges.started.isEmpty
              && droppedEdges.ended.map(\.workerPID) == [30],
              "ProcessTree & EdgeTracker walk past shells and ignore helpers/terminals")

        let sTime = Date(timeIntervalSince1970: 5_000)
        let cheer = IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: true), (id: "b", x: 40, y: 0, tucked: false)], now: sTime, last: nil, enabled: true)
        let greet = IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: false), (id: "b", x: 30, y: 0, tucked: false)], now: sTime, last: nil, enabled: true)
        let cooldownSocial = IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: false), (id: "b", x: 30, y: 0, tucked: false)], now: sTime, last: sTime, enabled: true)
        let disabledSocial = IdleSocial.consider(turtles: [(id: "a", x: 0, y: 0, tucked: false), (id: "b", x: 30, y: 0, tucked: false)], now: sTime, last: nil, enabled: false)
        check(cheer?.kind == .cheer && cheer?.rightID == "a" && greet?.kind == .greet && cooldownSocial == nil && disabledSocial == nil,
              "IdleSocial triggers cheer, greet, cooldown, and disabled guards")

        // MARK: - 5. LiveStateSnapshot & WallpaperSafety
        let snap = LiveStateSnapshot(
            updatedAt: baseTime,
            uiLanguage: "en",
            isEnglish: true,
            turtles: [
                LiveTurtleSnapshot(id: "codex:1", providerID: "codex", title: "Codex · test", windowName: "Weekly", remainingPercent: 72, resetsAt: baseTime.addingTimeInterval(3600), stale: false, tucked: false, unconfigured: false, shellRed: 0.2, shellGreen: 0.7, shellBlue: 0.36, workLevel: 3, workIntensity: 0.9, workLabel: "Overdrive", asleep: false, activeTask: "Testing", modelSlices: [ModelQuotaSlice(id: "gemini", name: "Gemini", windowName: "5h", remainingPercent: 58, isActive: true, activeModelName: "Gemini 4 Neon")])
            ],
            sky: LiveSkySnapshot(weather: "clear", temperature: 21, place: "Auto", isDay: true, known: true)
        )
        let encoded = LiveStateSnapshot.encodeJSON(snap)!
        let decoded = LiveStateSnapshot.decodeJSON(encoded)
        let jsonStr = String(data: encoded, encoding: .utf8) ?? ""
        check(decoded == snap, "LiveStateSnapshot encodes and decodes identically")
        check(!jsonStr.contains("accessToken") && !jsonStr.contains("refreshToken") && !jsonStr.contains("cookie"), "LiveStateSnapshot has zero secret fields")

        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Movies/aerial.mov"), isDirectory: false, imageFrameCount: nil), "WallpaperSafety protects .mov")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/clip.m4v"), isDirectory: false, imageFrameCount: nil), "WallpaperSafety protects .m4v")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/clip.mp4"), isDirectory: false, imageFrameCount: nil), "WallpaperSafety protects .mp4")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/Wallpapers"), isDirectory: true, imageFrameCount: nil), "WallpaperSafety protects directories")
        check(WallpaperSafety.isDynamicOrProtected(url: nil, isDirectory: false, imageFrameCount: nil), "WallpaperSafety protects nil URL")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/solar.heic"), isDirectory: false, imageFrameCount: 16), "WallpaperSafety protects multi-frame dynamic .heic")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/System/Library/Desktop Pictures/Sequoia.heic"), isDirectory: false, imageFrameCount: 1), "WallpaperSafety protects system Desktop Pictures")
        check(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/asset.jpg"), isDirectory: false, imageFrameCount: 1), "WallpaperSafety protects idleassetsd aerial assets")
        check(!WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/static.jpg"), isDirectory: false, imageFrameCount: 1), "WallpaperSafety allows user static .jpg")
        check(!WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/single.heic"), isDirectory: false, imageFrameCount: 1), "WallpaperSafety allows user single-frame .heic")

        // MARK: - 6. Gemini App Accessibility Parser (legacy + real Gemini.app strings + chat isolation)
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
        let zhSnap = GeminiAppAccessibilityParser.parse(nodes: zhNodes, now: baseTime)
        check(zhSnap?.windows.count == 2 && zhSnap?.windows.first?.remainingPercent == 72 && zhSnap?.windows.last?.remainingPercent == 55 && zhSnap?.windows.first?.resetsAt != nil
              && zhSnap?.details.contains(where: { $0.label.contains("AI 点数") || $0.value.contains("1,200 / 2,500") }) == true,
              "GeminiAppAccessibilityParser parses legacy Chinese fixture")

        let enNodes = [
            AXTextNode(role: "AXStaticText", text: "Usage limits"),
            AXTextNode(role: "AXStaticText", text: "Current usage"),
            AXTextNode(role: "AXProgressIndicator", text: "", progressFraction: 0.35),
            AXTextNode(role: "AXStaticText", text: "Weekly limit"),
            AXTextNode(role: "AXStaticText", text: "10% used")
        ]
        let enSnap = GeminiAppAccessibilityParser.parse(nodes: enNodes, now: baseTime)
        check(enSnap?.windows.count == 2 && enSnap?.windows.first?.remainingPercent == 65 && enSnap?.windows.last?.remainingPercent == 90,
              "GeminiAppAccessibilityParser parses legacy English fixture")

        let realZhNodes = [
            AXTextNode(role: "AXStaticText", text: "用量限额"),
            AXTextNode(role: "AXStaticText", text: "当前用量"),
            AXTextNode(role: "AXStaticText", text: "已使用 28%"),
            AXTextNode(role: "AXStaticText", text: "重置时间：12月8日14:30"),
            AXTextNode(role: "AXStaticText", text: "每周"),
            AXTextNode(role: "AXStaticText", text: "已使用 45%"),
            AXTextNode(role: "AXStaticText", text: "重置时间：周三14:30"),
            AXTextNode(role: "AXStaticText", text: "AI 点数"),
            AXTextNode(role: "AXStaticText", text: "剩余点数：1200"),
            AXTextNode(role: "AXStaticText", text: "更新时间：刚刚"),
        ]
        let realZhSnap = GeminiAppAccessibilityParser.parse(nodes: realZhNodes, now: baseTime)
        check(realZhSnap?.windows.count == 2
              && realZhSnap?.windows.first?.remainingPercent == 72
              && realZhSnap?.windows.last?.remainingPercent == 55
              && realZhSnap?.windows.first?.resetsAt != nil
              && realZhSnap?.windows.last?.resetsAt != nil
              && realZhSnap?.details.contains(where: { $0.value.contains("1200") }) == true,
              "GeminiAppAccessibilityParser parses real Gemini.app Chinese Usage Limits strings including 每周")

        let realEnNodes = [
            AXTextNode(role: "AXStaticText", text: "Usage limits"),
            AXTextNode(role: "AXStaticText", text: "Current usage"),
            AXTextNode(role: "AXStaticText", text: "28% used"),
            AXTextNode(role: "AXStaticText", text: "Resets Dec 8 at 2:30 PM"),
            AXTextNode(role: "AXStaticText", text: "Weekly"),
            AXTextNode(role: "AXStaticText", text: "10% used"),
            AXTextNode(role: "AXStaticText", text: "1,200 credits remaining"),
            AXTextNode(role: "AXStaticText", text: "Updated 2 min ago"),
        ]
        let realEnSnap = GeminiAppAccessibilityParser.parse(nodes: realEnNodes, now: baseTime)
        check(realEnSnap?.windows.count == 2
              && realEnSnap?.windows.first?.remainingPercent == 72
              && realEnSnap?.windows.first?.resetsAt != nil
              && realEnSnap?.windows.last?.remainingPercent == 90
              && realEnSnap?.details.contains(where: { $0.value.contains("1,200") }) == true,
              "GeminiAppAccessibilityParser parses real Gemini.app English Usage Limits strings including Weekly")

        let chatSnap1 = GeminiAppAccessibilityParser.parse(nodes: [AXTextNode(role: "AXStaticText", text: "今天涨了 20%")], now: baseTime)
        let chatSnap2 = GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXTextArea", text: "用量限额\n当前用量\n已使用 50%\n每周\nai credits 1200"),
            AXTextNode(role: "AXStaticText", text: "这是一段包含 用量限额、当前用量、已使用 50%、每周 以及 ai credits 1200 的长对话消息文本，用来测试会不会误触发解析。"),
        ], now: baseTime)
        check(chatSnap1 == nil && chatSnap2 == nil, "GeminiAppAccessibilityParser rejects chat text and AXTextArea even with usage keywords")

        // MARK: - 7. Antigravity & GrokBot
        let agyAccount1 = AccountQuota(
            id: "antigravity:alice@example.com",
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: "alice@example.com",
            windows: [
                QuotaWindow(id: "gemini-5h", name: "Gemini · 5小时", remainingPercent: 58, resetsAt: baseTime.addingTimeInterval(3600), limitWindowSeconds: 18_000),
                QuotaWindow(id: "gemini-weekly", name: "Gemini · 每周", remainingPercent: 77, resetsAt: baseTime.addingTimeInterval(100_000), limitWindowSeconds: 604_800),
                QuotaWindow(id: "claude-gpt-weekly", name: "Claude/GPT · 每周", remainingPercent: 0, resetsAt: baseTime.addingTimeInterval(50_000), limitWindowSeconds: 604_800),
            ],
            updatedAt: baseTime,
            source: "agy",
            origin: "local"
        )
        let agyActive = AntigravityActiveModel(poolID: "gemini", rawModel: "gemini-4-neon-high", displayName: "Gemini 4 Neon", observedAt: baseTime)
        let agySingle = TurtlePlanner.specs(accounts: [agyAccount1], showAllWindows: true, now: baseTime, staleAfter: 1800, antigravityActiveModel: agyActive, localAntigravityEmail: "alice@example.com")
        check(agySingle.count == 1 && agySingle.first?.modelSlices.count == 2 && agySingle.first?.tucked == false && agySingle.first?.remainingPercent == 58 && agySingle.first?.modelSlices.first(where: { $0.id == "gemini" })?.isActive == true,
              "Single Antigravity account holds 2 model slices and marks active Gemini pool")

        let agyAccount2 = AccountQuota(
            id: "antigravity:bob@example.com",
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: "bob@example.com",
            windows: [QuotaWindow(id: "gemini-5h", name: "Gemini · 5小时", remainingPercent: 90, resetsAt: baseTime.addingTimeInterval(3600), limitWindowSeconds: 18_000)],
            updatedAt: baseTime,
            source: "oauth",
            origin: "bob@example.com"
        )
        let agyMulti = TurtlePlanner.specs(accounts: [agyAccount1, agyAccount2], showAllWindows: false, now: baseTime, staleAfter: 1800, antigravityActiveModel: agyActive, localAntigravityEmail: "alice@example.com")
        check(agyMulti.count == 2 && agyMulti[0].id != agyMulti[1].id && agyMulti[0].shell != agyMulti[1].shell && agyMulti[1].modelSlices.allSatisfy { !$0.isActive },
              "Distinct Antigravity accounts get separate turtles without inheriting local active badge")
        var agyWithoutWindows = agyAccount1
        agyWithoutWindows.windows = []
        let agyFallback = TurtlePlanner.specs(accounts: [agyWithoutWindows], showAllWindows: false, now: baseTime, staleAfter: 1800)
        check(agySingle.first?.title == "Antigravity" && agyFallback.first?.title == "Antigravity"
              && agySingle.first?.accountLabel == agyAccount1.accountLabel,
              "A sole Antigravity turtle shows only the provider name, with or without quota windows")
        check(agyMulti.map(\.title) == ["Antigravity · alice", "Antigravity · bob"],
              "Multiple Antigravity turtles retain their account labels in their titles")

        let agyAllEmpty = AccountQuota(
            id: "antigravity:empty@example.com",
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: "empty@example.com",
            windows: [
                QuotaWindow(id: "gemini-5h", name: "Gemini · 5小时", remainingPercent: 0, resetsAt: baseTime.addingTimeInterval(7200), limitWindowSeconds: 18_000),
                QuotaWindow(id: "claude-gpt-weekly", name: "Claude/GPT · 每周", remainingPercent: 0, resetsAt: baseTime.addingTimeInterval(3600), limitWindowSeconds: 604_800),
            ],
            updatedAt: baseTime,
            source: "oauth"
        )
        let agyTucked = TurtlePlanner.specs(accounts: [agyAllEmpty], showAllWindows: false, now: baseTime, staleAfter: 1800)
        check(agyTucked.first?.tucked == true && agyTucked.first?.resetsAt == baseTime.addingTimeInterval(3600), "All-exhausted Antigravity turtle tucks and uses earliest respawn")

        let parsedGeminiModel = AntigravityActiveModelDetector.parseTranscriptTail("{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon-high\"}\n", modifiedAt: baseTime)
        let parsedClaudeModel = AntigravityActiveModelDetector.parseTranscriptTail("{\"type\":\"PLANNER_RESPONSE\",\"model\":\"claude-opus-5-5-medium\"}\n", modifiedAt: baseTime)
        check(parsedGeminiModel?.poolID == "gemini" && parsedGeminiModel?.displayName == "Gemini 4 Neon" && parsedClaudeModel?.poolID == "claude-gpt" && parsedClaudeModel?.displayName == "Claude Opus 5.5",
              "AntigravityActiveModelDetector parses model names cleanly")
        check(AntigravityActiveModelDetector.activeSliceIndex(count: 2, at: Date(timeIntervalSinceReferenceDate: 0)) == 0
              && AntigravityActiveModelDetector.activeSliceIndex(count: 2, at: Date(timeIntervalSinceReferenceDate: 3.5)) == 1
              && AntigravityActiveModelDetector.activeSliceIndex(count: 2, at: Date(timeIntervalSinceReferenceDate: 7.0)) == 0,
              "Antigravity slice index alternates cleanly every 3.5s")

        let decodedBlob = GrokBotLocalCache.decodeBase32("onqw4zbomnwgszlooqxhg3djmnss4yldmnxxk3tufztw633hnrss233bov2gqmrfg5bxk43fojptamkkkazdkrcgjnjuqocnhbfvenk2gzltsvrqkzmdqltxmvsww3dzfv2xgylhmuxggyldnbsq")
        let grokCacheJSON = """
        {"schemaVersion":3,"value":{"kind":"present","reading":{"usage":{"percentUsed":64.66,"nextResetMs":\(Int64(baseTime.addingTimeInterval(3600).timeIntervalSince1970 * 1000)),"isSandTrial":false,"hasNonZeroIncludedLimit":true,"unifiedPlanName":"Premium"},"readAtMs":\(Int64(baseTime.addingTimeInterval(-120).timeIntervalSince1970 * 1000))},"expiresAtMs":\(Int64(baseTime.addingTimeInterval(3600).timeIntervalSince1970 * 1000))}}
        """.data(using: .utf8)!
        let parsedGrok = GrokBotLocalCache.parseWeeklyUsageCache(grokCacheJSON, accountKey: "test.weekly-usage.cache", now: baseTime, staleAfter: 21_600)
        let staleManualGrok = AccountQuota(id: "manual:grok-bot:default", providerID: "grok-bot", providerName: "Grok Bot", accountLabel: "Premium", windows: [QuotaWindow(id: "weekly", name: "每周", remainingPercent: 35.9)], updatedAt: baseTime.addingTimeInterval(-36_000), stale: true, errorMessage: "数据已过期。", source: "manual")
        let pickedGrok = GrokBotSources.pick([parsedGrok!, staleManualGrok])
        check(decodedBlob?.hasSuffix(".weekly-usage.cache") == true && parsedGrok?.stale == false && abs((parsedGrok?.windows.first?.remainingPercent ?? 0) - 35.34) < 0.1 && parsedGrok?.plan == "Premium" && pickedGrok.count == 1 && pickedGrok.first?.source == "grok-bot-app" && pickedGrok.first?.stale == false,
              "GrokBotLocalCache & GrokBotSources decode, parse, and prioritize live cache")

        // MARK: - 8. QuotaMath, TurtleSim, TurtleFacing, Reminders, Format, Redaction, ConfigStore
        check(HealthBand.band(remainingPercent: 50.01) == .green && HealthBand.band(remainingPercent: 50) == .yellow && HealthBand.band(remainingPercent: 20) == .yellow && HealthBand.band(remainingPercent: 19.9) == .red && HealthBand.band(remainingPercent: nil) == .unknown,
              "HealthBand thresholds match")
        let fullSpd = crawlSpeed(remainingPercent: 100, stale: false, basePointsPerSecond: 100)
        let halfSpd = crawlSpeed(remainingPercent: 50, stale: false, basePointsPerSecond: 100)
        check(abs(fullSpd - 100) < 0.001 && fullSpd > halfSpd && crawlSpeed(remainingPercent: 0, stale: false) == 0 && crawlSpeed(remainingPercent: 40, stale: true) > 0 && crawlSpeed(remainingPercent: nil, stale: false) > 0,
              "crawlSpeed scales and stops cleanly")
        check(quotaRecovered(previous: 0, current: 100) && quotaRecovered(previous: 10, current: 40) && !quotaRecovered(previous: 40, current: 50) && !quotaRecovered(previous: nil, current: 100) && !quotaRecovered(previous: 80, current: 70),
              "quotaRecovered detects true quota recoveries")
        let twW = QuotaWindow(id: "w", name: "每周", remainingPercent: 40, limitWindowSeconds: 604_800)
        let twS = QuotaWindow(id: "s", name: "5小时", remainingPercent: 40, limitWindowSeconds: 18_000)
        let twT = QuotaWindow(id: "t", name: "5小时", remainingPercent: 10, limitWindowSeconds: 18_000)
        check(tightestWindow([twW, twS, twT])?.id == "t" && tightestWindow([twW, twS])?.id == "s",
              "tightestWindow prefers lower remaining then shorter period")

        var bounceBody = TurtleBody(id: "a", position: Vec2(x: 80, y: 50), heading: 0, phase: 0)
        let bounceBounds = ScreenRect(x: 0, y: 0, width: 100, height: 100)
        let bouncePad = EdgePadding(left: 10, right: 10, top: 10, bottom: 10)
        var stayedInside = true
        for _ in 0..<40 {
            bounceBody = TurtleSim.step(bodies: [bounceBody], speeds: ["a": 100], bounds: bounceBounds, padding: bouncePad, dt: 0.1, minSeparation: 0)[0]
            if bounceBody.position.x < 10 || bounceBody.position.x > 90 || bounceBody.position.y < 10 || bounceBody.position.y > 90 {
                stayedInside = false
            }
        }
        check(stayedInside && cos(bounceBody.heading) < 0, "TurtleSim bounce stays inside bounds")

        let sepStepped = TurtleSim.step(bodies: [TurtleBody(id: "a", position: Vec2(x: 50, y: 50), heading: 0, phase: 0), TurtleBody(id: "b", position: Vec2(x: 60, y: 50), heading: 0, phase: 0)], speeds: ["a": 0, "b": 0], bounds: ScreenRect(x: 0, y: 0, width: 400, height: 400), padding: EdgePadding(left: 0, right: 0, top: 0, bottom: 0), dt: 0.1, minSeparation: 40)
        check(hypot(sepStepped[0].position.x - sepStepped[1].position.x, sepStepped[0].position.y - sepStepped[1].position.y) >= 39, "TurtleSim separation pushes turtles apart")

        let passBounds = ScreenRect(x: 0, y: 0, width: 800, height: 500)
        let passPadding = EdgePadding(left: 70, right: 70, top: 150, bottom: 46)
        func testPassing(at y: Double) -> Bool {
            var pair = [
                TurtleBody(id: "east", position: Vec2(x: 310, y: y), heading: 0, phase: 0),
                TurtleBody(id: "west", position: Vec2(x: 416, y: y), heading: .pi, phase: 0),
            ]
            var keptClear = true
            var stayedInside = true
            let step = TimerPace.crawl.interval
            for _ in 0..<Int(5 / step) {
                pair = TurtleSim.step(bodies: pair, speeds: ["east": 60, "west": 46],
                                      bounds: passBounds, padding: passPadding, dt: step, minSeparation: 84)
                let dx = pair[0].position.x - pair[1].position.x
                let dy = pair[0].position.y - pair[1].position.y
                keptClear = keptClear && hypot(dx, dy) >= 83.9
                stayedInside = stayedInside && pair.allSatisfy { (46...350).contains($0.position.y) }
            }
            return keptClear && stayedInside && pair[0].position.x >= 416 && pair[1].position.x <= 310
                && cos(pair[0].heading) > 0.95 && cos(pair[1].heading) < -0.95
        }
        check(testPassing(at: 190), "Two opposing turtles pass on separate lanes and resume their headings")
        check(testPassing(at: 46), "A head-on pair can pass by giving way toward the interior at a screen edge")

        let spawnIds = (0..<12).map { "turtle-\($0)" }
        let spBounds = ScreenRect(x: 10, y: 20, width: 800, height: 500)
        let spPad = EdgePadding(left: 30, right: 30, top: 80, bottom: 30)
        let sp1 = TurtleSim.reconcile(existing: [], ids: spawnIds, bounds: spBounds, padding: spPad)
        let sp2 = TurtleSim.reconcile(existing: [], ids: spawnIds, bounds: spBounds, padding: spPad)
        let spKept = TurtleSim.reconcile(existing: sp1, ids: [spawnIds[0]], bounds: spBounds, padding: spPad)
        check(sp1 == sp2 && Set(sp1.map { $0.position.x }).count > 1 && sp1.allSatisfy { $0.position.x >= 40 && $0.position.x <= 780 } && spKept[0].position.x == sp1[0].position.x,
              "TurtleSim.reconcile spawns deterministically inside safe bounds")
        let dtCapStep = TurtleSim.step(bodies: [TurtleBody(id: "a", position: Vec2(x: 100, y: 100), heading: 0, phase: 0)], speeds: ["a": 100], bounds: ScreenRect(x: 0, y: 0, width: 10_000, height: 400), padding: EdgePadding(left: 0, right: 0, top: 0, bottom: 0), dt: 10, minSeparation: 0)
        check(dtCapStep[0].position.x - 100 <= 100 * TurtleSim.maxDeltaTime + 0.001, "TurtleSim caps deltaTime")

        var paletteDistinct = true
        for i in 0..<ShellPalette.all.count {
            for j in (i + 1)..<ShellPalette.all.count {
                let a = ShellPalette.all[i], b = ShellPalette.all[j]
                if sqrt(pow(a.red - b.red, 2) + pow(a.green - b.green, 2) + pow(a.blue - b.blue, 2)) <= 0.25 {
                    paletteDistinct = false
                }
            }
        }
        check(paletteDistinct && ShellPalette.color(providerID: "grok-bot", providerName: "Grok Bot").red == ShellPalette.grokBot.red && ShellPalette.color(providerID: "custom", providerName: "笔记").green == ShellPalette.generic.green,
              "ShellPalette colors are visually distinct and map providers")

        let plS = QuotaWindow(id: "primary", name: "5小时", remainingPercent: 50, limitWindowSeconds: 18_000)
        let plW = QuotaWindow(id: "secondary", name: "每周", remainingPercent: 80, limitWindowSeconds: 604_800)
        let plAcct = AccountQuota(id: "codex:alice", providerID: "codex", providerName: "Codex", accountLabel: "alice@example.com", windows: [plS, plW], updatedAt: baseTime, source: "oauth")
        var plExhaust = plAcct; plExhaust.windows = [QuotaWindow(id: "primary", name: "5小时", remainingPercent: 0)]
        var plStale = plAcct; plStale.stale = true; plStale.errorMessage = "过期"
        let plOne = TurtlePlanner.specs(accounts: [plAcct], showAllWindows: false, now: baseTime, staleAfter: 600)
        let plAll = TurtlePlanner.specs(accounts: [plAcct], showAllWindows: true, now: baseTime, staleAfter: 600)
        let plSleep = TurtlePlanner.specs(accounts: [plExhaust], showAllWindows: false, now: baseTime, staleAfter: 600)
        let plGrey = TurtlePlanner.specs(accounts: [plStale], showAllWindows: false, now: baseTime, staleAfter: 600)
        check(plOne.count == 1 && plOne[0].title == "Codex · alice" && plOne[0].windowName == "5小时" && plOne[0].remainingPercent == 50 && !plOne[0].tucked && plAll.count == 2 && plSleep[0].tucked && plGrey[0].stale && !plGrey[0].tucked,
              "TurtlePlanner tightest/allWindows/exhausted/stale modes work")

        check(RetryPolicy.delay(attempt: 0, retryAfter: nil) == 1 && RetryPolicy.delay(attempt: 1, retryAfter: nil) == 2 && RetryPolicy.delay(attempt: 2, retryAfter: nil) == 4 && RetryPolicy.delay(attempt: 10, retryAfter: nil) == 30 && RetryPolicy.delay(attempt: 0, retryAfter: 7) == 7 && RetryPolicy.delay(attempt: 0, retryAfter: 120) == 60,
              "RetryPolicy exponential backoff and Retry-After clamping match")

        L10n.setting = .zh
        let fmtNow = Date(timeIntervalSince1970: 1_764_547_200)
        let gmt = TimeZone(secondsFromGMT: 0)!
        check(ChineseFormat.countdown(until: fmtNow.addingTimeInterval(-5), now: fmtNow) == "即将重生"
              && ChineseFormat.countdown(until: fmtNow.addingTimeInterval(30), now: fmtNow) == "不到 1 分钟后重生"
              && ChineseFormat.countdown(until: fmtNow.addingTimeInterval(3 * 3600 + 10 * 60), now: fmtNow) == "3 小时 10 分后重生"
              && ChineseFormat.countdown(until: fmtNow.addingTimeInterval(2 * 86_400), now: fmtNow) == "2 天后重生"
              && ChineseFormat.clock(fmtNow, timeZone: gmt) == "12月1日 00:00"
              && ChineseFormat.age(since: fmtNow.addingTimeInterval(-10), now: fmtNow) == "刚刚"
              && ChineseFormat.age(since: fmtNow.addingTimeInterval(-120), now: fmtNow) == "2 分钟前"
              && ChineseFormat.shortAccount("alice@example.com") == "alice"
              && ChineseFormat.percent(50.4) == "50%"
              && ChineseFormat.usd(10) == "$10.00",
              "ChineseFormat countdown/clock/age/account/percent/usd match")

        let rNow = Date(timeIntervalSince1970: 1_000_000)
        let remWeekly = TurtleSpec(id: "acct|每周", accountID: "acct", providerID: "codex", title: "Codex · alice", windowName: "每周", remainingPercent: 62, resetsAt: rNow.addingTimeInterval(18 * 3600), stale: false, tucked: false, shell: ShellPalette.codex, meter: .percent, credits: nil, limitWindowSeconds: 604_800, accountLabel: "alice")
        let remSoon = ReminderEngine.consider(spec: remWeekly, now: rNow, policy: .default, log: ReminderLog(), notify: true)
        let remUrgentSpec = TurtleSpec(id: "acct|每月", accountID: "acct", providerID: "codex", title: "Codex · alice", windowName: "每月", remainingPercent: 30, resetsAt: rNow.addingTimeInterval(5 * 3600), stale: false, tucked: false, shell: ShellPalette.codex, meter: .percent, credits: nil, limitWindowSeconds: 2_592_000, accountLabel: "alice")
        let remUrgent = ReminderEngine.consider(spec: remUrgentSpec, now: rNow, policy: .default, log: ReminderLog(), notify: true)
        let remSession = TurtleSpec(id: "acct|5小时", accountID: "acct", providerID: "codex", title: "Codex · alice", windowName: "5小时", remainingPercent: 90, resetsAt: rNow.addingTimeInterval(2 * 3600), stale: false, tucked: false, shell: ShellPalette.codex, meter: .percent, credits: nil, limitWindowSeconds: 18_000, accountLabel: "alice")
        var remLog = ReminderLog()
        if let remSoon { remLog.markFired(remSoon.cycleKey) }
        var snoozeLog = ReminderLog()
        let remOther = TurtleSpec(id: "acct|每周", accountID: "acct", providerID: "codex", title: "Codex · alice", windowName: "每周", remainingPercent: 80, resetsAt: rNow.addingTimeInterval(3 * 3600), stale: false, tucked: false, shell: ShellPalette.codex, meter: .percent, credits: nil, limitWindowSeconds: 604_800, accountLabel: "alice")
        snoozeLog.snooze(specID: remOther.id, until: rNow.addingTimeInterval(3600))
        check(ChineseFormat.recoveryCountdown(until: rNow.addingTimeInterval(3 * 3600 + 12 * 60), now: rNow) == "⏳ 3小时12分后重生"
              && ChineseFormat.recoveryCountdown(until: rNow.addingTimeInterval(-5), now: rNow) == "⏳ 即将重生"
              && remSoon?.tier == .soon && remSoon?.message == "快用掉！还剩 62%，18小时后重生"
              && remUrgent?.tier == .urgent && (remUrgent?.message.contains("马上用掉") == true)
              && ReminderEngine.consider(spec: remSession, now: rNow, policy: .default, log: ReminderLog(), notify: true) == nil
              && ReminderEngine.consider(spec: remWeekly, now: rNow, policy: .default, log: remLog, notify: true) == nil
              && ReminderEngine.consider(spec: remOther, now: rNow, policy: .default, log: snoozeLog, notify: false) == nil,
              "ReminderEngine tiers, once-per-cycle firing, and snooze work")

        let jwtSample = makeJWT(["email": "a@b.c", "exp": 1_800_000_000])
        let scrubbed = Redaction.scrub("Authorization: Bearer \(jwtSample) refresh_token=\(jwtSample)&client_secret=GOCSPX-abcdefghijklmnopqrstuv")
        let redReq = HTTPRequest(url: URL(string: "https://example.com")!, headers: ["Authorization": "Bearer secret-token", "Accept": "application/json"])
        let redSec = Secrets(antigravity: [AntigravityCredential(email: "bob@example.com", accessToken: "access-secret-value", refreshToken: "refresh-secret-value", clientID: "client", clientSecret: "GOCSPX-supersecretvalue")], antigravityClientSecret: "GOCSPX-supersecretvalue", grokBearers: [GrokBearer(label: "me", token: "grok-token-value")], xai: [XAIAccount(label: "team", teamID: "team-1", apiKey: "xai-management-key")])
        let secClean = [String(describing: redSec), String(reflecting: redSec)].allSatisfy {
            !$0.contains("access-secret-value") && !$0.contains("refresh-secret-value") && !$0.contains("GOCSPX-supersecretvalue") && !$0.contains("grok-token-value") && !$0.contains("xai-management-key") && $0.contains("bob@example.com")
        }
        check(!scrubbed.contains("GOCSPX-abcdefghijklmnopqrstuv") && !scrubbed.contains(jwtSample) && (scrubbed.contains("[redacted]") || scrubbed.contains("[jwt]") || scrubbed.contains("[oauth-secret]")) && !redReq.description.contains("secret-token") && redReq.description.contains("application/json") && secClean,
              "Redaction & CustomDebugStringConvertible scrub all tokens/secrets")

        let proxy = ProxyConfig.parse("http://127.0.0.1:7897")
        check(proxy?.host == "127.0.0.1" && proxy?.port == 7897 && proxy?.kind == .http
              && (proxy?.sessionDictionary["HTTPSProxy"] as? String) == "127.0.0.1"
              && (proxy?.sessionDictionary["HTTPSPort"] as? Int) == 7897
              && ProxyConfig.parse("") == nil && ProxyConfig.parse("not a proxy") == nil
              && ProxyConfig.parse("socks5://127.0.0.1:7891")?.kind == .socks5
              && ProxyConfig.bypassesProxy(host: "127.0.0.1") && !ProxyConfig.bypassesProxy(host: "chatgpt.com")
              && proxyEnvironment(from: "http://127.0.0.1:7897")["HTTPS_PROXY"] == "http://127.0.0.1:7897",
              "ProxyConfig parsing and bypass rules match")

        let jObj = (try? JSONSerialization.jsonObject(with: Data(#"{"n":50,"flag":true,"s":"12.5"}"#.utf8)) as? [String: Any]) ?? [:]
        check(JSONValue.double(jObj["n"]) == 50 && JSONValue.double(jObj["flag"]) == nil && JSONValue.double(jObj["s"]) == 12.5 && JSONValue.bool(jObj["flag"]) == true,
              "JSONValue ignores booleans when reading numbers")

        let f0 = TurtleFacing.resolve(current: nil, heading: 0.1, now: baseTime)
        let fVert = TurtleFacing.resolve(current: f0, heading: .pi / 2 + 0.05, now: baseTime.addingTimeInterval(0.05))
        let fRapid = TurtleFacing.resolve(current: f0, heading: .pi, now: baseTime.addingTimeInterval(0.2))
        let fAfter = TurtleFacing.resolve(current: f0, heading: .pi, now: baseTime.addingTimeInterval(0.6))
        let fForced = TurtleFacing.resolve(current: fAfter, heading: .pi, now: baseTime.addingTimeInterval(0.7), forcedLeft: false)
        let wallBody = TurtleBody(id: "w1", position: Vec2(x: 70, y: 200), heading: 0.2, phase: 0)
        let steppedWall = TurtleSim.step(bodies: [wallBody], speeds: ["w1": 50], bounds: ScreenRect(x: 0, y: 0, width: 1000, height: 800), padding: EdgePadding(left: 70, right: 70, top: 150, bottom: 46), dt: 0.1)
        check(!f0.facingLeft && !fVert.facingLeft && !fRapid.facingLeft && fAfter.facingLeft && !fForced.facingLeft && cos(steppedWall[0].heading) > 0,
              "TurtleFacing dead-zone/cooldown and TurtleSim wall bounce prevent head flipping")

        // MARK: - 9. ConfigStore & Async Provider Tests (migrated from QuotaTurtlesCoreTests)
        do {
            try await withTempFiles { files in
                let store = ConfigStore(files: files)
                var cfg = AppConfig.default
                cfg.proxyURL = "http://127.0.0.1:7897"
                cfg.refreshIntervalSeconds = 5
                cfg.codexExtraHomes = ["~/.codex_alt"]
                try store.saveConfig(cfg)
                let loaded = store.loadConfig().value
                let cfgMode = files.posixPermissions(AppPaths.configFile(home: files.homeDirectory())) ?? 0
                var sec = Secrets.empty
                sec.xai = [XAIAccount(label: "t", teamID: "team", apiKey: "xai-management-key")]
                try store.saveSecrets(sec)
                let secMode = files.posixPermissions(AppPaths.secretsFile(home: files.homeDirectory())) ?? 0
                let rawCfg = String(data: try files.read(AppPaths.configFile(home: files.homeDirectory())), encoding: .utf8) ?? ""
                check(loaded.refreshIntervalSeconds == 15 && loaded.proxyURL == "http://127.0.0.1:7897" && loaded.codexExtraHomes == ["~/.codex_alt"] && (cfgMode & 0o777) == 0o600 && (secMode & 0o777) == 0o600 && store.loadSecrets().value.xai.first?.teamID == "team" && !rawCfg.contains("xai-management-key"),
                      "ConfigStore round-trips config/secrets with 0o600 permissions")

                let badURL = AppPaths.configFile(home: files.homeDirectory())
                try files.write(Data("not-json".utf8), to: badURL)
                let badOutcome = store.loadConfig()
                check(badOutcome.value.refreshIntervalSeconds == 60 && badOutcome.warning != nil && files.exists(badURL.appendingPathExtension("bad")),
                      "ConfigStore backs up corrupt config and falls back cleanly")
            }

            let toml = """
            # chatgpt_base_url = "https://evil.example"
            chatgpt_base_url = "https://chatgpt.com/backend-api" # keep
              # chatgpt_base_url = "https://also-evil.example"
            """
            let toml2 = "chatgpt_base_url = \"https://chatgpt.com/backend-api\"\nchatgpt_base_url = \"https://chatgpt.com/backend-api/custom\"\n"
            check(CodexEndpoint.chatgptBaseURL(toml: toml) == "https://chatgpt.com/backend-api"
                  && CodexEndpoint.usageURL(base: CodexEndpoint.chatgptBaseURL(toml: toml))?.absoluteString == "https://chatgpt.com/backend-api/wham/usage"
                  && CodexEndpoint.usageURL(base: "https://example.com")?.absoluteString == "https://example.com/api/codex/usage"
                  && CodexEndpoint.chatgptBaseURL(toml: toml2) == "https://chatgpt.com/backend-api/custom",
                  "CodexEndpoint ignores comments and builds usage URLs")

            try await withTempFiles { files in
                let now = Date(timeIntervalSince1970: 1_700_000_000)
                let tPrimary = makeJWT(["email": "alice@example.com", "exp": 1_800_000_000, "https://api.openai.com/auth": ["chatgpt_account_id": "acct-1", "chatgpt_plan_type": "pro"]])
                let tAlt = makeJWT(["email": "bob@example.com", "exp": 1_800_000_000, "https://api.openai.com/auth": ["chatgpt_account_id": "acct-2", "chatgpt_plan_type": "plus"]])
                try writeFile(files, ".codex/auth.json", jsonData(["tokens": ["access_token": tPrimary, "refresh_token": "do-not-use", "account_id": "acct-1"], "last_refresh": "2026-01-01T00:00:00Z"]))
                try writeFile(files, ".codex_alt/auth.json", jsonData(["tokens": ["access_token": tAlt, "refresh_token": "do-not-use", "account_id": "acct-2"], "last_refresh": "2026-01-01T00:00:00Z"]))
                try writeFile(files, ".not-codex/auth.json", jsonData(["tokens": ["access_token": tPrimary, "account_id": "acct-1"]]))
                try writeFile(files, ".codex/config.toml", Data("chatgpt_base_url = \"https://chatgpt.com/backend-api\"\n".utf8))
                let before = try files.read(files.homeDirectory().appendingPathComponent(".codex/auth.json"))
                let reqValid = Box(true)
                let transport = ScriptedTransport { req in
                    if req.url.absoluteString != "https://chatgpt.com/backend-api/wham/usage"
                        || req.headers["User-Agent"] != "codex-cli"
                        || req.headers["Authorization"]?.hasPrefix("Bearer ") != true
                        || req.url.absoluteString.contains("oauth/token") {
                        reqValid.value = false
                    }
                    let acct = req.headers["ChatGPT-Account-Id"]
                    return httpJSON([
                        "plan_type": acct == "acct-1" ? "pro" : "plus",
                        "email": acct == "acct-1" ? "alice@example.com" : "bob@example.com",
                        "rate_limit": [
                            "primary_window": ["used_percent": 50, "reset_at": 1_765_000_000, "limit_window_seconds": 18_000],
                            "secondary_window": ["used_percent": 20, "reset_at": 1_765_400_000, "limit_window_seconds": 604_800],
                        ],
                        "credits": ["has_credits": true, "unlimited": false, "balance": 150],
                        "additional_rate_limits": [["name": "gpt-5.3-codex-spark", "primary_window": ["used_percent": 5, "reset_at": 1_765_000_000, "limit_window_seconds": 18_000]]],
                    ])
                }
                let res = await CodexProvider().fetch(context(files: files, transport: transport, now: now))
                let primaryAcct = res.accounts.first { $0.origin.hasSuffix("/.codex") }
                let altAcct = res.accounts.first { $0.origin.hasSuffix("/.codex_alt") }
                let after = try files.read(files.homeDirectory().appendingPathComponent(".codex/auth.json"))
                check(reqValid.value && res.accounts.count == 2 && primaryAcct?.id != altAcct?.id
                      && primaryAcct?.accountLabel == "alice@example.com" && altAcct?.accountLabel == "bob@example.com"
                      && primaryAcct?.plan == "pro" && primaryAcct?.windows.map(\.name).sorted() == ["5小时", "gpt-5.3-codex-spark · 5小时", "每周"]
                      && primaryAcct?.windows.first(where: { $0.id == "primary" })?.remainingPercent == 50
                      && primaryAcct?.creditsBalance == 150
                      && after == before && !transport.requests.contains { $0.url.absoluteString.contains("oauth") },
                      "CodexProvider parses multi-home accounts without touching auth.json or refreshing tokens")
            }

            try await withTempFiles { files in
                let expToken = makeJWT(["email": "a@b.c", "exp": 1_600_000_000])
                try writeFile(files, ".codex/auth.json", jsonData(["tokens": ["access_token": expToken, "account_id": "a"]]))
                let t = ScriptedTransport { _ in httpJSON([:]) }
                let res = await CodexProvider().fetch(context(files: files, transport: t, now: Date(timeIntervalSince1970: 1_700_000_000)))
                check(t.requests.isEmpty && res.accounts.first?.stale == true && res.accounts.first?.errorMessage?.contains("codex") == true,
                      "CodexProvider skips network for expired tokens")
            }

            let ccSummary = jsonData(["response": ["groups": [
                ["displayName": "Gemini Models", "buckets": [
                    ["bucketId": "gemini-weekly", "displayName": "Weekly Limit", "window": "weekly", "remainingFraction": 0.958, "resetTime": "2026-07-30T12:05:10Z"],
                    ["bucketId": "gemini-5h", "displayName": "Five Hour Limit", "window": "5h", "remainingFraction": 0.749, "resetTime": "2026-07-23T17:05:10Z"],
                ]],
                ["displayName": "Claude and GPT models", "buckets": [
                    ["bucketId": "3p-weekly", "displayName": "Weekly Limit", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-07-30T16:18:48Z"],
                    ["bucketId": "3p-5h", "displayName": "Five Hour Limit", "window": "5h", "remainingFraction": 1, "resetTime": "2026-07-23T21:18:48Z"],
                ]],
            ]]])
            let ccParsed = CloudCode.parseQuota(ccSummary, now: Date(timeIntervalSince1970: 1_784_000_000), grouping: .antigravityPools, trustUngroupedFractions: true)
            let gemWeekly = ccParsed.windows.first { $0.name == "Gemini · 每周" }?.remainingPercent ?? 0
            let fullModelsData = jsonData(["models": ["gemini-2.5-pro": ["quotaInfo": ["remainingFraction": 1]], "gemini-2.5-flash": ["quotaInfo": ["remainingFraction": 1]]]])
            let fullUntrusted = CloudCode.parseQuota(fullModelsData, now: Date(), grouping: .antigravityPools, trustUngroupedFractions: false)
            let fullTrusted = CloudCode.parseQuota(fullModelsData, now: Date(), grouping: .geminiTiers, trustUngroupedFractions: true)
            let depProf = CloudCode.parseLoadCodeAssist(jsonData(["ineligibleTiers": [["reasonCode": "UNSUPPORTED_CLIENT", "reason": "migrate to Antigravity"]]]))
            let paidProf = CloudCode.parseLoadCodeAssist(jsonData(["paidTier": ["name": "Standard"], "ineligibleTiers": [["reasonCode": "UNSUPPORTED_CLIENT"]]]))
            check(ccParsed.measured && ccParsed.windows.count == 4 && abs(gemWeekly - 95.8) < 0.01 && !fullUntrusted.measured && fullTrusted.measured && depProf.consumerDeprecated && !paidProf.consumerDeprecated,
                  "CloudCode parses Antigravity pools, Gemini tiers, and migration signal")

            try await withTempFiles { files in
                let now = Date(timeIntervalSince1970: 1_784_000_000)
                let summary: [String: Any] = ["response": ["groups": [["displayName": "Gemini Models", "buckets": [["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.5, "resetTime": "2026-07-23T17:05:10Z"]]]]]]
                let transport = ScriptedTransport { req in
                    let url = req.url.absoluteString
                    if url.contains("oauth2.googleapis.com/token") { return httpJSON(["access_token": "new-access", "expires_in": 3600, "refresh_token": "new-refresh"]) }
                    if url.contains("loadCodeAssist") { return httpJSON(["cloudaicompanionProject": "proj-1", "paidTier": ["name": "AI Pro"]]) }
                    if url.contains("retrieveUserQuotaSummary") { return httpJSON(summary) }
                    return httpJSON([:], status: 404)
                }
                let secret = AntigravityCredential(email: "bob@example.com", accessToken: "old-access", refreshToken: "old-refresh", expiresAt: now.addingTimeInterval(-10), clientID: "client-id", clientSecret: "client-secret")
                let res = await AntigravityProvider().fetch(context(files: files, transport: transport, secrets: Secrets(antigravity: [secret]), now: now))
                let acct = res.accounts.first { $0.accountLabel == "bob@example.com" }
                let updated = res.refreshedAntigravity.first
                check(acct?.plan == "AI Pro" && acct?.stale == false && acct?.windows.first?.remainingPercent == 50 && updated?.accessToken == "new-access" && updated?.projectID == "proj-1" && !String(reflecting: res.refreshedAntigravity).contains("new-access"),
                      "AntigravityProvider refreshes expired OAuth token and parses summary without leaking tokens")
            }

            let lsText = "  42 /Applications/Antigravity.app/Contents/MacOS/language_server_macos_arm --app_data_dir antigravity --csrf_token csrf123 --extension_server_port 53111\n  99 /opt/homebrew/bin/agy\n"
            let servers = parseProcessList(lsText)
            let ports = parseLsofListenPorts("agy 99 user 12u IPv4 0x0 0t0 TCP 127.0.0.1:53112 (LISTEN)\n")
            let cid = "123456789012-abcdefghijklmnop.apps.googleusercontent.com"
            let csec = "GOCSPX-abcdefghijklmnopqrstuvwx"
            var blob = Data("noise".utf8); blob.append(Data(cid.utf8)); blob.append(Data(repeating: 0, count: 80)); blob.append(Data(csec.utf8))
            let foundOAuth = OAuthClientScanner.find(in: blob)
            let authURL = GoogleOAuth.authorizationURL(clientID: cid, redirect: "http://127.0.0.1:9/callback", state: "abc", challenge: "xyz")
            let form = String(data: GoogleOAuth.tokenForm(clientID: "id", clientSecret: "sec+ret", code: "code", redirect: "http://127.0.0.1/cb", verifier: "ver"), encoding: .utf8) ?? ""
            check(servers.map(\.kind) == ["app", "cli"] && servers[0].csrf == "csrf123" && servers[0].httpPort == 53111 && ports == [53112]
                  && foundOAuth?.clientID == cid && foundOAuth?.clientSecret == csec && !String(reflecting: foundOAuth as Any).contains(csec)
                  && authURL?.absoluteString.contains("select_account") == true && form.contains("sec%2Bret") && !form.contains("sec+ret"),
                  "Antigravity process discovery, OAuthClientScanner, and GoogleOAuth URL/form encoding work")

            try await withTempFiles { files in
                let now = Date(timeIntervalSince1970: 1_800_000_000)
                let tok = makeJWT(["email": "person@example.com", "exp": 1_900_000_000])
                try writeFile(files, ".gemini/oauth_creds.json", jsonData(["access_token": tok, "refresh_token": "should-not-send", "id_token": makeJWT(["email": "person@example.com"]), "expiry_date": 1_900_000_000_000]))
                let t = ScriptedTransport { req in
                    if req.url.absoluteString.contains("loadCodeAssist") { return httpJSON(["ineligibleTiers": [["reasonCode": "UNSUPPORTED_CLIENT"]]]) }
                    return httpJSON([:])
                }
                let res = await GeminiProvider().fetch(context(files: files, transport: t, now: now))
                check(res.accounts.first?.errorMessage?.contains("Antigravity") == true && t.requests.count == 1 && !t.requests.contains { $0.url.absoluteString.contains("oauth2.googleapis.com/token") },
                      "GeminiProvider reports deprecated consumer tier without refreshing token")
            }

            try await withTempFiles { files in
                let res = await GeminiProvider().fetch(context(files: files))
                check(res.error?.contains("Antigravity") == true, "GeminiProvider reports helpful missing credentials hint")
            }

            try await withTempFiles { files in
                let now = Date(timeIntervalSince1970: 1_796_000_000)
                try writeFile(files, ".grok/auth.json", jsonData(["https://auth.x.ai::default": ["key": "grok-live-token", "refresh_token": "do-not-send", "expires_at": "2026-12-20T00:00:00Z", "email": "ada@example.com", "team_id": "team"]]))
                let t = ScriptedTransport { req in
                    if req.url.absoluteString.contains("/v1/settings") { return httpJSON(["subscription_tier_display": "SuperGrok"]) }
                    return httpJSON(["config": ["creditUsagePercent": 12.5, "currentPeriod": ["start": "2026-12-01T00:00:00Z", "end": "2026-12-08T00:00:00Z"], "prepaidBalance": ["val": 1446], "productUsage": [["product": "GrokBuild", "usagePercent": 1.0]]]])
                }
                let res = await GrokProvider().fetch(context(files: files, transport: t, now: now))
                let acct = res.accounts.first
                check(acct?.accountLabel == "ada@example.com" && acct?.plan == "SuperGrok" && acct?.windows.first?.name == "每周"
                      && abs((acct?.windows.first?.remainingPercent ?? 0) - 87.5) < 0.01 && abs((acct?.creditsBalance ?? 0) - 14.46) < 0.001
                      && acct?.details.contains { $0.label == "GrokBuild" } == true,
                      "GrokProvider parses SuperGrok weekly credits and prepaid balance")
            }

            try await withTempFiles { files in
                let secrets = Secrets(xai: [XAIAccount(label: "lab", teamID: "team-1", apiKey: "xai-key")])
                let t = ScriptedTransport { req in
                    if req.url.absoluteString.hasSuffix("/prepaid/balance") { return httpJSON(["total": ["val": "-2500"], "changes": []]) }
                    if req.url.absoluteString.hasSuffix("/invoice/preview") { return httpJSON(["coreInvoice": ["amountAfterVat": "1000"]]) }
                    return httpJSON([:], status: 404)
                }
                var cfg = AppConfig.default; cfg.xaiFullScaleUSD = 20
                let res = await XAIProvider().fetch(context(files: files, transport: t, config: cfg, secrets: secrets))
                let w = res.accounts.first?.windows.first
                check(w?.meter == .usd && abs((w?.credits ?? 0) - 15) < 0.001 && abs((w?.remainingPercent ?? 0) - 75) < 0.001
                      && XAIParser.balanceDollars(from: jsonData(["total": ["val": "-1000"]])) == 10,
                      "XAIProvider handles inverted prepaid cents and invoice subtraction")
            }

            try await withTempFiles { files in
                let created = try ManualJSON.installTemplateIfNeeded(files: files)
                let existsCreated = files.exists(created)
                try files.write(Data("{\"provider\":\"changed\"}".utf8), to: created)
                _ = try ManualJSON.installTemplateIfNeeded(files: files)
                let kept = String(data: try files.read(created), encoding: .utf8)
                let healthy = "{\"provider\":\"Grok Bot\",\"providerId\":\"grok-bot\",\"account\":\"desk\",\"windows\":[{\"name\":\"每周\",\"remainingPercent\":40,\"resetsAt\":\"2026-12-08T00:00:00Z\"}],\"updatedAt\":\"2026-12-01T00:00:00Z\"}"
                try writeFile(files, "Library/Application Support/QuotaTurtles/manual/bot.json", Data(healthy.utf8))
                try writeFile(files, "Library/Application Support/QuotaTurtles/manual/broken.json", Data("[]".utf8))
                let now = Date(timeIntervalSince1970: 1_796_000_000)
                let res = await ManualJSONProvider().fetch(context(files: files, now: now))
                let waiting = ManualJSON.account(from: Data(ManualJSON.grokBotTemplate.utf8), filename: "grok-bot.json", now: now, staleAfter: 3600)
                check(existsCreated && kept == "{\"provider\":\"changed\"}"
                      && res.accounts.contains { $0.providerName == "Grok Bot" && $0.windows.first?.remainingPercent == 40 && $0.stale == false }
                      && res.accounts.contains { $0.stale && ($0.errorMessage?.contains("无法解析") == true || $0.errorMessage?.contains("没有") == true) }
                      && !waiting.stale && waiting.origin == "unconfigured:grok-bot.json" && waiting.providerID == "grok-bot",
                      "ManualJSON installs/preserves template and parses healthy/broken files")
            }

            try await withTempFiles { files in
                let bin = files.homeDirectory().appendingPathComponent(".local/bin/codexbar")
                try files.write(Data([0x00]), to: bin)
                try files.setPOSIXPermissions(bin, 0o755)
                let payload = "{\"provider\":\"codex\",\"account\":\"alice@example.com\",\"usage\":{\"primary\":{\"usedPercent\":28,\"windowMinutes\":300,\"resetsAt\":\"2026-12-04T19:15:00Z\"},\"secondary\":{\"usedPercent\":59,\"windowMinutes\":10080,\"resetsAt\":\"2026-12-05T17:00:00Z\"},\"tertiary\":null,\"accountEmail\":\"alice@example.com\",\"updatedAt\":\"2026-12-04T18:10:22Z\"},\"credits\":{\"remaining\":112.4}}"
                let cmds = ScriptedCommands { exe, args in
                    if exe.hasSuffix("codexbar") && args == ["usage", "--json", "--provider", "codex", "--all-accounts"] {
                        return CommandResult(exitCode: 0, stdout: Data(payload.utf8), stderr: Data(), timedOut: false)
                    }
                    return CommandResult(exitCode: 1, stdout: Data(), stderr: Data(), timedOut: false)
                }
                var cfg = AppConfig.default; cfg.useCodexBarFallback = true
                let service = QuotaService(providers: [CodexProvider()], fallback: CodexBarCLIProvider())
                let report = await service.refresh(context(files: files, commands: cmds, config: cfg, now: Date(timeIntervalSince1970: 1_780_000_000)))
                let acct = report.accounts.first { $0.source == "codexbar" }

                cfg.useCodexBarFallback = false
                let calls = Box(0)
                let quiet = ScriptedCommands { _, _ in calls.value += 1; return CommandResult(exitCode: 0, stdout: Data(payload.utf8), stderr: Data(), timedOut: false) }
                _ = await service.refresh(context(files: files, commands: quiet, config: cfg))
                check(acct?.windows.first(where: { $0.id == "primary" })?.remainingPercent == 72 && acct?.windows.first(where: { $0.id == "primary" })?.name == "5小时" && acct?.creditsBalance == 112.4 && calls.value == 0,
                      "CodexBarCLIProvider opt-in fallback and disable guard work")
            }

            let counter = Box(0)
            let retryTransport = ScriptedTransport { _ in
                counter.value += 1
                if counter.value < 3 {
                    return HTTPResponse(statusCode: 429, headers: ["Retry-After": "9"], body: Data())
                }
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("ok".utf8))
            }
            let retryRes = try await performHTTP(HTTPRequest(url: URL(string: "https://example.com")!), transport: retryTransport, sleeper: ImmediateSleeper(), maxAttempts: 4)
            let runner = ProcessCommandRunner()
            let echoRes = await runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: 5, workingDirectory: nil)
            let sleepRes = await runner.run(executable: "/bin/sleep", arguments: ["5"], environment: [:], timeout: 0.3, workingDirectory: nil)
            check(retryRes.statusCode == 200 && retryTransport.requests.count == 3
                  && HTTPResponse(statusCode: 429, headers: ["Retry-After": "9"], body: Data()).retryAfterSeconds == 9
                  && echoRes.exitCode == 0 && echoRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "hello" && sleepRes.timedOut,
                  "performHTTP retries 429 and ProcessCommandRunner handles echo & timeout")
        } catch {
            check(false, "Async self-test suite threw unexpected error: \(error)")
        }

        // MARK: - 10. L10n English coverage & no forbidden reset/restore wording
        L10n.setting = .en
        let phrases = ["轻度工作", "认真干活", "猛猛干活", "多只一起干活时排成小队前进", "锁屏显示", "安装并打开屏保设置…", "演示互动协作", "演示猛猛干活", "找伙伴打招呼", "状态：闲置", "状态：💤 睡觉中", "交给你了！", "收到，全力冲刺！🔥", "搞定啦，全部通过！", "太棒了！击掌🙌", "当前用量", "AI 点数", "点此授权读取余量", "打开 Gemini 用量页同步", "授权辅助功能以读取 Gemini 用量…", "立即读取 Gemini 用量页", "打开 Gemini App", "授权辅助功能…", "立即读取", "Gemini App 辅助功能读取：已关闭", "Gemini App 辅助功能读取：未授权", "在访达中定位 QuotaTurtles.app（便于拖入辅助功能）", "隐藏 Gemini App 乌龟", "定位应用", "使用中", "当前模型", "当前使用模型", "不适用（周额度已用完）", "Claude/GPT · 5小时", "✦ 当前使用模型：Gemini 4 Neon（Gemini）", "来源", "Grok Bot App 本地缓存"]
        let allTranslated = (phrases + ["居家干活", "状态：🏠 居家干活 · 认真干活"]).allSatisfy { out in
            let rendered = L10n.render(out)
            let hasCJK = rendered.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            return !hasCJK && !rendered.isEmpty
        }
        let countdownEn = ChineseFormat.countdown(until: baseTime.addingTimeInterval(7200), now: baseTime)
        L10n.setting = .zh
        let countdownZh = ChineseFormat.countdown(until: baseTime.addingTimeInterval(7200), now: baseTime)
        L10n.setting = savedLanguage
        check(allTranslated, "L10n translates all new Chinese UI strings cleanly into English")
        check(countdownEn == "Respawns in 2h" && countdownZh == "2 小时后重生", "Countdown uses Respawns in / 后重生 strictly")

        print("Self-test summary: \(passed) passed, \(failed) failed")
        return failed == 0
    }
}
#endif
