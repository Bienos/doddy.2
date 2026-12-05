import Foundation

/// The daily brief (phase 3, "earn proactivity"; `server/messaging/src/dailyBrief.ts`, `GET`/`PUT /v1/brief`). Items the
/// server's gate held back instead of interrupting (a leaflet deal, a fare under the usual price, a story past the day's
/// two) are told once a day, as one notification at the time the person picked: 08:30 by default, never in quiet hours.
/// The notification counts kinds only; tapping it opens "Waiting for you", which lists what was held per kind, from
/// here. Results the person waits for and items with a deadline still notify at once, as before.
public struct DailyBriefState: Codable, Equatable, Sendable {
    /// The brief is sent (on by default).
    public let enabled: Bool
    /// "HH:MM" in the person's own time zone.
    public let time: String
    /// The language of the notification's fixed sentences: "pl" or "en".
    public let language: String
    /// What the gate held in the last two days, per kind and reason, newest first.
    public let waiting: [WaitingItem]
    /// The reason codes the person asked "less like this" for; empty from a server that doesn't know it yet.
    public let lessLikeThis: [String]

    public init(enabled: Bool, time: String, language: String, waiting: [WaitingItem], lessLikeThis: [String] = []) {
        self.enabled = enabled
        self.time = time
        self.language = language
        self.waiting = waiting
        self.lessLikeThis = lessLikeThis
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        time = try c.decode(String.self, forKey: .time)
        language = try c.decode(String.self, forKey: .language)
        waiting = try c.decode([WaitingItem].self, forKey: .waiting)
        lessLikeThis = try c.decodeIfPresent([String].self, forKey: .lessLikeThis) ?? []
    }

    /// Whether the person asked for less of this kind.
    public func isLessened(_ reason: String) -> Bool { lessLikeThis.contains(reason) }

    /// Hour and minute of `time`, or 08:30 when the server sent something unreadable.
    public var clock: (hour: Int, minute: Int) {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return (8, 30) }
        return (parts[0], parts[1])
    }

    /// "HH:MM" for an hour and minute, as the server takes it.
    public static func time(hour: Int, minute: Int) -> String { String(format: "%02d:%02d", hour, minute) }
}

/// One row of "Waiting for you": a kind of item and how many the gate held. Codes only, never an item's words.
public struct WaitingItem: Codable, Equatable, Sendable, Identifiable {
    /// The server's source: `deal_watch`, `fare_watch`, `watch`, `radar`, `errand`, `studio`, `call_result`, `file_watch`.
    public let source: String
    /// The reason code (`deal_found`, `fare_below_typical`, …).
    public let reason: String
    public let count: Int
    public let lastAt: String

    public var id: String { "\(source):\(reason)" }

    public init(source: String, reason: String, count: Int, lastAt: String) {
        self.source = source
        self.reason = reason
        self.count = count
        self.lastAt = lastAt
    }

    /// Where the items of this kind wait in the app.
    public var place: WaitingPlace { WaitingPlace(source: source) }

    /// The reason in plain fixed words ("Why this?"); nil for a code this build doesn't know.
    public var why: ProactiveReason? { ProactiveReason(rawValue: reason) }
}

/// The reason codes of the server's gate (`server/messaging/src/proactiveGate.ts`, `REASONS`) that the app explains in
/// fixed words ("Why this?"). Never model text: the app maps each case to a line of its own.
public enum ProactiveReason: String, Equatable, Sendable, CaseIterable {
    // Things Doddy tells on his own: "Less like this" applies.
    case priceBelowLimit = "price_below_limit"
    case watchStopped = "watch_stopped"
    case fareBelowLimit = "fare_below_limit"
    case fareBelowTypical = "fare_below_typical"
    case dealFound = "deal_found"
    case storyOnTopic = "story_on_topic"
    // Results the person asked for and waits for: never lowered.
    case taskDone = "task_done"
    case taskFailed = "task_failed"
    case itemReady = "item_ready"
    case itemNeedsLook = "item_needs_look"
    case itemFailed = "item_failed"
    case callAnswered = "call_answered"
    case fileReady = "file_ready"
    case fileFailed = "file_failed"
    case radarSummary = "radar_summary"

    /// "Less like this" can be asked for this kind (the server's `adjustable`: routine kinds only).
    public var canLessen: Bool {
        switch self {
        case .priceBelowLimit, .watchStopped, .fareBelowLimit, .fareBelowTypical, .dealFound, .storyOnTopic: true
        default: false
        }
    }
}

/// The screen where held items of a kind are; the app's screens wire each one, DoddyCore only says which.
public enum WaitingPlace: String, Equatable, Sendable, CaseIterable {
    case priceAlerts, fareWatches, shopping, radar, messages, calls

    public init(source: String) {
        switch source {
        case "deal_watch": self = .priceAlerts
        case "fare_watch": self = .fareWatches
        case "watch": self = .shopping
        case "radar": self = .radar
        case "call_result": self = .calls
        default: self = .messages
        }
    }
}

/// The time the person chose falls in quiet hours (21:00 to 08:00 by default): the server refuses it.
public struct BriefTimeInQuietHours: Error, Equatable, Sendable {}

struct DailyBriefBody: Encodable, Equatable {
    var enabled: Bool?
    var time: String?
    var language: String?
}

extension DoddyServerClient {
    public func dailyBrief() async throws -> DailyBriefState {
        try await getJSON("/v1/brief")
    }

