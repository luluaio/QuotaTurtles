import Foundation

public enum AntigravityCopy {
    public static let missing = "没有找到 Antigravity 账号。请打开 Antigravity 或运行一次 agy，也可以在设置里添加 Google 账号。"
    public static let expired = "Antigravity 登录已过期，请在设置里重新添加该 Google 账号。"
    public static let unmeasured = "没有测到 Antigravity 额度。请打开 Antigravity 或运行一次 agy。"
    public static let migrated = "该账号被标记为需要迁移到 Antigravity，但额度接口没有返回可用数据。"
}

public enum AntigravityLocalProbe {
    public static func fetch(_ context: ProviderContext) async -> Data? {
        if let printed = await agyPrint(context), quotaLooksMeasured(printed, now: context.now) {
            return printed
        }
        let ps = await context.commands.run(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,command="],
            environment: [:],
            timeout: 5,
            workingDirectory: nil
        )
        let servers = parseProcessList(ps.stdoutText)
        var ports: [Int] = []
        for server in servers {
            if let port = server.httpPort { ports.append(port) }
            if server.pid > 0 {
                let lsof = await context.commands.run(
                    executable: "/usr/sbin/lsof",
                    arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(server.pid)],
                    environment: [:],
                    timeout: 5,
                    workingDirectory: nil
                )
                ports.append(contentsOf: parseLsofListenPorts(lsof.stdoutText))
            }
        }
        let unique = Array(Set(ports)).sorted().prefix(4)
        let paths = [
            "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
            "/exa.language_server_pb.LanguageServerService/GetUserStatus",
        ]
        for port in unique {
            for scheme in ["https", "http"] {
                for path in paths {
                    guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(path)") else { continue }
                    var headers = [
                        "Content-Type": "application/json",
                        "Connect-Protocol-Version": "1",
                    ]
                    if let csrf = servers.compactMap(\.csrf).first, !csrf.isEmpty {
                        headers["X-Codeium-Csrf-Token"] = csrf
                    }
                    let request = HTTPRequest(url: url, method: "POST", headers: headers, body: Data("{}".utf8), timeout: 4)
                    guard let response = try? await context.transport.send(request), (200..<300).contains(response.statusCode) else {
                        continue
                    }
                    if quotaLooksMeasured(response.body, now: context.now) {
                        return response.body
                    }
                }
            }
        }
        return nil
    }

    private static func agyPrint(_ context: ProviderContext) async -> Data? {
        let home = context.files.homeDirectory()
        guard let binary = ExecutableFinder.find(
            name: "agy",
            extraDirectories: [
                "/opt/homebrew/bin",
                "/usr/local/bin",
                home.appendingPathComponent(".local/bin").path,
                home.appendingPathComponent(".gemini/antigravity-cli/bin").path,
                // Newer installs only ship agy inside the desktop app bundles.
                "/Applications/Gemini.app/Contents/Helpers",
                "/Applications/Antigravity.app/Contents/Helpers",
                "/Applications/Antigravity.app/Contents/Resources/bin",
            ],
            path: context.environment["PATH"] ?? "",
            files: context.files
        ) else { return nil }
        var environment = proxyEnvironment(from: context.config.proxyURL)
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["BROWSER"] = "/usr/bin/false"
        let result = await context.commands.run(
            executable: binary.path,
            arguments: ["-p", "/usage", "--output-format", "json", "--print-timeout", "25s"],
            environment: environment,
            timeout: 30,
            workingDirectory: home
        )
        guard result.exitCode == 0, !result.stdout.isEmpty else { return nil }
        return result.stdout
    }

    private static func quotaLooksMeasured(_ data: Data, now: Date) -> Bool {
        let parsed = CloudCode.parseQuota(data, now: now, grouping: .antigravityPools, trustUngroupedFractions: true)
        return parsed.measured && !parsed.windows.isEmpty
    }
}

