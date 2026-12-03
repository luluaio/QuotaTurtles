import Foundation

public struct TurtleActor: Equatable, Sendable {
    public var provider: String
    public var account: String
    public var displayName: String

    public init(provider: String, account: String = "", displayName: String? = nil) {
        let normalized = ProviderID.normalize(provider)
        self.provider = normalized
        self.account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = (displayName ?? provider).trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = given.isEmpty ? ProviderID.displayName(normalized) : given
    }
}

public enum ProviderID {
    public static func normalize(_ raw: String) -> String {
        let folded = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch folded {
        case "grokbot", "grok-bot", "grok-bots":
            return "grok-bot"
        case "agy", "antigravity", "google-antigravity":
            return "antigravity"
        case "claude", "claude-code", "claudecode":
            return "claude"
        case "cursor", "cursor-agent", "cursoragent":
            return "cursor"
        case "codex", "openai-codex":
            return "codex"
        case "gemini", "gemini-cli":
            return "gemini"
        case "grok", "supergrok":
            return "grok"
        case "xai", "x.ai":
            return "xai"
        default:
            let slug = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }).joined(separator: "-")
            return slug.isEmpty ? "custom" : slug
        }
    }

    public static func displayName(_ id: String) -> String {
        switch normalize(id) {
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "gemini": return "Gemini"
        case "grok": return "Grok"
        case "grok-bot": return "Grok Bot"
        case "xai": return "xAI"
        case "claude": return "Claude Code"
        case "cursor": return "Cursor"
        default:
            return id
        }
    }
}

public enum TurtleEventType: String, Equatable, Sendable, Codable {
    case delegate
    case working
    case done
    case failed
    case chat
    case report
    case celebrate
    case peek
}

public struct TurtleEvent: Equatable, Sendable {
    public var id: String
    public var jobID: String?
    public var type: TurtleEventType
    public var from: TurtleActor?
    public var to: TurtleActor?
    public var text: String
    public var reply: String?
    public var intensity: Double?
    public var timestamp: Date

    public init(
        id: String = "",
        jobID: String? = nil,
        type: TurtleEventType,
        from: TurtleActor? = nil,
        to: TurtleActor? = nil,
        text: String = "",
        reply: String? = nil,
        intensity: Double? = nil,
        timestamp: Date
    ) {
        self.id = id.isEmpty ? TurtleEvent.makeID(type: type, from: from, to: to, text: text, timestamp: timestamp) : id
        self.jobID = jobID
        self.type = type
        self.from = from
        self.to = to
        self.text = text
        self.reply = reply
        self.intensity = intensity
        self.timestamp = timestamp
    }

    public static func makeID(type: TurtleEventType, from: TurtleActor?, to: TurtleActor?, text: String, timestamp: Date) -> String {
        let stamp = Int(timestamp.timeIntervalSince1970)
        return "\(type.rawValue)|\(from?.provider ?? "")|\(from?.account ?? "")|\(to?.provider ?? "")|\(to?.account ?? "")|\(stamp)|\(text)"
    }
}

public enum TurtleText {
    public static func snippet(_ text: String, limit: Int = 42) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if flat.count <= limit { return flat }
        return String(flat.prefix(limit)) + "…"
    }
}

public enum TurtleEventParser {
    public static func parse(_ data: Data, fallbackNow: Date = Date()) -> TurtleEvent? {
        guard let root = JSONValue.object(from: data) else { return nil }
        guard var typeName = JSONValue.string(root["type"])?.lowercased() else { return nil }
        if typeName == "handoff" { typeName = "delegate" }
        guard let type = TurtleEventType(rawValue: typeName) else {
            return nil
        }
        let from = actor(root["from"])
        let to = actor(root["to"])
        let text = JSONValue.string(root["text"]) ?? ""
        let reply = JSONValue.string(root["reply"])
        let intensity = JSONValue.double(root["intensity"]).map { min(1.0, max(0.0, $0)) }
        let timestamp = DateParsing.date(from: root["ts"] ?? root["timestamp"]) ?? fallbackNow
        let id = JSONValue.string(root["id"]) ?? ""
        if type == .delegate && from == nil && to == nil { return nil }
        return TurtleEvent(id: id, type: type, from: from, to: to, text: text, reply: reply, intensity: intensity, timestamp: timestamp)
    }

