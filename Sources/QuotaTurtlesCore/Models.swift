import Foundation

public enum MeterKind: String, Codable, Equatable, Sendable {
    case percent
    case usd
}

public struct ShellColor: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

public enum ShellPalette {
    public static let codex = ShellColor(red: 0.20, green: 0.70, blue: 0.36)        // green
    public static let antigravity = ShellColor(red: 0.18, green: 0.45, blue: 0.92)  // blue
    public static let gemini = ShellColor(red: 0.96, green: 0.56, blue: 0.14)       // orange
    public static let grok = ShellColor(red: 0.72, green: 0.74, blue: 0.78)         // silver
    public static let xai = ShellColor(red: 0.10, green: 0.11, blue: 0.13)          // black
    public static let grokBot = ShellColor(red: 0.58, green: 0.30, blue: 0.86)      // purple
    public static let claude = ShellColor(red: 0.80, green: 0.42, blue: 0.29)       // terracotta
    public static let generic = ShellColor(red: 0.14, green: 0.75, blue: 0.78)      // teal

    /// Second, third… account of the same provider get a lighter / darker variant.
    public static func shaded(_ base: ShellColor, index: Int) -> ShellColor {
        guard index > 0 else { return base }
        let steps: [Double] = [0.38, -0.32, 0.6, -0.5]
        let amount = steps[(index - 1) % steps.count]
        func mix(_ c: Double) -> Double {
            amount >= 0 ? c + (1 - c) * amount : c * (1 + amount)
        }
        return ShellColor(red: mix(base.red), green: mix(base.green), blue: mix(base.blue))
    }

    public static func color(providerID: String, providerName: String) -> ShellColor {
        let blob = (providerID + " " + providerName).lowercased()
        if blob.contains("grok") && blob.contains("bot") {
            return grokBot
        }
        switch providerID {
        case "codex": return codex
        case "antigravity": return antigravity
        case "gemini": return gemini
        case "grok": return grok
        case "xai": return xai
        case "grok-bot": return grokBot
        case "claude", "anthropic": return claude
        default:
            if blob.contains("claude") { return claude }
            if blob.contains("antigravity") { return antigravity }
            if blob.contains("gemini") { return gemini }
            if blob.contains("codex") { return codex }
            if blob.contains("xai") { return xai }
            if blob.contains("grok") { return grok }
            return generic
        }
    }

    public static let all: [ShellColor] = [codex, antigravity, gemini, grok, xai, grokBot, claude, generic]
}

public struct QuotaDetail: Equatable, Sendable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct ModelQuotaSlice: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var windowName: String
    public var remainingPercent: Double?
    public var resetsAt: Date?
    public var limitWindowSeconds: Int?
    public var isActive: Bool
    public var activeModelName: String?

    public init(
        id: String,
        name: String,
        windowName: String,
        remainingPercent: Double?,
        resetsAt: Date? = nil,
        limitWindowSeconds: Int? = nil,
        isActive: Bool = false,
        activeModelName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.windowName = windowName
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.limitWindowSeconds = limitWindowSeconds
        self.isActive = isActive
        self.activeModelName = activeModelName
    }
}

public struct QuotaWindow: Equatable, Sendable {
    public var id: String
    public var name: String
    public var usedPercent: Double?
    public var remainingPercent: Double?
    public var resetsAt: Date?
    public var limitWindowSeconds: Int?
    public var tokens: Double?
    public var credits: Double?
    public var usageKnown: Bool
    public var meter: MeterKind

    public init(
        id: String,
        name: String,
        usedPercent: Double? = nil,
        remainingPercent: Double? = nil,
        resetsAt: Date? = nil,
        limitWindowSeconds: Int? = nil,
        tokens: Double? = nil,
        credits: Double? = nil,
        usageKnown: Bool = true,
        meter: MeterKind = .percent
    ) {
        self.id = id
        self.name = name
        self.usedPercent = usedPercent
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.limitWindowSeconds = limitWindowSeconds
        self.tokens = tokens
        self.credits = credits
        self.usageKnown = usageKnown
        self.meter = meter
    }
}

public struct AccountQuota: Equatable, Sendable {
    public var id: String
    public var providerID: String
    public var providerName: String
    public var accountLabel: String
    public var plan: String?
    public var windows: [QuotaWindow]
    public var details: [QuotaDetail]
    public var creditsBalance: Double?
    public var creditsUnlimited: Bool
    public var updatedAt: Date
    public var stale: Bool
    public var errorMessage: String?
    public var source: String
    public var origin: String

    public init(
        id: String,
        providerID: String,
        providerName: String,
        accountLabel: String,
        plan: String? = nil,
        windows: [QuotaWindow] = [],
        details: [QuotaDetail] = [],
        creditsBalance: Double? = nil,
        creditsUnlimited: Bool = false,
        updatedAt: Date,
        stale: Bool = false,
        errorMessage: String? = nil,
        source: String,
        origin: String = ""
    ) {
        self.id = id
        self.providerID = providerID
        self.providerName = providerName
        self.accountLabel = accountLabel
        self.plan = plan
        self.windows = windows
        self.details = details
        self.creditsBalance = creditsBalance
        self.creditsUnlimited = creditsUnlimited
        self.updatedAt = updatedAt
        self.stale = stale
        self.errorMessage = errorMessage
        self.source = source
        self.origin = origin
    }

    public var isHint: Bool { id.hasSuffix(":hint") }