public struct AntigravityProvider: QuotaProvider {
    public let id = "antigravity"
    public let displayName = "Antigravity"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        var accounts: [AccountQuota] = []
        var refreshed: [AntigravityCredential] = []
        if let data = await AntigravityLocalProbe.fetch(context) {
            let parsed = CloudCode.parseQuota(data, now: context.now, grouping: .antigravityPools, trustUngroupedFractions: true)
            if parsed.measured {
                // agy's JSON has no account; its own log ("authenticated successfully as …") and the
                // Antigravity app's lastLoginUsername do. Without it the turtle said only 「当前登录」.
                let email = JSONValue.any(from: data).flatMap { findEmail(in: $0) } ?? AntigravityLocalAccount.email(files: context.files)
                let label = email ?? "当前登录"
                let id = "antigravity:" + (email?.lowercased() ?? "local")
                if !context.config.disabledAccountIDs.contains(id) {
                    accounts.append(
                        AccountQuota(
                            id: id,
                            providerID: "antigravity",
                            providerName: "Antigravity",
                            accountLabel: label,
                            plan: parsed.plan,
                            windows: parsed.windows,
                            updatedAt: context.now,
                            source: "agy",
                            origin: "local"
                        )
                    )
                }
            }
        }

        for original in context.secrets.antigravity {
            let id = "antigravity:\(original.email.lowercased())"
            if context.config.disabledAccountIDs.contains(id) { continue }
            let outcome = await fetchRemote(original, context: context)
            refreshed.append(outcome.credential)
            if let account = outcome.account {
                let localIsHealthier = account.stale && accounts.contains { $0.id == account.id && !$0.stale }
                if !localIsHealthier {
                    accounts.removeAll { $0.id == account.id }
                    accounts.append(account)
                }
            }
        }