    private static func actor(_ value: Any?) -> TurtleActor? {
        guard let object = JSONValue.dictionary(value) else { return nil }
        let provider = JSONValue.string(object["provider"]) ?? JSONValue.string(object["id"]) ?? ""
        if provider.isEmpty { return nil }
        let account = JSONValue.string(object["account"]) ?? JSONValue.string(object["label"]) ?? ""
        return TurtleActor(provider: provider, account: account, displayName: JSONValue.string(object["provider"]))
    }
}

public enum TurtleMatch {
    public static func first(_ specs: [TurtleSpec], actor: TurtleActor) -> String? {
        let wanted = ProviderID.normalize(actor.provider)
        let pool = specs.filter { ProviderID.normalize($0.providerID) == wanted }
        if pool.isEmpty { return nil }
        let account = actor.account.lowercased()
        if account.isEmpty || account == "*" {
            return pool[0].id
        }
        if let exact = pool.first(where: { $0.accountID.lowercased() == account }) {
            return exact.id
        }
        let hit = pool.first { spec in
            let label = spec.accountLabel.lowercased()
            let short = ChineseFormat.shortAccount(spec.accountLabel).lowercased()
            let title = spec.title.lowercased()
            return label == account || short == account || label.contains(account) || spec.accountID.lowercased().contains(account) || title.contains(account)
        }
        return hit?.id
    }
}

public enum TurtleRoster {
    public static func including(actors: [TurtleActor], base: [TurtleSpec]) -> [TurtleSpec] {
        var specs = base
        for actor in actors where TurtleMatch.first(specs, actor: actor) == nil {
            specs.append(guest(actor))
        }
        return specs
    }

    public static func guest(_ actor: TurtleActor) -> TurtleSpec {
        let account = actor.account.isEmpty ? "协作" : actor.account
        let idAccount = actor.account.isEmpty ? "default" : actor.account.lowercased()
        return TurtleSpec(
            id: "guest:\(actor.provider):\(idAccount)",
            accountID: "guest:\(actor.provider):\(idAccount)",
            providerID: actor.provider,
            title: ChineseFormat.turtleTitle(providerName: actor.displayName, accountLabel: account),
            windowName: "协作（无额度数据）",
            remainingPercent: nil,
            resetsAt: nil,
            stale: false,
            tucked: false,
            shell: ShellPalette.color(providerID: actor.provider, providerName: actor.displayName),
            meter: .percent,
            credits: nil,
            accountLabel: account
        )
    }
}

public enum JobPhase: String, Equatable, Sendable {
    case approaching
    case waiting
    case speaking
    case working
    case succeeded
    case failed
}

public struct DelegationJob: Equatable, Sendable {
    public var id: String
    public var bossSpecID: String?
    public var workerSpecID: String
    public var text: String
    public var phase: JobPhase
    public var order: Int
    public var deadline: Date

    public init(id: String, bossSpecID: String?, workerSpecID: String, text: String, phase: JobPhase, order: Int, deadline: Date) {
        self.id = id
        self.bossSpecID = bossSpecID
        self.workerSpecID = workerSpecID
        self.text = text
        self.phase = phase
        self.order = order
        self.deadline = deadline
    }

    public var isLive: Bool {
        switch phase {
        case .succeeded, .failed: return false
        default: return true
        }
    }
}

public struct SpeechBubble: Equatable, Sendable {
    public var specID: String
    public var text: String
    public var until: Date

    public init(specID: String, text: String, until: Date) {
        self.specID = specID
        self.text = text
        self.until = until
    }
}

public struct DelegationBoard: Equatable, Sendable {
    public private(set) var jobs: [DelegationJob]
    public private(set) var speeches: [SpeechBubble]
    public private(set) var lastCompleted: [String: DelegationJob]
    private var nextOrder: Int

    public init() {
        jobs = []
        speeches = []
        lastCompleted = [:]
        nextOrder = 1
    }

