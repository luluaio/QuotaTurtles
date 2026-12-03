import Foundation

public enum ManualJSON {
    public static let missingMessage = "还没有自定义额度文件。Grok Bot 没有公开接口，请把 JSON 写到「应用程序支持 / QuotaTurtles / manual」。"
    public static let templateName = "grok-bot.json"

    public static let grokBotTemplate = """
    {
      "provider": "Grok Bot",
      "providerId": "grok-bot",
      "account": "default",
      "accountId": "default",
      "plan": null,
      "windows": [
        {
          "id": "weekly",
          "name": "每周",
          "remainingPercent": null,
          "usedPercent": null,
          "resetsAt": null,
          "credits": null
        }
      ],
      "updatedAt": null,
      "error": null,
      "note": "把 remainingPercent 写成 0 到 100 的剩余百分比，并写上 updatedAt。保存后海龟会自己更新。"
    }
    """

    public static func installTemplateIfNeeded(files: any FileSystem) throws -> URL {
        let directory = AppPaths.manualDirectory(home: files.homeDirectory())
        try files.createDirectory(directory)
        let url = directory.appendingPathComponent(templateName)
        if !files.exists(url) {
            try files.write(Data(grokBotTemplate.utf8), to: url)
        }
        return url
    }

    public static func account(from data: Data, filename: String, now: Date, staleAfter: TimeInterval) -> AccountQuota {
        guard let root = JSONValue.object(from: data) else {
            return invalid(filename: filename, message: "无法解析 \(filename)。", now: now)
        }
        let providerName = JSONValue.string(root["provider"]) ?? "自定义"
        let explicitID = JSONValue.string(root["providerId"]) ?? JSONValue.string(root["providerID"])
        let providerID = explicitID ?? slug(providerName)
        let account = JSONValue.string(root["account"]) ?? JSONValue.string(root["accountId"]) ?? filename
        let accountID = JSONValue.string(root["accountId"]) ?? account
        let plan = JSONValue.string(root["plan"])
        let updated = DateParsing.date(from: root["updatedAt"])
        let note = JSONValue.string(root["note"])
        let error = JSONValue.string(root["error"])
        let windows = parseWindows(root["windows"])
        let id = "manual:\(providerID):\(accountID)"
        let known = windows.contains { $0.usageKnown && $0.remainingPercent != nil }
        var stale = false
        var message: String?
        if let error {
            stale = true
            message = error
        } else if updated == nil && !known {
            // Template never filled in: show 「未配置」, not a broken stale turtle.
            stale = false
            message = note ?? "还没有额度数据。"
        } else if let updated, now.timeIntervalSince(updated) > staleAfter {
            stale = true
            message = "数据已过期。"
        } else if !known {
            stale = true
            message = note ?? "额度窗口里没有剩余百分比。"
        }
        return AccountQuota(
            id: id,
            providerID: providerID,
            providerName: canonicalProviderName(id: providerID, fallback: providerName),
            accountLabel: account,
            plan: plan,
            windows: windows,
            updatedAt: updated ?? now,
            stale: stale,
            errorMessage: message,
            source: "manual",
            origin: (updated == nil && !known && error == nil) ? "unconfigured:" + filename : filename
        )
    }

    public static func slug(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("grok") && lower.contains("bot") { return "grok-bot" }
        if lower == "codex" { return "codex" }
        if lower.contains("antigravity") { return "antigravity" }
        if lower.contains("gemini") { return "gemini" }
        if lower == "grok" || lower.contains("supergrok") { return "grok" }
        if lower == "xai" || lower.contains("x.ai") { return "xai" }
        let scalars = lower.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) { return Character(scalar) }
            return "-"
        }
        let collapsed = String(scalars).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "manual" : collapsed
    }

    private static func parseWindows(_ value: Any?) -> [QuotaWindow] {
        guard let rows = JSONValue.array(value) else { return [] }
        var windows: [QuotaWindow] = []
        for (index, row) in rows.enumerated() {
            guard let object = JSONValue.dictionary(row) else { continue }
            let name = JSONValue.string(object["name"]) ?? "额度"
            let id = JSONValue.string(object["id"]) ?? "window-\(index)"
            let remaining = JSONValue.double(object["remainingPercent"] ?? object["remaining"])
            let used = JSONValue.double(object["usedPercent"] ?? object["used"])
            let resolvedRemaining: Double?
            if let remaining {
                resolvedRemaining = clampPercent(remaining)
            } else if let used {
                resolvedRemaining = remainingFromUsed(used)
            } else {
                resolvedRemaining = nil
            }
            let credits = JSONValue.double(object["credits"])
            windows.append(
                QuotaWindow(
                    id: id,
                    name: name,
                    usedPercent: resolvedRemaining.map { remainingFromUsed($0) } ?? used,
                    remainingPercent: resolvedRemaining,
                    resetsAt: DateParsing.date(from: object["resetsAt"] ?? object["resetAt"]),
                    credits: credits,
                    usageKnown: resolvedRemaining != nil,
                    meter: credits != nil && resolvedRemaining == nil ? .usd : .percent
                )
            )
        }
        return windows
    }

    private static func invalid(filename: String, message: String, now: Date) -> AccountQuota {
        AccountQuota(
            id: "manual:invalid:\(filename)",
            providerID: "manual",
            providerName: "自定义 JSON",
            accountLabel: filename,
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: "manual",
            origin: filename
        )
    }
}

public struct ManualJSONProvider: QuotaProvider {
    public let id = "manual"
    public let displayName = "自定义 JSON"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        let directory = AppPaths.manualDirectory(home: context.files.homeDirectory())
        guard context.files.exists(directory), context.files.isDirectory(directory) else {
            return ProviderResult(accounts: [], error: ManualJSON.missingMessage)
        }
        let files = (try? context.files.list(directory)) ?? []
        let jsonFiles = files.filter { url in
            let name = url.lastPathComponent
            return name.hasSuffix(".json") && !name.hasPrefix(".") && !context.files.isDirectory(url)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        if jsonFiles.isEmpty {
            return ProviderResult(accounts: [], error: ManualJSON.missingMessage)
        }
        var accounts: [AccountQuota] = []
        for url in jsonFiles {
            let name = url.lastPathComponent
            guard let data = try? context.files.read(url) else {
                accounts.append(
                    AccountQuota(
                        id: "manual:unreadable:\(name)",
                        providerID: "manual",
                        providerName: "自定义 JSON",
                        accountLabel: name,
                        updatedAt: context.now,
                        stale: true,
                        errorMessage: "无法读取 \(name)。",
                        source: "manual",
                        origin: name
                    )
                )
                continue
            }
            let account = ManualJSON.account(
                from: data,
                filename: name,
                now: context.now,
                staleAfter: TimeInterval(context.config.manualStaleAfterSeconds)
            )
            if context.config.disabledAccountIDs.contains(account.id) { continue }
            accounts.append(account)
        }
        return ProviderResult(accounts: accounts)
    }
}
