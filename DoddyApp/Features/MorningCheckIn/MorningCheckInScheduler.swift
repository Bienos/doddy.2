import DoddyCore
import Foundation
import UserNotifications

/// Puts the morning check-in's notifications in iOS (ADR-220) and reads them back. Since 5 Dec 2026 (decision
/// 2026-12-05-morning-check-in-on-with-counts) each of the next `MorningCheckIn.daysAhead` mornings is its own
/// request carrying that day's counts ("Today: 3 reminders, 2 lists"), never a note's words or a list's name.
/// They are scheduled again whenever notes, lists or reminders change (`refreshIfChanged`, from `WidgetSync`) and at
/// launch, so the counts are as of the last change Doddy saw. With the Face ID lock on (ADR-723) they carry no counts.
@MainActor
enum MorningCheckInScheduler {
    enum Outcome: Equatable {
        /// Read back from iOS's pending list: this many mornings.
        case scheduled(Int)
        case off
        /// iOS notifications are off for Doddy, or not asked yet where Doddy mustn't ask; nothing was scheduled.
        case needsPermission
        case failed
    }

    /// The apply still running, if any. Each apply waits for the one before it, so quick changes
    /// can't interleave their remove and add steps and leave duplicate or stale notifications.
    private static var running: Task<Outcome, Never>?
    /// What the last good apply put in iOS: id → words. A refresh that would put the same is skipped.
    private static var lastApplied: [String: String]?

    /// Replaces whatever check-in requests are pending with the ones `settings` asks for. `askPermission` is true only
    /// where the person is looking at the setting (Settings); at launch and on a refresh iOS's question is never shown,
    /// since the check-in is on without anyone having asked for it.
    static func apply(_ settings: MorningCheckInSettings, askPermission: Bool = true) async -> Outcome {
        let previous = running
        let task = Task {
            _ = await previous?.value
            return await replace(with: settings, askPermission: askPermission)
        }
        running = task
        return await task.value
    }

    /// After a note, list or reminder changed: schedules again only when the mornings' words would change.
    static func refreshIfChanged() {
        let settings = MorningCheckInSettings.stored()
        guard settings.isOn else { return }
        let wanted = planned(settings, now: .now)
        guard Dictionary(wanted.map { ($0.request.id, $0.body) }, uniquingKeysWith: { first, _ in first }) != lastApplied else { return }
        Task { _ = await apply(settings, askPermission: false) }
    }

    private static func planned(_ settings: MorningCheckInSettings, now: Date) -> [(request: MorningCheckIn.Request, body: String)] {
        let language = NotificationLanguage.current
        let source = WidgetSync.shared.store
        // Counts only from a loaded store, and never with the Face ID lock on (ADR-723): then the plain question.
        let canCount = source?.hasLoaded == true && !AppLock.shared.lockOn
        let reminders = WidgetSync.shared.reminders?.reminders ?? []
        return MorningCheckIn.requests(settings, after: now).map { request in
            let counts = canCount ? source.map {
                MorningBriefing.counts(at: request.fireAt, memories: $0.memories, lists: $0.lists, reminders: reminders)
            } : nil
            return (request, MorningCheckIn.body(language, counts: counts))
        }
    }

    private static func replace(with settings: MorningCheckInSettings, askPermission: Bool) async -> Outcome {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        center.removePendingNotificationRequests(withIdentifiers: pending.filter(MorningCheckIn.isCheckIn(notificationID:)))
        lastApplied = nil
        let wanted = planned(settings, now: .now)
        guard !wanted.isEmpty else { return settings.isOn ? .failed : .off }

        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined, askPermission {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        guard status == .authorized || status == .provisional || status == .ephemeral else { return .needsPermission }

        let language = NotificationLanguage.current
        for (request, body) in wanted {
            let content = UNMutableNotificationContent()
            content.title = MorningCheckIn.title(language)
            content.body = body
            // Doddy stretching awake (ADR-323).
            if let art = NotificationArt.attachment(.yawnStretch) { content.attachments = [art] }
            content.sound = .default
            // A routine: never through a Focus (ADR-650).
            content.interruptionLevel = DoddyNotificationKind.morningCheckIn.interruptionLevel
            let trigger = UNCalendarNotificationTrigger(dateMatching: request.components, repeats: false)
            do {
                try await center.add(UNNotificationRequest(identifier: request.id, content: content, trigger: trigger))
            } catch {
                return .failed
            }
        }
        // Read back from iOS: every wanted morning at its time with its words, and no other check-in.
        let checkIns = await center.pendingNotificationRequests().filter { MorningCheckIn.isCheckIn(notificationID: $0.identifier) }
        let stale = checkIns.map(\.identifier).filter { id in !wanted.contains { $0.request.id == id } }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale)
            let left = Set(await center.pendingNotificationRequests().map(\.identifier))
            guard left.isDisjoint(with: stale) else { return .failed }
        }
        let allThere = wanted.allSatisfy { want in
            checkIns.contains { request in
                guard request.identifier == want.request.id, request.content.body == want.body,
                      let when = (request.trigger as? UNCalendarNotificationTrigger)?.dateComponents else { return false }
                return when.year == want.request.components.year && when.month == want.request.components.month
                    && when.day == want.request.components.day && when.hour == want.request.components.hour
                    && when.minute == want.request.components.minute
            }
        }
        guard allThere else { return .failed }
        lastApplied = Dictionary(wanted.map { ($0.request.id, $0.body) }, uniquingKeysWith: { first, _ in first })
        return .scheduled(wanted.count)
    }
}
