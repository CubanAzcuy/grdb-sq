import Foundation
import GRDB

/// A typed, reusable reactive query. The state functions key on its SQL and arguments.
public struct SQLQuery<Record: FetchableRecord & Sendable>: Sendable {
    public let sql: String
    public let arguments: StatementArguments
    /// The same text for the same `sql` and arguments, in whatever order a dictionary holds the named ones.
    public var cacheKey: String {
        var named: [String: DatabaseValue] = [:], values: [DatabaseValue] = []
        for part in Mirror(reflecting: arguments).children {
            if let v = part.value as? [String: DatabaseValue] { named = v } else if let v = part.value as? [DatabaseValue] { values = v }
        }
        let parts = values.map(Self.keyText) + named.keys.sorted().map { "\($0): \(Self.keyText(named[$0]!))" }
        return sql + "#[" + parts.joined(separator: ", ") + "]"
    }

    /// A blob's own description is only its length, which every identifier of one size shares.
    private static func keyText(_ value: DatabaseValue) -> String {
        if case .blob(let data) = value.storage { return "x'\(data.base64EncodedString())'" }
        return value.description
    }

    public init(sql: String, arguments: StatementArguments = StatementArguments()) {
        self.sql = sql
        self.arguments = arguments
    }

    /// Fetches all matching rows.
    public func fetchAll(_ db: Database) throws -> [Record] {
        try Record.fetchAll(db, sql: sql, arguments: arguments)
    }

    /// Fetches the first matching row, if any.
    public func fetchOne(_ db: Database) throws -> Record? {
        try Record.fetchOne(db, sql: sql, arguments: arguments)
    }

    /// Counts the matching rows without materializing them.
    public func fetchCount(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (\(sql))", arguments: arguments) ?? 0
    }

    /// Observes all matching rows reactively.
    public func observeAll(
        in reader: any DatabaseReader,
        scheduling: some ValueObservationScheduler = .async(onQueue: .main)
    ) -> GRDB.AsyncValueObservation<[Record]> {
        let sql = self.sql
        let arguments = self.arguments
        return ValueObservation
            .tracking { db in try Record.fetchAll(db, sql: sql, arguments: arguments) }
            .values(in: reader, scheduling: scheduling)
    }

    /// Observes the first matching row reactively.
    public func observeOne(
        in reader: any DatabaseReader,
        scheduling: some ValueObservationScheduler = .async(onQueue: .main)
    ) -> GRDB.AsyncValueObservation<Record?> {
        let sql = self.sql
        let arguments = self.arguments
        return ValueObservation
            .tracking { db in try Record.fetchOne(db, sql: sql, arguments: arguments) }
            .values(in: reader, scheduling: scheduling)
    }
}

/// Records that compare: an unchanged result of a tracked table's write isn't delivered again, and the comparison is made
/// off the main thread.
extension SQLQuery where Record: Equatable {
    public func observeAll(
        in reader: any DatabaseReader,
        scheduling: some ValueObservationScheduler = .async(onQueue: .main)
    ) -> GRDB.AsyncValueObservation<[Record]> {
        let sql = self.sql
        let arguments = self.arguments
        return ValueObservation
            .tracking { db in try Record.fetchAll(db, sql: sql, arguments: arguments) }
            .removeDuplicates()
            .values(in: reader, scheduling: scheduling)
    }

    public func observeOne(
        in reader: any DatabaseReader,
        scheduling: some ValueObservationScheduler = .async(onQueue: .main)
    ) -> GRDB.AsyncValueObservation<Record?> {
        let sql = self.sql
        let arguments = self.arguments
        return ValueObservation
            .tracking { db in try Record.fetchOne(db, sql: sql, arguments: arguments) }
            .removeDuplicates()
            .values(in: reader, scheduling: scheduling)
    }
}

/// A typed write statement.
public struct SQLStatement: Sendable {
    public let sql: String
    public let arguments: StatementArguments

    public init(sql: String, arguments: StatementArguments = StatementArguments()) {
        self.sql = sql
        self.arguments = arguments
    }

    public func execute(_ db: Database) throws {
        try db.execute(sql: sql, arguments: arguments)
    }
}

/// `EXPLAIN QUERY PLAN` helpers used by tests.
public enum QueryPlanInspector {
    public struct QueryPlanRow: Equatable, Sendable {
        public let id: Int
        public let parent: Int
        public let detail: String

        public init(id: Int, parent: Int, detail: String) {
            self.id = id
            self.parent = parent
            self.detail = detail
        }
    }

    private struct RawPlanRow: FetchableRecord, Decodable {
        let id: Int
        let parent: Int
        let detail: String
    }

    /// Returns the `EXPLAIN QUERY PLAN` rows for `sql`.
    public static func explainQueryPlan(
        _ db: Database,
        sql: String,
        arguments: StatementArguments = StatementArguments()
    ) throws -> [QueryPlanRow] {
        try RawPlanRow
            .fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments)
            .map { QueryPlanRow(id: $0.id, parent: $0.parent, detail: $0.detail) }
    }

    /// `true` when no step of the plan is a bare table scan: every
    /// `SCAN <table>` must be backed by `USING INDEX` or `USING COVERING INDEX`.
    public static func usesIndex(
        _ db: Database,
        sql: String,
        arguments: StatementArguments = StatementArguments()
    ) throws -> Bool {
        for planRow in try explainQueryPlan(db, sql: sql, arguments: arguments) {
            guard planRow.detail.hasPrefix("SCAN") else { continue }
            if planRow.detail.contains("USING") { continue }
            // Not tables read from end to end: a constant row, a subquery's result, a virtual table with an index of its own.
            if planRow.detail.contains("VIRTUAL TABLE INDEX") || planRow.detail.hasPrefix("SCAN CONSTANT ROW")
                || planRow.detail.hasPrefix("SCAN SUBQUERY") { continue }
            return false
        }
        return true
    }
}

