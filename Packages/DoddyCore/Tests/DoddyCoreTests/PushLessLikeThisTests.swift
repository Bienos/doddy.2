import Foundation
import XCTest
@testable import DoddyCore

/// "Less like this" on the notification itself (DOD-10, DOD-11, DOD-08) and "Waiting for you" with one row per kind:
/// the push's codes decode, only kinds Doddy tells on his own offer the action, an unconfirmed request is never success,
/// and rows group by kind with their reasons in fixed words.
final class PushLessLikeThisTests: XCTestCase {
    // MARK: The push's payload

    func testAnAdjustablePushDecodesItsCodeAndFlag() {
        let hint = ServerPushHint.parse(["aps": ["alert": "x", "category": "DODDY_ADJUSTABLE_PUSH"],
                                         "doddy": ["kind": "fare-watch", "reason": "fare_below_typical", "adjustable": true]])
        XCTAssertEqual(hint, ServerPushHint(kind: .fareWatch, reason: .fareBelowTypical, adjustable: true))
        XCTAssertEqual(hint?.lessenable, .fareBelowTypical)
        XCTAssertEqual(ServerPushKind.parse(["doddy": ["kind": "fare-watch", "reason": "fare_below_typical", "adjustable": true]]),
                       .fareWatch, "the kind still routes a tap as before")
        XCTAssertEqual(ServerPushHint.adjustableCategoryID, "DODDY_ADJUSTABLE_PUSH", "the server's ADJUSTABLE_PUSH_CATEGORY")
    }

    func testAPriceWatchPushIsRecognisedWithItsCode() {
        let hint = ServerPushHint.parse(["doddy": ["kind": "price-watch", "reason": "price_below_limit", "adjustable": true]])
        XCTAssertEqual(hint?.kind, .priceWatch)
        XCTAssertEqual(hint?.lessenable, .priceBelowLimit)
        XCTAssertFalse(ServerPushKind.priceWatch.opensBrief || ServerPushKind.priceWatch.opensMessages || ServerPushKind.priceWatch.opensShopping)
    }

