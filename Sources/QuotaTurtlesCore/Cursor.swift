import Foundation

/// Cursor web session captured from the in-app 「登录 Cursor」 window.
/// Only the session cookie(s) are kept; stored in secrets.json (0600) and never logged.
public struct CursorSession: Equatable, Sendable, Codable {
    public var cookieHeader: String
    public var email: String?
    public var savedAt: Date

    public init(cookieHeader: String, email: String? = nil, savedAt: Date) {
        self.cookieHeader = cookieHeader
        self.email = email
        self.savedAt = savedAt
    }
}

extension CursorSession: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "CursorSession(email: \(email ?? "-"), cookie: [redacted])" }
    public var debugDescription: String { description }
}

/// Grok Bot is billed through the Cursor plan. Its weekly pool (shared across Cursor / Grok apps on
/// unified plans) comes from the same endpoints cursor.com/dashboard uses:
///   POST https://cursor.com/api/dashboard/get-sand-usage-status  body {}  ("sand" = Grok Bot)
///        → usagePercent, nextResetTimestampUtc, isUnified, includedLimitZero / hasNonZeroIncludedLimit, sandTrialExpiresAt
///   GET  https://cursor.com/api/usage-summary → membershipType (plan), billingCycleEnd, individualUsage.plan.totalPercentUsed (fallback)
///   GET  https://cursor.com/api/auth/me        → email
/// 401 / 403 = session expired → 「需要重新登录 Cursor」.
public enum CursorAPI {
    public static let base = URL(string: "https://cursor.com")!
    public static let loginURL = URL(string: "https://cursor.com/dashboard?tab=usage")!
    public static let sessionCookieNames: Set<String> = [
        "WorkosCursorSessionToken",
        "__Secure-next-auth.session-token",
        "next-auth.session-token",
        "wos-session",
        "__Secure-wos-session",
        "authjs.session-token",
        "__Secure-authjs.session-token",
    ]
    public static let reloginMessage = "需要重新登录 Cursor"
    public static let missingMessage = "还没有登录 Cursor。在「添加账号 → 登录 Cursor」里登录后，Grok Bot 额度会自动更新。"

