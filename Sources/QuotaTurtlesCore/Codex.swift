import Foundation

public enum CodexEndpoint {
    public static let defaultUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    public static func chatgptBaseURL(toml: String) -> String? {
        var found: String?
        for raw in toml.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let stripped = stripInlineComment(line)
            guard let eq = stripped.firstIndex(of: "=") else { continue }
            let key = stripped[..<eq].trimmingCharacters(in: .whitespaces)
            guard key == "chatgpt_base_url" else { continue }
            var value = stripped[stripped.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value.removeFirst()
                value.removeLast()
            }
            found = value
        }
        return found
    }

    public static func usageURL(base: String?) -> URL? {
        let trimmed = (base ?? "https://chatgpt.com/backend-api").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let absolute: String
        if trimmed.contains("/backend-api") {
            absolute = trimmed + "/wham/usage"
        } else {
            absolute = trimmed + "/api/codex/usage"
        }
        return URL(string: absolute)
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inQuotes = false
        var quote: Character = "\""
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            if inQuotes {
                if character == quote { inQuotes = false }
            } else if character == "\"" || character == "'" {
                inQuotes = true
                quote = character
            } else if character == "#" {
                return String(line[..<index]).trimmingCharacters(in: .whitespaces)
            }
            index = line.index(after: index)
        }
        return line
    }
}

public struct CodexLogin: Equatable, Sendable {
    public var accessToken: String
    public var accountID: String?
    public var email: String?
    public var plan: String?
    public var expiresAt: Date?
    public var lastRefresh: Date?
    public var homePath: String

    public init(
        accessToken: String,
        accountID: String?,
        email: String?,
        plan: String?,
        expiresAt: Date?,
        lastRefresh: Date?,
        homePath: String
    ) {
        self.accessToken = accessToken
        self.accountID = accountID
        self.email = email
        self.plan = plan
        self.expiresAt = expiresAt
        self.lastRefresh = lastRefresh
        self.homePath = homePath
    }
}

extension CodexLogin: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "CodexLogin(email: \(email ?? "-"), account: \(accountID ?? "-"), home: \(homePath), token: [redacted])"
    }

    public var debugDescription: String { description }
}

public enum CodexAuth {
    public static let staleMessage = "Codex 登录已过期。请在该账号的目录里运行一次 codex。QuotaTurtles 不会刷新令牌，避免把 Codex CLI 登出。"
    public static let missingMessage = "没有找到 Codex 登录。请先在终端运行 codex 完成登录，或在设置里添加其他 CODEX_HOME（例如 ~/.codex_alt）。"

    public static func parse(data: Data, homePath: String, now: Date) -> CodexLogin? {
        guard let root = JSONValue.object(from: data) else { return nil }
        let tokens = JSONValue.dictionary(root["tokens"]) ?? root
        guard let access = JSONValue.string(tokens["access_token"]) ?? JSONValue.string(root["access_token"]) else {
            return nil
        }
        let payload = JWT.payload(of: access) ?? [:]
        let idPayload = JWT.payload(of: JSONValue.string(tokens["id_token"]) ?? "") ?? [:]
        let accountID = JSONValue.string(tokens["account_id"])
            ?? JWT.nestedClaim(payload, objectKey: "https://api.openai.com/auth", field: "chatgpt_account_id")
            ?? JWT.nestedClaim(idPayload, objectKey: "https://api.openai.com/auth", field: "chatgpt_account_id")
        let email = JSONValue.string(root["email"])
            ?? JWT.email(from: access)
            ?? JWT.email(from: JSONValue.string(tokens["id_token"]) ?? "")
        let plan = JWT.nestedClaim(payload, objectKey: "https://api.openai.com/auth", field: "chatgpt_plan_type")
            ?? JWT.nestedClaim(idPayload, objectKey: "https://api.openai.com/auth", field: "chatgpt_plan_type")
        let expiry = JWT.expiry(payload) ?? JWT.expiry(idPayload)
        let lastRefresh = DateParsing.date(from: root["last_refresh"])
        return CodexLogin(
            accessToken: access,
            accountID: accountID,
            email: email,
            plan: plan,
            expiresAt: expiry,
            lastRefresh: lastRefresh,
            homePath: homePath
        )
    }

