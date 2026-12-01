import Foundation

// The Fare watches screen (owner, 1 Dec 2026, follow-up to the voice tools in FareWatches.swift). The notification about a
// deal is discreet: it never names the route, the dates or the price, so this screen is where the person sees them. It
// lists what `GET /v1/fare-watches` returned (route, departure window, limit, last check, the newest deal with Kiwi.com's
// price, the time of that check and a button to Kiwi.com's page) and stops a watch with `DELETE /v1/fare-watches/{id}`
// after the person confirms.
//
// What it keeps to:
//  - the list is exactly what the server last listed; a list that couldn't be read is said, never shown as "none";
//  - a watch is gone from the list only after the server's 204 (or 404: already gone), never on the app's own say-so;
//  - every price is Kiwi.com's from the time of the check and is said to be able to change; nothing is ever booked;
//  - the only link opened is Kiwi.com's own https page (`FareDeal.kiwiURL`): what the server stored is data, so any other
//    address is not offered.
// The rules and every sentence live here, tested on Linux in both languages; the app's SwiftUI view only shows them.
//
// Platforms: iPhone and iPad (DoddyCore only; nothing here draws a screen).

/// What the screen needs from Doddy's server: `DoddyServerClient`, a fake in tests.
public protocol FareWatchScreenBackend: FareWatchBackend {
    /// True once this iPhone has an account on the messaging server. Checking never creates one.
    func hasAccount() async -> Bool
}

extension DoddyServerClient: FareWatchScreenBackend {}

extension FareDeal {
    /// Kiwi.com's page for this deal, only when it is an https address on kiwi.com; nil otherwise, and no button is shown.
    public var kiwiURL: URL? {
        guard let url = URL(string: bookingUrl), url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host == "kiwi.com" || host.hasSuffix(".kiwi.com") else { return nil }
        return url
    }
}

/// What reading the list came to.
public enum FareWatchesLoad: Equatable, Sendable {
    /// The server's list, newest first.
    case listed([FareWatch])
    /// No account on the messaging server yet: nothing can be watched there, so the list is empty.
    case noAccount
    /// The server said fare watches are switched off (503 `fare_watches_disabled`).
    case off
    /// No Doddy server in this build.
    case noServer
    /// Connections are paused in Settings: nothing was sent.
    case paused
    /// The list couldn't be read.
    case failed(FareWatchesError)
}

/// What stopping a watch came to.
public enum FareWatchStop: Equatable, Sendable {
    /// The server deleted it (204), or it was already gone (404).
    case stopped
    case noServer
    case failed(FareWatchesError)
}

/// The screen's state. The app's model holds one and applies each answer to it.
public struct FareWatchesScreenState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Nothing read yet.
        case loading
        /// `watches` is what the server last listed (possibly nothing).
        case loaded
        /// Switched off on this server.
        case off
        /// No Doddy server in this build.
        case noServer
    }

    public private(set) var phase: Phase = .loading
    /// Exactly what the server last listed, newest first.
    public private(set) var watches: [FareWatch] = []
    /// Why the list couldn't be read; the list stays as it was and is never shown as empty while this is set.
    public private(set) var loadProblem: String?
    /// What a stop couldn't do, in words.
    public var message: String?
    /// Watches with a stop on its way, so a second tap sends nothing.
    public private(set) var busy: Set<String> = []

    public init() {}

    /// Whether the "nothing watched" line may show: only after a successful read that listed nothing.
    public var isEmpty: Bool { phase == .loaded && watches.isEmpty && loadProblem == nil }

    public mutating func apply(_ load: FareWatchesLoad, _ l: NotificationLanguage) {
        switch load {
        case .listed(let list):
            phase = .loaded
            watches = list
            loadProblem = nil
        case .noAccount:
            phase = .loaded
            watches = []
            loadProblem = nil
        case .off, .failed(.disabled):
            phase = .off
            watches = []
            loadProblem = nil
        case .noServer:
            phase = .noServer
            watches = []
            loadProblem = nil
        case .paused:
            if phase == .loading { phase = .loaded }
            loadProblem = FareWatchWords.paused(l)
        case .failed(let error):
            if phase == .loading { phase = .loaded }
            loadProblem = FareWatchWords.refusal(error, l)
        }
    }

    /// A stop may start: false while one for this watch is on its way.
    public mutating func beginStop(_ id: String) -> Bool {
        guard !busy.contains(id) else { return false }
        busy.insert(id)
        message = nil
        return true
    }

    /// The answer to a stop. The row goes only on `stopped`; anything else is said in words.
    public mutating func apply(_ stop: FareWatchStop, id: String, _ l: NotificationLanguage) {
        busy.remove(id)
        switch stop {
        case .stopped: watches.removeAll { $0.id == id }
        case .noServer: message = FareWatchWords.noServer(l)
        case .failed(let error): message = FareWatchWords.refusal(error, l)
        }
    }
}

