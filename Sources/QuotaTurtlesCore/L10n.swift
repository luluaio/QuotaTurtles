import Foundation

/// UI language: follows macOS by default; the nest popover can force 中文 or English.
/// Source strings stay Chinese; `L10n.render` turns them into English at display time
/// (whole-string table → patterns → known fragments), so switching is instant.
public enum UILanguage: String, CaseIterable, Sendable {
    case system, zh, en
}

public enum L10n {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _setting: UILanguage = .system
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    nonisolated(unsafe) private static var _cachedSystemIsChinese: Bool?

    public static var setting: UILanguage {
        get { lock.lock(); defer { lock.unlock() }; return _setting }
        set { lock.lock(); _setting = newValue; cache.removeAll(); lock.unlock() }
    }

    public static var systemIsChinese: Bool {
        lock.lock()
        if let hit = _cachedSystemIsChinese {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = (Locale.preferredLanguages.first ?? "zh").lowercased().hasPrefix("zh")
        lock.lock()
        _cachedSystemIsChinese = computed
        lock.unlock()
        return computed
    }

    public static func refreshSystemLocale() {
        let computed = (Locale.preferredLanguages.first ?? "zh").lowercased().hasPrefix("zh")
        lock.lock()
        _cachedSystemIsChinese = computed
        cache.removeAll()
        lock.unlock()
    }

    public static var isEnglish: Bool {
        switch setting {
        case .en: return true
        case .zh: return false
        case .system: return !systemIsChinese
        }
    }

    /// Static string lookup (exact match only).
    public static func t(_ zh: String) -> String {
        guard isEnglish else { return zh }
        return L10nTable.exact[zh] ?? render(zh)
    }

    /// Full rendering of any UI string (static or composed).
    public static func render(_ text: String) -> String {
        guard isEnglish, containsCJK(text) else { return text }
        lock.lock()
        if let hit = cache[text] { lock.unlock(); return hit }
        lock.unlock()
        let out = translate(text)
        lock.lock()
        if cache.count > 4000 { cache.removeAll() }
        cache[text] = out
        lock.unlock()
        return out
    }

    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
    }

    private static func translate(_ text: String) -> String {
        if let hit = L10nTable.exact[text] { return hit }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed != text, let hit = L10nTable.exact[trimmed] {
            let lead = text.prefix { $0 == " " }
            return String(lead) + hit
        }
        var s = text
        for (pattern, template) in L10nTable.patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(s.startIndex..., in: s)
            s = re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
        }
        for key in L10nTable.fragmentKeys where s.contains(key) {
            s = s.replacingOccurrences(of: key, with: L10nTable.exact[key] ?? L10nTable.fragments[key] ?? key)
        }
        for (zh, en) in L10nTable.punctuation {
            s = s.replacingOccurrences(of: zh, with: en)
        }
        if s.hasPrefix("respawns") { s = "R" + s.dropFirst() }
        return s
    }
}
