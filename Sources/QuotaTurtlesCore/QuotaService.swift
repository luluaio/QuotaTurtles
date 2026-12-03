import Foundation

public struct RefreshReport: Sendable {
    public var accounts: [AccountQuota]
    public var refreshedAntigravity: [AntigravityCredential]

    public init(accounts: [AccountQuota], refreshedAntigravity: [AntigravityCredential]) {
        self.accounts = accounts
        self.refreshedAntigravity = refreshedAntigravity
    }
}

public struct QuotaService: Sendable {
    public var providers: [any QuotaProvider]
    public var fallback: CodexBarCLIProvider

    public init(
        providers: [any QuotaProvider] = [
            CodexProvider(),
            AntigravityProvider(),
            GeminiProvider(),
            GrokProvider(),
            XAIProvider(),
            CursorProvider(),
            ManualJSONProvider(),
        ],
        fallback: CodexBarCLIProvider = CodexBarCLIProvider()
    ) {
        self.providers = providers
        self.fallback = fallback
    }

    public func refresh(_ context: ProviderContext) async -> RefreshReport {
        var tagged: [(Int, ProviderResult)] = []
        for (index, provider) in providers.enumerated() {
            if !context.config.isProviderEnabled(provider.id) { continue }
            let result = await provider.fetch(context)
            tagged.append((index, result))
        }

        var accounts: [AccountQuota] = []
        var refreshed: [AntigravityCredential] = []
        for (index, result) in tagged {
            let provider = providers[index]
            refreshed.append(contentsOf: result.refreshedAntigravity)
            let visible = result.accounts.filter { !context.config.disabledAccountIDs.contains($0.id) }
            let usable = visible.contains { account in
                !account.stale && account.windows.contains { $0.usageKnown && $0.remainingPercent != nil }
            }
            if context.config.useCodexBarFallback, provider.id != "manual", provider.id != "cursor", !usable {
                let fallbackResult = await fallback.fetch(providerID: provider.id, context: context)
                let fallbackAccounts = fallbackResult.accounts.filter { !context.config.disabledAccountIDs.contains($0.id) }
                if fallbackAccounts.contains(where: { !$0.windows.isEmpty && !$0.stale }) {
                    accounts.append(contentsOf: fallbackAccounts)
                    continue
                }
            }
            // Not logged in to Cursor: no extra turtle; the manual Grok Bot turtle stays.
            if provider.id == "cursor", visible.isEmpty { continue }
            if visible.isEmpty, result.accounts.isEmpty {
                let message = result.error ?? "没有额度数据。"
                accounts.append(
                    AccountQuota.hint(
                        providerID: provider.id,
                        providerName: provider.displayName,
                        message: message,
                        now: context.now,
                        source: provider.id
                    )
                )
            } else {
                accounts.append(contentsOf: visible)
            }
        }
        return RefreshReport(accounts: accounts, refreshedAntigravity: refreshed)
    }
}
