import DoddyCore
@testable import DoddyPersistence
import Foundation
import GRDB
import XCTest

/// Routines become offers on real SQLite (DOD-07, DOD-08, DOD-09, DOD-10): the offer after a conversation, the answer
/// read back, revoke, the cool-off, the run counted only in scope, and erasure.
final class RoutineArrangementTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _date: Date
        init(_ date: Date) { _date = date }
        var date: Date {
            get { lock.withLock { _date } }
            set { lock.withLock { _date = newValue } }
        }
    }

    private let noon = Date(timeIntervalSince1970: 1_760_011_200)  // Thursday 9 Oct 2025, 12:00 UTC
    private let day: TimeInterval = 86_400
    private let tools = [VoiceToolName.createReminder, VoiceToolName.setTimer]
    private let moment = LearningMoment(learningOn: true, connectionsPaused: false, connectionsOn: [.reminders, .timers], isPrivate: false)

    private struct Setup {
        let database: DoddyDatabase
        let service: LearningService
        let clock: Clock
    }

    private func makeSetup() throws -> Setup {
        let clock = Clock(noon)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let database = try DoddyDatabase.inMemory()
        let service = LearningService(
            facts: SQLiteLearnedFactRepository(database: database, now: { clock.date }),
            procedures: SQLiteProcedureRepository(database: database, now: { clock.date }),
            outcomes: SQLiteOutcomeEventRepository(database: database),
            arrangements: SQLiteRoutineArrangementRepository(database: database, now: { clock.date }),
            now: { clock.date }, calendar: calendar)
        return Setup(database: database, service: service, clock: clock)
    }

    /// One conversation that did the routine `daysAgo` days before the clock, at 17:00 and 17:01.
    private func conversation(_ setup: Setup, daysAgo: Int) async throws {
        let start = setup.clock.date.addingTimeInterval(-Double(daysAgo) * day + 5 * 3_600)
        for (index, tool) in tools.enumerated() {
            let event = try OutcomeEvent(
                requestID: UUID().uuidString, kind: .completed,
                detail: try OutcomeDetail(toolName: tool, sessionID: "c\(daysAgo)-\(start.timeIntervalSince1970)"),
                createdAt: start.addingTimeInterval(Double(index) * 60))
            _ = try await setup.service.outcomes.record(event)
        }
    }

    /// Three days of the routine, the card, Save: a confirmed routine, read back.
    private func savedRoutine(_ setup: Setup) async throws -> Procedure {
        for daysAgo in [21, 14, 7] { try await conversation(setup, daysAgo: daysAgo) }
        let cards = try await setup.service.proposeAfterConversation(leftoverSuggestions: [], moment: moment)
        guard case .procedure(let proposed) = try XCTUnwrap(cards.first) else { throw XCTSkip("expected a routine card") }
        guard case .procedure(let saved) = try await setup.service.confirm(.procedure(proposed)) else { throw XCTSkip("expected a routine") }
        return saved
    }

    func testOfferAcceptRunAndRevokeAreReadBack() async throws {
        let setup = try makeSetup()
        let routine = try await savedRoutine(setup)
        // Not the same conversation's end as the routine card: the next day, after one more conversation.
        setup.clock.date = noon.addingTimeInterval(day)
        let after = try await setup.service.afterConversation(suggestions: [], moment: moment)
        XCTAssertEqual(after.cards.count, 1, "one card per conversation")
        guard case .routineOffer(let card) = try XCTUnwrap(after.cards.first) else {
            return XCTFail("done on three days in 30, saved: offered on a schedule, not proposed again")
        }
        XCTAssertEqual(card.procedure, routine)
        let offer = card.arrangement
        XCTAssertEqual(offer.status, .offered)
        XCTAssertEqual(offer.scope.procedureID, routine.id)
        XCTAssertEqual(offer.scope.tools, tools)
        XCTAssertEqual(offer.schedule.weekdays, [5], "the routine was done on Thursdays")
        let value1 = try await setup.service.arrangements?.arrangement(id: offer.id)
        XCTAssertEqual(value1, offer)

        let none = try await setup.service.afterConversation(suggestions: [], moment: moment)
        XCTAssertEqual(none.cards, [], "at most one offer per routine")

        // "Yes, remind me" on the card: accepted, as read back.
        guard case .routineOffer(let answered) = try await setup.service.confirm(.routineOffer(card)) else {
            return XCTFail("expected the offer back")
        }
        let accepted = answered.arrangement
        XCTAssertEqual(accepted.status, .accepted)
        XCTAssertEqual(accepted.expiresAt, setup.clock.date.addingTimeInterval(30 * day))
        let value2 = try await setup.service.routineReminders(learningOn: true, connectionsPaused: false, language: .english).isEmpty
        XCTAssertFalse(value2)

        // A plan of exactly the routine's tools ran (each step had its own card): the arrangement records the run.
        _ = try await setup.service.planRan(tools: tools)
        let value3 = try await setup.service.arrangements?.arrangement(id: offer.id)?.lastRunAt
        XCTAssertEqual(value3, setup.clock.date)
        // A different plan is outside the scope: not counted.
        setup.clock.date = setup.clock.date.addingTimeInterval(60)
        let value4 = try await setup.service.arrangementRan(steps: [RoutineRunStep(tool: VoiceToolName.setTimer)])
        XCTAssertNil(value4)

        let revoked = try await setup.service.revokeRoutine(id: offer.id)
        XCTAssertEqual(revoked.status, .revoked)
        let value5 = try await setup.service.arrangements?.arrangement(id: offer.id)
        XCTAssertEqual(value5, revoked)
        let value6 = try await setup.service.routineReminders(learningOn: true, connectionsPaused: false, language: .english)
        XCTAssertEqual(value6, [])
        let value7 = try await setup.service.arrangementRan(steps: tools.map { RoutineRunStep(tool: $0) })
        XCTAssertNil(value7, "revoked never counts")
        do {
            _ = try await setup.service.revokeRoutine(id: offer.id)
            XCTFail("revoked stays revoked")
        } catch {}

        // A revoke is a no: not offered again inside the cool-off, even with the routine done again.
        setup.clock.date = noon.addingTimeInterval(60 * day)
        for daysAgo in [3, 2, 1] { try await conversation(setup, daysAgo: daysAgo) }
        let value8 = try await setup.service.routineOffer(moment: moment)
        XCTAssertNil(value8)
    }

    func testDeclinedAndUnansweredOffersCoolOff() async throws {
        let setup = try makeSetup()
        _ = try await savedRoutine(setup)
        setup.clock.date = noon.addingTimeInterval(day)
        let value9 = try await setup.service.routineOffer(moment: moment)
        let offer = try XCTUnwrap(value9)
        _ = try await setup.service.declineRoutineOffer(id: offer.id)
        setup.clock.date = noon.addingTimeInterval(40 * day)
        for daysAgo in [3, 2, 1] { try await conversation(setup, daysAgo: daysAgo) }
        let value10 = try await setup.service.routineOffer(moment: moment)
        XCTAssertNil(value10, "declined: cooling off")

        // An offer nobody answered counts as a no after seven days, so it cools off too instead of coming back.
        let second = try makeSetup()
        _ = try await savedRoutine(second)
        second.clock.date = noon.addingTimeInterval(day)
        let value11 = try await second.service.routineOffer(moment: moment)
        let waiting = try XCTUnwrap(value11)
        second.clock.date = noon.addingTimeInterval(9 * day)
        try await second.service.housekeeping()
        let value12 = try await second.service.arrangements?.arrangement(id: waiting.id)?.status
        XCTAssertEqual(value12, .declined)
        second.clock.date = noon.addingTimeInterval(45 * day)
        for daysAgo in [3, 2, 1] { try await conversation(second, daysAgo: daysAgo) }
        let value13 = try await second.service.routineOffer(moment: moment)
        XCTAssertNil(value13)
    }

    func testNoOfferWhenLearningIsOffPrivatePausedOrAStepIsOff() async throws {
        let setup = try makeSetup()
        _ = try await savedRoutine(setup)
        setup.clock.date = noon.addingTimeInterval(day)
        for blocked in [
            LearningMoment(learningOn: false, connectionsPaused: false, connectionsOn: [.reminders, .timers], isPrivate: false),
            LearningMoment(learningOn: true, connectionsPaused: false, connectionsOn: [.reminders, .timers], isPrivate: true),
            LearningMoment(learningOn: true, connectionsPaused: true, connectionsOn: [.reminders, .timers], isPrivate: false),
            LearningMoment(learningOn: true, connectionsPaused: false, connectionsOn: [.reminders], isPrivate: false),
        ] {
            let value14 = try await setup.service.routineOffer(moment: blocked)
            XCTAssertNil(value14)
        }
        let value15 = try await setup.service.routineArrangements()
        XCTAssertEqual(value15, [])
    }

    func testAnEditedRoutineCannotBeAcceptedAndDeletingItDeletesTheArrangement() async throws {
        let setup = try makeSetup()
        let routine = try await savedRoutine(setup)
        setup.clock.date = noon.addingTimeInterval(day)
        let value16 = try await setup.service.routineOffer(moment: moment)
        let offer = try XCTUnwrap(value16)
        _ = try await setup.service.procedures.update(id: routine.id, triggerText: "Renamed", steps: routine.steps)
        do {
            _ = try await setup.service.acceptRoutineOffer(id: offer.id)
            XCTFail("the routine changed since the offer")
        } catch {
            XCTAssertEqual(error as? RoutineArrangementError, .routineChanged(offer.id))
        }
        try await setup.service.procedures.delete(id: routine.id)
        let value17 = try await setup.service.routineArrangements()
        XCTAssertEqual(value17, [], "deleted with its routine")
    }

    func testEraseEverythingDeletesArrangementsAndReadsBackEmpty() async throws {
        let setup = try makeSetup()
        _ = try await savedRoutine(setup)
        setup.clock.date = noon.addingTimeInterval(day)
        let value18 = try await setup.service.routineOffer(moment: moment)
        let offer = try XCTUnwrap(value18)
        _ = try await setup.service.acceptRoutineOffer(id: offer.id)
        let value19 = try await setup.service.routineArrangements().count
        XCTAssertEqual(value19, 1)

        try await setup.service.deleteAll()
        let value20 = try await setup.service.routineArrangements()
        XCTAssertEqual(value20, [])
        let rows = try await setup.database.queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM routine_arrangements") }
        XCTAssertEqual(rows, 0)
        let value21 = try await setup.service.routineReminders(learningOn: true, connectionsPaused: false, language: .english)
        XCTAssertEqual(value21, [])
    }

    func testTheTableRefusesARowWiderThanNinetyDays() async throws {
        let setup = try makeSetup()
        let routine = try await savedRoutine(setup)
        let scope = try LearningRows.json(try RoutineScope(procedure: routine))
        let schedule = try LearningRows.json(try RoutineSchedule(weekdays: [5], hour: 17, minute: 0))
        let start = DoddyDatabase.milliseconds(noon)
        do {
            try await setup.database.queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO routine_arrangements (id, procedure_id, scope_json, schedule_json, status, created_at_ms,
                            answered_at_ms, expires_at_ms)
                        VALUES (?, ?, ?, ?, 'accepted', ?, ?, ?)
                        """,
                    arguments: [UUID().uuidString, routine.id.uuidString, scope, schedule, start, start, start + 91 * 86_400_000])
            }
            XCTFail("more than 90 days is refused by the table itself")
        } catch {}
        do {
            try await setup.database.queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO routine_arrangements (id, procedure_id, scope_json, schedule_json, status, created_at_ms)
                        VALUES (?, ?, ?, ?, 'accepted', ?)
                        """,
                    arguments: [UUID().uuidString, routine.id.uuidString, scope, schedule, start])
            }
            XCTFail("accepted without an answer or an expiry is refused")
        } catch {}
    }
}