/// The two requests the screen makes. Each answer is read from the server, never assumed.
public enum FareWatchesScreen {
    /// Reads the list. With no account on the server nothing is asked; with Connections paused nothing is sent.
    public static func load(backend: (any FareWatchScreenBackend)?, isPaused: Bool) async -> FareWatchesLoad {
        guard let backend else { return .noServer }
        guard !isPaused else { return .paused }
        guard await backend.hasAccount() else { return .noAccount }
        do {
            return .listed(try await backend.fareWatches().watches)
        } catch FareWatchesError.disabled {
            return .off
        } catch {
            return .failed(error as? FareWatchesError ?? .server(.offline))
        }
    }

    /// Stops one watch: its prices and deals are deleted with it. Like unwatch_fares, a stop is never held back by paused
    /// Connections (ConnectionPause): it only ends something Doddy's server was doing.
    public static func stop(_ watch: FareWatch, backend: (any FareWatchScreenBackend)?) async -> FareWatchStop {
        guard let backend else { return .noServer }
        do {
            try await backend.deleteFareWatch(id: watch.id)
            return .stopped
        } catch FareWatchesError.notFound {
            return .stopped
        } catch {
            return .failed(error as? FareWatchesError ?? .server(.offline))
        }
    }
}

/// What the Fare watches screen says, Polish and English side by side (as `DealWatchWords`).
public enum FareWatchWords {
    // MARK: The screen

    public static func title(_ l: NotificationLanguage) -> String { text(l, "Obserwowane loty", "Fare watches") }

    /// The Trips row that opens the screen.
    public static func rowSubtitle(_ l: NotificationLanguage) -> String {
        text(l, "Ceny lotów, których Doddy pilnuje dla Ciebie", "Flight prices Doddy keeps an eye on for you")
    }

    public static func intro(_ l: NotificationLanguage) -> String {
        text(l,
             "Dwa razy dziennie serwer Doddy’ego sprawdza ceny na Kiwi.com i daje znać tylko o wyraźnej okazji. Powiadomienie nie pokazuje trasy ani ceny: szczegóły są tutaj. Niczego nie rezerwuję. Żeby dodać lot, powiedz Doddy’emu np. „daj znać, jak lot do Lizbony w marcu spadnie poniżej 300 zł”.",
             "Twice a day Doddy's server checks prices on Kiwi.com and tells you only about a clear deal. The notification doesn't show the route or the price: the details are here. I don't book anything. To add a flight, tell Doddy e.g. \"let me know when a flight to Lisbon in March drops under 300 zł\".")
    }

    public static func loading(_ l: NotificationLanguage) -> String { text(l, "Sprawdzam, co obserwujesz na serwerze…", "Checking what you watch on the server…") }
    public static func empty(_ l: NotificationLanguage) -> String { text(l, "Nie obserwujesz jeszcze żadnych lotów.", "You aren't watching any flights yet.") }
    public static func off(_ l: NotificationLanguage) -> String {
        text(l, "Obserwowanie cen lotów nie jest jeszcze włączone na serwerze Doddy’ego. Nic nie jest obserwowane.",
             "Fare watches aren't switched on yet on Doddy's server. Nothing is being watched.")
    }
    public static func done(_ l: NotificationLanguage) -> String { text(l, "Gotowe", "Done") }
    public static func tryAgain(_ l: NotificationLanguage) -> String { text(l, "Spróbuj jeszcze raz", "Try again") }

    // MARK: One watch

    /// "1 mar 2027 – 31 mar 2027", or one day. The server's YYYY-MM-DD as it is; nil parts are never guessed.
    public static func windowLine(_ watch: FareWatch, _ l: NotificationLanguage) -> String {
        let from = day(watch.departFrom, l), to = day(watch.departTo, l)
        let window = watch.departFrom == watch.departTo ? from : "\(from) – \(to)"
        return text(l, "Wylot: \(window)", "Leaving: \(window)")
    }

    /// "W obie strony, 2–4 noce · 2 osoby dorosłe · tylko bez przesiadek".
    public static func tripLine(_ watch: FareWatch, _ l: NotificationLanguage) -> String {
        var parts: [String]
        if let a = watch.nightsMin, let b = watch.nightsMax {
            let nights = a == b ? "\(a)" : "\(a)–\(b)"
            parts = [text(l, "W obie strony, \(nights) \(nightsWord(b, l))", "Return, \(nights) \(b == 1 ? "night" : "nights")")]
        } else {
            parts = [text(l, "W jedną stronę", "One way")]
        }
        if watch.adults > 1 { parts.append(text(l, "\(watch.adults) \(isFew(watch.adults) ? "osoby dorosłe" : "osób dorosłych")", "\(watch.adults) adults")) }
        if watch.directOnly { parts.append(text(l, "tylko bez przesiadek", "direct only")) }
        return parts.joined(separator: " · ")
    }

