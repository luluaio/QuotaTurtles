#if canImport(AppKit)
import AppKit
import CryptoKit
import Foundation
import Network
import QuotaTurtlesCore

struct LoginError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
}

enum AntigravityLogin {
    static func signIn(client: OAuthClient, transport: any HTTPTransport, now: Date) async throws -> AntigravityCredential {
        let server = LoopbackHTTPServer()
        let port = try await server.start()
        let verifier = randomVerifier()
        let challenge = codeChallenge(verifier)
        let state = randomVerifier().prefix(24).description
        let redirect = "http://127.0.0.1:\(port)/callback"
        guard let url = GoogleOAuth.authorizationURL(clientID: client.clientID, redirect: redirect, state: state, challenge: challenge) else {
            server.stop()
            throw LoginError(message: "无法生成 Google 登录地址。")
        }
        NSWorkspace.shared.open(url)
        let callback = await server.waitForCallback(timeout: 180)
        server.stop()
        switch callback {
        case .none:
            throw LoginError(message: "登录超时或窗口已关闭。请再试一次。")
        case .denied:
            throw LoginError(message: "已取消登录。")
        case .mismatch:
            throw LoginError(message: "登录校验失败，请重试。")
        case .code(let code, let returnedState):
            guard returnedState == state else { throw LoginError(message: "登录校验失败，请重试。") }
            return try await exchange(code: code, verifier: verifier, redirect: redirect, client: client, transport: transport, now: now)
        }
    }

