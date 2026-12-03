#if canImport(AppKit)
import AppKit
import SwiftUI
import QuotaTurtlesCore

@MainActor
final class SettingsController {
    let window: NSWindow
    init(model: AppModel) {
        let host = NSHostingController(rootView: SettingsRoot(model: model))
        window = NSWindow(contentViewController: host)
        window.title = L10n.render("QuotaTurtles 设置")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 760, height: 680))
        window.minSize = NSSize(width: 640, height: 480)
        window.isReleasedWhenClosed = false
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

struct SettingsRoot: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !model.statusMessage.isEmpty {
                    Text(verbatim: L10n.render(model.statusMessage))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                general
                sleepAndWeather
                lockScreen
                network
                providers
                codex
                antigravity
                gemini
                grok
                xai
                manual
                codexbar
                reminders
                Text(verbatim: L10n.render("令牌只保存在本机的 secrets.json，界面和日志都不会打出完整令牌。Codex、Gemini、Grok 的登录文件只读，不会刷新，避免把官方 CLI 登出。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 680, minHeight: 560)
        .onChange(of: model.config) { _, _ in
            model.persistConfig()
        }
    }

    private var general: some View {
        GroupBox(label: Text(verbatim: L10n.render("常规"))) {
            VStack(alignment: .leading, spacing: 10) {
                Stepper(value: $model.config.refreshIntervalSeconds, in: 15...3600, step: 15) {
                    Text(verbatim: L10n.render("刷新间隔：\(model.config.refreshIntervalSeconds) 秒"))
                }
                HStack {
                    Text(verbatim: L10n.render("海龟大小"))
                    Slider(value: $model.config.turtleScale, in: 0.7...1.8)
                    Text("\(Int((model.config.turtleScale * 100).rounded()))%")
                        .frame(width: 48, alignment: .trailing)
                }
                Toggle(L10n.render("在桌面上显示海龟"), isOn: $model.config.showTurtles)
                Toggle(L10n.render("共享屏幕时不显示（新版 macOS 的整屏共享可能不遵守）"), isOn: $model.config.hideFromScreenSharing)
                HStack {
                    Text(verbatim: L10n.render("一键隐藏快捷键"))
                    TextField("ctrl+opt+cmd+t", text: $model.config.hideHotkey)
                        .frame(width: 160)
                    Text(verbatim: GlobalHotKey.display(model.config.hideHotkey))
                        .foregroundStyle(.secondary)
                }
                if let problem = model.hotKeyProblem {
                    Text(verbatim: L10n.render(problem)).font(.caption).foregroundStyle(.red)
                }
                Picker(L10n.render("语言"), selection: Binding(
                    get: { UILanguage(rawValue: model.config.uiLanguage) ?? .system },
                    set: { model.setLanguage($0) }
                )) {
                    Text(verbatim: L10n.render("跟随系统")).tag(UILanguage.system)
                    Text(verbatim: "中文").tag(UILanguage.zh)
                    Text(verbatim: "English").tag(UILanguage.en)
                }
                .frame(width: 260)
                Toggle(L10n.render("每个额度窗口一只海龟（关闭时每只账号只显示最紧的窗口）"), isOn: $model.config.showAllWindows)
                Toggle(L10n.render("在血条下显示重生倒计时"), isOn: $model.config.showResetCountdown)
                Toggle(L10n.render("登录时启动"), isOn: Binding(
                    get: { model.config.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                HStack {
                    Button(L10n.render("立即刷新")) { model.refreshNow() }
                    Button(L10n.render("打开配置目录")) { model.revealSupportFolder() }
                }
            }
            .padding(8)
        }
    }

    private var network: some View {
        GroupBox(label: Text(verbatim: L10n.render("网络"))) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("HTTP 代理。留空表示直连。Clash 一般是 http://127.0.0.1:7897。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:7897", text: $model.config.proxyURL)
                    .textFieldStyle(.roundedBorder)
                if !model.config.proxyURL.isEmpty && ProxyConfig.parse(model.config.proxyURL) == nil {
                    Text(verbatim: L10n.render("这个地址无法识别。"))
                        .foregroundStyle(.red)
                }
                Button(L10n.render("使用 Clash 预设")) {
                    model.config.proxyURL = "http://127.0.0.1:7897"
                }
            }
            .padding(8)
        }
    }

    private var providers: some View {
        GroupBox(label: Text(verbatim: L10n.render("提供方"))) {
            VStack(alignment: .leading, spacing: 6) {
                providerToggle("codex", "Codex")
                providerToggle("antigravity", "Antigravity")
                providerToggle("gemini", "Gemini")
                providerToggle("grok", "Grok")
                providerToggle("xai", "xAI")
                providerToggle("manual", "自定义 JSON / Grok Bot")
            }
            .padding(8)
        }
    }

    private var codex: some View {
        GroupBox(label: Text("Codex")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("自动读取 ~/.codex* 里的 auth.json，包括你另外添加的 ~/.codex_alt。令牌过期时请在对应目录运行一次 codex，本应用不会刷新它。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.config.codexExtraHomes, id: \.self) { path in
                    HStack {
                        Text(path).lineLimit(1)
                        Spacer()
                        Button(L10n.render("移除")) { model.removeCodexHome(path) }
                    }
                }
                Button(L10n.render("添加 CODEX_HOME…")) {
                    if let path = model.chooseDirectory() {
                        model.addCodexHome(path)
                    }
                }
                accountToggles(providerID: "codex")
            }
            .padding(8)
        }
    }

    private var antigravity: some View {
        GroupBox(label: Text("Antigravity")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("会先探测本机已登录的 Antigravity / agy。第二个 Google 账号点「添加账号」，在浏览器里选那个账号即可。我们只保存自己申请到的令牌，不会改 Antigravity 的钥匙串。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(model.secrets.antigravity, id: \.email) { cred in
                    HStack {
                        Text(cred.email)
                        Spacer()
                        Button(L10n.render("移除")) { model.removeAntigravity(email: cred.email) }
                    }
                }
                Button(L10n.render("添加账号")) { model.beginAntigravityLogin() }
                Button(L10n.render("从本机 Antigravity 读取 OAuth 客户端")) { model.scanOAuthClient() }
                OAuthClientFields(model: model)
                accountToggles(providerID: "antigravity")
            }
            .padding(8)
        }
    }