    public mutating func receive(_ event: TurtleEvent, specs: [TurtleSpec], now: Date) {
        switch event.type {
        case .chat, .celebrate, .peek:
            let actor = event.from ?? event.to
            guard let actor, let specID = TurtleMatch.first(specs, actor: actor) else { return }
            if !event.text.isEmpty {
                speeches.append(SpeechBubble(specID: specID, text: TurtleText.snippet(event.text), until: now.addingTimeInterval(4)))
            }
        case .report:
            let worker = event.from.flatMap { TurtleMatch.first(specs, actor: $0) }
            let boss = event.to.flatMap { TurtleMatch.first(specs, actor: $0) }
            if let worker, let index = leadIndex(worker: worker, phases: [.working, .speaking, .approaching, .waiting]) {
                jobs[index].phase = .succeeded
                jobs[index].deadline = now.addingTimeInterval(2.4)
                if !event.text.isEmpty { jobs[index].text = TurtleText.snippet(event.text) }
                lastCompleted[worker] = jobs[index]
            } else if let boss, !event.text.isEmpty {
                speeches.append(SpeechBubble(specID: boss, text: TurtleText.snippet(event.text), until: now.addingTimeInterval(4)))
            }
        case .delegate:
            guard let workerActor = event.to, let worker = TurtleMatch.first(specs, actor: workerActor) else { return }
            let boss = event.from.flatMap { TurtleMatch.first(specs, actor: $0) }
            let text = TurtleText.snippet(event.text.isEmpty ? "交给你了" : event.text)
            if jobs.contains(where: { job in
                guard job.isLive else { return false }
                if let id = event.jobID { return job.id == id }
                return job.bossSpecID == boss && job.workerSpecID == worker && job.text == text
            }) {
                return
            }
            let order = nextOrder
            nextOrder += 1
            jobs.append(DelegationJob(
                id: event.jobID ?? event.id,
                bossSpecID: boss,
                workerSpecID: worker,
                text: text,
                phase: .approaching,
                order: order,
                deadline: now.addingTimeInterval(3.5)
            ))
        case .working:
            guard let workerActor = event.to ?? event.from, let worker = TurtleMatch.first(specs, actor: workerActor) else { return }
            if let index = leadIndex(worker: worker, phases: [.working, .speaking, .approaching, .waiting]) {
                jobs[index].phase = .working
                jobs[index].deadline = now.addingTimeInterval(600)
                if !event.text.isEmpty { jobs[index].text = TurtleText.snippet(event.text) }
                return
            }
            let order = nextOrder
            nextOrder += 1
            jobs.append(DelegationJob(
                id: event.id,
                bossSpecID: event.from.flatMap { TurtleMatch.first(specs, actor: $0) },
                workerSpecID: worker,
                text: TurtleText.snippet(event.text),
                phase: .working,
                order: order,
                deadline: now.addingTimeInterval(600)
            ))
        case .done, .failed:
            guard let workerActor = event.to ?? event.from, let worker = TurtleMatch.first(specs, actor: workerActor) else { return }
            let index: Int?
            if let jobID = event.jobID {
                index = jobs.firstIndex { $0.id == jobID && $0.workerSpecID == worker && $0.isLive }
            } else {
                index = leadIndex(worker: worker, phases: [.working, .speaking, .approaching, .waiting])
            }
            guard let index else { return }
            jobs[index].phase = event.type == .failed ? .failed : .succeeded
            jobs[index].deadline = now.addingTimeInterval(2.4)
            if !event.text.isEmpty { jobs[index].text = TurtleText.snippet(event.text) }
            lastCompleted[worker] = jobs[index]
        }
    }

    public mutating func say(specID: String, text: String, until: Date) {
        speeches.append(SpeechBubble(specID: specID, text: text, until: until))
    }

    public mutating func advance(to now: Date) {
        speeches.removeAll { $0.until <= now }
        var index = 0
        while index < jobs.count {
            if now < jobs[index].deadline {
                index += 1
                continue
            }
            switch jobs[index].phase {
            case .approaching:
                if isLead(jobs[index]) {
                    jobs[index].phase = .speaking
                    jobs[index].deadline = now.addingTimeInterval(3.2)
                } else {
                    jobs[index].phase = .waiting
                    jobs[index].deadline = now.addingTimeInterval(3600)
                }
                index += 1
            case .speaking:
                jobs[index].phase = .working
                jobs[index].deadline = now.addingTimeInterval(600)
                index += 1
            case .working, .succeeded, .failed:
                jobs.remove(at: index)
            case .waiting:
                index += 1
            }
        }
        promoteWaiters(now: now)
    }

