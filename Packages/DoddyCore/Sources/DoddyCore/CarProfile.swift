import Foundation

// Doddy in the car (ADR-338, groundwork for CarPlay, ADR-317). The owner decided on 2026-10-11:
// in the car Doddy may look things up, and may save a note or add list items after a spoken
// "yes" to an exact read-back, because both stay on the iPhone and can be undone there. Nothing
// else that changes something, and nothing that leaves the iPhone, happens while driving. The
// car screen itself waits for Apple's CarPlay entitlement; these rules are written and tested
// first so that screen can only use them.

public enum CarDecision: Equatable, Sendable {
    /// Read-only: answered out loud as usual.
    case run
    /// A local, undoable write: Doddy reads back exactly this and waits for a spoken yes.
    case askAloud(readBack: String)
    /// Not while driving; the reply tells the agent why.
    case refuse(reason: String)
}

public enum CarProfile {
    public static func decision(for request: VoiceToolRequest) -> CarDecision {
        switch request {
        case .searchMemories, .readCalendar, .findFreeTime, .upcomingBirthdays, .readSteps, .readHealthWeek, .findPhotos, .lookAtScreen, .calculate, .convertUnits,
             .convertCurrency, .readList, .listAlarms, .checkStopwatch, .checkFocus, .needsClarification, .unsupported, .invalid:
            return .run
        case .noteCapabilityGap:
            // Bookkeeping on the iPhone (ADR-440): one category, none of the user's data, nothing to undo.
            return .run
        case .whereAmI:
            // The rough area, answered aloud (decision 2026-11-14-approximate-location-by-voice): a read, nothing on screen.
            return .run
        case .lostWallet:
            // A guide (ADR-692): spoken aloud and shown on a card; nothing changes and nothing leaves
            // the iPhone. Its buttons open a page or dial a number only on the person's own tap.
            return .run
        case .watchFares, .unwatchFares:
            // A fare watch is made or stopped by voice alone (owner, 1 Dec 2026): nothing shows on the screen, nothing is
            // booked, and the answer is spoken.
            return .run
        case .checkErrands, .findDeals, .polandInfo:
            // Reading what a task found, and this week's leaflets (SHOPPING.md), change nothing: the
            // ask is answered by voice like any other look-up.
            return .run
        case .handOverErrand, .makeSomething:
            // Web research on Doddy's server changes nothing (ADR-570), but starting it takes a tap on
            // its card, not a spoken yes (ADR-716; a Studio job too, ADR-742), so it waits until the user isn't driving.
            return .refuse(reason: "This needs a tap on a card on the iPhone, so it waits until the user isn't driving.")
        case .parkingSpot(let action):
            // Finding the car is a look-up; saving or clearing the spot waits until parked.
            if case .find = action { return .run }
            return .refuse(reason: "Saving or clearing the parking spot is done on the iPhone, not while driving.")
        case .cloudTool(let call):
            // A payment needs Face ID and often a typed amount on the iPhone: never while driving.
            if call.name == PaymentToolName.payForPage {
                return .refuse(reason: "A payment needs Face ID on the iPhone, so not while driving.")
            }
            return CloudToolName.isWrite(call.name)
                ? .refuse(reason: "Drafts and tasks in online accounts need a tap on the iPhone, so not while driving.")
                : .run
        case .draftBlikTransfer:
            // Money (ADR-510): a card to check and a bank app to send from, so never while driving.
            return .refuse(reason: "A BLIK transfer is shown on the iPhone for the user to check and send in their bank app, so it waits until they aren't driving.")
        case .textMe:
            // Leaves the iPhone through Doddy's server and Twilio (ADR-750 U2), so not while driving (owner, 2026-10-11),
            // even though it needs no tap since decision 2026-11-09-restaurant-calls-one-tap.
            return .refuse(reason: "A text from Doddy's number leaves the iPhone, so it waits until the user isn't driving.")
        case .textContact:
            // A text to someone else, from Doddy's number: its card shows the number and the exact text to check.
            return .refuse(reason: "A text to a contact is shown on a card on the iPhone to check, so it waits until the user isn't driving.")
        case .tellByPhone:
            // A call to someone else with the user's message: its card shows the number and the exact words to check.
            return .refuse(reason: "A call that passes on a message is shown on a card on the iPhone to check, so it waits until the user isn't driving.")
        case .callPlaces:
            // Calls to places in the user's name, approved on a card (decision 2026-11-09-restaurant-calls-one-tap).
            return .refuse(reason: "Calling places for the user needs a tap on the iPhone, so it waits until the user isn't driving.")
        case .callMeLater:
            // A call booked through Doddy's server (ADR-754): the card is the approval.
            return .refuse(reason: "Booking a call from Doddy needs a tap on the iPhone, so it waits until the user isn't driving.")
        case .callMeNow:
            // The card is the approval, and the phone would ring while the user drives.
            return .refuse(reason: "A call from Doddy needs a tap on the iPhone, so it waits until the user isn't driving.")
        case .callMeEveryMorning:
            // A standing permission set up on a card with the exact schedule (decision 2026-11-14-morning-call).
            return .refuse(reason: "Setting up morning calls from Doddy needs the card on the iPhone, so it waits until the user isn't driving.")
        case .stopMorningCalls:
            // Taking the permission away is never held back: it only stops calls.
            return .run
        case .draftInvoice:
            // An invoice is checked line by line on the screen (ADR-677), so not while driving.
            return .refuse(reason: "An invoice draft is checked on the iPhone's screen, so it waits until the user isn't driving.")
        case .saveMemory(let text):
            return .askAloud(readBack: CarConfirmation.readBack(saving: text))
        case .addToList(let request):
            return .askAloud(readBack: CarConfirmation.readBack(adding: request.items, to: request.list))
        // Since 11 Nov 2026 these run at once outside the car (decision 2026-11-11-asked-for-runs-at-once); in the car
        // they still wait, because each shows something on the iPhone's screen or starts something there. Whether
        // some of them should run while driving is an owner decision; the reason the agent hears says only what is true.
        case .lookupContact, .followNews, .unfollowNews, .startStopwatch, .stopStopwatch, .startFocus, .stopFocus, .startWindDown, .stopWindDown,
             .pauseResume, .openTrainingPlan, .checkOff:
            return .refuse(reason: "This shows on the iPhone's screen, so it waits until the user isn't driving.")
        case .leaveBy, .createCalendarEvent, .createReminder, .remindAboutNote, .addIngredients, .undoLast,
             .setTimer, .setAlarm, .cancelAlarm, .openMap, .openFoodApp, .openShop, .runShortcut, .draftMessage, .callContact, .makePresentation, .openCamera, .controlHome, .startTranslator,
             .stopTranslator, .removeFromList, .createList, .changeCalendarEvent, .changeReminder,
             .deleteCalendarEvent, .deleteReminder, .deleteCalendarEvents, .moveReminders, .cancelNoteReminder, .deleteTask:
            return .refuse(reason: "This needs a tap on a card on the iPhone, so it waits until the user isn't driving.")
        // Decision 2026-11-27-voice-first-doddy: these run at once outside the car; whether they should while driving
        // (read back aloud first, like saving a note) is for when the car profile is built.
        case .changeNote, .deleteNote, .renameList, .deleteList, .clearTicked, .untickAll, .pinNote, .snoozeNoteReminder, .cancelTask, .openScreen, .changeSetting:
            return .refuse(reason: "This changes the user's notes, lists or tasks, so it waits until the user isn't driving.")
        }
    }
}

public enum CarConfirmation {
    /// Whole answers that count as yes, after trimming and lowercasing. Anything else is a no.
    static let yesWords: Set<String> = [
        "yes", "yes please", "yeah", "yep", "save it", "add it", "do it",
        "tak", "tak proszę", "tak prosze", "zapisz", "dodaj", "zrób to", "zrob to",
    ]

    public static func readBack(saving text: String) -> String {
        "I'll save this note: \u{201C}\(text)\u{201D}. Say yes to save it, or no."
    }

    public static func readBack(adding items: [String], to list: String) -> String {
        "I'll add \(items.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")) to your list \u{201C}\(list)\u{201D}. Say yes to add, or no."
    }

    /// True only for a short, plain yes. "Yes, but change it…", "no", silence or anything unclear
    /// is not a yes: nothing is saved and the user can say it again.
    public static func isYes(_ utterance: String) -> Bool {
        let cleaned = utterance.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: ",", with: "")
        return yesWords.contains(cleaned)
    }
}

extension VoiceToolReply {
    public static func notInTheCar(_ reason: String) -> String {
        "not in the car: \(reason) Nothing was done. Tell the user in one short sentence and offer to remind them later if it helps."
    }
}
