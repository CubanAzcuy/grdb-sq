import SwiftMultiplatformDatabase
import GRDB
import SwiftMultiplatformRuntime

/// CompositionLocals giving composables access to the app's database (AndroidX-style
/// `LocalDatabaseReader` / `LocalDatabaseWriter`). Provide them once near the composition root.
///
/// `CompositionLocal<T>` is not `Sendable`, so under Swift 6 these globals are declared
/// `public nonisolated(unsafe) let`.
public nonisolated(unsafe) let LocalDatabaseReader: CompositionLocal<(any DatabaseReader)?> =
    staticCompositionLocalOf { nil }

public nonisolated(unsafe) let LocalDatabaseWriter: CompositionLocal<(any DatabaseWriter)?> =
    staticCompositionLocalOf { nil }

/// The full `AppDatabase` (reader + writer + migrations) as a CompositionLocal.
public nonisolated(unsafe) let LocalAppDatabase: CompositionLocal<AppDatabase?> =
    staticCompositionLocalOf { nil }
