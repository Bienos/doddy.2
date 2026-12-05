import DoddyCore
@testable import DoddyPersistence
import Foundation
import XCTest

/// DOD-09 end to end on real SQLite: a "No" on a card, recorded from "What Doddy did", holds a
/// routine card back until the user has said yes to that tool clearly more often.
final class LearningDeclinesServiceTests: XCTestCase {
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

    private func record(_ service: LearningService, _ tool: String, _ outcome: ActivityOutcome, session: String, at date: Date, clock: Clock) async {
        let original = clock.date
        defer { clock.date = original }
        clock.date = date
        let entry = ActivityEntry(at: date, app: .reminders, title: tool, detail: "x", outcome: outcome, tool: tool)
        let failures = await service.recordActivity(entry, previous: nil, recent: [], sessionID: session)
        XCTAssertEqual(failures, [])
    }

    func testADeclinedStepHoldsTheRoutineCardBackUntilMoreYes() async throws {
        let clock = Clock(noon)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let database = try DoddyDatabase.inMemory()
        let service = LearningService(
            facts: SQLiteLearnedFactRepository(database: database, now: { clock.date }),
            procedures: SQLiteProcedureRepository(database: database, now: { clock.date }),
            outcomes: SQLiteOutcomeEventRepository(database: database),
            now: { clock.date }, calendar: calendar)
        let moment = LearningMoment(learningOn: true, connectionsPaused: false, connectionsOn: [.reminders, .timers], isPrivate: false)
        let tools = [VoiceToolName.createReminder, VoiceToolName.setTimer]
        func conversation(daysAgo: Int) async {
            for (index, tool) in tools.enumerated() {
                let at = noon.addingTimeInterval(-Double(daysAgo) * day - 3_600 + Double(index) * 60)
                await record(service, tool, .done, session: "c\(daysAgo)", at: at, clock: clock)
            }
        }

        await record(service, VoiceToolName.setTimer, .declined, session: "no", at: noon.addingTimeInterval(-10 * day), clock: clock)
        for daysAgo in [0, 1, 2] { await conversation(daysAgo: daysAgo) }
        let held = try await service.proposeAfterConversation(leftoverSuggestions: [], moment: moment)
        XCTAssertEqual(held, [], "three yeses against one no is not enough")
        let stored = try await service.procedures.list(status: nil)
        XCTAssertEqual(stored, [], "a held-back routine is not stored either")

        await conversation(daysAgo: 3)
        let cards = try await service.proposeAfterConversation(leftoverSuggestions: [], moment: moment)
        guard case .procedure(let procedure) = try XCTUnwrap(cards.first) else { return XCTFail("expected a routine card") }
        XCTAssertEqual(procedure.steps.map(\.toolName), tools)
        XCTAssertEqual(procedure.status, .proposed)
    }
}