    private var gemini: some View {
        GroupBox(label: Text("Gemini")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("读取 ~/.gemini/oauth_creds.json。2026 年 6 月起，个人版 Gemini CLI 额度已迁到 Antigravity；Workspace 和 Code Assist Standard 仍走这里。过期凭证不会在这里刷新。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(L10n.render("用辅助功能读取 Gemini App「用量限额」页面（仅在打开该页面时同步）"), isOn: $model.config.geminiAppAccessibilityEnabled)
                Text(verbatim: L10n.render(model.geminiAppReader.statusLine))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if !AXIsProcessTrusted() {
                        Button(L10n.render("授权辅助功能…")) { model.focusGuard.requestPermission() }
                        Button(L10n.render("定位应用")) { model.focusGuard.revealAppInFinder() }
                    } else {
                        Button(L10n.render("立即读取")) { model.geminiAppReader.scanNow() }
                    }
                    Button(L10n.render("打开 Gemini App")) { model.geminiAppReader.openGeminiApp() }
                }
                if !AXIsProcessTrusted() {
                    Text(verbatim: L10n.render("如果「辅助功能」里已经有旧的 QuotaTurtles 开关却仍未生效，请先点「-」移除旧条目，再点「+」把 QuotaTurtles.app 重新加进去。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(L10n.render("添加其他 GEMINI_CLI_HOME…")) {
                    if let path = model.chooseDirectory() { model.addGeminiHome(path) }
                }
                accountToggles(providerID: "gemini")
            }
            .padding(8)
        }
    }

    private var grok: some View {
        GroupBox(label: Text("Grok")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("读取 ~/.grok/auth.json，向 cli-chat-proxy.grok.com 查询订阅额度。也可以粘贴额外的 SuperGrok 令牌。过期后请运行 grok login。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(model.secrets.grokBearers.enumerated()), id: \.offset) { index, bearer in
                    HStack {
                        Text(bearer.email ?? bearer.label)
                        Spacer()
                        Text(verbatim: L10n.render("已保存"))
                            .foregroundStyle(.secondary)
                        Button(L10n.render("移除")) { model.removeGrokBearer(at: index) }
                    }
                }
                GrokBearerForm(model: model)
                Button(L10n.render("添加其他 GROK_HOME…")) {
                    if let path = model.chooseDirectory() { model.addGrokHome(path) }
                }
                accountToggles(providerID: "grok")
            }
            .padding(8)
        }
    }

