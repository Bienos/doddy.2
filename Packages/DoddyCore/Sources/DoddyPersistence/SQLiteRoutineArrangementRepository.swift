import DoddyCore
import Foundation
import GRDB

/// Routines offered on a schedule (`RoutineArrangement`, docs/architecture/LEARNING_LOOP.md §14). One row per offer.
/// Scope and schedule are JSON validated on every read; the CHECKs repeat the status rules and the 90-day cap, so a row
/// edited by hand can't widen an arrangement. Every write is one transaction, read back.
public final class SQLiteRoutineArrangementRepository: RoutineArrangementRepository {
    private let dbQueue: DatabaseQueue
    private let now: @Sendable () -> Date

    public init(database: DoddyDatabase, now: @escaping @Sendable () -> Date = Date.init) {
        self.dbQueue = database.queue
        self.now = now
    }

    /// The table, made by migration "v26_routine_arrangements" in `DoddyDatabase.migrator`. Shipped once merged: never
    /// edit this SQL, add a migration instead.
    static func createTable(_ db: Database) throws {
        let statuses = RoutineArrangementStatus.allCases.map { "'\($0.rawValue)'" }.joined(separator: ", ")
        let maxMilliseconds = Int64(RoutineArrangement.maxDays) * 86_400_000
        try db.execute(sql: """
            CREATE TABLE routine_arrangements (
                id TEXT PRIMARY KEY NOT NULL,
                procedure_id TEXT NOT NULL REFERENCES procedures(id) ON DELETE CASCADE,
                scope_json TEXT NOT NULL,
                schedule_json TEXT NOT NULL,
                status TEXT NOT NULL CHECK (status IN (\(statuses))),
                created_at_ms INTEGER NOT NULL,
                answered_at_ms INTEGER CHECK (answered_at_ms IS NULL OR answered_at_ms >= created_at_ms),
                expires_at_ms INTEGER,
                revoked_at_ms INTEGER,
                last_run_at_ms INTEGER,
                CHECK ((status = 'offered') = (answered_at_ms IS NULL)),
                CHECK ((status IN ('accepted', 'revoked')) = (expires_at_ms IS NOT NULL)),
                CHECK ((status = 'revoked') = (revoked_at_ms IS NOT NULL)),
                CHECK (expires_at_ms IS NULL OR (expires_at_ms > answered_at_ms AND expires_at_ms <= answered_at_ms + \(maxMilliseconds)))
            );
            CREATE INDEX routine_arrangements_procedure ON routine_arrangements(procedure_id, created_at_ms);
            """)
    }

