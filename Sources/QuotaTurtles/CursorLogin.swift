#if canImport(AppKit)
import AppKit
import Foundation
import QuotaTurtlesCore
import WebKit

/// 「登录 Cursor」: an in-app WKWebView on cursor.com. The user signs in themselves; once a Cursor
/// session cookie appears in the web view's cookie store we hand its header to `onCookie` (which
/// validates it with /api/auth/me and stores it in secrets.json). Cookie values are never logged.
@MainActor
final class CursorLoginController: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver, NSWindowDelegate, NSTextFieldDelegate {
    static let shared = CursorLoginController()

    private var window: NSWindow?
    private var webView: WKWebView?
    private var poll: Timer?
    private var checking = false
    private var lastTried = ""
    private var addressField: NSTextField?
    private var hintLabel: NSTextField?

    /// Sign-in hosts the paste box may open (same WKWebView → same cookies / session).
    static let allowedHosts = ["cursor.com", "cursor.sh", "workos.com", "authkit.app", "accounts.google.com", "github.com"]

    static func allowedURL(_ text: String) -> URL? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("<"), raw.hasSuffix(">") { raw = String(raw.dropFirst().dropLast()) }
        if !raw.lowercased().hasPrefix("http") { raw = "https://" + raw }
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return nil }
        let ok = allowedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
        return ok ? url : nil
    }
    var onCookie: ((String) async -> String?)?   // returns email (or "") when valid, nil when rejected

    var isOpen: Bool { window?.isVisible == true }

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        Self.installEditMenu()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 980, height: 760), configuration: config)
        web.navigationDelegate = self
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        config.websiteDataStore.httpCookieStore.add(self)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = L10n.render("登录 Cursor（Grok Bot 额度）")
        win.contentView = makeContent(web: web)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        window = win
        webView = web
        web.load(URLRequest(url: CursorAPI.loginURL))
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkCookies() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    private func makeContent(web: WKWebView) -> NSView {
        let back = NSButton(title: "◀︎", target: self, action: #selector(goBack))
        back.bezelStyle = .rounded
        back.toolTip = L10n.render("后退")
        let reload = NSButton(title: "↻", target: self, action: #selector(reloadPage))
        reload.bezelStyle = .rounded
        reload.toolTip = L10n.render("重新加载")
        let field = NSTextField(string: "")
        field.placeholderString = L10n.render("粘贴登录链接（邮件里的链接），然后点「打开」")
        field.delegate = self
        field.target = self
        field.action = #selector(openTyped)
        field.lineBreakMode = .byTruncatingMiddle
        let paste = NSButton(title: L10n.render("粘贴并打开"), target: self, action: #selector(pasteAndOpen))
        paste.bezelStyle = .rounded
        let open = NSButton(title: L10n.render("打开"), target: self, action: #selector(openTyped))
        open.bezelStyle = .rounded
        open.keyEquivalent = "\r"
        let bar = NSStackView(views: [back, reload, field, paste, open])
        bar.orientation = .horizontal
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 4, right: 10)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let hint = NSTextField(labelWithString: L10n.render("用邮箱登录时：把邮件里的登录链接复制下来，粘贴到上面再点「打开」。只接受 cursor.com / cursor.sh / WorkOS 等登录地址。"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        let hintRow = NSStackView(views: [hint])
        hintRow.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 6, right: 12)
        let column = NSStackView(views: [bar, hintRow, web])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        for v in [bar, hintRow, web] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        web.setContentHuggingPriority(.defaultLow, for: .vertical)
        web.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addressField = field
        hintLabel = hint
        return column
    }

    /// Menu-bar-only app has no Edit menu, so ⌘V / ⌘C would not work in the text field or the page.
    static func installEditMenu() {
        let main = NSApp.mainMenu ?? NSMenu()
        if main.items.contains(where: { $0.submenu?.title == L10n.render("编辑") }) { return }
        if main.items.isEmpty { main.addItem(NSMenuItem(title: "QuotaTurtles", action: nil, keyEquivalent: "")) }
        let edit = NSMenu(title: L10n.render("编辑"))
        edit.addItem(withTitle: L10n.render("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(.separator())
        edit.addItem(withTitle: L10n.render("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L10n.render("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L10n.render("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L10n.render("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem(title: L10n.render("编辑"), action: nil, keyEquivalent: "")
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }

    @objc private func goBack() {
        if webView?.canGoBack == true { webView?.goBack() } else { webView?.load(URLRequest(url: CursorAPI.loginURL)) }
    }

    @objc private func reloadPage() { webView?.reload() }

    @objc private func pasteAndOpen() {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            hintLabel?.stringValue = L10n.render("剪贴板里没有文字。请先复制邮件里的登录链接。")
            return
        }
        addressField?.stringValue = text.trimmingCharacters(in: .whitespacesAndNewlines)
        openTyped()
    }

    @objc private func openTyped() {
        guard let text = addressField?.stringValue, !text.isEmpty else { return }
        guard let url = Self.allowedURL(text) else {
            hintLabel?.stringValue = L10n.render("这个地址不是 Cursor 的登录链接（需要 https，且是 cursor.com / cursor.sh / WorkOS 等）。")
            hintLabel?.textColor = .systemRed
            return
        }
        hintLabel?.stringValue = L10n.render("正在打开登录链接…登录成功后窗口会自动关闭。")
        hintLabel?.textColor = .secondaryLabelColor
        webView?.load(URLRequest(url: url))
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in self.checkCookies() }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            if let field = self.addressField, field.currentEditor() == nil, let url = webView.url {
                field.stringValue = url.absoluteString
            }
            self.checkCookies()
        }
    }

    private func checkCookies() {
        guard !checking, let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
        store.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self else { return }
                let session = cookies.filter { cookie in
                    let domain = cookie.domain.lowercased()
                    return (domain.hasSuffix("cursor.com") || domain.hasSuffix("cursor.sh"))
                        && CursorAPI.sessionCookieNames.contains(cookie.name)
                        && (cookie.expiresDate.map { $0 > Date() } ?? true)
                }
                guard !session.isEmpty else { return }
                let header = session.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                guard header != self.lastTried, !self.checking else { return }
                self.checking = true
                self.lastTried = header
                let email = await self.onCookie?(header)
                self.checking = false
                if let email {
                    self.window?.title = email.isEmpty ? L10n.render("已登录 Cursor ✓") : L10n.render("已登录 Cursor：\(email) ✓")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.close() }
                }
            }
        }
    }

    func close() {
        poll?.invalidate()
        poll = nil
        webView?.configuration.websiteDataStore.httpCookieStore.remove(self)
        window?.orderOut(nil)
        window = nil
        webView = nil
        lastTried = ""
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor in
            self.poll?.invalidate()
            self.poll = nil
            self.window = nil
            self.webView = nil
            self.lastTried = ""
        }
    }
}
#endif
