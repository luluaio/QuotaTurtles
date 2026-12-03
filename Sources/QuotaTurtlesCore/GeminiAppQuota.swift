import Foundation

/// A flattened Accessibility node extracted from a window of the macOS Gemini desktop app.
public struct AXTextNode: Equatable, Sendable {
    public var role: String
    public var text: String
    public var progressFraction: Double?

    public init(role: String, text: String, progressFraction: Double? = nil) {
        self.role = role
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.progressFraction = progressFraction.map { min(1, max(0, $0)) }
    }
}

public struct GeminiAppWindow: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var remainingPercent: Double?
    public var usedPercent: Double?
    public var resetsAt: Date?
    public var limitWindowSeconds: Int?

    public init(
        id: String,
        name: String,
        remainingPercent: Double?,
        usedPercent: Double?,
        resetsAt: Date? = nil,
        limitWindowSeconds: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.remainingPercent = remainingPercent
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.limitWindowSeconds = limitWindowSeconds
    }
}

public struct GeminiAppDetail: Codable, Equatable, Sendable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

/// Cached display-only quota snapshot parsed from the Gemini desktop app's Usage Limits UI via Accessibility.
/// Never stores tokens, cookies, or credentials.
public struct GeminiAppSnapshot: Codable, Equatable, Sendable {
    private struct CacheRecord: Codable {
        // Version 1 snapshots originate from the page-scoped Accessibility reader.
        static let currentVersion = 2
        let version: Int
        let snapshot: GeminiAppSnapshot
    }

    public var accountLabel: String
    public var plan: String?
    public var windows: [GeminiAppWindow]
    public var details: [GeminiAppDetail]
    public var updatedAt: Date

    public init(
        accountLabel: String = "Gemini App",
        plan: String? = nil,
        windows: [GeminiAppWindow] = [],
        details: [GeminiAppDetail] = [],
        updatedAt: Date
    ) {
        self.accountLabel = accountLabel
        self.plan = plan
        self.windows = windows
        self.details = details
        self.updatedAt = updatedAt
    }

    public static func encodeJSON(_ snapshot: GeminiAppSnapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(CacheRecord(version: CacheRecord.currentVersion, snapshot: snapshot))
    }

    public static func decodeJSON(_ data: Data) -> GeminiAppSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(CacheRecord.self, from: data),
              record.version == CacheRecord.currentVersion else { return nil }
        return record.snapshot
    }

    public func toAccountQuota(now: Date, staleAfter: TimeInterval) -> AccountQuota {
        let isStale = now.timeIntervalSince(updatedAt) > staleAfter
        let mappedWindows = windows.map { w in
            QuotaWindow(
                id: w.id,
                name: w.name,
                usedPercent: w.usedPercent,
                remainingPercent: w.remainingPercent,
                resetsAt: w.resetsAt,
                limitWindowSeconds: w.limitWindowSeconds,
                usageKnown: w.remainingPercent != nil,
                meter: .percent
            )
        }
        let mappedDetails = details.map { QuotaDetail(label: $0.label, value: $0.value) }
        return AccountQuota(
            id: "gemini:app",
            providerID: "gemini",
            providerName: "Gemini",
            accountLabel: accountLabel.isEmpty ? "Gemini App" : accountLabel,
            plan: plan,
            windows: mappedWindows,
            details: mappedDetails,
            updatedAt: updatedAt,
            stale: isStale,
            errorMessage: isStale ? "请打开 Gemini App「用量限额」页面以刷新" : nil,
            source: "gemini-ax",
            origin: "accessibility"
        )
    }
}

public enum GeminiAppAccessibilityParser {
    private enum Section {
        case none
        case session
        case weekly
        case credits
    }

    private static let titleRoles: Set<String> = ["AXStaticText", "AXHeading"]
    private static let creditCount = #"(\d+(?:,\d{3})*(?:\.\d+)?)"#
    private static let creditLabel = #"(?:ai\s*点数|ai\s*credits|点数|credits|剩余点数)"#

