import Foundation

public enum QuotaCadence: String, Equatable, Sendable {
    case session
    case weekly
    case monthly
    case other

    public static func detect(name: String, limitWindowSeconds: Int?) -> QuotaCadence {
        let lower = name.lowercased()
        if lower.contains("5小时") || lower.contains("5h") || lower.contains("session") || lower.contains("小时") && !lower.contains("每周") && (limitWindowSeconds ?? 18_000) < 86_400 {
            if lower.contains("30") || lower.contains("月") { /* fall through */ } else if (limitWindowSeconds ?? 0) < 86_400 || lower.contains("5小时") || lower.contains("小时") {
                if lower.contains("周") || lower.contains("week") { return .weekly }
                if lower.contains("月") || lower.contains("month") { return .monthly }
                return .session
            }
        }
        if lower.contains("每周") || lower.contains("weekly") || lower.contains("week") {
            return .weekly
        }
        if lower.contains("每月") || lower.contains("30天") || lower.contains("monthly") || lower.contains("month") {
            return .monthly
        }
        if let seconds = limitWindowSeconds {
            if seconds >= 20 * 86_400 { return .monthly }
            if seconds >= 5 * 86_400 { return .weekly }
            if seconds > 0 && seconds < 86_400 { return .session }
        }
        return .other
    }

    public var losesUnusedQuota: Bool {
        self == .weekly || self == .monthly
    }
}

public enum ReminderTier: String, Equatable, Sendable, Codable {
    case soon
    case urgent
}

public struct ReminderPolicy: Equatable, Sendable {
    public var enabled: Bool
    public var soonWithin: TimeInterval
    public var soonRemaining: Double
    public var urgentWithin: TimeInterval
    public var urgentRemaining: Double

    public init(
        enabled: Bool = true,
        soonWithin: TimeInterval = 24 * 3600,
        soonRemaining: Double = 40,
        urgentWithin: TimeInterval = 6 * 3600,
        urgentRemaining: Double = 25
    ) {
        self.enabled = enabled
        self.soonWithin = soonWithin
        self.soonRemaining = soonRemaining
        self.urgentWithin = urgentWithin
        self.urgentRemaining = urgentRemaining
    }

    public static let `default` = ReminderPolicy()
}

public struct UseItReminder: Equatable, Sendable {
    public var specID: String
    public var tier: ReminderTier
    public var remainingPercent: Double
    public var resetsAt: Date
    public var message: String
    public var cycleKey: String

    public init(specID: String, tier: ReminderTier, remainingPercent: Double, resetsAt: Date, message: String, cycleKey: String) {
        self.specID = specID
        self.tier = tier
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.message = message
        self.cycleKey = cycleKey
    }
}

public struct ReminderLog: Equatable, Sendable, Codable {
    public var fired: [String]
    public var snoozeUntil: [String: Date]

    public init(fired: [String] = [], snoozeUntil: [String: Date] = [:]) {
        self.fired = fired
        self.snoozeUntil = snoozeUntil
    }

    public func hasFired(_ key: String) -> Bool {
        fired.contains(key)
    }

    public func isSnoozed(specID: String, now: Date) -> Bool {
        guard let until = snoozeUntil[specID] else { return false }
        return until > now
    }

    public mutating func markFired(_ key: String) {
        if !fired.contains(key) {
            fired.append(key)
        }
        if fired.count > 400 {
            fired.removeFirst(fired.count - 400)
        }
    }

    public mutating func snooze(specID: String, until: Date) {
        snoozeUntil[specID] = until
    }
}

public enum ReminderEngine {
    public static func consider(
        spec: TurtleSpec,
        now: Date,
        policy: ReminderPolicy,
        log: ReminderLog,
        notify: Bool
    ) -> UseItReminder? {
        guard policy.enabled, !spec.stale, !spec.tucked else { return nil }
        guard QuotaCadence.detect(name: spec.windowName, limitWindowSeconds: spec.limitWindowSeconds).losesUnusedQuota else {
            return nil
        }
        guard let remaining = spec.remainingPercent, let resets = spec.resetsAt else { return nil }
        let left = resets.timeIntervalSince(now)
        guard left > 0 else { return nil }
        if log.isSnoozed(specID: spec.id, now: now) { return nil }
        let tier: ReminderTier?
        if left <= policy.urgentWithin && remaining + 0.001 >= policy.urgentRemaining {
            tier = .urgent
        } else if left <= policy.soonWithin && remaining + 0.001 >= policy.soonRemaining {
            tier = .soon
        } else {
            tier = nil
        }
        guard let tier else { return nil }
        let key = "\(spec.id)|\(tier.rawValue)|\(Int(resets.timeIntervalSince1970))"
        if notify && log.hasFired(key) { return nil }
        let rounded = Int(remaining.rounded())
        let when = ChineseFormat.compactDuration(until: resets, now: now)
        let lead = tier == .urgent ? "马上用掉！" : "快用掉！"
        return UseItReminder(
            specID: spec.id,
            tier: tier,
            remainingPercent: remaining,
            resetsAt: resets,
            message: "\(lead)还剩 \(rounded)%，\(when)后重生",
            cycleKey: key
        )
    }
}
