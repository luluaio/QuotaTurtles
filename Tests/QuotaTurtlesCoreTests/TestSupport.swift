import Foundation
import XCTest
@testable import QuotaTurtlesCore

func makeJWT(_ payload: [String: Any]) -> String {
    func b64(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let header = b64(Data(#"{"alg":"none","typ":"JWT"}"#.utf8))
    let body = b64(try! JSONSerialization.data(withJSONObject: payload))
    return "\(header).\(body).sig"
}

func jsonData(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

func httpJSON(_ object: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: jsonData(object))
}

final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    var handler: (HTTPRequest) throws -> HTTPResponse
    private let lock = NSLock()
    private var recorded: [HTTPRequest] = []

    init(handler: @escaping (HTTPRequest) throws -> HTTPResponse = { _ in
        HTTPResponse(statusCode: 500, headers: [:], body: Data())
    }) {
        self.handler = handler
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return try handler(request)
    }
}

final class ScriptedCommands: CommandRunning, @unchecked Sendable {
    var handler: (String, [String]) -> CommandResult

    init(handler: @escaping (String, [String]) -> CommandResult = { _, _ in
        CommandResult(exitCode: 127, stdout: Data(), stderr: Data("missing".utf8), timedOut: false)
    }) {
        self.handler = handler
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        workingDirectory: URL?
    ) async -> CommandResult {
        handler(executable, arguments)
    }
}

func tempFiles() throws -> LocalFileSystem {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("quotaturtles-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return LocalFileSystem(home: url)
}

func context(
    files: any FileSystem,
    transport: ScriptedTransport = ScriptedTransport(),
    commands: ScriptedCommands = ScriptedCommands(),
    config: AppConfig = .default,
    secrets: Secrets = .empty,
    now: Date = Date(timeIntervalSince1970: 1_764_000_000)
) -> ProviderContext {
    ProviderContext(
        config: config,
        secrets: secrets,
        transport: transport,
        files: files,
        commands: commands,
        now: now,
        environment: ["PATH": "/usr/bin"],
        sleeper: ImmediateSleeper()
    )
}

func writeFile(_ files: LocalFileSystem, _ relative: String, _ data: Data) throws {
    let url = files.homeDirectory().appendingPathComponent(relative)
    try files.write(data, to: url)
}