        if accounts.isEmpty {
            return ProviderResult(accounts: [], error: AntigravityCopy.missing, refreshedAntigravity: refreshed)
        }
        let annotated = accounts.map { AntigravityPools.annotateDetails($0) }
        return ProviderResult(accounts: annotated, refreshedAntigravity: refreshed)
    }

    private struct RemoteOutcome {
        var account: AccountQuota?
        var credential: AntigravityCredential
    }

    private func fetchRemote(_ original: AntigravityCredential, context: ProviderContext) async -> RemoteOutcome {
        var credential = original
        let label = original.email
        let id = "antigravity:\(original.email.lowercased())"
        if credential.accessToken.isEmpty || (credential.expiresAt.map { $0.timeIntervalSince(context.now) < 60 } ?? false) {
            guard let updated = await refresh(credential, context: context) else {
                return RemoteOutcome(account: stale(id: id, label: label, message: AntigravityCopy.expired, now: context.now), credential: credential)
            }
            credential = updated
        }

        let load = await post(
            CloudCode.loadURL,
            token: credential.accessToken,
            body: ["metadata": CloudCode.antigravityMetadata()],
            context: context
        )
        if load.status == 401 || load.status == 403 {
            guard let updated = await refresh(credential, context: context) else {
                return RemoteOutcome(account: stale(id: id, label: label, message: AntigravityCopy.expired, now: context.now), credential: credential)
            }
            credential = updated
        }
        let loadAgain = load.status == 200 ? load : await post(
            CloudCode.loadURL,
            token: credential.accessToken,
            body: ["metadata": CloudCode.antigravityMetadata()],
            context: context
        )
        let profile = CloudCode.parseLoadCodeAssist(loadAgain.body)
        if let project = profile.projectID, !project.isEmpty {
            credential.projectID = project
        }
        if profile.consumerDeprecated && loadAgain.status == 200 {
            return RemoteOutcome(
                account: stale(id: id, label: label, message: GeminiAuth.migratedMessage, now: context.now, plan: profile.plan),
                credential: credential
            )
        }

        var body: [String: Any] = ["metadata": CloudCode.antigravityMetadata()]
        if let project = credential.projectID, !project.isEmpty {
            body["project"] = project
        }
        let summary = await post(CloudCode.summaryURL, token: credential.accessToken, body: body, context: context)
        if let account = accountIfMeasured(summary.body, id: id, label: label, plan: profile.plan, trust: true, credential: credential, now: context.now, source: "oauth") {
            return RemoteOutcome(account: account, credential: credential)
        }
        let quota = await post(CloudCode.quotaURL, token: credential.accessToken, body: body, context: context)
        if quota.status == 401 || quota.status == 403 {
            return RemoteOutcome(account: stale(id: id, label: label, message: AntigravityCopy.expired, now: context.now), credential: credential)
        }
        if let account = accountIfMeasured(quota.body, id: id, label: label, plan: profile.plan, trust: true, credential: credential, now: context.now, source: "oauth") {
            return RemoteOutcome(account: account, credential: credential)
        }
        let models = await post(CloudCode.modelsURL, token: credential.accessToken, body: body, context: context)
        if let account = accountIfMeasured(models.body, id: id, label: label, plan: profile.plan, trust: false, credential: credential, now: context.now, source: "oauth") {
            return RemoteOutcome(account: account, credential: credential)
        }
        let message: String
        if summary.status == 401 || loadAgain.status == 401 {
            message = AntigravityCopy.expired
        } else if summary.status > 0 && !(200..<300).contains(summary.status) && quota.status > 0 && !(200..<300).contains(quota.status) {
            message = httpStatusMessage(provider: "Antigravity", status: quota.status > 0 ? quota.status : summary.status)
        } else {
            message = AntigravityCopy.unmeasured
        }
        return RemoteOutcome(account: stale(id: id, label: label, message: message, now: context.now, plan: profile.plan), credential: credential)
    }

    private func accountIfMeasured(
        _ data: Data,
        id: String,
        label: String,
        plan: String?,
        trust: Bool,
        credential: AntigravityCredential,
        now: Date,
        source: String
    ) -> AccountQuota? {
        let parsed = CloudCode.parseQuota(data, now: now, grouping: .antigravityPools, trustUngroupedFractions: trust)
        guard parsed.measured, !parsed.windows.isEmpty else { return nil }
        return AccountQuota(
            id: id,
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: label,
            plan: plan ?? parsed.plan,
            windows: parsed.windows,
            updatedAt: now,
            source: source,
            origin: credential.email
        )
    }

    private struct HTTPOutcome {
        var status: Int
        var body: Data
    }

    private func post(_ url: URL, token: String, body: [String: Any], context: ProviderContext) async -> HTTPOutcome {
        let request = HTTPRequest(
            url: url,
            method: "POST",
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
                "User-Agent": CloudCode.userAgent,
                "Accept": "application/json",
            ],
            body: jsonBody(body),
            timeout: 20
        )
        do {
            let response = try await performHTTP(request, transport: context.transport, sleeper: context.sleeper)
            return HTTPOutcome(status: response.statusCode, body: response.body)
        } catch {
            return HTTPOutcome(status: -1, body: Data())
        }
    }

    private func refresh(_ credential: AntigravityCredential, context: ProviderContext) async -> AntigravityCredential? {
        guard !credential.refreshToken.isEmpty, !credential.clientID.isEmpty, !credential.clientSecret.isEmpty else {
            return nil
        }
        let request = HTTPRequest(
            url: CloudCode.tokenURL,
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
            body: GoogleOAuth.refreshForm(
                clientID: credential.clientID,
                clientSecret: credential.clientSecret,
                refreshToken: credential.refreshToken
            ),
            timeout: 20
        )
        guard let response = try? await performHTTP(request, transport: context.transport, sleeper: context.sleeper),
              (200..<300).contains(response.statusCode),
              let parsed = GoogleOAuth.parseTokenResponse(
                response.body,
                fallbackRefresh: credential.refreshToken,
                clientID: credential.clientID,
                clientSecret: credential.clientSecret,
                now: context.now
              )
        else { return nil }
        var copy = credential
        copy.accessToken = parsed.access
        copy.refreshToken = parsed.refresh
        copy.expiresAt = parsed.expires
        return copy
    }

    private func stale(id: String, label: String, message: String, now: Date, plan: String? = nil) -> AccountQuota {
        AccountQuota(
            id: id,
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: label,
            plan: plan,
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: "oauth",
            origin: label
        )
    }
}

