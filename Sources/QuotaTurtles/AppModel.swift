#if canImport(AppKit)
import AppKit
import Combine
import Darwin
import Foundation
import QuotaTurtlesCore
import ServiceManagement

enum InteractionKind: Equatable {
    case handoff
    case reportSuccess
    case reportFailure
    case celebrate
    case peek
    case chat
}

struct InteractionCue {
    var kind: InteractionKind
    var fromID: String
    var toID: String
    var text: String
    var reply: String
}

@MainActor
final class AppModel: ObservableObject {
    @Published var config: AppConfig {
        didSet { invalidateSpecCache() }
    }
    @Published var secrets: Secrets
    @Published var accounts: [AccountQuota] = [] {
        didSet { invalidateSpecCache() }
    }
    @Published var refreshing = false
    @Published var statusMessage = ""
    @Published private(set) var activities: [String: AgentActivity] = [:]
    @Published private(set) var antigravityActiveModel: AntigravityActiveModel? {
        didSet { invalidateSpecCache() }
    }
    private(set) var localAntigravityEmail: String?
    var board = DelegationBoard()
    var reminderLog = ReminderLog()
    private(set) var guestActors: [TurtleActor] = [] {
        didSet { invalidateSpecCache() }
    }
    private var cachedSpecs: (specs: [TurtleSpec], byID: [String: TurtleSpec], builtAt: Date)?

    let service = QuotaService()
    private let files: LocalFileSystem
    private let store: ConfigStore
    private var refreshTimer: Timer?
    private var refreshTask: Task<Void, Never>?
    private var watcher: DirectoryWatcher?
    private var grokBotWatcher: DirectoryWatcher?
    var onInterfaceChange: (@MainActor () -> Void)?
    /// Two turtles interact (handoff / report / celebrate / peek / chat): the overlay choreographs them.
    var onInteraction: (@MainActor (InteractionCue) -> Void)?
    var onDemoCollab: (@MainActor () -> Void)?
    var onDemoBusy: (@MainActor () -> Void)?
    /// The overlay owns the persisted manual nest choice; snapshots share that same choice.
    var isManuallyNested: ((String) -> Bool)?
    var openSettings: (@MainActor () -> Void)?
    /// Last time each turtle's agent showed any activity (events, session logs, processes via EventCenter).
    private(set) var lastActive: [String: Date] = [:]
    let launchedAt = Date()
    lazy var weather = WeatherService(model: self)
    lazy var focusGuard = FocusGuard(supportDirectory: supportURL())
    lazy var lockScreen = LockScreenManager(model: self)
    lazy var geminiAppReader = GeminiAppReader(model: self)