    public static func planName(_ membership: String?) -> String? {
        guard var raw = membership?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.lowercased().hasPrefix("unified_") { raw = String(raw.dropFirst("unified_".count)) }
        return raw.split(whereSeparator: { $0 == "_" || $0 == "-" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// Builds the Grok Bot account from the three JSON bodies (any may be nil).
    public static func account(
        sand: Data?,
        summary: Data?,
        me: Data?,
        now: Date
    ) -> AccountQuota {
        let sandRoot = sand.flatMap { JSONValue.object(from: $0) }
        let summaryRoot = summary.flatMap { JSONValue.object(from: $0) }
        let meRoot = me.flatMap { JSONValue.object(from: $0) }
        let email = JSONValue.string(meRoot?["email"])
        let plan = planName(JSONValue.string(summaryRoot?["membershipType"]))
        var windows: [QuotaWindow] = []
        var details: [QuotaDetail] = []
        if let email { details.append(QuotaDetail(label: "Cursor 账号", value: email)) }

        if let sandRoot, let used = JSONValue.double(sandRoot["usagePercent"]) {
            let includedZero = JSONValue.bool(sandRoot["includedLimitZero"])
            let nonZero = JSONValue.bool(sandRoot["hasNonZeroIncludedLimit"])
            let hasLimit = includedZero.map { !$0 } ?? nonZero ?? true
            let trialEnd = DateParsing.date(from: sandRoot["sandTrialExpiresAt"])
            let onTrial = !hasLimit && (trialEnd.map { $0 > now } ?? false)
            let reset = onTrial ? nil : DateParsing.date(from: sandRoot["nextResetTimestampUtc"])
            if hasLimit || onTrial {
                windows.append(QuotaWindow(
                    id: "weekly",
                    name: onTrial ? "试用" : "每周",
                    usedPercent: clampPercent(used),
                    remainingPercent: remainingFromUsed(used),
                    resetsAt: reset,
                    limitWindowSeconds: reset == nil ? nil : 7 * 86_400,
                    usageKnown: true
                ))
                if onTrial, let trialEnd {
                    details.append(QuotaDetail(label: "试用到期", value: ISO8601DateFormatter().string(from: trialEnd)))
                }
            }
            if JSONValue.bool(sandRoot["isUnified"]) == true {
                details.append(QuotaDetail(label: "额度池", value: "Cursor / Grok 共用每周额度"))
            }
        }
        if windows.isEmpty,
           let individual = JSONValue.dictionary(summaryRoot?["individualUsage"]),
           let planUsage = JSONValue.dictionary(individual["plan"]) {
            var used = JSONValue.double(planUsage["totalPercentUsed"])
            if used == nil, let u = JSONValue.double(planUsage["used"]), let l = JSONValue.double(planUsage["limit"]), l > 0 {
                used = u / l * 100
            }
            if let used {
                windows.append(QuotaWindow(
                    id: "plan",
                    name: "本期",
                    usedPercent: clampPercent(used),
                    remainingPercent: remainingFromUsed(used),
                    resetsAt: DateParsing.date(from: summaryRoot?["billingCycleEnd"]),
                    usageKnown: true
                ))
            }
        }
        let ok = !windows.isEmpty
        return AccountQuota(
            id: "cursor:grok-bot:\((email ?? "default").lowercased())",
            providerID: "grok-bot",
            providerName: "Grok Bot",
            accountLabel: plan ?? "Cursor",
            plan: plan,
            windows: windows,
            details: details,
            updatedAt: now,
            stale: !ok,
            errorMessage: ok ? nil : "Cursor 没有返回 Grok Bot 额度。",
            source: "cursor",
            origin: "cursor.com"
        )
    }

    public static func reloginAccount(email: String?, now: Date) -> AccountQuota {
        AccountQuota(
            id: "cursor:grok-bot:\((email ?? "default").lowercased())",
            providerID: "grok-bot",
            providerName: "Grok Bot",
            accountLabel: "Cursor",
            updatedAt: now,
            stale: true,
            errorMessage: reloginMessage,
            source: "cursor",
            origin: "cursor.com"
        )
    }
}

public enum GrokBotLocalCache {
    public static func decodeBase32(_ input: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt8] = [:]
        for (idx, ch) in alphabet.enumerated() {
            lookup[ch] = UInt8(idx)
        }
        var buffer: UInt32 = 0
        var bitsLeft = 0
        var bytes: [UInt8] = []
        for ch in input.uppercased() {
            if ch == "=" { break }
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | UInt32(val)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                bytes.append(UInt8((buffer >> UInt32(bitsLeft)) & 0xFF))
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    public static func parseWeeklyUsageCache(
        _ data: Data,
        accountKey: String,
        now: Date,
        staleAfter: TimeInterval
    ) -> AccountQuota? {
        guard let root = JSONValue.object(from: data),
              let value = JSONValue.dictionary(root["value"]),
              JSONValue.string(value["kind"]) == "present",
              let reading = JSONValue.dictionary(value["reading"]),
              let usage = JSONValue.dictionary(reading["usage"]),
              let used = JSONValue.double(usage["percentUsed"]) else {
            return nil
        }
        let hasLimit = JSONValue.bool(usage["hasNonZeroIncludedLimit"]) ?? true
        let isTrial = JSONValue.bool(usage["isSandTrial"]) == true
        guard hasLimit || isTrial else { return nil }

        let remaining = remainingFromUsed(used)
        let resetsAt = JSONValue.double(usage["nextResetMs"]).map { Date(timeIntervalSince1970: $0 / 1000.0) }
        let updatedAt = JSONValue.double(reading["readAtMs"]).map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? now
        let expiresAt = JSONValue.double(value["expiresAtMs"]).map { Date(timeIntervalSince1970: $0 / 1000.0) }
        let expired = expiresAt.map { now > $0 } ?? false
        let aged = now.timeIntervalSince(updatedAt) > staleAfter
        let stale = expired || aged
        let plan = JSONValue.string(usage["unifiedPlanName"]) ?? JSONValue.string(usage["grokPlanLabel"])
        let label = (plan?.isEmpty == false ? plan! : "Grok Bot")

        let window = QuotaWindow(
            id: isTrial ? "trial" : "weekly",
            name: isTrial ? "试用" : "每周",
            usedPercent: clampPercent(used),
            remainingPercent: remaining,
            resetsAt: resetsAt,
            limitWindowSeconds: isTrial ? nil : 7 * 86_400,
            usageKnown: true
        )
        let idSuffix = String(shortHash(accountKey).suffix(8))
        return AccountQuota(
            id: "grok-bot:local:\(idSuffix)",
            providerID: "grok-bot",
            providerName: "Grok Bot",
            accountLabel: label,
            plan: plan,
            windows: [window],
            details: [QuotaDetail(label: "来源", value: "Grok Bot App 本地缓存")],
            updatedAt: updatedAt,
            stale: stale,
            errorMessage: stale ? "数据已过期。" : nil,
            source: "grok-bot-app",
            origin: "Grok Bot.app"
        )
    }

    public static func persistenceDirectory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Grok Bot/sand-client-persistence", isDirectory: true)
    }

    public static func read(files: any FileSystem, now: Date, staleAfter: TimeInterval) -> [AccountQuota] {
        let dir = persistenceDirectory(home: files.homeDirectory())
        guard files.exists(dir), files.isDirectory(dir), let items = try? files.list(dir) else {
            return []
        }
        var found: [AccountQuota] = []
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.pathExtension == "blob" else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            // Strictly read only the non-secret weekly-usage.cache entry.
            guard let decodedName = decodeBase32(stem), decodedName.hasSuffix(".weekly-usage.cache") else {
                continue
            }
            guard let data = try? files.read(url),
                  let account = parseWeeklyUsageCache(data, accountKey: decodedName, now: now, staleAfter: staleAfter) else {
                continue
            }
            found.append(account)
        }
        return found
    }
}

/// Keeps the last Cursor answer for 5 minutes so the 60 s app refresh does not hit cursor.com every minute.
actor CursorCache {
    static let shared = CursorCache()
    private var entry: (key: String, at: Date, result: ProviderResult)?

    func get(key: String, now: Date, maxAge: TimeInterval) -> ProviderResult? {
        guard let entry, entry.key == key, now.timeIntervalSince(entry.at) < maxAge else { return nil }
        return entry.result
    }

    func set(key: String, now: Date, result: ProviderResult) { entry = (key, now, result) }
    func clear() { entry = nil }
}

public struct CursorProvider: QuotaProvider {
    public let id = "cursor"
    public let displayName = "Cursor / Grok Bot"
    public static let refreshSeconds: TimeInterval = 300

    public init() {}

    public static func invalidateCache() async { await CursorCache.shared.clear() }

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        let staleAfter = TimeInterval(context.config.manualStaleAfterSeconds)
        let local = GrokBotLocalCache.read(files: context.files, now: context.now, staleAfter: staleAfter)
            .filter { !context.config.disabledAccountIDs.contains($0.id) }

        guard let session = context.secrets.cursor, !session.cookieHeader.isEmpty else {
            if !local.isEmpty {
                return ProviderResult(accounts: local)
            }
            return ProviderResult(accounts: [], error: CursorAPI.missingMessage)
        }
        let key = "\(session.savedAt.timeIntervalSince1970)"
        let liveResult: ProviderResult
        if let cached = await CursorCache.shared.get(key: key, now: context.now, maxAge: Self.refreshSeconds) {
            liveResult = cached
        } else {
            let fetched = await fetchLive(session: session, context: context)
            await CursorCache.shared.set(key: key, now: context.now, result: fetched)
            liveResult = fetched
        }
        if !local.isEmpty {
            let combined = GrokBotSources.pick(liveResult.accounts + local)
            return ProviderResult(accounts: combined, error: combined.isEmpty ? liveResult.error : nil)
        }
        return liveResult
    }

    private func request(_ path: String, method: String = "GET", cookie: String) -> HTTPRequest {
        var headers = [
            "Accept": "application/json",
            "Cookie": cookie,
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) QuotaTurtles",
        ]
        var body: Data?
        if method == "POST" {
            headers["Content-Type"] = "application/json"
            headers["Origin"] = "https://cursor.com"
            headers["Referer"] = "https://cursor.com/dashboard?tab=usage"
            body = Data("{}".utf8)
        }
        return HTTPRequest(url: CursorAPI.base.appendingPathComponent(path), method: method, headers: headers, body: body, timeout: 15)
    }

