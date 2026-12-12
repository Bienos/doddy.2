import XCTest
@testable import DoddyCore

// `do_task`, the agent's one tool for handing work over (decision 2026-12-12-one-task-door): what it accepts, what it
// sends to the server and what the agent is told back.

final class TaskJobToolTests: XCTestCase {
    private func params(_ json: String) -> Data { Data(json.utf8) }

    private func started(_ speed: TaskJobSpeed = .quick, revision: Int = 1, duplicate: Bool = false, id: UUID = UUID()) throws -> TaskJobStarted {
        let json = #"{"id":"\#(id.uuidString.lowercased())","state":"queued","speed":"\#(speed.rawValue)","revision":\#(revision),"duplicate":\#(duplicate)}"#
        return try JSONDecoder().decode(TaskJobStarted.self, from: Data(json.utf8))
    }

    // MARK: Parsing

    func testTheWordsAreKeptAndTheSpeedIsRead() throws {
        let call = try TaskJobToolCall.parse(parametersJSON: params(#"{"words":"  znajdź stolik na sobotę  ","speed":"quick","language":"PL","brief":"Dla dwojga."}"#)).get()
        XCTAssertEqual(call.words, "znajdź stolik na sobotę")
        XCTAssertEqual(call.speed, .quick)
        XCTAssertEqual(call.language, "pl")
        XCTAssertEqual(call.brief, "Dla dwojga.")
        XCTAssertFalse(call.replacesPrevious)
    }

    func testAMissingOrUnknownSpeedIsTheSlowerSafeOne() throws {
        XCTAssertEqual(try TaskJobToolCall.parse(parametersJSON: params(#"{"words":"plan weekendu"}"#)).get().speed, .deep)
        XCTAssertEqual(try TaskJobToolCall.parse(parametersJSON: params(#"{"words":"plan weekendu","speed":"instant"}"#)).get().speed, .deep)
        XCTAssertEqual(try TaskJobToolCall.parse(parametersJSON: params(#"{"words":"x"}"#)).get().language, "pl", "Polish unless said otherwise")
    }

    func testReplacesPreviousIsReadFromItsSnakeCaseName() throws {
        let call = try TaskJobToolCall.parse(parametersJSON: params(#"{"words":"jednak w niedzielę","replaces_previous":true}"#)).get()
        XCTAssertTrue(call.replacesPrevious)
    }

    func testBadCallsAreRefusedWithTheirReasons() {
        func issues(_ json: String) -> [TaskJobToolCall.Issue] {
            if case .failure(let found) = TaskJobToolCall.parse(parametersJSON: params(json)) { return found.issues }
            return []
        }
        XCTAssertEqual(issues(#"{"words":"   "}"#), [.missingWords])
        XCTAssertEqual(issues("not json"), [.missingWords])
        XCTAssertEqual(issues(#"{"words":"\#(String(repeating: "a", count: 1001))"}"#), [.wordsTooLong])
        XCTAssertEqual(issues(#"{"words":"ok","brief":"\#(String(repeating: "b", count: 1001))"}"#), [.briefTooLong])
        XCTAssertEqual(issues(#"{"words":"ok","language":"polish"}"#), [.languageNotACode])
        XCTAssertEqual(issues(#"{"words":"sprawdź https://example.com/oferta"}"#), [.containsLink])
        XCTAssertEqual(issues(#"{"words":"ok","brief":"patrz www.example.com/x"}"#), [.containsLink])
        XCTAssertEqual(issues(#"{"words":"szukaj na allegro.pl"}"#), [], "a bare site name is not a link")
    }

    // MARK: Running

    func testAQuickTaskIsStartedAndTheAgentIsToldToSayOneLine() async throws {
        let starter = ToolStarter(starts: [try started(.quick)])
        let reply = await TaskJobTool(starter: starter).run(parametersJSON: params(#"{"words":"znajdź stolik","speed":"quick"}"#))
        XCTAssertTrue(reply.hasPrefix("started:"))
        XCTAssertTrue(reply.contains("(app)"), "the agent is told the answer arrives as an app message")
        XCTAssertTrue(reply.contains("don't look it up yourself"))
        let sent = await starter.requests
        XCTAssertEqual(sent, [TaskJobRequest(words: "znajdź stolik", language: "pl", speed: .quick)])
    }

    func testADeepTaskPointsToMessages() async throws {
        let starter = ToolStarter(starts: [try started(.deep)])
        let reply = await TaskJobTool(starter: starter).run(parametersJSON: params(#"{"words":"plan weekendu w Krakowie","speed":"deep"}"#))
        XCTAssertTrue(reply.hasPrefix("started:"))
        XCTAssertTrue(reply.contains("Messages"))
        XCTAssertFalse(reply.contains("(app)"))
    }

    func testTheSameTaskAskedTwiceIsSaidToBeTheSameOne() async throws {
        let starter = ToolStarter(starts: [try started(duplicate: true)])
        let reply = await TaskJobTool(starter: starter).run(parametersJSON: params(#"{"words":"znajdź stolik","speed":"quick"}"#))
        XCTAssertTrue(reply.contains("did not start a second one"))
    }

    func testAChangedMindRevisesTheNewestTaskInsteadOfStartingAnother() async throws {
        let first = UUID()
        let starter = ToolStarter(starts: [try started(id: first)], revisions: [try started(revision: 2)])
        let tool = TaskJobTool(starter: starter)
        _ = await tool.run(parametersJSON: params(#"{"words":"stolik na sobotę","speed":"quick"}"#))
        let reply = await tool.run(parametersJSON: params(#"{"words":"jednak na niedzielę","speed":"quick","replaces_previous":true}"#))
        XCTAssertTrue(reply.hasPrefix("started:"))
        XCTAssertTrue(reply.contains("replaced"))
        let revised = await starter.revised
        XCTAssertEqual(revised.map(\.id), [first])
        XCTAssertEqual(revised.map(\.words), ["jednak na niedzielę"])
        let starts = await starter.requests
        XCTAssertEqual(starts.count, 1, "no second task was started")
    }

    func testAChangedMindWithNothingToReplaceJustStarts() async throws {
        let starter = ToolStarter(starts: [try started()])
        let reply = await TaskJobTool(starter: starter).run(parametersJSON: params(#"{"words":"jednak w niedzielę","replaces_previous":true}"#))
        XCTAssertTrue(reply.hasPrefix("started:"))
        let revised = await starter.revised
        XCTAssertTrue(revised.isEmpty)
    }

    func testARevisionOfATaskTheServerNoLongerHasStartsFresh() async throws {
        let starter = ToolStarter(starts: [try started(), try started()], reviseError: TaskJobError.notFound)
        let tool = TaskJobTool(starter: starter)
        _ = await tool.run(parametersJSON: params(#"{"words":"stolik","speed":"quick"}"#))
        let reply = await tool.run(parametersJSON: params(#"{"words":"jednak w niedzielę","speed":"quick","replaces_previous":true}"#))
        XCTAssertTrue(reply.hasPrefix("started:"))
        let starts = await starter.requests
        XCTAssertEqual(starts.map(\.words), ["stolik", "jednak w niedzielę"])
    }

    func testABadCallStartsNothing() async throws {
        let starter = ToolStarter(starts: [])
        let reply = await TaskJobTool(starter: starter).run(parametersJSON: params(#"{"words":"zobacz https://example.com"}"#))
        XCTAssertTrue(reply.hasPrefix("failed:"))
        XCTAssertTrue(reply.contains("contains a link"))
        XCTAssertTrue(reply.contains("Nothing") || reply.contains("nothing was started"))
        let starts = await starter.requests
        XCTAssertTrue(starts.isEmpty)
    }

    func testEveryFailureIsASentenceThatNeverClaimsSuccess() async throws {
        let errors: [TaskJobError] = [.unknown, .server(.offline), .disabled, .tooManyOpen, .dailyLimit(forEveryone: false),
                                      .dailyLimit(forEveryone: true), .invalid(fields: ["words"]), .invalid(fields: []),
                                      .notFound, .staleResult, .conflict("x"), .server(.unexpected(status: 418))]
        for error in errors {
            let reply = await TaskJobTool(starter: ToolStarter(starts: [], startError: error))
                .run(parametersJSON: params(#"{"words":"znajdź stolik","speed":"quick"}"#))
            XCTAssertFalse(reply.hasPrefix("started:"), "\(error)")
            XCTAssertTrue(reply.hasPrefix("failed:") || reply.hasPrefix("unknown:"), "\(error): \(reply)")
        }
        XCTAssertTrue(TaskJobToolReply.notStarted(.unknown).hasPrefix("unknown:"))
        XCTAssertTrue(TaskJobToolReply.notStarted(.unknown).contains("won't start a second copy"), "an unknown start is safe to repeat")
        XCTAssertTrue(TaskJobToolReply.notStarted(.tooManyOpen).contains("Nothing was started"))
    }

    func testAnErrorThatIsNotATaskErrorIsUnknownNotSuccess() async throws {
        let reply = await TaskJobTool(starter: ToolStarter(starts: [], startError: URLError(.badServerResponse)))
            .run(parametersJSON: params(#"{"words":"znajdź stolik","speed":"quick"}"#))
        XCTAssertTrue(reply.hasPrefix("unknown:"))
    }
}

private actor ToolStarter: TaskJobStarter {
    struct Revision: Equatable { let id: UUID; let words: String }
    private var starts: [TaskJobStarted]
    private var revisions: [TaskJobStarted]
    private let startError: (any Error)?
    private let reviseError: (any Error)?
    private(set) var requests: [TaskJobRequest] = []
    private(set) var revised: [Revision] = []

    init(starts: [TaskJobStarted], revisions: [TaskJobStarted] = [], startError: (any Error)? = nil, reviseError: (any Error)? = nil) {
        self.starts = starts
        self.revisions = revisions
        self.startError = startError
        self.reviseError = reviseError
    }

    func startTask(_ request: TaskJobRequest) async throws -> TaskJobStarted {
        requests.append(request)
        if let startError { throw startError }
        guard !starts.isEmpty else { throw TaskJobError.unknown }
        return starts.removeFirst()
    }

    func reviseTask(_ id: UUID, words: String, brief: String?, title: String?, context: TaskJobContext?,
                    language: String?, speed: TaskJobSpeed?) async throws -> TaskJobStarted {
        revised.append(Revision(id: id, words: words))
        if let reviseError { throw reviseError }
        guard !revisions.isEmpty else { throw TaskJobError.unknown }
        return revisions.removeFirst()
    }
}
