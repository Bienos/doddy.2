import Foundation

/// What a push from Doddy's messaging server asks the app to open when it is tapped. The server puts a
/// routing hint next to `aps` under the key `doddy` (`{"doddy":{"kind":"call-result"}}`); it is a kind
/// only, never a case id or any words, because a notification's payload is readable on the Lock Screen.
/// Anything else, including a kind this build does not know, opens nothing special: the app just opens.
public enum ServerPushKind: String, Equatable, Sendable {
    /// A call Doddy made for the person has its answer ready: open Files › Calls.
    case callResult = "call-result"
    /// A task Doddy worked on in the background finished: open Messages, where his message about it is.
    case errandResult = "errand-result"
    /// A file Doddy was making is ready (or failed): open Messages, where the file is.
    case fileReady = "file-ready"
    /// Doddy's server spotted a story for something on the person's radar (decision 2026-11-10-radar-alerts):
    /// open On my radar, where "Doddy spotted" lists it. Which follow and which story stay off the payload.
    case radar = "radar"
    /// A deal watch found a new leaflet offer (decision 2026-11-13-leaflet-results-and-deal-watches): open Shopping, which
    /// reads the watch's matches (`GET /v1/deal-watches/{id}/offers`). Which watch, item, shop and price stay off the payload.
    case dealWatch = "deal-watch"
    /// A fare watch found a deal (owner, 1 Dec 2026): open Fare watches, which reads the deal and its Kiwi.com link from
    /// `GET /v1/fare-watches`. Which watch, route and price stay off the payload, and off the notification's text too.
    case fareWatch = "fare-watch"
    /// The daily brief (`server/messaging/src/dailyBrief.ts`): open "Waiting for you", which lists what the server's gate
    /// held back, per kind. The notification counts kinds only.
    case brief = "brief"
    /// A price watch's push (a price under the limit, or a watch that stopped). It carries its kind only together with
    /// its reason code, for "Less like this" (`ServerPushHint`); a tap just opens the app, as before.
    case priceWatch = "price-watch"

    /// Opens "Waiting for you" when tapped. The app's screens wire this; DoddyCore only says it.
    public var opensBrief: Bool { self == .brief }

    /// Opens Messages when tapped (owner, 10 Nov 2026).
    public var opensMessages: Bool { self == .errandResult || self == .fileReady }

    /// Opens On my radar when tapped (owner's review, 12 Nov 2026: "Dotknięcie powiadomienia nie otwiera radaru").
    public var opensRadar: Bool { self == .radar }

    /// Opens Shopping when tapped (13 Nov 2026). The app's screens wire this; DoddyCore only says it.
    public var opensShopping: Bool { self == .dealWatch }

    /// Opens Fare watches when tapped (owner, 1 Dec 2026). The app's screens wire this; DoddyCore only says it.
    public var opensFareWatches: Bool { self == .fareWatch }

    public static func parse(_ userInfo: [AnyHashable: Any]) -> ServerPushKind? {
        guard let hint = userInfo["doddy"] as? [String: Any], let kind = hint["kind"] as? String else { return nil }
        return ServerPushKind(rawValue: kind)
    }
}