    private func fetchLive(session: CursorSession, context: ProviderContext) async -> ProviderResult {
        let transport = context.transport
        let cookie = session.cookieHeader
        async let sandResp = try? transport.send(request("/api/dashboard/get-sand-usage-status", method: "POST", cookie: cookie))
        async let summaryResp = try? transport.send(request("/api/usage-summary", cookie: cookie))
        async let meResp = try? transport.send(request("/api/auth/me", cookie: cookie))
        let (sand, summary, me) = await (sandResp, summaryResp, meResp)
        let responses = [sand, summary, me].compactMap { $0 }
        if responses.isEmpty {
            return ProviderResult(accounts: [], error: "连不上 cursor.com。")
        }
        if responses.contains(where: { $0.statusCode == 401 || $0.statusCode == 403 })
            && !responses.contains(where: { $0.statusCode == 200 && $0.body.count > 2 }) {
            return ProviderResult(accounts: [CursorAPI.reloginAccount(email: session.email, now: context.now)])
        }
        func ok(_ r: HTTPResponse?) -> Data? { (r?.statusCode == 200) ? r?.body : nil }
        if ok(sand) == nil && ok(summary) == nil {
            if [sand, summary].contains(where: { $0?.statusCode == 401 || $0?.statusCode == 403 }) {
                return ProviderResult(accounts: [CursorAPI.reloginAccount(email: session.email, now: context.now)])
            }
            let code = sand?.statusCode ?? summary?.statusCode ?? 0
            return ProviderResult(accounts: [], error: "cursor.com 返回 HTTP \(code)。")
        }
        let account = CursorAPI.account(sand: ok(sand), summary: ok(summary), me: ok(me), now: context.now)
        return ProviderResult(accounts: [account])
    }
}

