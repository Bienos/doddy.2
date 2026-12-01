import Foundation

// Fare watches by voice (owner, 1 Dec 2026: "znajdź mi tanie loty z Warszawy na weekend w lutym"; "daj znać, jak lot
// Warszawa–Lizbona w marcu spadnie poniżej 300 zł"). Two voice tools, watch_fares and unwatch_fares, and the app's side
// of Doddy's server's fare watches (server/messaging/src/fares, routes /v1/fare-watches). The server searches Kiwi.com
// for the watch twice a day, keeps each cheapest price, and tells the user only about a clear deal: at or under their
// limit, or clearly under the price it usually saw for the route. Nothing is ever booked.
//
// Like follow_news (ADR-657), the ask is the yes: a watch is made at once, with no card, and stopped in one step
// (unwatch_fares). Doddy says it is watched only when the server's 201 came back with the watch (DOD-08); an answer that
// never came back is "unknown" and is never sent again by itself, so a second watch is never made unseen.
//
// Platforms: iPhone and iPad (DoddyCore only; nothing here draws a screen).

extension VoiceToolName {
    public static let watchFares = "watch_fares"
    public static let unwatchFares = "unwatch_fares"
}

/// What the person asked to watch, checked by the same rules as the server's (`createBody` and its date rules), so a
/// watch the server would refuse is refused before anything is sent.
public struct FareWatchAsk: Equatable, Sendable {
    public let from: String
    public let to: String
    /// The first and last day a flight may leave, YYYY-MM-DD.
    public let departFrom: String
    public let departTo: String
    /// A return trip of this many nights (both or neither); neither means one way.
    public let nightsMin: Int?
    public let nightsMax: Int?
    public let maxPricePln: Int?
    public let adults: Int
    public let directOnly: Bool

    public static let maxWindowDays = 62
    public static let maxAheadDays = 330

    /// The request body, in the app's language and the iPhone's time zone (for quiet hours and the time in the message).
    public func request(language: String, timeZone: String) -> FareWatchRequest {
        FareWatchRequest(from: from, to: to, departFrom: departFrom, departTo: departTo, nightsMin: nightsMin, nightsMax: nightsMax,
                         maxPricePln: maxPricePln, adults: adults == 1 ? nil : adults, directOnly: directOnly ? true : nil,
                         language: language, timeZone: timeZone)
    }

    /// "Warszawa → Lizbona, 2027-03-01 to 2027-03-31, 2–4 nights, up to 300 zł".
    public var summary: String {
        var parts = ["\(from) → \(to)", departFrom == departTo ? departFrom : "\(departFrom) to \(departTo)"]
        if let nightsMin, let nightsMax { parts.append(nightsMin == nightsMax ? "\(nightsMin) nights" : "\(nightsMin)–\(nightsMax) nights") }
        else { parts.append("one way") }
        if adults > 1 { parts.append("\(adults) adults") }
        if directOnly { parts.append("direct only") }
        if let maxPricePln { parts.append("up to \(maxPricePln) zł") }
        return parts.joined(separator: ", ")
    }