    public func offer(_ arrangement: RoutineArrangement) async throws -> RoutineArrangement {
        guard arrangement.status == .offered else { throw RoutineArrangementError.statusMismatch }
        return try await dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO routine_arrangements (id, procedure_id, scope_json, schedule_json, status, created_at_ms)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    arrangement.id.uuidString, arrangement.procedureID.uuidString, try LearningRows.json(arrangement.scope),
                    try LearningRows.json(arrangement.schedule), arrangement.status.rawValue,
                    DoddyDatabase.milliseconds(arrangement.createdAt),
                ])
            guard try Self.fetch(arrangement.id, db) == arrangement else { throw LearningStoreError.verificationFailed }
            return arrangement
        }
    }

    public func accept(id: UUID, days: Int) async throws -> RoutineArrangement {
        try await transition(id) { try $0.accepting(days: days, at: $1) }
    }

    public func decline(id: UUID) async throws -> RoutineArrangement {
        try await transition(id) { try $0.declining(at: $1) }
    }

    public func revoke(id: UUID) async throws -> RoutineArrangement {
        try await transition(id) { try $0.revoking(at: $1) }
    }

    public func markRun(id: UUID) async throws -> RoutineArrangement {
        try await transition(id) { try $0.markingRun(at: $1) }
    }

    public func arrangement(id: UUID) async throws -> RoutineArrangement? {
        try await dbQueue.read { db in try Self.fetch(id, db) }
    }

    public func list() async throws -> [RoutineArrangement] {
        try await dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM routine_arrangements ORDER BY created_at_ms DESC, rowid DESC")
                .map(Self.record(from:))
        }
    }

    public func declineUnanswered(olderThan before: Date) async throws -> Int {
        let date = DoddyDatabase.truncatedToMilliseconds(now())
        return try await dbQueue.write { db in
            let ids = try String.fetchAll(
                db, sql: "SELECT id FROM routine_arrangements WHERE status = 'offered' AND created_at_ms < ?",
                arguments: [DoddyDatabase.milliseconds(before)])
            for idString in ids {
                guard let id = UUID(uuidString: idString), let existing = try Self.fetch(id, db) else { continue }
                try Self.store(try existing.declining(at: max(date, existing.createdAt)), db)
            }
            return ids.count
        }
    }

    public func deleteAll() async throws {
        try await dbQueue.write { db in try db.execute(sql: "DELETE FROM routine_arrangements") }
    }

    public func export() async throws -> Data {
        let rows = try await list()
        return try LearningJSON.encoder().encode(rows.map(RoutineArrangementExport.init))
    }

    // MARK: Rows

    private func transition(
        _ id: UUID, _ change: @escaping @Sendable (RoutineArrangement, Date) throws -> RoutineArrangement
    ) async throws -> RoutineArrangement {
        let date = DoddyDatabase.truncatedToMilliseconds(now())
        return try await dbQueue.write { db in
            guard let existing = try Self.fetch(id, db) else { throw LearningStoreError.notFound(id) }
            return try Self.store(try change(existing, date), db)
        }
    }

    @discardableResult
    private static func store(_ arrangement: RoutineArrangement, _ db: Database) throws -> RoutineArrangement {
        try db.execute(
            sql: """
                UPDATE routine_arrangements SET status = ?, answered_at_ms = ?, expires_at_ms = ?, revoked_at_ms = ?,
                    last_run_at_ms = ?
                WHERE id = ?
                """,
            arguments: [
                arrangement.status.rawValue, arrangement.answeredAt.map(DoddyDatabase.milliseconds),
                arrangement.expiresAt.map(DoddyDatabase.milliseconds), arrangement.revokedAt.map(DoddyDatabase.milliseconds),
                arrangement.lastRunAt.map(DoddyDatabase.milliseconds), arrangement.id.uuidString,
            ])
        guard try fetch(arrangement.id, db) == arrangement else { throw LearningStoreError.verificationFailed }
        return arrangement
    }

    private static func fetch(_ id: UUID, _ db: Database) throws -> RoutineArrangement? {
        try Row.fetchOne(db, sql: "SELECT * FROM routine_arrangements WHERE id = ?", arguments: [id.uuidString])
            .map(record(from:))
    }

    private static func record(from row: Row) throws -> RoutineArrangement {
        let idString: String = row["id"]
        guard let id = UUID(uuidString: idString), let status = RoutineArrangementStatus(rawValue: row["status"]) else {
            throw LearningStoreError.corruptRecord(idString)
        }
        do {
            let scope = try LearningRows.decode(RoutineScope.self, row["scope_json"])
            guard scope.procedureID.uuidString == (row["procedure_id"] as String) else { throw LearningStoreError.corruptRecord(idString) }
            let milliseconds: (String) -> Date? = { column in (row[column] as Int64?).map(DoddyDatabase.date(milliseconds:)) }
            return try RoutineArrangement(
                id: id, scope: scope, schedule: try LearningRows.decode(RoutineSchedule.self, row["schedule_json"]), status: status,
                createdAt: DoddyDatabase.date(milliseconds: row["created_at_ms"]), answeredAt: milliseconds("answered_at_ms"),
                expiresAt: milliseconds("expires_at_ms"), revokedAt: milliseconds("revoked_at_ms"),
                lastRunAt: milliseconds("last_run_at_ms"))
        } catch {
            throw LearningStoreError.corruptRecord(idString)
        }
    }
}

/// The export file: each arrangement with its scope, schedule and answers.
struct RoutineArrangementExport: Encodable {
    let id: UUID
    let scope: RoutineScope
    let schedule: RoutineSchedule
    let status: RoutineArrangementStatus
    let createdAt: Date
    let answeredAt: Date?
    let expiresAt: Date?
    let revokedAt: Date?
    let lastRunAt: Date?

    init(_ row: RoutineArrangement) {
        id = row.id; scope = row.scope; schedule = row.schedule; status = row.status; createdAt = row.createdAt
        answeredAt = row.answeredAt; expiresAt = row.expiresAt; revokedAt = row.revokedAt; lastRunAt = row.lastRunAt
    }
}
