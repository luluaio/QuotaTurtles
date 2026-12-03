#if canImport(AppKit)
import AppKit
import ApplicationServices
import Foundation

/// Finds where the user is typing so turtles (and their labels / speech bubbles) keep away from it.
/// With Accessibility permission: the focused text element's frame (or the caret area for huge web views).
/// Without it: the bottom band of the frontmost app's front window (where chat inputs usually are).
@MainActor
final class FocusGuard {
    enum Source: Equatable { case accessibility, caret, windowBottom, none }

    /// The field in global Cocoa coordinates (origin bottom-left of the primary screen), without margin.
    private(set) var field: CGRect?
    private(set) var source: Source = .none
    private(set) var trusted = false
    var onTrustChange: ((Bool) -> Void)?
    private var timer: Timer?
    private var lastLogged = ""
    private let logURL: URL

    init(supportDirectory: URL) {
        logURL = supportDirectory.appendingPathComponent("avoid.log")
    }

    func start() {
        trusted = AXIsProcessTrusted()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    /// Shows the system "allow Accessibility" prompt (once per call).
    func requestPermission(openSettings: Bool = true) {
        NSApp.activate(ignoringOtherApps: true)
        let prev = trusted
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if trusted != prev {
            onTrustChange?(trusted)
        }
        if !trusted, openSettings, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    var menuLine: String {
        switch (trusted, source) {
        case (true, .accessibility): return "避让输入框：已开启（辅助功能，找到正在输入的文本框）"
        case (true, .caret): return "避让输入框：已开启（辅助功能，按光标位置）"
        case (true, _): return "避让输入框：已开启（辅助功能；当前没有聚焦的输入框）"
        case (false, _): return "避让输入框：未授权辅助功能，暂按前台窗口底部区域避让（点此授权）"
        }
    }

    private func poll() {
        let nowTrusted = AXIsProcessTrusted()
        let changed = nowTrusted != trusted
        trusted = nowTrusted
        if changed {
            onTrustChange?(nowTrusted)
        }
        var rect: CGRect?
        var src: Source = .none
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if trusted, frontPID != ownPID {
            if let (r, s) = focusedFieldRect() { rect = r; src = s }
        }
        if rect == nil, frontPID != ownPID, let pid = frontPID, !trusted {
            if let window = frontWindowRect(pid: pid) {
                // Chat-style apps keep the input at the bottom of the window.
                rect = CGRect(x: window.minX, y: window.minY, width: window.width, height: min(170, window.height * 0.35))
                src = .windowBottom
            }
        }
        field = rect
        source = src
        let line = rect.map { String(format: "%@ x=%.0f y=%.0f w=%.0f h=%.0f", "\(src)", $0.minX, $0.minY, $0.width, $0.height) } ?? "none"
        if line != lastLogged {
            lastLogged = line
            let stamp = ISO8601DateFormatter().string(from: Date())
            try? Data("\(stamp) trusted=\(trusted) \(line)\n".utf8).write(to: logURL)
        }
    }

    private static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    /// AX / CG rects are top-left based; flip to Cocoa's bottom-left.
    private static func cocoa(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.minY - r.height, width: r.width, height: r.height)
    }

    private func focusedFieldRect() -> (CGRect, Source)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""
        var editable: CFTypeRef?
        AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editable)
        let textRoles: Set<String> = [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField"]
        let isText = textRoles.contains(role) || (editable as? Bool) == true
        guard isText, let frame = frame(of: element) else { return nil }
        let screenArea = (NSScreen.main?.frame.width ?? 1) * (NSScreen.main?.frame.height ?? 1)
        if frame.width * frame.height > screenArea * 0.35 {
            // A whole editor / web area: only avoid the caret line.
            if let caret = caretRect(of: element) {
                return (CGRect(x: caret.minX - 200, y: caret.minY - 20, width: 400, height: caret.height + 40), .caret)
            }
            return nil
        }
        return (frame, .accessibility)
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        guard size.width > 2, size.height > 2 else { return nil }
        return Self.cocoa(CGRect(origin: point, size: size))
    }

    private func caretRect(of element: AXUIElement) -> CGRect? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef else { return nil }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeRef, &boundsRef) == .success,
              let boundsRef else { return nil }
        var rect = CGRect.zero
        AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect)
        guard rect.height > 0 else { return nil }
        return Self.cocoa(rect)
    }

    /// Front window bounds via CGWindowList (bounds need no extra permission).
    private func frontWindowRect(pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width > 200, bounds.height > 150 else { continue }
            return Self.cocoa(bounds)
        }
        return nil
    }
}
#endif