    /// A city, an airport or an IATA code: 2 to 40 letters, spaces, dots, apostrophes or hyphens, starting with a letter.
    static func isPlace(_ text: String) -> Bool {
        guard (2...40).contains(text.count), let first = text.unicodeScalars.first, CharacterSet.letters.contains(first) else { return false }
        let allowed = CharacterSet.letters.union(.nonBaseCharacters).union(CharacterSet(charactersIn: " .'-"))
        return text.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func day(_ text: String) -> Date? {
        guard text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        guard let date = f.date(from: text), f.string(from: date) == text else { return nil }
        return date
    }

    /// From the model's arguments. `depart_to` left out means one day; one of the nights given means exactly that many.
    static func parse(_ args: Arguments, now: Date) -> Result<FareWatchAsk, FareWatchRefusal> {
        func fail(_ reason: String) -> Result<FareWatchAsk, FareWatchRefusal> { .failure(FareWatchRefusal(reason: reason)) }
        func whole(_ key: String, _ range: ClosedRange<Int>) -> Result<Int?, FareWatchRefusal> {
            guard args.has(key) else { return .success(nil) }
            let given = args.number(key) ?? args.text(key).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard let given, given == given.rounded(), let value = Int(exactly: given), range.contains(value) else {
                return .failure(FareWatchRefusal(reason: "\(key) must be a whole number from \(range.lowerBound) to \(range.upperBound)"))
            }
            return .success(value)
        }
        let from = (args.text("from") ?? "").trimmingCharacters(in: .whitespaces)
        let to = (args.text("to") ?? "").trimmingCharacters(in: .whitespaces)
        guard isPlace(from) else { return fail("from must be a city, airport or IATA code: 2 to 40 letters") }
        guard isPlace(to) else { return fail("to must be a city, airport or IATA code: 2 to 40 letters") }
        guard from.lowercased() != to.lowercased() else { return fail("from and to must differ") }
        guard let departFromText = args.text("depart_from")?.trimmingCharacters(in: .whitespaces), let start = day(departFromText) else {
            return fail("depart_from must be a date, YYYY-MM-DD")
        }
        let departToText = args.text("depart_to")?.trimmingCharacters(in: .whitespaces) ?? departFromText
        guard let end = day(departToText) else { return fail("depart_to must be a date, YYYY-MM-DD") }
        let dayLength: TimeInterval = 86_400
        let todayText = String(ISO8601DateFormatter().string(from: now).prefix(10))
        let today = (day(todayText) ?? now).addingTimeInterval(-dayLength)
        guard start >= today else { return fail("depart_from is in the past") }
        guard start <= today.addingTimeInterval(Double(maxAheadDays + 1) * dayLength) else { return fail("depart_from is more than \(maxAheadDays) days ahead") }
        guard end >= start else { return fail("depart_to can't be before depart_from") }
        guard end.timeIntervalSince(start) <= Double(maxWindowDays) * dayLength else { return fail("the window from depart_from to depart_to is at most \(maxWindowDays) days") }
        let nightsMin: Int?, nightsMax: Int?, price: Int?, adults: Int?
        switch (whole("nights_min", 1...30), whole("nights_max", 1...30), whole("max_price_pln", 1...100_000), whole("adults", 1...9)) {
        case (.success(let a), .success(let b), .success(let c), .success(let d)): (nightsMin, nightsMax, price, adults) = (a ?? b, b ?? a, c, d)
        case (.failure(let r), _, _, _), (_, .failure(let r), _, _), (_, _, .failure(let r), _), (_, _, _, .failure(let r)): return .failure(r)
        }
        if let nightsMin, let nightsMax, nightsMin > nightsMax { return fail("nights_min can't be more than nights_max") }
        return .success(FareWatchAsk(from: from, to: to, departFrom: departFromText, departTo: departToText, nightsMin: nightsMin, nightsMax: nightsMax,
                                     maxPricePln: price, adults: adults ?? 1, directOnly: args.flag("direct_only")))
    }
}

/// Why the model's arguments can't make a watch; the agent hears it as `invalid`.
public struct FareWatchRefusal: Error, Equatable, Sendable {
    public let reason: String
}

/// `POST /v1/fare-watches`.
public struct FareWatchRequest: Codable, Equatable, Sendable {
    public let from: String
    public let to: String
    public let departFrom: String
    public let departTo: String
    public let nightsMin: Int?
    public let nightsMax: Int?
    public let maxPricePln: Int?
    public let adults: Int?
    public let directOnly: Bool?
    public let language: String
    public let timeZone: String
}

/// A deal a watch found, as the server keeps it. Every value is Kiwi.com's, from the time of the check.
public struct FareDeal: Codable, Equatable, Sendable {
    public let id: String
    public let pricePln: Double
    /// "limit" or "below_typical".
    public let reason: String
    public let comparedPln: Double
    public let checkedAt: String
    public let source: String
    public let airlines: [String]
    public let from: String
    public let to: String
    public let departs: String
    public let arrives: String
    public let stops: Int
    public let returnDeparts: String?
    public let returnStops: Int?
    /// Kiwi.com's page for this itinerary, for a button. Nothing is booked.
    public let bookingUrl: String
}

/// A watch, as the server lists it.
public struct FareWatch: Codable, Equatable, Sendable {
    public let id: String
    public let from: String
    public let to: String
    public let departFrom: String
    public let departTo: String
    public let nightsMin: Int?
    public let nightsMax: Int?
    public let adults: Int
    public let directOnly: Bool
    public let maxPricePln: Double?
    public let language: String
    public let createdAt: String
    public let endsAt: String
    public let lastCheckedAt: String?
    public let checks: Int
    public let lowestSeenPln: Double?
    public let failedChecks: Int
    public let latestDeal: FareDeal?