    private static func isShortLabel(_ text: String, maxLen: Int = 48) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLen, !trimmed.contains("\n") else { return false }
        return true
    }

    public static func isUsagePageTitle(_ text: String) -> Bool {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "用量限额", "使用限额", "usage limits", "usage limit": return true
        default: return false
        }
    }

    /// The reader supplies nodes from one visible, identified Usage Limits pane.
    public static func parse(nodes: [AXTextNode], now: Date, timeZone: TimeZone = .current) -> GeminiAppSnapshot? {
        guard let titleIdx = nodes.firstIndex(where: { titleRoles.contains($0.role) && isUsagePageTitle($0.text) }) else {
            return nil
        }

        var section: Section = .none
        var sessionWindow: GeminiAppWindow?
        var weeklyWindow: GeminiAppWindow?
        var creditsDetail: GeminiAppDetail?
        var creditsPercentWindow: GeminiAppWindow?
        var accountEmail: String?
        var plan: String?

        func ensureSession() -> GeminiAppWindow {
            sessionWindow ?? GeminiAppWindow(
                id: "session",
                name: "当前用量",
                remainingPercent: nil,
                usedPercent: nil,
                resetsAt: nil,
                limitWindowSeconds: 18_000
            )
        }

        func ensureWeekly() -> GeminiAppWindow {
            weeklyWindow ?? GeminiAppWindow(
                id: "weekly",
                name: "每周",
                remainingPercent: nil,
                usedPercent: nil,
                resetsAt: nil,
                limitWindowSeconds: 604_800
            )
        }

        for node in nodes.dropFirst(titleIdx + 1) {
            let text = node.text
            let lower = text.lowercased()
            let isLabel = node.role == "AXStaticText" || node.role == "AXHeading"
            guard isLabel || node.role == "AXProgressIndicator" else { continue }
            guard isShortLabel(text, maxLen: 80) || node.progressFraction != nil else { continue }

            let creditText = isLabel ? parseCreditText(lower) : nil
            let creditRatio = isLabel && (section == .credits || lower.contains("credits") || lower.contains("点数"))
                ? firstRegexMatch(#"^(?:\#(creditLabel)\s*[:：]?\s*)?\#(creditCount)\s*/\s*\#(creditCount)$"#, in: lower)
                : nil
            if isLabel {
                if accountEmail == nil {
                    accountEmail = firstRegexMatch(#"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, in: text)?.first
                }
                switch lower {
                case "ai ultra", "google ai ultra": plan = "AI Ultra"
                case "ai pro", "google ai pro": plan = "AI Pro"
                case "当前用量", "5小时", "5 小时", "current usage", "session usage", "5-hour", "5-hour limit":
                    section = .session
                case "每周", "本周", "每周限额", "每周用量", "每周额度", "weekly", "weekly limit", "weekly usage", "7天", "7 天", "7-day", "7-day limit":
                    section = .weekly
                case "ai 点数", "ai点数", "ai credits", "点数", "credits", "剩余点数", "credits remaining":
                    section = .credits
                default:
                    if creditText != nil || creditRatio != nil { section = .credits }
                }
            }

            // Extract percentages from text or AXProgressIndicator
            if section == .session || section == .weekly {
                if let parsedPct = parsePercent(node: node) {
                    if section == .session {
                        var w = ensureSession()
                        if w.remainingPercent == nil {
                            w.remainingPercent = parsedPct.remaining
                            w.usedPercent = parsedPct.used
                            sessionWindow = w
                        }
                    } else {
                        var w = ensureWeekly()
                        if w.remainingPercent == nil {
                            w.remainingPercent = parsedPct.remaining
                            w.usedPercent = parsedPct.used
                            weeklyWindow = w
                        }
                    }
                }
                if isLabel, isResetLabel(lower), let resetDate = parseResetDate(text: text, now: now, timeZone: timeZone) {
                    if section == .session {
                        var w = ensureSession()
                        if w.resetsAt == nil {
                            w.resetsAt = resetDate
                            sessionWindow = w
                        }
                    } else {
                        var w = ensureWeekly()
                        if w.resetsAt == nil {
                            w.resetsAt = resetDate
                            weeklyWindow = w
                        }
                    }
                }
            } else if section == .credits {
                if creditsDetail == nil {
                    if let ratio = creditRatio {
                        let lhs = Double(ratio[1].replacingOccurrences(of: ",", with: ""))
                        let rhs = Double(ratio[2].replacingOccurrences(of: ",", with: ""))
                        creditsDetail = GeminiAppDetail(label: "AI 点数", value: "\(ratio[1]) / \(ratio[2])")
                        if let lhs, let rhs, rhs > 0 {
                            let rem = clampPercent((lhs / rhs) * 100.0)
                            creditsPercentWindow = GeminiAppWindow(
                                id: "ai-credits",
                                name: "AI 点数",
                                remainingPercent: rem,
                                usedPercent: remainingFromUsed(rem),
                                resetsAt: nil,
                                limitWindowSeconds: nil
                            )
                        }
                    } else if let count = creditText ?? firstRegexMatch(#"^\#(creditCount)$"#, in: lower)?[1] {
                        creditsDetail = GeminiAppDetail(label: "AI 点数", value: count)
                    }
                }
                if let parsedPct = parsePercent(node: node), creditsPercentWindow == nil {
                    creditsPercentWindow = GeminiAppWindow(
                        id: "ai-credits",
                        name: "AI 点数",
                        remainingPercent: parsedPct.remaining,
                        usedPercent: parsedPct.used,
                        resetsAt: nil,
                        limitWindowSeconds: nil
                    )
                }
            }
        }

        var windows: [GeminiAppWindow] = []
        if let s = sessionWindow, s.remainingPercent != nil { windows.append(s) }
        if let w = weeklyWindow, w.remainingPercent != nil { windows.append(w) }
        if windows.isEmpty, let c = creditsPercentWindow, c.remainingPercent != nil {
            windows.append(c)
        }
        var details: [GeminiAppDetail] = []
        if let creditsDetail { details.append(creditsDetail) }

        guard !windows.isEmpty || !details.isEmpty else { return nil }
        return GeminiAppSnapshot(
            accountLabel: accountEmail ?? "Gemini App",
            plan: plan,
            windows: windows,
            details: details,
            updatedAt: now
        )
    }

    private static func parseCreditText(_ lower: String) -> String? {
        guard lower.contains("credits") || lower.contains("credit ") || lower.contains("点数") else { return nil }
        return firstRegexMatch(#"^\#(creditLabel)\s*[:：]?\s*\#(creditCount)$"#, in: lower)?[1]
            ?? firstRegexMatch(#"^\#(creditCount)\s*credits?\s+remaining$"#, in: lower)?[1]
    }

    private static func isResetLabel(_ lower: String) -> Bool {
        lower.hasPrefix("重置") || lower.hasPrefix("刷新时间") || lower.hasPrefix("恢复时间")
            || lower.hasSuffix("后重置") || lower.hasSuffix("后刷新") || lower.hasSuffix("后恢复")
            || lower.hasPrefix("resets ") || lower.hasPrefix("reset ") || lower.hasPrefix("refreshes ")
            || firstRegexMatch(#"^(?:今天|明天|today|tomorrow)\s*\d{1,2}:\d{2}(?:\s*(?:am|pm))?$"#, in: lower) != nil
    }

    private static func parsePercent(node: AXTextNode) -> (remaining: Double, used: Double)? {
        let lower = node.text.lowercased()
        let isExplicitRemaining = lower.contains("剩") || lower.contains("remaining") || lower.contains("left")
        let isExplicitUsed = lower.contains("已用") || lower.contains("已使用") || lower.contains("used")

        if let match = firstRegexMatch(#"^(?:(?:已使用|已用|剩余|used|remaining|left)\s*[:：]?\s*)?(\d+(?:\.\d+)?)\s*[%％](?:\s*(?:used|remaining|left))?$"#, in: lower),
           let value = Double(match[1]), (0...100).contains(value) {
            if isExplicitRemaining && !isExplicitUsed {
                return (value, remainingFromUsed(value))
            } else {
                // Default in "Current usage / Weekly limit" sections is used percent.
                return (remainingFromUsed(value), value)
            }
        }
        if node.role == "AXProgressIndicator", let frac = node.progressFraction {
            let pct = clampPercent(frac * 100.0)
            if isExplicitRemaining && !isExplicitUsed {
                return (pct, remainingFromUsed(pct))
            }
            return (remainingFromUsed(pct), pct)
        }
        return nil
    }

    public static func parseResetDate(text: String, now: Date, timeZone: TimeZone = .current) -> Date? {
        let lower = text.lowercased()
        let hasCue = lower.contains("重置") || lower.contains("刷新") || lower.contains("恢复")
            || lower.contains("重生") || lower.contains("reset") || lower.contains("refresh")
            || lower.contains("今天") || lower.contains("明天") || lower.contains("today") || lower.contains("tomorrow")
        guard hasCue else { return nil }

        // 1. Relative durations (Chinese & English)
        if let m = firstRegexMatch(#"(\d+)\s*天\s*(\d+)\s*小时"#, in: lower), m.count >= 3,
           let d = Double(m[1]), let h = Double(m[2]) {
            return now.addingTimeInterval((d * 24 + h) * 3600)
        }
        if let m = firstRegexMatch(#"(\d+)\s*小时\s*(\d+)\s*分"#, in: lower), m.count >= 3,
           let h = Double(m[1]), let min = Double(m[2]) {
            return now.addingTimeInterval(h * 3600 + min * 60)
        }
        if let m = firstRegexMatch(#"(\d+)\s*天"#, in: lower), m.count >= 2, let d = Double(m[1]) {
            return now.addingTimeInterval(d * 86_400)
        }
        if let m = firstRegexMatch(#"(\d+)\s*小时"#, in: lower), m.count >= 2, let h = Double(m[1]) {
            return now.addingTimeInterval(h * 3600)
        }
        if let m = firstRegexMatch(#"(\d+)\s*分钟?"#, in: lower), m.count >= 2, let min = Double(m[1]) {
            return now.addingTimeInterval(min * 60)
        }
        if let m = firstRegexMatch(#"(\d+)\s*d\s*(\d+)\s*h"#, in: lower), m.count >= 3,
           let d = Double(m[1]), let h = Double(m[2]) {
            return now.addingTimeInterval((d * 24 + h) * 3600)
        }
        if let m = firstRegexMatch(#"(\d+)\s*h\s*(\d+)\s*m"#, in: lower), m.count >= 3,
           let h = Double(m[1]), let min = Double(m[2]) {
            return now.addingTimeInterval(h * 3600 + min * 60)
        }
        if let m = firstRegexMatch(#"\b(\d+)\s*d\b"#, in: lower), m.count >= 2, let d = Double(m[1]) {
            return now.addingTimeInterval(d * 86_400)
        }
        if let m = firstRegexMatch(#"\b(\d+)\s*h\b"#, in: lower), m.count >= 2, let h = Double(m[1]) {
            return now.addingTimeInterval(h * 3600)
        }
        if let m = firstRegexMatch(#"\b(\d+)\s*m(?:in)?\b"#, in: lower), m.count >= 2, let min = Double(m[1]) {
            return now.addingTimeInterval(min * 60)
        }

        // 2. Calendar / weekday / clock timestamps
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        if let m = firstRegexMatch(#"(\d{1,2})\s*月\s*(\d{1,2})\s*日\s*(\d{1,2}):(\d{2})"#, in: text), m.count >= 5,
           let month = Int(m[1]), let day = Int(m[2]), let hour = Int(m[3]), let minute = Int(m[4]) {
            var comps = calendar.dateComponents([.year], from: now)
            comps.month = month; comps.day = day; comps.hour = hour; comps.minute = minute; comps.second = 0
            if var candidate = calendar.date(from: comps) {
                if candidate < now.addingTimeInterval(-3600) {
                    candidate = calendar.date(byAdding: .year, value: 1, to: candidate) ?? candidate
                }
                return candidate
            }
        }

        // Gemini can join the date and clock without a separator (e.g. 12月 316:29).
        // Check the entire suffix before falling back to a time-only label.
        if firstRegexMatch(#"[0-9]{1,2}\s*月"#, in: text) != nil {
            return parseCompactChineseDate(text, calendar: calendar, now: now)
        }

        let zhWeekdays: [(String, Int)] = [
            ("周日", 1), ("星期日", 1), ("星期天", 1), ("周天", 1),
            ("周一", 2), ("星期一", 2),
            ("周二", 3), ("星期二", 3),
            ("周三", 4), ("星期三", 4),
            ("周四", 5), ("星期四", 5),
            ("周五", 6), ("星期五", 6),
            ("周六", 7), ("星期六", 7),
        ]
        for (wdWord, wdNum) in zhWeekdays {
            if lower.contains(wdWord),
               let m = firstRegexMatch(#"(\d{1,2}):(\d{2})"#, in: lower), m.count >= 3,
               let hour = Int(m[1]), let minute = Int(m[2]) {
                var target = calendar.dateComponents([.year, .month, .day], from: now)
                target.hour = hour; target.minute = minute; target.second = 0
                if let todayAt = calendar.date(from: target) {
                    let curWD = calendar.component(.weekday, from: now)
                    var deltaDays = (wdNum - curWD + 7) % 7
                    if deltaDays == 0 && todayAt <= now { deltaDays = 7 }
                    if let candidate = calendar.date(byAdding: .day, value: deltaDays, to: todayAt) {
                        return candidate
                    }
                }
            }
        }

        let enWeekdays: [(String, Int)] = [
            ("sunday", 1), ("sun", 1), ("monday", 2), ("mon", 2), ("tuesday", 3), ("tue", 3),
            ("wednesday", 4), ("wed", 4), ("thursday", 5), ("thu", 5), ("friday", 6), ("fri", 6), ("saturday", 7), ("sat", 7),
        ]
        for (wdWord, wdNum) in enWeekdays {
            if firstRegexMatch(#"\b\#(wdWord)\b"#, in: lower) != nil,
               let m = firstRegexMatch(#"(\d{1,2}):(\d{2})(?:\s*(am|pm))?"#, in: lower), m.count >= 4,
               let rawHour = Int(m[1]), let minute = Int(m[2]) {
                var hour = rawHour
                if m[3] == "pm" && hour < 12 { hour += 12 }
                if m[3] == "am" && hour == 12 { hour = 0 }
                var target = calendar.dateComponents([.year, .month, .day], from: now)
                target.hour = hour; target.minute = minute; target.second = 0
                if let todayAt = calendar.date(from: target) {
                    let curWD = calendar.component(.weekday, from: now)
                    var deltaDays = (wdNum - curWD + 7) % 7
                    if deltaDays == 0 && todayAt <= now { deltaDays = 7 }
                    if let candidate = calendar.date(byAdding: .day, value: deltaDays, to: todayAt) {
                        return candidate
                    }
                }
            }
        }

        let enFormats = ["MMM d, h:mm a", "MMM d h:mm a", "MMM d 'at' h:mm a", "MMM d, HH:mm", "MMM d HH:mm"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        for fmt in enFormats {
            df.dateFormat = fmt
            if let m = firstRegexMatch(#"[A-Za-z]{3}\s+\d{1,2},?\s+(?:at\s+)?\d{1,2}:\d{2}(?:\s*[APap][Mm])?"#, in: text),
               var parsed = df.date(from: m[0]) {
                let year = calendar.component(.year, from: now)
                var c = calendar.dateComponents([.month, .day, .hour, .minute], from: parsed)
                c.year = year
                if var d = calendar.date(from: c) {
                    if d < now.addingTimeInterval(-3600) {
                        d = calendar.date(byAdding: .year, value: 1, to: d) ?? d
                    }
                    parsed = d
                    return parsed
                }
            }
        }

        if let m = firstRegexMatch(#"(?:(今天|明天|today|tomorrow)\s*)?(\d{1,2}):(\d{2})(?:\s*(am|pm))?"#, in: lower), m.count >= 4,
           let rawHour = Int(m[2]), let minute = Int(m[3]) {
            var hour = rawHour
            let ampm = m[4]
            if ampm == "pm" && hour < 12 { hour += 12 }
            if ampm == "am" && hour == 12 { hour = 0 }
            let dayWord = m[1]
            var comps = calendar.dateComponents([.year, .month, .day], from: now)
            comps.hour = hour; comps.minute = minute; comps.second = 0
            if var candidate = calendar.date(from: comps) {
                if dayWord == "明天" || dayWord == "tomorrow" {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                } else if dayWord.isEmpty && candidate <= now {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                }
                return candidate
            }
        }
        return nil
    }

    /// The undelimited month label is used for upcoming quotas. Accept only a
    /// single real date within the next calendar week, including year rollover.
    private static func parseCompactChineseDate(_ text: String, calendar: Calendar, now: Date) -> Date? {
        guard let match = firstRegexMatch(#"(?<![0-9])([0-9]{1,2})\s*月\s*([0-9]{2,4}|[0-9]{1,2}\s+[0-9]{1,2}):([0-9]{2})\s*$"#, in: text),
              let month = Int(match[1]), (1...12).contains(month),
              let minute = Int(match[3]), (0...59).contains(minute),
              let end = calendar.date(byAdding: .day, value: 7, to: now) else { return nil }
        let parts = match[2].split(whereSeparator: \.isWhitespace)
        let digits = match[2]
        let splits: [(Substring, Substring)]
        if parts.count == 2 {
            splits = [(parts[0], parts[1])]
        } else {
            splits = (1..<digits.count).map { (digits.prefix($0), digits.dropFirst($0)) }
        }

        let year = calendar.component(.year, from: now)
        let earliest = now.addingTimeInterval(-60)
        let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute]
        var candidates = Set<Date>()
        for (dayText, hourText) in splits {
            guard dayText.count <= 2, hourText.count <= 2,
                  let day = Int(dayText), (1...31).contains(day),
                  let hour = Int(hourText), (0...23).contains(hour) else { continue }
            for candidateYear in year...(year + 1) {
                let parts = DateComponents(year: candidateYear, month: month, day: day, hour: hour, minute: minute)
                guard let date = calendar.date(from: parts), date >= earliest, date <= end,
                      calendar.dateComponents(fields, from: date) == parts else { continue }
                candidates.insert(date)
            }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func firstRegexMatch(_ pattern: String, in text: String, caseInsensitive: Bool = false) -> [String]? {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = re.firstMatch(in: text, range: range) else { return nil }
        var groups: [String] = []
        for idx in 0..<match.numberOfRanges {
            let r = match.range(at: idx)
            if r.location == NSNotFound {
                groups.append("")
            } else if let swiftRange = Range(r, in: text) {
                groups.append(String(text[swiftRange]))
            }
        }
        return groups
    }
}
