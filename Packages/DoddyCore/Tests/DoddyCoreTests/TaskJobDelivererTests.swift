import XCTest
@testable import DoddyCore

// The rule that a finished task's result is spoken once, only into a live and quiet conversation, and recorded on the
// server only after the voice had it (decision 2026-12-12-one-task-door).

final class TaskJobDelivererTests: XCTestCase {
    private func task(_ id: UUID = UUID(), state: String = "done", delivery: String = "pending", spoken: String = "Trattoria Roma ma wolny stolik.",
                      proposal: String? = nil) throws -> TaskJobSnapshot {
        let proposals = proposal.map { #","proposals":[\#($0)]"# } ?? ""
        let json = """
        {"id":"\(id.uuidString.lowercased())","title":"stolik","words":"znajdź stolik","language":"pl","speed":"quick","revision":1,
         "delivery":"\(delivery)","state":"\(state)","createdAt":"2026-12-12T05:19:28.731Z","finishedAt":"2026-12-12T05:19:28.748Z",
         "result":{"answer":"Jest.","checkedAt":"2026-12-12T10:00:00.000Z","next":[],"sections":[],"sources":[],"spoken":"\(spoken)"\(proposals)}}
        """
        return try JSONDecoder().decode(TaskJobSnapshot.self, from: Data(json.utf8))
    }

    private func deliverer(_ source: DelivererSource, _ speaker: DelivererSpeaker, live: Bool = true, quiet: Bool = true) -> TaskJobDeliverer {
        TaskJobDeliverer(source: source, speaker: speaker, state: { (live: live, quiet: quiet) })
    }

    func testAReadyResultIsSpokenOnceAndThenRecorded() async throws {
        let ready = try task(proposal: #"{"kind":"open_link","say":"Otworzyć stronę?","url":"https://example.com/stolik"}"#)
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready])
        let speaker = DelivererSpeaker()
        let d = deliverer(source, speaker)
        let outcome = await d.tick()
        XCTAssertEqual(outcome, .spoke(ready))
        let said = await speaker.said
        XCTAssertEqual(said.count, 1)
        XCTAssertTrue(said[0].contains("Trattoria Roma ma wolny stolik."))
        let marked = await source.marked
        XCTAssertEqual(marked, [ready.id])
        // The server has it now, so the next look finds nothing and nothing is said again.
        await source.setPending([])
        let again = await d.tick()
        XCTAssertEqual(again, .nothing)
        let saidAfter = await speaker.said
        XCTAssertEqual(saidAfter.count, 1)
    }