    private var xai: some View {
        GroupBox(label: Text("xAI")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("使用 xAI 控制台的 Management API key 和 Team ID，不是推理用的 API key。预付余额是反向记账的美分。血条满格默认按 $\(Int(model.config.xaiFullScaleUSD))，这不是账单上限。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(verbatim: L10n.render("满格参考（美元）"))
                    Slider(value: $model.config.xaiFullScaleUSD, in: 5...200)
                    Text("\(Int(model.config.xaiFullScaleUSD))")
                }
                ForEach(model.secrets.xai, id: \.teamID) { account in
                    HStack {
                        Text("\(account.label) · \(account.teamID)")
                        Spacer()
                        Text(verbatim: L10n.render("已保存"))
                            .foregroundStyle(.secondary)
                        Button(L10n.render("移除")) { model.removeXAI(teamID: account.teamID) }
                    }
                }
                XAIAddForm(model: model)
            }
            .padding(8)
        }
    }

    private var manual: some View {
        GroupBox(label: Text(verbatim: L10n.render("Grok Bot / 自定义 JSON"))) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("推荐：登录 Cursor。Grok Bot 按 Cursor 套餐计费，每周额度和 Cursor 共用；登录后每 5 分钟从 cursor.com 读取剩余百分比和重生时间。登录信息只存在本机 secrets.json（仅自己可读）。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L10n.render(model.secrets.cursor == nil ? "登录 Cursor…" : "重新登录 Cursor…")) { model.beginCursorLogin() }
                    if model.secrets.cursor != nil {
                        Button(L10n.render("退出 Cursor 登录")) { model.signOutCursor() }
                    }
                    Text(verbatim: L10n.render(model.cursorStatusLine)).font(.callout).foregroundStyle(.secondary)
                }
                Text(verbatim: L10n.render("备用：外部工具也可以把 JSON 写到 manual 目录。两个都有时，用更新的那个。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.render("打开 manual 目录")) { model.revealManualFolder() }
                accountToggles(providerID: "grok-bot")
            }
            .padding(8)
        }
    }

    private var reminders: some View {
        GroupBox(label: Text(verbatim: L10n.render("用掉提醒和协作"))) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L10n.render("每周 / 每月额度快重生时提醒我用掉"), isOn: $model.config.remindersEnabled)
                Text(verbatim: L10n.render("第一档默认是重生前 24 小时、还剩至少 40%。第二档更急，默认 6 小时、还剩至少 25%。海龟会喊出来，macOS 通知每个窗口每一档每一轮只响一次。菜单里可以暂停到这次重生。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Stepper(value: $model.config.remindSoonHours, in: 1...168, step: 1) {
                    Text(verbatim: L10n.render("第一档：重生前 \(Int(model.config.remindSoonHours)) 小时"))
                }
                Stepper(value: $model.config.remindSoonRemaining, in: 0...100, step: 5) {
                    Text(verbatim: L10n.render("第一档：剩余至少 \(Int(model.config.remindSoonRemaining))%"))
                }
                Stepper(value: $model.config.remindUrgentHours, in: 1...48, step: 1) {
                    Text(verbatim: L10n.render("加急档：重生前 \(Int(model.config.remindUrgentHours)) 小时"))
                }
                Stepper(value: $model.config.remindUrgentRemaining, in: 0...100, step: 5) {
                    Text(verbatim: L10n.render("加急档：剩余至少 \(Int(model.config.remindUrgentRemaining))%"))
                }
                Toggle(L10n.render("海龟碰面时打招呼，额度用尽的会被安慰"), isOn: $model.config.idleInteractions)
                Toggle(L10n.render("接收协作事件（文件夹和 127.0.0.1:47823）"), isOn: $model.config.eventAPIEnabled)
                Toggle(L10n.render("多只一起干活时排成小队前进"), isOn: $model.config.squadModeEnabled)
                HStack {
                    Button(L10n.render("演示互动协作")) { model.onDemoCollab?() }
                    Button(L10n.render("演示猛猛干活")) { model.onDemoBusy?() }
                }
                Text(verbatim: L10n.render("任何工具都能让海龟互动：Antigravity 叫 Codex、Codex 叫 Gemini、Grok Bot 叫别人，或是你自己的脚本。不认识的提供方会临时长出一只海龟。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private var sleepAndWeather: some View {
        GroupBox(label: Text(verbatim: L10n.render("睡觉和天气"))) {
            VStack(alignment: .leading, spacing: 8) {
                Stepper(value: $model.config.idleSleepMinutes, in: 1...120, step: 1) {
                    Text(verbatim: L10n.render("Agent 空闲 \(Int(model.config.idleSleepMinutes)) 分钟后，海龟回窝睡觉（💤）"))
                }
                Text(verbatim: L10n.render("没有进程、会话日志和协作事件就算空闲。重新开始干活时会醒来，排队出窝。额度用完的还是变成蛋。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(L10n.render("乌龟窝上方显示太阳 / 月亮和实时天气（Open-Meteo，每 30 分钟）"), isOn: $model.config.weatherEnabled)
                HStack {
                    Text(verbatim: L10n.render("城市"))
                    TextField(L10n.render("留空自动；或填 上海、Hangzhou、Berlin…"), text: $model.config.weatherCity)
                        .onSubmit { model.weather.refresh() }
                }
                HStack {
                    Text(verbatim: L10n.render("或经纬度"))
                    TextField(L10n.render("纬度"), value: $model.config.weatherLatitude, format: .number)
                        .frame(width: 90)
                    TextField(L10n.render("经度"), value: $model.config.weatherLongitude, format: .number)
                        .frame(width: 90)
                    Button(L10n.render("更新天气")) { model.weather.refresh() }
                    Button(L10n.render("使用 macOS 定位")) { model.weather.useSystemLocation() }
                }
                Text(verbatim: L10n.render("留空即自动：先用 macOS 定位（需要允许），否则参考 IP 定位（只在它的时区和本机一致时采用，避免代理/VPN 出口），再否则按本机时区估计城市。填了城市或经纬度就以设置为准。太阳和月亮按本机时间和时区走。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: L10n.render(model.weather.statusLine))
                    .font(.callout)
            }
            .padding(8)
        }
    }

    private var lockScreen: some View {
        GroupBox(label: Text(verbatim: L10n.render("锁屏显示"))) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L10n.render("macOS 出于系统安全隔离，不允许普通应用窗口、WidgetKit 小组件或实时活动直接画在锁屏密码界面上。QuotaTurtles 提供官方兼容的三重锁屏方案："))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: L10n.render(model.lockScreen.isScreenSaverInstalled ? "屏保状态：已安装到「屏幕保护程序」（在系统设置 → 墙纸 → 屏幕保护程序 → 自定义中选择 QuotaTurtles）" : "屏保状态：尚未安装到用户屏保目录"))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L10n.render("安装并打开屏保设置…")) {
                        _ = model.lockScreen.installScreenSaver(openSettings: true)
                    }
                    Button(L10n.render("预览屏保")) {
                        model.lockScreen.previewScreenSaver()
                    }
                }
                Toggle(L10n.render("锁屏时显示额度通知摘要（解锁后自动清除）"), isOn: Binding(
                    get: { model.config.lockScreenNotificationEnabled },
                    set: {
                        model.config.lockScreenNotificationEnabled = $0
                        model.lockScreen.handleNotificationToggleChanged()
                    }
                ))
                Toggle(L10n.render("锁屏时在壁纸上叠加额度卡片（解锁或关闭后自动还原原壁纸）"), isOn: Binding(
                    get: { model.config.lockScreenWallpaperEnabled },
                    set: {
                        model.config.lockScreenWallpaperEnabled = $0
                        model.lockScreen.handleWallpaperToggleChanged()
                    }
                ))
            }
            .padding(8)
        }
    }

    private var codexbar: some View {
        GroupBox(label: Text(verbatim: L10n.render("CodexBar 兜底"))) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L10n.render("某个提供方自己的接口失败时，运行 codexbar usage --json"), isOn: $model.config.useCodexBarFallback)
                Text(verbatim: L10n.render("默认关闭。需要本机有 /opt/homebrew/bin/codexbar 或 PATH 里的 codexbar。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
        }
    }

    private func providerToggle(_ id: String, _ title: String) -> some View {
        Toggle(L10n.render(title), isOn: Binding(
            get: { model.config.isProviderEnabled(id) },
            set: { model.config.enabledProviders[id] = $0 }
        ))
    }

    @ViewBuilder
    private func accountToggles(providerID: String) -> some View {
        let rows = model.accounts.filter { $0.providerID == providerID && !$0.id.hasSuffix(":hint") }
        if !rows.isEmpty {
            ForEach(rows, id: \.id) { account in
                Toggle(isOn: Binding(
                    get: { !model.config.disabledAccountIDs.contains(account.id) },
                    set: { model.toggleAccount(account.id, enabled: $0) }
                )) {
                    Text("\(account.providerName) · \(account.accountLabel)")
                }
            }
        }
    }
}

