#if canImport(AppKit)
import AppKit
import Darwin
import Foundation
import Network
import QuotaTurtlesCore
import UserNotifications

enum Notifier {
    static func requestAccess() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func send(title: String, body: String, identifier: String, silent: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = L10n.render(title)
        content.body = L10n.render(body)
        content.sound = silent ? nil : .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

@MainActor
final class EventCenter {
    private let model: AppModel
    private let runner = ProcessCommandRunner()
    private var watcher: DirectoryWatcher?
    private var server: EventHTTPServer?
    private var timer: Timer?
    private var edges = EdgeTracker()
    private var observedDelegations: [String: TurtleActor] = [:]
    private var scanning = false
    private var tracker = ActivityTracker()
    private var codexLogCache = ActivityFileCache<CodexTurn>()
    private var antigravityLogCache = ActivityFileCache<AntigravityTranscript>()
    private var demoOverrides: [String: (intensity: Double, until: Date, task: String)] = [:]

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        let folder = AppPaths.eventsDirectory(home: model.homeURL())
        watcher = DirectoryWatcher(url: folder) { [weak self] in
            Task { @MainActor in
                self?.drainFolder()
            }
        }
        drainFolder()
        let http = EventHTTPServer { [weak self] data in
            Task { @MainActor in
                self?.accept(data)
            }
        }
        server = http
        Task { await http.start() }
        let timer = Timer(timeInterval: 6, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.scan() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        model.geminiAppReader.onChatActivityChange = { [weak self] in
            Task { await self?.scan() }
        }
        Task { await scan() }
    }

    func setDemoBusy(provider: String, intensity: Double, duration: TimeInterval = 20, task: String = "模拟全力干活") {
        let now = Date()
        let clamped = min(1, max(0, intensity))
        if clamped <= 0.01 {
            if provider == "all" {
                demoOverrides.removeAll()
            } else {
                let norm = ProviderID.normalize(provider)
                for spec in model.turtleSpecs(now: now) where ProviderID.normalize(spec.providerID) == norm {
                    demoOverrides.removeValue(forKey: spec.accountID)
                }
            }
        } else {
            let until = now.addingTimeInterval(max(3, duration))
            if provider == "all" {
                for spec in model.turtleSpecs(now: now) where !spec.tucked {
                    demoOverrides[spec.accountID] = (clamped, until, task)
                }
            } else {
                let norm = ProviderID.normalize(provider)
                let matching = model.turtleSpecs(now: now).filter { ProviderID.normalize($0.providerID) == norm && !$0.tucked }
                if let account = ActivitySignal.accountID(in: Set(matching.map(\.accountID))) {
                    demoOverrides[account] = (clamped, until, task)
                }
            }
        }
        Task { await scan() }
    }

    private func accept(_ data: Data) {
        guard model.config.eventAPIEnabled else { return }
        guard let event = TurtleEventParser.parse(data, fallbackNow: Date()) else { return }
        model.receive(event)
    }

    private func drainFolder() {
        let folder = AppPaths.eventsDirectory(home: model.homeURL())
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            if TurtleEventParser.parse(data) != nil {
                accept(data)
                try? FileManager.default.removeItem(at: url)
            } else {
                try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("bad"))
            }
        }
    }

    private func checkDemoBusyTrigger(now: Date) {
        demoOverrides = demoOverrides.filter { $0.value.until > now }
        let url = model.supportURL().appendingPathComponent("demo-busy")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first?.lowercased() else { return }
        if first == "clear" || first == "stop" || first == "off" {
            demoOverrides.removeAll()
            return
        }
        let intensity = parts.count >= 2 ? (Double(parts[1]) ?? 0.92) : 0.92
        let duration = parts.count >= 3 ? (Double(parts[2]) ?? 20) : 20
        let task = parts.count >= 4 ? parts.dropFirst(3).joined(separator: " ") : "猛猛干活演示"
        setDemoBusy(provider: first, intensity: intensity, duration: duration, task: task)
    }

    private func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let now = Date()
        checkDemoBusyTrigger(now: now)