public struct GeminiProvider: QuotaProvider {
    public let id = "gemini"
    public let displayName = "Gemini"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        var extras = context.config.geminiExtraHomes
        if let env = context.environment["GEMINI_CLI_HOME"], !env.isEmpty {
            extras.append(env)
        }
        let homes = discoverHomes(files: context.files, namePrefix: ".gemini", markerFile: "oauth_creds.json", extras: extras)
        if homes.isEmpty {
            return ProviderResult(accounts: [], error: GeminiAuth.missingMessage)
        }
        var accounts: [AccountQuota] = []
        for home in homes {
            let url = home.appendingPathComponent("oauth_creds.json")
            guard let data = try? context.files.read(url), let cred = GeminiAuth.parse(data: data, homePath: home.path) else {
                accounts.append(stale(id: "gemini:bad:\(shortHash(home.path).suffix(8))", label: home.lastPathComponent, message: "无法读取 oauth_creds.json。", now: context.now, origin: home.path))
                continue
            }
            let id = "gemini:" + (cred.email?.lowercased() ?? String(shortHash(home.path).suffix(8)))
            if context.config.disabledAccountIDs.contains(id) { continue }
            let label = cred.email ?? "Gemini"
            if let expiry = cred.expiresAt, expiry <= context.now {
                accounts.append(stale(id: id, label: label, message: GeminiAuth.expiredMessage, now: context.now, origin: home.path))
                continue
            }
            let load = await post(CloudCode.loadURL, token: cred.accessToken, body: ["metadata": CloudCode.geminiMetadata()], context: context)
            let profile = CloudCode.parseLoadCodeAssist(load.body)
            if profile.consumerDeprecated {
                accounts.append(stale(id: id, label: label, message: GeminiAuth.migratedMessage, now: context.now, origin: home.path, plan: profile.plan))
                continue
            }
            if load.status == 401 || load.status == 403 {
                accounts.append(stale(id: id, label: label, message: GeminiAuth.expiredMessage, now: context.now, origin: home.path))
                continue
            }
            var body: [String: Any] = ["metadata": CloudCode.geminiMetadata()]
            if let project = profile.projectID, !project.isEmpty {
                body["project"] = project
            }
            let quota = await post(CloudCode.quotaURL, token: cred.accessToken, body: body, context: context)
            if quota.status == 401 || quota.status == 403 {
                let message = profile.consumerDeprecated ? GeminiAuth.migratedMessage : GeminiAuth.expiredMessage
                accounts.append(stale(id: id, label: label, message: message, now: context.now, origin: home.path))
                continue
            }
            let parsed = CloudCode.parseQuota(quota.body, now: context.now, grouping: .geminiTiers, trustUngroupedFractions: true)
            guard (200..<300).contains(quota.status), parsed.measured else {
                let message = quota.status > 0 ? httpStatusMessage(provider: "Gemini", status: quota.status) : "Gemini 额度数据无法解析。"
                accounts.append(stale(id: id, label: label, message: message, now: context.now, origin: home.path, plan: profile.plan))
                continue
            }
            accounts.append(
                AccountQuota(
                    id: id,
                    providerID: "gemini",
                    providerName: "Gemini",
                    accountLabel: label,
                    plan: profile.plan,
                    windows: parsed.windows,
                    updatedAt: context.now,
                    source: "oauth",
                    origin: home.path
                )
            )
        }
        return ProviderResult(accounts: accounts)
    }

    private struct HTTPOutcome {
        var status: Int
        var body: Data
    }

    private func post(_ url: URL, token: String, body: [String: Any], context: ProviderContext) async -> HTTPOutcome {
        let request = HTTPRequest(
            url: url,
            method: "POST",
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
                "Accept": "application/json",
            ],
            body: jsonBody(body),
            timeout: 20
        )
        do {
            let response = try await performHTTP(request, transport: context.transport, sleeper: context.sleeper)
            return HTTPOutcome(status: response.statusCode, body: response.body)
        } catch {
            return HTTPOutcome(status: -1, body: Data())
        }
    }

    private func stale(id: String, label: String, message: String, now: Date, origin: String, plan: String? = nil) -> AccountQuota {
        AccountQuota(
            id: id,
            providerID: "gemini",
            providerName: "Gemini",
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

public struct AntigravityActiveModel: Equatable, Sendable {
    public var poolID: String
    public var rawModel: String
    public var displayName: String
    public var observedAt: Date

    public init(poolID: String, rawModel: String, displayName: String, observedAt: Date) {
        self.poolID = poolID
        self.rawModel = rawModel
        self.displayName = displayName
        self.observedAt = observedAt
    }
}

public enum AntigravityActiveModelDetector {
    public static func poolID(forModel raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return nil }
        if lower.contains("claude") || lower.contains("gpt") || lower.contains("sonnet") || lower.contains("opus")
            || lower.contains("haiku") || lower.contains("o1-") || lower.contains("o3-") || lower.contains("o4-")
            || lower == "o1" || lower == "o3" || lower == "o4" || lower.contains("3p") {
            return "claude-gpt"
        }
        if lower.contains("gemini") || lower.contains("orchestrator") || lower.contains("neon")
            || lower.contains("carbon") || lower.contains("hydrogen") || lower.contains("argon")
            || lower.contains("flash") || lower.contains("pro") {
            return "gemini"
        }
        return nil
    }

    public static func prettyModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var parts = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        let trailingNoise: Set<String> = ["high", "medium", "low", "minimal", "worker", "agy"]
        while let last = parts.last?.lowercased(), trailingNoise.contains(last), parts.count > 1 {
            parts.removeLast()
        }
        if parts.count >= 3, parts[0].lowercased() == "gemini", parts[1].lowercased() == "pro", parts[2].lowercased() == "orchestrator" {
            parts = Array(parts.dropFirst(2))
        }
        // Merge adjacent single digits as dot version (e.g. "5", "5" -> "5.5", "2", "5" -> "2.5")
        var merged: [String] = []
        var i = 0
        while i < parts.count {
            if i + 1 < parts.count,
               parts[i].allSatisfy(\.isNumber),
               parts[i + 1].allSatisfy(\.isNumber),
               parts[i].count == 1, parts[i + 1].count == 1 {
                merged.append("\(parts[i]).\(parts[i + 1])")
                i += 2
            } else {
                merged.append(parts[i])
                i += 1
            }
        }
        return merged.map { token -> String in
            if token.uppercased() == "GPT" { return "GPT" }
            if token.first?.isNumber == true { return token }
            return token.prefix(1).uppercased() + token.dropFirst().lowercased()
        }.joined(separator: " ")
    }

    public static func parseTranscriptTail(_ text: String, modifiedAt: Date) -> AntigravityActiveModel? {
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.contains("\"model\"") { continue }
            guard let data = line.data(using: .utf8),
                  let obj = JSONValue.object(from: data),
                  let modelRaw = JSONValue.string(obj["model"]),
                  !modelRaw.isEmpty,
                  let pool = poolID(forModel: modelRaw) else {
                continue
            }
            return AntigravityActiveModel(
                poolID: pool,
                rawModel: modelRaw,
                displayName: prettyModelName(modelRaw),
                observedAt: modifiedAt
            )
        }
        return nil
    }

    public static func activeSliceIndex(count: Int, at now: Date, cycleSeconds: TimeInterval = 3.5) -> Int {
        guard count > 1, cycleSeconds > 0 else { return 0 }
        let slot = Int(floor(now.timeIntervalSinceReferenceDate / cycleSeconds))
        return ((slot % count) + count) % count
    }
}