    init(files: LocalFileSystem = LocalFileSystem()) {
        self.files = files
        store = ConfigStore(files: files)
        let loadedConfig = store.loadConfig()
        let loadedSecrets = store.loadSecrets()
        config = loadedConfig.value
        secrets = loadedSecrets.value
        L10n.setting = UILanguage(rawValue: loadedConfig.value.uiLanguage) ?? .system
        statusMessage = loadedConfig.warning ?? loadedSecrets.warning ?? ""
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                L10n.refreshSystemLocale()
                self?.invalidateSpecCache()
                self?.lockScreen.scheduleSync(force: true)
                self?.onInterfaceChange?()
            }
        }
    }

    func start() {
        do {
            _ = try ManualJSON.installTemplateIfNeeded(files: files)
        } catch {
            statusMessage = "无法创建 manual 目录。"
        }
        config.launchAtLogin = LoginItem.isEnabled
        localAntigravityEmail = AntigravityLocalAccount.email(files: files)
        loadReminderLog()
        try? files.createDirectory(AppPaths.eventsDirectory(home: files.homeDirectory()))
        watchManualFolder()
        scheduleRefresh()
        refreshNow()
        onInterfaceChange?()
        Notifier.requestAccess()
        weather.start()
        focusGuard.onTrustChange = { [weak self] granted in
            guard let self else { return }
            self.invalidateSpecCache()
            self.objectWillChange.send()
            self.lockScreen.scheduleSync(force: true)
            self.onInterfaceChange?()
            if granted {
                self.geminiAppReader.scanNow()
            }
        }
        focusGuard.start()
        lockScreen.start()
        geminiAppReader.start()
        // Ask for Accessibility once (to find the focused text field); later only via the menu.
        let asked = "QuotaTurtles.askedAccessibility"
        if !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: asked) {
            UserDefaults.standard.set(true, forKey: asked)
            focusGuard.requestPermission(openSettings: false)
        }
    }

    func supportURL() -> URL {
        AppPaths.supportDirectory(home: files.homeDirectory())
    }

    /// Account-less events resolve one turtle, never broadcast activity across accounts.
    private func markActive(_ actor: TurtleActor, specs: [TurtleSpec], now: Date) {
        if let id = TurtleMatch.first(specs, actor: actor), let matched = specs.first(where: { $0.id == id }) {
            for spec in specs where spec.accountID == matched.accountID { lastActive[spec.id] = now }
        }
    }

    func invalidateSpecCache() {
        cachedSpecs = nil
    }

    func localAntigravityAccountID() -> String? {
        let localEmail = localAntigravityEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let localID = localEmail.map { "antigravity:" + $0 }
        let candidates = visibleAccounts().filter {
            $0.providerID == "antigravity" && !$0.isHint && !config.disabledAccountIDs.contains($0.id)
        }
        return candidates.first { $0.source == "agy" || $0.origin == "local" }?.id
            ?? candidates.first { $0.id == localID }?.id
    }

    private var explicitIntensityHints: [String: (intensity: Double, until: Date)] = [:]

    func activity(forAccountID accountID: String, specID: String? = nil, providerID: String, now: Date = Date()) -> AgentActivity {
        let base = activities[accountID]
            ?? specID.flatMap { activities[$0] }
            ?? .idle
        let hint = specID.flatMap { explicitIntensityHints[$0].flatMap { $0.until > now ? $0.intensity : nil } }
        let boardWorking = specID.map { board.isWorking($0) } ?? false
        if boardWorking || hint != nil {
            let intensity = max(base.intensity, max(boardWorking ? 0.58 : 0, hint ?? 0))
            return AgentActivity(
                intensity: intensity,
                cpuPercent: base.cpuPercent,
                startedAt: base.startedAt ?? now,
                lastSignalAt: now,
                reason: base.reason.isEmpty ? (boardWorking ? "collab" : "event") : base.reason,
                activeTask: specID.flatMap { board.activeTask(for: $0) } ?? base.activeTask
            )
        }
        return base
    }

    func activity(for spec: TurtleSpec, now: Date = Date()) -> AgentActivity {
        activity(forAccountID: spec.accountID, specID: spec.id, providerID: spec.providerID, now: now)
    }

    /// A working agent never sleeps: refresh ONLY the matching working account's turtles on each scan
    /// so an idle second account of the same provider can still sleep.
    func updateActivities(_ next: [String: AgentActivity], now: Date) {
        let summaryChanged = next.mapValues(\.level) != activities.mapValues(\.level)
        if summaryChanged {
            let stamp = ISO8601DateFormatter().string(from: now)
            let desc = next.keys.sorted().map { key -> String in
                let a = next[key]!
                return "\(shortHash(key))(\(a.level),\(String(format: "%.2f", a.intensity)),\(a.reason))"
            }.joined(separator: ",")
            let line = "\(stamp) busy=\(desc)\n"
            let url = supportURL().appendingPathComponent("activity.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
        activities = next
        if !next.isEmpty {
            let activeKeys = Set(next.keys)
            for spec in turtleSpecs(now: now) {
                if activeKeys.contains(spec.accountID) || activeKeys.contains(spec.id) {
                    lastActive[spec.id] = now
                }
            }
        }
        if summaryChanged {
            lockScreen.scheduleSync()
        }
    }

    func updateAntigravityActiveModel(_ next: AntigravityActiveModel?) {
        guard antigravityActiveModel?.poolID != next?.poolID || antigravityActiveModel?.displayName != next?.displayName else {
            return
        }
        antigravityActiveModel = next
        lockScreen.scheduleSync()
        onInterfaceChange?()
    }

    func markActive(specID: String, now: Date = Date()) {
        lastActive[specID] = now
    }

    func isAsleep(spec: TurtleSpec, activity: AgentActivity, now: Date, manuallyInNest: Bool? = nil) -> Bool {
        let last = max(lastActive[spec.id] ?? .distantPast, launchedAt)
        return TurtleSleepPolicy.isAsleep(
            isWorking: board.isWorking(spec.id) || activity.isWorking,
            manuallyInNest: manuallyInNest ?? isManuallyNested?(spec.id) ?? false,
            idleSeconds: now.timeIntervalSince(last), idleThreshold: config.idleSleepMinutes * 60
        )
    }

    /// True when the turtle's agent has been idle for `idleSleepMinutes` (and is not mid-job).
    func isAsleep(specID: String, now: Date) -> Bool {
        _ = turtleSpecs(now: now)
        if let spec = cachedSpecs?.byID[specID] {
            return isAsleep(spec: spec, activity: activity(for: spec, now: now), now: now)
        }
        return false
    }

    func scheduleRefresh() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: TimeInterval(config.refreshIntervalSeconds), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func refreshNow() {
        guard refreshTask == nil else {
            refreshPending = true
            return
        }
        refreshTask = Task { [weak self] in
            await self?.performRefresh()
            self?.refreshTask = nil
            if self?.refreshPending == true {
                self?.refreshPending = false
                self?.refreshNow()
            }
        }
    }
    private var refreshPending = false
    /// Every provider's accounts before Grok Bot de-duplication (Cursor vs manual JSON).
    private var rawAccounts: [AccountQuota] = []

    // MARK: Cursor (Grok Bot) login

    var cursorStatusLine: String {
        guard let session = secrets.cursor else { return "Cursor：未登录" }
        if let acct = rawAccounts.first(where: { $0.source == "cursor" }) {
            if acct.errorMessage == CursorAPI.reloginMessage { return "Cursor：\(CursorAPI.reloginMessage)" }
            if let w = acct.windows.first, let left = w.remainingPercent {
                return "Cursor：\(session.email ?? "已登录") · \(acct.plan ?? "") 剩 \(Int(left.rounded()))%"
            }
        }
        return "Cursor：已登录 \(session.email ?? "")"
    }

    func beginCursorLogin() {
        let controller = CursorLoginController.shared
        controller.onCookie = { [weak self] header in
            await self?.completeCursorLogin(cookieHeader: header)
        }
        controller.show()
        statusMessage = "已打开「登录 Cursor」窗口。请在窗口里登录，登录后会自动关闭。"
    }

    /// Validates a captured session with /api/auth/me; stores it only when cursor.com accepts it.
    func completeCursorLogin(cookieHeader: String) async -> String? {
        var request = HTTPRequest(url: CursorAPI.base.appendingPathComponent("/api/auth/me"), timeout: 15)
        request.headers = ["Accept": "application/json", "Cookie": cookieHeader]
        guard let response = try? await makeTransport().send(request), response.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] else { return nil }
        let email = root["email"] as? String
        secrets.cursor = CursorSession(cookieHeader: cookieHeader, email: email, savedAt: Date())
        saveSecrets()
        await CursorProvider.invalidateCache()
        statusMessage = "已登录 Cursor\(email.map { "：\($0)" } ?? "")。Grok Bot 额度每 5 分钟更新。"
        refreshNow()
        return email ?? ""
    }

    func signOutCursor() {
        secrets.cursor = nil
        saveSecrets()
        Task {
            await CursorProvider.invalidateCache()
            refreshNow()
        }
        statusMessage = "已移除保存的 Cursor 登录。"
    }
    private var manualSignature = ""
    private var grokBotSignature = ""
    private var manualPoll: Timer?

    /// Re-read only the manual JSON folder (no network) and swap those turtles in right away.
    func reloadManualNow() {
        let context = makeContext()
        guard context.config.isProviderEnabled("manual") else { return }
        Task { [weak self] in
            let result = await ManualJSONProvider().fetch(context)
            guard let self else { return }
            self.rawAccounts = self.mergingManual(result.accounts, into: self.rawAccounts)
            self.accounts = GrokBotSources.pick(self.rawAccounts)
            self.writeRefreshLog(self.rawAccounts)
            self.lockScreen.scheduleSync()
            self.onInterfaceChange?()
        }
    }

    func reloadLocalGrokBotNow() {
        guard config.isProviderEnabled("cursor") else { return }
        let now = Date()
        let local = GrokBotLocalCache.read(
            files: files,
            now: now,
            staleAfter: TimeInterval(config.manualStaleAfterSeconds)
        ).filter { !config.disabledAccountIDs.contains($0.id) }
        var out = rawAccounts.filter { $0.source != "grok-bot-app" }
        out.append(contentsOf: local)
        rawAccounts = out
        accounts = GrokBotSources.pick(out)
        writeRefreshLog(out)
        lockScreen.scheduleSync()
        onInterfaceChange?()
    }

    private func mergingManual(_ manual: [AccountQuota], into list: [AccountQuota]) -> [AccountQuota] {
        var out: [AccountQuota] = []
        var inserted = false
        for account in list {
            if account.source == "manual" {
                if !inserted { out.append(contentsOf: manual); inserted = true }
            } else {
                out.append(account)
            }
        }
        if !inserted { out.append(contentsOf: manual) }
        return out
    }

    /// name + mtime + size of every file in the manual folder; catches in-place rewrites
    /// that a directory watcher does not see.
    private func currentManualSignature() -> String {
        let dir = AppPaths.manualDirectory(home: files.homeDirectory())
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().map { name -> String in
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
            return "\(name):\(mtime):\(size)"
        }.joined(separator: "|")
    }

    private func currentGrokBotSignature() -> String {
        let dir = GrokBotLocalCache.persistenceDirectory(home: files.homeDirectory())
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { name in
            guard name.hasSuffix(".blob") else { return false }
            let stem = String(name.dropLast(5))
            return GrokBotLocalCache.decodeBase32(stem)?.hasSuffix(".weekly-usage.cache") == true
        }.sorted().map { name -> String in
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
            return "\(name):\(mtime):\(size)"
        }.joined(separator: "|")
    }

    /// One-click hide / show of every overlay window (turtles, nest, scenery, bubbles). Saved in config.json.
    func toggleHidden() { setHidden(config.showTurtles) }

    func setHidden(_ hidden: Bool) {
        config.showTurtles = !hidden
        persistConfig()
        let line = "\(ISO8601DateFormatter().string(from: Date())) hidden=\(hidden)\n"
        let url = supportURL().appendingPathComponent("activity.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }

    func applyHotKey() {
        let changed = GlobalHotKey.shared.registeredSpec != config.hideHotkey
        let ok = GlobalHotKey.shared.register(config.hideHotkey)
        if changed {
            let line = "\(ISO8601DateFormatter().string(from: Date())) hotkey=\(config.hideHotkey) registered=\(ok)\n"
            let url = supportURL().appendingPathComponent("activity.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            }
        }
        hotKeyProblem = ok ? nil : "快捷键 \(config.hideHotkey) 无法注册（格式不对或被占用）"
    }

    var hotKeyProblem: String?

    /// Debug hook (works while hidden): `echo hide|show|toggle > demo-hide`.
    private func checkHideTrigger() {
        let url = supportURL().appendingPathComponent("demo-hide")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hide": setHidden(true)
        case "show": setHidden(false)
        default: toggleHidden()
        }
    }

    private func checkManualFolder() {
        checkHideTrigger()
        let signature = currentManualSignature()
        if signature != manualSignature {
            manualSignature = signature
            reloadManualNow()
        }
        let gSig = currentGrokBotSignature()
        if gSig != grokBotSignature {
            grokBotSignature = gSig
            reloadLocalGrokBotNow()
        }
    }

    /// Nest popover language switch: applies at once and is saved in config.json.
    func setLanguage(_ language: UILanguage) {
        config.uiLanguage = language.rawValue
        L10n.setting = language
        persistConfig()
        weather.refresh()
        lockScreen.scheduleSync(force: true)
        objectWillChange.send()
        let line = "\(ISO8601DateFormatter().string(from: Date())) uiLanguage=\(language.rawValue) english=\(L10n.isEnglish)\n"
        let url = supportURL().appendingPathComponent("activity.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }

    func persistConfig() {
        var copy = config
        copy.normalize()
        if copy != config {
            config = copy
        }
        try? store.saveConfig(config)
        scheduleRefresh()
        lockScreen.scheduleSync()
        onInterfaceChange?()
    }

    func saveSecrets() {
        try? store.saveSecrets(secrets)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LoginItem.setEnabled(enabled)
            config.launchAtLogin = LoginItem.isEnabled
            statusMessage = config.launchAtLogin ? "已设置登录时启动。" : "已取消登录时启动。"
        } catch {
            config.launchAtLogin = LoginItem.isEnabled
            statusMessage = "无法设置登录时启动。请先用 scripts/build_app.sh --install 把 QuotaTurtles.app 放到「应用程序」。"
        }
        persistConfig()
    }

    func toggleAccount(_ id: String, enabled: Bool) {
        if enabled {
            config.disabledAccountIDs.removeAll { $0 == id }
        } else if !config.disabledAccountIDs.contains(id) {
            config.disabledAccountIDs.append(id)
        }
        persistConfig()
    }

    func addCodexHome(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !config.codexExtraHomes.contains(trimmed) else { return }
        config.codexExtraHomes.append(trimmed)
        persistConfig()
        refreshNow()
    }

    func removeCodexHome(_ path: String) {
        config.codexExtraHomes.removeAll { $0 == path }
        persistConfig()
    }

    func addGeminiHome(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !config.geminiExtraHomes.contains(trimmed) else { return }
        config.geminiExtraHomes.append(trimmed)
        persistConfig()
        refreshNow()
    }

    func addGrokHome(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !config.grokExtraHomes.contains(trimmed) else { return }
        config.grokExtraHomes.append(trimmed)
        persistConfig()
        refreshNow()
    }

    func addGrokBearer(label: String, token: String, email: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        secrets.grokBearers.append(GrokBearer(label: label.isEmpty ? "Grok" : label, token: trimmed, email: email.isEmpty ? nil : email))
        saveSecrets()
        refreshNow()
    }

    func removeGrokBearer(at index: Int) {
        guard secrets.grokBearers.indices.contains(index) else { return }
        secrets.grokBearers.remove(at: index)
        saveSecrets()
        refreshNow()
    }

    func addXAI(label: String, teamID: String, apiKey: String) {
        let team = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !team.isEmpty, !key.isEmpty else {
            statusMessage = "请同时填写 Team ID 和 Management API key。"
            return
        }
        secrets.xai.removeAll { $0.teamID == team }
        secrets.xai.append(XAIAccount(label: label.isEmpty ? team : label, teamID: team, apiKey: key))
        if config.enabledProviders["xai"] == false {
            config.enabledProviders["xai"] = true
            persistConfig()
        }
        saveSecrets()
        statusMessage = "已保存 xAI 账号。密钥只写在本机 secrets.json。"
        refreshNow()
    }

    func removeXAI(teamID: String) {
        secrets.xai.removeAll { $0.teamID == teamID }
        saveSecrets()
        refreshNow()
    }

    func removeAntigravity(email: String) {
        secrets.antigravity.removeAll { $0.email.lowercased() == email.lowercased() }
        saveSecrets()
        refreshNow()
    }

    func saveOAuthClient(id: String, secret: String) {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty { secrets.antigravityClientID = trimmedID }
        if !trimmedSecret.isEmpty { secrets.antigravityClientSecret = trimmedSecret }
        saveSecrets()
        statusMessage = "已保存 Antigravity OAuth 客户端。密钥不会显示出来。"
    }

    func scanOAuthClient() {
        statusMessage = "正在从本机 Antigravity 查找 OAuth 客户端…"
        Task.detached { [weak self] in
            let found = OAuthClientFinder.scanDefaultLocations()
            await self?.applyScannedClient(found)
        }
    }

    private func applyScannedClient(_ found: OAuthClient?) {
        guard let found else {
            statusMessage = "没有找到客户端。请安装 Antigravity，或填写客户端 ID / 密钥，也可以设置 ANTIGRAVITY_OAUTH_CLIENT_ID 和 ANTIGRAVITY_OAUTH_CLIENT_SECRET。"
            return
        }
        secrets.antigravityClientID = found.clientID
        secrets.antigravityClientSecret = found.clientSecret
        saveSecrets()
        statusMessage = "已从本机读到 OAuth 客户端，密钥已保存。"
    }

    func beginAntigravityLogin() {
        let client = resolvedOAuthClient()
        guard let client else {
            statusMessage = "添加账号前需要 OAuth 客户端。请先点「从本机读取」，或填写 ID 和密钥。"
            return
        }
        statusMessage = "正在打开浏览器。请选择要加入的 Google 账号。"
        let transport = makeTransport()
        Task {
            do {
                let credential = try await AntigravityLogin.signIn(client: client, transport: transport, now: Date())
                secrets.antigravity.removeAll { $0.email.lowercased() == credential.email.lowercased() }
                secrets.antigravity.append(credential)
                saveSecrets()
                statusMessage = "已添加 \(credential.email)。"
                refreshNow()
            } catch {
                statusMessage = Redaction.scrub(error.localizedDescription)
            }
        }
    }

    func revealManualFolder() {
        let url = AppPaths.manualDirectory(home: files.homeDirectory())
        try? files.createDirectory(url)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealSupportFolder() {
        let url = AppPaths.supportDirectory(home: files.homeDirectory())
        try? files.createDirectory(url)
        NSWorkspace.shared.open(url)
    }

    func chooseDirectory() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    private func performRefresh() async {
        refreshing = true
        localAntigravityEmail = AntigravityLocalAccount.email(files: files)
        let report = await service.refresh(makeContext())
        if !report.refreshedAntigravity.isEmpty {
            for updated in report.refreshedAntigravity {
                if let index = secrets.antigravity.firstIndex(where: { $0.email.lowercased() == updated.email.lowercased() }) {
                    secrets.antigravity[index] = updated
                }
            }
            saveSecrets()
        }
        // The network refresh may have read the manual folder long ago; take the current files.
        var merged = report.accounts
        if config.isProviderEnabled("manual") {
            let manual = await ManualJSONProvider().fetch(makeContext()).accounts
            merged = mergingManual(manual, into: merged)
        }
        merged = mergingGeminiApp(into: merged, now: Date())
        rawAccounts = merged
        accounts = GrokBotSources.pick(merged)
        writeRefreshLog(merged)
        refreshing = false
        lockScreen.scheduleSync(force: true)
        onInterfaceChange?()
    }

    func updateGeminiAppSnapshot(_ snapshot: GeminiAppSnapshot?) {
        let now = Date()
        let merged = mergingGeminiApp(into: rawAccounts, overrideSnapshot: snapshot, now: now)
        rawAccounts = merged
        accounts = GrokBotSources.pick(merged)
        writeRefreshLog(merged)
        lockScreen.scheduleSync()
        onInterfaceChange?()
    }

    func setGeminiAppAccessibilityEnabled(_ enabled: Bool) {
        config.geminiAppAccessibilityEnabled = enabled
        if !enabled {
            rawAccounts.removeAll { $0.id == "gemini:app" }
            accounts = GrokBotSources.pick(rawAccounts)
        }
        persistConfig()
    }

    private func mergingGeminiApp(into list: [AccountQuota], overrideSnapshot: GeminiAppSnapshot? = nil, now: Date) -> [AccountQuota] {
        var out = list.filter { $0.id != "gemini:app" }
        guard config.isProviderEnabled("gemini"),
              config.geminiAppAccessibilityEnabled,
              !config.disabledAccountIDs.contains("gemini:app"),
              let snap = overrideSnapshot ?? geminiAppReader.lastSnapshot else {
            return out
        }
        let account = snap.toAccountQuota(now: now, staleAfter: TimeInterval(config.manualStaleAfterSeconds))
        if let hintIndex = out.firstIndex(where: { $0.id == "gemini:hint" }) {
            out[hintIndex] = account
        } else {
            out.append(account)
        }
        return out
    }

    /// Token-free summary of the last refresh, for diagnosing "?" turtles:
    /// ~/Library/Application Support/QuotaTurtles/last-refresh.log
    private func writeRefreshLog(_ accounts: [AccountQuota]) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = ["refreshed \(stamp) proxy=\(config.proxyURL.isEmpty ? "(none)" : "(configured)")"]
        for account in accounts {
            let windows = account.windows.map { w in
                "\(w.name)=\(w.remainingPercent.map { String(format: "%.0f%%", $0) } ?? "?") reset=\(w.resetsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-")"
            }.joined(separator: "; ")
            lines.append("\(account.id) stale=\(account.stale) err=\(Redaction.scrub(account.errorMessage ?? "-")) | \(windows)")
        }
        let url = AppPaths.eventsDirectory(home: files.homeDirectory())
            .deletingLastPathComponent()
            .appendingPathComponent("last-refresh.log")
        try? files.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: url)
    }

    private func makeContext() -> ProviderContext {
        ProviderContext(
            config: config,
            secrets: secrets,
            transport: makeTransport(),
            files: files,
            commands: ProcessCommandRunner(),
            now: Date(),
            environment: ProcessInfo.processInfo.environment,
            sleeper: TaskSleeper()
        )
    }

    private func makeTransport() -> URLSessionHTTPTransport {
        URLSessionHTTPTransport(proxy: ProxyConfig.parse(config.proxyURL))
    }

    private func resolvedOAuthClient() -> OAuthClient? {
        if !secrets.antigravityClientID.isEmpty, !secrets.antigravityClientSecret.isEmpty {
            return OAuthClient(clientID: secrets.antigravityClientID, clientSecret: secrets.antigravityClientSecret)
        }
        return OAuthClientScanner.fromEnvironment(ProcessInfo.processInfo.environment)
    }

    func turtleSpecs(now: Date) -> [TurtleSpec] {
        if let cached = cachedSpecs, now.timeIntervalSince(cached.builtAt) < 15 {
            return cached.specs
        }
        var base = TurtlePlanner.specs(
            accounts: visibleAccounts(),
            showAllWindows: config.showAllWindows,
            now: now,
            staleAfter: config.staleAfter,
            antigravityActiveModel: antigravityActiveModel,
            localAntigravityEmail: localAntigravityEmail
        )
        if config.isProviderEnabled("gemini"),
           config.geminiAppAccessibilityEnabled,
           !config.disabledAccountIDs.contains("gemini:app"),
           !base.contains(where: { ProviderID.normalize($0.providerID) == "gemini" }) {
            var pending = TurtleSpec(
                id: "gemini:app:pending",
                accountID: "gemini:app",
                providerID: "gemini",
                title: "Gemini · Gemini App",
                windowName: "用量限额",
                remainingPercent: nil,
                resetsAt: nil,
                stale: false,
                tucked: false,
                shell: ShellPalette.gemini,
                meter: .percent,
                credits: nil,
                accountLabel: "Gemini App"
            )
            pending.statusNote = AXIsProcessTrusted() ? "打开 Gemini 用量页同步" : "点此授权读取余量"
            base.append(pending)
        }
        let specs = TurtleRoster.including(actors: guestActors, base: base)
        let byID = Dictionary(specs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cachedSpecs = (specs, byID, now)
        return specs
    }

    private func windowSpecs(now: Date) -> [TurtleSpec] {
        TurtlePlanner.specs(
            accounts: visibleAccounts(),
            showAllWindows: true,
            now: now,
            staleAfter: config.staleAfter
        )
    }

    private func visibleAccounts() -> [AccountQuota] {
        accounts.filter { account in
            let gate = builtInProviders.contains(where: { $0.id == account.providerID }) ? account.providerID : "manual"
            return config.isProviderEnabled(gate)
        }
    }

    func receive(_ event: TurtleEvent) {
        if let from = event.from { remember(from) }
        if let to = event.to { remember(to) }
        let now = event.timestamp
        let specs = turtleSpecs(now: now)
        board.receive(event, specs: specs, now: now)
        if let from = event.from { markActive(from, specs: specs, now: now) }
        if let to = event.to { markActive(to, specs: specs, now: now) }

        switch event.type {
        case .delegate:
            if let from = event.from.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               let to = event.to.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               from != to {
                onInteraction?(InteractionCue(
                    kind: .handoff,
                    fromID: from,
                    toID: to,
                    text: event.text.isEmpty ? "交给你了！" : event.text,
                    reply: event.reply ?? "收到，马上干！"
                ))
            }
        case .chat:
            if let from = event.from.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               let to = event.to.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               from != to {
                onInteraction?(InteractionCue(
                    kind: .chat,
                    fromID: from,
                    toID: to,
                    text: event.text.isEmpty ? "你好呀" : event.text,
                    reply: event.reply ?? "嗯嗯，好的"
                ))
            }
        case .celebrate:
            if let from = event.from.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               let to = event.to.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               from != to {
                onInteraction?(InteractionCue(
                    kind: .celebrate,
                    fromID: from,
                    toID: to,
                    text: event.text.isEmpty ? "干得漂亮！" : event.text,
                    reply: event.reply ?? "合作愉快！🙌"
                ))
            }
        case .peek:
            if let from = event.from.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               let to = event.to.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               from != to {
                onInteraction?(InteractionCue(
                    kind: .peek,
                    fromID: from,
                    toID: to,
                    text: event.text.isEmpty ? "👀 进展如何？" : event.text,
                    reply: event.reply ?? "正在猛猛干！"
                ))
            }
        case .report:
            if let from = event.from.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               let to = event.to.flatMap({ TurtleMatch.first(specs, actor: $0) }),
               from != to {
                onInteraction?(InteractionCue(
                    kind: .reportSuccess,
                    fromID: from,
                    toID: to,
                    text: event.text.isEmpty ? "搞定啦！" : event.text,
                    reply: event.reply ?? "太棒了！击掌🙌"
                ))
            }
        case .done, .failed:
            if let workerActor = event.to ?? event.from,
               let worker = TurtleMatch.first(specs, actor: workerActor) {
                explicitIntensityHints.removeValue(forKey: worker)
                if let boss = board.lastCompleted[worker]?.bossSpecID, boss != worker {
                    let kind: InteractionKind = event.type == .failed ? .reportFailure : .reportSuccess
                    let text = event.text.isEmpty ? (event.type == .failed ? "遇到点问题…" : "搞定啦！") : event.text
                    let reply = event.reply ?? (event.type == .failed ? "没关系，再试试～" : "太棒了！击掌🙌")
                    onInteraction?(InteractionCue(kind: kind, fromID: worker, toID: boss, text: text, reply: reply))
                }
            }
        case .working:
            if let workerActor = event.to ?? event.from,
               let worker = TurtleMatch.first(specs, actor: workerActor) {
                let intensity = event.intensity ?? 0.62
                explicitIntensityHints[worker] = (min(1, max(0.2, intensity)), now.addingTimeInterval(60))
            }
        }
        if event.type == .delegate,
           let workerActor = event.to,
           let worker = TurtleMatch.first(specs, actor: workerActor),
           let intensity = event.intensity {
            explicitIntensityHints[worker] = (min(1, max(0.2, intensity)), now.addingTimeInterval(60))
        }
        onInterfaceChange?()
    }

    func advanceBoard(to now: Date) {
        board.advance(to: now)
    }

    func currentReminders(now: Date) -> [UseItReminder] {
        windowSpecs(now: now).compactMap { spec in
            ReminderEngine.consider(spec: spec, now: now, policy: config.reminderPolicy, log: reminderLog, notify: false)
        }
    }

    func deliverReminders(now: Date) {
        guard config.remindersEnabled else { return }
        var changed = false
        for spec in windowSpecs(now: now) {
            guard let reminder = ReminderEngine.consider(spec: spec, now: now, policy: config.reminderPolicy, log: reminderLog, notify: true) else {
                continue
            }
            reminderLog.markFired(reminder.cycleKey)
            Notifier.send(title: spec.title, body: reminder.message, identifier: reminder.cycleKey)
            changed = true
        }
        if changed { saveReminderLog() }
    }

    func snoozeReminder(specID: String, until: Date) {
        reminderLog.snooze(specID: specID, until: until)
        saveReminderLog()
        statusMessage = "这只海龟的用掉提醒已暂停。"
        onInterfaceChange?()
    }

    func homeURL() -> URL { files.homeDirectory() }

    private func remember(_ actor: TurtleActor) {
        guestActors.removeAll { $0.provider == actor.provider && $0.account.caseInsensitiveCompare(actor.account) == .orderedSame }
        guestActors.append(actor)
        if guestActors.count > 40 {
            guestActors.removeFirst(guestActors.count - 40)
        }
    }

    private func loadReminderLog() {
        let url = AppPaths.reminderLogFile(home: files.homeDirectory())
        guard let data = try? files.read(url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let log = try? decoder.decode(ReminderLog.self, from: data) {
            reminderLog = log
        }
    }

    private func saveReminderLog() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(reminderLog) else { return }
        let url = AppPaths.reminderLogFile(home: files.homeDirectory())
        try? files.write(data, to: url)
    }

    private func watchManualFolder() {
        let url = AppPaths.manualDirectory(home: files.homeDirectory())
        try? files.createDirectory(url)
        manualSignature = currentManualSignature()
        grokBotSignature = currentGrokBotSignature()
        watcher = DirectoryWatcher(url: url) { [weak self] in
            Task { @MainActor in
                self?.checkManualFolder()
                self?.reloadManualNow()
            }
        }
        let grokDir = GrokBotLocalCache.persistenceDirectory(home: files.homeDirectory())
        if files.exists(grokDir), files.isDirectory(grokDir) {
            grokBotWatcher = DirectoryWatcher(url: grokDir) { [weak self] in
                Task { @MainActor in
                    self?.checkManualFolder()
                }
            }
        }
        // Files rewritten in place do not always fire the directory watcher: poll every 2 s.
        manualPoll?.invalidate()
        let poll = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkManualFolder() }
        }
        RunLoop.main.add(poll, forMode: .common)
        manualPoll = poll
    }
}

