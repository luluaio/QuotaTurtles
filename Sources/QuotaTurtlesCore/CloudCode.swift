import Foundation

public enum QuotaGrouping: Equatable, Sendable {
    case antigravityPools
    case geminiTiers
}

public struct ParsedQuota: Equatable, Sendable {
    public var windows: [QuotaWindow]
    public var measured: Bool
    public var plan: String?

    public init(windows: [QuotaWindow], measured: Bool, plan: String? = nil) {
        self.windows = windows
        self.measured = measured
        self.plan = plan
    }
}

public struct CodeAssistProfile: Equatable, Sendable {
    public var projectID: String?
    public var plan: String?
    public var consumerDeprecated: Bool

    public init(projectID: String? = nil, plan: String? = nil, consumerDeprecated: Bool = false) {
        self.projectID = projectID
        self.plan = plan
        self.consumerDeprecated = consumerDeprecated
    }
}

public enum CloudCode {
    public static let summaryURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    public static let quotaURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!
    public static let loadURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    public static let modelsURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!
    public static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    public static let userInfoURL = URL(string: "https://www.googleapis.com/oauth2/v3/userinfo")!

    public static var userAgent: String {
        #if arch(arm64)
        return "antigravity/hub/2.9.1 darwin/arm64"
        #elseif arch(x86_64)
        return "antigravity/hub/2.9.1 darwin/amd64"
        #else
        return "antigravity/hub/2.9.1 linux/amd64"
        #endif
    }

    public static func antigravityMetadata() -> [String: Any] {
        [
            "ideName": "antigravity",
            "extensionName": "antigravity",
            "locale": "zh-CN",
            "ideVersion": "unknown",
        ]
    }

    public static func geminiMetadata() -> [String: Any] {
        [
            "ideType": "GEMINI_CLI",
            "pluginType": "GEMINI",
        ]
    }

    public static func parseLoadCodeAssist(_ data: Data) -> CodeAssistProfile {
        guard let root = JSONValue.object(from: data) else {
            return CodeAssistProfile()
        }
        let project = JSONValue.string(root["cloudaicompanionProject"])
            ?? JSONValue.string(JSONValue.dictionary(root["cloudaicompanionProject"])?["id"])
        let paid = JSONValue.dictionary(root["paidTier"])
        let current = JSONValue.dictionary(root["currentTier"])
        let plan = JSONValue.string(paid?["name"])
            ?? JSONValue.string(paid?["id"])
            ?? JSONValue.string(current?["name"])
            ?? JSONValue.string(current?["id"])
        let deprecated = consumerDeprecated(root)
        return CodeAssistProfile(projectID: project, plan: plan, consumerDeprecated: deprecated)
    }

    public static func consumerDeprecated(_ root: [String: Any]) -> Bool {
        if let tiers = JSONValue.array(root["ineligibleTiers"]) {
            for tier in tiers {
                guard let object = JSONValue.dictionary(tier) else { continue }
                let code = (JSONValue.string(object["reasonCode"]) ?? "").uppercased()
                let reason = (JSONValue.string(object["reason"]) ?? "").lowercased()
                if code.contains("UNSUPPORTED_CLIENT") || code.contains("INELIGIBLE") || reason.contains("antigravity") {
                    let paidName = JSONValue.string(JSONValue.dictionary(root["paidTier"])?["name"]) ?? ""
                    if !paidName.isEmpty { return false }
                    return true
                }
            }
        }
        let blob = String(data: (try? JSONSerialization.data(withJSONObject: root)) ?? Data(), encoding: .utf8)?.lowercased() ?? ""
        if blob.contains("unsupported_client") || blob.contains("ineligibletiererror") {
            return JSONValue.string(JSONValue.dictionary(root["paidTier"])?["name"])?.isEmpty != false
        }
        return false
    }

    public static func parseQuota(
        _ data: Data,
        now: Date,
        grouping: QuotaGrouping,
        trustUngroupedFractions: Bool
    ) -> ParsedQuota {
        guard let root = JSONValue.any(from: data) else {
            return ParsedQuota(windows: [], measured: false)
        }
        if let groups = findGroups(root), !groups.isEmpty {
            let windows = parseGroups(groups, now: now, grouping: grouping)
            return ParsedQuota(windows: windows, measured: !windows.isEmpty)
        }
        let buckets = collectBuckets(root)
        let windows = groupBuckets(buckets, now: now, grouping: grouping)
        let fractions = buckets.compactMap(\.fraction)
        let measured: Bool
        if trustUngroupedFractions {
            measured = !windows.isEmpty
        } else {
            measured = fractions.contains { $0 < 0.999 }
        }
        return ParsedQuota(windows: measured ? windows : [], measured: measured)
    }