    /// "Twój limit: 300 zł" / "Bez limitu: dam znać, gdy cena będzie wyraźnie niższa niż zwykle".
    public static func limitLine(_ watch: FareWatch, _ l: NotificationLanguage) -> String {
        guard let limit = watch.maxPricePln else {
            return text(l, "Bez limitu: dam znać, gdy cena będzie wyraźnie niższa niż zwykle", "No limit: I'll tell you when it's clearly under the usual price")
        }
        return text(l, "Twój limit: \(money(limit, l))", "Your limit: \(money(limit, l))")
    }

    public static func checkedLabel(_ l: NotificationLanguage) -> String { text(l, "Ostatnio sprawdzone", "Last checked") }
    public static func neverChecked(_ l: NotificationLanguage) -> String { text(l, "Jeszcze nie sprawdzone", "Not checked yet") }

    /// Said when Kiwi.com didn't answer the last checks; nil when the last check worked.
    public static func failedChecksLine(_ watch: FareWatch, _ l: NotificationLanguage) -> String? {
        guard watch.failedChecks > 0 else { return nil }
        return text(l, "Kiwi.com nie odpowiedziało przy ostatnim sprawdzeniu; spróbuję znowu.", "Kiwi.com didn't answer the last check; I'll try again.")
    }

    /// "Najniższa widziana cena: 289 zł"; nil before any check got a price.
    public static func lowestLine(_ watch: FareWatch, _ l: NotificationLanguage) -> String? {
        guard let lowest = watch.lowestSeenPln else { return nil }
        return text(l, "Najniższa widziana cena: \(money(lowest, l))", "Lowest price seen: \(money(lowest, l))")
    }

    // MARK: The deal

    public static func dealTitle(_ l: NotificationLanguage) -> String { text(l, "Okazja", "Deal") }
    public static func noDeal(_ l: NotificationLanguage) -> String { text(l, "Jeszcze żadnej okazji.", "No deal yet.") }

    public static func price(_ deal: FareDeal, _ l: NotificationLanguage) -> String { money(deal.pricePln, l) }

    /// "W Twoim limicie 300 zł" / "Zwykle ok. 450 zł".
    public static func whyLine(_ deal: FareDeal, _ l: NotificationLanguage) -> String {
        deal.reason == "limit"
            ? text(l, "W Twoim limicie \(money(deal.comparedPln, l))", "Within your \(money(deal.comparedPln, l)) limit")
            : text(l, "Zwykle ok. \(money(deal.comparedPln, l))", "Usually about \(money(deal.comparedPln, l))")
    }

    /// "WMI → BCN · 20 lut 2027, 06:00 · bez przesiadek".
    public static func outboundLine(_ deal: FareDeal, _ l: NotificationLanguage) -> String {
        [ "\(deal.from) → \(deal.to)", moment(deal.departs, l), stopsWord(deal.stops, l)].joined(separator: " · ")
    }

    /// "Powrót: 24 lut 2027, 20:00 · bez przesiadek"; nil one way.
    public static func returnLine(_ deal: FareDeal, _ l: NotificationLanguage) -> String? {
        guard let back = deal.returnDeparts else { return nil }
        let line = [moment(back, l), stopsWord(deal.returnStops ?? 0, l)].joined(separator: " · ")
        return text(l, "Powrót: \(line)", "Return: \(line)")
    }

    /// The airlines Kiwi.com named, or nil.
    public static func airlinesLine(_ deal: FareDeal) -> String? {
        deal.airlines.isEmpty ? nil : deal.airlines.prefix(3).joined(separator: " + ")
    }

    public static func dealCheckedLabel(_ l: NotificationLanguage) -> String { text(l, "Cena sprawdzona", "Price checked") }

    public static func sourceNote(_ l: NotificationLanguage) -> String {
        text(l, "Cena z Kiwi.com z chwili sprawdzenia, może się zmienić. Niczego nie rezerwuję: rezerwujesz na Kiwi.com.",
             "Price from Kiwi.com at the time of the check; it may change. I don't book anything: you book on Kiwi.com.")
    }

    public static func openKiwi(_ l: NotificationLanguage) -> String { text(l, "Otwórz na Kiwi.com", "Open on Kiwi.com") }

    // MARK: Stopping