    public static func hint(
        providerID: String,
        providerName: String,
        message: String,
        now: Date,
        source: String
    ) -> AccountQuota {
        AccountQuota(
            id: "\(providerID):hint",
            providerID: providerID,
            providerName: providerName,
            accountLabel: "未配置",
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: source
        )
    }
}

public struct ProviderMeta: Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public let builtInProviders: [ProviderMeta] = [
    ProviderMeta(id: "codex", name: "Codex"),
    ProviderMeta(id: "antigravity", name: "Antigravity"),
    ProviderMeta(id: "gemini", name: "Gemini"),
    ProviderMeta(id: "grok", name: "Grok"),
    ProviderMeta(id: "xai", name: "xAI"),
    ProviderMeta(id: "manual", name: "自定义 JSON"),
]

public func canonicalProviderName(id: String, fallback: String) -> String {
    switch id {
    case "codex": return "Codex"
    case "antigravity": return "Antigravity"
    case "gemini": return "Gemini"
    case "grok": return "Grok"
    case "xai": return "xAI"
    case "grok-bot": return "Grok Bot"
    case "manual": return "自定义 JSON"
    default:
        let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }
}

public struct ProviderResult: Sendable {
    public var accounts: [AccountQuota]
    public var error: String?
    public var refreshedAntigravity: [AntigravityCredential]

    public init(
        accounts: [AccountQuota] = [],
        error: String? = nil,
        refreshedAntigravity: [AntigravityCredential] = []
    ) {
        self.accounts = accounts
        self.error = error
        self.refreshedAntigravity = refreshedAntigravity
    }
}

public struct AntigravityCredential: Equatable, Sendable, Codable {
    public var email: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date?
    public var projectID: String?
    public var clientID: String
    public var clientSecret: String

    public init(
        email: String,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date? = nil,
        projectID: String? = nil,
        clientID: String,
        clientSecret: String
    ) {
        self.email = email
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.projectID = projectID
        self.clientID = clientID
        self.clientSecret = clientSecret
    }
}

extension AntigravityCredential: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "AntigravityCredential(email: \(email), project: \(projectID ?? "-"), tokens: [redacted])"
    }

    public var debugDescription: String { description }
}

public struct GrokBearer: Equatable, Sendable, Codable {
    public var label: String
    public var token: String
    public var email: String?

    public init(label: String, token: String, email: String? = nil) {
        self.label = label
        self.token = token
        self.email = email
    }
}

extension GrokBearer: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "GrokBearer(label: \(label), email: \(email ?? "-"), token: [redacted])"
    }

    public var debugDescription: String { description }
}

public struct XAIAccount: Equatable, Sendable, Codable {
    public var label: String
    public var teamID: String
    public var apiKey: String

    public init(label: String, teamID: String, apiKey: String) {
        self.label = label
        self.teamID = teamID
        self.apiKey = apiKey
    }
}

extension XAIAccount: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "XAIAccount(label: \(label), teamID: \(teamID), apiKey: [redacted])"
    }

    public var debugDescription: String { description }
}

public struct Secrets: Equatable, Sendable, Codable {
    public var antigravity: [AntigravityCredential]
    public var antigravityClientID: String
    public var antigravityClientSecret: String
    public var grokBearers: [GrokBearer]
    public var xai: [XAIAccount]
    /// Cursor web session for Grok Bot quota (cookie only; never logged).
    public var cursor: CursorSession?

    public init(
        antigravity: [AntigravityCredential] = [],
        antigravityClientID: String = "",
        antigravityClientSecret: String = "",
        grokBearers: [GrokBearer] = [],
        xai: [XAIAccount] = [],
        cursor: CursorSession? = nil
    ) {
        self.cursor = cursor
        self.antigravity = antigravity
        self.antigravityClientID = antigravityClientID
        self.antigravityClientSecret = antigravityClientSecret
        self.grokBearers = grokBearers
        self.xai = xai
    }

    public static let empty = Secrets()

    private enum CodingKeys: String, CodingKey {
        case antigravity
        case antigravityClientID
        case antigravityClientSecret
        case grokBearers
        case xai
        case cursor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        antigravity = try c.decodeIfPresent([AntigravityCredential].self, forKey: .antigravity) ?? []
        antigravityClientID = try c.decodeIfPresent(String.self, forKey: .antigravityClientID) ?? ""
        antigravityClientSecret = try c.decodeIfPresent(String.self, forKey: .antigravityClientSecret) ?? ""
        grokBearers = try c.decodeIfPresent([GrokBearer].self, forKey: .grokBearers) ?? []
        xai = try c.decodeIfPresent([XAIAccount].self, forKey: .xai) ?? []
        cursor = try c.decodeIfPresent(CursorSession.self, forKey: .cursor)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(antigravity, forKey: .antigravity)
        try c.encode(antigravityClientID, forKey: .antigravityClientID)
        try c.encode(antigravityClientSecret, forKey: .antigravityClientSecret)
        try c.encode(grokBearers, forKey: .grokBearers)
        try c.encode(xai, forKey: .xai)
        try c.encodeIfPresent(cursor, forKey: .cursor)
    }
}

extension Secrets: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        let emails = antigravity.map(\.email).joined(separator: ",")
        let teams = xai.map(\.teamID).joined(separator: ",")
        return "Secrets(antigravity: [\(emails)], grokBearers: \(grokBearers.count), xaiTeams: [\(teams)], cursor: \(cursor == nil ? "no" : "yes"), tokens: [redacted])"
    }

    public var debugDescription: String { description }
}
