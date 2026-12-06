import DoddyCore
import Foundation
import UserNotifications

/// Note reminders (M4a, ADR-190) as local notifications. Only identifiers starting with
/// `MemoryReminder.notificationPrefix` are scheduled here; timers and event nudges
/// (`DeviceConnections`) and server pushes share the same iOS queue and are never touched.
/// No badge, no remote registration. Time Sensitive since ADR-650: the user set it for a moment,
/// so a Focus lets it through where they allow Time Sensitive notifications.
struct SystemNoteNotifications: NoteNotificationScheduling {
    static let categoryID = "DODDY_NOTE_REMINDER"
    /// Repeating reminders (ADR-211): "In 1 hour" and "Done this time"; no "Tomorrow 09:00" (owner
    /// decision R4) and no Stop, which is on the note only.
    static let repeatingCategoryID = "DODDY_NOTE_REPEATING_REMINDER"
    /// Place reminders: no snooze (a place comes back on the next arrival).
    static let placeCategoryID = "DODDY_NOTE_PLACE_REMINDER"
    /// The same for a list: "Open list" (ADR-652).
    static let placeListCategoryID = "DODDY_LIST_PLACE_REMINDER"
    static let threadID = "doddy-note-reminders"
    static let openAction = "NOTE_OPEN"
    static let hourAction = "NOTE_IN_1_HOUR"
    static let tomorrowAction = "NOTE_TOMORROW_0900"
    static let doneAction = "NOTE_DONE"
    static let memoryIDKey = "memoryID"

    /// Long-press actions. Adds Doddy's category to any already registered (iOS replaces the set).
    static func registerCategory() async {
        // In the iPhone's language: Polish or English (ADR-213). Re-registered when it changes.
        let language = NotificationLanguage.current
        let title = { (action: NoteReminderCopy.Action) in NoteReminderCopy.action(action, language) }
        let open = UNNotificationAction(identifier: openAction, title: title(.openNote), options: [.foreground])
        // Done, In 1 hour and Tomorrow change a reminder, so not from a locked iPhone (ADR-724).
        let hour = UNNotificationAction(identifier: hourAction, title: title(.inAnHour), options: [.authenticationRequired])
        let tomorrow = UNNotificationAction(identifier: tomorrowAction, title: title(.tomorrowMorning), options: [.authenticationRequired])
        let done = UNNotificationAction(identifier: doneAction, title: title(.done), options: [.authenticationRequired])
        let doneThisTime = UNNotificationAction(identifier: doneAction, title: title(.doneThisTime), options: [.authenticationRequired])
        let category = UNNotificationCategory(
            identifier: categoryID, actions: [open, hour, tomorrow, done], intentIdentifiers: [], options: [])
        let repeatingCategory = UNNotificationCategory(
            identifier: repeatingCategoryID, actions: [open, hour, doneThisTime], intentIdentifiers: [], options: [])
        let placeCategory = UNNotificationCategory(
            identifier: placeCategoryID, actions: [open, done], intentIdentifiers: [], options: [])
        // The same identifiers as above with the list's words, so the router needs no new case.
        let openList = UNNotificationAction(identifier: openAction, title: title(.openList), options: [.foreground])
        let placeListCategory = UNNotificationCategory(
            identifier: placeListCategoryID, actions: [openList, done], intentIdentifiers: [], options: [])
        let ours: Set<String> = [categoryID, repeatingCategoryID, placeCategoryID, placeListCategoryID]
        let center = UNUserNotificationCenter.current()
        let existing = await center.notificationCategories().filter { !ours.contains($0.identifier) }
        center.setNotificationCategories(existing.union([category, repeatingCategory, placeCategory, placeListCategory]))
    }