    public func steerTarget(for specID: String, positions: [String: Vec2]) -> Vec2? {
        let mine = jobs.filter { $0.bossSpecID == specID && ($0.phase == .approaching || $0.phase == .waiting) }
        guard let job = mine.min(by: { $0.order < $1.order }), let place = positions[job.workerSpecID] else { return nil }
        let offset = DelegationBoard.queueOffset(order: job.order)
        return Vec2(x: place.x + offset.x, y: place.y + offset.y)
    }

    public func bubble(for specID: String, now: Date) -> String? {
        if let job = jobs.first(where: { $0.phase == .speaking && ($0.bossSpecID == specID || $0.workerSpecID == specID) }) {
            return job.text
        }
        if let job = jobs.first(where: { $0.phase == .working && $0.workerSpecID == specID && !$0.text.isEmpty }) {
            return job.text
        }
        if let job = jobs.first(where: { $0.phase == .failed && $0.workerSpecID == specID }) {
            return "✗ " + (job.text.isEmpty ? "没做成" : job.text)
        }
        if jobs.contains(where: { $0.phase == .succeeded && $0.workerSpecID == specID }) {
            return "好耶"
        }
        return speeches.last { $0.specID == specID && $0.until > now }?.text
    }

    public func isWorking(_ specID: String) -> Bool {
        jobs.contains { $0.workerSpecID == specID && $0.phase == .working }
    }

    public func activeTask(for specID: String) -> String? {
        jobs.first { $0.workerSpecID == specID && ($0.phase == .working || $0.phase == .speaking) && !$0.text.isEmpty }?.text
    }

    public func workingJobs() -> [DelegationJob] {
        jobs.filter { $0.phase == .working }
    }

    public func activeBoss(for workerSpecID: String) -> String? {
        jobs.first { $0.workerSpecID == workerSpecID && $0.isLive }?.bossSpecID
            ?? lastCompleted[workerSpecID]?.bossSpecID
    }

    public func outcome(for specID: String) -> JobPhase? {
        if jobs.contains(where: { $0.workerSpecID == specID && $0.phase == .failed }) { return .failed }
        if jobs.contains(where: { $0.workerSpecID == specID && $0.phase == .succeeded }) { return .succeeded }
        return nil
    }

    public static func queueOffset(order: Int) -> Vec2 {
        let angle = Double(order) * 0.85
        return Vec2(x: cos(angle) * 56, y: sin(angle) * 56)
    }

    private func leadIndex(worker: String, phases: [JobPhase]) -> Int? {
        jobs.indices.filter { jobs[$0].workerSpecID == worker && phases.contains(jobs[$0].phase) }
            .min { jobs[$0].order < jobs[$1].order }
    }

    private func isLead(_ job: DelegationJob) -> Bool {
        let peers = jobs.filter { $0.workerSpecID == job.workerSpecID && ($0.phase == .speaking || $0.phase == .working || $0.phase == .approaching || $0.phase == .waiting) }
        guard let best = peers.min(by: { $0.order < $1.order }) else { return true }
        return best.order == job.order
    }

    private mutating func promoteWaiters(now: Date) {
        let workers = Set(jobs.map(\.workerSpecID))
        for worker in workers {
            if jobs.contains(where: { $0.workerSpecID == worker && ($0.phase == .speaking || $0.phase == .working || $0.phase == .approaching) }) {
                continue
            }
            guard let index = jobs.indices.filter({ jobs[$0].workerSpecID == worker && jobs[$0].phase == .waiting }).min(by: { jobs[$0].order < jobs[$1].order }) else {
                continue
            }
            jobs[index].phase = .speaking
            jobs[index].deadline = now.addingTimeInterval(3.2)
        }
    }
}

