import GRDBSq
import Dispatch
import GRDB
import SwiftMultiplatformRuntime

/// Composable that observes `query` in `db`, keeping the latest `[Record]` in a *retained*
/// `MutableState` and only observing while `lifecycle` is at least `.started`.
///
/// The state lives in a `retain` for the query and the database: when the call leaves the composition while the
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
    let database = ObjectIdentifier(db as AnyObject)
    // Another query starts with what the last one showed, until its own answer is here (produceState keeps its value the same way).
    // Another database does not: its rows may be another account's.
    let last = remember(database, file: file, line: line, column: column &+ 1) { UncheckedSendableBox(LastShown(initial)) }
    let cached = retain(query.sql, query.arguments, database, file: file, line: line, column: column) {
        mutableStateOf(last.value.value)
    }
    last.value.value = cached.untrackedValue
    let lc = lifecycle ?? LocalLifecycle.current
    let stateBox = UncheckedSendableBox(cached)
    let lifecycleBox = UncheckedSendableBox(lc)
    LaunchedEffect(query.sql, query.arguments, database, ObjectIdentifier(lc), file: file, line: line, column: column) { _ in
        do {
            try await lifecycleBox.value.repeatOnLifecycle(state: .started) {
                for try await rows in query.observeAll(in: db, scheduling: scheduling) {
                    last.value.value = rows
                    if stateBox.value.untrackedValue != rows { stateBox.value.value = rows }
                }
            }
        } catch is CancellationError {
            // The composition left.
        } catch {
            // A LaunchedEffect block cannot throw: the effect stops, and says why.
            print("GRDBSqState: observing stopped: \(error) (\(query.sql))")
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
    let database = ObjectIdentifier(db as AnyObject)
    // Another query starts with what the last one showed, until its own answer is here (produceState keeps its value the same way).
    // Another database does not: its rows may be another account's.
    let last = remember(database, file: file, line: line, column: column &+ 1) { UncheckedSendableBox(LastShown(initial)) }
    let cached = retain(query.sql, query.arguments, database, file: file, line: line, column: column) {
        mutableStateOf(last.value.value)
    }
    last.value.value = cached.untrackedValue
    let lc = lifecycle ?? LocalLifecycle.current
    let stateBox = UncheckedSendableBox(cached)
    let lifecycleBox = UncheckedSendableBox(lc)
    LaunchedEffect(query.sql, query.arguments, database, ObjectIdentifier(lc), file: file, line: line, column: column) { _ in
        do {
            try await lifecycleBox.value.repeatOnLifecycle(state: .started) {
                for try await row in query.observeOne(in: db, scheduling: scheduling) {
                    last.value.value = row
                    if stateBox.value.untrackedValue != row { stateBox.value.value = row }
                }
            }
        } catch is CancellationError {
            // The composition left.
        } catch {
            // A LaunchedEffect block cannot throw: the effect stops, and says why.
            print("GRDBSqState: observing stopped: \(error) (\(query.sql))")
        }
    }
    return cached
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class LastShown<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
