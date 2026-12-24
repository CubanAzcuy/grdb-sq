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
    name: "SwiftMultiplatformDatabase",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "SwiftMultiplatformDatabase", targets: ["SwiftMultiplatformDatabase"]),
        .library(name: "SwiftMultiplatformDatabaseUI", targets: ["SwiftMultiplatformDatabaseUI"]),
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
        // Core runtime: GRDB DatabasePool factory, WAL/PRAGMA tuning, platform storage paths,
        // typed SQLQuery/SQLWrite, .sqm DatabaseMigrator runner, memory pressure, SyncOutbox, EntityCache.
        .target(
            name: "SwiftMultiplatformDatabase",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .target(name: "CSQLite", condition: .when(platforms: [.android])),
            ],
            linkerSettings: androidLinkerSettings
        ),
        // SwiftMultiplatformRuntime reactive bridge: Lifecycle.repeatOnLifecycle, LocalDatabaseReader/Writer,
        // collectAsRetainedStateWithLifecycle (GRDB ValueObservation + retain + Lifecycle).
        .target(
            name: "SwiftMultiplatformDatabaseUI",
            dependencies: [
                "SwiftMultiplatformDatabase",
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
            name: "SwiftMultiplatformDatabaseTests",
            dependencies: [
                "SwiftMultiplatformDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "SQLCodegenTests",
            dependencies: [
                "SQLCodegenCore",
                "SwiftMultiplatformDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "SwiftMultiplatformDatabaseUITests",
            dependencies: [
                "SwiftMultiplatformDatabaseUI",
                "SwiftMultiplatformDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftMultiplatformRuntime", package: "swift-multiplatform"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
