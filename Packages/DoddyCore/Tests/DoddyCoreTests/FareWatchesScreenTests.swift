import XCTest
@testable import DoddyCore

/// The Fare watches screen (owner, 1 Dec 2026): the list is what the server said, a watch goes only on the server's answer,
/// and the only link offered is Kiwi.com's own https page.
final class FareWatchesScreenTests: XCTestCase {
    private final class FakeBackend: FareWatchScreenBackend, @unchecked Sendable {
        var account = true
        var list: [FareWatch] = []
        var listError: Error?
        var deleteError: Error?
        var deleted: [String] = []
        var asked = 0
        func hasAccount() async -> Bool { account }
        func fareWatches() async throws -> FareWatchList {
            asked += 1
            if let listError { throw listError }
            return FareWatchList(watches: list)
        }
        func createFareWatch(_ request: FareWatchRequest) async throws -> FareWatch { throw FareWatchesError.disabled }
        func deleteFareWatch(id: String) async throws {
            if let deleteError { throw deleteError }
            deleted.append(id)
        }
    }

    private let deal = FareDeal(id: "d1", pricePln: 280, reason: "below_typical", comparedPln: 500, checkedAt: "2026-12-01T09:00:00.000Z",
                                source: "Kiwi.com", airlines: ["Ryanair"], from: "WMI", to: "BCN", departs: "2027-02-20T06:00:00",
                                arrives: "2027-02-20T09:00:00", stops: 0, returnDeparts: "2027-02-24T20:00:00", returnStops: 1,
                                bookingUrl: "https://www.kiwi.com/pl/booking?token=280")

    private func watch(_ id: String = UUID().uuidString, limit: Double? = nil, nights: (Int, Int)? = nil, adults: Int = 1,
                       direct: Bool = false, deal: FareDeal? = nil, lowest: Double? = nil, failed: Int = 0) -> FareWatch {
        FareWatch(id: id, from: "Warszawa", to: "Barcelona", departFrom: "2027-02-01", departTo: "2027-02-28", nightsMin: nights?.0,
                  nightsMax: nights?.1, adults: adults, directOnly: direct, maxPricePln: limit, language: "pl",
                  createdAt: "2026-12-01T09:00:00.000Z", endsAt: "2027-03-01T00:00:00.000Z", lastCheckedAt: nil, checks: 0,
                  lowestSeenPln: lowest, failedChecks: failed, latestDeal: deal)
    }

    func testTheListIsWhatTheServerSaid() async {
        let backend = FakeBackend()
        let one = watch()
        backend.list = [one]
        var state = FareWatchesScreenState()
        XCTAssertEqual(state.phase, .loading)
        XCTAssertFalse(state.isEmpty, "nothing read yet is not 'none'")
        state.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .polish)
        XCTAssertEqual(state.phase, .loaded)
        XCTAssertEqual(state.watches, [one])

