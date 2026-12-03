#if canImport(AppKit)
import AppKit
import ApplicationServices
import Foundation
import QuotaTurtlesCore

@MainActor
final class GeminiAppReader {
    nonisolated static let bundleIdentifier = "com.google.GeminiMacOS"

    private weak var model: AppModel?
    private var timer: Timer?
    private let scanQueue = DispatchQueue(label: "app.quotaturtles.gemini-ax", qos: .utility)
    private var scanning = false
    private var reportNextScan = false
    private var nextQuotaScan: TimeInterval = 0
    private var lastPersistedAt: Date?
    private(set) var lastSnapshot: GeminiAppSnapshot?
    private(set) var lastSyncedAt: Date?
    private(set) var chatActivity = GeminiChatActivity.ResponseState.unavailable {
        didSet {
            if oldValue != chatActivity { onChatActivityChange?() }
        }
    }
    var onChatActivityChange: (() -> Void)?

    private struct PositionedNode {
        var position: CGPoint?
        var node: AXTextNode
    }

    private struct ScanOutcome: Sendable {
        var trusted: Bool
        var running: Bool
        var onScreen = false
        var chatActivity = GeminiChatActivity.ResponseState.unavailable
        var snapshot: GeminiAppSnapshot?
        var windowsChecked = 0
        var nodesVisited = 0
        var pageVisible = false
    }

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        loadCache()
        let timer = Timer(timeInterval: 1.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    func scanNow() {
        poll(forceLog: true)
    }

    func openGeminiApp() {
        let candidates = [
            URL(fileURLWithPath: "/Applications/Gemini.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Gemini.app"),
        ]
        if let appURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        }
    }

    var statusLine: String {
        guard let model else { return "" }
        if !model.config.geminiAppAccessibilityEnabled {
            return "Gemini App 辅助功能读取：已关闭"
        }
        if !model.focusGuard.trusted {
            return "Gemini App 辅助功能读取：未授权"
        }
        if let synced = lastSyncedAt {
            return "Gemini App 辅助功能读取：已同步（更新于 \(ChineseFormat.age(since: synced, now: Date()))）"
        }
        return "Gemini App 辅助功能读取：已授权，打开 Gemini App「用量限额」页面即自动同步"
    }

    private func loadCache() {
        guard let model else { return }
        let url = AppPaths.geminiAppCacheFile(home: model.homeURL())
        guard let data = try? Data(contentsOf: url),
              let snap = GeminiAppSnapshot.decodeJSON(data) else { return }
        lastSnapshot = snap
        lastSyncedAt = snap.updatedAt
        lastPersistedAt = snap.updatedAt
        model.updateGeminiAppSnapshot(snap)
    }

    private func saveCache(_ snapshot: GeminiAppSnapshot) {
        guard let model, let data = GeminiAppSnapshot.encodeJSON(snapshot) else { return }
        let url = AppPaths.geminiAppCacheFile(home: model.homeURL())
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func poll(forceLog: Bool = false) {
        guard model?.config.geminiAppAccessibilityEnabled == true else {
            chatActivity = .unavailable
            return
        }
        reportNextScan = reportNextScan || forceLog
        guard !scanning else { return }
        let report = reportNextScan
        reportNextScan = false
        let uptime = ProcessInfo.processInfo.systemUptime
        let readQuota = report || uptime >= nextQuotaScan
        if readQuota { nextQuotaScan = uptime + 3.5 }
        scanning = true
        scanQueue.async { [weak self] in
            let outcome = Self.performBackgroundScan(readQuota: readQuota)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.applyScanOutcome(outcome, forceLog: report)
                if self.reportNextScan { self.poll() }
            }
        }
    }

    private func applyScanOutcome(_ outcome: ScanOutcome, forceLog: Bool) {
        guard let model, model.config.geminiAppAccessibilityEnabled else {
            chatActivity = .unavailable
            return
        }
        chatActivity = outcome.chatActivity
        let now = Date()
        if let snapshot = outcome.snapshot {
            let changed = lastSnapshot?.windows != snapshot.windows
                || lastSnapshot?.details != snapshot.details
                || lastSnapshot?.accountLabel != snapshot.accountLabel
                || lastSnapshot?.plan != snapshot.plan
            let shouldPersist = changed || (lastPersistedAt.map { now.timeIntervalSince($0) >= 15 } ?? true)
            lastSnapshot = snapshot
            lastSyncedAt = snapshot.updatedAt
            if shouldPersist {
                saveCache(snapshot)
                lastPersistedAt = now
                logSync(snapshot, now: now)
                model.updateGeminiAppSnapshot(snapshot)
            }
            if forceLog {
                model.statusMessage = "已同步 Gemini App 用量（更新于 \(ChineseFormat.age(since: now, now: now))）。"
            }
        } else if forceLog {
            guard outcome.trusted else {
                model.focusGuard.requestPermission(openSettings: true)
                model.onInterfaceChange?()
                return
            }
            guard outcome.running else {
                model.statusMessage = "Gemini App 未运行"
                return
            }
            model.statusMessage = "未在 Gemini App 当前窗口检测到「用量限额」页面。请先打开 Gemini App 的「用量限额」页面。"
            let stamp = ISO8601DateFormatter().string(from: now)
            appendActivityLog("\(stamp) gemini-ax scan trusted=true visible=\(outcome.pageVisible) windows=\(outcome.windowsChecked) nodes=\(outcome.nodesVisited) matched=false\n")
        }
    }

