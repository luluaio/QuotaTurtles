import Foundation

public enum XAIParser {
    public static let missingMessage = "还没有 xAI 账号。请在设置里添加 Team ID 和 Management API key（不是推理用的 API key）。"

    /// Prepaid ledger is stored as inverted USD cents. A $10 top-up is `"-1000"`.
    public static func balanceDollars(from data: Data) -> Double? {
        guard let root = JSONValue.object(from: data) else { return nil }
        let total = JSONValue.dictionary(root["total"]) ?? root
        guard let cents = JSONValue.double(total["val"] ?? root["val"] ?? root["balance"]) else { return nil }
        return -cents / 100
    }

    public static func invoiceSpendDollars(from data: Data) -> Double? {
        guard let root = JSONValue.object(from: data) else { return nil }
        let invoice = JSONValue.dictionary(root["coreInvoice"]) ?? root
        guard let cents = JSONValue.double(invoice["amountAfterVat"]) else { return nil }
        return cents / 100
    }

    public static func window(balanceUSD: Double, spendUSD: Double?, fullScale: Double, now: Date) -> QuotaWindow {
        let live = balanceUSD - (spendUSD ?? 0)
        let scale = max(1, fullScale)
        let remaining = clampPercent(live / scale * 100)
        return QuotaWindow(
            id: "xai-balance",
            name: "预付余额",
            usedPercent: remainingFromUsed(remaining),
            remainingPercent: remaining,
            resetsAt: nil,
            credits: live,
            usageKnown: true,
            meter: .usd
        )
    }
}

public struct XAIProvider: QuotaProvider {
    public let id = "xai"
    public let displayName = "xAI"

    public init() {}

    public func fetch(_ context: ProviderContext) async -> ProviderResult {
        var accounts = context.secrets.xai.filter { !$0.apiKey.isEmpty && !$0.teamID.isEmpty }
        if accounts.isEmpty,
           let key = context.environment["XAI_MANAGEMENT_API_KEY"], !key.isEmpty,
           let team = context.environment["XAI_TEAM_ID"], !team.isEmpty {
            accounts = [XAIAccount(label: team, teamID: team, apiKey: key)]
        }
        if accounts.isEmpty {
            return ProviderResult(accounts: [], error: XAIParser.missingMessage)
        }
        var results: [AccountQuota] = []
        for account in accounts {
            let id = "xai:\(account.teamID)"
            if context.config.disabledAccountIDs.contains(id) { continue }
            let label = account.label.isEmpty ? account.teamID : account.label
            guard let team = account.teamID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let balanceURL = URL(string: "https://management-api.x.ai/v1/billing/teams/\(team)/prepaid/balance")
            else { continue }
            let headers = [
                "Authorization": "Bearer \(account.apiKey)",
                "Accept": "application/json",
            ]
            do {
                let response = try await performHTTP(
                    HTTPRequest(url: balanceURL, method: "GET", headers: headers, timeout: 20),
                    transport: context.transport,
                    sleeper: context.sleeper
                )
                guard (200..<300).contains(response.statusCode), let balance = XAIParser.balanceDollars(from: response.body) else {
                    let message = (200..<300).contains(response.statusCode)
                        ? "xAI 余额数据无法解析。"
                        : httpStatusMessage(provider: "xAI", status: response.statusCode)
                    results.append(stale(id: id, label: label, message: message, team: account.teamID, now: context.now))
                    continue
                }
                var spend: Double?
                if let previewURL = URL(string: "https://management-api.x.ai/v1/billing/teams/\(team)/postpaid/invoice/preview"),
                   let preview = try? await context.transport.send(HTTPRequest(url: previewURL, method: "GET", headers: headers, timeout: 20)),
                   (200..<300).contains(preview.statusCode) {
                    spend = XAIParser.invoiceSpendDollars(from: preview.body)
                }
                let window = XAIParser.window(
                    balanceUSD: balance,
                    spendUSD: spend,
                    fullScale: context.config.xaiFullScaleUSD,
                    now: context.now
                )
                var details = [QuotaDetail(label: "账面余额", value: ChineseFormat.usd(balance))]
                if let spend, let live = window.credits {
                    details.append(QuotaDetail(label: "本周期已用", value: ChineseFormat.usd(spend)))
                    details.append(QuotaDetail(label: "预估剩余", value: ChineseFormat.usd(live)))
                }
                details.append(QuotaDetail(label: "满格参考", value: ChineseFormat.usd(context.config.xaiFullScaleUSD)))
                results.append(
                    AccountQuota(
                        id: id,
                        providerID: "xai",
                        providerName: "xAI",
                        accountLabel: label,
                        windows: [window],
                        details: details,
                        creditsBalance: window.credits,
                        updatedAt: context.now,
                        source: "xai-api",
                        origin: account.teamID
                    )
                )
            } catch {
                results.append(stale(id: id, label: label, message: Redaction.describeError(error), team: account.teamID, now: context.now))
            }
        }
        return ProviderResult(accounts: results)
    }

    private func stale(id: String, label: String, message: String, team: String, now: Date) -> AccountQuota {
        AccountQuota(
            id: id,
            providerID: "xai",
            providerName: "xAI",
            accountLabel: label,
            updatedAt: now,
            stale: true,
            errorMessage: message,
            source: "xai-api",
            origin: team
        )
    }
}
