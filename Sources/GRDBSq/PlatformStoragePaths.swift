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

/// Why there is no place for a database.
public enum StoragePathError: Error, Equatable, CustomStringConvertible {
    case missingEnvironmentVariable(String)
    /// Android, and nobody has said where the app's database folder is.
    case noAndroidDatabaseDirectory

    public var description: String {
        switch self {
        case .missingEnvironmentVariable(let name): return "The environment variable \(name) is not set"
        case .noAndroidDatabaseDirectory:
            return "No Android database folder. SwiftMultiplatform's Android host sets it when a ComposeView starts; "
                + "code that runs before that, or without one, passes androidDatabaseDir (Context.getDatabasePath)"
        }
    }
}

/// Cross-platform resolution of database file locations:
/// Apple (Application Support), Android (the app's database folder),
/// Linux (XDG data/state dirs), Windows (`%LOCALAPPDATA%`).
public enum PlatformStoragePaths {
    /// Android's folder: `supplied` if given, else what SwiftMultiplatform's host put in the environment. Caches go to the
    /// folder that is left out of backups. Never a temporary folder, which the system empties.
    static func androidDirectory(supplied: String?, environment: [String: String], role: DatabaseRole) throws -> String {
        if let supplied { return supplied }
        if role == .cache, let directory = environment["COMPOSE_NOBACKUP_DIR"], !directory.isEmpty { return directory }
        if let directory = environment["COMPOSE_DATABASE_DIR"], !directory.isEmpty { return directory }
        throw StoragePathError.noAndroidDatabaseDirectory
    }

    /// Linux: XDG_DATA_HOME, or XDG_STATE_HOME for index and Rex Terminal state. As the XDG rules say, a value that is
    /// not an absolute path counts as unset.
    static func xdgDirectory(appName: String, environment: [String: String], home: String, state: Bool) -> String {
        let key = state ? "XDG_STATE_HOME" : "XDG_DATA_HOME"
        let set = environment[key].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let root = set ?? home + (state ? "/.local/state" : "/.local/share")
        return root + "/" + appName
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
        let path = try androidDirectory(supplied: androidDatabaseDir?.path, environment: ProcessInfo.processInfo.environment, role: role)
        directory = URL(fileURLWithPath: path, isDirectory: true)
        #elseif os(Windows)
        guard let localAppData = ProcessInfo.processInfo.environment["LOCALAPPDATA"] else {
            throw StoragePathError.missingEnvironmentVariable("LOCALAPPDATA")
        }
        directory = URL(fileURLWithPath: localAppData, isDirectory: true)
            .appendingPathComponent(appName, isDirectory: true)
        #else
        #if canImport(Darwin)
        // Apple TV lets an app write to its caches only, and may empty them while the app is not running.
        #if os(tvOS)
        let folder = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let folder = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        let base = try FileManager.default.url(
            for: folder,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        directory = base.appendingPathComponent(appName, isDirectory: true)
        #else
        let path = xdgDirectory(appName: appName, environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory(),
                                state: role == .index || isRexTerminal)
        directory = URL(fileURLWithPath: path, isDirectory: true)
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
