import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable, Equatable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval

    public init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 20
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

extension HTTPRequest: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        let safe = headers.keys.sorted().map { key in
            "\(key): \(Redaction.headerValue(name: key, value: headers[key] ?? ""))"
        }
        return "\(method) \(url.absoluteString) [\(safe.joined(separator: ", "))]"
    }

    public var debugDescription: String { description }
}

public struct HTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in headers where key.lowercased() == target {
            return value
        }
        return nil
    }

    public var retryAfterSeconds: TimeInterval? {
        guard let raw = header("Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds >= 0 { return seconds }
        return nil
    }

    public var jsonObject: [String: Any]? {
        JSONValue.object(from: body)
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public protocol Sleeping: Sendable {
    func sleep(seconds: Double) async
}

public struct TaskSleeper: Sleeping {
    public init() {}
    public func sleep(seconds: Double) async {
        let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }
}

public struct ImmediateSleeper: Sleeping {
    public init() {}
    public func sleep(seconds: Double) async {}
}

public func performHTTP(
    _ request: HTTPRequest,
    transport: any HTTPTransport,
    sleeper: any Sleeping,
    maxAttempts: Int = 4
) async throws -> HTTPResponse {
    var attempt = 0
    let attempts = max(1, maxAttempts)
    while true {
        let response = try await transport.send(request)
        if response.statusCode != 429 || attempt >= attempts - 1 {
            return response
        }
        let delay = RetryPolicy.delay(attempt: attempt, retryAfter: response.retryAfterSeconds)
        await sleeper.sleep(seconds: delay)
        attempt += 1
    }
}

public func jsonBody(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
}

public func formBody(_ items: [(String, String)]) -> Data {
    let encoded = items.map { key, value in
        "\(formEscape(key))=\(formEscape(value))"
    }.joined(separator: "&")
    return Data(encoded.utf8)
}

public func formEscape(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
}

public struct ProviderContext: Sendable {
    public var config: AppConfig
    public var secrets: Secrets
    public var transport: any HTTPTransport
    public var files: any FileSystem
    public var commands: any CommandRunning
    public var now: Date
    public var environment: [String: String]
    public var sleeper: any Sleeping

    public init(
        config: AppConfig,
        secrets: Secrets,
        transport: any HTTPTransport,
        files: any FileSystem,
        commands: any CommandRunning,
        now: Date,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sleeper: any Sleeping = TaskSleeper()
    ) {
        self.config = config
        self.secrets = secrets
        self.transport = transport
        self.files = files
        self.commands = commands
        self.now = now
        self.environment = environment
        self.sleeper = sleeper
    }
}

public final class URLSessionHTTPTransport: NSObject, HTTPTransport, URLSessionDelegate, @unchecked Sendable {
    public let proxy: ProxyConfig?
    private let proxied: URLSession
    private let direct: URLSession

    public init(proxy: ProxyConfig?) {
        self.proxy = proxy
        let delegate = SessionBridge()
        self.direct = URLSession(configuration: Self.configuration(proxy: nil), delegate: delegate, delegateQueue: nil)
        self.proxied = URLSession(configuration: Self.configuration(proxy: proxy), delegate: delegate, delegateQueue: nil)
        super.init()
        delegate.owner = self
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let session = Self.usesProxy(request.url, proxy: proxy) ? proxied : direct
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.data(for: urlRequest)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        if let http {
            for (key, value) in http.allHeaderFields {
                headers[String(describing: key)] = String(describing: value)
            }
        }
        return HTTPResponse(statusCode: http?.statusCode ?? -1, headers: headers, body: data)
    }

    static func usesProxy(_ url: URL, proxy: ProxyConfig?) -> Bool {
        guard proxy != nil, let host = url.host else { return false }
        return !ProxyConfig.bypassesProxy(host: host)
    }

    private static func configuration(proxy: ProxyConfig?) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        if let proxy {
            config.connectionProxyDictionary = proxy.sessionDictionary
        }
        return config
    }
}

private final class SessionBridge: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    weak var owner: URLSessionHTTPTransport?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalHost = task.originalRequest?.url?.host?.lowercased(),
              let nextHost = request.url?.host?.lowercased(),
              originalHost == nextHost
        else {
            var cleaned = request
            cleaned.setValue(nil, forHTTPHeaderField: "Authorization")
            cleaned.setValue(nil, forHTTPHeaderField: "ChatGPT-Account-Id")
            completionHandler(cleaned)
            return
        }
        completionHandler(request)
    }

#if os(macOS)
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host.lowercased()
        if ProxyConfig.bypassesProxy(host: host), let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
#endif
}
