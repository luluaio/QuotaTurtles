import Foundation

public enum ChineseFormat {
    public static func percent(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        return "\(rounded)%"
    }

    public static func usd(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }

    public static func countdown(until date: Date, now: Date) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.down))
        if L10n.isEnglish {
            if seconds <= 0 { return "Respawning soon" }
            return "Respawns in \(compactDuration(until: date, now: now))"
        }
        if seconds <= 0 { return "即将重生" }
        if seconds < 60 { return "不到 1 分钟后重生" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟后重生" }
        let hours = minutes / 60
        let mins = minutes % 60
        if hours < 24 {
            if mins == 0 { return "\(hours) 小时后重生" }
            return "\(hours) 小时 \(mins) 分后重生"
        }
        let days = hours / 24
        let remHours = hours % 24
        if remHours == 0 { return "\(days) 天后重生" }
        return "\(days) 天 \(remHours) 小时后重生"
    }

    /// Prominent line drawn on a turtle whose quota is empty.
    public static func recoveryCountdown(until date: Date, now: Date) -> String {
        if L10n.isEnglish {
            if date.timeIntervalSince(now) <= 0 { return "⏳ Respawning soon" }
            return "⏳ Respawns in \(compactDuration(until: date, now: now))"
        }
        if date.timeIntervalSince(now) <= 0 { return "⏳ 即将重生" }
        return "⏳ \(compactDuration(until: date, now: now))后重生"
    }

    public static func compactDuration(until date: Date, now: Date) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.down))
        if L10n.isEnglish {
            if seconds <= 0 { return "soon" }
            if seconds < 60 { return "<1m" }
            let m = seconds / 60, h = m / 60, d = h / 24
            if m < 60 { return "\(m)m" }
            if h < 24 { return m % 60 == 0 ? "\(h)h" : "\(h)h \(m % 60)m" }
            return h % 24 == 0 ? "\(d)d" : "\(d)d \(h % 24)h"
        }
        if seconds <= 0 { return "即将" }
        if seconds < 60 { return "不到1分钟" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)分钟" }
        let hours = minutes / 60
        let mins = minutes % 60
        if hours < 24 {
            if mins == 0 { return "\(hours)小时" }
            return "\(hours)小时\(mins)分"
        }
        let days = hours / 24
        let remHours = hours % 24
        if remHours == 0 { return "\(days)天" }
        return "\(days)天\(remHours)小时"
    }

    public static func clock(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = L10n.isEnglish ? "MMM d HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    public static func resetLine(until date: Date, now: Date, timeZone: TimeZone) -> String {
        "\(clock(date, timeZone: timeZone)) · \(countdown(until: date, now: now))"
    }

    public static func age(since date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date).rounded(.down))
        if L10n.isEnglish {
            if seconds < 45 { return "just now" }
            if seconds < 3600 { return "\(max(1, seconds / 60)) min ago" }
            if seconds < 86_400 { return "\(seconds / 3600) h ago" }
            return "\(seconds / 86_400) d ago"
        }
        if seconds < 45 { return "刚刚" }
        if seconds < 90 { return "1 分钟前" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if seconds < 86_400 { return "\(seconds / 3600) 小时前" }
        return "\(seconds / 86_400) 天前"
    }

    public static func shortAccount(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "账号" }
        let local: String
        if let at = trimmed.firstIndex(of: "@") {
            local = String(trimmed[..<at])
        } else {
            local = trimmed
        }
        if local.isEmpty { return "账号" }
        if local.count <= 16 { return local }
        return String(local.prefix(14)) + "…"
    }

    public static func turtleTitle(providerName: String, accountLabel: String) -> String {
        "\(providerName) · \(shortAccount(accountLabel))"
    }
}

public func stableHash(_ string: String) -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in string.utf8 {
        hash ^= UInt64(byte)
        hash &*= 1_099_511_628_211
    }
    return hash
}

public func shortHash(_ string: String) -> String {
    String(stableHash(string), radix: 16)
}