    private func logSync(_ snapshot: GeminiAppSnapshot, now: Date) {
        let stamp = ISO8601DateFormatter().string(from: now)
        let wins = snapshot.windows.map { w in
            let rem = w.remainingPercent.map { String(format: "%.0f%%", $0) } ?? "?"
            return "\(w.id)=\(rem)"
        }.joined(separator: ",")
        appendActivityLog("\(stamp) gemini-ax synced windows=\(wins) details=\(snapshot.details.count)\n")
    }

    private func appendActivityLog(_ line: String) {
        guard let model else { return }
        let url = model.supportURL().appendingPathComponent("activity.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// CLI diagnostic helper. Output contains scan counts and parsed quotas only.
    nonisolated static func inspectLiveSummary() -> String {
        let outcome = performBackgroundScan(readQuota: true)
        var lines = [
            "gemini-ax trusted=\(outcome.trusted) running=\(outcome.running) onscreen=\(outcome.onScreen) responding=\(outcome.chatActivity == .responding) chatActivity=\(outcome.chatActivity.rawValue) pageVisible=\(outcome.pageVisible) windows=\(outcome.windowsChecked) nodes=\(outcome.nodesVisited)"
        ]
        if let snapshot = outcome.snapshot {
            for window in snapshot.windows {
                let remaining = window.remainingPercent.map { String(format: "%.1f%%", $0) } ?? "?"
                let resets = window.resetsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-"
                lines.append("  [\(window.id)] remaining=\(remaining) resets=\(resets)")
            }
            for detail in snapshot.details {
                lines.append("  detail \(detail.label)=\(detail.value)")
            }
        } else {
            lines.append("  snapshot=nil")
        }
        return lines.joined(separator: "\n")
    }

    nonisolated private static func onScreenWindowBounds(pid: pid_t) -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }

    nonisolated private static func performBackgroundScan(readQuota: Bool) -> ScanOutcome {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first
        var outcome = ScanOutcome(trusted: AXIsProcessTrusted(), running: app != nil)
        guard outcome.trusted, let app, !app.isHidden else { return outcome }
        let pid = app.processIdentifier
        let visibleFrames = onScreenWindowBounds(pid: pid)
        guard !visibleFrames.isEmpty else { return outcome }
        outcome.onScreen = true

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.15)
        let activityDeadline = DispatchTime.now() + .milliseconds(180)

        let prioritizedWindows = [
            elementAttribute(axApp, kAXFocusedWindowAttribute),
            elementAttribute(axApp, kAXMainWindowAttribute),
        ].compactMap { $0 }
        let candidates = prioritizedWindows + elementArrayAttribute(axApp, kAXWindowsAttribute, limit: 6)
        var checked: [AXUIElement] = []
        for window in candidates {
            guard checked.count < 2, DispatchTime.now() < activityDeadline else { break }
            guard !checked.contains(where: { CFEqual($0, window) }),
                  !boolAttribute(window, kAXMinimizedAttribute),
                  let frame = frameAttribute(window),
                  visibleFrames.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(frame) }) else { continue }
            checked.append(window)
        }
        outcome.windowsChecked = checked.count

        for window in checked {
            let state = GeminiChatActivity.state(
                in: window,
                role: { element in
                    guard DispatchTime.now() < activityDeadline,
                          !boolAttribute(element, kAXHiddenAttribute) else { return nil }
                    return stringAttribute(element, kAXRoleAttribute)
                },
                children: { element in
                    guard DispatchTime.now() < activityDeadline else { return [] }
                    return visibleChildren(element, limit: 16)
                },
                identifier: { element in
                    guard DispatchTime.now() < activityDeadline else { return nil }
                    return stringAttribute(element, kAXIdentifierAttribute)
                },
                enabled: { DispatchTime.now() < activityDeadline && boolAttribute($0, kAXEnabledAttribute) }
            )
            if state != .unavailable { outcome.chatActivity = state }
            if state == .responding { break }
        }
        if DispatchTime.now() >= activityDeadline, outcome.chatActivity == .idle {
            outcome.chatActivity = .unavailable
        }
        guard readQuota else { return outcome }

        let deadline = DispatchTime.now() + .milliseconds(850)
        for window in checked where DispatchTime.now() < deadline {
            // An attached sheet is the visible page content while its owner is modal.
            let sheets = elementArrayAttribute(window, "AXSheets", limit: 4)
            let roots = sheets.isEmpty ? [window] : sheets
            for root in roots {
                let page = findUsagePage(in: root, deadline: deadline, visited: &outcome.nodesVisited)
                guard let page else { continue }
                outcome.pageVisible = true

                var collected: [PositionedNode] = []
                var visited = 0
                collectNodes(from: page.root, depth: 0, deadline: deadline, visited: &visited, into: &collected)
                outcome.nodesVisited += visited
                guard visited < 240, DispatchTime.now() < deadline else { continue }
                if collected.allSatisfy({ $0.position != nil }) {
                    collected.sort { lhs, rhs in
                        let left = lhs.position ?? .zero
                        let right = rhs.position ?? .zero
                        return left.y == right.y ? left.x < right.x : left.y < right.y
                    }
                }
                let nodes = [AXTextNode(role: "AXHeading", text: page.title)] + collected.map(\.node)
                if let snapshot = GeminiAppAccessibilityParser.parse(nodes: nodes, now: Date()) {
                    outcome.snapshot = snapshot
                    return outcome
                }
            }
        }
        return outcome
    }

    nonisolated private static func findUsagePage(
        in element: AXUIElement,
        deadline: DispatchTime,
        visited: inout Int
    ) -> (root: AXUIElement, title: String)? {
        if stringAttribute(element, kAXRoleAttribute) == kAXWindowRole,
           stringAttribute(element, kAXSubroleAttribute) == kAXStandardWindowSubrole,
           let title = stringAttribute(element, kAXTitleAttribute),
           let content = GeminiUsageSettingsPane.find(
               in: element,
               title: title,
               role: { stringAttribute($0, kAXRoleAttribute) },
               children: {
                   guard DispatchTime.now() < deadline, visited < 52 else { return [] }
                   visited += 1
                   return visibleChildren($0, limit: 12).filter { !boolAttribute($0, kAXHiddenAttribute) }
               },
               selectedRows: { elementArrayAttribute($0, kAXSelectedRowsAttribute, limit: 2) },
               label: {
                   stringAttribute($0, kAXDescriptionAttribute)
                       ?? stringAttribute($0, kAXValueAttribute)
                       ?? stringAttribute($0, kAXTitleAttribute)
               }
           ) {
            return (content, title)
        }

        // Other layouts must expose a named pane or dialog. A normal chat window
        // title or a heading in its transcript is insufficient on its own.
        var queue: [(element: AXUIElement, depth: Int, dialog: AXUIElement?)] = [(element, 0, nil)]
        var index = 0
        while index < queue.count, DispatchTime.now() < deadline {
            let candidate = queue[index]
            index += 1
            visited += 1
            guard let role = stringAttribute(candidate.element, kAXRoleAttribute),
                  !isExcludedRole(role),
                  !boolAttribute(candidate.element, kAXHiddenAttribute) else { continue }

            let isWindow = role == kAXWindowRole
            let isGroup = role == kAXGroupRole
            let isDialog = role == kAXSheetRole || role == "AXDialog"
                || ((isWindow || isGroup) && stringAttribute(candidate.element, kAXSubroleAttribute) == kAXDialogSubrole)
                || (isWindow && boolAttribute(candidate.element, kAXModalAttribute))
            let dialog = isDialog ? candidate.element : candidate.dialog
            if isGroup || isDialog,
               let title = stringAttribute(candidate.element, kAXTitleAttribute),
               GeminiAppAccessibilityParser.isUsagePageTitle(title) {
                return (candidate.element, title)
            }
            if let dialog, role == kAXStaticTextRole || role == kAXHeadingRole {
                if let title = stringAttribute(candidate.element, kAXValueAttribute)
                    ?? stringAttribute(candidate.element, kAXTitleAttribute),
                   GeminiAppAccessibilityParser.isUsagePageTitle(title) {
                    return (dialog, title)
                }
                continue
            }

            // Ordinary scroll panes can hold entire chat transcripts. Inspect a scroll
            // pane only when it is already contained in a dialog.
            guard candidate.depth < 7, queue.count < 52,
                  role != kAXScrollAreaRole || dialog != nil,
                  role != kAXStaticTextRole, role != kAXHeadingRole else { continue }
            let children = visibleChildren(candidate.element, limit: min(16, 52 - queue.count))
            queue.append(contentsOf: children.map { ($0, candidate.depth + 1, dialog) })
        }
        return nil
    }

    nonisolated private static func isExcludedRole(_ role: String) -> Bool {
        switch role {
        case "AXTextArea", "AXTextField", "AXComboBox", "AXSearchField",
             "AXButton", "AXLink", "AXMenu", "AXMenuBar", "AXMenuItem",
             "AXToolbar", "AXList", "AXTable", "AXOutline":
            return true
        default:
            return false
        }
    }

    nonisolated private static func collectNodes(
        from element: AXUIElement,
        depth: Int,
        deadline: DispatchTime,
        visited: inout Int,
        into out: inout [PositionedNode]
    ) {
        guard depth <= 16, visited < 240, DispatchTime.now() < deadline else { return }
        visited += 1
        guard let role = stringAttribute(element, kAXRoleAttribute),
              !isExcludedRole(role),
              !boolAttribute(element, kAXHiddenAttribute) else { return }

        if role == kAXProgressIndicatorRole {
            let text = stringAttribute(element, kAXDescriptionAttribute) ?? ""
            let node = AXTextNode(role: role, text: text, progressFraction: progressFraction(element))
            out.append(PositionedNode(position: pointAttribute(element), node: node))
            return
        }

        if role == kAXStaticTextRole || role == kAXHeadingRole {
            let text = stringAttribute(element, kAXValueAttribute)
                ?? stringAttribute(element, kAXTitleAttribute)
                ?? stringAttribute(element, kAXDescriptionAttribute)
                ?? ""
            let node = AXTextNode(role: role, text: text)
            guard !node.text.isEmpty, node.text.count <= 80, !node.text.contains("\n") else { return }
            out.append(PositionedNode(position: pointAttribute(element), node: node))
            return
        }

        for child in visibleChildren(element, limit: 24) {
            collectNodes(from: child, depth: depth + 1, deadline: deadline, visited: &visited, into: &out)
        }
    }

    nonisolated private static func visibleChildren(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        // Honor an explicitly empty visible-child list. Fall back only when the
        // provider does not expose this attribute for the element.
        slicedElements(element, kAXVisibleChildrenAttribute, limit: limit)
            ?? elementArrayAttribute(element, kAXChildrenAttribute, limit: limit)
    }

    nonisolated private static func elementAttribute(_ element: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    nonisolated private static func elementArrayAttribute(_ element: AXUIElement, _ attr: String, limit: Int) -> [AXUIElement] {
        slicedElements(element, attr, limit: limit) ?? []
    }

    nonisolated private static func slicedElements(_ element: AXUIElement, _ attr: String, limit: Int) -> [AXUIElement]? {
        var ref: CFArray?
        guard AXUIElementCopyAttributeValues(element, attr as CFString, 0, limit, &ref) == .success,
              let array = ref as? [Any] else { return nil }
        return array.compactMap { item in
            let cf = item as CFTypeRef
            return CFGetTypeID(cf) == AXUIElementGetTypeID() ? (cf as! AXUIElement) : nil
        }
    }

    nonisolated private static func boolAttribute(_ element: AXUIElement, _ attr: String) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == CFBooleanGetTypeID() else { return false }
        return (ref as? Bool) ?? false
    }

    nonisolated private static func stringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref else { return nil }
        if let str = ref as? String { return str }
        if let num = ref as? NSNumber { return num.stringValue }
        return nil
    }

    nonisolated private static func doubleAttribute(_ element: AXUIElement, _ attr: String) -> Double? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let ref else { return nil }
        if let num = ref as? NSNumber, CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() {
            return num.doubleValue
        }
        if let str = ref as? String { return Double(str) }
        return nil
    }

    nonisolated private static func progressFraction(_ element: AXUIElement) -> Double? {
        guard let val = doubleAttribute(element, kAXValueAttribute) else { return nil }
        let minVal = doubleAttribute(element, kAXMinValueAttribute) ?? 0
        let maxVal = doubleAttribute(element, kAXMaxValueAttribute) ?? (val > 1.0 ? 100.0 : 1.0)
        guard maxVal > minVal else { return nil }
        return min(1.0, max(0.0, (val - minVal) / (maxVal - minVal)))
    }

    nonisolated private static func pointAttribute(_ element: AXUIElement) -> CGPoint? {
        var posRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              let posRef,
              CFGetTypeID(posRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(posRef as! AXValue, .cgPoint, &point) ? point : nil
    }

    nonisolated private static func frameAttribute(_ element: AXUIElement) -> CGRect? {
        var sizeRef: CFTypeRef?
        guard let origin = pointAttribute(element),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let sizeRef, CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
#endif
