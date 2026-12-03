import Foundation

public struct GrokLogin: Equatable, Sendable {
    public var label: String
    public var email: String?
    public var token: String
    public var expiresAt: Date?
    public var teamID: String?
    public var origin: String

    public init(label: String, email: String?, token: String, expiresAt: Date?, teamID: String?, origin: String) {
        self.label = label
        self.email = email
        self.token = token
        self.expiresAt = expiresAt
        self.teamID = teamID
        self.origin = origin
    }

    public var expired: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSinceNow <= 0
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

extension GrokLogin: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "GrokLogin(label: \(label), email: \(email ?? "-"), token: [redacted])"
    }

    public var debugDescription: String { description }
}

public struct GrokBilling: Equatable, Sendable {
    public var windows: [QuotaWindow]
    public var plan: String?
    public var prepaidUSD: Double?
    public var products: [QuotaDetail]
    public var usageKnown: Bool

    public init(windows: [QuotaWindow], plan: String?, prepaidUSD: Double?, products: [QuotaDetail], usageKnown: Bool) {
        self.windows = windows
        self.plan = plan
        self.prepaidUSD = prepaidUSD
        self.products = products
        self.usageKnown = usageKnown
    }
}

public enum GrokParser {
    public static let missingMessage = "没有找到 Grok 登录。请运行 grok login，或在设置里粘贴 SuperGrok 令牌。令牌过期后请重新运行 grok login，本应用不会刷新它。"
    public static let expiredMessage = "Grok 登录已过期。请运行一次 grok login。本应用不会刷新令牌。"

    public static func logins(from data: Data, origin: String, now: Date) -> [GrokLogin] {
        guard let any = JSONValue.any(from: data) else { return [] }
        var found: [GrokLogin] = []
        collect(any, label: origin, origin: origin, into: &found)
        return found.filter { !$0.token.isEmpty }
    }

    public static func billing(from data: Data, now: Date) -> GrokBilling {
        let root = JSONValue.object(from: data) ?? [:]
        let config = JSONValue.dictionary(root["config"]) ?? root
        let plan = JSONValue.string(config["subscriptionTier"])
            ?? JSONValue.string(config["subscription_tier_display"])
            ?? JSONValue.string(root["subscription_tier_display"])
            ?? JSONValue.string(root["subscriptionTier"])
        let prepaid = prepaidDollars(config["prepaidBalance"] ?? root["prepaidBalance"])
        var used: Double?
        var known = false
        if let percent = JSONValue.double(config["creditUsagePercent"] ?? root["creditUsagePercent"]) {
            used = percent
            known = true
        } else if let onDemandUsed = cent(config["onDemandUsed"] ?? root["onDemandUsed"]),
                  let cap = cent(config["onDemandCap"] ?? root["onDemandCap"]), cap > 0 {
            used = onDemandUsed / cap * 100
            known = true
        }
        let period = JSONValue.dictionary(config["currentPeriod"]) ?? JSONValue.dictionary(root["currentPeriod"])
        let start = DateParsing.date(from: period?["start"]) ?? DateParsing.date(from: config["billingPeriodStart"])
        let end = DateParsing.date(from: period?["end"])
            ?? DateParsing.date(from: config["billingPeriodEnd"])
            ?? DateParsing.date(from: root["billingPeriodEnd"])
        var windows: [QuotaWindow] = []
        if known, let used {
            let name = periodName(start: start, end: end)
            let seconds = periodSeconds(start: start, end: end)
            windows.append(
                QuotaWindow(
                    id: "grok-credits",
                    name: name,
                    usedPercent: clampPercent(used),
                    remainingPercent: remainingFromUsed(used),
                    resetsAt: end,
                    limitWindowSeconds: seconds,
                    usageKnown: true
                )
            )
        }
        var products: [QuotaDetail] = []
        if let rows = JSONValue.array(config["productUsage"] ?? root["productUsage"]) {
            for row in rows {
                guard let object = JSONValue.dictionary(row),
                      let product = JSONValue.string(object["product"]),
                      let share = JSONValue.double(object["usagePercent"] ?? object["usage_percent"])
                else { continue }
                if share <= 0 { continue }
                products.append(QuotaDetail(label: product, value: ChineseFormat.percent(share)))
            }
        }
        return GrokBilling(windows: windows, plan: plan, prepaidUSD: prepaid, products: products, usageKnown: known)
    }

    private static func collect(_ value: Any, label: String, origin: String, into found: inout [GrokLogin]) {
        guard let dictionary = JSONValue.dictionary(value) else {
            if let array = JSONValue.array(value) {
                for item in array { collect(item, label: label, origin: origin, into: &found) }
            }
            return
        }
        let token = JSONValue.string(dictionary["key"]) ?? JSONValue.string(dictionary["access_token"])
        if let token, token.count > 8, JSONValue.string(dictionary["refresh_token"]) != nil || dictionary["email"] != nil || dictionary["expires_at"] != nil || dictionary["key"] != nil {
            let email = JSONValue.string(dictionary["email"])
            found.append(
                GrokLogin(
                    label: email ?? label,
                    email: email,
                    token: token,
                    expiresAt: DateParsing.date(from: dictionary["expires_at"] ?? dictionary["expiry"]),
                    teamID: JSONValue.string(dictionary["team_id"]),
                    origin: origin
                )
            )
            return
        }
        for (key, child) in dictionary {
            collect(child, label: key, origin: origin, into: &found)
        }
    }

    private static func cent(_ value: Any?) -> Double? {
        if let number = JSONValue.double(value) { return number }
        if let object = JSONValue.dictionary(value) {
            return JSONValue.double(object["val"])
        }
        return nil
    }

