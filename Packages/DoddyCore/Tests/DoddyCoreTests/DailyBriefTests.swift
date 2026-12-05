import Foundation
import XCTest
@testable import DoddyCore

/// The daily brief's client (`server/messaging/src/routes/dailyBrief.ts`): the state as the server writes it, the
/// switch and time sent alone, a time in quiet hours refused, where each kind waits, and the push that opens it.
final class DailyBriefTests: XCTestCase {
    private let serverJSON = #"""
    {"enabled":true,"time":"08:30","language":"pl","waiting":[
      {"source":"fare_watch","reason":"fare_below_typical","count":1,"lastAt":"2026-12-02T07:00:00.000Z"},
      {"source":"deal_watch","reason":"deal_found","count":2,"lastAt":"2026-12-01T17:00:00.000Z"}]}
    """#

    func testTheServersStateDecodes() throws {
        let s = try JSONDecoder().decode(DailyBriefState.self, from: Data(serverJSON.utf8))
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.clock.hour, 8)
        XCTAssertEqual(s.clock.minute, 30)
        XCTAssertEqual(s.waiting.map(\.id), ["fare_watch:fare_below_typical", "deal_watch:deal_found"])
        XCTAssertEqual(s.waiting.map(\.place), [.fareWatches, .priceAlerts])
    }

    func testAnUnreadableTimeReadsAsTheDefault() {
        let s = DailyBriefState(enabled: true, time: "25:99", language: "en", waiting: [])
        XCTAssertEqual(s.clock.hour, 8)
        XCTAssertEqual(s.clock.minute, 30)
        XCTAssertEqual(DailyBriefState.time(hour: 7, minute: 5), "07:05")
    }

    func testEachKindWaitsInItsOwnPlace() {
        XCTAssertEqual(WaitingPlace(source: "radar"), .radar)
        XCTAssertEqual(WaitingPlace(source: "watch"), .shopping)
        XCTAssertEqual(WaitingPlace(source: "call_result"), .calls)
        XCTAssertEqual(WaitingPlace(source: "errand"), .messages)
        XCTAssertEqual(WaitingPlace(source: "something_new"), .messages)
    }

    func testOnlyWhatChangedIsSent() async throws {
        let ok = Result<ServerResponse, any Error>.success(ServerResponse(status: 200, body: Data(serverJSON.utf8)))
        let transport = StepTransport([ok, ok])
        let client = DoddyServerClient(transport: transport, credentials: FixedCredentials(token: "t"))
        _ = try await client.setDailyBrief(enabled: false)
        _ = try await client.setDailyBrief(time: "19:15", language: "en")
        let sent = await transport.sent
        XCTAssertEqual(sent.map(\.path), ["/v1/brief", "/v1/brief"])
        XCTAssertEqual(Set(sent.map(\.method)), [.put])
        let bodies = sent.compactMap { $0.body.flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertEqual(bodies.first, #"{"enabled":false}"#)
        XCTAssertTrue(bodies.last?.contains(#""time":"19:15""#) == true)
        XCTAssertFalse(bodies.last?.contains("enabled") == true)
    }

    func testATimeInQuietHoursIsRefusedAsSuch() async {
        let transport = StepTransport([.success(ServerResponse(status: 400, body: Data(#"{"error":"brief_in_quiet_hours"}"#.utf8)))])
        let client = DoddyServerClient(transport: transport, credentials: FixedCredentials(token: "t"))
        do {
            _ = try await client.setDailyBrief(time: "22:00")
            XCTFail("a refusal must throw")
        } catch {
            XCTAssertTrue(error is BriefTimeInQuietHours)
        }
    }

    func testTheBriefsPushOpensWaitingForYou() {
        XCTAssertEqual(ServerPushKind.parse(["doddy": ["kind": "brief"]]), .brief)
        XCTAssertTrue(ServerPushKind.brief.opensBrief)
        XCTAssertFalse(ServerPushKind.radar.opensBrief)
        XCTAssertFalse(ServerPushKind.brief.opensMessages)
    }

    func testLessLikeThisDecodesAndAnOlderServerMeansNone() throws {
        let older = try JSONDecoder().decode(DailyBriefState.self, from: Data(serverJSON.utf8))
        XCTAssertEqual(older.lessLikeThis, [])
        let newer = try JSONDecoder().decode(DailyBriefState.self, from: Data(
            #"{"enabled":true,"time":"08:30","language":"en","waiting":[],"lessLikeThis":["deal_found"]}"#.utf8))
        XCTAssertTrue(newer.isLessened("deal_found"))
        XCTAssertFalse(newer.isLessened("story_on_topic"))
        XCTAssertEqual(older.waiting.map(\.why), [.fareBelowTypical, .dealFound])
        XCTAssertNil(WaitingItem(source: "x", reason: "something_new", count: 1, lastAt: "").why)
    }

    func testOnlyKindsDoddyTellsOnHisOwnCanBeLessened() {
        // The server's REASONS with urgency "routine" (proactiveGate.ts); results the person waits for never.
        XCTAssertEqual(Set(ProactiveReason.allCases.filter(\.canLessen).map(\.rawValue)),
                       ["price_below_limit", "watch_stopped", "fare_below_limit", "fare_below_typical", "deal_found", "story_on_topic"])
        XCTAssertFalse(ProactiveReason.taskDone.canLessen)
        XCTAssertFalse(ProactiveReason.radarSummary.canLessen)
    }

    func testLessLikeThisAndShowAgainSendTheKindOnly() async throws {
        let ok = Result<ServerResponse, any Error>.success(ServerResponse(status: 200, body: Data(serverJSON.utf8)))
        let transport = StepTransport([ok, ok])
        let client = DoddyServerClient(transport: transport, credentials: FixedCredentials(token: "t"))
        _ = try await client.setLessLikeThis(.dealFound, on: true)
        _ = try await client.showAllAgain()
        let sent = await transport.sent
        XCTAssertEqual(sent.map(\.path), ["/v1/brief/less-like-this", "/v1/brief/less-like-this"])
        XCTAssertEqual(sent.map(\.method), [.put, .delete])
        let body = sent.first?.body.flatMap { String(data: $0, encoding: .utf8) }
        XCTAssertTrue(body?.contains(#""reason":"deal_found""#) == true)
        XCTAssertTrue(body?.contains(#""on":true"#) == true)
        XCTAssertNil(sent.last?.body)
    }

    func testKindsReadAsTheNotificationGroupsThem() {
        XCTAssertEqual(BriefWords.kind("deal_watch", .english), "Leaflet deals")
        XCTAssertEqual(BriefWords.kind("fare_watch", .polish), "Loty")
        XCTAssertEqual(BriefWords.kind("errand", .english), "Other")
        XCTAssertEqual(BriefWords.count(3, .polish), "Czeka: 3")
        XCTAssertEqual(BriefWords.count(1, .english), "1 waiting")
    }

    func testEveryLineHasBothLanguages() {
        let lines: [(NotificationLanguage) -> String] = [BriefWords.title, BriefWords.intro, BriefWords.loading, BriefWords.empty,
                                                         BriefWords.noServer, BriefWords.loadFailed, BriefWords.tryAgain,
                                                         BriefWords.toggle, BriefWords.time, BriefWords.footer,
                                                         BriefWords.inQuietHours, BriefWords.saveFailed]
        for line in lines {
            XCTAssertFalse(line(.polish).isEmpty)
            XCTAssertNotEqual(line(.polish), line(.english))
        }
    }
}
