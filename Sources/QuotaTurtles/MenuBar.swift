#if canImport(AppKit)
import AppKit
import QuotaTurtlesCore

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let model: AppModel
    private let actions = NSMenu()

    init(model: AppModel) {
        self.model = model
        // First launch only: start near the clock instead of the far left, where a crowded notch
        // menu bar hides new items. A later ⌘-drag by the user overwrites this and is respected.
        let positionKey = "NSStatusItem Preferred Position QuotaTurtles.status"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(300.0, forKey: positionKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.autosaveName = "QuotaTurtles.status"
        statusItem.isVisible = true   // undo an earlier ⌘-drag removal
        // 「大金龟」: full-colour (not template) golden turtle, readable on light and dark menu bars.
        statusItem.button?.image = GoldTurtleIcon.make(height: 19)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.toolTip = "QuotaTurtles"
        actions.delegate = self
        statusItem.menu = actions
        // Diagnostics: is the item actually on screen (not behind the notch / blocked by System Settings)?
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.logPlacement() }
    }

    /// Writes `statusItem visible=… x=… onscreen=…` to activity.log (no secrets).
    func logPlacement() {
        let window = statusItem.button?.window
        let frame = window?.frame ?? .zero
        let screen = NSScreen.screens.first { $0.frame.intersects(frame) }
        let onScreen = window?.occlusionState.contains(.visible) ?? false
        let line = "\(ISO8601DateFormatter().string(from: Date())) statusItem visible=\(statusItem.isVisible) x=\(Int(frame.minX)) w=\(Int(frame.width)) onscreen=\(onScreen) screen=\(screen != nil)\n"
        let url = AppPaths.supportDirectory(home: FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent("activity.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuild(menu)
        MenuL10n.localize(menu)
    }

    @objc private func refreshNow() { model.refreshNow() }
    @objc private func toggleTurtles() { model.toggleHidden() }
    @objc private func toggleWindows() {
        model.config.showAllWindows.toggle()
        model.persistConfig()
    }
    @objc private func showSettings() { model.openSettings?() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func snoozeReminder(_ sender: NSMenuItem) {
        guard let specID = sender.representedObject as? String else { return }
        let until = model.currentReminders(now: Date()).first { $0.specID == specID }?.resetsAt ?? Date().addingTimeInterval(6 * 3600)
        model.snoozeReminder(specID: specID, until: until)
    }
    @objc private func noop() {}

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let visibilityTitle = model.config.showTurtles ? "隐藏海龟" : "显示海龟"
        let shortcut = model.config.hideHotkey.isEmpty ? "" : "（\(GlobalHotKey.display(model.config.hideHotkey))）"
        addAction(visibilityTitle + shortcut, key: "", enabled: true, selector: #selector(toggleTurtles), menu: menu)
        menu.addItem(.separator())

        if !model.statusMessage.isEmpty {
            addInfo(model.statusMessage, to: menu)
            menu.addItem(.separator())
        }
        if model.accounts.isEmpty && !model.refreshing {
            addInfo("还没有额度数据。", to: menu)
        }
        let grouped = Dictionary(grouping: model.accounts, by: \.providerID)
        var seen = Set<String>()
        for meta in builtInProviders where model.config.isProviderEnabled(meta.id) {
            if meta.id == "manual" {
                let manualIDs = Set(model.accounts.map(\.providerID)).subtracting(builtInProviders.map(\.id))
                for providerID in manualIDs.sorted() {
                    appendAccounts(grouped[providerID] ?? [], title: canonicalProviderName(id: providerID, fallback: providerID), to: menu)
                    seen.insert(providerID)
                }
                continue
            }
            appendAccounts(grouped[meta.id] ?? [], title: meta.name, to: menu)
            if meta.id == "gemini", model.config.geminiAppAccessibilityEnabled,
               !(grouped["gemini"] ?? []).contains(where: { $0.id == "gemini:app" }) {
                addInfo("  " + model.geminiAppReader.statusLine, to: menu)
                if !AXIsProcessTrusted() {
                    menu.addItem(ClosureMenuItem(title: "  授权辅助功能以读取 Gemini 用量…") { [weak self] in
                        self?.model.focusGuard.requestPermission()
                    })
                    menu.addItem(ClosureMenuItem(title: "  在访达中定位 QuotaTurtles.app…") { [weak self] in
                        self?.model.focusGuard.revealAppInFinder()
                    })
                } else {
                    menu.addItem(ClosureMenuItem(title: "  立即读取 Gemini 用量页") { [weak self] in
                        self?.model.geminiAppReader.scanNow()
                    })
                }
                menu.addItem(.separator())
            }
            seen.insert(meta.id)
        }
        for providerID in grouped.keys.sorted() where !seen.contains(providerID) {
            appendAccounts(grouped[providerID] ?? [], title: canonicalProviderName(id: providerID, fallback: providerID), to: menu)
        }
        for meta in builtInProviders where !model.config.isProviderEnabled(meta.id) {
            addInfo("\(meta.name)  已停用", to: menu)
        }
        let reminders = model.currentReminders(now: Date())
        if !reminders.isEmpty {
            addInfo("用掉提醒", to: menu)
            for reminder in reminders {
                let title = reminder.tier == .urgent ? "马上用掉 · \(reminder.message)" : reminder.message
                let item = NSMenuItem(title: "暂停：\(title)", action: #selector(snoozeReminder(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = reminder.specID
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        menu.addItem(.separator())
        addAction(model.refreshing ? "正在刷新…" : "立即刷新", key: "r", enabled: !model.refreshing, selector: #selector(refreshNow), menu: menu)
        addAction(model.config.showAllWindows ? "只显示最紧的窗口" : "显示全部额度窗口", key: "", enabled: true, selector: #selector(toggleWindows), menu: menu)
        menu.addItem(AddAccountMenu.item(model: model))
        menu.addItem(FocusGuardMenu.item(model: model))
        let lockItem = NSMenuItem(title: "锁屏显示", action: nil, keyEquivalent: "")
        let lockSub = NSMenu()
        lockSub.autoenablesItems = false
        lockSub.addItem(ClosureMenuItem(title: "安装并打开屏保设置…") { [weak self] in
            _ = self?.model.lockScreen.installScreenSaver(openSettings: true)
        })
        lockSub.addItem(ClosureMenuItem(title: "预览屏保") { [weak self] in
            self?.model.lockScreen.previewScreenSaver()
        })
        let notifToggle = ClosureMenuItem(title: "锁屏时显示额度通知摘要") { [weak self] in
            guard let self else { return }
            self.model.config.lockScreenNotificationEnabled.toggle()
            self.model.persistConfig()
            self.model.lockScreen.handleNotificationToggleChanged()
        }
        notifToggle.state = model.config.lockScreenNotificationEnabled ? .on : .off
        lockSub.addItem(notifToggle)
        lockItem.submenu = lockSub
        menu.addItem(lockItem)

        let demoItem = NSMenuItem(title: "演示", action: nil, keyEquivalent: "")
        let demoSub = NSMenu()
        demoSub.autoenablesItems = false
        demoSub.addItem(ClosureMenuItem(title: "演示互动协作") { [weak self] in self?.model.onDemoCollab?() })
        demoSub.addItem(ClosureMenuItem(title: "演示猛猛干活") { [weak self] in self?.model.onDemoBusy?() })
        demoItem.submenu = demoSub
        menu.addItem(demoItem)

        if model.config.weatherEnabled { addInfo(model.weather.statusLine, to: menu) }
        addAction("设置…", key: ",", enabled: true, selector: #selector(showSettings), menu: menu)
        menu.addItem(MenuL10n.languageItem(model: model))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        addInfo("QuotaTurtles \(version)", to: menu)
        addAction("退出 QuotaTurtles", key: "q", enabled: true, selector: #selector(quit), menu: menu)
    }

    private func appendAccounts(_ accounts: [AccountQuota], title: String, to menu: NSMenu) {
        if accounts.isEmpty { return }
        for account in accounts {
            let act = model.activity(forAccountID: account.id, providerID: account.providerID)
            let suffix = act.isWorking ? "  \(act.level.emoji) \(act.level.label)" : ""
            let header = NSMutableAttributedString(
                string: ChineseFormat.turtleTitle(providerName: account.providerName, accountLabel: account.accountLabel) + suffix,
                attributes: [.font: NSFont.boldSystemFont(ofSize: 13)]
            )
            addAttributed(header, to: menu)
            if let plan = account.plan, !plan.isEmpty {
                addInfo("  套餐 \(plan)", to: menu)
            }
            if account.windows.isEmpty {
                addInfo("  \(account.errorMessage ?? "没有额度窗口")", to: menu)
            } else {
                let slices = account.providerID == "antigravity"
                    ? AntigravityPools.slices(
                        from: account,
                        activePoolID: model.antigravityActiveModel?.poolID,
                        activeModelName: model.antigravityActiveModel?.displayName
                    )
                    : []
                let activeSlice = slices.first(where: \.isActive)
                if let activeSlice,
                   account.source == "agy" || account.origin == "local"
                   || (model.localAntigravityEmail != nil && account.id == "antigravity:\(model.localAntigravityEmail!.lowercased())")
                   || accounts.count == 1 {
                    let modelText = activeSlice.activeModelName.map { "\($0)（\(activeSlice.name)）" } ?? activeSlice.name
                    addAttributed(NSAttributedString(string: "  ✦ 当前使用模型：\(modelText)", attributes: [
                        .font: NSFont.boldSystemFont(ofSize: 12),
                        .foregroundColor: NSColor(calibratedRed: 0.62, green: 0.24, blue: 0.96, alpha: 1),
                    ]), to: menu)
                }
                for window in account.windows {
                    let isActivePool = activeSlice != nil && account.providerID == "antigravity"
                        && AntigravityPools.poolID(of: window) == activeSlice?.id
                        && (account.source == "agy" || account.origin == "local"
                            || (model.localAntigravityEmail != nil && account.id == "antigravity:\(model.localAntigravityEmail!.lowercased())")
                            || accounts.count == 1)
                    addAttributed(windowLine(window, stale: account.stale, isActive: isActivePool), to: menu)
                }
                for detail in account.details {
                    addInfo("  \(detail.label)  \(detail.value)", to: menu)
                }
                if let message = account.errorMessage {
                    addInfo("  \(message)", to: menu)
                }
            }
            let age = account.stale && account.windows.isEmpty
                ? "尚未更新"
                : ChineseFormat.age(since: account.updatedAt, now: Date())
            var source = "更新于 \(age)"
            if account.source == "codexbar" { source += " · CodexBar CLI" }
            if account.source == "grok-bot-app" { source += " · Grok Bot App" }
            addInfo("  \(source)", to: menu)
        }
        menu.addItem(.separator())
    }

    private func windowLine(_ window: QuotaWindow, stale: Bool, isActive: Bool = false) -> NSAttributedString {
        let meter: String
        if window.meter == .usd, let credits = window.credits {
            meter = ChineseFormat.usd(credits)
        } else if let remaining = window.remainingPercent {
            meter = "剩余 \(ChineseFormat.percent(remaining))"
        } else {
            meter = "剩余 —"
        }
        var text = "  \(isActive ? "✦ " : "")\(window.name)  \(meter)"
        if let resets = window.resetsAt {
            text += "  \(ChineseFormat.countdown(until: resets, now: Date()))"
        }
        if isActive {
            text += " · 使用中"
        }
        let color: NSColor
        if stale {
            color = .secondaryLabelColor
        } else if isActive {
            color = NSColor(calibratedRed: 0.56, green: 0.22, blue: 0.90, alpha: 1)
        } else {
            switch HealthBand.band(remainingPercent: window.remainingPercent) {
            case .green: color = NSColor(calibratedRed: 0.12, green: 0.55, blue: 0.28, alpha: 1)
            case .yellow: color = NSColor(calibratedRed: 0.72, green: 0.48, blue: 0.05, alpha: 1)
            case .red: color = NSColor(calibratedRed: 0.75, green: 0.18, blue: 0.16, alpha: 1)
            case .unknown: color = .labelColor
            }
        }
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: color,
        ])
    }

    private func addInfo(_ title: String, to menu: NSMenu) {
        addAttributed(NSAttributedString(string: title, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: NSColor.labelColor,
        ]), to: menu)
    }

    private func addAttributed(_ title: NSAttributedString, to menu: NSMenu) {
        let item = NSMenuItem(title: "", action: #selector(noop), keyEquivalent: "")
        item.attributedTitle = title
        item.target = self
        menu.addItem(item)
    }

    private func addAction(_ title: String, key: String, enabled: Bool, selector: Selector, menu: NSMenu) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
    }
}
#endif