public func steerTurtle(_ body: TurtleBody, toward target: Vec2, pointsPerSecond: Double, dt: Double) -> TurtleBody {
    var copy = body
    let dx = target.x - body.position.x
    let dy = target.y - body.position.y
    let distance = hypot(dx, dy)
    if distance < 26 {
        copy.position = target
        return copy
    }
    copy.heading = atan2(dy, dx)
    let step = min(distance, max(0, pointsPerSecond) * min(max(0, dt), 0.2))
    copy.position.x += cos(copy.heading) * step
    copy.position.y += sin(copy.heading) * step
    copy.phase += step * 0.08
    return copy
}

public struct ProcSnapshot: Equatable, Sendable {
    public var pid: Int
    public var ppid: Int
    public var tty: String
    public var command: String
    public var executablePath: String?

    public init(pid: Int, ppid: Int, tty: String, command: String, executablePath: String? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.tty = tty
        self.command = command
        self.executablePath = executablePath
    }
}

public struct SpawnEdge: Equatable, Sendable {
    public var fromProvider: String
    public var toProvider: String
    public var workerPID: Int
    public var workerCommand: String
    public var bossPID: Int?

    public init(fromProvider: String, toProvider: String, workerPID: Int, workerCommand: String, bossPID: Int? = nil) {
        self.fromProvider = fromProvider
        self.toProvider = toProvider
        self.workerPID = workerPID
        self.workerCommand = workerCommand
        self.bossPID = bossPID
    }

    public var key: String { "\(fromProvider)->\(toProvider)#\(workerPID)" }
}

public enum ProcessTree {
    public static func parse(_ text: String) -> [ProcSnapshot] {
        var rows: [ProcSnapshot] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(maxSplits: 3, whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 4, let pid = Int(parts[0]), let ppid = Int(parts[1]) else { continue }
            rows.append(ProcSnapshot(pid: pid, ppid: ppid, tty: parts[2], command: parts[3]))
        }
        return rows
    }

    static func executable(_ command: String, path: String?) -> String {
        path ?? command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    }

    static func arguments(_ command: String, executable: String) -> ArraySlice<Substring> {
        let remainder: Substring
        if !executable.isEmpty, command.hasPrefix(executable),
           command.dropFirst(executable.count).first?.isWhitespace != false {
            remainder = command.dropFirst(executable.count)
        } else {
            remainder = command.drop(while: { !$0.isWhitespace })
        }
        let words = remainder.split(whereSeparator: \.isWhitespace)
        // Some ps entries include both the resolved executable and argv[0].
        if let first = words.first, executableName(String(first)) == executableName(executable) {
            return words.dropFirst()
        }
        return words[...]
    }

    /// The kernel path identifies native software. For a generic JavaScript
    /// runtime, inspect the entry point only. Other arguments are user data.
    public static func provider(of command: String, executablePath: String? = nil) -> String? {
        let file = executable(command, path: executablePath)
        if let provider = providerForExecutable(file) { return provider }

        let runtimes: Set<String> = ["node", "nodejs", "bun"]
        guard runtimes.contains(executableName(file)) else { return nil }
        guard runtimes.contains(executableName(executable(command, path: nil)))
              || command.hasPrefix(file + " ") else { return nil }
        var arguments = arguments(command, executable: file)
        while let option = arguments.first,
              option == "--no-warnings" || option == "--enable-source-maps" || option == "--disable-warning=ExperimentalWarning" {
            arguments = arguments.dropFirst()
        }
        if arguments.first == "--" { arguments = arguments.dropFirst() }
        guard let entry = arguments.first, !entry.hasPrefix("-"), entry.contains("/") else { return nil }
        let script = String(entry).lowercased()
        if script.hasSuffix("/@google/gemini-cli/dist/index.js") || script.hasSuffix("/@google/gemini-cli/bundle/gemini.js") {
            return "gemini"
        }
        if script.hasSuffix("/@openai/codex/bin/codex.js") { return "codex" }
        if script.hasSuffix("/@anthropic-ai/claude-code/cli.js") { return "claude" }
        return providerForExecutable(String(entry))
    }

    public static func isGeminiDesktop(_ command: String, executablePath: String? = nil) -> Bool {
        executable(command, path: executablePath).lowercased().hasSuffix("/contents/macos/gemini")
    }

    static func executableName(_ path: String) -> String {
        path.split(separator: "/").last.map { $0.lowercased() } ?? ""
    }

