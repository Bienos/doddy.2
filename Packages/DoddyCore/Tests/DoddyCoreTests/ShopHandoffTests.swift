import XCTest
@testable import DoddyCore

/// A shop's search page by voice (decision 2026-11-29-doddy-does-more-on-his-own, step 5).
final class ShopHandoffTests: XCTestCase {
    func testEachShopOpensItsOwnHttpsSearchWithTheWordsEncoded() throws {
        let hosts = ["allegro": "allegro.pl", "amazon": "www.amazon.pl", "ceneo": "www.ceneo.pl", "olx": "www.olx.pl",
                     "empik": "www.empik.com", "zalando": "www.zalando.pl"]
        XCTAssertEqual(Set(Shops.all.map(\.id)), Set(hosts.keys))
        for shop in Shops.all {
            let url = try XCTUnwrap(shop.searchURL(for: "cicha zmywarka & 45cm?/#"), shop.id)
            XCTAssertEqual(url.scheme, "https", shop.id)
            XCTAssertEqual(url.host, hosts[shop.id], shop.id)
            XCTAssertTrue(url.absoluteString.contains("cicha%20zmywarka%20%26%2045cm%3F%2F%23"), url.absoluteString)
            XCTAssertNil(url.fragment, "a # in the words never becomes a fragment: \(shop.id)")
        }
        XCTAssertEqual(Shops.all.first { $0.id == "allegro" }?.searchURL(for: "żelazko")?.absoluteString,
                       "https://allegro.pl/listing?string=%C5%BCelazko")
    }

    func testTheAgentsArgumentsAreCheckedNotCut() {
        guard case .success(let ok) = ShopHandoff.parse(shop: " allegro.pl ", search: " zmywarka 45 cm ") else { return XCTFail() }
        XCTAssertEqual(ok.shop.name, "Allegro")
        XCTAssertEqual(ok.search, "zmywarka 45 cm")
        XCTAssertEqual(ShopHandoff.parse(shop: nil, search: "x"), .failure(.missingShop))
        XCTAssertEqual(ShopHandoff.parse(shop: "MediaMarkt", search: "x"), .failure(.unknownShop("MediaMarkt")))
        XCTAssertEqual(ShopHandoff.parse(shop: "Amazon", search: "  "), .failure(.missingSearch))
        XCTAssertEqual(ShopHandoff.parse(shop: "Amazon", search: "a\nb"), .failure(.searchNotOneLine))
        XCTAssertEqual(ShopHandoff.parse(shop: "Amazon", search: String(repeating: "a", count: 81)), .failure(.searchTooLong))
    }

    func testItRunsAtOnceAndNeverSaysBought() throws {
        let request = VoiceToolRequest.parse(name: VoiceToolName.openShop, parametersJSON: Data(#"{"shop":"Ceneo","search":"laptop"}"#.utf8))
        guard case .openShop(let handoff) = request else { return XCTFail("\(request)") }
        XCTAssertEqual(AskFirst.need(for: request), .runsNow)
        XCTAssertTrue(AskFirst.runsAtOnce(VoiceToolName.openShop))
        XCTAssertTrue(AskFirst.opensSomethingElse.contains(VoiceToolName.openShop))
        XCTAssertEqual(ToolCatalog.descriptor(VoiceToolName.openShop)?.approval, .runsNow)
        XCTAssertTrue(handoff.openedReply.hasPrefix("opened:"))
        XCTAssertTrue(handoff.openedReply.contains("Nothing was bought"))
        XCTAssertTrue(handoff.notOpenedReply.contains("Nothing was bought"))
        let logged = ActivityRequest.describe(request, calendar: .current)
        XCTAssertEqual(logged?.title, "Open a shop")
        XCTAssertEqual(logged?.app, .shops)
    }
}