    public static func needsLocalRefresh(_ login: CodexLogin, now: Date) -> Bool {
        if let expiry = login.expiresAt {
            return expiry.timeIntervalSince(now) < 5 * 60
        }
        if let last = login.lastRefresh {
            return now.timeIntervalSince(last) > 8 * 24 * 60 * 60
        }
        return false
    }

    public static func accountID(for login: CodexLogin) -> String {
        let who = (login.email ?? login.accountID ?? "unknown").lowercased()
        return "codex:\(who):\(shortHash(login.homePath).suffix(8))"
    }
}

public enum CodexUsageParser {
    public static func account(from data: Data, login: CodexLogin, now: Date) -> AccountQuota? {
        guard let root = JSONValue.object(from: data) else { return nil }
        let rate = JSONValue.dictionary(root["rate_limit"]) ?? root
        var windows: [QuotaWindow] = []
        if let primary = window(rate["primary_window"], id: "primary", fallbackName: "5小时") {
            windows.append(primary)
        }
        if let secondary = window(rate["secondary_window"], id: "secondary", fallbackName: "每周") {
            windows.append(secondary)
        }
        windows.append(contentsOf: additionalWindows(root["additional_rate_limits"] ?? rate["additional_rate_limits"]))
        if let review = window(root["code_review_rate_limit"], id: "code-review", fallbackName: "Code Review") {
            windows.append(review)
        }
        let email = JSONValue.string(root["email"]) ?? login.email
        let plan = JSONValue.string(root["plan_type"]) ?? login.plan
        let credits = JSONValue.dictionary(root["credits"])
        let unlimited = JSONValue.bool(credits?["unlimited"]) ?? false
        let balance = JSONValue.double(credits?["balance"])
        var details: [QuotaDetail] = []
        if unlimited {
            details.append(QuotaDetail(label: "积分", value: "无限"))
        } else if let balance {
            details.append(QuotaDetail(label: "积分", value: String(format: "%.0f", balance)))
        } else if JSONValue.bool(credits?["has_credits"]) == true {
            details.append(QuotaDetail(label: "积分", value: "有余额"))
        }
        let label = email ?? login.accountID ?? "Codex"
        return AccountQuota(
            id: CodexAuth.accountID(for: login),
            providerID: "codex",
            providerName: "Codex",
            accountLabel: label,
            plan: plan,
            windows: windows,
            details: details,
            creditsBalance: balance,
            creditsUnlimited: unlimited,
            updatedAt: now,
            stale: false,
            source: "oauth",
            origin: login.homePath
        )
    }

    private static func additionalWindows(_ value: Any?) -> [QuotaWindow] {
        guard let items = JSONValue.array(value) else { return [] }
        var windows: [QuotaWindow] = []
        for (index, item) in items.enumerated() {
            guard let object = JSONValue.dictionary(item) else { continue }
            let name = JSONValue.string(object["name"]) ?? JSONValue.string(object["model"]) ?? "附加额度 \(index + 1)"
            let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
            if let nested = window(object["primary_window"], id: "extra-\(index)", fallbackName: name) {
                var copy = nested
                copy.name = nested.name == "5小时" ? "\(name) · 5小时" : "\(name) · \(nested.name)"
                copy.id = "extra-\(slug)-primary"
                windows.append(copy)
            } else if let direct = window(object, id: "extra-\(slug)", fallbackName: name) {
                windows.append(direct)
            }
            if let secondary = window(object["secondary_window"], id: "extra-\(slug)-weekly", fallbackName: "每周") {
                var copy = secondary
                copy.name = "\(name) · \(secondary.name)"
                windows.append(copy)
            }
        }
        return windows
    }

    private static func window(_ value: Any?, id: String, fallbackName: String) -> QuotaWindow? {
        guard let object = JSONValue.dictionary(value) else { return nil }
        guard let used = JSONValue.double(object["used_percent"] ?? object["usedPercent"]) else { return nil }
        let seconds = JSONValue.double(object["limit_window_seconds"] ?? object["limitWindowSeconds"]).map { Int($0) }
        let resets = DateParsing.date(from: object["reset_at"] ?? object["resetAt"])
        return QuotaWindow(
            id: id,
            name: windowName(forSeconds: seconds, primaryFallback: fallbackName),
            usedPercent: clampPercent(used),
            remainingPercent: remainingFromUsed(used),
            resetsAt: resets,
            limitWindowSeconds: seconds,
            usageKnown: true
        )
    }
}