        let home = model.homeURL()
        let codexHomes = Self.codexActivityHomes(home: home, extraHomes: model.config.codexExtraHomes, accounts: model.accounts)
        let rawSamples = await sampleProcesses()
        let (samples, liveEdges, rollouts, antigravity, claudeAge, nextCodexCache, nextAntigravityCache) = await Task.detached(priority: .utility) {
            [codexLogCache, antigravityLogCache] in
            var codexCache = codexLogCache
            var antigravityCache = antigravityLogCache
            let samples = rawSamples.map { sample -> ProcCPUSample in
                var result = sample
                result.executablePath = Self.executablePath(Int32(sample.pid))
                if let parent = Self.parentPID(Int32(sample.pid)), parent > 0 {
                    result.ppid = Int(parent)
                }
                return result
            }
            let snapshots = samples.map {
                ProcSnapshot(pid: $0.pid, ppid: $0.ppid, tty: "??", command: $0.command,
                             executablePath: $0.executablePath)
            }
            return (
                samples, ProcessTree.delegations(snapshots),
                Self.codexRollouts(homes: codexHomes, processes: samples, now: now, cache: &codexCache),
                Self.antigravityFiles(home: home, processes: samples, now: now, cache: &antigravityCache),
                Self.claudeFileFreshness(home: home, now: now),
                codexCache,
                antigravityCache
            )
        }.value
        codexLogCache = nextCodexCache
        antigravityLogCache = nextAntigravityCache
        let specs = model.turtleSpecs(now: now)
        let accountsByProvider = Dictionary(grouping: specs) { ProviderID.normalize($0.providerID) }
            .mapValues { Set($0.map(\.accountID)) }
        let codexAccounts = Dictionary(grouping: model.accounts.filter { account in
            Self.codexActivityHome(for: account) != nil
                && accountsByProvider["codex"]?.contains(account.id) == true
        }, by: { Self.canonicalPath(URL(fileURLWithPath: $0.origin)) }).mapValues { Set($0.map(\.id)) }
        let agyAccount = Self.localAntigravityActivityAccountID(
            identified: model.localAntigravityAccountID(), visible: accountsByProvider["antigravity"] ?? []
        )
        let attached = Dictionary(grouping: rollouts.flatMap { rollout in
            rollout.openPIDs.map { (pid: $0, rollout: rollout) }
        }, by: \.pid).mapValues { $0.map(\.rollout) }

        let processByPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        func account(for provider: String, pid: Int) -> String? {
            if provider == "gemini", let process = processByPID[pid] {
                let desktop = ProcessTree.isGeminiDesktop(process.command, executablePath: process.executablePath)
                return Self.geminiActivityAccountID(isDesktop: desktop, visible: accountsByProvider["gemini"] ?? [])
            }
            if provider == "codex", let sessions = attached[pid] {
                let working = sessions.filter(\.isWorking)
                let owners = working.isEmpty ? sessions : working
                let homes = Set(owners.map(\.homePath))
                guard homes.count == 1, let home = homes.first else { return nil }
                return ActivitySignal.accountID(in: codexAccounts[home] ?? [])
            }
            if provider == "antigravity" { return agyAccount }
            return ActivitySignal.accountID(in: accountsByProvider[provider] ?? [])
        }

        func actor(for provider: String, pid: Int) -> TurtleActor? {
            if let id = account(for: provider, pid: pid) { return TurtleActor(provider: provider, account: id) }
            if accountsByProvider[provider] == nil { return TurtleActor(provider: provider) }
            return nil
        }

        let change = edges.update(liveEdges)
        for edge in change.ended {
            guard let worker = observedDelegations.removeValue(forKey: edge.key) else { continue }
            model.receive(TurtleEvent(jobID: edge.key, type: .done, to: worker, timestamp: now))
        }
        // An edge can be found one scan before the worker opens its activity log.
        for edge in liveEdges where model.config.eventAPIEnabled && observedDelegations[edge.key] == nil {
            guard let bossPID = edge.bossPID,
                  let boss = actor(for: edge.fromProvider, pid: bossPID),
                  let worker = actor(for: edge.toProvider, pid: edge.workerPID) else { continue }
            observedDelegations[edge.key] = worker
            model.receive(TurtleEvent(jobID: edge.key, type: .delegate, from: boss, to: worker, text: "开始干活", timestamp: now))
        }

