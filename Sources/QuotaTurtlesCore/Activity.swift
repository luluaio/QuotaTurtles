import Foundation

/// Intensity bucket for how hard an agent is currently working.
public enum WorkLevel: Int, Comparable, Codable, Sendable {
    case idle = 0
    case light = 1
    case busy = 2
    case overdrive = 3

    public static func < (lhs: WorkLevel, rhs: WorkLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func from(intensity: Double) -> WorkLevel {
        if intensity <= 0.01 { return .idle }
        if intensity < 0.38 { return .light }
        if intensity < 0.72 { return .busy }
        return .overdrive
    }

    public var label: String {
        switch self {
        case .idle: return ""
        case .light: return "轻度工作"
        case .busy: return "认真干活"
        case .overdrive: return "猛猛干活"
        }
    }

    public var emoji: String {
        switch self {
        case .idle: return "🐢"
        case .light: return "⚡"
        case .busy: return "🔨"
        case .overdrive: return "🔥"
        }
    }
}

/// Real-time activity snapshot for one agent account.
public struct AgentActivity: Equatable, Sendable, Codable {
    public var intensity: Double
    public var level: WorkLevel
    public var cpuPercent: Double
    public var startedAt: Date?
    public var lastSignalAt: Date
    public var reason: String
    public var activeTask: String?

    public static let idle = AgentActivity(
        intensity: 0,
        level: .idle,
        cpuPercent: 0,
        startedAt: nil,
        lastSignalAt: .distantPast,
        reason: "",
        activeTask: nil
    )

    public init(
        intensity: Double,
        level: WorkLevel? = nil,
        cpuPercent: Double = 0,
        startedAt: Date? = nil,
        lastSignalAt: Date = .distantPast,
        reason: String = "",
        activeTask: String? = nil
    ) {
        let clamped = min(1, max(0, intensity))
        self.intensity = clamped
        self.level = level ?? WorkLevel.from(intensity: clamped)
        self.cpuPercent = max(0, cpuPercent)
        self.startedAt = clamped > 0.01 ? startedAt : nil
        self.lastSignalAt = lastSignalAt
        self.reason = reason
        self.activeTask = activeTask
    }

    public var isWorking: Bool { intensity > 0.01 }
}

/// One row from `ps -ax -o pid=,ppid=,%cpu=,command=`.
public struct ProcCPUSample: Equatable, Sendable {
    public var pid: Int
    public var ppid: Int
    public var cpu: Double
    public var command: String
    public var executablePath: String?

    public init(pid: Int, ppid: Int, cpu: Double, command: String, executablePath: String? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.cpu = cpu
        self.command = command
        self.executablePath = executablePath
    }
}

/// Aggregates CPU load per provider, including descendant build/test/tool processes spawned by an agent.
public enum ProcessLoadAnalyzer {
    public struct ProviderLoad: Equatable, Sendable {
        public var cpuPercent: Double
        public var intensity: Double
        public var hasWorkerProcess: Bool

        public init(cpuPercent: Double, intensity: Double, hasWorkerProcess: Bool) {
            self.cpuPercent = cpuPercent
            self.intensity = intensity
            self.hasWorkerProcess = hasWorkerProcess
        }
    }

    public static func parse(_ text: String) -> [ProcCPUSample] {
        var rows: [ProcCPUSample] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(maxSplits: 3, whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 4,
                  let pid = Int(parts[0]),
                  let ppid = Int(parts[1]),
                  let cpu = Double(parts[2]) else { continue }
            rows.append(ProcCPUSample(pid: pid, ppid: ppid, cpu: cpu, command: parts[3]))
        }
        return rows
    }

    public static func isIgnoredProcess(_ command: String, executablePath: String? = nil) -> Bool {
        let file = ProcessTree.executable(command, path: executablePath)
        switch ProcessTree.executableName(file) {
        case "quotaturtles", "codexbar", "chrome_crashpad_handler", "crashpad_handler",
             "cursoruiviewservice", "textinputuimachelper":
            return true
        case "agy":
            let args = ProcessTree.arguments(command, executable: file)
            return args.starts(with: ["-p", "/usage"]) || args.starts(with: ["--prompt", "/usage"])
        default:
            return isElectronHelper(file) && ProcessTree.arguments(command, executable: file).contains {
                $0 == "--type=gpu-process" || $0 == "--type=renderer"
            }
        }
    }