    private struct RawBucket {
        var name: String
        var familyHint: String?
        var fraction: Double?
        var reset: Date?
        var cadence: String?
        var tokens: Double?
    }

    private static func findGroups(_ value: Any) -> [Any]? {
        let dictionaries = [JSONValue.dictionary(value)].compactMap { $0 }
        for dictionary in dictionaries {
            if let groups = JSONValue.array(dictionary["groups"]), !groups.isEmpty { return groups }
            if let response = JSONValue.dictionary(dictionary["response"]),
               let groups = JSONValue.array(response["groups"]), !groups.isEmpty {
                return groups
            }
            // `agy -p /usage --output-format json` nests them under command.data.groups.
            if let command = JSONValue.dictionary(dictionary["command"]),
               let data = JSONValue.dictionary(command["data"]),
               let groups = JSONValue.array(data["groups"]), !groups.isEmpty {
                return groups
            }
            if let data = JSONValue.dictionary(dictionary["data"]),
               let groups = JSONValue.array(data["groups"]), !groups.isEmpty {
                return groups
            }
        }
        return nil
    }

    private static func parseGroups(_ groups: [Any], now: Date, grouping: QuotaGrouping) -> [QuotaWindow] {
        var buckets: [RawBucket] = []
        for group in groups {
            guard let object = JSONValue.dictionary(group) else { continue }
            let groupName = JSONValue.string(object["displayName"]) ?? JSONValue.string(object["name"]) ?? ""
            let groupBuckets = JSONValue.array(object["buckets"]) ?? []
            for bucket in groupBuckets {
                guard let item = JSONValue.dictionary(bucket) else { continue }
                // A disabled bucket (e.g. 5h limit suspended while the weekly one is exhausted) is not a real reading.
                if JSONValue.bool(item["disabled"]) == true { continue }
                let fraction = fraction(in: item)
                let reset = DateParsing.date(from: item["resetTime"] ?? item["reset_time"] ?? JSONValue.dictionary(item["remaining"])?["resetTime"])
                let cadence = JSONValue.string(item["window"]) ?? JSONValue.string(item["cadence"])
                let bucketName = JSONValue.string(item["displayName"]) ?? JSONValue.string(item["bucketId"]) ?? groupName
                buckets.append(
                    RawBucket(
                        name: bucketName,
                        familyHint: groupName,
                        fraction: fraction,
                        reset: reset,
                        cadence: cadence,
                        tokens: JSONValue.double(item["remainingAmount"])
                    )
                )
            }
        }
        return groupBuckets(buckets, now: now, grouping: grouping)
    }

    private static func collectBuckets(_ value: Any, inheritedName: String? = nil, depth: Int = 0) -> [RawBucket] {
        if depth > 8 { return [] }
        if let dictionary = JSONValue.dictionary(value) {
            if fraction(in: dictionary) != nil || dictionary["quotaInfo"] != nil || dictionary["modelId"] != nil && dictionary["remainingFraction"] != nil {
                if let bucket = bucket(from: dictionary, inheritedName: inheritedName) {
                    return [bucket]
                }
            }
            var found: [RawBucket] = []
            for (key, child) in dictionary {
                if key == "quotaInfo" { continue }
                let name = inheritedName ?? (looksLikeModelKey(key) ? key : nil)
                found.append(contentsOf: collectBuckets(child, inheritedName: name ?? inheritedName, depth: depth + 1))
            }
            return found
        }
        if let array = JSONValue.array(value) {
            return array.flatMap { collectBuckets($0, inheritedName: inheritedName, depth: depth + 1) }
        }
        return []
    }