/// Grok Bot can come from Cursor (live), Grok Bot.app local cache, and manual JSON. Show one turtle: the usable, fresher one.
/// If Cursor needs a new login but local/manual data is still good, keep the good numbers and add a note.
public enum GrokBotSources {
    public static func pick(_ accounts: [AccountQuota]) -> [AccountQuota] {
        let grokBotSources: Set<String> = ["cursor", "grok-bot-app", "manual"]
        let candidates = accounts.filter { $0.providerID == "grok-bot" && grokBotSources.contains($0.source) }
        guard candidates.count > 1 else { return accounts }
        let cursor = candidates.filter { $0.source == "cursor" }
        func usable(_ a: AccountQuota) -> Bool {
            !a.stale && a.errorMessage == nil && a.windows.contains { $0.usageKnown && $0.remainingPercent != nil }
        }
        let good = candidates.filter(usable)
        var keep: AccountQuota
        if let best = good.max(by: { $0.updatedAt < $1.updatedAt }) {
            keep = best
            if keep.source != "cursor", let relogin = cursor.first(where: { $0.errorMessage == CursorAPI.reloginMessage }) {
                keep.details.append(QuotaDetail(label: "Cursor", value: relogin.errorMessage ?? CursorAPI.reloginMessage))
            }
        } else {
            keep = cursor.first
                ?? candidates.first(where: { $0.source == "grok-bot-app" })
                ?? candidates[0]
        }
        var out: [AccountQuota] = []
        var placed = false
        for a in accounts {
            if a.providerID == "grok-bot", grokBotSources.contains(a.source) {
                if !placed { out.append(keep); placed = true }
            } else {
                out.append(a)
            }
        }
        return out
    }
}