    /// Main GUI shells / utility helpers of Electron apps can spike briefly on window redraws;
    /// actual agent CLI / language server / descendant tool processes count at a lower threshold.
    public static func isGUIHostProcess(_ command: String, executablePath: String? = nil) -> Bool {
        let file = ProcessTree.executable(command, path: executablePath)
        let lower = file.lowercased()
        if isElectronHelper(file), ProcessTree.arguments(command, executable: file).contains("--type=utility") {
            return true
        }
        let guiMains = [
            "/contents/macos/antigravity",
            "/contents/macos/grok",
            "/contents/macos/grok bot",
            "/contents/macos/cursor",
            "/contents/macos/gemini",
            "/contents/macos/claude",
            "/contents/macos/chatgpt",
        ]
        return guiMains.contains(where: { lower.hasSuffix($0) })
    }

    private static func isElectronHelper(_ file: String) -> Bool {
        file.lowercased().contains("/contents/frameworks/") && ProcessTree.executableName(file).contains(" helper")
    }

    public static func analyze(
        _ samples: [ProcCPUSample],
        accountForOwner: (_ provider: String, _ pid: Int) -> String? = { provider, _ in provider }
    ) -> [String: ProviderLoad] {
        let byPID = Dictionary(
            samples.map { ($0.pid, $0) },
            uniquingKeysWith: { first, second in second.cpu > first.cpu ? second : first }
        )
        var ownerCache: [Int: (provider: String, pid: Int)?] = [:]

        func resolveOwner(_ pid: Int) -> (provider: String, pid: Int)? {
            if let cached = ownerCache[pid] { return cached }
            guard let proc = byPID[pid] else {
                ownerCache[pid] = .some(nil)
                return nil
            }
            if isIgnoredProcess(proc.command, executablePath: proc.executablePath) {
                ownerCache[pid] = .some(nil)
                return nil
            }
            if let direct = ProcessTree.provider(of: proc.command, executablePath: proc.executablePath) {
                let res = (direct, pid)
                ownerCache[pid] = res
                return res
            }
            var cursor = proc.ppid
            var hops = 0
            while cursor > 1, hops < 16, let parent = byPID[cursor] {
                hops += 1
                if isIgnoredProcess(parent.command, executablePath: parent.executablePath) {
                    cursor = parent.ppid
                    continue
                }
                if let boss = ProcessTree.provider(of: parent.command, executablePath: parent.executablePath) {
                    let res = (boss, cursor)
                    ownerCache[pid] = res
                    return res
                }
                cursor = parent.ppid
            }
            ownerCache[pid] = .some(nil)
            return nil
        }

        struct Bucket {
            var workerCPU: Double = 0
            var guiCPU: Double = 0
        }
        var buckets: [String: Bucket] = [:]
        var keysByOwner: [Int: String?] = [:]

        for sample in byPID.values {
            guard sample.cpu > 0, !isIgnoredProcess(sample.command, executablePath: sample.executablePath) else { continue }
            guard let owner = resolveOwner(sample.pid) else { continue }
            let key: String?
            if let cached = keysByOwner[owner.pid] {
                key = cached
            } else {
                key = accountForOwner(ProviderID.normalize(owner.provider), owner.pid)
                keysByOwner[owner.pid] = .some(key)
            }
            guard let key else { continue }
            var bucket = buckets[key] ?? Bucket()
            if sample.pid == owner.pid && isGUIHostProcess(sample.command, executablePath: sample.executablePath) {
                bucket.guiCPU += sample.cpu
            } else {
                bucket.workerCPU += sample.cpu
            }
            buckets[key] = bucket
        }

        var result: [String: ProviderLoad] = [:]
        for (provider, bucket) in buckets {
            let effectiveCPU: Double
            let hasWorker = bucket.workerCPU >= 6.0
            if hasWorker {
                effectiveCPU = bucket.workerCPU + (bucket.guiCPU >= 18.0 ? bucket.guiCPU * 0.4 : 0)
            } else if bucket.guiCPU >= 22.0 {
                effectiveCPU = bucket.guiCPU
            } else {
                continue
            }
            let intensity = intensityFromCPU(effectiveCPU)
            if intensity > 0.01 {
                result[provider] = ProviderLoad(
                    cpuPercent: effectiveCPU,
                    intensity: intensity,
                    hasWorkerProcess: hasWorker
                )
            }
        }
        return result
    }

