import Foundation

/// One-shot diagnostic: fetch every provider once and print a token-free summary.
/// Run with `QuotaTurtles --dump` (optionally `--proxy http://127.0.0.1:7897`).
public enum DebugDump {
    public static func run(arguments: [String]) async -> String {
        let files = LocalFileSystem()
        let store = ConfigStore(files: files)
        var config = store.loadConfig().value
        if let idx = arguments.firstIndex(of: "--proxy"), idx + 1 < arguments.count {
            config.proxyURL = arguments[idx + 1]
        }
        let secrets = store.loadSecrets().value
        let context = ProviderContext(
            config: config,
            secrets: secrets,
            transport: URLSessionHTTPTransport(proxy: ProxyConfig.parse(config.proxyURL)),
            files: files,
            commands: ProcessCommandRunner(),
            now: Date()
        )
        var out = "proxy=\(config.proxyURL.isEmpty ? "(none)" : "(configured)")\n"
        for provider in QuotaService().providers {
            let enabled = config.isProviderEnabled(provider.id)
            let started = Date()
            let result = await provider.fetch(context)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            out += "== \(provider.id) enabled=\(enabled) \(ms)ms accounts=\(result.accounts.count) error=\(Redaction.scrub(result.error ?? "-"))\n"
            for account in result.accounts {
                out += "  - \(account.id) label=\(account.accountLabel) plan=\(account.plan ?? "-") stale=\(account.stale) hint=\(account.isHint) err=\(Redaction.scrub(account.errorMessage ?? "-"))\n"
                for w in account.windows {
                    let rem = w.remainingPercent.map { String(format: "%.1f", $0) } ?? "nil"
                    let reset = w.resetsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
                    out += "      [\(w.id)] \(w.name) remaining=\(rem) known=\(w.usageKnown) resets=\(reset)\n"
                }
            }
        }
        return out
    }
}
