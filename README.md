# ComposeDatabase

A typed SQLite database for [Swift Multiplatform](https://github.com/CubanAzcuy/swift-multiplatform) apps, on iPhone, iPad, Mac, Apple TV, Android and Linux.
You write SQL, as with SQLDelight. The build checks it and writes the Swift. [GRDB](https://github.com/groue/GRDB.swift) runs it.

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
func MediaList(db: AppDatabase) {
    let rows = collectAsRetainedStateWithLifecycle(query: MediaQueries.search(section: "movies"), in: db.userWriter)
    LazyColumn { list in
        list.items(rows.value, key: { $0.id }) { row in Text(row.title) }
    }
}
```

The screen updates when the table changes, and shows its last rows at once when you come back to it.

## Set up

Add the products and the build plugin to the target that has the `.sq` files:

```swift
.target(name: "AppData",
        dependencies: [.product(name: "ComposeDatabase", package: "ComposeDatabase"),
                       .product(name: "ComposeDatabaseCompose", package: "ComposeDatabase")],
        plugins: [.plugin(name: "SQLCodegenPlugin", package: "ComposeDatabase")])
```

| File | What it holds |
|---|---|
| `.sq`, `.sql` | Tables and named queries. A mistake in the SQL stops the build |
| `.sqm` | Migrations, numbered: `1.sqm`, `2.sqm` |

| Product | What it is |
|---|---|
| `ComposeDatabase` | Opens databases, runs queries and migrations, checks integrity |
| `ComposeDatabaseCompose` | Queries as Compose state |
| `SQLCodegenPlugin` | Turns SQL files into Swift during the build |

`AppDatabase(at:)` opens two files in a folder: `user.sqlite` for what must be kept, and `cache.sqlite` for what can be loaded again.
`AppDatabase.inMemory()` is for tests.

## Platforms

- **Android** has no SQLite for apps, so this package brings SQLite 3.55.0. `compose-android` finds the compiler flags this needs by itself.
- **Encryption** with SQLCipher is planned, not built: [docs/SQLCIPHER.md](docs/SQLCIPHER.md).

## Build and test

The package looks for the core library in `../MetalCompose/MetalCompose`, or where `METALCOMPOSE_PATH` says.

```
METALCOMPOSE_PATH=/path/to/MetalCompose swift test
```