    /// "Warszawa → Lizbona".
    public var route: String { "\(from) → \(to)" }
}

public struct FareWatchList: Codable, Equatable, Sendable { public let watches: [FareWatch] }
public struct FareWatchCreated: Codable, Equatable, Sendable { public let watch: FareWatch }

/// Why a fare-watch request didn't do what was asked.
public enum FareWatchesError: Error, Equatable, Sendable {
    case server(ServerError)
    case invalid(fields: [String])
    case alreadyWatching
    case tooManyWatches
    case serverFull
    case notFound
    /// Fare watches are switched off on the server (503 `fare_watches_disabled`).
    case disabled
    /// The request may have reached the server but no readable answer came back: the watch may exist.
    case outcomeUnknown
}

extension DoddyServerClient {
    public func fareWatches() async throws -> FareWatchList {
        let response = try await fareWatchCall(.get, "/v1/fare-watches")
        guard response.status == 200, let list = try? JSONDecoder().decode(FareWatchList.self, from: response.body)
        else { throw Self.fareWatchError(from: response) }
        return list
    }

    /// Makes a watch. A 201 whose body can't be read is `.outcomeUnknown`: it was made, and must not be made twice.
    public func createFareWatch(_ request: FareWatchRequest) async throws -> FareWatch {
        let response = try await fareWatchCall(.post, "/v1/fare-watches", body: try Self.json(request), startsSomething: true)
        if response.status == 201 {
            guard let created = try? JSONDecoder().decode(FareWatchCreated.self, from: response.body) else { throw FareWatchesError.outcomeUnknown }
            return created.watch
        }
        throw Self.fareWatchError(from: response)
    }

    /// Deletes the watch, its prices and its deals. Already gone (404) is done.
    public func deleteFareWatch(id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw FareWatchesError.invalid(fields: ["id"]) }
        let response = try await fareWatchCall(.delete, "/v1/fare-watches/\(id)")
        guard response.status == 204 || response.status == 404 else { throw Self.fareWatchError(from: response) }
    }

    static func fareWatchError(from response: ServerResponse) -> FareWatchesError {
        let body = try? JSONDecoder().decode(FareWatchRefusalBody.self, from: response.body)
        switch (response.status, body?.error ?? "") {
        case (400, _): return .invalid(fields: body?.fields ?? [])
        case (404, "not_found"): return .notFound
        case (409, "already_watching"): return .alreadyWatching
        case (409, "too_many_watches"): return .tooManyWatches
        case (409, "server_full"): return .serverFull
        case (503, "fare_watches_disabled"): return .disabled
        default: return .server(error(from: response))
        }
    }

    private func fareWatchCall(_ method: HTTPMethod, _ path: String, body: Data? = nil, startsSomething: Bool = false) async throws -> ServerResponse {
        do {
            return try await authorized(method, path, body: body, startsSomething: startsSomething)
        } catch let error as ServerError {
            throw FareWatchesError.server(error)
        } catch is OutcomeUnknown {
            throw FareWatchesError.outcomeUnknown
        }
    }
}

private struct FareWatchRefusalBody: Decodable { let error: String?; let fields: [String]? }

/// What the voice tools need from Doddy's server; `DoddyServerClient` in the app, a fake in tests.
public protocol FareWatchBackend: Sendable {
    func fareWatches() async throws -> FareWatchList
    func createFareWatch(_ request: FareWatchRequest) async throws -> FareWatch
    func deleteFareWatch(id: String) async throws
}

