#if canImport(AppKit)
import Foundation
import Darwin
import QuotaTurtlesCore

enum ActivitySelfTests {
    static func run(check: (Bool, String) -> Void) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = "codex:first@example.test:first"
        let second = "codex:second@example.test:second"
        let pids = [40: first, 50: second]
        let rows = [
            ProcCPUSample(pid: 40, ppid: 1, cpu: 4, command: "/usr/local/bin/codex"),
            ProcCPUSample(pid: 41, ppid: 40, cpu: 37, command: "/usr/bin/swift-frontend"),
            ProcCPUSample(pid: 41, ppid: 40, cpu: 39, command: "/usr/bin/swift-frontend"),
            ProcCPUSample(pid: 50, ppid: 1, cpu: 18, command: "/usr/local/bin/codex"),
            ProcCPUSample(pid: 60, ppid: 1, cpu: 92, command: "/usr/local/bin/codex"),
        ]
        let loads = ProcessLoadAnalyzer.analyze(rows) { _, pid in pids[pid] }
        check(loads[first]?.cpuPercent == 43 && loads[second]?.cpuPercent == 18 && loads.count == 2,
              "Process CPU tracks each agent's descendants, deduplicates PIDs and drops ambiguous loads")
        check(ActivitySignal.accountID(in: [first, second]) == nil && ActivitySignal.accountID(in: [first]) == first,
              "Unattributed CPU can target a sole account only")
        let agy = ProcSnapshot(pid: 30, ppid: 1, tty: "??", command: "/usr/local/bin/agy")
        let codex = ProcSnapshot(pid: 40, ppid: 30, tty: "??", command: "/usr/local/bin/codex")
        check(ProcessTree.delegations([agy, codex, codex]).map(\.workerPID) == [40],
              "Duplicate process rows emit one delegation")

        let backgroundCommands = [
            "/usr/bin/python3 /example/.gemini/mcp/worker.py",
            "/bin/zsh -lc 'inspect gemini and codex'",
            "/usr/bin/python3 /example/.claude/mcp/worker.py",
            "/usr/bin/python3 /example/.cursor/mcp/worker.py",
            "/usr/bin/python3 /example/.grok/mcp/worker.py",
            "/usr/bin/python3 /example/antigravity/mcp/worker.py",
            "/opt/homebrew/bin/node -e 'check gemini status'",
        ]
        check(backgroundCommands.allSatisfy { ProcessTree.provider(of: $0) == nil },
              "Provider identity ignores application names in shell and MCP worker arguments")

        let helper = ProcSnapshot(pid: 51, ppid: agy.pid, tty: "??", command: backgroundCommands[0])
        let geminiCLI = ProcSnapshot(pid: 52, ppid: agy.pid, tty: "??", command: "/opt/homebrew/bin/node /opt/homebrew/bin/gemini")
        let guiLaunch = ProcSnapshot(pid: 53, ppid: codex.pid, tty: "??", command: "/Applications/Gemini.app/Contents/MacOS/Gemini")
        let agyQuota = ProcSnapshot(pid: 54, ppid: geminiCLI.pid, tty: "??", command: "/opt/homebrew/bin/agy -p /usage --output-format json")
        let actualGeminiWork = ProcessTree.delegations([agy, codex, helper, geminiCLI, guiLaunch, agyQuota])
        check(actualGeminiWork.filter { $0.fromProvider == "gemini" || $0.toProvider == "gemini" }.map(\.workerPID) == [52],
              "Only a genuine Gemini CLI worker emits a delegation, excluding MCP, GUI launch and quota probes")
        let helperLoad = ProcessLoadAnalyzer.analyze([
            ProcCPUSample(pid: 51, ppid: 1, cpu: 80, command: backgroundCommands[0]),
            ProcCPUSample(pid: 52, ppid: 1, cpu: 22, command: geminiCLI.command),
        ])
        check(helperLoad["gemini"]?.cpuPercent == 22,
              "A Python MCP helper does not inflate real Gemini CLI CPU")

        let requestedWork = ProcSnapshot(pid: 55, ppid: codex.pid, tty: "??",
                                         command: "/usr/local/bin/gemini -p fix QuotaTurtles and CodexBar --type=utility")
        check(ProcessTree.delegations([codex, requestedWork]).map(\.workerPID) == [55],
              "Application names and helper flags in a real prompt do not suppress CLI delegation")
        let requestedLoad = ProcessLoadAnalyzer.analyze([
            ProcCPUSample(pid: 55, ppid: codex.pid, cpu: 18, command: requestedWork.command),
        ])
        check(requestedLoad["gemini"]?.cpuPercent == 18,
              "Application names and helper flags in a real prompt do not suppress CLI CPU")

