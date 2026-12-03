import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct CommandResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var stdoutText: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }
}

public protocol CommandRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        workingDirectory: URL?
    ) async -> CommandResult
}

public struct ProcessCommandRunner: CommandRunning {
    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        workingDirectory: URL?
    ) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.runBlocking(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    timeout: timeout,
                    workingDirectory: workingDirectory
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runBlocking(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        workingDirectory: URL?
    ) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment {
            env[key] = value
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let accumulator = PipeAccumulator()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { accumulator.appendOut(chunk) }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { accumulator.appendErr(chunk) }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let message = Redaction.scrub(error.localizedDescription)
            return CommandResult(exitCode: 127, stdout: Data(), stderr: Data(message.utf8), timedOut: false)
        }

        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            let killDeadline = Date().addingTimeInterval(0.4)
            while process.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let restOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let restErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        accumulator.appendOut(restOut)
        accumulator.appendErr(restErr)
        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: accumulator.stdout,
            stderr: accumulator.stderr,
            timedOut: timedOut
        )
    }
}

private final class PipeAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func appendOut(_ data: Data) {
        lock.lock()
        out.append(data)
        lock.unlock()
    }

    func appendErr(_ data: Data) {
        lock.lock()
        err.append(data)
        lock.unlock()
    }

    var stdout: Data {
        lock.lock()
        defer { lock.unlock() }
        return out
    }

    var stderr: Data {
        lock.lock()
        defer { lock.unlock() }
        return err
    }
}

public func parseProcessList(_ text: String) -> [LanguageServerEndpoint] {
    var found: [LanguageServerEndpoint] = []
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = String(raw).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        let lower = line.lowercased()
        let kind: String?
        if lower.contains("language_server") || lower.contains("language-server") {
            if lower.contains("antigravity-ide") || lower.contains("antigravity_ide") {
                kind = "ide"
            } else if lower.contains("antigravity") {
                kind = "app"
            } else {
                kind = nil
            }
        } else if lower.contains("antigravity-cli") || lower.contains("antigravity_cli") || containsBinary(lower, named: "agy") {
            kind = "cli"
        } else {
            kind = nil
        }
        guard let kind else { continue }
        let pid = firstInteger(line) ?? 0
        found.append(
            LanguageServerEndpoint(
                pid: pid,
                csrf: flag(line, name: "--csrf_token"),
                httpPort: flag(line, name: "--extension_server_port").flatMap(Int.init),
                kind: kind
            )
        )
    }
    return found
}

public struct LanguageServerEndpoint: Equatable, Sendable {
    public var pid: Int
    public var csrf: String?
    public var httpPort: Int?
    public var kind: String

    public init(pid: Int, csrf: String?, httpPort: Int?, kind: String) {
        self.pid = pid
        self.csrf = csrf
        self.httpPort = httpPort
        self.kind = kind
    }
}

public func parseLsofListenPorts(_ text: String) -> [Int] {
    var ports: [Int] = []
    let pattern = ":(\\d+)\\s+\\(LISTEN\\)"
    guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    expression.enumerateMatches(in: text, range: range) { match, _, _ in
        guard let match, match.numberOfRanges > 1, let portRange = Range(match.range(at: 1), in: text) else { return }
        if let port = Int(text[portRange]) {
            ports.append(port)
        }
    }
    return Array(Set(ports)).sorted()
}

private func containsBinary(_ lowercasedLine: String, named name: String) -> Bool {
    lowercasedLine.contains("/\(name)") || lowercasedLine.contains(" \(name) ") || lowercasedLine.hasSuffix(" \(name)") || lowercasedLine == name
}

private func firstInteger(_ line: String) -> Int? {
    let token = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    return Int(token)
}

private func flag(_ line: String, name: String) -> String? {
    let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let index = parts.firstIndex(of: name), index + 1 < parts.count else { return nil }
    let value = parts[index + 1]
    if value.hasPrefix("-") { return nil }
    return value
}

public struct OAuthClient: Equatable, Sendable {
    public var clientID: String
    public var clientSecret: String

    public init(clientID: String, clientSecret: String) {
        self.clientID = clientID
        self.clientSecret = clientSecret
    }
}

extension OAuthClient: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "OAuthClient(id: \(clientID), secret: [redacted])" }
    public var debugDescription: String { description }
}

public enum OAuthClientScanner {
    public static func fromEnvironment(_ environment: [String: String]) -> OAuthClient? {
        let id = environment["ANTIGRAVITY_OAUTH_CLIENT_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let secret = environment["ANTIGRAVITY_OAUTH_CLIENT_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !id.isEmpty, !secret.isEmpty else { return nil }
        return OAuthClient(clientID: id, clientSecret: secret)
    }

    public static func find(in data: Data) -> OAuthClient? {
        let text = String(decoding: data, as: UTF8.self)
        let ids = ranges(in: text, pattern: "[0-9]{6,}-[A-Za-z0-9_-]{10,}\\.apps\\.googleusercontent\\.com")
        let secrets = ranges(in: text, pattern: "GOCSPX-[A-Za-z0-9_-]{16,}")
        var best: (distance: Int, id: String, secret: String)?
        for id in ids {
            for secret in secrets {
                let distance = abs(id.location - secret.location)
                if distance > 8192 { continue }
                if best == nil || distance < best!.distance {
                    best = (distance, id.value, secret.value)
                }
            }
        }
        guard let best else { return nil }
        return OAuthClient(clientID: best.id, clientSecret: best.secret)
    }

    private struct Hit {
        var location: Int
        var value: String
    }

    private static func ranges(in text: String, pattern: String) -> [Hit] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: text) else { return nil }
            return Hit(location: match.range.location, value: String(text[swiftRange]))
        }
    }
}