    private static func providerForExecutable(_ path: String) -> String? {
        let name = executableName(path)
        switch name {
        case "agy", "antigravity": return "antigravity"
        case "codex": return "codex"
        case "gemini", "gemini-cli": return "gemini"
        case "claude", "claude-code": return "claude"
        case "cursor", "cursor-agent": return "cursor"
        case "grok": return "grok"
        case "grok bot", "grok-bot", "grokbot": return "grok-bot"
        default:
            if name.hasSuffix("-codex") { return "codex" }
            let location = path.lowercased()
            if location.hasSuffix("/share/claude/versions/" + name),
               name.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9a-z.+-]+)?$"#, options: .regularExpression) != nil {
                return "claude"
            }
            if name.hasPrefix("language_server") {
                if location.contains("/antigravity.app/") || location.contains("/antigravity/") {
                    return "antigravity"
                }
            }
            return nil
        }
    }

    public static func delegations(_ processes: [ProcSnapshot]) -> [SpawnEdge] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var edges: [SpawnEdge] = []
        var seen = Set<Int>()
        for process in processes {
            guard seen.insert(process.pid).inserted,
                  !ProcessLoadAnalyzer.isIgnoredProcess(process.command, executablePath: process.executablePath),
                  !ProcessLoadAnalyzer.isGUIHostProcess(process.command, executablePath: process.executablePath),
                  let worker = provider(of: process.command, executablePath: process.executablePath) else { continue }
            if worker == "antigravity" {
                let file = executable(process.command, path: process.executablePath)
                if executableName(file).hasPrefix("language_server")
                    || arguments(process.command, executable: file).first == "--hub" { continue }
            }
            var cursor = process.ppid
            var guardrail = 0
            while cursor > 1, guardrail < 16, let parent = byPID[cursor] {
                guardrail += 1
                if let boss = provider(of: parent.command, executablePath: parent.executablePath) {
                    if ProcessLoadAnalyzer.isIgnoredProcess(parent.command, executablePath: parent.executablePath) { break }
                    if boss != worker {
                        edges.append(SpawnEdge(fromProvider: boss, toProvider: worker, workerPID: process.pid, workerCommand: process.command, bossPID: parent.pid))
                        break
                    }
                }
                cursor = parent.ppid
            }
        }
        return edges
    }
}

public struct EdgeTracker: Equatable, Sendable {
    public var live: Set<String>
    public init(live: Set<String> = []) { self.live = live }

    public struct Change: Equatable {
        public var started: [SpawnEdge]
        public var ended: [SpawnEdge]
    }

    public mutating func update(_ edges: [SpawnEdge]) -> Change {
        let keys = Set(edges.map(\.key))
        let started = edges.filter { !live.contains($0.key) }
        let ended = live.subtracting(keys).map { parseKey($0) }
        live = keys
        return Change(started: started, ended: ended)
    }

    private func parseKey(_ key: String) -> SpawnEdge {
        let chunks = key.split(separator: "#", maxSplits: 1).map(String.init)
        let route = chunks.first ?? ""
        let pid = Int(chunks.count > 1 ? chunks[1] : "") ?? 0
        let parts = route.components(separatedBy: "->")
        return SpawnEdge(
            fromProvider: parts.first ?? "custom",
            toProvider: parts.count > 1 ? parts[1] : "custom",
            workerPID: pid,
            workerCommand: ""
        )
    }
}

public struct CodexTurn: Equatable, Sendable {
    public var sessionID: String
    public var prompt: String
    public var phase: TurtleEventType
    public var automated: Bool

    public init(sessionID: String, prompt: String, phase: TurtleEventType, automated: Bool) {
        self.sessionID = sessionID
        self.prompt = prompt
        self.phase = phase
        self.automated = automated
    }

    public func isCurrentlyWorking(ageSeconds: TimeInterval, isOpen: Bool) -> Bool {
        phase == .working && (isOpen || ageSeconds < 300)
    }
}

public enum CodexRollout {
    private static let activeEventNames: Set<String> = [
        "function_call", "function_call_output",
        "custom_tool_call", "custom_tool_call_output",
        "reasoning", "agent_reasoning",
        "exec_command", "exec_command_begin", "exec_command_end",
        "agent_message", "token_count", "response_item",
        "turn_started", "task_started", "user_message",
    ]