    private static func exchange(
        code: String,
        verifier: String,
        redirect: String,
        client: OAuthClient,
        transport: any HTTPTransport,
        now: Date
    ) async throws -> AntigravityCredential {
        let request = HTTPRequest(
            url: CloudCode.tokenURL,
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
            body: GoogleOAuth.tokenForm(
                clientID: client.clientID,
                clientSecret: client.clientSecret,
                code: code,
                redirect: redirect,
                verifier: verifier
            ),
            timeout: 20
        )
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            throw LoginError(message: Redaction.describeError(error))
        }
        guard let parsed = GoogleOAuth.parseTokenResponse(
            response.body,
            fallbackRefresh: "",
            clientID: client.clientID,
            clientSecret: client.clientSecret,
            now: now
        ) else {
            let body = response.jsonObject
            let detail = Self.jsonString(body?["error_description"])
                ?? Self.jsonString(body?["error"])
                ?? "HTTP \(response.statusCode)"
            throw LoginError(message: "换取登录令牌失败：\(Redaction.scrub(detail))。如果提示 redirect_uri 不匹配，请确认这个 OAuth 客户端允许 http://127.0.0.1 回调。")
        }
        var email = parsed.idToken.flatMap { JWT.email(from: $0) }
        if email == nil {
            let info = HTTPRequest(
                url: CloudCode.userInfoURL,
                headers: ["Authorization": "Bearer \(parsed.access)", "Accept": "application/json"],
                timeout: 20
            )
            if let profile = try? await transport.send(info), let address = Self.jsonString(profile.jsonObject?["email"]) {
                email = address
            }
        }
        guard let email, email.contains("@") else {
            throw LoginError(message: "登录成功，但没有拿到 Google 邮箱。")
        }
        guard !parsed.refresh.isEmpty else {
            throw LoginError(message: "Google 没有返回 refresh token。请再试一次，并在授权页同意离线访问。")
        }
        return AntigravityCredential(
            email: email,
            accessToken: parsed.access,
            refreshToken: parsed.refresh,
            expiresAt: parsed.expires,
            clientID: client.clientID,
            clientSecret: client.clientSecret
        )
    }

    private static func jsonString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func randomVerifier() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var generator = SystemRandomNumberGenerator()
        return String((0..<64).map { _ in alphabet[Int(generator.next(upperBound: UInt64(alphabet.count)))] })
    }

    private static func codeChallenge(_ verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private enum OAuthCallback {
    case code(String, String?)
    case denied
    case mismatch
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private final class LoopbackHTTPServer: @unchecked Sendable {
    private var listener: NWListener?
    private var resume: ((OAuthCallback?) -> Void)?

    func start() async throws -> UInt16 {
        let listener = try NWListener(using: .tcp, on: 0)
        self.listener = listener
        let gate = OnceFlag()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard gate.claim() else { return }
                    let port = listener.port?.rawValue ?? 0
                    if port == 0 {
                        continuation.resume(throwing: LoginError(message: "没有拿到本地登录端口。"))
                    } else {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    guard gate.claim() else { return }
                    continuation.resume(throwing: LoginError(message: "无法打开本地登录端口：\(error.localizedDescription)"))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: .main)
        }
    }

    func waitForCallback(timeout: TimeInterval) async -> OAuthCallback? {
        await withCheckedContinuation { continuation in
            let gate = OnceFlag()
            resume = { value in
                guard gate.claim() else { return }
                continuation.resume(returning: value)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(nil)
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func finish(_ value: OAuthCallback?) {
        let callback = resume
        resume = nil
        callback?(value)
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, _ in
            var next = buffer
            if let data { next.append(data) }
            if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = Data(next[..<headerEnd.lowerBound])
                let text = String(data: head, encoding: .utf8) ?? ""
                let callback = Self.parse(text)
                let page = Self.page(for: callback)
                connection.send(content: page, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                if let callback {
                    self?.finish(callback)
                }
                return
            }
            if isComplete || next.count > 65_536 {
                connection.cancel()
                return
            }
            self?.receive(connection, buffer: next)
        }
    }

    private static func parse(_ head: String) -> OAuthCallback? {
        guard let line = head.split(separator: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let raw = String(parts[1])
        guard let components = URLComponents(string: "http://127.0.0.1" + raw) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        if value("error") != nil { return .denied }
        guard let code = value("code") else { return nil }
        return .code(code, value("state"))
    }

    private static func page(for callback: OAuthCallback?) -> Data {
        let ok = if case .code = callback { true } else { false }
        let text = ok ? "登录完成，可以回到 QuotaTurtles。" : "没有拿到授权码。可以关掉这个页面再试一次。"
        let html = """
        HTTP/1.1 200 OK\r
        Content-Type: text/html; charset=utf-8\r
        Connection: close\r
        \r
        <!doctype html><meta charset="utf-8"><title>QuotaTurtles</title>
        <body style="font-family:-apple-system;padding:48px"><h2>\(text)</h2></body>
        """
        return Data(html.utf8)
    }
}

enum OAuthClientFinder {
    static func scanDefaultLocations() -> OAuthClient? {
        let home = NSHomeDirectory()
        let paths = [
            "/Applications/Antigravity.app",
            "\(home)/Applications/Antigravity.app",
            "/Applications/Gemini.app",
            "\(home)/Applications/Gemini.app",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(home)/.local/bin/agy",
        ]
        for path in paths {
            if let client = scan(URL(fileURLWithPath: path)) {
                return client
            }
        }
        return nil
    }

    static func scan(_ url: URL) -> OAuthClient? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue { return scanFile(url, maxBytes: 80_000_000) }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var checked = 0
        for case let item as URL in enumerator {
            if checked > 900 { break }
            let name = item.lastPathComponent.lowercased()
            if name.hasSuffix(".png") || name.hasSuffix(".icns") || name.hasSuffix(".car") || name.hasSuffix(".zip") {
                continue
            }
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let interesting = name.contains("language") || name.contains("agy") || name.contains("oauth") || name.hasSuffix(".js") || name.hasSuffix(".json")
            if size == 0 || size > 120_000_000 { continue }
            if size > 12_000_000 && !interesting { continue }
            checked += 1
            if let client = scanFile(item, maxBytes: interesting ? 80_000_000 : 4_000_000) {
                return client
            }
        }
        return nil
    }

    private static func scanFile(_ url: URL, maxBytes: Int) -> OAuthClient? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: maxBytes)
        return OAuthClientScanner.find(in: data)
    }
}
#endif
