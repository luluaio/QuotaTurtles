#if canImport(AppKit)
import Darwin
import Foundation

struct ActivityFileStamp: Equatable, Sendable {
    let modifiedAt: Date
    let byteCount: UInt64
    private let device: dev_t
    private let inode: ino_t
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    init?(_ url: URL) {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ file in
            guard let file else { return false }
            return fstatat(AT_FDCWD, file, &info, 0) == 0
        }), info.st_size >= 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        byteCount = UInt64(info.st_size)
        device = info.st_dev
        inode = info.st_ino
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        modifiedAt = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(modifiedNanoseconds) / 1e9)
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

struct ActivityFileCache<Value: Sendable>: Sendable {
    private var entries: [URL: (stamp: ActivityFileStamp, value: Value)] = [:]

    mutating func read(_ url: URL, stamp: ActivityFileStamp, load: () -> Value?) -> Value? {
        if let entry = entries[url], entry.stamp == stamp { return entry.value }
        let value = load()
        entries[url] = value.map { (stamp, $0) }
        return value
    }

    mutating func retain(_ urls: Set<URL>) {
        entries = entries.filter { urls.contains($0.key) }
    }
}
#endif