    private static func bucket(from dictionary: [String: Any], inheritedName: String?) -> RawBucket? {
        let quota = JSONValue.dictionary(dictionary["quotaInfo"]) ?? dictionary
        let remaining = JSONValue.dictionary(dictionary["remaining"]) ?? JSONValue.dictionary(quota["remaining"])
        let fraction = JSONValue.double(quota["remainingFraction"] ?? dictionary["remainingFraction"] ?? remaining?["remainingFraction"])
        guard fraction != nil || remaining != nil else { return nil }
        let name = JSONValue.string(dictionary["modelId"])
            ?? JSONValue.string(dictionary["bucketId"])
            ?? JSONValue.string(dictionary["displayName"])
            ?? inheritedName
            ?? "额度"
        return RawBucket(
            name: name,
            familyHint: JSONValue.string(dictionary["displayName"]),
            fraction: fraction,
            reset: DateParsing.date(from: quota["resetTime"] ?? dictionary["resetTime"] ?? remaining?["resetTime"]),
            cadence: JSONValue.string(dictionary["window"]),
            tokens: JSONValue.double(quota["remainingAmount"] ?? dictionary["remainingAmount"])
        )
    }

    private static func fraction(in dictionary: [String: Any]) -> Double? {
        if let direct = JSONValue.double(dictionary["remainingFraction"]) { return direct }
        if let snake = JSONValue.double(dictionary["remaining_fraction"]) { return snake }
        if let remaining = JSONValue.dictionary(dictionary["remaining"]),
           let nested = JSONValue.double(remaining["remainingFraction"]) {
            return nested
        }
        if let quota = JSONValue.dictionary(dictionary["quotaInfo"]) {
            return fraction(in: quota)
        }
        return nil
    }

    private static func looksLikeModelKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        if lower.count < 3 { return false }
        return lower.contains("gemini") || lower.contains("claude") || lower.contains("gpt") || lower.contains("-")
    }

    private static func groupBuckets(_ buckets: [RawBucket], now: Date, grouping: QuotaGrouping) -> [QuotaWindow] {
        struct Key: Hashable {
            var family: String
            var cadence: String
        }
        var best: [Key: RawBucket] = [:]
        for bucket in buckets {
            guard let fraction = bucket.fraction else { continue }
            let family = familyName(bucket, grouping: grouping)
            let cadence = cadenceName(bucket, now: now)
            let key = Key(family: family, cadence: cadence)
            let remaining = PercentMath.remaining(fromFractionOrPercent: fraction)
            if let existing = best[key], let existingFraction = existing.fraction {
                let existingRemaining = PercentMath.remaining(fromFractionOrPercent: existingFraction)
                if remaining < existingRemaining {
                    best[key] = bucket
                }
            } else {
                best[key] = bucket
            }
        }
        return best.keys.sorted { lhs, rhs in
            if lhs.family != rhs.family { return lhs.family < rhs.family }
            return lhs.cadence < rhs.cadence
        }.compactMap { key in
            guard let bucket = best[key], let fraction = bucket.fraction else { return nil }
            let remaining = PercentMath.remaining(fromFractionOrPercent: fraction)
            let seconds: Int?
            switch key.cadence {
            case "5小时": seconds = 18_000
            case "每周": seconds = 604_800
            default: seconds = nil
            }
            let title: String
            if key.cadence == "额度" {
                title = key.family
            } else if grouping == .geminiTiers {
                title = key.family
            } else {
                title = "\(key.family) · \(key.cadence)"
            }
            let id = "\(key.family)-\(key.cadence)".lowercased().replacingOccurrences(of: " ", with: "-")
            return QuotaWindow(
                id: id,
                name: title,
                usedPercent: remainingFromUsed(remaining),
                remainingPercent: remaining,
                resetsAt: bucket.reset,
                limitWindowSeconds: seconds,
                tokens: bucket.tokens,
                usageKnown: true
            )
        }
    }

    private static func familyName(_ bucket: RawBucket, grouping: QuotaGrouping) -> String {
        let hint = (bucket.familyHint ?? "") + " " + bucket.name
        let lower = hint.lowercased()
        switch grouping {
        case .antigravityPools:
            if lower.contains("claude") || lower.contains("gpt") || lower.contains("3p") {
                if lower.contains("gemini") && !lower.contains("claude") && !lower.contains("gpt") && !lower.contains("3p") {
                    return prettyFamily(bucket.familyHint ?? bucket.name)
                }
                return "Claude/GPT"
            }
            if lower.contains("gemini") {
                let display = bucket.familyHint ?? ""
                if display.lowercased() == "gemini models" || display.isEmpty {
                    return "Gemini"
                }
                if display.lowercased().contains("gemini") && display.lowercased() != "gemini models" && !display.lowercased().contains("weekly") && !display.lowercased().contains("hour") {
                    return display
                }
                return "Gemini"
            }
            if !bucket.name.isEmpty { return bucket.name }
            return "额度"
        case .geminiTiers:
            if lower.contains("flash-lite") || lower.contains("flash_lite") || lower.contains("flashlite") {
                return "Flash Lite"
            }
            if lower.contains("flash") { return "Flash" }
            if lower.contains("pro") { return "Pro" }
            return bucket.name.isEmpty ? "Gemini" : bucket.name
        }
    }

    private static func prettyFamily(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Gemini" }
        return trimmed
    }

    private static func cadenceName(_ bucket: RawBucket, now: Date) -> String {
        let hint = (bucket.cadence ?? "").lowercased() + " " + bucket.name.lowercased()
        if hint.contains("week") || hint.contains("weekly") || hint.contains("7d") {
            return "每周"
        }
        if hint.contains("5h") || hint.contains("five") || hint.contains("session") || hint.contains("hour") {
            return "5小时"
        }
        guard let reset = bucket.reset else { return "额度" }
        let seconds = reset.timeIntervalSince(now)
        if seconds <= 6 * 60 * 60 { return "5小时" }
        if seconds <= 8 * 24 * 60 * 60 { return "每周" }
        return "额度"
    }
}

