#if canImport(AppKit)
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuotaTurtlesCore
import UserNotifications

@MainActor
final class LockScreenManager {
    private weak var model: AppModel?
    private(set) var isLocked = false
    private var lastSyncAt = Date.distantPast
    private var lastPayloadHash: String = ""
    private var syncWorkItem: DispatchWorkItem?
    private var skippedWallpapers = Set<String>()

    private static let notificationID = "quotaturtles.lockscreen.summary"
    private static let wallpaperChangesKey = "QuotaTurtles.lockscreen.wallpaperChanges"
    private static let legacyWallpapersKey = "QuotaTurtles.lockscreen.savedWallpapers"

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleLockChanged(locked: true) }
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleLockChanged(locked: false) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isLocked else { return }
                self.restoreWallpapersIfNeeded()
            }
        }
        restoreWallpapersIfNeeded()
        syncNow(force: true)
    }

    func scheduleSync(force: Bool = false) {
        if force {
            syncWorkItem?.cancel()
            syncWorkItem = nil
            syncNow(force: true)
            return
        }
        let elapsed = Date().timeIntervalSince(lastSyncAt)
        if elapsed >= 2.0 {
            syncNow(force: false)
            return
        }
        guard syncWorkItem == nil else { return }
        let delay = max(0.25, 2.0 - elapsed)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.syncWorkItem = nil
                self?.syncNow(force: false)
            }
        }
        syncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func handleLockChanged(locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        skippedWallpapers.removeAll()
        if locked {
            syncNow(force: true)
        } else {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
            restoreWallpapersIfNeeded()
            syncNow(force: true)
        }
    }

    func handleWallpaperToggleChanged() {
        guard let model else { return }
        if !model.config.lockScreenWallpaperEnabled {
            restoreWallpapersIfNeeded()
        } else if isLocked, let snapshot = buildSnapshot() {
            applyWallpaperHUD(snapshot)
        }
    }

    func handleNotificationToggleChanged() {
        guard let model else { return }
        if !model.config.lockScreenNotificationEnabled {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
        } else if isLocked {
            postLockNotification()
        }
    }

    // MARK: - Live State JSON Bridge

    func buildSnapshot(now: Date = Date()) -> LiveStateSnapshot? {
        guard let model else { return nil }
        let specs = model.turtleSpecs(now: now)
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let sky = model.weather.sky
        let sunrise = sky.sunrise ?? today.addingTimeInterval(6.5 * 3600)
        let sunset = sky.sunset ?? today.addingTimeInterval(17.5 * 3600)
        let isDay = now >= sunrise && now < sunset

        let turtles: [LiveTurtleSnapshot] = specs.map { spec in
            let act = model.activity(for: spec, now: now)
            let manuallyInNest = model.isManuallyNested?(spec.id) ?? false
            let asleep = !spec.tucked && model.isAsleep(spec: spec, activity: act, now: now, manuallyInNest: manuallyInNest)
            let workingAtHome = !spec.tucked && act.isWorking && manuallyInNest
            let levelLabel = spec.tucked ? "" : L10n.render(act.level.label)
            let workLabel = workingAtHome ? L10n.render("居家干活") + " · " + levelLabel : levelLabel
            return LiveTurtleSnapshot(
                id: spec.id,
                providerID: spec.providerID,
                title: L10n.render(spec.title),
                windowName: L10n.render(spec.windowName),
                remainingPercent: spec.remainingPercent,
                resetsAt: spec.resetsAt,
                stale: spec.stale,
                tucked: spec.tucked,
                unconfigured: spec.unconfigured,
                shellRed: spec.shell.red,
                shellGreen: spec.shell.green,
                shellBlue: spec.shell.blue,
                workLevel: spec.tucked ? WorkLevel.idle.rawValue : act.level.rawValue,
                workIntensity: spec.tucked ? 0 : act.intensity,
                workLabel: workLabel,
                asleep: asleep,
                workingAtHome: workingAtHome,
                modelSlices: spec.modelSlices.isEmpty ? nil : spec.modelSlices
            )
        }

        return LiveStateSnapshot(
            updatedAt: now,
            uiLanguage: model.config.uiLanguage,
            isEnglish: L10n.isEnglish,
            turtles: turtles,
            sky: LiveSkySnapshot(
                weather: sky.weather.rawValue,
                temperature: sky.temperature,
                place: L10n.render(sky.place),
                isDay: isDay,
                known: sky.known
            )
        )
    }

    func syncNow(force: Bool = false) {
        guard let snapshot = buildSnapshot() else { return }
        guard let data = LiveStateSnapshot.encodeJSON(snapshot) else { return }
        let hash = shortHash(String(data: data, encoding: .utf8) ?? "")
        if !force && hash == lastPayloadHash && Date().timeIntervalSince(lastSyncAt) < 15 {
            return
        }
        lastSyncAt = Date()
        lastPayloadHash = hash

        let targets = liveStateDestinationURLs()
        for url in targets {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }

        if isLocked, let model {
            if model.config.lockScreenNotificationEnabled {
                postLockNotification()
            }
            if model.config.lockScreenWallpaperEnabled {
                applyWallpaperHUD(snapshot)
            }
        }
    }

    private func liveStateDestinationURLs() -> [URL] {
        let home = model?.homeURL() ?? FileManager.default.homeDirectoryForCurrentUser
        var urls = [
            home.appendingPathComponent("Library/Application Support/QuotaTurtles/live-state.json"),
        ]
        let saverContainer = home.appendingPathComponent("Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library")
        if FileManager.default.fileExists(atPath: saverContainer.path) {
            urls.append(saverContainer.appendingPathComponent("Application Support/QuotaTurtles/live-state.json"))
        }
        return urls
    }

    // MARK: - Lock Screen Summary Notification

    func postLockNotification() {
        guard let model else { return }
        let now = Date()
        let specs = model.turtleSpecs(now: now).filter { !$0.unconfigured }
        guard !specs.isEmpty else { return }

        var lines: [String] = []
        for spec in specs.prefix(6) {
            let act = model.activity(for: spec, now: now)
            let icon: String
            if spec.tucked {
                icon = "🥚"
            } else if act.isWorking {
                icon = act.level.emoji
            } else if model.isAsleep(spec: spec, activity: act, now: now) {
                icon = "💤"
            } else {
                icon = "🐢"
            }
            let pct: String
            if !spec.modelSlices.isEmpty {
                pct = spec.modelSlices.map { slice in
                    let p = slice.remainingPercent.map { ChineseFormat.percent($0) } ?? "—"
                    let mark = slice.isActive ? "✦" : ""
                    return "\(mark)\(L10n.render(slice.name)) \(p)"
                }.joined(separator: " / ")
            } else if spec.meter == .usd, let c = spec.credits {
                pct = ChineseFormat.usd(c)
            } else if let rem = spec.remainingPercent {
                pct = ChineseFormat.percent(rem)
            } else {
                pct = "—"
            }
            var parts = ["\(icon) \(L10n.render(spec.title)) · \(pct)"]
            if !spec.tucked && act.isWorking {
                if model.isManuallyNested?(spec.id) == true {
                    parts.append(L10n.render("居家干活"))
                }
                parts.append(L10n.render(act.level.label))
            }
            if let resets = spec.resetsAt {
                parts.append(ChineseFormat.countdown(until: resets, now: now))
            }
            lines.append(parts.joined(separator: " · "))
        }
        if specs.count > 6 {
            lines.append(L10n.isEnglish ? "+\(specs.count - 6) more" : "还有 \(specs.count - 6) 只…")
        }

        let workingCount = specs.filter { !$0.tucked && model.activity(for: $0, now: now).isWorking }.count
        let title: String
        if workingCount > 0 {
            title = L10n.isEnglish ? "QuotaTurtles · \(workingCount) working" : "QuotaTurtles · \(workingCount) 只工作中"
        } else {
            title = "QuotaTurtles"
        }
        Notifier.send(title: title, body: lines.joined(separator: "\n"), identifier: Self.notificationID, silent: true)
    }

    // MARK: - Opt-in Lock Screen Wallpaper HUD

    private func cacheDir() -> URL {
        let home = model?.homeURL() ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent("Library/Caches/QuotaTurtles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct WallpaperOptions: Codable {
        var scaling: Int?
        var allowsClipping: Bool?
        var fillColor: Data?

        init(_ options: [NSWorkspace.DesktopImageOptionKey: Any]) throws {
            scaling = options[.imageScaling] as? Int
            allowsClipping = options[.allowClipping] as? Bool
            if let color = options[.fillColor] as? NSColor {
                fillColor = try NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true)
            }
        }

        func desktopOptions() throws -> [NSWorkspace.DesktopImageOptionKey: Any] {
            var options: [NSWorkspace.DesktopImageOptionKey: Any] = [:]
            options[.imageScaling] = scaling
            options[.allowClipping] = allowsClipping
            if let fillColor {
                options[.fillColor] = try NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: fillColor)
            }
            return options
        }
    }

    private struct WallpaperChange: Codable {
        let originalPath: String
        let originalOptions: WallpaperOptions
        var generatedPaths: [String]

        func owns(_ url: URL, in directory: URL) -> Bool {
            url.isFileURL &&
                url.deletingLastPathComponent() == directory &&
                generatedPaths.contains(url.path)
        }
    }

    private func displayKey(_ screen: NSScreen) -> String? {
        guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(display.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func savedWallpaperChanges() -> [String: WallpaperChange] {
        guard let data = UserDefaults.standard.data(forKey: Self.wallpaperChangesKey),
              let changes = try? JSONDecoder().decode([String: WallpaperChange].self, from: data) else { return [:] }
        return changes
    }

    private func saveWallpaperChanges(_ changes: [String: WallpaperChange]) {
        if changes.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.wallpaperChangesKey)
        } else if let data = try? JSONEncoder().encode(changes) {
            UserDefaults.standard.set(data, forKey: Self.wallpaperChangesKey)
        }
    }

    private func applyWallpaperHUD(_ snapshot: LiveStateSnapshot) {
        let workspace = NSWorkspace.shared
        let directory = cacheDir().standardizedFileURL
        var changes = savedWallpaperChanges()

        for screen in NSScreen.screens {
            guard let key = displayKey(screen), !skippedWallpapers.contains(key) else { continue }
            guard let current = workspace.desktopImageURL(for: screen)?.standardizedFileURL else {
                skippedWallpapers.insert(key)
                continue
            }

            var change: WallpaperChange
            if let existing = changes[key] {
                guard existing.owns(current, in: directory) else {
                    skippedWallpapers.insert(key)
                    continue
                }
                change = existing
            } else {
                guard current.isFileURL,
                      current.deletingLastPathComponent() != directory,
                      let options = workspace.desktopImageOptions(for: screen),
                      let originalOptions = try? WallpaperOptions(options) else {
                    skippedWallpapers.insert(key)
                    continue
                }
                change = WallpaperChange(originalPath: current.path, originalOptions: originalOptions, generatedPaths: [])
            }

            let original = URL(fileURLWithPath: change.originalPath).resolvingSymlinksInPath()
            guard (try? original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let source = CGImageSourceCreateWithURL(original as CFURL, nil),
                  CGImageSourceGetCount(source) == 1,
                  !WallpaperSafety.isDynamicOrProtected(url: original, isDirectory: false, imageFrameCount: 1),
                  let baseImage = NSImage(contentsOf: original) else {
                skippedWallpapers.insert(key)
                continue
            }

            guard let rendered = renderWallpaperImage(size: screen.frame.size, backingScale: screen.backingScaleFactor, baseImage: baseImage, snapshot: snapshot),
                  let tiff = rendered.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { continue }

            let output = directory.appendingPathComponent("lock-hud-\(UUID().uuidString).png")
            do {
                try png.write(to: output, options: .atomic)
            } catch {
                continue
            }
            guard workspace.desktopImageURL(for: screen)?.standardizedFileURL == current else {
                try? FileManager.default.removeItem(at: output)
                skippedWallpapers.insert(key)
                continue
            }

            // Journal both paths before replacing the image, in case the update fails midway.
            let previousPaths = change.generatedPaths
            change.generatedPaths.append(output.path)
            changes[key] = change
            saveWallpaperChanges(changes)
            do {
                try workspace.setDesktopImageURL(output, for: screen, options: [:])
                guard workspace.desktopImageURL(for: screen)?.standardizedFileURL == output else {
                    skippedWallpapers.insert(key)
                    continue
                }
                change.generatedPaths = [output.path]
                changes[key] = change
                saveWallpaperChanges(changes)
                removeGeneratedWallpapers(previousPaths, in: directory)
            } catch {
                skippedWallpapers.insert(key)
            }
        }
    }

    func restoreWallpapersIfNeeded() {
        let workspace = NSWorkspace.shared
        let directory = cacheDir().standardizedFileURL
        let screens = NSScreen.screens
        var changes = savedWallpaperChanges()

        for screen in screens {
            guard let key = displayKey(screen), let change = changes[key],
                  let current = workspace.desktopImageURL(for: screen)?.standardizedFileURL else { continue }
            if change.owns(current, in: directory) {
                let original = URL(fileURLWithPath: change.originalPath)
                guard FileManager.default.fileExists(atPath: original.path) else { continue }
                do {
                    let options = try change.originalOptions.desktopOptions()
                    try workspace.setDesktopImageURL(original, for: screen, options: options)
                    guard workspace.desktopImageURL(for: screen)?.standardizedFileURL == original.standardizedFileURL else { continue }
                } catch {
                    continue
                }
            }
            changes.removeValue(forKey: key)
            saveWallpaperChanges(changes)
            removeGeneratedWallpapers(change.generatedPaths, in: directory)
        }
        restoreLegacyWallpapers(workspace: workspace, screens: screens, directory: directory)
    }

    private func removeGeneratedWallpapers(_ paths: [String], in directory: URL) {
        guard !paths.isEmpty else { return }
        let currentPaths = Set(NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL.path })
        for path in paths where !currentPaths.contains(path) {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.deletingLastPathComponent() == directory,
                  url.lastPathComponent.range(of: #"^lock-hud-[0-9A-Fa-f-]{36}\.png$"#, options: .regularExpression) != nil else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func restoreLegacyWallpapers(workspace: NSWorkspace, screens: [NSScreen], directory: URL) {
        guard var saved = UserDefaults.standard.dictionary(forKey: Self.legacyWallpapersKey) as? [String: String],
              !saved.isEmpty else { return }
        let legacyScreens = Dictionary(grouping: screens) {
            $0.localizedName + "|\(Int($0.frame.width))x\(Int($0.frame.height))"
        }
        for (key, candidates) in legacyScreens {
            guard candidates.count == 1, let screen = candidates.first, let path = saved[key],
                  let current = workspace.desktopImageURL(for: screen)?.standardizedFileURL else { continue }
            if current.isFileURL,
               current.deletingLastPathComponent() == directory,
               current.lastPathComponent.range(of: #"^lock-hud-[0-9]+-[0-9]+\.png$"#, options: .regularExpression) != nil {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                do {
                    let original = URL(fileURLWithPath: path).standardizedFileURL
                    try workspace.setDesktopImageURL(original, for: screen, options: [:])
                    guard workspace.desktopImageURL(for: screen)?.standardizedFileURL == original else { continue }
                } catch {
                    continue
                }
            }
            saved.removeValue(forKey: key)
        }
        if saved.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.legacyWallpapersKey)
        } else {
            UserDefaults.standard.set(saved, forKey: Self.legacyWallpapersKey)
        }
    }

    private func renderWallpaperImage(size: CGSize, backingScale: CGFloat, baseImage: NSImage?, snapshot: LiveStateSnapshot) -> NSImage? {
        let w = max(800, Int(size.width * min(2.0, backingScale)))
        let h = max(500, Int(size.height * min(2.0, backingScale)))
        let image = NSImage(size: NSSize(width: w, height: h))
        image.lockFocus()
        defer { image.unlockFocus() }

        let bounds = NSRect(x: 0, y: 0, width: w, height: h)
        if let baseImage {
            baseImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
        } else {
            NSGradient(colors: [
                NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.18, alpha: 1),
                NSColor(calibratedRed: 0.10, green: 0.18, blue: 0.30, alpha: 1),
                NSColor(calibratedRed: 0.07, green: 0.24, blue: 0.28, alpha: 1),
            ])?.draw(in: bounds, angle: 75)
        }

        // Frosted HUD card in the bottom-right corner (never collides with top Lock Screen clock).
        let scale = CGFloat(w) / 1440.0
        let rows = max(1, snapshot.turtles.count)
        let cardW = 470 * scale
        let rowH = 34 * scale
        let headerH = 44 * scale
        let cardH = headerH + CGFloat(rows) * rowH + 18 * scale
        let card = NSRect(x: CGFloat(w) - cardW - 44 * scale, y: 44 * scale, width: cardW, height: cardH)

        NSColor(calibratedWhite: 0.06, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: card, xRadius: 18 * scale, yRadius: 18 * scale).fill()
        NSColor(calibratedWhite: 1, alpha: 0.22).setStroke()
        let border = NSBezierPath(roundedRect: card, xRadius: 18 * scale, yRadius: 18 * scale)
        border.lineWidth = 1.4 * scale
        border.stroke()

        let headerText = snapshot.isEnglish ? "🐢 QuotaTurtles · Live Status" : "🐢 QuotaTurtles · 实时额度"
        let hFont = NSFont.systemFont(ofSize: 15 * scale, weight: .bold)
        (headerText as NSString).draw(at: NSPoint(x: card.minX + 18 * scale, y: card.maxY - 30 * scale),
                                      withAttributes: [.font: hFont, .foregroundColor: NSColor.white])

        let rFont = NSFont.systemFont(ofSize: 12.5 * scale, weight: .medium)
        let sFont = NSFont.systemFont(ofSize: 11 * scale, weight: .regular)
        let now = Date()
        for (i, t) in snapshot.turtles.enumerated() {
            let y = card.maxY - headerH - CGFloat(i + 1) * rowH + 6 * scale
            let shell = NSColor(calibratedRed: t.shellRed, green: t.shellGreen, blue: t.shellBlue, alpha: 1)
            shell.setFill()
            NSBezierPath(ovalIn: NSRect(x: card.minX + 18 * scale, y: y + 6 * scale, width: 12 * scale, height: 12 * scale)).fill()

            (t.title as NSString).draw(at: NSPoint(x: card.minX + 36 * scale, y: y + 4 * scale),
                                       withAttributes: [.font: rFont, .foregroundColor: NSColor.white])

            let barRect = NSRect(x: card.minX + 206 * scale, y: y + 7 * scale, width: 92 * scale, height: 9 * scale)
            NSColor(calibratedWhite: 1, alpha: 0.18).setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()
            if let pct = t.remainingPercent {
                var fill = barRect
                fill.size.width = barRect.width * CGFloat(clampPercent(pct) / 100.0)
                let color: NSColor
                switch HealthBand.band(remainingPercent: pct) {
                case .green: color = NSColor(calibratedRed: 0.35, green: 0.88, blue: 0.50, alpha: 1)
                case .yellow: color = NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.28, alpha: 1)
                case .red: color = NSColor(calibratedRed: 0.96, green: 0.38, blue: 0.34, alpha: 1)
                case .unknown: color = NSColor(calibratedWhite: 0.8, alpha: 1)
                }
                color.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 4.5 * scale, yRadius: 4.5 * scale).fill()
            }

            let rightText: String
            if t.tucked, let resets = t.resetsAt {
                rightText = "🥚 " + ChineseFormat.countdown(until: resets, now: now)
            } else if t.workLevel > 0 {
                let emoji = WorkLevel(rawValue: t.workLevel)?.emoji ?? "🔨"
                let pct = t.remainingPercent.map { "\(Int($0.rounded()))%" } ?? "—"
                rightText = (t.workingAtHome == true ? "🏠 " : "") + "\(emoji) \(pct)"
            } else if let pct = t.remainingPercent {
                rightText = (t.asleep ? "💤 " : "") + "\(Int(pct.rounded()))%"
            } else {
                rightText = "—"
            }
            (rightText as NSString).draw(at: NSPoint(x: barRect.maxX + 10 * scale, y: y + 4 * scale),
                                         withAttributes: [.font: sFont, .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1)])
        }
        return image
    }

    // MARK: - Screen Saver Bundle Helper

    var userScreenSaverDestination: URL {
        let home = model?.homeURL() ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Screen Savers/QuotaTurtles.saver", isDirectory: true)
    }

    var bundledScreenSaverSource: URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("QuotaTurtles.saver", isDirectory: true),
           FileManager.default.fileExists(atPath: res.path) {
            return res
        }
        return nil
    }

    var isScreenSaverInstalled: Bool {
        FileManager.default.fileExists(atPath: userScreenSaverDestination.appendingPathComponent("Contents/MacOS/QuotaTurtles").path)
    }

    @discardableResult
    func installScreenSaver(openSettings: Bool) -> Bool {
        syncNow(force: true)
        guard let source = bundledScreenSaverSource else {
            model?.statusMessage = "未找到内置屏保包，请用 scripts/build_app.sh --install 重新构建。"
            return false
        }
        let dest = userScreenSaverDestination
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: source, to: dest)
            model?.statusMessage = "已安装 QuotaTurtles 屏保。请在「系统设置 → 墙纸 → 屏幕保护程序 → 自定义」中选择 QuotaTurtles。"
            if openSettings {
                openWallpaperSettings()
            }
            return true
        } catch {
            model?.statusMessage = "安装屏保失败：\(error.localizedDescription)"
            return false
        }
    }

    func openWallpaperSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func previewScreenSaver() {
        if !isScreenSaverInstalled {
            _ = installScreenSaver(openSettings: false)
        }
        syncNow(force: true)
        let engine = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
        NSWorkspace.shared.openApplication(at: engine, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
}
#endif