private struct OAuthClientFields: View {
    @ObservedObject var model: AppModel
    @State private var clientID = ""
    @State private var clientSecret = ""

    var body: some View {
        TextField(L10n.render("OAuth 客户端 ID"), text: $clientID)
            .textFieldStyle(.roundedBorder)
        SecureField(L10n.render(model.secrets.antigravityClientSecret.isEmpty ? "OAuth 客户端密钥" : "客户端密钥（已保存，留空则不改）"), text: $clientSecret)
            .textFieldStyle(.roundedBorder)
        Button(L10n.render("保存客户端")) {
            model.saveOAuthClient(id: clientID.isEmpty ? model.secrets.antigravityClientID : clientID, secret: clientSecret)
            clientSecret = ""
        }
        .onAppear { clientID = model.secrets.antigravityClientID }
    }
}

private struct GrokBearerForm: View {
    @ObservedObject var model: AppModel
    @State private var label = ""
    @State private var email = ""
    @State private var token = ""

    var body: some View {
        TextField(L10n.render("备注"), text: $label).textFieldStyle(.roundedBorder)
        TextField(L10n.render("邮箱（可选）"), text: $email).textFieldStyle(.roundedBorder)
        SecureField(L10n.render("SuperGrok 令牌"), text: $token).textFieldStyle(.roundedBorder)
        Button(L10n.render("添加令牌")) {
            model.addGrokBearer(label: label, token: token, email: email)
            token = ""
        }
    }
}

private struct XAIAddForm: View {
    @ObservedObject var model: AppModel
    @State private var label = ""
    @State private var team = ""
    @State private var key = ""

    var body: some View {
        TextField(L10n.render("备注"), text: $label).textFieldStyle(.roundedBorder)
        TextField("Team ID", text: $team).textFieldStyle(.roundedBorder)
        SecureField("Management API key", text: $key).textFieldStyle(.roundedBorder)
        Button(L10n.render("添加 xAI 账号")) {
            model.addXAI(label: label, teamID: team, apiKey: key)
            key = ""
        }
    }
}
#endif