public struct CodexProvider: QuotaProvider {
    public let id = "codex"
    public let displayName = "Codex"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        let homes = discoverCodexHomes(context)
        if homes.isEmpty {
            return ProviderResult(accounts: [], error: CodexAuth.missingMessage)
        }
        var accounts: [AccountQuota] = []
        for home in homes {
            let authURL = home.appendingPathComponent("auth.json")
            let homePath = home.path
            guard let data = try? context.files.read(authURL),
                  let login = CodexAuth.parse(data: data, homePath: homePath, now: context.now)
            else {
                accounts.append(staleAccount(id: "codex:bad:\(shortHash(homePath).suffix(8))", label: home.lastPathComponent, message: "无法读取 auth.json。", origin: homePath, now: context.now))
                continue
            }
            let accountID = CodexAuth.accountID(for: login)
            if context.config.disabledAccountIDs.contains(accountID) { continue }
            if CodexAuth.needsLocalRefresh(login, now: context.now) {
                accounts.append(staleAccount(id: accountID, label: login.email ?? login.accountID ?? "Codex", message: CodexAuth.staleMessage, origin: homePath, now: context.now, plan: login.plan))
                continue
            }
            let base = readBase(home: home, files: context.files)
            guard let url = CodexEndpoint.usageURL(base: base) else {
                accounts.append(staleAccount(id: accountID, label: login.email ?? "Codex", message: "Codex 额度地址无法解析。", origin: homePath, now: context.now))
                continue
            }
            var headers = [
                "Authorization": "Bearer \(login.accessToken)",
                "User-Agent": "codex-cli",
                "Accept": "application/json",
            ]
            if let account = login.accountID, !account.isEmpty {
                headers["ChatGPT-Account-Id"] = account
            }
            let request = HTTPRequest(url: url, method: "GET", headers: headers, timeout: 20)
            do {
                let response = try await performHTTP(request, transport: context.transport, sleeper: context.sleeper)
                if response.statusCode == 401 || response.statusCode == 403 {
                    accounts.append(staleAccount(id: accountID, label: login.email ?? "Codex", message: CodexAuth.staleMessage, origin: homePath, now: context.now, plan: login.plan))
                    continue
                }
                guard (200..<300).contains(response.statusCode) else {
                    accounts.append(staleAccount(id: accountID, label: login.email ?? "Codex", message: httpStatusMessage(provider: "Codex", status: response.statusCode), origin: homePath, now: context.now))
                    continue
                }
                if let account = CodexUsageParser.account(from: response.body, login: login, now: context.now) {
                    accounts.append(account)
                } else {
                    accounts.append(staleAccount(id: accountID, label: login.email ?? "Codex", message: "Codex 额度数据无法解析。", origin: homePath, now: context.now))
                }
            } catch {
                accounts.append(staleAccount(id: accountID, label: login.email ?? "Codex", message: Redaction.describeError(error), origin: homePath, now: context.now))
            }
        }
        return ProviderResult(accounts: accounts)
    }

    private func discoverCodexHomes(_ context: ProviderContext) -> [URL] {
        var extras = context.config.codexExtraHomes
        if let env = context.environment["CODEX_HOME"], !env.isEmpty {
            extras.append(env)
        }
        var homes = discoverHomes(files: context.files, namePrefix: ".codex", markerFile: "auth.json", extras: extras)
        let legacy = context.files.homeDirectory().appendingPathComponent(".config/codex")
        if context.files.exists(legacy.appendingPathComponent("auth.json")) {
            let path = legacy.standardizedFileURL.path
            if !homes.contains(where: { $0.standardizedFileURL.path == path }) {
                homes.append(legacy)
            }
        }
        return homes
    }

    private func readBase(home: URL, files: any FileSystem) -> String? {
        let url = home.appendingPathComponent("config.toml")
        guard let data = try? files.read(url), let text = String(data: data, encoding: .utf8) else { return nil }
        return CodexEndpoint.chatgptBaseURL(toml: text)
    }

    private func staleAccount(id: String, label: String, message: String, origin: String, now: Date, plan: String? = nil) -> AccountQuota {
        AccountQuota(
            id: id,
            providerID: "codex",
            providerName: "Codex",
            accountLabel: label,
            plan: plan,
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: "oauth",
            origin: origin
        )
    }
}

public protocol QuotaProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    func fetch(_ context: ProviderContext) async -> ProviderResult
}