        let cpuLoads = ProcessLoadAnalyzer.analyze(samples, accountForOwner: account)
        let currentSpecs = model.turtleSpecs(now: now)
        var delegationAccounts = Set(model.board.workingJobs().compactMap { job in
            currentSpecs.first { $0.id == job.workerSpecID }?.accountID
        })
        for worker in observedDelegations.values {
            if let id = TurtleMatch.first(currentSpecs, actor: worker),
               let spec = currentSpecs.first(where: { $0.id == id }) {
                delegationAccounts.insert(spec.accountID)
            }
        }

        var signals: [String: ActivitySignal] = [:]
        func mergeSignal(_ key: String, signal: ActivitySignal) {
            if let existing = signals[key] {
                let freshestFile: TimeInterval?
                switch (existing.fileFreshnessSeconds, signal.fileFreshnessSeconds) {
                case let (.some(a), .some(b)): freshestFile = min(a, b)
                case let (.some(a), nil): freshestFile = a
                case let (nil, .some(b)): freshestFile = b
                case (nil, nil): freshestFile = nil
                }
                signals[key] = ActivitySignal(
                    cpuPercent: max(existing.cpuPercent, signal.cpuPercent),
                    cpuIntensity: max(existing.cpuIntensity, signal.cpuIntensity),
                    fileFreshnessSeconds: freshestFile,
                    sessionPhase: existing.sessionPhase ?? signal.sessionPhase,
                    delegationWorking: existing.delegationWorking || signal.delegationWorking,
                    explicitIntensity: max(existing.explicitIntensity ?? 0, signal.explicitIntensity ?? 0) > 0
                        ? max(existing.explicitIntensity ?? 0, signal.explicitIntensity ?? 0)
                        : nil,
                    activeTask: existing.activeTask ?? signal.activeTask
                )
            } else {
                signals[key] = signal
            }
        }

        let geminiAppAccount = Self.geminiActivityAccountID(
            isDesktop: true, visible: accountsByProvider["gemini"] ?? []
        )
        let geminiChatActivity = model.geminiAppReader.chatActivity
        for (accountID, cpu) in cpuLoads {
            if accountID == geminiAppAccount, geminiChatActivity == .idle { continue }
            mergeSignal(accountID, signal: ActivitySignal(cpuPercent: cpu.cpuPercent, cpuIntensity: cpu.intensity))
        }
        for rollout in rollouts where rollout.isWorking {
            guard let key = ActivitySignal.accountID(in: codexAccounts[rollout.homePath] ?? []) else { continue }
            mergeSignal(key, signal: ActivitySignal(
                fileFreshnessSeconds: rollout.ageSeconds,
                sessionPhase: .working,
                activeTask: rollout.turn?.prompt
            ))
        }
        if geminiChatActivity == .responding, let key = geminiAppAccount {
            mergeSignal(key, signal: ActivitySignal(sessionPhase: .working))
        }
        if let agyAccount, antigravity.isWorking || antigravity.age != nil {
            mergeSignal(agyAccount, signal: ActivitySignal(
                fileFreshnessSeconds: antigravity.age,
                sessionPhase: antigravity.isWorking ? .working : nil
            ))
        }
        if let claudeAge, let claudeKey = ActivitySignal.accountID(in: accountsByProvider["claude"] ?? []) {
            mergeSignal(claudeKey, signal: ActivitySignal(fileFreshnessSeconds: claudeAge))
        }
        for key in delegationAccounts {
            mergeSignal(key, signal: ActivitySignal(delegationWorking: true))
        }
        for (key, demo) in demoOverrides {
            mergeSignal(key, signal: ActivitySignal(explicitIntensity: demo.intensity, activeTask: demo.task))
        }

