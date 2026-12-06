import Foundation

/// What a push from Doddy's messaging server says about itself next to `aps` (`server/messaging/src/outbox.ts`,
/// `pushData`): its kind and, for an item that passed the server's gate, the gate's reason code and whether "Less like
/// this" applies (`{"doddy":{"kind":"fare-watch","reason":"fare_below_typical","adjustable":true}}`). Fixed codes only,
/// never words, ids or prices: the payload is readable on the Lock Screen.
public struct ServerPushHint: Equatable, Sendable {
    /// The notification category the server names on an adjustable push (`ADJUSTABLE_PUSH_CATEGORY` in `apns.ts`). The app
    /// registers it with two actions: "Less like this" (in the background) and "Why this?" (opens "Waiting for you").
    public static let adjustableCategoryID = "DODDY_ADJUSTABLE_PUSH"
    public static let lessLikeThisAction = "DODDY_LESS_LIKE_THIS"
    public static let whyThisAction = "DODDY_WHY_THIS"

    public let kind: ServerPushKind?
    /// The gate's reason; nil when the push has none or this build doesn't know the code.
    public let reason: ProactiveReason?
    /// The server's word that "Less like this" applies.
    public let adjustable: Bool

    public init(kind: ServerPushKind?, reason: ProactiveReason?, adjustable: Bool) {
        self.kind = kind
        self.reason = reason
        self.adjustable = adjustable
    }

    /// Nil when the push isn't from Doddy's server (no `doddy` dictionary).
    public static func parse(_ userInfo: [AnyHashable: Any]) -> ServerPushHint? {
        guard let hint = userInfo["doddy"] as? [String: Any] else { return nil }
        let reason = (hint["reason"] as? String).flatMap(ProactiveReason.init(rawValue:))
        return ServerPushHint(kind: ServerPushKind.parse(userInfo), reason: reason, adjustable: hint["adjustable"] as? Bool ?? false)
    }

    /// The reason "Less like this" on this notification lowers: only when the server says it applies and this build agrees
    /// the kind is one Doddy tells on his own. A result the person waits for never offers it (DOD-10).
    public var lessenable: ProactiveReason? {
        guard adjustable, let reason, reason.canLessen else { return nil }
        return reason
    }
}

/// "Less like this" tapped on a notification, kept on the iPhone until the server answers. The action runs in the
/// background, so its outcome can't be shown at once: a request the server didn't confirm (it failed, or the app was
/// stopped before the answer came) is shown the next time the app opens, with Try again. Nothing here ever says it worked
/// unless the server answered OK (DOD-08). The request sets a state, so trying again never doubles anything.
public struct PushFeedbackLog: Codable, Equatable, Sendable {
    public static let storageKey = "doddy.pushLessLikeThis.v1"

    public enum State: String, Codable, Equatable, Sendable {
        /// Sent; no answer yet. Still this when the app opens again: the answer never came, so it is unconfirmed.
        case sending
        /// The server refused it, or it couldn't be reached.
        case failed
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let reason: String
        public var state: State
        public let at: Date
    }

    /// Requests not confirmed by the server, oldest first. A confirmed one is removed.
    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) { self.entries = entries }

    /// The stored log, or an empty one when nothing (or something unreadable) is stored.
    public static func decoded(_ data: Data?) -> PushFeedbackLog {
        guard let data, let log = try? JSONDecoder().decode(PushFeedbackLog.self, from: data) else { return PushFeedbackLog() }
        return log
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// Written before the request goes, so an app stopped mid-request still knows it is unconfirmed.
    public mutating func began(_ reason: ProactiveReason, at now: Date) {
        entries.removeAll { $0.reason == reason.rawValue }
        entries.append(Entry(reason: reason.rawValue, state: .sending, at: now))
    }

    /// The server answered OK: nothing left to say about it.
    public mutating func confirmed(_ reason: ProactiveReason) {
        entries.removeAll { $0.reason == reason.rawValue }
    }

    public mutating func failed(_ reason: ProactiveReason) {
        guard let i = entries.firstIndex(where: { $0.reason == reason.rawValue }) else { return }
        entries[i].state = .failed
    }

    /// The person dismissed the notice: they know it didn't go through.
    public mutating func dismissAll() { entries.removeAll() }

    /// What the app shows when it opens: every request the server didn't confirm, as known reasons. A request still
    /// `sending` from an earlier run counts: its answer never came, so it is not success.
    public var unconfirmed: [ProactiveReason] {
        entries.compactMap { ProactiveReason(rawValue: $0.reason) }.filter(\.canLessen)
    }
}

extension BriefWords {
    /// The notice shown when the app opens after "Less like this" on a notification wasn't confirmed.
    public static func pushFeedbackUnconfirmed(_ reasons: [ProactiveReason], _ l: NotificationLanguage) -> String {
        let what = reasons.map { reason($0, l) }.joined(separator: "; ")
        return l == .polish
            ? "„Mniej takich” z powiadomienia nie dotarło do serwera Doddy'ego (\(what)). Nic się nie zmieniło."
            : "“Less like this” from a notification didn't reach Doddy's server (\(what)). Nothing changed."
    }

    public static func pushFeedbackTryAgain(_ l: NotificationLanguage) -> String { l == .polish ? "Spróbuj ponownie" : "Try again" }
    public static func pushFeedbackDismiss(_ l: NotificationLanguage) -> String { l == .polish ? "Zamknij" : "Dismiss" }

    /// "Why this?" opened from a notification: the heading of the card that explains it.
    public static func whyThisNotification(_ l: NotificationLanguage) -> String {
        l == .polish ? "Skąd to powiadomienie" : "Why you got this notification"
    }
}
