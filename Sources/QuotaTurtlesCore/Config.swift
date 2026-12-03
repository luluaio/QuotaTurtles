import Foundation

public struct AppConfig: Equatable, Sendable, Codable {
    public var refreshIntervalSeconds: Int
    public var showTurtles: Bool
    public var showAllWindows: Bool
    public var showResetCountdown: Bool
    public var turtleScale: Double
    public var launchAtLogin: Bool
    public var proxyURL: String
    public var enabledProviders: [String: Bool]
    public var disabledAccountIDs: [String]
    public var codexExtraHomes: [String]
    public var geminiExtraHomes: [String]
    public var grokExtraHomes: [String]
    public var useCodexBarFallback: Bool
    public var manualStaleAfterSeconds: Int
    public var xaiFullScaleUSD: Double
    public var remindersEnabled: Bool
    public var remindSoonHours: Double
    public var remindSoonRemaining: Double
    public var remindUrgentHours: Double
    public var remindUrgentRemaining: Double
    public var idleInteractions: Bool
    public var eventAPIEnabled: Bool
    /// Minutes without any activity before a turtle crawls home to sleep.
    public var idleSleepMinutes: Double = 3
    /// "system" (default) / "zh" / "en".
    public var uiLanguage: String = "system"
    /// Global hotkey for one-click hide / show (empty = off).
    public var hideHotkey: String = "ctrl+opt+cmd+t"
    /// NSWindow.sharingType = .none on overlay windows (excluded from screen sharing / recording where macOS honours it).
    public var hideFromScreenSharing: Bool = true
    public var weatherEnabled: Bool = true
    /// Optional manual weather location; empty = automatic (macOS location → IP hint → time zone).
    public var weatherCity: String = ""
    public var weatherLatitude: Double? = nil
    public var weatherLongitude: Double? = nil
    /// Multiple working turtles march together in a neat squad convoy.
    public var squadModeEnabled: Bool = true
    /// Post a silent quota summary notification while the Mac is locked (auto-cleared on unlock).
    public var lockScreenNotificationEnabled: Bool = true
    /// Opt-in: composite a crisp quota card onto the desktop/lock wallpaper while locked, restoring on unlock.
    public var lockScreenWallpaperEnabled: Bool = false
    /// Read Gemini App Usage Limits page via macOS Accessibility when the user opens that page.
    public var geminiAppAccessibilityEnabled: Bool = true

    public static let `default` = AppConfig(
        refreshIntervalSeconds: 60,
        showTurtles: true,
        showAllWindows: false,
        showResetCountdown: true,
        turtleScale: 1,
        launchAtLogin: false,
        proxyURL: "",
        enabledProviders: [:],
        disabledAccountIDs: [],
        codexExtraHomes: [],
        geminiExtraHomes: [],
        grokExtraHomes: [],
        useCodexBarFallback: false,
        manualStaleAfterSeconds: 6 * 60 * 60,
        xaiFullScaleUSD: 20,
        remindersEnabled: true,
        remindSoonHours: 24,
        remindSoonRemaining: 40,
        remindUrgentHours: 6,
        remindUrgentRemaining: 25,
        idleInteractions: true,
        eventAPIEnabled: true
    )

