import Foundation

/// Where the client keeps who this device is and what it has not sent yet. A few short strings and one JSON list.
public protocol VeduloStorage: AnyObject {
    func get(_ key: String) -> String?
    func set(_ key: String, _ value: String)
    func remove(_ key: String)
}

/// One small file per key, in Application Support. Kept on the device only: it is left out of backups, so a restored phone
/// does not resend another phone's queue.
public final class VeduloFileStorage: VeduloStorage {
    private let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = base.appendingPathComponent("vedulo", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        var dir = self.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    private func file(_ key: String) -> URL { directory.appendingPathComponent(key) }

    public func get(_ key: String) -> String? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ key: String, _ value: String) {
        try? Data(value.utf8).write(to: file(key), options: .atomic)
    }

    public func remove(_ key: String) {
        try? FileManager.default.removeItem(at: file(key))
    }
}

/// Keeps nothing past the process. For tests and previews.
public final class VeduloMemoryStorage: VeduloStorage {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    public func set(_ key: String, _ value: String) { lock.lock(); values[key] = value; lock.unlock() }
    public func remove(_ key: String) { lock.lock(); values[key] = nil; lock.unlock() }
}
