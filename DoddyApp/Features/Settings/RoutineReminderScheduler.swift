import DoddyCore
import Foundation
import UserNotifications

/// Puts a routine arrangement's reminders on the iPhone (LEARNING_LOOP.md §14). The rules are DoddyCore's
/// `RoutineReminderPlan`, tested on Linux: only active arrangements, only with learning on and connections not paused,
/// at most seven dated reminders each, never at or after the expiry. Each is a one-off `UNCalendarNotificationTrigger`
/// for one date and time, so with Doddy never opened again the reminders stop by themselves, and never pass the expiry.
/// A reminder only says it is time; it runs nothing. Tapping it opens Doddy (`TimerBanners`), where the person asks for
/// the routine and every step shows its card first.
///
/// Not compiled on Linux (the hosted `ios-build` job is its first compile); not run on a device.
@MainActor
enum RoutineReminderScheduler {
    static func sync(_ reminders: [RoutineReminder], askPermission: Bool = false) async {
        let center = UNUserNotificationCenter.current()
        let ours = await center.pendingNotificationRequests().map(\.identifier).filter(RoutineReminder.isReminder(notificationID:))
        let wanted = Set(reminders.map(\.identifier))
        let stale = ours.filter { !wanted.contains($0) }
        if !stale.isEmpty { center.removePendingNotificationRequests(withIdentifiers: stale) }
        guard !reminders.isEmpty else { return }
        if askPermission { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        let waiting = Set(ours)
        for reminder in reminders where !waiting.contains(reminder.identifier) {
            let content = UNMutableNotificationContent()
            content.title = reminder.title
            content.body = reminder.body
            content.interruptionLevel = .active
            let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.fireAt)
            let trigger = UNCalendarNotificationTrigger(dateMatching: when, repeats: false)
            try? await center.add(UNNotificationRequest(identifier: reminder.identifier, content: content, trigger: trigger))
        }
    }
}