    public init(
        refreshIntervalSeconds: Int,
        showTurtles: Bool,
        showAllWindows: Bool,
        showResetCountdown: Bool,
        turtleScale: Double,
        launchAtLogin: Bool,
        proxyURL: String,
        enabledProviders: [String: Bool],
        disabledAccountIDs: [String],
        codexExtraHomes: [String],
        geminiExtraHomes: [String],
        grokExtraHomes: [String],
        useCodexBarFallback: Bool,
        manualStaleAfterSeconds: Int,
        xaiFullScaleUSD: Double,
        remindersEnabled: Bool,
        remindSoonHours: Double,
        remindSoonRemaining: Double,
        remindUrgentHours: Double,
        remindUrgentRemaining: Double,
        idleInteractions: Bool,
        eventAPIEnabled: Bool
    ) {
        self.refreshIntervalSeconds = refreshIntervalSeconds
        self.showTurtles = showTurtles
        self.showAllWindows = showAllWindows
        self.showResetCountdown = showResetCountdown
        self.turtleScale = turtleScale
        self.launchAtLogin = launchAtLogin
        self.proxyURL = proxyURL
        self.enabledProviders = enabledProviders
        self.disabledAccountIDs = disabledAccountIDs
        self.codexExtraHomes = codexExtraHomes
        self.geminiExtraHomes = geminiExtraHomes
        self.grokExtraHomes = grokExtraHomes
        self.useCodexBarFallback = useCodexBarFallback
        self.manualStaleAfterSeconds = manualStaleAfterSeconds
        self.xaiFullScaleUSD = xaiFullScaleUSD
        self.remindersEnabled = remindersEnabled
        self.remindSoonHours = remindSoonHours
        self.remindSoonRemaining = remindSoonRemaining
        self.remindUrgentHours = remindUrgentHours
        self.remindUrgentRemaining = remindUrgentRemaining
        self.idleInteractions = idleInteractions
        self.eventAPIEnabled = eventAPIEnabled
        normalize()
    }

    public var reminderPolicy: ReminderPolicy {
        ReminderPolicy(
            enabled: remindersEnabled,
            soonWithin: remindSoonHours * 3600,
            soonRemaining: remindSoonRemaining,
            urgentWithin: remindUrgentHours * 3600,
            urgentRemaining: remindUrgentRemaining
        )
    }

    public func isProviderEnabled(_ id: String) -> Bool {
        enabledProviders[id] ?? true
    }

    public var staleAfter: TimeInterval {
        TimeInterval(max(180, refreshIntervalSeconds * 3))
    }

