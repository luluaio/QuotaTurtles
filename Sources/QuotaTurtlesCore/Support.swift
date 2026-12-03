import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

public enum JSONValue {
    static func object(from data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func any(from data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data)
    }

    static func data(from object: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }

    public static func double(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() {
                return nil
            }
            #else
            if value is Bool { return nil }
            #endif
            return number.doubleValue
        }
        if let string = value as? String {
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() { return nil }
            #endif
            return number.stringValue
        }
        return nil
    }

    static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func array(_ value: Any?) -> [Any]? {
        value as? [Any]
    }

    public static func bool(_ value: Any?) -> Bool? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            #else
            if value is Bool { return number.boolValue }
            #endif
        }
        if let string = value as? String {
            switch string.lowercased() {
            case "true", "yes": return true
            case "false", "no": return false
            default: return nil
            }
        }
        return nil
    }
}

public enum DateParsing {
    public static func date(from value: Any?) -> Date? {
        guard let value else { return nil }
        if let date = value as? Date { return date }
        if let number = JSONValue.double(value) {
            if number > 1_000_000_000_000 {
                return Date(timeIntervalSince1970: number / 1000)
            }
            if number > 1_000_000_000 {
                return Date(timeIntervalSince1970: number)
            }
        }
        guard let string = JSONValue.string(value) else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        if let parsed = fractional.date(from: string) ?? basic.date(from: string) {
            return parsed
        }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.timeZone = TimeZone(identifier: "UTC")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssXXXXX"] {
            fallback.dateFormat = format
            if let parsed = fallback.date(from: string) { return parsed }
        }
        return nil
    }
}

public enum JWT {
    public static func payload(of token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        guard let data = base64URLDecode(String(parts[1])) else { return nil }
        return JSONValue.object(from: data)
    }

    public static func claim(_ payload: [String: Any], _ key: String) -> String? {
        JSONValue.string(payload[key])
    }

    public static func nestedClaim(_ payload: [String: Any], objectKey: String, field: String) -> String? {
        guard let object = JSONValue.dictionary(payload[objectKey]) else { return nil }
        return JSONValue.string(object[field])
    }

    public static func expiry(_ payload: [String: Any]) -> Date? {
        DateParsing.date(from: payload["exp"])
    }

    public static func email(from token: String) -> String? {
        guard let payload = payload(of: token) else { return nil }
        if let email = claim(payload, "email"), email.contains("@") { return email }
        return nestedClaim(payload, objectKey: "https://api.openai.com/profile", field: "email")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        var normalized = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }
}

public enum Redaction {
    public static func scrub(_ text: String) -> String {
        var result = text
        result = replace(result, pattern: "Bearer\\s+[A-Za-z0-9._~+/=-]{8,}", template: "Bearer [redacted]")
        result = replace(result, pattern: "eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}(?:\\.[A-Za-z0-9_-]+)?", template: "[jwt]")
        result = replace(result, pattern: "GOCSPX-[A-Za-z0-9_-]+", template: "[oauth-secret]")
        result = replace(
            result,
            pattern: "(?i)(refresh_token|access_token|client_secret|api[_-]?key)(=|:\\\")[^&\\\"\\s]+",
            template: "$1$2[redacted]"
        )
        return result
    }

    public static func headerValue(name: String, value: String) -> String {
        let lower = name.lowercased()
        let sensitive = ["authorization", "token", "secret", "api-key", "apikey", "cookie", "x-api-key"]
        if sensitive.contains(where: { lower.contains($0) }) {
            return "[redacted]"
        }
        if value.lowercased().contains("bearer ") || value.contains("eyJ") {
            return "[redacted]"
        }
        return value
    }

    public static func describeError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "请求超时（20 秒）"
            case .notConnectedToInternet:
                return "没有网络连接"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "无法连接到服务器"
            case .networkConnectionLost:
                return "网络连接中断"
            default:
                return "网络请求失败（\(urlError.code.rawValue)）"
            }
        }
        let message = scrub(error.localizedDescription)
        if message.isEmpty { return "请求失败" }
        return "请求失败：\(message)"
    }

    private static func replace(_ text: String, pattern: String, template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}

public func httpStatusMessage(provider: String, status: Int) -> String {
    switch status {
    case 401, 403:
        return "\(provider) 登录已失效（HTTP \(status)）。"
    case 429:
        return "\(provider) 请求过于频繁，请稍后再试。"
    default:
        return "\(provider) 额度接口暂时不可用（HTTP \(status)）。"
    }
}

public enum PercentMath {
    /// Accepts a 0...1 fraction or an already-scaled 0...100 percent.
    public static func remaining(fromFractionOrPercent value: Double) -> Double {
        if value >= 0 && value <= 1 {
            return clampPercent(value * 100)
        }
        return clampPercent(value)
    }
}

public func findEmail(in value: Any, depth: Int = 0) -> String? {
    if depth > 6 { return nil }
    if let dictionary = value as? [String: Any] {
        for key in ["email", "userEmail", "accountEmail"] {
            if let email = JSONValue.string(dictionary[key]), email.contains("@") {
                return email
            }
        }
        for child in dictionary.values {
            if let email = findEmail(in: child, depth: depth + 1) { return email }
        }
    } else if let array = value as? [Any] {
        for child in array {
            if let email = findEmail(in: child, depth: depth + 1) { return email }
        }
    }
    return nil
}

public func windowName(forSeconds seconds: Int?, primaryFallback: String) -> String {
    guard let seconds else { return primaryFallback }
    switch seconds {
    case 18_000: return "5小时"
    case 604_800: return "每周"
    case 2_592_000: return "30天"
    default:
        if seconds > 0 && seconds < 86_400 {
            return "\(max(1, seconds / 3600))小时"
        }
        if seconds >= 86_400 {
            return "\(max(1, seconds / 86_400))天"
        }
        return primaryFallback
    }
}