    public static func intensityFromCPU(_ cpu: Double) -> Double {
        guard cpu >= 6.0 else { return 0 }
        if cpu < 25.0 {
            let t = (cpu - 6.0) / 19.0
            return 0.24 + t * 0.18
        }
        if cpu < 65.0 {
            let t = (cpu - 25.0) / 40.0
            return 0.42 + t * 0.30
        }
        if cpu < 140.0 {
            let t = (cpu - 65.0) / 75.0
            return 0.72 + t * 0.20
        }
        let t = min(1.0, (cpu - 140.0) / 120.0)
        return 0.92 + t * 0.08
    }
}

/// Per-account inputs collected during one EventCenter scan.
public struct ActivitySignal: Equatable, Sendable {
    public var cpuPercent: Double
    public var cpuIntensity: Double
    public var fileFreshnessSeconds: TimeInterval?
    public var sessionPhase: TurtleEventType?
    public var delegationWorking: Bool
    public var explicitIntensity: Double?
    public var activeTask: String?

    /// An observation without a known owner may be used only when the provider has one account.
    public static func accountID(in candidates: Set<String>, preferred: String? = nil) -> String? {
        if let preferred {
            return candidates.contains(preferred) ? preferred : nil
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    public init(
        cpuPercent: Double = 0,
        cpuIntensity: Double = 0,
        fileFreshnessSeconds: TimeInterval? = nil,
        sessionPhase: TurtleEventType? = nil,
        delegationWorking: Bool = false,
        explicitIntensity: Double? = nil,
        activeTask: String? = nil
    ) {
        self.cpuPercent = cpuPercent
        self.cpuIntensity = cpuIntensity
        self.fileFreshnessSeconds = fileFreshnessSeconds
        self.sessionPhase = sessionPhase
        self.delegationWorking = delegationWorking
        self.explicitIntensity = explicitIntensity
        self.activeTask = activeTask
    }
}

/// Stateful activity tracker: prevents transient CPU spikes, preserves long-task continuity, and
/// smoothly decays intensity once an agent finishes working.
public struct ActivityTracker: Sendable {
    private struct Tracked {
        var activity: AgentActivity
        var consecutiveCPUScans: Int
        var lastDirectSignalAt: Date
    }

    private var states: [String: Tracked] = [:]

    public init() {}

    private static func trackingKey(_ raw: String) -> String {
        guard let colon = raw.firstIndex(of: ":") else {
            return ProviderID.normalize(raw)
        }
        let prefix = String(raw[..<colon])
        let rest = String(raw[raw.index(after: colon)...])
        if prefix == "provider" {
            return "provider:\(ProviderID.normalize(rest))"
        }
        let normPrefix = ProviderID.normalize(prefix)
        return rest.isEmpty ? normPrefix : "\(normPrefix):\(rest)"
    }

    public mutating func update(signals: [String: ActivitySignal], now: Date) -> [String: AgentActivity] {
        var normalizedSignals: [String: ActivitySignal] = [:]
        for (rawKey, signal) in signals { normalizedSignals[Self.trackingKey(rawKey)] = signal }
        let allKeys = Set(states.keys).union(normalizedSignals.keys)
        var out: [String: AgentActivity] = [:]

        for provider in allKeys {
            let sig = normalizedSignals[provider] ?? ActivitySignal()
            var prev = states[provider] ?? Tracked(
                activity: .idle,
                consecutiveCPUScans: 0,
                lastDirectSignalAt: .distantPast
            )

            let cpuActiveNow = sig.cpuIntensity > 0.01
            let nextCPUScans = cpuActiveNow ? prev.consecutiveCPUScans + 1 : 0
            let cpuConfirmed = nextCPUScans >= 2 || (prev.activity.isWorking && cpuActiveNow)

            let fileIntensity = Self.intensityFromFreshness(sig.fileFreshnessSeconds)
            let sessionIntensity: Double = sig.sessionPhase == .working ? 0.56 : 0
            let delegationIntensity: Double = sig.delegationWorking ? 0.58 : 0
            let explicit = sig.explicitIntensity.map { min(1, max(0, $0)) } ?? 0

            var rawIntensity = max(
                cpuConfirmed ? sig.cpuIntensity : 0,
                max(fileIntensity, max(sessionIntensity, max(delegationIntensity, explicit)))
            )

            // Combined signals boost intensity slightly (e.g. active Codex session + high CPU build).
            var activeContributors = 0
            if cpuConfirmed && sig.cpuIntensity > 0.01 { activeContributors += 1 }
            if fileIntensity > 0.01 { activeContributors += 1 }
            if sessionIntensity > 0.01 { activeContributors += 1 }
            if delegationIntensity > 0.01 { activeContributors += 1 }
            if activeContributors >= 2 && rawIntensity > 0.01 {
                rawIntensity = min(1.0, rawIntensity + 0.10 * Double(activeContributors - 1))
            }

            var reasons: [String] = []
            if cpuConfirmed && sig.cpuIntensity > 0.01 {
                reasons.append(String(format: "CPU %.0f%%", sig.cpuPercent))
            }
            if sig.sessionPhase == .working { reasons.append("session") }
            if fileIntensity > 0.01 { reasons.append("files") }
            if sig.delegationWorking { reasons.append("collab") }
            if explicit > 0.01 { reasons.append("event") }

            let nextIntensity: Double
            let lastDirect: Date
            if rawIntensity > 0.01 {
                nextIntensity = rawIntensity
                lastDirect = now
            } else {
                // Smoothly tail off over ~12 seconds after signals stop so momentary pauses between
                // tool calls do not snap the turtle back and forth.
                let elapsedSinceSignal = now.timeIntervalSince(prev.lastDirectSignalAt)
                if prev.activity.isWorking && elapsedSinceSignal >= 0 && elapsedSinceSignal < 12 {
                    let decay = 1.0 - (elapsedSinceSignal / 12.0)
                    let decayed = prev.activity.intensity * decay
                    nextIntensity = decayed > 0.08 ? decayed : 0
                } else {
                    nextIntensity = 0
                }
                lastDirect = prev.lastDirectSignalAt
            }

            if nextIntensity > 0.01 {
                let started = prev.activity.startedAt ?? now
                let activity = AgentActivity(
                    intensity: nextIntensity,
                    cpuPercent: sig.cpuPercent,
                    startedAt: started,
                    lastSignalAt: now,
                    reason: reasons.isEmpty ? "finishing" : reasons.joined(separator: "+"),
                    activeTask: sig.activeTask ?? prev.activity.activeTask
                )
                prev = Tracked(
                    activity: activity,
                    consecutiveCPUScans: nextCPUScans,
                    lastDirectSignalAt: lastDirect
                )
                states[provider] = prev
                out[provider] = activity
            } else {
                if nextCPUScans > 0 {
                    states[provider] = Tracked(
                        activity: .idle,
                        consecutiveCPUScans: nextCPUScans,
                        lastDirectSignalAt: .distantPast
                    )
                } else {
                    states.removeValue(forKey: provider)
                }
            }
        }
        return out
    }

    public static func intensityFromFreshness(_ ageSeconds: TimeInterval?) -> Double {
        guard let age = ageSeconds, age >= 0 else { return 0 }
        if age < 12 { return 0.72 }
        if age < 45 { return 0.50 }
        if age < 180 { return 0.28 }
        return 0
    }
}
