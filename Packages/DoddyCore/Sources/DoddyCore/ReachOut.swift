import Foundation

/// How Doddy may reach the user on his own (decision 2026-11-30-doddy-reaches-you), as the messaging server keeps it
/// (`server/messaging/src/reachOut.ts`, `GET`/`PUT /v1/reach-out`). Doddy tells the user when a task he worked on ends, a
/// call he made has an answer, a file is ready, or a price he watches changes: a notification first, a text to the user's
/// own number only when no notification can reach them, and otherwise the result simply waits in the app. Both switches
/// start on; the server never sends words from the task, only a fixed sentence.
public struct ReachOutSettings: Codable, Equatable, Sendable {
    /// "Notifications from Doddy". Off: nothing is sent, and no text takes the notification's place.
    public let notifications: Bool
    /// "Texts when a notification can't reach me".
    public let texts: Bool
    /// A text can actually be sent: a verified number with Texts from Doddy on and no STOP.
    public let textsPossible: Bool
    /// The most unasked texts in a day.
    public let unaskedTextsPerDay: Int

    public init(notifications: Bool, texts: Bool, textsPossible: Bool, unaskedTextsPerDay: Int) {
        self.notifications = notifications
        self.texts = texts
        self.textsPossible = textsPossible
        self.unaskedTextsPerDay = unaskedTextsPerDay
    }
}

/// Only the switch being changed is sent; the server keeps the other one.
struct ReachOutBody: Encodable, Equatable {
    var notifications: Bool?
    var texts: Bool?
}

extension DoddyServerClient {
    public func reachOutSettings() async throws -> ReachOutSettings {
        try await getJSON("/v1/reach-out")
    }

    /// Changes one switch and returns both as the server now has them; a failure changes nothing on screen.
    public func setReachOut(notifications: Bool? = nil, texts: Bool? = nil) async throws -> ReachOutSettings {
        let response = try await authorized(.put, "/v1/reach-out", body: try Self.json(ReachOutBody(notifications: notifications, texts: texts)))
        guard response.status == 200, let value = try? JSONDecoder().decode(ReachOutSettings.self, from: response.body)
        else { throw Self.error(from: response) }
        return value
    }
}