    public mutating func normalize() {
        if refreshIntervalSeconds < 15 { refreshIntervalSeconds = 15 }
        if refreshIntervalSeconds > 3600 { refreshIntervalSeconds = 3600 }
        if turtleScale < 0.6 { turtleScale = 0.6 }
        if turtleScale > 2 { turtleScale = 2 }
        if manualStaleAfterSeconds < 60 { manualStaleAfterSeconds = 60 }
        if xaiFullScaleUSD < 1 { xaiFullScaleUSD = 1 }
        if remindSoonHours < 1 { remindSoonHours = 1 }
        if remindSoonHours > 168 { remindSoonHours = 168 }
        if remindUrgentHours < 1 { remindUrgentHours = 1 }
        if remindUrgentHours > remindSoonHours { remindUrgentHours = remindSoonHours }
        remindSoonRemaining = min(100, max(0, remindSoonRemaining))
        remindUrgentRemaining = min(100, max(0, remindUrgentRemaining))
        proxyURL = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if idleSleepMinutes < 0.5 { idleSleepMinutes = 0.5 }
        if idleSleepMinutes > 240 { idleSleepMinutes = 240 }
        weatherCity = weatherCity.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum CodingKeys: String, CodingKey {
        case refreshIntervalSeconds, showTurtles, showAllWindows, showResetCountdown
        case turtleScale, launchAtLogin, proxyURL, enabledProviders, disabledAccountIDs
        case codexExtraHomes, geminiExtraHomes, grokExtraHomes, useCodexBarFallback
        case manualStaleAfterSeconds, xaiFullScaleUSD
        case remindersEnabled, remindSoonHours, remindSoonRemaining
        case remindUrgentHours, remindUrgentRemaining, idleInteractions, eventAPIEnabled
        case idleSleepMinutes, uiLanguage, hideHotkey, hideFromScreenSharing, weatherEnabled, weatherCity, weatherLatitude, weatherLongitude
        case squadModeEnabled, lockScreenNotificationEnabled, lockScreenWallpaperEnabled, geminiAppAccessibilityEnabled
    }

    public init(from decoder: Decoder) throws {
        let defaults = AppConfig.default
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds) ?? defaults.refreshIntervalSeconds
        showTurtles = try c.decodeIfPresent(Bool.self, forKey: .showTurtles) ?? defaults.showTurtles
        showAllWindows = try c.decodeIfPresent(Bool.self, forKey: .showAllWindows) ?? defaults.showAllWindows
        showResetCountdown = try c.decodeIfPresent(Bool.self, forKey: .showResetCountdown) ?? defaults.showResetCountdown
        turtleScale = try c.decodeIfPresent(Double.self, forKey: .turtleScale) ?? defaults.turtleScale
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        proxyURL = try c.decodeIfPresent(String.self, forKey: .proxyURL) ?? ""
        enabledProviders = try c.decodeIfPresent([String: Bool].self, forKey: .enabledProviders) ?? [:]
        disabledAccountIDs = try c.decodeIfPresent([String].self, forKey: .disabledAccountIDs) ?? []
        codexExtraHomes = try c.decodeIfPresent([String].self, forKey: .codexExtraHomes) ?? []
        geminiExtraHomes = try c.decodeIfPresent([String].self, forKey: .geminiExtraHomes) ?? []
        grokExtraHomes = try c.decodeIfPresent([String].self, forKey: .grokExtraHomes) ?? []
        useCodexBarFallback = try c.decodeIfPresent(Bool.self, forKey: .useCodexBarFallback) ?? false
        manualStaleAfterSeconds = try c.decodeIfPresent(Int.self, forKey: .manualStaleAfterSeconds) ?? defaults.manualStaleAfterSeconds
        xaiFullScaleUSD = try c.decodeIfPresent(Double.self, forKey: .xaiFullScaleUSD) ?? defaults.xaiFullScaleUSD
        remindersEnabled = try c.decodeIfPresent(Bool.self, forKey: .remindersEnabled) ?? defaults.remindersEnabled
        remindSoonHours = try c.decodeIfPresent(Double.self, forKey: .remindSoonHours) ?? defaults.remindSoonHours
        remindSoonRemaining = try c.decodeIfPresent(Double.self, forKey: .remindSoonRemaining) ?? defaults.remindSoonRemaining
        remindUrgentHours = try c.decodeIfPresent(Double.self, forKey: .remindUrgentHours) ?? defaults.remindUrgentHours
        remindUrgentRemaining = try c.decodeIfPresent(Double.self, forKey: .remindUrgentRemaining) ?? defaults.remindUrgentRemaining
        idleInteractions = try c.decodeIfPresent(Bool.self, forKey: .idleInteractions) ?? defaults.idleInteractions
        eventAPIEnabled = try c.decodeIfPresent(Bool.self, forKey: .eventAPIEnabled) ?? defaults.eventAPIEnabled
        idleSleepMinutes = try c.decodeIfPresent(Double.self, forKey: .idleSleepMinutes) ?? 3
        uiLanguage = try c.decodeIfPresent(String.self, forKey: .uiLanguage) ?? "system"
        hideHotkey = try c.decodeIfPresent(String.self, forKey: .hideHotkey) ?? "ctrl+opt+cmd+t"
        hideFromScreenSharing = try c.decodeIfPresent(Bool.self, forKey: .hideFromScreenSharing) ?? true
        weatherEnabled = try c.decodeIfPresent(Bool.self, forKey: .weatherEnabled) ?? true
        weatherCity = try c.decodeIfPresent(String.self, forKey: .weatherCity) ?? ""
        weatherLatitude = try c.decodeIfPresent(Double.self, forKey: .weatherLatitude)
        weatherLongitude = try c.decodeIfPresent(Double.self, forKey: .weatherLongitude)
        squadModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .squadModeEnabled) ?? true
        lockScreenNotificationEnabled = try c.decodeIfPresent(Bool.self, forKey: .lockScreenNotificationEnabled) ?? true
        lockScreenWallpaperEnabled = try c.decodeIfPresent(Bool.self, forKey: .lockScreenWallpaperEnabled) ?? false
        geminiAppAccessibilityEnabled = try c.decodeIfPresent(Bool.self, forKey: .geminiAppAccessibilityEnabled) ?? true
        normalize()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(refreshIntervalSeconds, forKey: .refreshIntervalSeconds)
        try c.encode(showTurtles, forKey: .showTurtles)
        try c.encode(showAllWindows, forKey: .showAllWindows)
        try c.encode(showResetCountdown, forKey: .showResetCountdown)
        try c.encode(turtleScale, forKey: .turtleScale)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(proxyURL, forKey: .proxyURL)
        try c.encode(enabledProviders, forKey: .enabledProviders)
        try c.encode(disabledAccountIDs, forKey: .disabledAccountIDs)
        try c.encode(codexExtraHomes, forKey: .codexExtraHomes)
        try c.encode(geminiExtraHomes, forKey: .geminiExtraHomes)
        try c.encode(grokExtraHomes, forKey: .grokExtraHomes)
        try c.encode(useCodexBarFallback, forKey: .useCodexBarFallback)
        try c.encode(manualStaleAfterSeconds, forKey: .manualStaleAfterSeconds)
        try c.encode(xaiFullScaleUSD, forKey: .xaiFullScaleUSD)
        try c.encode(remindersEnabled, forKey: .remindersEnabled)
        try c.encode(remindSoonHours, forKey: .remindSoonHours)
        try c.encode(remindSoonRemaining, forKey: .remindSoonRemaining)
        try c.encode(remindUrgentHours, forKey: .remindUrgentHours)
        try c.encode(remindUrgentRemaining, forKey: .remindUrgentRemaining)
        try c.encode(idleInteractions, forKey: .idleInteractions)
        try c.encode(eventAPIEnabled, forKey: .eventAPIEnabled)
        try c.encode(idleSleepMinutes, forKey: .idleSleepMinutes)
        try c.encode(uiLanguage, forKey: .uiLanguage)
        try c.encode(hideHotkey, forKey: .hideHotkey)
        try c.encode(hideFromScreenSharing, forKey: .hideFromScreenSharing)
        try c.encode(weatherEnabled, forKey: .weatherEnabled)
        try c.encode(weatherCity, forKey: .weatherCity)
        try c.encodeIfPresent(weatherLatitude, forKey: .weatherLatitude)
        try c.encodeIfPresent(weatherLongitude, forKey: .weatherLongitude)
        try c.encode(squadModeEnabled, forKey: .squadModeEnabled)
        try c.encode(lockScreenNotificationEnabled, forKey: .lockScreenNotificationEnabled)
        try c.encode(lockScreenWallpaperEnabled, forKey: .lockScreenWallpaperEnabled)
        try c.encode(geminiAppAccessibilityEnabled, forKey: .geminiAppAccessibilityEnabled)
    }
}

