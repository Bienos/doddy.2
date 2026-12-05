import Foundation

/// "Pause all connections" (docs/design/SETTINGS_AND_CONNECTIONS.md §6): one switch that stops
/// Doddy using every other app and online account at once, without touching iOS permissions or
/// each connection's own switch. Saved notes stay available. Turning it off restores exactly the
/// connections that were on before.
public enum ConnectionPause {
    /// Per-device preference key (@AppStorage). Off unless the user turns it on.
    public static let preferenceKey = "connections.pauseAll"

    /// True for tool calls that would reach another app or account.
    public static func applies(to request: VoiceToolRequest) -> Bool {
        switch request {
        case .searchMemories, .saveMemory, .unsupported, .invalid, .needsClarification, .startTranslator, .stopTranslator,
             .calculate, .convertUnits, .parkingSpot, .addIngredients,
             .addToList, .readList, .checkOff, .removeFromList, .createList, .noteCapabilityGap,
             .startStopwatch, .stopStopwatch, .checkStopwatch, .openTrainingPlan, .followNews,
             .startFocus, .stopFocus, .checkFocus, .startWindDown, .stopWindDown, .pauseResume:
            // The stopwatch is Doddy's own tool on this iPhone (ADR-652), and so are the plan screen
            // (ADR-626), the follow list of Following (ADR-657), and the focus timer and wind-down
            // (decision 2026-11-10-timers-by-voice): no other app or account.
            false
        case .checkErrands:
            // Reads the tasks Doddy keeps for the user (ADR-570); no other app or account.
            false
        case .changeNote, .deleteNote, .cancelNoteReminder, .renameList, .deleteList, .clearTicked, .unfollowNews, .cancelTask,
             .untickAll, .deleteTask, .pinNote, .snoozeNoteReminder,
             .openScreen, .changeSetting:
            // Doddy's own notes, lists and follows on this iPhone, and stopping one of Doddy's own tasks (decision
            // 2026-11-27-voice-first-doddy): no other app or account, and a stop is never held back.
            false
        case .lostWallet:
            // Doddy's own checklist (ADR-692); a page or a call opens only on the person's tap, like any link.
            false
        case .stopMorningCalls:
            // Stopping Doddy's own morning calls (decision 2026-11-14-morning-call) is never held back: it only stops calls.
            false
        case .handOverErrand, .makeSomething:
            // Doddy's server searches and reads the web for it (ADR-570, ADR-740).
            true
        case .polandInfo:
            // The iPhone reads IMGW's, GIOŚ's or NBP's public service: another service, so Pause all stops it.
            true
        case .findDeals:
            // Doddy's server fetches the chains' leaflet pages for it (SHOPPING.md).
            true
        case .watchFares:
            // Doddy's server searches Kiwi.com for it, twice a day (owner, 1 Dec 2026).
            true
        case .unwatchFares:
            // Stopping a fare watch is never held back: it only stops the searches.
            false
        case .lookAtScreen:
            // A picture of another app's screen goes to Doddy's server and Anthropic
            // (decision 2026-11-09-doddy-looks-at-the-screen).
            true
        case .draftInvoice:
            // A draft on this iPhone's screen (ADR-677); no other app or account is used.
            false
        case .whereAmI:
            // The rounded position goes to Apple's geocoder for the area's name (decision 2026-11-14-approximate-location-by-voice).
            true
        case .readCalendar, .findFreeTime, .leaveBy, .createCalendarEvent, .createReminder, .lookupContact, .upcomingBirthdays, .setTimer,
             .openMap, .openFoodApp, .openShop, .runShortcut, .draftMessage, .callContact, .draftBlikTransfer, .makePresentation, .readSteps, .readHealthWeek, .findPhotos, .openCamera, .controlHome, .cloudTool, .changeCalendarEvent, .changeReminder,
             .deleteCalendarEvent, .deleteReminder, .setAlarm, .undoLast,
             .deleteCalendarEvents, .moveReminders, .listAlarms, .cancelAlarm,
             .convertCurrency, .textMe, .textContact, .tellByPhone, .callMeLater, .callMeNow, .callMeEveryMorning, .callPlaces:
            // Currency rates come from the ECB's public file, another service (ADR-300). A text,
            // or a call booked for later, goes through Doddy's server and Twilio (ADR-750).
            true
        case .remindAboutNote(let draft):
            // A time stays inside Doddy; a place is looked up in Apple Maps, another service.
            if case .place = draft.target { true } else { false }
        }
    }

    /// What the agent hears instead of a result. Nothing was looked up or changed.
    public static let reply = "paused: the user has paused all connections in Settings, so Doddy didn't use any other app or account. Nothing was looked up or changed. Tell the user in one sentence; they can turn connections back on in Settings, Connections, or on the conversation screen."
}