        let activities = tracker.update(signals: signals, now: now)
        model.updateActivities(activities, now: now)
        model.updateAntigravityActiveModel(antigravity.activeModel)
    }

    private func sampleProcesses() async -> [ProcCPUSample] {
        let result = await runner.run(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,ppid=,%cpu=,command="],
            environment: [:],
            timeout: 4,
            workingDirectory: nil
        )
        return ProcessLoadAnalyzer.parse(result.stdoutText)
    }

    struct CodexObservation: Sendable {
        let homePath: String
        let ageSeconds: TimeInterval
        let openPIDs: Set<Int>
        let turn: CodexTurn?

        var isWorking: Bool {
            turn?.isCurrentlyWorking(ageSeconds: ageSeconds, isOpen: !openPIDs.isEmpty) == true
        }
    }

    nonisolated private static func canonicalPath(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(path) }
        return String(cString: path)
    }

    nonisolated static func codexActivityHomes(home: URL, extraHomes: [String], accounts: [AccountQuota]) -> [URL] {
        [home.appendingPathComponent(".codex", isDirectory: true)]
            + extraHomes.map { expandHomePath($0, home: home) }
            + accounts.compactMap(codexActivityHome(for:))
    }

    nonisolated private static func codexActivityHome(for account: AccountQuota) -> URL? {
        guard account.providerID == "codex", !account.isHint, account.origin.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: account.origin, isDirectory: true)
    }

    nonisolated static func geminiActivityAccountID(isDesktop: Bool, visible: Set<String>) -> String? {
        let desktop = "gemini:app"
        if isDesktop { return visible.contains(desktop) ? desktop : nil }
        return ActivitySignal.accountID(in: visible.subtracting([desktop]))
    }

    nonisolated static func localAntigravityActivityAccountID(identified: String?, visible: Set<String>) -> String? {
        identified.flatMap { ActivitySignal.accountID(in: visible, preferred: $0) }
    }

    nonisolated static func codexRollouts(
        homes: [URL], processes: [ProcCPUSample], now: Date, cache: inout ActivityFileCache<CodexTurn>
    ) -> [CodexObservation] {
        let fm = FileManager.default
        let calendar = Calendar.current
        let paths = Set(homes.map(canonicalPath))
        let roots = paths.map { ($0 + "/sessions/", $0) }.sorted { $0.0.count > $1.0.count }
        var openPIDsByPath: [String: Set<Int>] = [:]
        let codexPIDs = Set(processes.filter {
            !ProcessLoadAnalyzer.isIgnoredProcess($0.command, executablePath: $0.executablePath)
                && ProcessTree.provider(of: $0.command, executablePath: $0.executablePath) == "codex"
        }.map(\.pid))
        for pid in codexPIDs {
            for path in openRolloutPaths(pid: Int32(pid), roots: roots.map(\.0)) {
                openPIDsByPath[path, default: []].insert(pid)
            }
        }

        let days = [now, calendar.date(byAdding: .day, value: -1, to: now) ?? now]
        var candidates = Set(openPIDsByPath.keys)
        for (root, _) in roots {
            for day in days {
                let y = calendar.component(.year, from: day)
                let m = calendar.component(.month, from: day)
                let d = calendar.component(.day, from: day)
                let suffix = String(format: "%04d/%02d/%02d", y, m, d)
                let directory = URL(fileURLWithPath: root + suffix, isDirectory: true)
                let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for url in files where url.lastPathComponent.hasPrefix("rollout-") && url.pathExtension == "jsonl" {
                    guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                          now.timeIntervalSince(modified) < 300 else { continue }
                    candidates.insert(url.path)
                }
            }
        }

        let urls = Set(candidates.map { URL(fileURLWithPath: $0) })
        cache.retain(urls)
        return urls.compactMap { url in
            guard let home = roots.first(where: { url.path.hasPrefix($0.0) })?.1,
                  let stamp = ActivityFileStamp(url) else { return nil }
            let turn = cache.read(url, stamp: stamp) { codexTurn(at: url) }
            return CodexObservation(
                homePath: home, ageSeconds: max(0, now.timeIntervalSince(stamp.modifiedAt)),
                openPIDs: openPIDsByPath[url.path] ?? [], turn: turn
            )
        }
    }

    // Read newest records first. Hold at most one record prefix when a tool or image record spans blocks.
    nonisolated private static func codexTurn(at url: URL) -> CodexTurn? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard var offset = try? handle.seekToEnd() else { return nil }
        let blockSize = 64 * 1024
        let sessionID = url.deletingPathExtension().lastPathComponent
        var pending = Data()
        var newestInferredTurn: CodexTurn?

        func inspect(_ record: Data) -> CodexTurn? {
            let line = String(decoding: record, as: UTF8.self)
            if let phase = CodexRollout.lifecyclePhase(recordPrefix: line) {
                return CodexTurn(sessionID: sessionID, prompt: "长任务进行中", phase: phase, automated: false)
            }
            if newestInferredTurn == nil {
                newestInferredTurn = CodexRollout.parse(jsonl: line, fallbackSessionID: sessionID, includePrompt: false)
            }
            return nil
        }

        while offset > 0 {
            let count = Int(min(offset, UInt64(blockSize)))
            offset -= UInt64(count)
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let bytes = try? handle.read(upToCount: count), bytes.count == count else { break }
            var end = bytes.endIndex
            while let newline = bytes[..<end].lastIndex(of: 10) {
                let fragment = bytes[bytes.index(after: newline)..<end]
                var record = Data(fragment)
                record.append(contentsOf: pending.prefix(blockSize - fragment.count))
                if let turn = inspect(record) { return turn }
                pending = Data()
                end = newline
            }
            let fragment = bytes[..<end]
            var remaining = Data(fragment)
            remaining.append(contentsOf: pending.prefix(blockSize - fragment.count))
            pending = remaining
        }
        return inspect(pending) ?? newestInferredTurn
    }

    // Inspect only open rollout paths. This avoids process environments and login files.
    nonisolated static func openRolloutPaths(pid: Int32, roots: [String]) -> Set<String> {
        guard !roots.isEmpty else { return [] }
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard bytes > 0 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let read = descriptors.withUnsafeMutableBytes { storage in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, storage.baseAddress, Int32(storage.count))
        }
        guard read > 0 else { return [] }
        var paths = Set<String>()
        for fd in descriptors.prefix(Int(read) / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var file = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, size) >= size else { continue }
            let path = withUnsafeBytes(of: file.pvip.vip_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard path.hasSuffix(".jsonl"), roots.contains(where: { path.hasPrefix($0) }),
                  URL(fileURLWithPath: path).lastPathComponent.hasPrefix("rollout-") else { continue }
            paths.insert(path)
        }
        return paths
    }

    nonisolated private static func tail(_ url: URL, size: UInt64, limit: UInt64 = 96_000) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        if size > limit {
            guard (try? handle.seek(toOffset: size - limit)) != nil else { return "" }
        }
        guard let data = try? handle.read(upToCount: Int(limit)) else { return "" }
        if size > limit {
            guard let newline = data.firstIndex(of: 10) else { return "" }
            return String(decoding: data.suffix(from: data.index(after: newline)), as: UTF8.self)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private struct AntigravityTranscript: Sendable {
        let activeModel: AntigravityActiveModel?
        let isRunningStep: Bool
    }

    nonisolated private static func antigravityFiles(
        home: URL, processes: [ProcCPUSample], now: Date, cache: inout ActivityFileCache<AntigravityTranscript>
    ) -> (age: TimeInterval?, activeModel: AntigravityActiveModel?, isWorking: Bool) {
        let fm = FileManager.default
        let root = home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        var transcripts: [(stamp: ActivityFileStamp, url: URL)] = []
        var bestAge: TimeInterval?
        let workerStartedAt = processes.compactMap { process -> Date? in
            guard !ProcessLoadAnalyzer.isIgnoredProcess(process.command, executablePath: process.executablePath),
                  ProcessTree.provider(of: process.command, executablePath: process.executablePath) == "antigravity",
                  let path = process.executablePath else { return nil }
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            guard name == "agy" || name.hasPrefix("language_server"),
                  let info = processInfo(Int32(process.pid)) else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
        }.min()

        func observe(_ url: URL) {
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = vals.contentModificationDate else { return }
            let age = max(0, now.timeIntervalSince(modified))
            if age < 180 {
                if bestAge == nil || age < bestAge! {
                    bestAge = age
                }
            }
        }

        observe(root.appendingPathComponent("conversation_summaries.db"))
        observe(root.appendingPathComponent("conversation_summaries.db-wal"))

        for sub in ["conversations", "persistent_terminals"] {
            let dir = root.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for item in items { observe(item) }
            }
        }

        let brainDir = root.appendingPathComponent("brain", isDirectory: true)
        if let sessions = try? fm.contentsOfDirectory(at: brainDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for session in sessions {
                observe(session)
                let transcript = session.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                if let stamp = ActivityFileStamp(transcript) {
                    let age = max(0, now.timeIntervalSince(stamp.modifiedAt))
                    if age < 180 { bestAge = min(bestAge ?? age, age) }
                    if age < 86_400 { transcripts.append((stamp, transcript)) }
                }
                observe(session.appendingPathComponent(".system_generated/steps"))
            }
        }
        var activeModel: AntigravityActiveModel?
        var isWorking = false
        cache.retain(Set(transcripts.map(\.url)))
        for transcript in transcripts.sorted(by: { $0.stamp.modifiedAt > $1.stamp.modifiedAt }) {
            if activeModel != nil && (isWorking || workerStartedAt == nil) { break }
            let stamp = transcript.stamp
            guard let parsed = cache.read(transcript.url, stamp: stamp, load: {
                let text = tail(transcript.url, size: stamp.byteCount)
                guard !text.isEmpty else { return nil }
                return AntigravityTranscript(
                    activeModel: AntigravityActiveModelDetector.parseTranscriptTail(text, modifiedAt: stamp.modifiedAt),
                    isRunningStep: AntigravityActivity.hasRunningStep(in: text, modifiedAt: stamp.modifiedAt,
                                                                     processStartedAt: stamp.modifiedAt)
                )
            }) else { continue }
            if activeModel == nil {
                activeModel = parsed.activeModel
            }
            if let workerStartedAt, workerStartedAt <= stamp.modifiedAt, parsed.isRunningStep {
                isWorking = true
            }
        }
        return (bestAge, activeModel, isWorking)
    }

    nonisolated private static func claudeFileFreshness(home: URL, now: Date) -> TimeInterval? {
        let fm = FileManager.default
        let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
        guard let dirs = try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return nil
        }
        var bestAge: TimeInterval?
        for dir in dirs {
            guard let dirMtime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(dirMtime) < 300 else { continue }
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for f in files where f.pathExtension == "jsonl" {
                    if let mod = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                        let age = max(0, now.timeIntervalSince(mod))
                        if age < 90, bestAge == nil || age < bestAge! {
                            bestAge = age
                        }
                    }
                }
            }
        }
        return bestAge
    }

    nonisolated private static func parentPID(_ pid: Int32) -> Int32? {
        processInfo(pid).map { Int32($0.pbi_ppid) }
    }

    nonisolated private static func processInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let wrote = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard wrote > 0 else { return nil }
        return info
    }

    nonisolated private static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let wrote = buffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        guard wrote > 0 else { return nil }
        return String(cString: buffer)
    }
}