    /// Changes the switch, the time or the language, and returns what the server now has; a failure changes nothing.
    /// A time in quiet hours throws `BriefTimeInQuietHours`.
    public func setDailyBrief(enabled: Bool? = nil, time: String? = nil, language: String? = nil) async throws -> DailyBriefState {
        let response = try await authorized(.put, "/v1/brief", body: try Self.json(DailyBriefBody(enabled: enabled, time: time, language: language)))
        if response.status == 400, let body = try? JSONDecoder().decode(BriefErrorBody.self, from: response.body),
           body.error == "brief_in_quiet_hours" {
            throw BriefTimeInQuietHours()
        }
        guard response.status == 200, let value = try? JSONDecoder().decode(DailyBriefState.self, from: response.body)
        else { throw Self.error(from: response) }
        return value
    }

    /// "Less like this" for one kind (`on`), or that kind back to its default; returns what the server now has. It only
    /// ever lowers: nothing here can make Doddy tell more than the default (DOD-10).
    public func setLessLikeThis(_ reason: ProactiveReason, on: Bool) async throws -> DailyBriefState {
        let response = try await authorized(.put, "/v1/brief/less-like-this", body: try Self.json(LessLikeThisBody(reason: reason.rawValue, on: on)))
        guard response.status == 200, let value = try? JSONDecoder().decode(DailyBriefState.self, from: response.body)
        else { throw Self.error(from: response) }
        return value
    }

    /// "Show these again": every kind back to its default.
    public func showAllAgain() async throws -> DailyBriefState {
        let response = try await authorized(.delete, "/v1/brief/less-like-this", body: nil)
        guard response.status == 200, let value = try? JSONDecoder().decode(DailyBriefState.self, from: response.body)
        else { throw Self.error(from: response) }
        return value
    }
}

struct LessLikeThisBody: Encodable, Equatable {
    let reason: String
    let on: Bool
}

private struct BriefErrorBody: Decodable { let error: String }

/// What "Waiting for you" and the brief's settings say, Polish and English side by side (as `FareWatchWords`). Fixed
/// sentences only: no item's words and no model text.
public enum BriefWords {
    // MARK: Waiting for you

    public static func title(_ l: NotificationLanguage) -> String { text(l, "Czeka na Ciebie", "Waiting for you") }
    public static func intro(_ l: NotificationLanguage) -> String {
        text(l, "Te rzeczy nie były pilne, więc nie przerywałem Ci nimi dnia. Dotknij rodzaju, żeby je zobaczyć.",
             "These weren't urgent, so I didn't interrupt your day with them. Tap a kind to see them.")
    }
    public static func loading(_ l: NotificationLanguage) -> String { text(l, "Sprawdzam, co czeka…", "Checking what's waiting…") }
    public static func empty(_ l: NotificationLanguage) -> String {
        text(l, "Nic nie czeka. Gdy coś odłożę na później, pojawi się tutaj.", "Nothing is waiting. When I hold something back, it shows up here.")
    }
    public static func noServer(_ l: NotificationLanguage) -> String {
        text(l, "Ta wersja nie łączy się z serwerem Doddy'ego, więc nic tu nie czeka.", "This build doesn't connect to Doddy's server, so nothing waits here.")
    }
    public static func loadFailed(_ l: NotificationLanguage) -> String {
        text(l, "Nie udało się sprawdzić, co czeka. Spróbuj ponownie.", "Couldn't check what's waiting. Try again.")
    }
    public static func tryAgain(_ l: NotificationLanguage) -> String { text(l, "Spróbuj ponownie", "Try again") }
    public static func done(_ l: NotificationLanguage) -> String { text(l, "Gotowe", "Done") }

    /// The kind's name, as the brief's notification groups it.
    public static func kind(_ source: String, _ l: NotificationLanguage) -> String {
        switch source {
        case "deal_watch": return text(l, "Promocje z gazetek", "Leaflet deals")
        case "fare_watch": return text(l, "Loty", "Flights")
        case "watch": return text(l, "Ceny", "Prices")
        case "radar": return text(l, "Na radarze", "On my radar")
        default: return text(l, "Inne", "Other")
        }
    }

    public static func count(_ n: Int, _ l: NotificationLanguage) -> String { text(l, "Czeka: \(n)", "\(n) waiting") }

    // MARK: Settings

    public static func toggle(_ l: NotificationLanguage) -> String { text(l, "Podsumowanie dnia", "Daily brief") }
    public static func time(_ l: NotificationLanguage) -> String { text(l, "Godzina podsumowania", "Brief time") }
    public static func footer(_ l: NotificationLanguage) -> String {
        text(l, "Rzeczy, które nie są pilne, zbieram w jedno powiadomienie dziennie. Gdy nic nie czeka, nic nie wysyłam. Wyniki, na które czekasz, i rzeczy z terminem nadal przychodzą od razu.",
             "Things that aren't urgent come together in one notification a day. When nothing is waiting, nothing is sent. Results you're waiting for and things with a deadline still arrive at once.")
    }
    public static func inQuietHours(_ l: NotificationLanguage) -> String {
        text(l, "Ta godzina wypada w godzinach ciszy. Wybierz inną.", "That time is in quiet hours. Pick another.")
    }
    public static func saveFailed(_ l: NotificationLanguage) -> String {
        text(l, "Nie udało się zapisać. Nic się nie zmieniło.", "Couldn't save. Nothing changed.")
    }

    private static func text(_ l: NotificationLanguage, _ polish: String, _ english: String) -> String {
        l == .polish ? polish : english
    }
}