public enum AppPaths {
    public static func supportDirectory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/QuotaTurtles", isDirectory: true)
    }

    public static func configFile(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("config.json")
    }

    public static func secretsFile(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("secrets.json")
    }

    public static func manualDirectory(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("manual", isDirectory: true)
    }

    public static func eventsDirectory(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("events", isDirectory: true)
    }

    public static func reminderLogFile(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("reminders.json")
    }

    public static func geminiAppCacheFile(home: URL) -> URL {
        supportDirectory(home: home).appendingPathComponent("gemini-app-cache.json")
    }
}

public func expandHomePath(_ path: String, home: URL) -> URL {
    if path == "~" { return home }
    if path.hasPrefix("~/") {
        let rest = String(path.dropFirst(2))
        return rest.isEmpty ? home : home.appendingPathComponent(rest)
    }
    return URL(fileURLWithPath: path)
}

public struct LoadOutcome<Value> {
    public var value: Value
    public var warning: String?

    public init(value: Value, warning: String? = nil) {
        self.value = value
        self.warning = warning
    }
}

public struct ConfigStore {
    public var files: any FileSystem

    public init(files: any FileSystem) {
        self.files = files
    }

    public func loadConfig() -> LoadOutcome<AppConfig> {
        let url = AppPaths.configFile(home: files.homeDirectory())
        guard files.exists(url) else { return LoadOutcome(value: .default) }
        do {
            let data = try files.read(url)
            let decoder = JSONDecoder()
            let config = try decoder.decode(AppConfig.self, from: data)
            return LoadOutcome(value: config)
        } catch {
            backupCorrupt(url)
            return LoadOutcome(value: .default, warning: "配置文件无法读取，已改用默认设置，并把原文件复制为 config.json.bad。")
        }
    }

