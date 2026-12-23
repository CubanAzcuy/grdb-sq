# SQLite 3.55.0

`sqlite/sqlite3.c` and `sqlite/sqlite3.h` are the unchanged "amalgamation" from https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip
(SHA3-256 `d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214`).

SQLite is in the public domain: https://www.sqlite.org/copyright.html. No notice is required in an app that ships it.

Compiled with `SQLITE_ENABLE_FTS5`, `SQLITE_ENABLE_SNAPSHOT`, `SQLITE_ENABLE_COLUMN_METADATA` (the first two as GRDB's own
build expects, see `Package.swift`), `SQLITE_DEFAULT_MEMSTATUS=0` and `SQLITE_DEFAULT_WAL_SYNCHRONOUS=1`.

To update: replace the two files from a newer amalgamation, check its hash, and change the version here.
