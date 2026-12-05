import DoddyCore
@testable import DoddyPersistence
import Foundation
import GRDB
import XCTest

/// Newest-first reads order by `captured_at_ms DESC, rowid DESC` only (5 Dec 2026). SQLite sorts NULL below
/// every value, so notes without a date still come last, and the reads walk an index instead of sorting
/// every note. Real SQLite, no mocks.
final class SQLiteMemoryOrderTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    /// Adds five notes and returns their ids in the expected order: dated notes newest first (two saved at
    /// the same moment: the later-added one first), then the undated ones, the later-added one first.
    private func seed(_ repo: SQLiteMemoryRepository) async throws -> [UUID] {
        let undatedFirst = try MemoryRecord(
            id: UUID(), rawText: "Dentist card from the old phone", source: .importedLegacyUnknown, capturedAt: nil)
        let older = try MemoryRecord(
            id: UUID(), rawText: "Dentist moved to Monday", source: .explicitText, capturedAt: t0)
        let undatedSecond = try MemoryRecord(
            id: UUID(), rawText: "Dentist number from the old phone", source: .importedLegacyUnknown, capturedAt: nil)
        let newest = try MemoryRecord(
            id: UUID(), rawText: "Dentist on Friday at nine", source: .explicitText, capturedAt: t0.addingTimeInterval(60))
        let sameMomentAsOlder = try MemoryRecord(
            id: UUID(), rawText: "Dentist wants the old letter", source: .explicitVoice, capturedAt: t0)
        let added = try await repo.restore([undatedFirst, older, undatedSecond, newest, sameMomentAsOlder])
        XCTAssertEqual(added.count, 5)
        return [newest.id, sameMomentAsOlder.id, older.id, undatedSecond.id, undatedFirst.id]
    }

    func testTheNoteListIsNewestFirstWithUndatedNotesLast() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let expected = try await seed(repo)
        let all = try await repo.list(limit: nil)
        XCTAssertEqual(all.map(\.id), expected)
        let firstTwo = try await repo.list(limit: 2)
        XCTAssertEqual(firstTwo.map(\.id), Array(expected.prefix(2)))
    }

    func testTheWordRuleScanReadsNewestFirstWithUndatedNotesLast() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let expected = try await seed(repo)
        // A typo the search index can't match, so every hit comes from the scan, in the scan's order.
        let found = try await repo.query("dentsit", limit: 10)
        XCTAssertEqual(found.map(\.record.id), expected)
    }

    /// No hot read sorts the table (`USE TEMP B-TREE FOR ORDER BY`): each walks the named index.
    func testHotReadsWalkAnIndexInsteadOfSortingEveryNote() throws {
        let database = try DoddyDatabase.inMemory()
        let list = MemoryCategory.list.rawValue
        let sample = MemorySource.sampleFixture.rawValue
        try assertWalks(
            "memories_captured_at", SQLiteMemoryRepository.recentScanSQL,
            [sample, true, list, "[]", SQLiteMemoryRepository.scanLimit], in: database)
        try assertWalks(
            "memories_captured_at", SQLiteMemoryRepository.allRecordsSQL + " LIMIT 20", [], in: database)
        try assertWalks(
            "memories_captured_at", SQLiteMemoryRepository.startupNotesSQL,
            [list, sample, "[]", VoiceStartupSnapshot.notesLimit + 1], in: database)
        try assertWalks(
            "memories_category_time", SQLiteMemoryRepository.startupListsSQL,
            [list, sample, "[]", VoiceStartupSnapshot.listsLimit + 1], in: database)
        try assertWalks("memories_category_time", SQLiteListRepository.allListsSQL, [list], in: database)
    }

    private func assertWalks(
        _ index: String, _ sql: String, _ arguments: StatementArguments, in database: DoddyDatabase,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let details = try database.queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { row -> String in row["detail"] }
        }
        XCTAssertTrue(details.contains { $0.contains("INDEX \(index)") }, "\(details)", file: file, line: line)
        XCTAssertFalse(details.contains { $0.contains("TEMP B-TREE FOR ORDER BY") }, "\(details)", file: file, line: line)
    }
}