        let verifiedPrograms: [(String, String?, String)] = [
            ("/Applications/Codex.app/Contents/Resources/codex", nil, "codex"),
            ("/opt/homebrew/bin/agy --headless", nil, "antigravity"),
            ("/usr/local/bin/node /opt/homebrew/bin/gemini", nil, "gemini"),
            ("/usr/local/bin/node /tools/node_modules/@anthropic-ai/claude-code/cli.js", nil, "claude"),
            ("/Users/example/.local/bin/claude", "/Users/example/.local/share/claude/versions/2.1.81", "claude"),
            ("/usr/local/bin/node --no-warnings /tools/node_modules/@google/gemini-cli/bundle/gemini.js", nil, "gemini"),
            ("/usr/local/bin/cursor-agent", nil, "cursor"),
            ("/usr/local/bin/grok", nil, "grok"),
            ("Grok Bot", "/Applications/Grok Bot.app/Contents/MacOS/Grok Bot", "grok-bot"),
        ]
        check(verifiedPrograms.allSatisfy { ProcessTree.provider(of: $0.0, executablePath: $0.1) == $0.2 },
              "Native agents and known CLI entry points keep their provider identities")
        let desktopID = "gemini:app"
        let cliID = "gemini:cli@example.test"
        let geminiDesktop = ProcessTree.isGeminiDesktop(
            "Gemini", executablePath: "/Applications/AI Tools/Gemini.app/Contents/MacOS/Gemini"
        )
        check(EventCenter.geminiActivityAccountID(isDesktop: geminiDesktop, visible: [desktopID, cliID]) == desktopID
              && EventCenter.geminiActivityAccountID(isDesktop: true, visible: [cliID]) == nil
              && EventCenter.geminiActivityAccountID(isDesktop: false, visible: [desktopID]) == nil
              && EventCenter.geminiActivityAccountID(isDesktop: false, visible: [desktopID, cliID]) == cliID,
              "Gemini CLI activity cannot be attributed to the desktop app or vice versa")

        let workingLine = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
        let doneLine = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
        let tokensLine = #"{"type":"event_msg","payload":{"type":"token_count"}}"#
        let turn = CodexRollout.parse(jsonl: workingLine, fallbackSessionID: "long")
        let completed = CodexRollout.parse(jsonl: [workingLine, doneLine, tokensLine].joined(separator: "\n"))
        let resumed = CodexRollout.parse(jsonl: [doneLine, tokensLine, workingLine].joined(separator: "\n"))
        check(completed?.phase == .done && resumed?.phase == .working,
              "Codex completion stays terminal until a subsequent explicit start")
        check(turn?.isCurrentlyWorking(ageSeconds: 7_200, isOpen: true) == true
              && turn?.isCurrentlyWorking(ageSeconds: 7_200, isOpen: false) == false
              && completed?.isCurrentlyWorking(ageSeconds: 0, isOpen: true) == false,
              "Open Codex rollout stays working through a quiet two-hour task and honors terminal events")
        let privateLine = #"{"type":"event_msg","payload":{"type":"user_message","message":"example prompt"}}"#
        check(CodexRollout.parse(jsonl: privateLine, includePrompt: false)?.prompt == "长任务进行中",
              "Background rollout phase detection keeps task text generic")
        check(quietRolloutRemainsAttached(now: now, turn: workingLine, largeRecord: false),
              "macOS finds a quiet two-hour rollout in a discovered Codex home and deduplicates alias roots")
        check(quietRolloutRemainsAttached(now: now, turn: workingLine, largeRecord: true),
              "A large tool record does not hide the preceding lifecycle of an open Codex rollout")
        check(activityCacheTracksFileChanges(now: now),
              "Activity cache reuses an unchanged read and invalidates a same-size replacement with the same mtime")
        let local = "antigravity:local@example.test"
        let oauth = "antigravity:oauth@example.test"
        check(EventCenter.localAntigravityActivityAccountID(identified: nil, visible: [oauth]) == nil
              && EventCenter.localAntigravityActivityAccountID(identified: local, visible: [oauth]) == nil
              && EventCenter.localAntigravityActivityAccountID(identified: local, visible: [local, oauth]) == local,
              "Antigravity local activity never falls back to the only visible OAuth account")

        let agyRunning = #"{"source":"MODEL","status":"RUNNING","step_index":30}"#
        let agyFinished = #"{"source":"MODEL","status":"DONE","step_index":30}"#
        let agyOld = #"{"source":"MODEL","status":"RUNNING","step_index":29}"#
        let antigravityStart = now.addingTimeInterval(-10_800)
        let modified = now.addingTimeInterval(-7_200)
        check(AntigravityActivity.hasRunningStep(in: agyRunning, modifiedAt: modified, processStartedAt: antigravityStart)
              && !AntigravityActivity.hasRunningStep(in: agyRunning, modifiedAt: modified, processStartedAt: now)
              && !AntigravityActivity.hasRunningStep(in: agyRunning, modifiedAt: modified, processStartedAt: nil),
              "Antigravity keeps a quiet running step active while its daemon is alive")
        check(!AntigravityActivity.hasRunningStep(in: [agyRunning, agyFinished, agyOld].joined(separator: "\n"),
                                                  modifiedAt: modified, processStartedAt: antigravityStart),
              "Antigravity ignores a superseded running step after the latest step finishes")

