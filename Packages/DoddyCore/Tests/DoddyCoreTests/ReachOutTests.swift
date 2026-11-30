import Foundation
import XCTest
@testable import DoddyCore

/// The user's switches for Doddy reaching them on his own (decision 2026-11-30-doddy-reaches-you).
final class ReachOutTests: XCTestCase {
    /// GET and PUT /v1/reach-out as server/messaging/src/routes/reachOut.ts writes them.
    private let serverJSON = #"{"notifications":true,"texts":false,"textsPossible":true,"unaskedTextsPerDay":3}"#

    func testTheServersSettingsDecode() throws {
        let s = try JSONDecoder().decode(ReachOutSettings.self, from: Data(serverJSON.utf8))
        XCTAssertEqual(s, ReachOutSettings(notifications: true, texts: false, textsPossible: true, unaskedTextsPerDay: 3))
    }

    func testOnlyTheChangedSwitchIsSentAndTheAnswerIsWhatTheServerKept() async throws {
        let ok = Result<ServerResponse, any Error>.success(ServerResponse(status: 200, body: Data(serverJSON.utf8)))
        let transport = StepTransport([ok, ok])
        let client = DoddyServerClient(transport: transport, credentials: FixedCredentials(token: "t"))
        let afterTexts = try await client.setReachOut(texts: false)
        XCTAssertFalse(afterTexts.texts)
        _ = try await client.setReachOut(notifications: true)
        let sent = await transport.sent
        XCTAssertEqual(sent.map(\.path), ["/v1/reach-out", "/v1/reach-out"])
        XCTAssertEqual(Set(sent.map(\.method)), [.put])
        let bodies = sent.compactMap { $0.body.flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertEqual(bodies, [#"{"texts":false}"#, #"{"notifications":true}"#], "a switch left alone isn't sent")
    }

    func testARefusalIsAnErrorNotASilentChange() async {
        let transport = StepTransport([.success(ServerResponse(status: 400, body: Data(#"{"error":"invalid_request"}"#.utf8)))])
        let client = DoddyServerClient(transport: transport, credentials: FixedCredentials(token: "t"))
        do {
            _ = try await client.setReachOut(texts: true)
            XCTFail("a refusal must throw")
        } catch {}
    }
}