    func testAResultThePersonWaitsForNeverOffersLessLikeThis() {
        // The server says not adjustable…
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "errand-result", "reason": "task_done", "adjustable": false]])?.lessenable)
        // …and even if a payload said so, this build agrees only for kinds Doddy tells on his own.
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "radar", "reason": "radar_summary", "adjustable": true]])?.lessenable)
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "call-result", "reason": "call_answered", "adjustable": true]])?.lessenable)
    }

    func testAnOlderOrOddPayloadOffersNothing() {
        XCTAssertNil(ServerPushHint.parse([:]))
        XCTAssertNil(ServerPushHint.parse(["aps": ["alert": "x"]]))
        let kindOnly = ServerPushHint.parse(["doddy": ["kind": "radar"]])
        XCTAssertEqual(kindOnly, ServerPushHint(kind: .radar, reason: nil, adjustable: false))
        XCTAssertNil(kindOnly?.lessenable)
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "radar", "reason": "something_new", "adjustable": true]])?.lessenable)
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "radar", "reason": "story_on_topic", "adjustable": "yes"]])?.lessenable)
        XCTAssertNil(ServerPushHint.parse(["doddy": ["kind": "radar", "reason": 3, "adjustable": true]])?.lessenable)
    }

    // MARK: The outcome, kept until the server answers

    func testOnlyTheServersOKClearsARequest() throws {
        var log = PushFeedbackLog()
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        log.began(.dealFound, at: now)
        XCTAssertEqual(log.unconfirmed, [.dealFound], "sent but not answered is not success")
        log.failed(.dealFound)
        XCTAssertEqual(log.unconfirmed, [.dealFound])
        log.began(.dealFound, at: now)
        XCTAssertEqual(log.entries.count, 1, "trying again replaces the entry, never doubles it")
        log.confirmed(.dealFound)
        XCTAssertEqual(log.unconfirmed, [])
    }

    func testARequestCutOffByTheAppStoppingIsUnconfirmedNextTime() throws {
        var log = PushFeedbackLog()
        log.began(.storyOnTopic, at: Date(timeIntervalSince1970: 1_796_000_000))
        log.began(.fareBelowLimit, at: Date(timeIntervalSince1970: 1_796_000_100))
        log.failed(.fareBelowLimit)
        let reopened = PushFeedbackLog.decoded(try log.encoded())
        XCTAssertEqual(reopened.unconfirmed, [.storyOnTopic, .fareBelowLimit])
        XCTAssertEqual(PushFeedbackLog.decoded(nil), PushFeedbackLog())
        XCTAssertEqual(PushFeedbackLog.decoded(Data("nope".utf8)), PushFeedbackLog())
        var dismissed = reopened
        dismissed.dismissAll()
        XCTAssertEqual(dismissed.unconfirmed, [])
    }

    func testTheNoticeNamesTheKindInFixedWordsInBothLanguages() {
        let en = BriefWords.pushFeedbackUnconfirmed([.fareBelowTypical], .english)
        XCTAssertTrue(en.contains("a flight cheaper than usual"))
        XCTAssertTrue(en.contains("Nothing changed."))
        let pl = BriefWords.pushFeedbackUnconfirmed([.fareBelowTypical], .polish)
        XCTAssertTrue(pl.contains("lot tańszy niż zwykle"))
        XCTAssertTrue(pl.contains("Nic się nie zmieniło."))
        XCTAssertEqual(BriefWords.lessLikeThisAction(.polish), "Mniej takich")
        XCTAssertEqual(BriefWords.whyThisAction(.english), "Why this?")
    }

    // MARK: Waiting for you, one row per kind

    private func state(_ waiting: [WaitingItem], lessened: [String] = []) -> DailyBriefState {
        DailyBriefState(enabled: true, time: "08:30", language: "en", waiting: waiting, lessLikeThis: lessened)
    }

    private let flightsAndDeals = [
        WaitingItem(source: "fare_watch", reason: "fare_below_limit", count: 1, lastAt: "2026-12-02T09:00:00Z"),
        WaitingItem(source: "deal_watch", reason: "deal_found", count: 3, lastAt: "2026-12-02T08:00:00Z"),
        WaitingItem(source: "fare_watch", reason: "fare_below_typical", count: 1, lastAt: "2026-12-02T07:00:00Z"),
        WaitingItem(source: "errand", reason: "task_done", count: 1, lastAt: "2026-12-01T07:00:00Z"),
        WaitingItem(source: "call_result", reason: "call_answered", count: 1, lastAt: "2026-12-01T06:00:00Z"),
    ]

    func testRowsGroupByKindNewestFirstWithTheirReasonsInside() {
        let groups = state(flightsAndDeals).groups
        XCTAssertEqual(groups.map(\.kind), [.flights, .leafletDeals, .other], "one row per kind name, never two 'Flights'")
        XCTAssertEqual(groups[0].count, 2)
        XCTAssertEqual(groups[0].reasons, [.fareBelowLimit, .fareBelowTypical])
        XCTAssertEqual(groups[0].place, .fareWatches)
        XCTAssertEqual(groups[2].count, 2)
        XCTAssertEqual(groups[2].place, .messages, "the newest item's screen")
        XCTAssertEqual(Set(groups.map { BriefWords.kind($0.kind, .english) }).count, groups.count)
        XCTAssertEqual(BriefWords.groupLine(groups[0], .english), "2 waiting: a flight within your limit; a flight cheaper than usual")
        XCTAssertEqual(BriefWords.groupLine(groups[0], .polish), "Czeka: 2 — lot w Twoim limicie; lot tańszy niż zwykle")
        XCTAssertEqual(BriefWords.groupLine(WaitingGroup(kind: .other, items: [
            WaitingItem(source: "x", reason: "something_new", count: 4, lastAt: "")]), .english), "4 waiting")
    }

    func testOneLessLikeThisPerKindCoversEveryReasonInIt() {
        let flights = state(flightsAndDeals).groups[0]
        // Nothing lowered: the button lowers both reasons.
        let none = state(flightsAndDeals)
        XCTAssertFalse(none.isLessened(flights))
        XCTAssertEqual(none.lessLikeThisChanges(for: flights).reasons, [.fareBelowLimit, .fareBelowTypical])
        XCTAssertTrue(none.lessLikeThisChanges(for: flights).on)
        // One lowered already: the row still offers Less like this, for the other one only.
        let one = state(flightsAndDeals, lessened: ["fare_below_typical"])
        XCTAssertFalse(one.isLessened(flights))
        XCTAssertEqual(one.lessLikeThisChanges(for: flights).reasons, [.fareBelowLimit])
        // Both lowered: Show these again brings both back.
        let both = state(flightsAndDeals, lessened: ["fare_below_typical", "fare_below_limit"])
        XCTAssertTrue(both.isLessened(flights))
        XCTAssertEqual(both.lessLikeThisChanges(for: flights).reasons, [.fareBelowLimit, .fareBelowTypical])
        XCTAssertFalse(both.lessLikeThisChanges(for: flights).on)
        // A row of results the person waits for offers no such button.
        let other = none.groups[2]
        XCTAssertEqual(other.adjustableReasons, [])
        XCTAssertEqual(none.lessLikeThisChanges(for: other).reasons, [])
        XCTAssertFalse(none.isLessened(other))
    }
}