        var tracker = ActivityTracker()
        let concurrent = tracker.update(signals: [
            first: ActivitySignal(sessionPhase: turn?.phase),
            second: ActivitySignal(sessionPhase: completed?.phase),
        ], now: now)
        check(concurrent[first]?.isWorking == true && concurrent[second] == nil,
              "A newer terminal turn in another account leaves the older active account working")

        check(!TurtleSleepPolicy.isAsleep(isWorking: true, manuallyInNest: true, idleSeconds: 7_200, idleThreshold: 180)
              && TurtleSleepPolicy.isAsleep(isWorking: false, manuallyInNest: true, idleSeconds: 0, idleThreshold: 180)
              && !TurtleSleepPolicy.isAsleep(isWorking: false, manuallyInNest: false, idleSeconds: 30, idleThreshold: 180)
              && TurtleSleepPolicy.isAsleep(isWorking: false, manuallyInNest: false, idleSeconds: 181, idleThreshold: 180),
              "Working turtles stay awake and only idle turtles sleep in the nest or after the idle threshold")
        check(TurtleNestPresentation.resolve(tucked: false, isWorking: true, isAsleep: true) == .workingAtHome
              && TurtleNestPresentation.resolve(tucked: true, isWorking: true, isAsleep: false) == .egg
              && TurtleNestPresentation.resolve(tucked: false, isWorking: false, isAsleep: true) == .sleeping
              && TurtleNestPresentation.resolve(tucked: false, isWorking: false, isAsleep: false) == .resting,
              "Nest presentation renders work, eggs, sleep and rest separately")
    }

    private static func activityCacheTracksFileChanges(now: Date) -> Bool {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("qt-activity-cache-" + UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.jsonl")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("working".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
            guard let initial = ActivityFileStamp(file) else { return false }
            var cache = ActivityFileCache<String>()
            let first = cache.read(file, stamp: initial) { "working" }
            let reused = cache.read(file, stamp: initial) { "unexpected reread" }
            try Data("done   ".utf8).write(to: file, options: .atomic)
            try fm.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
            guard let replaced = ActivityFileStamp(file) else { return false }
            let changed = cache.read(file, stamp: replaced) { "done" }
            return first == "working" && reused == "working" && changed == "done"
        } catch {
            return false
        }
    }

    private static func quietRolloutRemainsAttached(now: Date, turn: String, largeRecord: Bool) -> Bool {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("qt-activity-" + UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let discovered = home.appendingPathComponent("environment-home", isDirectory: true)
        let alias = home.appendingPathComponent("alias", isDirectory: true)
        let folder = discovered.appendingPathComponent("sessions/2000/01/01")
        let file = folder.appendingPathComponent("rollout-fixture.jsonl")
        let account = AccountQuota(
            id: "codex:fixture", providerID: "codex", providerName: "Codex", accountLabel: "Fixture",
            updatedAt: now, source: "codex", origin: discovered.path
        )
        let largeOutput = #"{"type":"response_item","payload":{"type":"function_call_output","output":""#
            + String(repeating: "x", count: 768_000) + #""}}"#
        let largeTerminal = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":""#
            + String(repeating: "x", count: 768_000) + #""}}"#
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: alias, withDestinationURL: discovered)
            let homes = EventCenter.codexActivityHomes(home: home, extraHomes: largeRecord ? [] : [alias.path], accounts: [account])
            let text = largeRecord ? [turn, largeOutput, ""].joined(separator: "\n") : turn
            try Data(text.utf8).write(to: file)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7_200)], ofItemAtPath: file.path)
            let handle = try FileHandle(forReadingFrom: file)
            let process = ProcCPUSample(pid: Int(getpid()), ppid: 1, cpu: 0, command: "/usr/local/bin/codex")
            var cache = ActivityFileCache<CodexTurn>()
            let open = EventCenter.codexRollouts(homes: homes, processes: [process], now: now, cache: &cache)
            if largeRecord {
                try Data([text, largeTerminal, ""].joined(separator: "\n").utf8).write(to: file)
                let complete = EventCenter.codexRollouts(homes: homes, processes: [process], now: now, cache: &cache)
                guard complete.count == 1, complete.first?.turn?.phase == .done else { return false }
                try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7_200)], ofItemAtPath: file.path)
            }
            try handle.close()
            let closed = EventCenter.codexRollouts(homes: homes, processes: [process], now: now, cache: &cache)
            return open.count == 1 && open.first?.isWorking == true && open.first?.openPIDs == [process.pid]
                && closed.isEmpty
        } catch {
            return false
        }
    }
}
#endif