    public static func stop(_ l: NotificationLanguage) -> String { text(l, "Przestań obserwować", "Stop watching") }
    public static func stopAsk(_ l: NotificationLanguage) -> String {
        text(l, "Przestać obserwować ten lot? Jego ceny i okazje zostaną usunięte z serwera.",
             "Stop watching this flight? Its prices and deals are deleted from the server.")
    }
    public static func stopConfirm(_ l: NotificationLanguage) -> String { text(l, "Przestań obserwować", "Stop watching") }

    // MARK: When it didn't work

    /// One honest sentence per refusal. Nothing says "stopped" unless the server said so.
    public static func refusal(_ error: FareWatchesError, _ l: NotificationLanguage) -> String {
        switch error {
        case .disabled: return off(l)
        case .notFound: return text(l, "Tego lotu już nie obserwuję.", "That flight isn't watched any more.")
        case .outcomeUnknown:
            return text(l, "Nie dostałem odpowiedzi od serwera Doddy’ego, więc nie wiem, czy to się udało. Odśwież listę.",
                        "No answer came back from Doddy's server, so I don't know whether it worked. Refresh the list.")
        case .server(.offline):
            return text(l, "Brak połączenia z serwerem Doddy’ego. Nic nie zostało zmienione.", "I can't reach Doddy's server. Nothing was changed.")
        case .invalid, .alreadyWatching, .tooManyWatches, .serverFull, .server:
            return text(l, "Serwer Doddy’ego nie odpowiedział tak, jak trzeba. Nic nie zostało zmienione; możesz spróbować jeszcze raz.",
                        "Doddy's server didn't answer as it should. Nothing was changed; you can try again.")
        }
    }

    public static func paused(_ l: NotificationLanguage) -> String {
        text(l, "Połączenia są wstrzymane w Ustawieniach, więc nic nie wysyłam do serwera Doddy’ego.",
             "Connections are paused in Settings, so nothing is sent to Doddy's server.")
    }

    public static func noServer(_ l: NotificationLanguage) -> String {
        text(l, "Serwer Doddy’ego nie jest skonfigurowany w tej wersji, więc obserwowanie lotów nie działa.",
             "Doddy's server isn't set up in this build, so fare watches don't work.")
    }

    // MARK: Plumbing

    /// "289 zł", or "289,50 zł" / "289.50 zł" when there are grosze.
    static func money(_ pln: Double, _ l: NotificationLanguage) -> String {
        let grosze = Int((pln * 100).rounded())
        guard grosze % 100 != 0 else { return "\(grosze / 100) zł" }
        let minor = String(format: "%02d", abs(grosze % 100))
        return "\(grosze / 100)\(l == .polish ? "," : ".")\(minor) zł"
    }

    private static let monthsPL = ["sty", "lut", "mar", "kwi", "maj", "cze", "lip", "sie", "wrz", "paź", "lis", "gru"]
    private static let monthsEN = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "2027-03-01" → "1 mar 2027" / "1 Mar 2027". Anything else is shown as it came.
    static func day(_ iso: String, _ l: NotificationLanguage) -> String {
        let parts = iso.prefix(10).split(separator: "-")
        guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let dayOfMonth = Int(parts[2]), (1...12).contains(month)
        else { return iso }
        return "\(dayOfMonth) \((l == .polish ? monthsPL : monthsEN)[month - 1]) \(year)"
    }

    /// Kiwi.com's local time "2027-02-20T06:00:00" → "20 lut 2027, 06:00". Local at the airport; never converted.
    static func moment(_ iso: String, _ l: NotificationLanguage) -> String {
        let date = day(iso, l)
        guard iso.count >= 16 else { return date }
        let start = iso.index(iso.startIndex, offsetBy: 11), end = iso.index(iso.startIndex, offsetBy: 16)
        return "\(date), \(iso[start..<end])"
    }

    static func stopsWord(_ n: Int, _ l: NotificationLanguage) -> String {
        switch l {
        case .polish: return n == 0 ? "bez przesiadek" : n == 1 ? "1 przesiadka" : "\(n) " + (isFew(n) ? "przesiadki" : "przesiadek")
        case .english: return n == 0 ? "direct" : n == 1 ? "1 stop" : "\(n) stops"
        }
    }

    private static func nightsWord(_ n: Int, _ l: NotificationLanguage) -> String {
        n == 1 ? "noc" : isFew(n) ? "noce" : "nocy"
    }

    private static func text(_ l: NotificationLanguage, _ polish: String, _ english: String) -> String {
        l == .polish ? polish : english
    }

    /// Polish "few" (2 to 4, but not 12 to 14).
    private static func isFew(_ n: Int) -> Bool {
        (2...4).contains(n % 10) && !(12...14).contains(n % 100)
    }
}
