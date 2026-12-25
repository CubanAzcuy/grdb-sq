import GRDBSq
import GRDBSqState
import GRDB
import SwiftMultiplatformRuntime
import XCTest

// MARK: - Test database row

private struct TestRow: FetchableRecord, Equatable, Sendable {
    let id: Int64
    let name: String

    init(id: Int64, name: String) {
        self.id = id
        self.name = name
    }

    init(row: Row) throws {
        id = row["id"]
        name = row["name"]
    }
}

// MARK: - Test helpers

private func insertRow(_ db: DatabaseQueue, id: Int64, name: String) throws {
    try db.write { d in
        try d.execute(sql: "INSERT INTO t VALUES (?, ?)", arguments: [id, name])
    }
}

private func makeTable(_ db: DatabaseQueue) throws {
    try db.write { d in
        try d.create(table: "t") { t in
            t.primaryKey("id", .integer)
            t.column("name", .text)
        }
    }
}

@MainActor
private func waitUntil(
    _ timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline {
            XCTFail("condition not met within \(timeout)s")
            return
        }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

private final class CompositionBox {
    var rowsState: MutableState<[TestRow]>?
    var rowState: MutableState<TestRow?>?
}

private final class TestNode {}

private final class TestApplier: Applier {
    let root: TestNode
    init(_ root: TestNode) { self.root = root }
    func insert(parent: AnyObject, index: Int, node: AnyObject) {}
    func remove(parent: AnyObject, index: Int, count: Int) {}
    func move(parent: AnyObject, from: Int, to: Int, count: Int) {}
    func clear() {}
}

@MainActor
private func compose(
    rootNode: TestNode,
    applier: TestApplier,
    content: @escaping () -> Void
) -> Composition {
    let composition = Composition(rootNode: rootNode, applier: applier, recomposer: nil)
    composition.setContent(content)
    return composition
}

// MARK: - repeatOnLifecycle

final class RepeatOnLifecycleTests: XCTestCase {
    private final class Counter {
        var started = 0
        var stopped = 0
    }

    @MainActor
    func testStartsCancelsRestartsAndExitsCleanlyOnDestroy() async throws {
        let lifecycle = Lifecycle(initial: .created)
        let counter = Counter()
        let task = Task<Void, Error> {
            try await lifecycle.repeatOnLifecycle(state: .started) { @MainActor in
                defer { counter.stopped += 1 }
                counter.started += 1
                while true {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        }

        // Still .created: nothing running yet, after the time it would take to start.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(counter.started, 0)

        // .created -> .started: block starts.
        lifecycle.moveTo(.started)
        try await waitUntil { counter.started >= 1 }

        // .started -> .created: block is cancelled.
        lifecycle.moveTo(.created)
        try await waitUntil { counter.stopped >= 1 }

        // .created -> .resumed: block restarts (and stays running until destroyed).
        lifecycle.moveTo(.resumed)
        try await waitUntil { counter.started >= 2 }
        XCTAssertEqual(counter.stopped, 1)

        // .resumed -> .destroyed: repeatOnLifecycle completes cleanly.
        lifecycle.moveTo(.destroyed)
        try await task.value          // returns: no error comes out of an ordinary end
        XCTAssertEqual(counter.started, 2)
        XCTAssertEqual(counter.stopped, 2)
    }

    @MainActor
    func testExitsWhenOuterTaskIsCancelled() async throws {
        let lifecycle = Lifecycle(initial: .resumed)
        let counter = Counter()
        let task = Task<Void, Error> {
            try await lifecycle.repeatOnLifecycle(state: .started) { @MainActor in
                defer { counter.stopped += 1 }
                counter.started += 1
                while true {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        }

        try await waitUntil { counter.started >= 1 }
        task.cancel()
        try await task.value          // returns: no error comes out of an ordinary end
        XCTAssertEqual(counter.stopped, 1)
    }

    @MainActor
    func testDestroyedReturnsImmediately() async throws {
        let lifecycle = Lifecycle(initial: .created)
        lifecycle.moveTo(.destroyed)
        var ran = false
        await lifecycle.repeatOnLifecycle(state: .started) { @MainActor in
            ran = true
        }
        XCTAssertFalse(ran)
    }
}

// MARK: - collectAsRetainedStateWithLifecycle

final class CollectAsRetainedStateTests: XCTestCase {
    @MainActor
    func testCollectAllWithLifecyclePauseAndRetain() async throws {
        let db = try makeInMemoryDatabaseQueue()
        try makeTable(db)
        try insertRow(db, id: 1, name: "a")

        let lifecycle = Lifecycle(initial: .resumed)
        let store = ManagedRetainedValuesStore()
        let box = CompositionBox()
        let query = SQLQuery<TestRow>(sql: "SELECT * FROM t ORDER BY id")

        func renderScreen() {
            LocalRetainedValuesStoreProvider(store) {
                box.rowsState = collectAsRetainedStateWithLifecycle(
                    query: query, in: db, lifecycle: lifecycle, scheduling: .immediate,
                    file: "CollectAsRetainedStateTests", line: 1, column: 1)
            }
        }
        let root1 = TestNode()
        let applier1 = TestApplier(root1)
        let composition = compose(rootNode: root1, applier: applier1) {
            renderScreen()
        }

        let firstState = box.rowsState
        XCTAssertNotNil(firstState)

        // Reactive updates while the lifecycle is started.
        try await waitUntil { firstState?.value == [TestRow(id: 1, name: "a")] }
        try insertRow(db, id: 2, name: "b")
        try await waitUntil {
            firstState?.value == [TestRow(id: 1, name: "a"), TestRow(id: 2, name: "b")]
        }

        // Stop the lifecycle (.started -> .created): the observation pauses.
        lifecycle.moveTo(.created)
        // Give the paused repeatOnLifecycle block time to be cancelled: with the immediate
        // scheduler delivery is synchronous on write, so any later write can only update the
        // state if the observation were still running.
        try await Task.sleep(nanoseconds: 100_000_000)
        try insertRow(db, id: 3, name: "c")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(firstState?.value.count, 2, "observation should be paused while stopped")

        // Resume (.created -> .started): the state catches up.
        lifecycle.moveTo(.started)
        try insertRow(db, id: 4, name: "d")
        try await waitUntil { firstState?.value.count == 4 }
        XCTAssertEqual(
            firstState?.value,
            [
                TestRow(id: 1, name: "a"), TestRow(id: 2, name: "b"),
                TestRow(id: 3, name: "c"), TestRow(id: 4, name: "d"),
            ])

        // Leave the composition while the store is retaining...
        store.enableRetainingExitedValues()
        composition.dispose()

        // ...and re-enter: the retained state has all previously loaded rows on frame 0.
        let root2 = TestNode()
        let applier2 = TestApplier(root2)
        let composition2 = compose(rootNode: root2, applier: applier2) {
            renderScreen()
        }
        XCTAssertTrue(box.rowsState === firstState, "the retained MutableState instance is reused")
        XCTAssertEqual(box.rowsState?.value.count, 4, "retained rows render on frame 0")

        // And the observation is running again in the new composition.
        try insertRow(db, id: 5, name: "e")
        try await waitUntil { box.rowsState?.value.count == 5 }

        store.disableRetainingExitedValues()
        composition2.dispose()
    }

    /// Audit finding 042-17: typing in a search field does not empty the list in between.
    @MainActor
    func testAnotherQueryStartsWithTheRowsThatWereShown() async throws {
        let db = try makeInMemoryDatabaseQueue()
        try makeTable(db)
        try insertRow(db, id: 1, name: "a")
        try insertRow(db, id: 2, name: "b")
        let lifecycle = Lifecycle(initial: .resumed), name = mutableStateOf("a"), box = CompositionBox()
        var shown: [[Int64]] = []
        let root = TestNode()
        let recomposer = Recomposer()
        let composition = Composition(rootNode: root, applier: TestApplier(root), recomposer: recomposer)
        composition.setContent {
            let query = SQLQuery<TestRow>(sql: "SELECT * FROM t WHERE name = '\(name.value)' ORDER BY id")
            box.rowsState = collectAsRetainedStateWithLifecycle(query: query, in: db, lifecycle: lifecycle)
            shown.append(box.rowsState!.value.map(\.id))
        }
        defer { composition.dispose() }
        try await waitUntil { box.rowsState?.value.map(\.id) == [1] }
        shown = []
        name.value = "b"
        Snapshot.sendApplyNotifications()
        composition.recompose()
        XCTAssertEqual(shown, [[1]], "the old rows until the new ones are here")
        try await waitUntil { box.rowsState?.value.map(\.id) == [2] }
    }

    /// Audit finding 042-15: another account's database.
    @MainActor
    func testAnotherDatabaseShowsNothingOfTheOneBefore() async throws {
        let first = try makeInMemoryDatabaseQueue(), second = try makeInMemoryDatabaseQueue()
        for (db, id) in [(first, Int64(1)), (second, 2)] { try makeTable(db); try insertRow(db, id: id, name: "n") }
        let lifecycle = Lifecycle(initial: .resumed), signedOut = mutableStateOf(false), box = CompositionBox()
        var shown: [[Int64]] = []
        let root = TestNode(), recomposer = Recomposer()
        let composition = Composition(rootNode: root, applier: TestApplier(root), recomposer: recomposer)
        composition.setContent {
            box.rowsState = collectAsRetainedStateWithLifecycle(query: SQLQuery<TestRow>(sql: "SELECT * FROM t"), in: signedOut.value ? second : first,
                                                                lifecycle: lifecycle)
            shown.append(box.rowsState!.value.map(\.id))
        }
        defer { composition.dispose() }
        try await waitUntil { box.rowsState?.value.map(\.id) == [1] }
        shown = []
        signedOut.value = true
        Snapshot.sendApplyNotifications()
        composition.recompose()
        XCTAssertEqual(shown, [[]])
        try await waitUntil { box.rowsState?.value.map(\.id) == [2] }
    }

    @MainActor
    func testCollectOneReactsToFirstMatchingRow() async throws {
        let db = try makeInMemoryDatabaseQueue()
        try makeTable(db)

        let lifecycle = Lifecycle(initial: .resumed)
        let box = CompositionBox()
        let query = SQLQuery<TestRow>(sql: "SELECT * FROM t ORDER BY id")

        let root = TestNode()
        let composition = compose(rootNode: root, applier: TestApplier(root)) {
            box.rowState = collectOneAsRetainedStateWithLifecycle(
                query: query, in: db, lifecycle: lifecycle, scheduling: .immediate)
        }
        defer { composition.dispose() }

        let state = box.rowState
        XCTAssertNotNil(state)
        try await waitUntil { state?.value == nil }

        try insertRow(db, id: 1, name: "a")
        try await waitUntil { state?.value == TestRow(id: 1, name: "a") }

        // A new first row (lower id inserted later: ORDER BY id, so id 0 wins).
        try insertRow(db, id: 0, name: "zero")
        try await waitUntil { state?.value == TestRow(id: 0, name: "zero") }
    }

    /// Without a lifecycle of its own it follows the composition's; a query that fails leaves what was shown.
    @MainActor
    func testTheDefaultLifecycleAndAFailingQuery() async throws {
        let db = try makeInMemoryDatabaseQueue()
        try makeTable(db)
        try insertRow(db, id: 1, name: "a")
        let box = CompositionBox(), root = TestNode()
        let good = compose(rootNode: root, applier: TestApplier(root)) {
            CompositionLocalProvider(LocalLifecycle.provides(Lifecycle(initial: .resumed))) {
                box.rowsState = collectAsRetainedStateWithLifecycle(query: SQLQuery<TestRow>(sql: "SELECT * FROM t"), in: db, scheduling: .immediate)
            }
        }
        defer { good.dispose() }
        try await waitUntil { box.rowsState?.value.map(\.id) == [1] }
        let other = TestNode(), failing = CompositionBox()
        let bad = compose(rootNode: other, applier: TestApplier(other)) {
            failing.rowsState = collectAsRetainedStateWithLifecycle(query: SQLQuery<TestRow>(sql: "SELECT * FROM missing"), in: db,
                                                                    initial: [TestRow(id: 7, name: "kept")], lifecycle: Lifecycle(initial: .resumed))
        }
        defer { bad.dispose() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(failing.rowsState?.value.map(\.id), [7])
    }
}