enum LoginItem {
    static var isEnabled: Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard #available(macOS 13.0, *) else { return }
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else if SMAppService.mainApp.status == .enabled {
            try SMAppService.mainApp.unregister()
        }
    }
}

final class DirectoryWatcher: @unchecked Sendable {
    private var source: DispatchSourceFileSystemObject?
    private var debounce: Timer?
    private let handler: @Sendable () -> Void

    init(url: URL, handler: @escaping @Sendable () -> Void) {
        self.handler = handler
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.debounce?.invalidate()
            self?.debounce = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { _ in
                handler()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        self.source = source
    }

    deinit {
        source?.cancel()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    var menu: MenuBarController?
    var overlay: OverlayController?
    var settings: SettingsController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu = MenuBarController(model: model)
        overlay = OverlayController(model: model)
        settings = SettingsController(model: model)
        model.onInterfaceChange = { [weak self] in
            self?.overlay?.sync()
            self?.model.applyHotKey()
        }
        GlobalHotKey.shared.action = { [weak self] in self?.model.toggleHidden() }
        model.openSettings = { [weak self] in
            self?.settings?.show()
        }
        model.start()
        events = EventCenter(model: model)
        events?.start()
        model.onDemoBusy = { [weak self] in
            self?.events?.setDemoBusy(provider: "all", intensity: 0.94, duration: 16, task: "猛猛干活演示")
        }
    }

    var events: EventCenter?

    /// Fallback when the menu bar icon is hidden (notch / System Settings): opening the app again
    /// (`open /Applications/QuotaTurtles.app`, Launchpad, Finder, Spotlight) shows hidden turtles;
    /// if they are already shown it opens Settings instead.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !model.config.showTurtles {
            model.setHidden(false)
        } else {
            settings?.show()
        }
        menu?.logPlacement()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.lockScreen.restoreWallpapersIfNeeded()
    }
}
#endif
