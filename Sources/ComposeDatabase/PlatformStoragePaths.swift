import Foundation

/// The durability role of a database file, used to pick its storage location.
public enum DatabaseRole: String, Sendable {
    /// Durable user data (`user.sqlite`).
    case user
    /// Rebuildable cache data (`cache.sqlite`), excluded from cloud backups.
    case cache
    /// Search index state (`index.sqlite`), synced state on Apple, state dir elsewhere.
    case index
}

/// Cross-platform resolution of database file locations:
/// Apple (Application Support), Android (supplied dir or temp fallback),
/// Linux (XDG data/state dirs), Windows (`%LOCALAPPDATA%`).
public enum PlatformStoragePaths {
    enum StoragePathError: Error {
        case missingEnvironmentVariable(String)
    }

    /// Resolves and creates (if needed) the directory for `appName`, returning
    /// the URL of `<directory>/<fileName>`.
    public static func databaseURL(
        appName: String,
        fileName: String,
        role: DatabaseRole = .user,
        androidDatabaseDir: URL? = nil,
        isRexTerminal: Bool = false
    ) throws -> URL {
        let directory: URL

        #if os(Android)
        if let androidDatabaseDir {
            directory = androidDatabaseDir
        } else {
            directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent(appName, isDirectory: true)
        }
        #elseif os(Windows)
        guard let localAppData = ProcessInfo.processInfo.environment["LOCALAPPDATA"] else {
            throw StoragePathError.missingEnvironmentVariable("LOCALAPPDATA")
        }
        directory = URL(fileURLWithPath: localAppData, isDirectory: true)
            .appendingPathComponent(appName, isDirectory: true)
        #else
        #if canImport(Darwin)
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        directory = applicationSupport.appendingPathComponent(appName, isDirectory: true)
        #else
        // Linux: XDG_DATA_HOME (or XDG_STATE_HOME for index / Rex Terminal state).
        let environment = ProcessInfo.processInfo.environment
        let useStateDirectory = (role == .index) || isRexTerminal
        let xdgKey = useStateDirectory ? "XDG_STATE_HOME" : "XDG_DATA_HOME"
        let homeFallback = useStateDirectory ? ".local/state" : ".local/share"
        let root = environment[xdgKey]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(homeFallback)
        directory = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent(appName, isDirectory: true)
        #endif
        #endif

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileURL = directory.appendingPathComponent(fileName, isDirectory: false)

        #if canImport(Darwin)
        if role == .cache {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            var backupExcludedURL = fileURL
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? backupExcludedURL.setResourceValues(resourceValues)
        }
        #endif

        return fileURL
    }
}
