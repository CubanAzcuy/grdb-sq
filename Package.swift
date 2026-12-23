// swift-tools-version:6.1
import PackageDescription

let androidLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Wl,-z,max-page-size=16384"], .when(platforms: [.android])),
]

let package = Package(
    name: "ComposeDatabase",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "ComposeDatabase", targets: ["ComposeDatabase"]),
        .library(name: "ComposeDatabaseCompose", targets: ["ComposeDatabaseCompose"]),
        .library(name: "SQLCodegenCore", targets: ["SQLCodegenCore"]),
        .executable(name: "SQLCodegenTool", targets: ["SQLCodegenTool"]),
        .plugin(name: "SQLCodegenPlugin", targets: ["SQLCodegenPlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.10.0"),
        .package(path: "../MetalCompose/MetalCompose"),
    ],
    targets: [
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
            name: "ComposeDatabase",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            linkerSettings: androidLinkerSettings
        ),
        // MetalComposeRuntime reactive bridge: Lifecycle.repeatOnLifecycle, LocalDatabaseReader/Writer,
        // collectAsRetainedStateWithLifecycle (GRDB ValueObservation + retain + Lifecycle).
        .target(
            name: "ComposeDatabaseCompose",
            dependencies: [
                "ComposeDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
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
            name: "ComposeDatabaseTests",
            dependencies: [
                "ComposeDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "SQLCodegenTests",
            dependencies: [
                "SQLCodegenCore",
                "ComposeDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "ComposeDatabaseComposeTests",
            dependencies: [
                "ComposeDatabaseCompose",
                "ComposeDatabase",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "MetalComposeRuntime", package: "MetalCompose"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
