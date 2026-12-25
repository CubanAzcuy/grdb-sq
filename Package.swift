// swift-tools-version:6.1
import PackageDescription

// The neighbours come from GitHub, or from the folder SWIFT_MULTIPLATFORM_LOCAL, where each has its repo's name.
func library(_ repo: String) -> Package.Dependency {
    Context.environment["SWIFT_MULTIPLATFORM_LOCAL"].map { .package(path: "\($0)/\(repo)") } ?? .package(url: "https://github.com/CubanAzcuy/\(repo).git", branch: "main")
}

let androidLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-z", "-Xlinker", "max-page-size=16384"], .when(platforms: [.android])),
]

let package = Package(
    name: "grdb-sq",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "GRDBSq", targets: ["GRDBSq"]),
        .library(name: "GRDBSqState", targets: ["GRDBSqState"]),
        .library(name: "GRDBSqExtras", targets: ["GRDBSqExtras"]),
        .library(name: "SQLCodegenCore", targets: ["SQLCodegenCore"]),
        .executable(name: "SQLCodegenTool", targets: ["SQLCodegenTool"]),
        .plugin(name: "SQLCodegenPlugin", targets: ["SQLCodegenPlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.10.0"),
        library("swift-multiplatform"),
    ],
    targets: [
        // SQLite itself, for Android only (see Sources/CSQLite/LICENSE.md). With Android/compose-android.flags.
        .target(
            name: "CSQLite",
            exclude: ["LICENSE.md", "sqlite"],
            cSettings: [
                .define("SQLITE_ENABLE_FTS5"),
                .define("SQLITE_ENABLE_SNAPSHOT"),
                .define("SQLITE_ENABLE_COLUMN_METADATA"),
                .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
                .define("SQLITE_DEFAULT_WAL_SYNCHRONOUS", to: "1"),
            ]
        ),
        // C shim exposing sqlite3_table_column_metadata and standard sqlite3 APIs to host codegen.
        .target(
            name: "CSQLiteMetadata",
            dependencies: [.product(name: "GRDBSQLite", package: "GRDB.swift")],
            path: "Sources/CSQLiteMetadata",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // Opens a GRDB pool with good settings in the platform's folder; the typed queries; the .sqm migrations.
        .target(
            name: "GRDBSq",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .target(name: "CSQLite", condition: .when(platforms: [.android])),
            ],
            linkerSettings: androidLinkerSettings
        ),
        // SwiftMultiplatformRuntime reactive bridge: Lifecycle.repeatOnLifecycle, LocalDatabaseReader/Writer,
        // collectAsRetainedStateWithLifecycle (GRDB ValueObservation + retain + Lifecycle).
        .target(
            name: "GRDBSqState",
            dependencies: [
                "GRDBSq",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
            ],
            linkerSettings: androidLinkerSettings
        ),
        // Optional: a pair of databases (what is kept, what can be loaded again), a queue of changes to send, a cache of what a server gave.
        .target(
            name: "GRDBSqExtras",
            dependencies: [
                "GRDBSq",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
            ],
            linkerSettings: androidLinkerSettings
        ),
        // Host SQLite-backed .sq/.sqm parser, sqlite3_prepare_v2 validator, metadata inspector, Swift codegen.
        .target(
            name: "SQLCodegenCore",
            dependencies: ["CSQLiteMetadata"]
        ),
        // CLI executable invoked by SQLCodegenPlugin at build time.
        .executableTarget(
            name: "SQLCodegenTool",
            dependencies: ["SQLCodegenCore"]
        ),
        // SwiftPM Build Tool Plugin scanning target .sq / .sqm files and generating typed Swift queries.
        .plugin(
            name: "SQLCodegenPlugin",
            capability: .buildTool(),
            dependencies: ["SQLCodegenTool"]
        ),
        .testTarget(
            name: "SQLCodegenPluginTests",
            dependencies: ["GRDBSq", .product(name: "GRDB", package: "GRDB.swift")],
            plugins: ["SQLCodegenPlugin"]
        ),
        .testTarget(
            name: "GRDBSqTests",
            dependencies: [
                "GRDBSq",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "GRDBSqExtrasTests",
            dependencies: ["GRDBSqExtras", "GRDBSq", .product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "SQLCodegenTests",
            dependencies: [
                "SQLCodegenCore",
                "GRDBSq",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "GRDBSqStateTests",
            dependencies: [
                "GRDBSqState",
                "GRDBSq",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
