import XCTest
@testable import DoddyCore

/// Fare watches by voice (owner, 1 Dec 2026): watch_fares makes a watch on Doddy's server at once, unwatch_fares stops
/// one. Every reply is read back from the server's answer; an answer that never came back is "unknown", never "added".
final class FareWatchesTests: XCTestCase {
    // 1 Dec 2026, 10:00 in Warsaw.
    private let now = ISO8601DateFormatter().date(from: "2026-12-01T09:00:00Z")!

    private func parse(_ json: String, tool name: String = "watch_fares") -> VoiceToolRequest {
        VoiceToolRequest.parse(name: name, parametersJSON: Data(json.utf8), now: now)
    }

    func testAWeekendInFebruaryAndALimitParse() {
        guard case .watchFares(let weekend) = parse(
            #"{"from":"Warszawa","to":"Barcelona","depart_from":"2027-02-01","depart_to":"2027-02-28","nights_min":1,"nights_max":3}"#)
        else { return XCTFail("not parsed") }
        XCTAssertEqual(weekend, FareWatchAsk(from: "Warszawa", to: "Barcelona", departFrom: "2027-02-01", departTo: "2027-02-28",
                                             nightsMin: 1, nightsMax: 3, maxPricePln: nil, adults: 1, directOnly: false))
        guard case .watchFares(let lisbon) = parse(
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","depart_to":"2027-03-31","max_price_pln":300,"nights_min":4,"direct_only":true}"#)
        else { return XCTFail("not parsed") }
        XCTAssertEqual(lisbon.maxPricePln, 300)
        XCTAssertEqual([lisbon.nightsMin, lisbon.nightsMax], [4, 4], "one of the nights means exactly that many")
        XCTAssertTrue(lisbon.directOnly)
        XCTAssertEqual(lisbon.summary, "Warszawa → Lizbona, 2027-03-01 to 2027-03-31, 4 nights, direct only, up to 300 zł")
        guard case .watchFares(let oneDay) = parse(#"{"from":"KTW","to":"Łódź","depart_from":"2027-01-10"}"#) else { return XCTFail("not parsed") }
        XCTAssertEqual(oneDay.departTo, "2027-01-10", "no last day: that one day")
        XCTAssertEqual(oneDay.summary, "KTW → Łódź, 2027-01-10, one way")
    }

    func testWhatTheServerWouldRefuseIsRefusedHere() {
        for bad in [
            #"{"to":"Lizbona","depart_from":"2027-03-01"}"#,
            #"{"from":"Warszawa","to":"https://kiwi.com","depart_from":"2027-03-01"}"#,
            #"{"from":"Warszawa","to":"warszawa","depart_from":"2027-03-01"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-02-30"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2026-11-01"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2028-06-01"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","depart_to":"2027-02-01"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","depart_to":"2027-06-01"}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","nights_min":5,"nights_max":2}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","max_price_pln":0}"#,
            #"{"from":"Warszawa","to":"Lizbona","depart_from":"2027-03-01","adults":2.5}"#,
        ] {
            guard case .invalid(let name, _) = parse(bad) else { return XCTFail(bad) }
            XCTAssertEqual(name, "watch_fares")
        }
        XCTAssertEqual(parse(#"{"to":" Lizbona ","from":"Warszawa"}"#, tool: "unwatch_fares"), .unwatchFares(to: "Lizbona", from: "Warszawa"))
        guard case .invalid = parse(#"{}"#, tool: "unwatch_fares") else { return XCTFail("needs to") }
    }

    func testTheBodyIsTheServersContract() throws {
        let ask = FareWatchAsk(from: "Warszawa", to: "Lizbona", departFrom: "2027-03-01", departTo: "2027-03-31",
                               nightsMin: 2, nightsMax: 4, maxPricePln: 300, adults: 1, directOnly: false)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ask.request(language: "pl", timeZone: "Europe/Warsaw"))) as? [String: Any]
        XCTAssertEqual(Set(json.map { Array($0.keys) } ?? []), ["from", "to", "departFrom", "departTo", "nightsMin", "nightsMax", "maxPricePln", "language", "timeZone"],
                       "defaults (1 adult, not direct only) are left out, as the server's strict body allows")
    }

    func testRunsAtOnceWithNoCardAndIsADoddyOwnThing() {
        let ask = FareWatchAsk(from: "Warszawa", to: "Lizbona", departFrom: "2027-03-01", departTo: "2027-03-31",
                               nightsMin: nil, nightsMax: nil, maxPricePln: nil, adults: 1, directOnly: false)
        XCTAssertEqual(AskFirst.need(for: .watchFares(ask)), .runsNow)
        XCTAssertEqual(AskFirst.need(for: .unwatchFares(to: "Lizbona", from: nil)), .runsNow)
        XCTAssertTrue(AskFirst.runsAtOnce(VoiceToolName.watchFares))
        XCTAssertTrue(AskFirst.runsAtOnce(VoiceToolName.unwatchFares))
        XCTAssertTrue(ConnectionPause.applies(to: .watchFares(ask)), "Doddy's server searches Kiwi.com for it")
        XCTAssertFalse(ConnectionPause.applies(to: .unwatchFares(to: "Lizbona", from: nil)), "a stop is never held back")
        XCTAssertEqual(ServerPushKind.parse(["doddy": ["kind": "fare-watch"]]), .fareWatch)
    }

    // MARK: the voice replies, read back from the server's answer

    private final class FakeBackend: FareWatchBackend, @unchecked Sendable {
        var created: [FareWatchRequest] = []
        var deleted: [String] = []
        var createError: Error?
        var list: [FareWatch] = []
        func fareWatches() async throws -> FareWatchList { FareWatchList(watches: list) }
        func createFareWatch(_ request: FareWatchRequest) async throws -> FareWatch {
            created.append(request)
            if let createError { throw createError }
            return Self.watch(id: UUID().uuidString, from: request.from, to: request.to, limit: request.maxPricePln.map(Double.init))
        }
        func deleteFareWatch(id: String) async throws { deleted.append(id) }

        static func watch(id: String, from: String, to: String, limit: Double? = nil) -> FareWatch {
            FareWatch(id: id, from: from, to: to, departFrom: "2027-03-01", departTo: "2027-03-31", nightsMin: nil, nightsMax: nil, adults: 1,
                      directOnly: false, maxPricePln: limit, language: "pl", createdAt: "2026-12-01T09:00:00.000Z", endsAt: "2027-04-01T00:00:00.000Z",
                      lastCheckedAt: nil, checks: 0, lowestSeenPln: nil, failedChecks: 0, latestDeal: nil)
        }
    }

    private let ask = FareWatchAsk(from: "Warszawa", to: "Lizbona", departFrom: "2027-03-01", departTo: "2027-03-31",
                                   nightsMin: nil, nightsMax: nil, maxPricePln: 300, adults: 1, directOnly: false)

    func testAddedOnlyOnTheServersAnswerAndNeverAPrice() async {
        let backend = FakeBackend()
        let reply = await FareWatchVoice.watch(ask, backend: backend, language: "pl", timeZone: "Europe/Warsaw")
        XCTAssertTrue(reply.hasPrefix("added: "), reply)
        XCTAssertTrue(reply.contains("at or under 300 zł"))
        XCTAssertTrue(reply.contains("Nothing is booked"))
        XCTAssertEqual(backend.created.map(\.timeZone), ["Europe/Warsaw"])

        for (error, start) in [(FareWatchesError.outcomeUnknown, "unknown: "), (.alreadyWatching, "failed: "), (.tooManyWatches, "failed: "),
                               (.disabled, "failed: "), (.server(.offline), "failed: "), (.invalid(fields: ["to"]), "invalid: ")] as [(FareWatchesError, String)] {
            backend.createError = error
            let r = await FareWatchVoice.watch(ask, backend: backend, language: "pl", timeZone: "Europe/Warsaw")
            XCTAssertTrue(r.hasPrefix(start), "\(error): \(r)")
            XCTAssertFalse(r.hasPrefix("added"))
        }
        let none = await FareWatchVoice.watch(ask, backend: nil, language: "pl", timeZone: "Europe/Warsaw")
        XCTAssertTrue(none.hasPrefix("failed: "))
    }

    func testUnwatchFindsExactlyOne() async {
        let backend = FakeBackend()
        let lisbon = UUID().uuidString
        backend.list = [FakeBackend.watch(id: lisbon, from: "Warszawa", to: "Lizbona"), FakeBackend.watch(id: UUID().uuidString, from: "Kraków", to: "Rzym"),
                        FakeBackend.watch(id: UUID().uuidString, from: "Gdańsk", to: "Rzym")]
        let done = await FareWatchVoice.unwatch(to: "lizbona", from: nil, backend: backend)
        XCTAssertTrue(done.hasPrefix("changed: "), done)
        XCTAssertEqual(backend.deleted, [lisbon])
        let several = await FareWatchVoice.unwatch(to: "Rzym", from: nil, backend: backend)
        XCTAssertTrue(several.hasPrefix("not changed: "), several)
        let one = await FareWatchVoice.unwatch(to: "Rzym", from: "krakow", backend: backend)
        XCTAssertTrue(one.hasPrefix("changed: "), "diacritics and case don't matter: \(one)")
        let missing = await FareWatchVoice.unwatch(to: "Paryż", from: nil, backend: backend)
        XCTAssertTrue(missing.hasPrefix("not found: "), missing)
        XCTAssertTrue(missing.contains("Warszawa → Lizbona"), "the routes watched are listed so the agent can ask")
        XCTAssertEqual(backend.deleted.count, 2)
    }
}