        // A read that fails keeps the list and says why; never "none".
        backend.listError = FareWatchesError.server(.offline)
        state.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .english)
        XCTAssertEqual(state.watches, [one])
        XCTAssertEqual(state.loadProblem, "I can't reach Doddy's server. Nothing was changed.")

        var fresh = FareWatchesScreenState()
        fresh.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .english)
        XCTAssertNotNil(fresh.loadProblem)
        XCTAssertFalse(fresh.isEmpty, "a failed first read is not shown as nothing watched")
    }

    func testOffNoServerNoAccountAndPaused() async {
        let backend = FakeBackend()
        backend.listError = FareWatchesError.disabled
        var state = FareWatchesScreenState()
        state.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .polish)
        XCTAssertEqual(state.phase, .off)
        XCTAssertTrue(FareWatchWords.off(.polish).contains("nie jest jeszcze włączone"))

        var none = FareWatchesScreenState()
        none.apply(await FareWatchesScreen.load(backend: nil, isPaused: false), .polish)
        XCTAssertEqual(none.phase, .noServer)

        backend.account = false
        backend.asked = 0
        var noAccount = FareWatchesScreenState()
        noAccount.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .polish)
        XCTAssertTrue(noAccount.isEmpty)
        XCTAssertEqual(backend.asked, 0, "with no account nothing is asked")

        backend.account = true
        var paused = FareWatchesScreenState()
        paused.apply(await FareWatchesScreen.load(backend: backend, isPaused: true), .english)
        XCTAssertEqual(backend.asked, 0, "paused: nothing is sent")
        XCTAssertEqual(paused.loadProblem, FareWatchWords.paused(.english))
        XCTAssertFalse(paused.isEmpty)
    }

    func testAWatchGoesOnlyOnTheServersAnswer() async {
        let backend = FakeBackend()
        let a = watch(), b = watch()
        backend.list = [a, b]
        var state = FareWatchesScreenState()
        state.apply(await FareWatchesScreen.load(backend: backend, isPaused: false), .polish)

        XCTAssertTrue(state.beginStop(a.id))
        XCTAssertFalse(state.beginStop(a.id), "a second tap sends nothing")
        backend.deleteError = FareWatchesError.server(.offline)
        state.apply(await FareWatchesScreen.stop(a, backend: backend), id: a.id, .polish)
        XCTAssertEqual(state.watches.map(\.id), [a.id, b.id], "a refused stop keeps the row")
        XCTAssertEqual(state.message, "Brak połączenia z serwerem Doddy’ego. Nic nie zostało zmienione.")
        XCTAssertTrue(state.busy.isEmpty)

        backend.deleteError = nil
        XCTAssertTrue(state.beginStop(a.id))
        XCTAssertNil(state.message)
        state.apply(await FareWatchesScreen.stop(a, backend: backend), id: a.id, .polish)
        XCTAssertEqual(state.watches.map(\.id), [b.id])
        XCTAssertEqual(backend.deleted, [a.id])

        backend.deleteError = FareWatchesError.notFound
        _ = state.beginStop(b.id)
        state.apply(await FareWatchesScreen.stop(b, backend: backend), id: b.id, .polish)
        XCTAssertTrue(state.isEmpty, "already gone on the server is gone")

        let lost = FakeBackend()
        lost.deleteError = FareWatchesError.outcomeUnknown
        let unknown = await FareWatchesScreen.stop(a, backend: lost)
        XCTAssertEqual(unknown, .failed(.outcomeUnknown), "an answer that never came back is never 'stopped'")
    }

    func testOnlyKiwisOwnHttpsPageIsOffered() {
        XCTAssertEqual(deal.kiwiURL?.absoluteString, "https://www.kiwi.com/pl/booking?token=280")
        for bad in ["http://www.kiwi.com/pl/booking", "https://kiwi.com.evil.example/x", "https://evilkiwi.com/x", "javascript:alert(1)", "not a url", ""] {
            let d = FareDeal(id: "x", pricePln: 1, reason: "limit", comparedPln: 1, checkedAt: "", source: "Kiwi.com", airlines: [], from: "A", to: "B",
                             departs: "", arrives: "", stops: 0, returnDeparts: nil, returnStops: nil, bookingUrl: bad)
            XCTAssertNil(d.kiwiURL, bad)
        }
    }

    func testTheWordsInBothLanguages() {
        let w = watch(limit: 300, nights: (1, 3), adults: 2, direct: true, deal: deal, lowest: 280, failed: 1)
        XCTAssertEqual(FareWatchWords.windowLine(w, .polish), "Wylot: 1 lut 2027 – 28 lut 2027")
        XCTAssertEqual(FareWatchWords.windowLine(w, .english), "Leaving: 1 Feb 2027 – 28 Feb 2027")
        XCTAssertEqual(FareWatchWords.tripLine(w, .polish), "W obie strony, 1–3 noce · 2 osoby dorosłe · tylko bez przesiadek")
        XCTAssertEqual(FareWatchWords.tripLine(watch(), .english), "One way")
        XCTAssertEqual(FareWatchWords.limitLine(w, .polish), "Twój limit: 300 zł")
        XCTAssertTrue(FareWatchWords.limitLine(watch(), .english).hasPrefix("No limit"))
        XCTAssertEqual(FareWatchWords.lowestLine(w, .english), "Lowest price seen: 280 zł")
        XCTAssertNil(FareWatchWords.lowestLine(watch(), .english))
        XCTAssertNotNil(FareWatchWords.failedChecksLine(w, .polish))
        XCTAssertNil(FareWatchWords.failedChecksLine(watch(), .polish))

        XCTAssertEqual(FareWatchWords.price(deal, .polish), "280 zł")
        XCTAssertEqual(FareWatchWords.whyLine(deal, .polish), "Zwykle ok. 500 zł")
        XCTAssertEqual(FareWatchWords.outboundLine(deal, .polish), "WMI → BCN · 20 lut 2027, 06:00 · bez przesiadek")
        XCTAssertEqual(FareWatchWords.returnLine(deal, .english), "Return: 24 Feb 2027, 20:00 · 1 stop")
        XCTAssertEqual(FareWatchWords.airlinesLine(deal), "Ryanair")
        XCTAssertTrue(FareWatchWords.sourceNote(.english).contains("Kiwi.com"))
        XCTAssertTrue(FareWatchWords.sourceNote(.english).contains("may change"))
        XCTAssertEqual(FareWatchWords.money(289.5, .polish), "289,50 zł")
        XCTAssertEqual(FareWatchWords.money(289.5, .english), "289.50 zł")
        XCTAssertEqual(FareWatchWords.stopsWord(5, .polish), "5 przesiadek")
        XCTAssertEqual(FareWatchWords.day("garbage", .polish), "garbage", "what can't be read is shown as it came, never guessed")
    }

    func testATapOnTheDealPushOpensFareWatches() {
        XCTAssertTrue(ServerPushKind.fareWatch.opensFareWatches)
        XCTAssertFalse(ServerPushKind.fareWatch.opensShopping)
        XCTAssertFalse(ServerPushKind.dealWatch.opensFareWatches)
    }
}
