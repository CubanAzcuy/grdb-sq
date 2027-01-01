# grdb-sq

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache_2.0-blue)](LICENSE)
![State: experimental](https://img.shields.io/badge/state-experimental-orange)

`.sq` files for [GRDB](https://github.com/groue/GRDB.swift): an extension that turns your SQL into typed Swift, for [Swift Multiplatform](https://github.com/CubanAzcuy/swift-multiplatform) apps, on iPhone, iPad, Mac, Apple TV, Android and Linux.
You write SQL, as with SQLDelight. The build checks it and writes the Swift. [GRDB](https://github.com/groue/GRDB.swift) runs it.

> [!WARNING]
> **Vibe coded and highly experimental.** Almost all of this code was written by AI, directed by one person. It is not ready for real products:
> expect bugs, missing parts and changes that break your code without notice.

`Media.sq`:

```sql
CREATE TABLE media_item (
    id TEXT PRIMARY KEY NOT NULL,
    title TEXT NOT NULL,
    section TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

search:
SELECT id, title FROM media_item WHERE section = :section ORDER BY updated_at DESC;
```

This gives you `MediaQueries.search(section:)` and a struct for its rows. In a screen:

```swift
@Composable
func MediaList(db: DatabasePool) {
    let rows = collectAsRetainedStateWithLifecycle(
        query: MediaQueries.search(section: "movies"),
        in: db
    )
    LazyColumn { list in
        list.items(rows.value, key: { $0.id }) { row in
            Text(row.title)
        }
    }
}
```

The screen updates when the table changes, and shows its last rows at once when you come back to it.

## Set up

```swift
.package(url: "https://github.com/CubanAzcuy/grdb-sq.git", branch: "main")
```

Add the products and the build plugin to the target that has the `.sq` files:

```swift
.target(
    name: "AppData",
    dependencies: [
        .product(name: "GRDBSq", package: "grdb-sq"),
        .product(name: "GRDBSqState", package: "grdb-sq"),
    ],
    plugins: [
        .plugin(name: "SQLCodegenPlugin", package: "grdb-sq"),
    ]
)
```

GRDB comes along by itself; you don't add its package. In files that open transactions or name GRDB's types, import it too:

```swift
import GRDB
import GRDBSq

let url = PlatformStoragePaths.databaseURL(
    appName: "MyApp",
    fileName: "media.sqlite"
)
let pool = try makeDatabasePool(at: url.path)
try MigrationRunner
    .makeMigrator(migrations: GeneratedMigrations.all)
    .migrate(pool)
try await pool.write { db in
    try MediaQueries.touch(db, id: id)
}
```

GRDB has a `Row` and a `Column` of its own, as the UI does, so this package doesn't import it for you. Keep queries out of the files with your screens.

| File | What it holds |
|---|---|
| `.sq`, `.sql` | Tables and named queries. A mistake in the SQL stops the build |
| `.sqm` | Migrations, numbered: `1.sqm`, `2.sqm` |

| Product | What it is |
|---|---|
| `GRDBSq` | Opens databases, runs queries and migrations, checks integrity |
| `GRDBSqState` | Queries as state for `@Composable` functions |
| `SQLCodegenPlugin` | Turns SQL files into Swift during the build |
| `GRDBSqExtras` | Optional: a pair of databases, a queue of changes to send to a server, a cache of what it gave |

The database is an ordinary GRDB `DatabasePool`, so everything in [GRDB's guide](https://swiftpackageindex.com/groue/GRDB.swift/documentation/grdb) works. `makeInMemoryDatabaseQueue()` is for tests.

## Platforms

- **Android** has no SQLite for apps, so this package brings SQLite 3.55.0. `swift-multiplatform android` finds the compiler flags this needs by itself.
- **Encryption** with SQLCipher is planned, not built: [docs/SQLCIPHER.md](docs/SQLCIPHER.md).

## Build and test

To work on several of these repos at once, put them side by side under their own names and set `SWIFT_MULTIPLATFORM_LOCAL` to that folder. Without it the
neighbours come from GitHub.

```
swift test
```

## Thanks

The idea of `.sq` files comes from [SQLDelight](https://github.com/sqldelight/sqldelight). [GRDB](https://github.com/groue/GRDB.swift) does the database work.

## License

[Apache License 2.0](LICENSE). SQLite, in `Sources/CSQLite`, is in the public domain. GRDB is a dependency with its own license (MIT).

Want to help? See [Contributing](CONTRIBUTING.md).