    public func saveConfig(_ config: AppConfig) throws {
        var copy = config
        copy.normalize()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(copy)
        let url = AppPaths.configFile(home: files.homeDirectory())
        try files.createDirectory(url.deletingLastPathComponent())
        try files.write(data, to: url)
        try? files.setPOSIXPermissions(url, 0o600)
    }

    public func loadSecrets() -> LoadOutcome<Secrets> {
        let url = AppPaths.secretsFile(home: files.homeDirectory())
        guard files.exists(url) else { return LoadOutcome(value: .empty) }
        do {
            let data = try files.read(url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let secrets = try decoder.decode(Secrets.self, from: data)
            return LoadOutcome(value: secrets)
        } catch {
            backupCorrupt(url)
            return LoadOutcome(value: .empty, warning: "无法读取 secrets.json，已保留副本 secrets.json.bad。已保存的账号需要重新添加。")
        }
    }

    public func saveSecrets(_ secrets: Secrets) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(secrets)
        let url = AppPaths.secretsFile(home: files.homeDirectory())
        try files.createDirectory(url.deletingLastPathComponent())
        try files.write(data, to: url)
        try? files.setPOSIXPermissions(url, 0o600)
    }

    private func backupCorrupt(_ url: URL) {
        guard let data = try? files.read(url) else { return }
        let backup = url.appendingPathExtension("bad")
        try? files.write(data, to: backup)
        try? files.setPOSIXPermissions(backup, 0o600)
    }
}

public struct ProxyConfig: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case http
        case socks5
    }

    public var host: String
    public var port: Int
    public var kind: Kind

    public init(host: String, port: Int, kind: Kind) {
        self.host = host
        self.port = port
        self.kind = kind
    }

    public static func parse(_ raw: String) -> ProxyConfig? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: withScheme), let host = components.host, !host.isEmpty else {
            return nil
        }
        let kind: Kind
        switch (components.scheme ?? "http").lowercased() {
        case "http", "https":
            kind = .http
        case "socks", "socks5":
            kind = .socks5
        default:
            return nil
        }
        let port = components.port ?? (kind == .socks5 ? 1080 : 80)
        guard port > 0, port < 65536 else { return nil }
        return ProxyConfig(host: host, port: port, kind: kind)
    }

    public static func bypassesProxy(host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower.hasSuffix(".local")
    }

    public var sessionDictionary: [String: Any] {
        switch kind {
        case .http:
            return [
                "HTTPEnable": 1,
                "HTTPProxy": host,
                "HTTPPort": port,
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": port,
                "ExceptionsList": ["localhost", "127.0.0.1", "*.local"],
            ]
        case .socks5:
            return [
                "SOCKSEnable": 1,
                "SOCKSProxy": host,
                "SOCKSPort": port,
            ]
        }
    }

    public var environment: [String: String] {
        let scheme = kind == .socks5 ? "socks5" : "http"
        let url = "\(scheme)://\(host):\(port)"
        let bypass = "localhost,127.0.0.1,::1"
        return [
            "HTTP_PROXY": url,
            "HTTPS_PROXY": url,
            "http_proxy": url,
            "https_proxy": url,
            "ALL_PROXY": url,
            "all_proxy": url,
            "NO_PROXY": bypass,
            "no_proxy": bypass,
        ]
    }
}

public func proxyEnvironment(from raw: String) -> [String: String] {
    guard let proxy = ProxyConfig.parse(raw) else {
        return ["NO_PROXY": "localhost,127.0.0.1,::1", "no_proxy": "localhost,127.0.0.1,::1"]
    }
    return proxy.environment
}