/// Antigravity has two independent quota pools ("Within each group, models share a weekly limit and a
/// 5-hour limit"): Gemini models and Claude/GPT models. All pools share one turtle per Antigravity account
/// and alternate dynamically on that turtle, with the currently active model highlighted.
public enum AntigravityPools {
    public static let claude = "Claude/GPT"
    public static let gemini = "Gemini 模型"

    public static func pool(of window: QuotaWindow) -> String {
        poolID(of: window) == "claude-gpt" ? claude : gemini
    }

    public static func poolID(of window: QuotaWindow) -> String {
        let key = (window.id + " " + window.name).lowercased()
        if key.contains("claude") || key.contains("gpt") || key.contains("3p") { return "claude-gpt" }
        return "gemini"
    }

    public static func poolDisplayName(for poolID: String) -> String {
        switch poolID {
        case "claude-gpt": return "Claude/GPT"
        case "gemini": return "Gemini"
        default: return poolID
        }
    }

    /// Strip the "Claude/GPT · " / "Gemini · " prefix: the pool chip already names the pool.
    public static func shortName(_ name: String) -> String {
        if let range = name.range(of: " · ") { return String(name[range.upperBound...]) }
        return name
    }

    public static func annotateDetails(_ account: AccountQuota) -> AccountQuota {
        var copy = account
        let claudeWindows = copy.windows.filter { poolID(of: $0) == "claude-gpt" && $0.usageKnown && $0.remainingPercent != nil }
        let hasFiveHour = claudeWindows.contains { ($0.limitWindowSeconds ?? 0) == 5 * 3600 || $0.name.contains("5小时") }
        let weeklyEmpty = claudeWindows.contains { $0.name.contains("每周") && ($0.remainingPercent ?? 100) <= 0.5 }
        if !claudeWindows.isEmpty, !hasFiveHour, weeklyEmpty,
           !copy.details.contains(where: { $0.label.contains("Claude/GPT · 5小时") }) {
            copy.details.append(QuotaDetail(label: "Claude/GPT · 5小时", value: "不适用（周额度已用完）"))
        }
        return copy
    }