private final class EventHTTPServer: @unchecked Sendable {
    private var listener: NWListener?
    private let onBody: @Sendable (Data) -> Void

    init(onBody: @escaping @Sendable (Data) -> Void) {
        self.onBody = onBody
    }

    func start() async {
        do {
            let parameters = NWParameters.tcp
            let port = NWEndpoint.Port(rawValue: 47823) ?? 47823
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: .main)
        } catch {
            return
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, _ in
            var next = buffer
            if let data { next.append(data) }
            if let range = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = Data(next[..<range.lowerBound])
                var body = Data(next[range.upperBound...])
                let header = String(data: head, encoding: .utf8) ?? ""
                let length = Self.contentLength(header)
                if body.count < length && !complete {
                    self?.read(connection, buffer: next)
                    return
                }
                if body.count > length { body = Data(body.prefix(length)) }
                let ok = header.contains("POST") && header.contains("/event")
                if ok { self?.onBody(body) }
                let message = ok ? "收到了。" : "只接受 POST /event。"
                let page = """
                HTTP/1.1 \(ok ? 200 : 404) OK\r
                Content-Type: text/plain; charset=utf-8\r
                Connection: close\r
                \r
                \(message)
                """
                connection.send(content: Data(page.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            if complete || next.count > 80_000 {
                connection.cancel()
                return
            }
            self?.read(connection, buffer: next)
        }
    }

    private static func contentLength(_ header: String) -> Int {
        for line in header.split(separator: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                return Int(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
            }
        }
        return 0
    }
}
#endif