extension DoddyServerClient: FareWatchBackend {}

/// The two voice tools' runs and replies. Every reply is read back from the server's answer, never assumed.
public enum FareWatchVoice {
    /// watch_fares: makes the watch. `language` "pl" or "en"; `timeZone` the iPhone's.
    public static func watch(_ ask: FareWatchAsk, backend: (any FareWatchBackend)?, language: String, timeZone: String) async -> String {
        guard let backend else { return "failed: Doddy's server isn't set up in this build, so no fare can be watched. Nothing was saved." }
        do {
            let watch = try await backend.createFareWatch(ask.request(language: language, timeZone: timeZone))
            let limit = watch.maxPricePln.map { "Doddy will tell the user when a fare is at or under \(Int($0)) zł" }
                ?? "Doddy will tell the user only when a fare is clearly under the usual price he has seen for this route (after a few days of checks)"
            return "added: Doddy's server now checks Kiwi.com for this twice a day. \(limit), by a notification (or a text when a notification can't reach them). "
                + "Nothing is booked, and no price was checked yet: never say a price. Say in one short sentence what is watched and how they'll hear. The watch:\n"
                + ToolData.block([VoiceToolReply.quoted("Watch", ask.summary)])
        } catch FareWatchesError.outcomeUnknown {
            return "unknown: the answer from Doddy's server never came back, so the watch may or may not exist. Don't call this tool again for it; "
                + "say the user can ask what fares they watch in a moment."
        } catch FareWatchesError.alreadyWatching {
            return "failed: the user already watches exactly this route and these dates. Nothing changed."
        } catch FareWatchesError.tooManyWatches {
            return "failed: the user already watches the most routes Doddy allows. Nothing was added. They can stop one with unwatch_fares."
        } catch FareWatchesError.serverFull {
            return "failed: Doddy's server watches as many fares as it can right now. Nothing was added. Say so in one short sentence."
        } catch FareWatchesError.disabled {
            return "failed: fare watches are switched off on Doddy's server. Nothing was added. Offer find_flights for today's prices instead."
        } catch FareWatchesError.invalid(let fields) {
            return "invalid: Doddy's server refused \(fields.isEmpty ? "the watch" : fields.joined(separator: ", ")). Nothing was added."
        } catch {
            return "failed: Doddy's server couldn't be reached. Nothing was added. The user can try again later."
        }
    }

    /// unwatch_fares: finds exactly one watch by its destination (and origin, if given) and deletes it.
    public static func unwatch(to: String, from: String?, backend: (any FareWatchBackend)?) async -> String {
        guard let backend else { return "failed: Doddy's server isn't set up in this build. Nothing changed." }
        let list: [FareWatch]
        do { list = try await backend.fareWatches().watches } catch { return "failed: Doddy's server couldn't be reached. Nothing changed." }
        func key(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).trimmingCharacters(in: .whitespaces) }
        let matches = list.filter { watch in
            key(watch.to).hasPrefix(key(to)) && (from.map { key(watch.from).hasPrefix(key($0)) } ?? true)
        }
        let names = list.map { VoiceToolReply.quoted("Watch", "\($0.route), \($0.departFrom) to \($0.departTo)") }
        guard !matches.isEmpty else {
            return "not found: no watched fare matches. Nothing changed. What the user watches:\n" + ToolData.block(names.isEmpty ? ["(none)"] : names)
        }
        guard matches.count == 1, let one = matches.first else {
            return "not changed: several watched fares match; ask which. They are:\n"
                + ToolData.block(matches.map { VoiceToolReply.quoted("Watch", "\($0.route), \($0.departFrom) to \($0.departTo)") })
        }
        do {
            try await backend.deleteFareWatch(id: one.id)
            return "changed: the fare watch is stopped and its prices are deleted; no more messages come for it. Name:\n"
                + ToolData.block([VoiceToolReply.quoted("Watch", one.route)])
        } catch {
            return "failed: Doddy's server couldn't stop it. Nothing changed. The user can try again later."
        }
    }
}
