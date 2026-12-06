import DoddyCore
import SwiftUI
import UserNotifications

// "Less like this" and "Why this?" on the notification itself (DOD-10, DOD-11). The server names the category
// `ServerPushHint.adjustableCategoryID` only on a push of a kind Doddy tells on his own; a long press then shows the two
// actions. "Less like this" calls `PUT /v1/brief/less-like-this` in the background with the app's own sign-in
// (`ServerConfig.client()`), the same request as the button in "Waiting for you". Its outcome is kept on the iPhone
// (`PushFeedbackLog`, DoddyCore) until the server answers OK; a request that failed, or never got its answer, is shown on
// Home the next time the app opens, with Try again. Nothing says it worked unless the server answered OK (DOD-08).
// "Why this?" opens "Waiting for you" with that kind's reason in fixed words. Neither ever raises what Doddy tells.

enum PushFeedback {
    /// Adds the category to those already registered (iOS replaces the set). In the iPhone's language.
    static func registerCategory() async {
        let language = NotificationLanguage.current
        // It changes a setting on the server, so not from a locked iPhone (as the note reminders' actions, ADR-724); it
        // also needs the keychain's sign-in, which a locked iPhone may not give.
        let less = UNNotificationAction(identifier: ServerPushHint.lessLikeThisAction,
                                        title: BriefWords.lessLikeThisAction(language), options: [.authenticationRequired])
        let why = UNNotificationAction(identifier: ServerPushHint.whyThisAction,
                                       title: BriefWords.whyThisAction(language), options: [.foreground])
        let category = UNNotificationCategory(identifier: ServerPushHint.adjustableCategoryID, actions: [less, why],
                                              intentIdentifiers: [], options: [])
        let center = UNUserNotificationCenter.current()
        let existing = await center.notificationCategories().filter { $0.identifier != ServerPushHint.adjustableCategoryID }
        center.setNotificationCategories(existing.union([category]))
    }

    /// Handles the two actions; false for any other response, which the caller routes as before.
    static func handle(action: String, userInfo: [AnyHashable: Any]) async -> Bool {
        guard action == ServerPushHint.lessLikeThisAction || action == ServerPushHint.whyThisAction,
              let hint = ServerPushHint.parse(userInfo) else { return false }
        if action == ServerPushHint.whyThisAction {
            await MainActor.run { ShortcutRouter.shared.briefOpened(focus: hint.reason) }
            return true
        }
        // Only a kind Doddy tells on his own, as the server and this build both agree; anything else does nothing.
        guard let reason = hint.lessenable else { return true }
        await PushFeedbackModel.shared.lessLikeThis(reason)
        return true
    }
}

/// The requests "Less like this" made from a notification that the server hasn't confirmed, stored in UserDefaults.
@MainActor @Observable
final class PushFeedbackModel {
    static let shared = PushFeedbackModel()

    private(set) var log: PushFeedbackLog
    private(set) var busy = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        log = PushFeedbackLog.decoded(defaults.data(forKey: PushFeedbackLog.storageKey))
    }

    var unconfirmed: [ProactiveReason] { log.unconfirmed }

    /// Read again when the app comes back: a request made while it was in the background may have ended meanwhile.
    func reload() { log = PushFeedbackLog.decoded(defaults.data(forKey: PushFeedbackLog.storageKey)) }

    /// Written as sent before the request goes, so a request cut off by the app stopping is still unconfirmed next time.
    func lessLikeThis(_ reason: ProactiveReason) async {
        reload()
        log.began(reason, at: Date())
        save()
        guard let client = ServerConfig.client() else {
            log.failed(reason)
            save()
            return
        }
        do {
            _ = try await client.setLessLikeThis(reason, on: true)
            log.confirmed(reason)
        } catch {
            log.failed(reason)
        }
        save()
    }

    /// Try again from Home: the same request for each unconfirmed kind. It sets a state, so it never doubles anything.
    func retry() async {
        busy = true
        defer { busy = false }
        for reason in unconfirmed { await lessLikeThis(reason) }
    }

    func dismiss() {
        log.dismissAll()
        save()
    }

    private func save() {
        if let data = try? log.encoded() { defaults.set(data, forKey: PushFeedbackLog.storageKey) }
    }
}

/// Home's notice when "Less like this" from a notification wasn't confirmed by the server. Hidden otherwise.
struct PushFeedbackNotice: View {
    @Environment(\.scenePhase) private var scenePhase
    private let model = PushFeedbackModel.shared
    private let language = NotificationLanguage.current

    var body: some View {
        Group {
            if !model.unconfirmed.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label { Text(verbatim: BriefWords.pushFeedbackUnconfirmed(model.unconfirmed, language)) }
                        icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.subheadline)
                        .foregroundStyle(Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(BriefWords.pushFeedbackTryAgain(language)) { Task { await model.retry() } }
                            .buttonStyle(DoddyOutlineButtonStyle())
                            .disabled(model.busy)
                            .accessibilityIdentifier("home.pushFeedback.retry")
                        Button(BriefWords.pushFeedbackDismiss(language)) { model.dismiss() }
                            .buttonStyle(DoddyOutlineButtonStyle())
                            .accessibilityIdentifier("home.pushFeedback.dismiss")
                        Spacer(minLength: 0)
                    }
                }
                .doddyCard(padding: 14)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("home.pushFeedback")
            }
        }
        .onAppear { model.reload() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.reload() } }
    }
}
