import Foundation

public enum CodexBarParser {
    public static func accounts(from data: Data, providerHint: String, now: Date) -> [AccountQuota] {
        var results: [AccountQuota] = []
        for value in jsonValues(data) {
            if let account = account(from: value, providerHint: providerHint, now: now) {
                results.append(account)
            }
        }
        return results
    }

    public static func commandArguments(providerID: String) -> [String] {
        ["usage", "--json", "--provider", providerID, "--all-accounts"]
    }

    private static func account(from value: Any, providerHint: String, now: Date) -> AccountQuota? {
        guard let root = JSONValue.dictionary(value) else { return nil }
        if JSONValue.dictionary(root["usage"]) == nil && JSONValue.dictionary(root["primary"]) == nil {
            return nil
        }
        let usage = JSONValue.dictionary(root["usage"]) ?? root
        let providerID = JSONValue.string(root["provider"]) ?? providerHint
        let identity = JSONValue.dictionary(usage["identity"])
        let email = JSONValue.string(identity?["accountEmail"])
            ?? JSONValue.string(usage["accountEmail"])
            ?? JSONValue.string(root["account"])
            ?? JSONValue.string(root["accountEmail"])
        let plan = JSONValue.string(identity?["loginMethod"]) ?? JSONValue.string(usage["loginMethod"])
        let updated = DateParsing.date(from: usage["updatedAt"]) ?? now
        var windows: [QuotaWindow] = []
        if let primary = window(usage["primary"], id: "primary", fallback: "5小时") { windows.append(primary) }
        if let secondary = window(usage["secondary"], id: "secondary", fallback: "每周") { windows.append(secondary) }
        if let tertiary = window(usage["tertiary"], id: "tertiary", fallback: "额度") { windows.append(tertiary) }
        let credits = JSONValue.dictionary(root["credits"]) ?? JSONValue.dictionary(usage["credits"])
        let balance = JSONValue.double(credits?["remaining"] ?? credits?["balance"])
        var details: [QuotaDetail] = []
        if let balance {
            details.append(QuotaDetail(label: "积分", value: String(format: "%.0f", balance)))
        }
        let label = email ?? providerID
        let name = canonicalProviderName(id: providerID, fallback: providerID)
        return AccountQuota(
            id: "codexbar:\(providerID):\(label.lowercased())",
            providerID: providerID,
            providerName: name,
            accountLabel: label,
            plan: plan,
            windows: windows,
            details: details,
            creditsBalance: balance,
            updatedAt: updated,
            stale: windows.isEmpty,
            errorMessage: windows.isEmpty ? "CodexBar 没有返回额度窗口。" : nil,
            source: "codexbar",
            origin: "codexbar"
        )
    }

    private static func window(_ value: Any?, id: String, fallback: String) -> QuotaWindow? {
        guard let object = JSONValue.dictionary(value) else { return nil }
        guard let used = JSONValue.double(object["usedPercent"] ?? object["used_percent"]) else { return nil }
        let minutes = JSONValue.double(object["windowMinutes"] ?? object["window_minutes"]).map { Int($0) }
        let seconds = minutes.map { $0 * 60 }
        let name: String
        switch minutes {
        case 300: name = "5小时"
        case 10_080: name = "每周"
        case 43_200: name = "30天"
        default: name = windowName(forSeconds: seconds, primaryFallback: fallback)
        }
        return QuotaWindow(
            id: id,
            name: name,
            usedPercent: clampPercent(used),
            remainingPercent: remainingFromUsed(used),
            resetsAt: DateParsing.date(from: object["resetsAt"] ?? object["reset_at"]),
            limitWindowSeconds: seconds,
            usageKnown: true
        )
    }

    private static func jsonValues(_ data: Data) -> [Any] {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            if let array = object as? [Any] { return array }
            return [object]
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var values: [Any] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let slice = Data(line.utf8)
            if let object = try? JSONSerialization.jsonObject(with: slice) {
                values.append(object)
            }
        }
        if !values.isEmpty { return values }
        return splitConcatenated(text)
    }

    private static func splitConcatenated(_ text: String) -> [Any] {
        var values: [Any] = []
        var depth = 0
        var inString = false
        var escaped = false
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                if character == "\"" {
                    inString = true
                } else if character == "{" || character == "[" {
                    if depth == 0 { start = index }
                    depth += 1
                } else if character == "}" || character == "]" {
                    depth -= 1
                    if depth == 0, let began = start {
                        let slice = Data(text[began...index].utf8)
                        if let object = try? JSONSerialization.jsonObject(with: slice) {
                            values.append(object)
                        }
                        start = nil
                    }
                }
            }
            index = text.index(after: index)
        }
        return values
    }
}

public struct CodexBarCLIProvider: Sendable {
    public init() {}

    public func fetch(providerID: String, context: ProviderContext) async -> ProviderResult {
        let home = context.files.homeDirectory()
        guard let binary = ExecutableFinder.find(
            name: "codexbar",
            extraDirectories: ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path],
            path: context.environment["PATH"] ?? "",
            files: context.files
        ) else {
            return ProviderResult(accounts: [], error: "未找到 codexbar。")
        }
        let result = await context.commands.run(
            executable: binary.path,
            arguments: CodexBarParser.commandArguments(providerID: providerID),
            environment: proxyEnvironment(from: context.config.proxyURL),
            timeout: 20,
            workingDirectory: nil
        )
        let accounts = CodexBarParser.accounts(from: result.stdout, providerHint: providerID, now: context.now)
        if !accounts.isEmpty {
            return ProviderResult(accounts: accounts)
        }
        if result.timedOut {
            return ProviderResult(accounts: [], error: "codexbar 超时。")
        }
        return ProviderResult(accounts: [], error: "codexbar 没有返回 \(providerID) 的额度（退出码 \(result.exitCode)）。")
    }
}
