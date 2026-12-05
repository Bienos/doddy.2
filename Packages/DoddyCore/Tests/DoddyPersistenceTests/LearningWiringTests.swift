import DoddyCore
@testable import DoddyPersistence
import Foundation
import XCTest

/// The learning that exists, wired (DOD-02, DOD-06, DOD-09, DOD-10), against the real SQLite store:
/// - one entry point after a conversation, where a fact takes exactly one path: kept quietly only with learning on and
///   the person's yes to quiet memory, otherwise offered on a card; never both, nothing with learning off;
/// - a fact a newer one changes is retired, not deleted, with the newer fact's id, and never reaches a conversation;
/// - a fact past its review date is not used as true; the person's yes renews it, their no retires it.
final class LearningWiringTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _date: Date
        init(_ date: Date) { _date = date }
        var date: Date {
            get { lock.withLock { _date } }
            set { lock.withLock { _date = newValue } }
        }
    }

    private let noon = Date(timeIntervalSince1970: 1_760_000_000)
    private let day: TimeInterval = 86_400

    private func make(_ clock: Clock) throws -> LearningService {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let database = try DoddyDatabase.inMemory()
        return LearningService(
            facts: SQLiteLearnedFactRepository(database: database, now: { clock.date }),
            procedures: SQLiteProcedureRepository(database: database, now: { clock.date }),
            outcomes: SQLiteOutcomeEventRepository(database: database),
            now: { clock.date }, calendar: utc)
    }

    private func moment(on: Bool, quietly: Bool, isPrivate: Bool = false) -> LearningMoment {
        LearningMoment(learningOn: on, connectionsPaused: false, connectionsOn: [], isPrivate: isPrivate, keepsQuietly: quietly)
    }

    /// `XCTUnwrap` takes an autoclosure, which can't hold an `await`.
    private func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }

    private let said = [SaveSuggestion(id: 1, text: "I prefer reminders at 9:00", reason: .preference)]

    private func context(_ service: LearningService) async throws -> String {
        try await service.voiceContext(shared: true, connectionsOn: [], connectionsPaused: false)
    }

    // MARK: Quiet memory or a card, never both

    func testWithBothSwitchesOnTheFactIsKeptQuietlyAndNoCardAsksAboutIt() async throws {
        let service = try make(Clock(noon))
        let result = try await service.afterConversation(suggestions: said, moment: moment(on: true, quietly: true))
        XCTAssertEqual(result.kept.map(\.value), ["I prefer reminders at 9:00"])
        XCTAssertTrue(result.kept.allSatisfy { $0.status == .confirmed && $0.provenance.keptQuietly })
        XCTAssertFalse(result.cards.contains { if case .fact = $0 { true } else { false } }, "never both")
        let proposed = try await service.facts.list(status: .proposed)
        XCTAssertEqual(proposed, [], "no card row either")
        // What was returned is what the store holds.
        let stored = try await service.facts.list(status: .confirmed)
        XCTAssertEqual(stored, result.kept)
    }

    func testWithQuietMemoryOffTheFactIsOnlyOfferedOnACard() async throws {
        let service = try make(Clock(noon))
        let result = try await service.afterConversation(suggestions: said, moment: moment(on: true, quietly: false))
        XCTAssertEqual(result.kept, [])
        XCTAssertEqual(result.cards.map(\.shownText), ["I prefer reminders at 9:00"])
        let confirmed = try await service.facts.list(status: .confirmed)
        XCTAssertEqual(confirmed, [], "nothing is kept until the person taps Save")
    }

    func testWithLearningOffNothingIsKeptOrOfferedEvenWithQuietMemoryOn() async throws {
        let service = try make(Clock(noon))
        let result = try await service.afterConversation(suggestions: said, moment: moment(on: false, quietly: true))
        XCTAssertEqual(result, .nothing)
        let rows = try await service.facts.list(status: nil)
        XCTAssertEqual(rows, [])
    }

    func testAPrivateConversationKeepsAndOffersNothing() async throws {
        let service = try make(Clock(noon))
        let result = try await service.afterConversation(
            suggestions: said, moment: moment(on: true, quietly: true, isPrivate: true))
        XCTAssertEqual(result, .nothing)
        let rows = try await service.facts.list(status: nil)
        XCTAssertEqual(rows, [])
    }

    // MARK: A changed fact is retired, not deleted

    func testAChangedFactIsRetiredWithALinkToTheNewOneAndNeverSent() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let first = try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "I live in Warsaw now", reason: .personalFact)], moment: moment(on: true, quietly: true))
        let warsaw = try XCTUnwrap(first.kept.first)
        clock.date = noon.addingTimeInterval(3_600)
        let second = try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "I live in Berlin now", reason: .personalFact)], moment: moment(on: true, quietly: true))
        let berlin = try XCTUnwrap(second.kept.first)

        let stored = try await service.facts.fact(id: warsaw.id)
        let old = try XCTUnwrap(stored, "kept, not deleted")
        XCTAssertEqual(old.status, .retired)
        XCTAssertEqual(old.replacedBy, berlin.id)
        XCTAssertEqual(old.updatedAt, DoddyDatabase.truncatedToMilliseconds(clock.date), "the date it was replaced")
        let text = try await context(service)
        XCTAssertTrue(text.contains("Berlin"))
        XCTAssertFalse(text.contains("Warsaw"))
        let export = String(decoding: try await service.facts.export(), as: UTF8.self)
        XCTAssertTrue(export.contains(#""replacedBy":"\#(berlin.id.uuidString)""#), "the link is in the export too")
    }

    func testDeletingTheNewerFactClearsTheLinkAndKeepsTheHistory() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let warsaw = try unwrap(try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "I live in Warsaw now", reason: .personalFact)],
            moment: moment(on: true, quietly: true)).kept.first)
        clock.date = noon.addingTimeInterval(3_600)
        let berlin = try unwrap(try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "I live in Berlin now", reason: .personalFact)],
            moment: moment(on: true, quietly: true)).kept.first)
        try await service.facts.delete(id: berlin.id)
        let storedOld = try await service.facts.fact(id: warsaw.id)
        let old = try XCTUnwrap(storedOld)
        XCTAssertEqual(old.status, .retired, "still history, still out of use")
        XCTAssertNil(old.replacedBy)
        // And the history entry is deletable for real.
        try await service.facts.delete(id: warsaw.id)
        let gone = try await service.facts.fact(id: warsaw.id)
        XCTAssertNil(gone)
    }

    func testRetiringWithAReplacementNeedsTwoConfirmedFacts() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let card = try unwrap(try await service.afterConversation(suggestions: said, moment: moment(on: true, quietly: false)).cards.first)
        guard case .fact(let proposed) = card else { return XCTFail("a fact card") }
        let kept = try unwrap(try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "I live in Warsaw now", reason: .personalFact)],
            moment: moment(on: true, quietly: true)).kept.first)
        do {
            _ = try await service.facts.retire(id: kept.id, replacedBy: proposed.id)
            XCTFail("a proposal that was never confirmed can't replace anything")
        } catch {
            XCTAssertEqual(error as? LearningStoreError, .wrongStatus(proposed.id, .proposed))
        }
        do {
            _ = try await service.facts.retire(id: proposed.id, replacedBy: kept.id)
            XCTFail("only a confirmed fact is retired")
        } catch {
            XCTAssertEqual(error as? LearningStoreError, .wrongStatus(proposed.id, .proposed))
        }
        let unchanged = try await service.facts.fact(id: kept.id)
        XCTAssertEqual(unchanged?.status, .confirmed)
    }

    func testTheDatabaseRefusesALinkOnAFactThatIsNotRetired() throws {
        let database = try DoddyDatabase.inMemory()
        XCTAssertThrowsError(try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO learned_facts (id, kind, value, search_text, scope, confidence, provenance_json,
                    source_episode_ids_json, evidence_digest, status, created_at_ms, updated_at_ms, confirmed_at_ms,
                    replaced_by_id)
                VALUES ('a', 'fact', 'x', 'x', 'general', 50, '{}', '[]', 'd', 'confirmed', 1, 1, 1, NULL)
                """)
            try db.execute(sql: """
                INSERT INTO learned_facts (id, kind, value, search_text, scope, confidence, provenance_json,
                    source_episode_ids_json, evidence_digest, status, created_at_ms, updated_at_ms, confirmed_at_ms,
                    replaced_by_id)
                VALUES ('b', 'fact', 'y', 'y', 'general', 50, '{}', '[]', 'e', 'confirmed', 1, 1, 1, 'a')
                """)
        })
    }

    // MARK: "Still true?"

    func testYesRenewsAFactPastItsReviewDate() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let card = try unwrap(try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "My sister Marta lives in Gdańsk", reason: .personalFact)],
            moment: moment(on: true, quietly: false)).cards.first)
        guard case .fact(let marta) = try await service.confirm(card) else { return XCTFail("a fact") }
        clock.date = noon.addingTimeInterval(400 * day)
        let dueText = try await context(service)
        XCTAssertTrue(dueText.contains("Due for a check"))
        XCTAssertFalse(dueText.contains("The user confirmed these"), "not used as true while due")

        let renewed = try await service.answerReview(fact: marta, stillTrue: true)
        XCTAssertEqual(renewed.status, .confirmed)
        XCTAssertEqual(renewed.confirmedAt, DoddyDatabase.truncatedToMilliseconds(clock.date))
        XCTAssertFalse(renewed.needsReview(at: clock.date))
        let text = try await context(service)
        XCTAssertTrue(text.contains("The user confirmed these"))
        XCTAssertTrue(text.contains("Marta"))
        XCTAssertFalse(text.contains("Due for a check"))
    }

    func testNoRetiresAFactPastItsReviewDateAndCountsNoCorrection() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let kept = try unwrap(try await service.afterConversation(
            suggestions: said, moment: moment(on: true, quietly: true)).kept.first)
        clock.date = noon.addingTimeInterval(366 * day)
        let retired = try await service.answerReview(fact: kept, stillTrue: false)
        XCTAssertEqual(retired.status, .retired)
        XCTAssertNil(retired.replacedBy)
        let stillThere = try await service.facts.fact(id: kept.id)
        XCTAssertEqual(stillThere?.status, .retired, "kept under History, not deleted")
        let text = try await context(service)
        XCTAssertFalse(text.contains("9:00"))
        let metrics = try await service.metrics()
        XCTAssertEqual(metrics.correctionsThisWeek, 0, "a fact that changed is not Doddy being wrong")
    }

    func testOnlyAFactThatIsDueCanBeAnswered() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let kept = try unwrap(try await service.afterConversation(
            suggestions: said, moment: moment(on: true, quietly: true)).kept.first)
        do {
            _ = try await service.answerReview(fact: kept, stillTrue: false)
            XCTFail("not due yet")
        } catch {
            XCTAssertEqual(error as? LearningStoreError, .wrongStatus(kept.id, .confirmed))
        }
        let unchanged = try await service.facts.fact(id: kept.id)
        XCTAssertEqual(unchanged, kept)
    }

    func testAFactPastItsReviewDateIsNotFoundByRecall() async throws {
        let clock = Clock(noon)
        let service = try make(clock)
        let card = try unwrap(try await service.afterConversation(
            suggestions: [SaveSuggestion(id: 1, text: "My sister Marta lives in Gdańsk", reason: .personalFact)],
            moment: moment(on: true, quietly: false)).cards.first)
        _ = try await service.confirm(card)
        let fresh = try await service.facts.query("Marta", limit: 5)
        XCTAssertEqual(fresh.count, 1)
        clock.date = noon.addingTimeInterval(400 * day)
        let due = try await service.facts.query("Marta", limit: 5)
        XCTAssertEqual(due, [])
    }
}