    public static func slices(
        from account: AccountQuota,
        activePoolID: String? = nil,
        activeModelName: String? = nil
    ) -> [ModelQuotaSlice] {
        let measured = account.windows.filter { $0.usageKnown && $0.remainingPercent != nil }
        guard !measured.isEmpty else { return [] }
        let grouped = Dictionary(grouping: measured, by: { poolID(of: $0) })
        let preferredOrder = ["gemini", "claude-gpt"]
        let extra = grouped.keys.filter { !preferredOrder.contains($0) }.sorted()
        let orderedKeys = preferredOrder.filter { grouped[$0] != nil } + extra
        return orderedKeys.compactMap { pid in
            guard let groupWindows = grouped[pid], let tightest = tightestWindow(groupWindows) else { return nil }
            let isActive = (activePoolID == pid)
            let winLabel = shortName(tightest.name)
            return ModelQuotaSlice(
                id: pid,
                name: poolDisplayName(for: pid),
                windowName: winLabel.isEmpty ? "额度" : winLabel,
                remainingPercent: tightest.remainingPercent,
                resetsAt: tightest.resetsAt,
                limitWindowSeconds: tightest.limitWindowSeconds,
                isActive: isActive,
                activeModelName: isActive ? activeModelName : nil
            )
        }
    }

    public static func split(_ account: AccountQuota, multipleAccounts: Bool) -> [AccountQuota] {
        let measured = account.windows.filter { $0.usageKnown && $0.remainingPercent != nil }
        if measured.isEmpty || account.stale { return [account] }
        var out: [AccountQuota] = []
        for name in [claude, gemini] {
            let windows = account.windows.filter { pool(of: $0) == name }
            if windows.isEmpty { continue }
            var copy = account
            copy.id = account.id + (name == claude ? "#claude-gpt" : "#gemini")
            copy.accountLabel = multipleAccounts ? "\(name) · \(account.accountLabel)" : name
            copy.windows = windows.map { w in
                var w = w
                w.name = shortName(w.name)
                return w
            }
            var details = account.details
            if account.accountLabel != "当前登录" && !multipleAccounts {
                details.append(QuotaDetail(label: "账号", value: account.accountLabel))
            }
            let hasFiveHour = windows.contains { ($0.limitWindowSeconds ?? 0) == 5 * 3600 || $0.name.contains("5小时") }
            let weeklyEmpty = windows.contains { $0.name.contains("每周") && ($0.remainingPercent ?? 100) <= 0.5 }
            if !hasFiveHour && weeklyEmpty {
                details.append(QuotaDetail(label: "5小时", value: "不适用（周额度已用完）"))
            }
            copy.details = details
            out.append(copy)
        }
        return out.isEmpty ? [account] : out
    }
}

public enum AntigravityLocalAccount {
    public static func email(files: any FileSystem) -> String? {
        let home = files.homeDirectory()
        let log = home.appendingPathComponent(".gemini/antigravity-cli/cli.log")
        if let data = try? files.read(log), let text = String(data: data, encoding: .utf8) {
            let marker = "authenticated successfully as "
            if let range = text.range(of: marker, options: .backwards) {
                let tail = text[range.upperBound...]
                let email = tail.prefix { !$0.isWhitespace && $0 != "," && $0 != "\"" }
                if email.contains("@") { return String(email) }
            }
        }
        let storage = home.appendingPathComponent("Library/Application Support/Antigravity/app_storage.json")
        if let data = try? files.read(storage), let root = JSONValue.object(from: data),
           let name = JSONValue.string(root["agy.onboarding.lastLoginUsername"]), name.contains("@") {
            return name
        }
        return nil
    }
}