    private static let eventPrefix = try? NSRegularExpression(
        pattern: #"^\s*\{\s*(?:"timestamp"\s*:\s*"[^"]*"\s*,\s*)?"type"\s*:\s*"event_msg"\s*,\s*"payload"\s*:\s*\{\s*"type"\s*:\s*"([a-z_]+)""#
    )

    public static func lifecyclePhase(recordPrefix: String) -> TurtleEventType? {
        // Large or incompletely written event records still have the structured event envelope.
        if let eventPrefix,
           let match = eventPrefix.firstMatch(in: recordPrefix, range: NSRange(recordPrefix.startIndex..., in: recordPrefix)),
           let range = Range(match.range(at: 1), in: recordPrefix) {
            return lifecyclePhase(eventName: String(recordPrefix[range]))
        }
        guard let row = JSONValue.object(from: Data(recordPrefix.utf8)) else { return nil }
        let payload = JSONValue.dictionary(row["payload"]) ?? row
        let event = JSONValue.string(payload["type"]) ?? JSONValue.string(row["type"]) ?? ""
        return lifecyclePhase(eventName: event.lowercased())
    }

    private static func lifecyclePhase(eventName: String) -> TurtleEventType? {
        switch eventName {
        case "task_complete", "turn_complete", "task_completed", "turn_aborted": return .done
        case "error", "task_failed", "turn_failed": return .failed
        case "task_started", "turn_started", "user_message": return .working
        default: return nil
        }
    }

    public static func parse(jsonl: String, fallbackSessionID: String = "", includePrompt: Bool = true) -> CodexTurn? {
        var sessionID = ""
        var prompt = ""
        var phase: TurtleEventType?
        var automated = false
        for raw in jsonl.split(whereSeparator: \.isNewline) {
            guard let data = String(raw).data(using: .utf8), let object = JSONValue.object(from: data) else { continue }
            let type = JSONValue.string(object["type"]) ?? ""
            let payload = JSONValue.dictionary(object["payload"]) ?? object
            if type == "session_meta" || JSONValue.string(payload["type"]) == "session_meta" {
                sessionID = JSONValue.string(payload["id"]) ?? JSONValue.string(object["id"]) ?? sessionID
                let source = (JSONValue.string(payload["source"]) ?? JSONValue.string(payload["originator"]) ?? "").lowercased()
                if source.contains("exec") || source.contains("agent") || source.contains("subagent") || source.contains("sdk") {
                    automated = true
                }
            }
            let eventName = (JSONValue.string(payload["type"]) ?? type).lowercased()
            let topType = type.lowercased()
            if includePrompt, prompt.isEmpty, let text = userText(payload) ?? userText(object) {
                prompt = text
            }
            if let lifecycle = lifecyclePhase(eventName: eventName) {
                phase = lifecycle
            } else if (phase == nil || phase == .working)
                        && (activeEventNames.contains(eventName) || activeEventNames.contains(topType)) {
                phase = .working
            }
        }
        guard phase != nil || !prompt.isEmpty else { return nil }
        let resolvedID: String
        if !sessionID.isEmpty {
            resolvedID = sessionID
        } else if !fallbackSessionID.isEmpty {
            resolvedID = fallbackSessionID
        } else {
            resolvedID = shortHash(prompt)
        }
        let resolvedPrompt = prompt.isEmpty ? "长任务进行中" : TurtleText.snippet(prompt, limit: 80)
        return CodexTurn(sessionID: resolvedID, prompt: resolvedPrompt, phase: phase ?? .working, automated: automated)
    }

    private static func userText(_ object: [String: Any]) -> String? {
        if let message = JSONValue.string(object["message"]), JSONValue.string(object["type"]) == "user_message" || object["message"] != nil && JSONValue.string(object["role"]) == nil {
            if JSONValue.string(object["type"]) == "user_message" { return message }
        }
        if JSONValue.string(object["type"]) == "user_message" {
            return JSONValue.string(object["message"]) ?? JSONValue.string(object["text"])
        }
        if JSONValue.string(object["role"]) == "user" {
            if let text = JSONValue.string(object["text"]) ?? JSONValue.string(object["content"]) { return text }
            if let content = JSONValue.array(object["content"]) {
                for item in content {
                    guard let piece = JSONValue.dictionary(item) else { continue }
                    if let text = JSONValue.string(piece["text"]) { return text }
                }
            }
        }
        return nil
    }
}