    func authorization() async -> NotificationAuthorization {
        Self.map(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    func requestAuthorization() async -> NotificationAuthorization {
        // Same options as timers and Doddy's updates; no badge, no provisional delivery.
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await authorization()
    }

    func locationReadiness() async -> LocationReadiness {
        await PlaceLocation.shared.readiness()
    }

    func add(_ notification: NoteReminderNotification) async throws {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = Self.threadID
        content.interruptionLevel = DoddyNotificationKind.noteReminder.interruptionLevel
        content.userInfo = [Self.memoryIDKey: notification.memoryID.uuidString]
        // Doddy reaching for it (ADR-313), the pose for a reminder waiting; no extra words.
        if let art = NotificationArt.attachment(.reachingHigh) { content.attachments = [art] }

        switch notification.category {
        case .once: content.categoryIdentifier = Self.categoryID
        case .repeating: content.categoryIdentifier = Self.repeatingCategoryID
        case .place: content.categoryIdentifier = Self.placeCategoryID
        case .placeList: content.categoryIdentifier = Self.placeListCategoryID
        }

        let trigger: UNNotificationTrigger
        if let match = notification.repeatMatch {
            // Repeats at this clock time in the zone it was set in (ADR-211).
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: match.timeZoneID) ?? .current
            var components = DateComponents(day: match.day, hour: match.hour, minute: match.minute, second: 0, weekday: match.weekday)
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
            try await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger))
            return
        }
        switch notification.trigger {
        case .time(let fireAt, let timeZoneID):
            // Pinned to the zone the reminder was set in, so it fires at the confirmed moment even
            // if the iPhone's zone changes (owner decision D3).
            let zone = TimeZone(identifier: timeZoneID) ?? .current
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireAt)
            components.calendar = calendar
            components.timeZone = zone
            trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        case .place(let place):
            trigger = PlaceLocation.trigger(for: place, identifier: notification.identifier)
        }

        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: notification.identifier, content: content, trigger: trigger))
    }

    func pendingIdentifiers() async -> Set<String> {
        Set(await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier))
    }

    func deliveredIdentifiers() async -> Set<String> {
        Set(await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier))
    }

    func remove(_ identifiers: [String]) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    private static func map(_ status: UNAuthorizationStatus) -> NotificationAuthorization {
        switch status {
        case .authorized, .provisional, .ephemeral: .allowed
        case .denied: .denied
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }
}

/// Handles taps and actions on note reminders. `TimerBanners` (the app's one notification
/// delegate) forwards responses here; responses for other notifications are ignored.
@MainActor
final class NoteReminderRouter {
    static let shared = NoteReminderRouter()

    /// Set at launch, before a background action can arrive.
    var reminders: NoteReminderStore?

    func handle(action: String, requestID: String, memoryString: String?) async {
        guard let reminderID = MemoryReminder.reminderID(fromNotificationID: requestID), let reminders else { return }
        switch action {
        case SystemNoteNotifications.hourAction:
            await reminders.snoozeForAnHour(reminderID: reminderID)
        case SystemNoteNotifications.tomorrowAction:
            await reminders.later(reminderID: reminderID)
        case SystemNoteNotifications.doneAction:
            await reminders.done(reminderID: reminderID)
        case UNNotificationDismissActionIdentifier:
            break
        default:  // tap or "Open note"
            if let memoryString, let memoryID = UUID(uuidString: memoryString) {
                reminders.pendingOpenMemoryID = memoryID
            }
        }
    }
}

