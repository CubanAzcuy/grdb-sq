import GRDBSq
import Dispatch
import GRDB
import SwiftMultiplatformRuntime

/// Composable that observes `query` in `db`, keeping the latest `[Record]` in a *retained*
/// `MutableState` and only observing while `lifecycle` is at least `.started`.
///
/// The state lives in `retain(query.cacheKey, ...)`: when the call leaves the composition while the
/// current `RetainedValuesStore` is retaining (a screen pushed on top of this one), the loaded rows
/// survive, and popping back renders the cached rows on frame 0 — zero flash.
///
/// Defaults `lifecycle` to `LocalLifecycle.current`, so rows are only observed while the host is
/// at least started (AndroidX's `collectAsStateWithLifecycle`).
public func collectAsRetainedStateWithLifecycle<
    Record: FetchableRecord & Equatable & Sendable,
    Scheduler: ValueObservationScheduler
>(
    query: SQLQuery<Record>,
    in db: any DatabaseReader,
    initial: [Record] = [],
    lifecycle: Lifecycle? = nil,
    scheduling: Scheduler = .async(onQueue: .main),
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> MutableState<[Record]> {
    let cached = retain(query.cacheKey, file: file, line: line, column: column) {
        mutableStateOf(initial)
    }
    let lc = lifecycle ?? LocalLifecycle.current
    let stateBox = UncheckedSendableBox(cached)
    let lifecycleBox = UncheckedSendableBox(lc)
    LaunchedEffect(query.cacheKey, ObjectIdentifier(lc), file: file, line: line, column: column) { _ in
        do {
            try await lifecycleBox.value.repeatOnLifecycle(state: .started) {
                for try await rows in query.observeAll(in: db, scheduling: scheduling) {
                    if stateBox.value.untrackedValue != rows { stateBox.value.value = rows }
                }
            }
        } catch {
            // Either cancelled (composition left / lifecycle destroyed) or a database error
            // while observing; a LaunchedEffect block cannot throw, so the effect just stops.
        }
    }
    return cached
}

/// Same as `collectAsRetainedStateWithLifecycle` for the first matching row.
public func collectOneAsRetainedStateWithLifecycle<
    Record: FetchableRecord & Equatable & Sendable,
    Scheduler: ValueObservationScheduler
>(
    query: SQLQuery<Record>,
    in db: any DatabaseReader,
    initial: Record? = nil,
    lifecycle: Lifecycle? = nil,
    scheduling: Scheduler = .async(onQueue: .main),
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> MutableState<Record?> {
    let cached = retain(query.cacheKey, file: file, line: line, column: column) {
        mutableStateOf(initial)
    }
    let lc = lifecycle ?? LocalLifecycle.current
    let stateBox = UncheckedSendableBox(cached)
    let lifecycleBox = UncheckedSendableBox(lc)
    LaunchedEffect(query.cacheKey, ObjectIdentifier(lc), file: file, line: line, column: column) { _ in
        do {
            try await lifecycleBox.value.repeatOnLifecycle(state: .started) {
                for try await row in query.observeOne(in: db, scheduling: scheduling) {
                    if stateBox.value.untrackedValue != row { stateBox.value.value = row }
                }
            }
        } catch {
            // Either cancelled (composition left / lifecycle destroyed) or a database error
            // while observing; a LaunchedEffect block cannot throw, so the effect just stops.
        }
    }
    return cached
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