public enum AntigravityActivity {
    public static func hasRunningStep(in transcript: String, modifiedAt: Date, processStartedAt: Date?) -> Bool {
        guard let processStartedAt, processStartedAt <= modifiedAt else { return false }
        var latest: (index: Int, status: String)?
        for line in transcript.split(whereSeparator: \.isNewline) {
            guard let row = JSONValue.object(from: Data(line.utf8)),
                  JSONValue.string(row["source"]) == "MODEL",
                  let index = row["step_index"] as? Int,
                  let status = JSONValue.string(row["status"]),
                  latest.map({ index >= $0.index }) ?? true else { continue }
            latest = (index, status)
        }
        return latest?.status == "RUNNING"
    }

    public static func isInterestingPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        guard lower.contains("antigravity") else { return false }
        return lower.contains("conversation") || lower.contains("/brain") || lower.hasSuffix(".db") || lower.contains("brain")
    }

    public static func isRunning(_ processList: String) -> Bool {
        ProcessTree.parse(processList).contains { ProcessTree.provider(of: $0.command) == "antigravity" }
    }
}

public struct IdleMoment: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case greet
        case cheer
    }

    public var kind: Kind
    public var leftID: String
    public var rightID: String
    public var text: String
    public var reply: String

    public init(kind: Kind, leftID: String, rightID: String, text: String, reply: String = "") {
        self.kind = kind
        self.leftID = leftID
        self.rightID = rightID
        self.text = text
        self.reply = reply.isEmpty ? (kind == .cheer ? "谢谢你～" : "你好你好～") : reply
    }
}

public enum IdleSocial {
    private static let greetPairs: [(String, String)] = [
        ("你好呀", "你好你好～"),
        ("今天额度够用吗？", "还挺充裕的！"),
        ("一起晒太阳呀～", "暖洋洋的好舒服"),
        ("要一起去兜风吗？", "走起走起！"),
    ]

    public static func consider(
        turtles: [(id: String, x: Double, y: Double, tucked: Bool)],
        now: Date,
        last: Date?,
        enabled: Bool,
        minInterval: TimeInterval = 18
    ) -> IdleMoment? {
        guard enabled, turtles.count >= 2 else { return nil }
        if let last, now.timeIntervalSince(last) < minInterval { return nil }
        if let sleeper = turtles.first(where: \.tucked),
           let friend = turtles.filter({ !$0.tucked && $0.id != sleeper.id }).min(by: { distance($0, sleeper) < distance($1, sleeper) }),
           distance(friend, sleeper) < 180 {
            return IdleMoment(kind: .cheer, leftID: friend.id, rightID: sleeper.id, text: "很快就重生啦", reply: "谢谢你～")
        }
        var best: (Double, String, String)?
        for i in 0..<turtles.count {
            for j in (i + 1)..<turtles.count {
                if turtles[i].tucked || turtles[j].tucked { continue }
                let gap = hypot(turtles[i].x - turtles[j].x, turtles[i].y - turtles[j].y)
                if gap < 110, best == nil || gap < best!.0 {
                    best = (gap, turtles[i].id, turtles[j].id)
                }
            }
        }
        guard let best else { return nil }
        let idx = abs(Int(now.timeIntervalSince1970)) % greetPairs.count
        let pair = greetPairs[idx]
        // Keep the classic greeting for deterministic tests when idx == 0, or cycle naturally on live runs.
        return IdleMoment(kind: .greet, leftID: best.1, rightID: best.2, text: idx == 0 ? "你好呀" : pair.0, reply: idx == 0 ? "你好你好～" : pair.1)
    }

    private static func distance(_ a: (id: String, x: Double, y: Double, tucked: Bool), _ b: (id: String, x: Double, y: Double, tucked: Bool)) -> Double {
        hypot(a.x - b.x, a.y - b.y)
    }
}