public struct GeminiCredential: Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var email: String?
    public var expiresAt: Date?
    public var homePath: String

    public init(accessToken: String, refreshToken: String?, email: String?, expiresAt: Date?, homePath: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.email = email
        self.expiresAt = expiresAt
        self.homePath = homePath
    }
}

public enum GeminiAuth {
    public static let missingMessage = "没有找到 Gemini CLI 凭证（~/.gemini/oauth_creds.json）。2026 年 6 月起，个人版、AI Pro 和 AI Ultra 的 Gemini CLI 额度已迁移到 Antigravity，请添加 Antigravity 账号。Workspace / Code Assist Standard 仍可使用 Gemini CLI 登录后的凭证。"
    public static let expiredMessage = "Gemini 凭证已过期。本应用不会刷新它。请重新运行 gemini；若是个人版账号，请改用 Antigravity。"
    public static let migratedMessage = "这个 Google 账号的 Gemini CLI 额度已停止服务（个人版已迁移到 Antigravity）。请改用 Antigravity 提供方。"

    public static func parse(data: Data, homePath: String) -> GeminiCredential? {
        guard let root = JSONValue.object(from: data) else { return nil }
        guard let access = JSONValue.string(root["access_token"]) else { return nil }
        let idToken = JSONValue.string(root["id_token"]) ?? ""
        return GeminiCredential(
            accessToken: access,
            refreshToken: JSONValue.string(root["refresh_token"]),
            email: JWT.email(from: idToken) ?? JWT.email(from: access),
            expiresAt: DateParsing.date(from: root["expiry_date"] ?? root["expires_at"] ?? root["expiry"]),
            homePath: homePath
        )
    }
}

public enum GoogleOAuth {
    public static let scopes = [
        "openid",
        "email",
        "profile",
        "https://www.googleapis.com/auth/cloud-platform",
    ]

    public static func authorizationURL(clientID: String, redirect: String, state: String, challenge: String) -> URL? {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return components?.url
    }

    public static func tokenForm(clientID: String, clientSecret: String, code: String, redirect: String, verifier: String) -> Data {
        formBody([
            ("client_id", clientID),
            ("client_secret", clientSecret),
            ("code", code),
            ("code_verifier", verifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirect),
        ])
    }

    public static func refreshForm(clientID: String, clientSecret: String, refreshToken: String) -> Data {
        formBody([
            ("client_id", clientID),
            ("client_secret", clientSecret),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ])
    }

    public static func parseTokenResponse(_ data: Data, fallbackRefresh: String, clientID: String, clientSecret: String, now: Date) -> (access: String, refresh: String, expires: Date?, idToken: String?)? {
        guard let root = JSONValue.object(from: data), let access = JSONValue.string(root["access_token"]) else {
            return nil
        }
        let refresh = JSONValue.string(root["refresh_token"]) ?? fallbackRefresh
        let expires: Date?
        if let seconds = JSONValue.double(root["expires_in"]) {
            expires = now.addingTimeInterval(seconds)
        } else {
            expires = nil
        }
        return (access, refresh, expires, JSONValue.string(root["id_token"]))
    }
}
