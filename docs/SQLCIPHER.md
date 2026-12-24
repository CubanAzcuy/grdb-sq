# SQLCipher on Android: the plan (no code yet)

Goal: `user.sqlite` encrypted at rest with a 32-byte random key that only this app on this device can unwrap
(SwiftMultiplatform's `secure-storage-encryption-keys-disk-access` spec, section 3). `cache.sqlite` may stay plain.

## Without forking GRDB

GRDB calls the ordinary `sqlite3_*` functions of whatever is linked, and on Android that is this package's `CSQLite`.
So SQLCipher can take SQLite's place in that target, and the key can be given in SQL (`PRAGMA key`), which needs none of
GRDB's `SQLITE_HAS_CODEC` code. The alternative in the spec (`grdb-flex` with `swift-sqlcipher`) is a fork to keep up
with; take it only if the above fails.

## What it needs

1. SQLCipher's amalgamation: not published ready-made; generate `sqlite3.c`/`sqlite3.h` from a tagged release
   (`./configure`, `make sqlite3.c`), record the tag, the SQLite version it is based on and the hashes, as in
   `Sources/CSQLite/LICENSE.md`. Its licence is BSD-style and **requires** its notice in the app (an "open-source
   licences" screen), unlike SQLite.
2. Flags for that target: `SQLITE_HAS_CODEC`, `SQLITE_TEMP_STORE=2`, `SQLITE_EXTRA_INIT=sqlcipher_extra_init`,
   `SQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown`, plus those used now. Check them against the release's README.
3. A crypto provider. The Swift Android SDK has a static `libcrypto` (compose-android already names it, `--as-needed`);
   check that its headers can be used by a C target and that SQLCipher's OpenSSL provider builds against it. If not,
   LibTomCrypt compiled alongside. Expect the app to grow by about 1-2 MB (to be measured).
4. A choice between plain and encrypted: a separate target or package setting, so apps that don't encrypt don't pay.
5. The key: made once with `SecureRandom`, wrapped by an Android Keystore AES-GCM key, the wrapped bytes kept in
   `noBackupFilesDir`. Reached from Swift through SwiftMultiplatformPlatformBridge (a small Kotlin plugin). Given in
   `Configuration.prepareDatabase` as the first statement: `PRAGMA key = "x'<64 hex>'"`, then
   `PRAGMA cipher_memory_security = ON` if the cost is acceptable. Never logged (the slow-query trace must skip it).
6. Backups: the database files are left out (`android:dataExtractionRules`), since the key does not travel.
7. An existing plain database: `ATTACH ... KEY` and `sqlcipher_export`, then replace the file; or none yet.

## Checks

- The file does not start with `SQLite format 3`, and opening it without the key fails.
- A cold start reads the rows back with the key from the Keystore; a wiped Keystore gives a clear error, not a new
  empty database over the old one.
- WAL and FTS5 work, and the existing tests pass with the encrypted build.
- Time to open and to insert 10 000 rows, plain against encrypted, on the phone (release build).
