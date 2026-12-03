import Foundation

public protocol FileSystem: Sendable {
    func homeDirectory() -> URL
    func exists(_ url: URL) -> Bool
    func isDirectory(_ url: URL) -> Bool
    func isExecutable(_ url: URL) -> Bool
    func read(_ url: URL) throws -> Data
    func list(_ url: URL) throws -> [URL]
    func write(_ data: Data, to url: URL) throws
    func createDirectory(_ url: URL) throws
    func setPOSIXPermissions(_ url: URL, _ mode: Int) throws
    func posixPermissions(_ url: URL) -> Int?
}

public struct LocalFileSystem: FileSystem {
    public var home: URL

    public init(home: URL? = nil) {
        self.home = home ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    public func homeDirectory() -> URL { home }

    public func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    public func isExecutable(_ url: URL) -> Bool {
        guard !isDirectory(url), exists(url) else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    public func read(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    public func list(_ url: URL) throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        return names.map { url.appendingPathComponent($0) }
    }

    public func write(_ data: Data, to url: URL) throws {
        try createDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
    }

    public func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func setPOSIXPermissions(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
    }

    public func posixPermissions(_ url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }
}

public enum ExecutableFinder {
    public static func find(name: String, extraDirectories: [String], path: String, files: any FileSystem) -> URL? {
        if name.contains("/") {
            let url = URL(fileURLWithPath: name)
            if files.isExecutable(url) { return url }
            return nil
        }
        var directories = extraDirectories
        directories.append(contentsOf: path.split(separator: ":").map(String.init))
        for directory in directories where !directory.isEmpty {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            if files.isExecutable(url) { return url }
        }
        return nil
    }
}

public func discoverHomes(
    files: any FileSystem,
    namePrefix: String,
    markerFile: String,
    extras: [String]
) -> [URL] {
    let home = files.homeDirectory()
    var found: [URL] = []
    var seen = Set<String>()

    func consider(_ directory: URL) {
        let key = directory.standardizedFileURL.path
        guard !seen.contains(key) else { return }
        let marker = directory.appendingPathComponent(markerFile)
        guard files.exists(marker), !files.isDirectory(marker) else { return }
        seen.insert(key)
        found.append(directory.standardizedFileURL)
    }

    if let children = try? files.list(home) {
        for child in children where child.lastPathComponent.hasPrefix(namePrefix) && files.isDirectory(child) {
            consider(child)
        }
    }
    for extra in extras {
        let directory = expandHomePath(extra, home: home)
        consider(directory)
    }
    return found
}