    private static func prepaidDollars(_ value: Any?) -> Double? {
        guard let object = JSONValue.dictionary(value) else {
            if let number = JSONValue.double(value) { return number / 100 }
            return nil
        }
        if object.isEmpty { return 0 }
        guard let cents = JSONValue.double(object["val"]) else { return nil }
        return cents / 100
    }

    private static func periodSeconds(start: Date?, end: Date?) -> Int? {
        guard let start, let end, end > start else { return nil }
        return Int(end.timeIntervalSince(start))
    }

    private static func periodName(start: Date?, end: Date?) -> String {
        guard let seconds = periodSeconds(start: start, end: end) else { return "额度" }
        if abs(seconds - 7 * 86_400) < 36 * 3600 { return "每周" }
        if abs(seconds - 30 * 86_400) < 3 * 86_400 { return "每月" }
        return windowName(forSeconds: seconds, primaryFallback: "额度")
    }
}

public struct GrokProvider: QuotaProvider {
    public let id = "grok"
    public let displayName = "Grok"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        var logins = discover(context)
        for bearer in context.secrets.grokBearers where !bearer.token.isEmpty {
            logins.append(
                GrokLogin(
                    label: bearer.label.isEmpty ? (bearer.email ?? "Grok") : bearer.label,
                    email: bearer.email,
                    token: bearer.token,
                    expiresAt: nil,
                    teamID: nil,
                    origin: "settings"
                )
            )
        }
        var seen = Set<String>()
        logins = logins.filter { login in
            let key = login.email?.lowercased() ?? login.token
            if seen.contains(key) { return false }
            seen.insert(key)
            return true
        }
        if logins.isEmpty {
            return ProviderResult(accounts: [], error: GrokParser.missingMessage)
        }
        var accounts: [AccountQuota] = []
        for login in logins {
            let id = "grok:" + (login.email?.lowercased() ?? String(shortHash(login.label + login.origin).suffix(8)))
            if context.config.disabledAccountIDs.contains(id) { continue }
            let label = login.email ?? login.label
            if login.isExpired(at: context.now) {
                accounts.append(stale(id: id, label: label, message: GrokParser.expiredMessage, now: context.now, origin: login.origin))
                continue
            }
            guard let url = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits") else { continue }
            let request = HTTPRequest(
                url: url,
                method: "GET",
                headers: [
                    "Authorization": "Bearer \(login.token)",
                    "x-xai-token-auth": "xai-grok-cli",
                    "Accept": "application/json",
                ],
                timeout: 20
            )
            do {
                let response = try await performHTTP(request, transport: context.transport, sleeper: context.sleeper)
                if response.statusCode == 401 || response.statusCode == 403 {
                    accounts.append(stale(id: id, label: label, message: GrokParser.expiredMessage, now: context.now, origin: login.origin))
                    continue
                }
                guard (200..<300).contains(response.statusCode) else {
                    accounts.append(stale(id: id, label: label, message: httpStatusMessage(provider: "Grok", status: response.statusCode), now: context.now, origin: login.origin))
                    continue
                }
                let billing = GrokParser.billing(from: response.body, now: context.now)
                var details = billing.products
                if let prepaid = billing.prepaidUSD {
                    details.insert(QuotaDetail(label: "预付余额", value: ChineseFormat.usd(prepaid)), at: 0)
                }
                var plan = billing.plan
                if plan == nil, let settingsURL = URL(string: "https://cli-chat-proxy.grok.com/v1/settings") {
                    let settingsRequest = HTTPRequest(
                        url: settingsURL,
                        method: "GET",
                        headers: request.headers,
                        timeout: 8
                    )
                    if let settings = try? await context.transport.send(settingsRequest),
                       (200..<300).contains(settings.statusCode),
                       let name = JSONValue.string(settings.jsonObject?["subscription_tier_display"]) {
                        plan = name
                    }
                }
                if billing.windows.isEmpty {
                    accounts.append(stale(id: id, label: label, message: "Grok 没有返回可用的额度百分比。", now: context.now, origin: login.origin, plan: plan))
                    continue
                }
                accounts.append(
                    AccountQuota(
                        id: id,
                        providerID: "grok",
                        providerName: "Grok",
                        accountLabel: label,
                        plan: plan,
                        windows: billing.windows,
                        details: details,
                        creditsBalance: billing.prepaidUSD,
                        updatedAt: context.now,
                        source: "grok-proxy",
                        origin: login.origin
                    )
                )
            } catch {
                accounts.append(stale(id: id, label: label, message: Redaction.describeError(error), now: context.now, origin: login.origin))
            }
        }
        return ProviderResult(accounts: accounts)
    }

    private func discover(_ context: ProviderContext) -> [GrokLogin] {
        var extras = context.config.grokExtraHomes
        if let env = context.environment["GROK_HOME"], !env.isEmpty {
            extras.append(env)
        }
        let homes = discoverHomes(files: context.files, namePrefix: ".grok", markerFile: "auth.json", extras: extras)
        var logins: [GrokLogin] = []
        for home in homes {
            guard let data = try? context.files.read(home.appendingPathComponent("auth.json")) else { continue }
            logins.append(contentsOf: GrokParser.logins(from: data, origin: home.path, now: context.now))
        }
        return logins
    }

    private func stale(id: String, label: String, message: String, now: Date, origin: String, plan: String? = nil) -> AccountQuota {
        AccountQuota(
            id: id,
            providerID: "grok",
            providerName: "Grok",
            accountLabel: label,
            plan: plan,
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: "grok-proxy",
            origin: origin
        )
    }
}
