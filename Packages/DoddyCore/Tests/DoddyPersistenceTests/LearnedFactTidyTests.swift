import DoddyCore
@testable import DoddyPersistence
import Foundation
import GRDB
import XCTest

/// The background tidy of learned facts (`LearnedFactTidy`) on real SQLite: repeats merged into History with the
/// link, nothing added, no words changed, nothing with learning off, a second run changes nothing, the work per run is
/// capped, and a run told to stop keeps what it did.
final class LearnedFactTidyTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _date: Date
        init(_ date: Date) { _date = date }
        var date: Date {
            get { lock.withLock { _date } }
            set { lock.withLock { _date = newValue } }
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private var day: TimeInterval { 86_400 }

    private func make(_ clock: Clock) throws -> (repo: SQLiteLearnedFactRepository, database: DoddyDatabase) {
        let database = try DoddyDatabase.inMemory()
        return (SQLiteLearnedFactRepository(database: database, now: { clock.date }), database)
    }

    private func tidy(_ repo: SQLiteLearnedFactRepository, clock: Clock, limit: Int = LearnedFactTidy.standardMergeLimit) -> LearnedFactTidy {
        LearnedFactTidy(facts: repo, mergeLimit: limit, now: { clock.date })
    }

    /// Proposed and confirmed as a card's Save does, at the clock's time.
    private func confirmed(
        _ repo: SQLiteLearnedFactRepository, _ text: String, kind: LearnedFactKind = .preference,
        scope: LearningScope = .general
    ) async throws -> LearnedFact {
        let proposal = try FactProposal(
            kind: kind, value: text, scope: scope, confidence: 80,
            provenance: try LearningProvenance(proposer: .rule, reason: "preference", episodeDates: [t0]),
            sourceEpisodeIDs: [UUID().uuidString])
        let validated = try LearningPolicy.validate(
            .fact(proposal), environment: LearningEnvironment(connectionsPaused: false, sensitiveMode: false, isToolOn: { _ in true }),
            counts: .none, knownDigests: [], now: t0)
        let proposed = try await repo.propose(validated)
        return try await repo.confirm(id: proposed.id, exactText: text)
    }

    private func count(_ database: DoddyDatabase) throws -> Int {
        try database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM learned_facts") ?? 0 }
    }

    private func values(_ repo: SQLiteLearnedFactRepository) async throws -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: try await repo.list(status: nil).map { ($0.id, $0.value) })
    }

    // MARK: Repeats

    func testRepeatsAreMergedIntoHistoryWithTheLinkAndNothingIsAddedOrReworded() async throws {
        let clock = Clock(t0)
        let (repo, database) = try make(clock)
        let older = try await confirmed(repo, "I prefer tea in the morning.")
        clock.date = t0.addingTimeInterval(day)
        let newer = try await confirmed(repo, "i prefer TEA in the morning")
        let movedOld = try await confirmed(repo, "I live in Berlin", kind: .place)
        clock.date = t0.addingTimeInterval(2 * day)
        let movedNew = try await confirmed(repo, "I moved to Berlin", kind: .place)
        // Close, but not the same: kept apart.
        let york = try await confirmed(repo, "I work in New York", kind: .place)
        let jersey = try await confirmed(repo, "I work in New Jersey", kind: .place)
        let otherKind = try await confirmed(repo, "I prefer tea in the morning", kind: .routine)
        let otherScope = try await confirmed(repo, "I prefer tea in the morning", scope: .connection(.reminders))
        let rowsBefore = try count(database)
        let wordsBefore = try await values(repo)

        clock.date = t0.addingTimeInterval(3 * day)
        let report = try await tidy(repo, clock: clock).run(learningOn: true)

        XCTAssertEqual(report.outcome, .finished)
        XCTAssertEqual(Set(report.merged), [
            LearnedFactTidy.Merge(retired: older.id, kept: newer.id),
            LearnedFactTidy.Merge(retired: movedOld.id, kept: movedNew.id),
        ])
        for (retiredID, keptID) in [(older.id, newer.id), (movedOld.id, movedNew.id)] {
            let retired = try await repo.fact(id: retiredID)
            XCTAssertEqual(retired?.status, .retired, "kept under History, not deleted")
            XCTAssertEqual(retired?.replacedBy, keptID)
            let kept = try await repo.fact(id: keptID)
            XCTAssertEqual(kept?.status, .confirmed)
        }
        for untouched in [york, jersey, otherKind, otherScope] {
            let stored = try await repo.fact(id: untouched.id)
            XCTAssertEqual(stored, untouched)
        }
        XCTAssertEqual(try count(database), rowsBefore, "the tidy never adds or deletes a row")
        let wordsAfter = try await values(repo)
        XCTAssertEqual(wordsAfter, wordsBefore, "no fact's words change")
        // The person can still delete what was merged.
        try await repo.delete(id: older.id)
        let deleted = try await repo.fact(id: older.id)
        XCTAssertNil(deleted)
    }

    func testASecondRunChangesNothing() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        _ = try await confirmed(repo, "I prefer window seats")
        clock.date = t0.addingTimeInterval(day)
        _ = try await confirmed(repo, "I prefer window seats!")
        _ = try await confirmed(repo, "I prefer window seats")
        let first = try await tidy(repo, clock: clock).run(learningOn: true)
        XCTAssertEqual(first.merged.count, 2, "three repeats become one in use")
        let after = try await repo.list(status: nil)
        let second = try await tidy(repo, clock: clock).run(learningOn: true)
        XCTAssertEqual(second, LearnedFactTidy.Report(outcome: .finished, merged: [], dueForReview: []))
        let again = try await repo.list(status: nil)
        XCTAssertEqual(again, after)
        XCTAssertEqual(again.filter { $0.status == .confirmed }.count, 1)
    }

    // MARK: Learning off

    func testLearningOffReadsAndWritesNothing() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        _ = try await confirmed(repo, "I prefer tea")
        _ = try await confirmed(repo, "I prefer tea")
        let before = try await repo.list(status: nil)
        let report = try await tidy(repo, clock: clock).run(learningOn: false)
        XCTAssertEqual(report, .learningOff)
        let after = try await repo.list(status: nil)
        XCTAssertEqual(after, before)
    }

    // MARK: Bounded

    func testEachRunIsCappedAndTheNextRunCarriesOn() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        for index in 0..<5 {
            clock.date = t0.addingTimeInterval(Double(index) * 60)
            _ = try await confirmed(repo, "I prefer oat milk")
        }
        let first = try await tidy(repo, clock: clock, limit: 3).run(learningOn: true)
        XCTAssertEqual(first.outcome, .limitReached)
        XCTAssertEqual(first.merged.count, 3)
        let second = try await tidy(repo, clock: clock, limit: 3).run(learningOn: true)
        XCTAssertEqual(second.outcome, .finished)
        XCTAssertEqual(second.merged.count, 1)
        let inUse = try await repo.list(status: .confirmed)
        XCTAssertEqual(inUse.count, 1)
        let kept = try XCTUnwrap(inUse.first)
        let retired = try await repo.list(status: .retired)
        XCTAssertEqual(Set(retired.map(\.replacedBy)), [kept.id], "every repeat points at the one kept, the newest")
        XCTAssertEqual(kept.createdAt, t0.addingTimeInterval(4 * 60))
    }

    func testAStopKeepsWhatWasDone() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        for index in 0..<4 {
            clock.date = t0.addingTimeInterval(Double(index) * 60)
            _ = try await confirmed(repo, "I prefer the aisle")
        }
        // Allowed to start and to make one write, then iOS's time is up.
        let asked = Clock(.distantPast) // counts the questions through its date
        let report = try await tidy(repo, clock: clock).run(learningOn: true, shouldContinue: {
            asked.date = asked.date.addingTimeInterval(1)
            return asked.date <= Date.distantPast.addingTimeInterval(2)
        })
        XCTAssertEqual(report.outcome, .stoppedEarly)
        XCTAssertEqual(report.merged.count, 1)
        let retired = try await repo.list(status: .retired)
        XCTAssertEqual(retired.map(\.id), report.merged.map(\.retired), "the write made before the stop is kept")
        let rest = try await tidy(repo, clock: clock).run(learningOn: true)
        XCTAssertEqual(rest.merged.count, 2)
    }

    // MARK: "Still true?"

    func testFactsDueForReviewAreOnlyListed() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        let due = try await confirmed(repo, "I prefer early meetings")
        let fresh = try await confirmed(repo, "My sister is Anna", kind: .person)
        clock.date = t0.addingTimeInterval(366 * day) // a preference's year has passed; a person's has too
        let current = try await confirmed(repo, "I prefer late lunches")
        let report = try await tidy(repo, clock: clock).run(learningOn: true)
        XCTAssertEqual(report.merged, [])
        XCTAssertEqual(Set(report.dueForReview), [due.id, fresh.id])
        XCTAssertFalse(report.dueForReview.contains(current.id))
        let stored = try await repo.fact(id: due.id)
        XCTAssertEqual(stored, due, "a fact due for review is not changed")
    }

    func testARepeatDueForReviewIsMergedIntoTheCurrentOne() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        let old = try await confirmed(repo, "I prefer early meetings")
        clock.date = t0.addingTimeInterval(366 * day)
        let current = try await confirmed(repo, "I prefer early meetings")
        let report = try await tidy(repo, clock: clock).run(learningOn: true)
        XCTAssertEqual(report.merged, [LearnedFactTidy.Merge(retired: old.id, kept: current.id)])
        XCTAssertEqual(report.dueForReview, [], "the retired one is no longer asked about")
    }

    // MARK: The rules alone

    func testOnlyConfirmedFactsTakePart() async throws {
        let clock = Clock(t0)
        let (repo, _) = try make(clock)
        let kept = try await confirmed(repo, "I prefer tea")
        let retired = try await repo.retire(id: try await confirmed(repo, "I prefer tea").id)
        let all = try await repo.list(status: nil)
        XCTAssertEqual(LearnedFactTidy.plan(all), [])
        XCTAssertEqual(retired.status, .retired)
        XCTAssertEqual(kept.status, .confirmed)
    }
}