extension TimerBanners {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let requestID = response.notification.request.identifier
        // "Less like this" or "Why this?" on a push of a kind Doddy tells on his own (PushFeedback.swift). A plain tap on the
        // same push is not one of them and is routed below, as before.
        if await PushFeedback.handle(action: action, userInfo: response.notification.request.content.userInfo) { return }
        // A call Doddy made for the person has its answer ready (ADR-730): the tap opens Files › Calls,
        // where the recap is. The push says only that (the server sends a kind, never words or ids).
        let serverPush = ServerPushKind.parse(response.notification.request.content.userInfo)
        if serverPush == .callResult {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.callRecapsOpened() }
            }
            return
        }
        // A task or a file Doddy finished (owner, 10 Nov 2026): Messages opens, where his message about it is. A task's
        // result is fetched at the same time (12 Nov 2026), so it is in the thread even if the app hadn't asked yet;
        // Messages shows it as it arrives.
        if serverPush?.opensMessages == true {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.messagesOpened() }
                if serverPush == .errandResult { await Task { @MainActor in await ErrandsModel.shared.refresh() }.value }
            }
            return
        }
        // A story Doddy's server spotted for something on the radar (decision 2026-11-13-radar-fixes): On my radar opens,
        // where "Doddy spotted" lists it. The push says only its kind, never the follow or the story.
        if serverPush?.opensRadar == true {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.radarOpened() }
            }
            return
        }
        // A new leaflet offer for a price alert (decision 2026-11-14-price-alerts-screen): Shopping opens on Price alerts. The
        // push says only its kind, never the item, the shop or the price.
        if serverPush?.opensShopping == true {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.priceAlertsOpened() }
            }
            return
        }
        // A fare watch's deal (owner, 1 Dec 2026): Fare watches opens, where the route, the price and the Kiwi.com link are.
        // The push says only its kind, and its text names none of them.
        if serverPush?.opensFareWatches == true {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.fareWatchesOpened() }
            }
            return
        }
        // The daily brief: "Waiting for you" opens, which lists what the server held back. The push counts kinds only.
        if serverPush?.opensBrief == true {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.briefOpened() }
            }
            return
        }
        // The weekly tidy-up (ADR-228) opens its screen; nothing changes until the user taps.
        if TidyUp.isTidyUp(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.tidyUpOpened() }
            }
            return
        }
        // The weekly "Open Doddy faster" reminder (ADR-559) opens the ways to open Doddy.
        if OpenWaysReminder.isReminder(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.openWaysOpened() }
            }
            return
        }
        // A routine's reminder (LEARNING_LOOP.md §14) just opens Doddy; nothing runs. The person asks for the routine and
        // each step shows its card first.
        if RoutineReminder.isReminder(notificationID: requestID) { return }
        // A birthday (ADR-288) just opens Doddy; nothing else happens.
        if Birthdays.isBirthday(notificationID: requestID) { return }
        // The weekly plan (ADR-651) opens its screen.
        if WeeklyPlan.isPlan(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.weeklyPlanOpened() }
            }
            return
        }
        // The weekly look-back (ADR-306) opens its screen.
        if WeeklyLookBack.isLookBack(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.weeklyLookBackOpened() }
            }
            return
        }
        // The evening wrap-up (ADR-261) opens its screen; nothing moves until the user taps.
        if EveningWrapUp.isWrapUp(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.eveningWrapUpOpened() }
            }
            return
        }
        // "A thought is ready for review" (ADR-785) opens that note; opening it is what the
        // review log records. Nothing else changes.
        if ThoughtReview.isReview(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier,
               let memoryString = response.notification.request.content.userInfo[ThoughtReview.memoryIDKey] as? String,
               let memoryID = UUID(uuidString: memoryString) {
                await MainActor.run {
                    ThoughtReviewScheduler.opened(memoryID)
                    NoteReminderRouter.shared.reminders?.pendingOpenMemoryID = memoryID
                }
            }
            return
        }
        // A timer's or wind-down's "done" (ADR-780) just opens Doddy.
        if CountdownSession.isCountdown(notificationID: requestID) { return }
        // The morning check-in (ADR-220) opens its screen; nothing else happens until the user taps.
        if MorningCheckIn.isCheckIn(notificationID: requestID) {
            if action != UNNotificationDismissActionIdentifier {
                await MainActor.run { ShortcutRouter.shared.morningCheckInOpened() }
            }
            return
        }
        let memoryString = response.notification.request.content.userInfo[SystemNoteNotifications.memoryIDKey] as? String
        await NoteReminderRouter.shared.handle(action: action, requestID: requestID, memoryString: memoryString)
    }
}