    func testNothingIsSpokenWhileSomeoneIsTalking() async throws {
        let ready = try task()
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready])
        let speaker = DelivererSpeaker()
        let outcome = await deliverer(source, speaker, quiet: false).tick()
        XCTAssertEqual(outcome, .waiting)
        let said = await speaker.said
        XCTAssertTrue(said.isEmpty)
        let marked = await source.marked
        XCTAssertTrue(marked.isEmpty, "not recorded as delivered when it wasn't said")
    }

    func testWithNoLiveConversationItStaysInMessages() async throws {
        let ready = try task()
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready])
        let speaker = DelivererSpeaker()
        let outcome = await deliverer(source, speaker, live: false).tick()
        XCTAssertEqual(outcome, .leftForMessages)
        let said = await speaker.said
        XCTAssertTrue(said.isEmpty)
        let marked = await source.marked
        XCTAssertTrue(marked.isEmpty)
    }

    func testAResultReplacedSinceTheListWasFetchedIsNeverSpoken() async throws {
        let ready = try task()
        let dropped = try task(ready.id, delivery: "dropped")
        let source = DelivererSource(pending: [ready], fresh: [ready.id: dropped])
        let speaker = DelivererSpeaker()
        let outcome = await deliverer(source, speaker).tick()
        XCTAssertEqual(outcome, .nothing)
        let said = await speaker.said
        XCTAssertTrue(said.isEmpty, "the server dropped it between the list and the speaking")
    }

    func testAVoiceThatRefusesTheTextLeavesItPendingForTheNextTick() async throws {
        let ready = try task()
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready])
        let speaker = DelivererSpeaker(fails: true)
        let d = deliverer(source, speaker)
        let first = await d.tick()
        XCTAssertEqual(first, .failed)
        let marked = await source.marked
        XCTAssertTrue(marked.isEmpty, "never recorded as delivered when the voice didn't take it")
        await speaker.setFails(false)
        let second = await d.tick()
        XCTAssertEqual(second, .spoke(ready))
    }

    func testWhenTheServerCannotBeToldTheTextIsNeverSpokenAgain() async throws {
        let ready = try task()
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready], markFails: true)
        let speaker = DelivererSpeaker()
        let d = deliverer(source, speaker)
        let first = await d.tick()
        XCTAssertEqual(first, .spokeButNotRecorded(ready))
        // The server still lists it as pending; the next tick only retries the telling.
        let second = await d.tick()
        XCTAssertEqual(second, .spokeButNotRecorded(ready))
        await source.setMarkFails(false)
        let third = await d.tick()
        XCTAssertEqual(third, .spoke(ready))
        let said = await speaker.said
        XCTAssertEqual(said.count, 1, "spoken exactly once across all three ticks")
    }

    func testAServerThatNoLongerWantsItRecordedEndsTheRetry() async throws {
        let ready = try task()
        let source = DelivererSource(pending: [ready], fresh: [ready.id: ready], markFails: true)
        let speaker = DelivererSpeaker()
        let d = deliverer(source, speaker)
        _ = await d.tick()
        await source.setMarkError(TaskJobError.staleResult)
        await source.setPending([])
        let outcome = await d.tick()
        XCTAssertEqual(outcome, .nothing, "replaced meanwhile: no more retries, nothing else waiting")
        let said = await speaker.said
        XCTAssertEqual(said.count, 1)
    }

    func testAnUnreadableServerIsAFailureNotASpeakingOrASilence() async throws {
        let source = DelivererSource(pending: [], fresh: [:], listFails: true)
        let speaker = DelivererSpeaker()
        let outcome = await deliverer(source, speaker).tick()
        XCTAssertEqual(outcome, .failed)
        let said = await speaker.said
        XCTAssertTrue(said.isEmpty)
    }

    func testTheOldestOfSeveralIsSpokenFirstAndTheOthersWaitForTheNextTick() async throws {
        let a = try task()
        let b = try task()
        let source = DelivererSource(pending: [a, b], fresh: [a.id: a, b.id: b])
        let speaker = DelivererSpeaker()
        let d = deliverer(source, speaker)
        let first = await d.tick()
        guard case .spoke = first else { return XCTFail("expected one result spoken, got \(first)") }
        let said = await speaker.said
        XCTAssertEqual(said.count, 1, "one result per tick")
    }
}

private actor DelivererSource: TaskJobSource {
    private var pending: [TaskJobSnapshot]
    private let fresh: [UUID: TaskJobSnapshot]
    private var markFails: Bool
    private var markError: (any Error)?
    private let listFails: Bool
    private(set) var marked: [UUID] = []

    init(pending: [TaskJobSnapshot], fresh: [UUID: TaskJobSnapshot], markFails: Bool = false, listFails: Bool = false) {
        self.pending = pending
        self.fresh = fresh
        self.markFails = markFails
        self.listFails = listFails
    }

    func setPending(_ list: [TaskJobSnapshot]) { pending = list }
    func setMarkFails(_ value: Bool) { markFails = value; markError = nil }
    func setMarkError(_ error: any Error) { markError = error }

    func pendingTasks() async throws -> [TaskJobSnapshot] {
        if listFails { throw TaskJobError.server(.offline) }
        return pending
    }

    func taskSnapshot(_ id: UUID) async throws -> TaskJobSnapshot {
        guard let task = fresh[id] else { throw TaskJobError.notFound }
        return task
    }

    func markTaskDelivered(_ id: UUID, how: TaskJobDeliveryHow) async throws -> TaskJobDelivery {
        if let markError { throw markError }
        if markFails { throw TaskJobError.server(.offline) }
        marked.append(id)
        pending.removeAll { $0.id == id }
        return .spoken
    }
}

private actor DelivererSpeaker: TaskJobSpeaker {
    private var fails: Bool
    private(set) var said: [String] = []
    init(fails: Bool = false) { self.fails = fails }
    func setFails(_ value: Bool) { fails = value }
    func say(_ text: String) async throws {
        if fails { throw URLError(.cannotConnectToHost) }
        said.append(text)
    }
}
