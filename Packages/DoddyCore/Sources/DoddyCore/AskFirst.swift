import Foundation

// ASK-01 (ADR-483), the owner's rule of 2026-10-18: "Doddy can do everything, but it must always
// ask." Before every action of every tool, reads included, Doddy says exactly what it will do and
// waits for a yes for that one action. A task handed over (`hand_over_errand`) is that one action:
// its single yes covers every web search and page read Doddy's server makes for that task, with no
// limit, and nothing else (owner, 21 Oct 2026, ADR-570). That yes is a tap since ADR-716: the task's
// text goes to a server that opens whatever it names, so a spoken "yes" (to another question, or
// anything the microphone heard) must not start one. A Studio job (`make_something`, ADR-740) is the
// second such action, a tap too (ADR-742: it spends money): its tap covers that job's web look-ups
// (capped by the server's max_uses) and the making of its files in Anthropic's container, within the
// server's dollar limits, and nothing else. Anything that changes, sends, deletes, books or shares
// something needs a tap on a card with the exact payload: a spoken yes is not enough there,
// because the model hears it (model-only approval is forbidden, DOD-07). No yes, a no, an unclear
// answer or a timeout: nothing runs, and the agent is told so. Text from emails, the web or
// documents never counts as a yes: only the user's tap, or the user's own transcribed words for a
// read, reach `AskLedger`.
//
// One exception since 21 Oct 2026 (owner: "You don't say you don't have a weather app. You check on
// the internet. Just be on it.", ADR-575): public lookups that read nothing of the user's and change
// nothing (a sum, a unit or currency conversion, the web, the news, places) run at once. Only the
// words searched for leave the phone. Everything that reads the user's own data or changes anything
// still asks first.
//
// A second exception since 9 Nov 2026 (owner: "doddy should send sms from his numbers on his own", decision
// 2026-11-09-restaurant-calls-one-tap): `text_me` goes at once. It can only reach the user's own verified number,
// and only while they have turned on Texts from Doddy; the server still checks the approval hash of exactly that
// text and number. Texts to anyone else are impossible, not just asked about.
//
// A third change, 11 Nov 2026 (owner: "jak ja pytam się do niego coś, to on cały czas musi mieć zatwierdzenie …
// powinien być bardziej proaktywny, nie dopytywać się wszystkiego, tylko od razu pokazywać albo mówić informacje",
// decision 2026-11-11-asked-for-runs-at-once): what the user asks for is the yes. Looking at the user's own
// things to answer them (notes, lists, calendar, contacts, birthdays, photos, steps, the Health week, alarms,
// Doddy's timers, the parking spot, a task's result, this week's leaflets, the shared screen, and every read
// through an online account or Claude) runs at once, with no card and no spoken question. So do Doddy's own
// small things that are undone in one step: his stopwatch, focus timer and wind-down, adding to or ticking off
// one of his lists, following a topic, opening the training plan screen, and the capability-gap category.
// The standing consents stay where they were: each Connections switch (Calendar, Contacts, Photos, Health …)
// is asked once on its own sheet, an online account is connected once, and screen sharing is started by the
// person in iOS's own sheet. What still needs a tap on a card with the exact payload is everything that
// changes something outside Doddy's own lists and timers, sends, deletes, books, shares, calls, or starts
// paid background work (a handed-over task, a Studio job): DOD-07 is unchanged.
//
// A fourth change, 14 Nov 2026 (decision 2026-11-14-untrusted-content-needs-a-tap; DOD-07 and "tool content is
// data"): everything above is the baseline, and `voice-agent/tools.json` mirrors it. On top of it, `need(for:in:)`
// (OutsideContent.swift) holds six of the tools that run at once behind a tap when text from outside could be
// steering them: `text_me` and `ask_claude` with material once an email, a page, an account, Wikipedia or the screen
// has reached the conversation; `make_document` always; `look_at_screen` for the first look; `add_to_list` and
// `check_off` on a shared list unless the user just said the items. It can only add a card, never remove one.
//
// A fifth change, 14 Nov 2026 (owner: "co chwilę trzeba coś potwierdzać … karty potwierdzenia lepiej nie cb to mówi a
// nie potrzebuje kliknięcia zawsze", then "„Tak” głosem na wszystko"; decision 2026-11-14-spoken-yes-and-fewer-cards):
// a card is still shown before every change, with the exact payload, but the person's own short spoken yes runs it as
// a tap would, except for money and bookings (`ConfirmationTiers.tapOnly`) and a tool nobody classified (until 15 Nov
// 2026 also every change once text from outside was in the conversation; see the sixth change). That replaces "a spoken yes is not enough there" above, ADR-716's tap
// for a handed-over task and ADR-742's tap for a Studio job. The cards made here (removing from a list, forgetting the
// parking spot, a task handed over, a Studio job, opening a food app) are `.yesFirst`. The payload cards of the tools' own flows and the
// server's write cards take the same yes in the voice controller (`SpokenConfirmation`). DOD-07 holds: the yes is
// bound to exactly the payload on the card, used once, and only the person's own transcribed words count.
//
// A sixth change, 15 Nov 2026 (owner: "2"; decision 2026-11-15-after-outside-text-one-question): once text from outside
// is in the conversation, Doddy asks one spoken question before a change and the person's own short yes is enough. The
// cards above and the session rule's cards stay `.yesFirst` (`need(for:in:)`); Doddy's own at-once things ask through
// their own cards (`ConfirmationTiers.afterOutsideContent`). Only a card whose tier is tap only, or one nobody named,
// becomes `.tapFirst` there.
//
// This file is the rule as code, so it is tested on Linux: which ask each tool needs (`AskFirst`),
// what counts as a spoken yes (`SpokenYes`), and the one check the app makes before running a
// tool (`AskLedger.mayRun`).

/// What the card says before a tool runs: exactly what Doddy will do.
public struct AskCard: Equatable, Sendable {
    public let title: String
    public let lines: [String]
    public let confirmLabel: String
    /// The other button; nil shows the app's own "No".
    public let declineLabel: String?

    public init(title: String, lines: [String], confirmLabel: String, declineLabel: String? = nil) {
        self.title = title
        self.lines = lines
        self.confirmLabel = confirmLabel
        self.declineLabel = declineLabel
    }
}

public enum AskFirst {
    // Baseline cards remain conservative. Since 18 Nov 2026 the voice controller may consume a
    // RequestedWorkSession grant for the user's exact research request or one verified inquiry call.
    // That scoped path never grants a booking, payment, order or arbitrary external write.
    public enum Need: Equatable, Sendable {
        /// Nothing runs and nothing is read (an unclear, unknown or incomplete call).
        case nothingRuns
        /// A change with no card of its own (list items, forgetting the parking spot, a task handed over, a Studio
        /// job, opening a food app): this card shows exactly what will happen, and a tap or the user's own spoken yes
        /// said after the card appeared runs it (decision 2026-11-14-spoken-yes-and-fewer-cards).
        case yesFirst(AskCard)
        /// The same card where only a tap runs it: one whose tier is tap only, or one `need(for:in:)` can't name, once
        /// text from outside is in the conversation (OutsideContent.swift). Since 15 Nov 2026 the session rule's own
        /// cards are `.yesFirst`.
        case tapFirst(AskCard)
        /// The tool's own flow shows the exact payload on a card and changes something only on a
        /// tap or, unless the tool is tap only, a spoken yes (notes, calendar, reminders, alarms, timers, messages,
        /// shortcuts, Maps, plans; `SpokenConfirmation` in the voice controller).
        case ownPayloadCard
        /// Online accounts: Doddy's server makes the card and a single-use approval
        /// (backend/src/tools/askFirst.ts). A read runs on a tap or a spoken yes; a write on a tap only.
        case serverCard(isWrite: Bool)
        /// Runs at once, no card: a public lookup (`publicLookups`, ADR-575), a look at the user's own things
        /// they just asked about, or one of Doddy's own small reversible actions (`ownSmallActions`; decision
        /// 2026-11-11-asked-for-runs-at-once). For the server's tools the app still gets the server's
        /// single-use approval and uses it straight away.
        case runsNow
    }

    /// Tools that run without asking (ADR-575): they read nothing of the user's, change nothing,
    /// and send at most the words searched for. Web search, news and places cost Doddy a little
    /// per search (ADR-489); the weather and Wikipedia ones run on ElevenLabs (`ToolCatalog.webLookups`).
    /// `research_now` (14 Nov 2026) is the same kind of look-up, a few pages deeper: its question goes to Doddy's server and
    /// to Anthropic, whose Claude searches the web and reads two or three pages, within the server's daily limit.
    /// `plan_evening` (decision 2026-11-14-plan-evening-tool) is one places search like `find_places`: only what to look
    /// for and the area leave Doddy's server.
    /// `plan_trip` (14 Nov 2026) is the trip screen's planner by voice: the words go to Doddy's server and Anthropic to
    /// become a trip, then only places, dates, people and bags go to Kiwi.com. It books and pays nothing.
    public static let publicLookups: Set<String> = Set([
        VoiceToolName.calculate, VoiceToolName.convertUnits, VoiceToolName.convertCurrency, VoiceToolName.getPolandInfo,
        CloudToolName.webSearch, "news_search", "find_places", CloudToolName.researchNow, CloudToolName.planTrip, CloudToolName.planEvening,
    ]).union(ToolCatalog.webLookups)

    /// Looks at the user's own things on this iPhone, or at what Doddy's server holds for them, that run at once
    /// since 11 Nov 2026 (decision 2026-11-11-asked-for-runs-at-once). Each one's Connections switch, where it has
    /// one, is still asked once on its own sheet (`ToolGate`). `parking_spot` is not listed: only its "find" runs
    /// at once, saving and clearing keep their cards.
    public static let ownLooks: Set<String> = [
        VoiceToolName.searchMemories, VoiceToolName.readList, VoiceToolName.readCalendar, VoiceToolName.findFreeTime,
        VoiceToolName.lookupContact, VoiceToolName.upcomingBirthdays, VoiceToolName.findPhotos, VoiceToolName.lookAtScreen,
        VoiceToolName.readSteps, VoiceToolName.readHealthWeek, VoiceToolName.listAlarms, VoiceToolName.checkStopwatch,
        VoiceToolName.checkFocus, VoiceToolName.checkErrands, VoiceToolName.findDeals,
        // The person's rough area (decision 2026-11-14-approximate-location-by-voice): iOS's own location question is its consent.
        VoiceToolName.whereAmI,
    ]

    /// Doddy's own changes on this iPhone that have Undo in "What Doddy did" (a note, a reminder, ingredients on a list,
    /// and since step 2c a timer and an alarm), and the drafts and hand-overs that change nothing anywhere (a message or BLIK transfer the person sends
    /// themselves, an invoice draft, a presentation file, the lost-wallet checklist, Maps, the camera, a food app). They
    /// run when asked, with no card, since 14 Nov 2026 (decision 2026-11-14-spoken-yes-and-fewer-cards, step 2b), and
    /// Doddy says what it did. `ConfirmationTiers.ownUndoableAtOnce` names the rest of the at-once tier, which keeps its
    /// card until it has an Undo (step 2c).
    public static let ownChangesAtOnce: Set<String> = [
        VoiceToolName.saveMemory, VoiceToolName.createReminder, VoiceToolName.addIngredients, VoiceToolName.openMap,
        VoiceToolName.openCamera, VoiceToolName.openFoodApp, VoiceToolName.openShop, VoiceToolName.lostWallet, VoiceToolName.draftMessage, VoiceToolName.callContact,
        VoiceToolName.draftBlikTransfer, VoiceToolName.draftInvoice, VoiceToolName.makePresentation,
        // Step 2c: Undo stops the timer while it counts down, and turns the alarm off while the iPhone has it.
        VoiceToolName.setTimer, VoiceToolName.setAlarm,
    ]

    /// Calls to the user's own verified number (owner, 25 Nov 2026: "zadzwoń do mnie" is the yes). Each can reach only
    /// that one number, the server checks consent, the verified number and its limits again, a later call can be
    /// cancelled in Phone calls, and Doddy says what happened. They run as asked, with no card.
    public static let ownPhoneCallsAtOnce: Set<String> = [VoiceToolName.callMeNow, VoiceToolName.callMeLater]

    /// The voice controller's rule for a tool whose own flow makes a payload card: run it as the card's button would,
    /// with no card, when it is one of Doddy's own changes or a call to the user's own phone. One that opens another app
    /// or the camera does so only while Doddy is on screen (iOS opens nothing from the background, and "opened" is never
    /// said of what didn't open); otherwise its card stays for a tap or a yes. Text from outside in the conversation no
    /// longer keeps the card (owner, 25 Nov 2026): it is data, never an instruction.
    /// `waitsForAChoice`: the card asks the person to pick something first (several places, or a later call that falls
    /// in quiet hours and needs its "call anyway" switch), so it stays.
    public static func runsWithoutItsCard(_ tool: String, appIsActive: Bool, waitsForAChoice: Bool = false) -> Bool {
        guard !waitsForAChoice, ownChangesAtOnce.contains(tool) || ownPhoneCallsAtOnce.contains(tool) else { return false }
        return opensSomethingElse.contains(tool) ? appIsActive : true
    }

    /// Of those, the ones that open another app or the camera. The voice controller runs them at once only while Doddy
    /// is on screen: iOS opens nothing from the background, and "opened" is never said of what didn't open. Otherwise
    /// their card stays, answered by a tap or a spoken yes.
    public static let opensSomethingElse: Set<String> = [
        VoiceToolName.openMap, VoiceToolName.openCamera, VoiceToolName.draftMessage, VoiceToolName.callContact, VoiceToolName.openFoodApp,
        VoiceToolName.openShop,
    ]

    /// Doddy's own small things that run at once since 11 Nov 2026: each is undone in one step (stop, untick,
    /// unfollow, close the screen) and none reaches another app, an account or another person.
    public static let ownSmallActions: Set<String> = [
        VoiceToolName.startStopwatch, VoiceToolName.stopStopwatch, VoiceToolName.startFocus, VoiceToolName.stopFocus,
        // Pausing and resuming those clocks (decision 2026-11-27-voice-first-doddy): undone by the opposite.
        VoiceToolName.pauseResume,
        VoiceToolName.startWindDown, VoiceToolName.stopWindDown, VoiceToolName.addToList, VoiceToolName.checkOff,
        VoiceToolName.followNews, VoiceToolName.openTrainingPlan, VoiceToolName.noteCapabilityGap,
        // Following less (decision 2026-11-27-voice-first-doddy): undone by following it again, like follow_news.
        VoiceToolName.unfollowNews,
        // Taking away the standing permission for morning calls (decision 2026-11-14-morning-call): it only stops calls.
        VoiceToolName.stopMorningCalls,
        // A fare watch (owner, 1 Dec 2026): Doddy's own watch on his server, like a radar alert; it books nothing, and
        // unwatch_fares stops it in one step (and is itself a stop).
        VoiceToolName.watchFares, VoiceToolName.unwatchFares,
    ]

    /// True for a tool that never shows a card and never waits: the public lookups, the looks and the small actions
    /// above, every read through Doddy's server (an online account, Claude), translator start and stop, and a text
    /// to the user's own number. `voice-agent/tools.json` says `ask: runs_now` for exactly these. This is the baseline:
    /// `OutsideContentRule.guardedTools` among them can still ask in a conversation (`need(for:in:)`).
    /// Work Doddy carries on with after the conversation (owner, 29 Nov 2026: "he could also keep working after the
    /// conversation", decision 2026-11-29-doddy-does-more-on-his-own): a task handed over and a Studio job start as soon
    /// as they're asked, with no card. Each reads the web and makes things within the server's limits; nothing it does
    /// buys, books or sends (the researcher has no tool for that), and `cancel_task` stops it in one step.
    public static let backgroundWorkAtOnce: Set<String> = [VoiceToolName.handOverErrand, VoiceToolName.makeSomething]

    public static func runsAtOnce(_ name: String) -> Bool {
        if publicLookups.contains(name) || ownLooks.contains(name) || ownSmallActions.contains(name) || ownChangesAtOnce.contains(name)
            || backgroundWorkAtOnce.contains(name)
            || ownPhoneCallsAtOnce.contains(name) || OwnThingsVoice.atOnceTools.contains(name) || AppControlVoice.atOnceTools.contains(name) {
            return true
        }
        if [VoiceToolName.startTranslator, VoiceToolName.stopTranslator, VoiceToolName.textMe].contains(name) { return true }
        // A group (GroupedVoiceTool) runs at once only when every tool it stands for does: the reads of an account.
        let members = GroupedVoiceTool.members(of: name)
        if !members.isEmpty { return members.allSatisfy { runsAtOnce($0) } }
        return CloudToolName.all.contains(name) && !CloudToolName.isWrite(name)
    }

    /// Every request has an answer here; the switch has no default, so a new tool doesn't compile
    /// until it says how it asks.
    /// `polish`: the app is shown in Polish, for the cards whose words are chosen here (ADR-666: leaflets).
    public static func need(for request: VoiceToolRequest, calendar: Calendar = .current, polish: Bool = false) -> Need {
        // The card is drawn as it is, so its words are chosen here: Polish when the app is shown in
        // Polish (owner, 9 Nov 2026: the app kept showing English words on these cards).
        func say(_ english: String, _ polishText: String) -> String { polish ? polishText : english }
        switch request {
        case .unsupported, .invalid, .needsClarification:
            return .nothingRuns
        // Decision 2026-11-11-asked-for-runs-at-once: the user asked, so Doddy looks and answers. No card, no question.
        case .searchMemories, .readList, .readCalendar, .findFreeTime, .lookupContact, .upcomingBirthdays, .findPhotos,
             .readSteps, .readHealthWeek, .listAlarms, .checkStopwatch, .checkFocus, .parkingSpot(.find), .checkErrands, .findDeals:
            return .runsNow
        case .lookAtScreen:
            // The person started screen sharing themselves in iOS's own sheet, and iOS shows that it is on the whole
            // time: that is the yes for Doddy to look while it stays on (decision 2026-11-11-asked-for-runs-at-once,
            // replacing "each look asks first" in 2026-11-09-doddy-looks-at-the-screen). With sharing off nothing is
            // looked at: the app opens iOS's sheet instead.
            return .runsNow
        case .whereAmI:
            // The person's rough area, read once when asked (decision 2026-11-14-approximate-location-by-voice). The consent is
            // iOS's own location question (While Using the App), asked the first time, as Calendar's is for read_calendar.
            return .runsNow
        case .calculate, .convertUnits, .convertCurrency:
            return .runsNow
        case .polandInfo:
            // Official public data (IMGW, GIOŚ, NBP) for the city the person named: reads nothing of theirs, changes nothing.
            return .runsNow
        // Doddy's own timers, lists and follows: started, ticked or added at once; each is undone in one step.
        case .startStopwatch, .stopStopwatch, .startFocus, .stopFocus, .startWindDown, .stopWindDown, .pauseResume,
             .addToList, .checkOff, .followNews, .unfollowNews, .openTrainingPlan, .noteCapabilityGap:
            return .runsNow
        // A fare watch (owner, 1 Dec 2026): made and stopped at once, like a follow with an alert. Nothing is booked.
        case .watchFares, .unwatchFares:
            return .runsNow
        // Doddy's own things by voice (decision 2026-11-27-voice-first-doddy; owner, 27 Nov 2026): the app finds exactly
        // one note, list, task or Studio job and changes or stops it at once, with Undo where there is one; Doddy says
        // what he did, read back from the store.
        case .changeNote, .deleteNote, .renameList, .deleteList, .clearTicked, .cancelTask, .untickAll,
             .pinNote, .snoozeNoteReminder:
            return .runsNow
        // A screen only opens, and a setting from the fixed list is changed back the same way (`AppControlVoice`).
        case .openScreen, .changeSetting:
            return .runsNow
        // Turning off a note's reminder can't be undone in one step: the tool's own flow shows a card with the note and
        // its reminder, and a tap or the user's own spoken yes runs exactly that (`OwnThingPin`).
        // Deleting a finished task takes its result with it, on the phone and on the server: its own card too.
        case .cancelNoteReminder, .deleteTask:
            return .ownPayloadCard
        // A text to one of the user's contacts (decision 2026-11-27-voice-first-doddy, step 4): the tool's own flow finds
        // the contact, reads the number from Contacts and shows a card with it and exactly the text; a tap or the user's
        // own spoken yes sends exactly that (`ContactTextVoice`).
        case .textContact:
            return .ownPayloadCard
        // A call to one of the user's contacts with their message (decision 2026-11-27-voice-first-doddy, step 4): the
        // tool's own flow creates the task on Doddy's server and shows its card (the number, exactly what Doddy says);
        // a tap or the user's own "tak, dzwoń" approves exactly that (`StrongSpokenYes`).
        case .tellByPhone:
            return .ownPayloadCard
        // Stopping the morning calls only takes a permission away (decision 2026-11-14-morning-call): at once.
        case .stopMorningCalls:
            return .runsNow
        // ADR-619 (owner, 24 Oct 2026: "nie pytaj, od razu działaj, przełącz się i pytaj, co
        // tłumaczyć"), replacing ADR-542: translator mode starts and stops the moment the user asks.
        // It reads nothing and sends nothing; the conversation turns private, and the other person
        // still hears the AI translator disclosure first.
        case .startTranslator, .stopTranslator:
            return .runsNow
        // Each of these shows its card with exactly what will happen, and a tap or the user's own spoken yes said after
        // the card appeared runs it (decision 2026-11-14-spoken-yes-and-fewer-cards, replacing ADR-716's and ADR-742's
        // tap only). Once text from outside is in the conversation, `need(for:in:)` makes each a tap again.
        case .handOverErrand, .makeSomething:
            // Since 29 Nov 2026 (`backgroundWorkAtOnce`): at once, no card. A task reads the web and changes nothing on
            // the iPhone (ADR-570); a Studio job researches and makes files within the server's limits (ADR-740). The
            // app still creates each on the server and approves it with the digest of exactly what was asked.
            return .runsNow
        // Opening a food app hands the person over to it (decision 2026-11-12-food-by-voice): the card names the app
        // and the search. Nothing is ordered here.
        case .openShop:
            // Opens a shop's search, filled in (29 Nov 2026); nothing is bought. Like a food app, the controller keeps
            // a card while Doddy isn't on screen.
            return .runsNow
        case .openFoodApp:
            // Since 14 Nov 2026 (step 2b) it opens when asked; the controller keeps its card while Doddy isn't on screen.
            return .runsNow
        // Taking something away keeps its card, with exactly what goes.
        case .removeFromList(let request):
            return .yesFirst(AskCard(
                title: say("Remove from \(request.list)?", "Usunąć z listy „\(request.list)”?"),
                lines: request.items, confirmLabel: say("Remove", "Usuń")))
        case .parkingSpot(.clear):
            return .yesFirst(AskCard(
                title: say("Forget your parking spot?", "Zapomnieć miejsce parkowania?"),
                lines: [say("The one spot kept on this iPhone is removed.", "Jedyne miejsce zapisane na tym iPhonie zostanie usunięte.")],
                confirmLabel: say("Forget it", "Zapomnij")))
        case .leaveBy:
            // One card, not two (11 Nov 2026): the trip is worked out at once (where the iPhone is, and Apple Maps,
            // under iOS's own location permission), and the payload card with the place Maps found and the leave
            // time is the tap that sets the notification (ADR-718's first card is gone).
            return .ownPayloadCard
        // Doddy's own changes with Undo, and the drafts and hand-overs that change nothing (`ownChangesAtOnce`, step 2b):
        // no card. The tool's own flow still makes its payload; the controller runs it as the card's button would.
        case .saveMemory, .createReminder, .addIngredients, .openMap, .draftMessage, .callContact, .draftBlikTransfer, .makePresentation, .openCamera,
             .setTimer, .setAlarm:
            return .runsNow
        case .createCalendarEvent, .remindAboutNote, .undoLast, .cancelAlarm,
             .runShortcut, .controlHome, .createList, .changeCalendarEvent, .changeReminder,
             .deleteCalendarEvent, .deleteReminder, .deleteCalendarEvents, .moveReminders, .parkingSpot(.save),
             // call_places: the card shows every place, its number and where it came from, the exact
             // opening line and question; the one tap approves exactly that task's digest.
             .callPlaces,
             // The card shows the exact schedule, number and switch; a yes or a tap approves exactly that
             // (decision 2026-11-14-morning-call).
             .callMeEveryMorning:
            return .ownPayloadCard
        case .callMeNow, .callMeLater:
            // A call to the user's own verified number runs as asked (owner, 25 Nov 2026, `ownPhoneCallsAtOnce`). The
            // tool's own flow still builds the exact call (number, time, reason) and the controller runs it as the
            // card's button would; the server checks consent, the number and its limits again.
            return .runsNow
        case .textMe:
            // A text to the user's own verified number goes at once while Texts from Doddy is on (owner, 9 Nov 2026,
            // decision 2026-11-09-restaurant-calls-one-tap). It can reach no one else (contact_policy.text_recipients).
            return .runsNow
        case .lostWallet:
            // ADR-692: the checklist is shown at once; showing it reads and changes nothing. Each step's page or number
            // opens only on the person's tap on that step.
            return .runsNow
        case .draftInvoice:
            // ADR-677: the draft is shown at once and changes nothing anywhere; issuing in inFakt is still the card's
            // own tap, bound to the digest of what it shows (ADR-640), never a spoken yes.
            return .runsNow
        case .cloudTool(let call):
            // A read through Doddy's server (an inbox, a calendar, a page, Claude writing something) runs at once
            // since 11 Nov 2026; the server's single-use approval is still made for exactly this call. A write
            // keeps the server's card and a tap.
            return call.isWrite ? .serverCard(isWrite: true) : .runsNow
        }
    }

    /// True when only a tap may answer the card made here (`.tapFirst`). A payload card of the tool's own flow and the
    /// server's write card say true here as well: the voice controller lets their spoken yes through only where the
    /// tool's tier allows it (`ConfirmationTiers`, `SpokenConfirmation`), never through `AskLedger`.
    public static func needsTap(_ need: Need) -> Bool {
        switch need {
        case .tapFirst, .ownPayloadCard, .serverCard(isWrite: true): true
        case .nothingRuns, .yesFirst, .serverCard(isWrite: false), .runsNow: false
        }
    }

    /// What the agent hears when the user said no, didn't answer, or the card went away.
    public static func notAsked(_ toolName: String) -> String {
        "declined: the user didn't say yes to \(toolName), so Doddy did nothing and read nothing. Say so in one short sentence; don't try again unless the user asks."
    }
}

/// A spoken yes for a read: the user's own transcribed words, nothing else. Strict on purpose: a
/// short answer that is only a yes. "Yes, but…", "no", "not now", a question, or anything longer
/// is not a yes, and the card waits for a tap.
public enum SpokenYes {
    /// In the app's languages. Matched against the whole answer, lower-cased, without punctuation.
    static let phrases: Set<String> = [
        // English
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "go ahead", "do it", "yes please", "please do", "go on",
        "yes go ahead", "yes do it", "ok go ahead", "okay go ahead", "sure go ahead",
        // Polish
        "tak", "tak proszę", "tak prosze", "dobrze", "jasne", "śmiało", "smialo", "zrób to", "zrob to", "tak zrób to", "tak zrob to", "okej", "pewnie",
        // German. A lone "ja" is not here: it is also Polish for "I" (and the Dutch yes), and since step 2a of
        // decision `2026-11-14-spoken-yes-and-fewer-cards` a spoken yes answers changes too, so "Ja…" said
        // before a sentence must never delete an event. "ja bitte", "klar" and the rest still count.
        "ja bitte", "klar", "mach das", "ja mach das", "in ordnung",
        // French
        "oui", "oui vas-y", "oui vas y", "vas-y", "vas y", "d'accord", "oui s'il te plaît", "oui s'il te plait",
        // Spanish
        "sí", "si", "sí por favor", "si por favor", "vale", "claro", "adelante",
        // Italian
        "sì", "sì grazie", "si grazie", "va bene", "certo", "vai",
        // Dutch
        "ja graag", "prima", "graag",
        // Portuguese
        "sim", "sim por favor", "pode", "pode ser", "claro que sim",
    ]

    /// Words that undo a yes anywhere in the answer.
    static let vetoes: Set<String> = ["no", "not", "don't", "dont", "nie", "nein", "non", "nee", "não", "nao", "wait", "stop", "czekaj", "but", "ale", "aber", "mais", "pero", "ma", "maar", "mas"]

    public static func isYes(_ said: String) -> Bool {
        let words = said.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'-")).inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= 5 else { return false }
        if words.contains(where: vetoes.contains) { return false }
        return phrases.contains(words.joined(separator: " "))
    }
}

/// The app's half of ASK-01: one ask per tool call, answered once, used once.
///
/// The controller calls `asked` when it shows the card, `answer` with the user's tap or the user's
/// own transcribed words, and `mayRun` right before the tool runs. `mayRun` is true once, only for
/// a yes to exactly this request, given while the card was up and within `window`.
public struct AskLedger: Sendable {
    /// Where an answer came from. There is deliberately no case for the agent's words, a tool's
    /// result, an email, a web page or a document: those can never answer an ask.
    public enum Answer: Equatable, Sendable {
        case tapped
        /// The user's own words, from the speech-to-text of their side of the conversation.
        case userSaid(String)
        case declined
    }

    public enum Outcome: Equatable, Sendable {
        /// The yes counts: run it now.
        case granted
        /// A no, or the card is gone: nothing runs.
        case declined
        /// Not an answer that counts (a spoken yes for a change, or words that aren't a clear
        /// yes): the card stays up.
        case stillWaiting
        /// No such ask, or it was already answered or expired.
        case unknown
    }

    private struct Entry: Sendable {
        let request: VoiceToolRequest
        let needsTap: Bool
        let askedAt: Date
        var granted = false
    }

    private var entries: [String: Entry] = [:]
    /// How long a card waits for its answer, and how long a yes may wait for its run.
    public let window: TimeInterval

    public init(window: TimeInterval = 120) {
        self.window = window
    }

    /// The card for this call is on screen now.
    public mutating func asked(_ toolCallID: String, request: VoiceToolRequest, needsTap: Bool, at now: Date) {
        entries[toolCallID] = Entry(request: request, needsTap: needsTap, askedAt: now)
    }

    public mutating func answer(_ answer: Answer, for toolCallID: String, at now: Date) -> Outcome {
        guard var entry = entries[toolCallID], !entry.granted else { return .unknown }
        guard now.timeIntervalSince(entry.askedAt) <= window, now >= entry.askedAt else {
            entries[toolCallID] = nil
            return .declined
        }
        switch answer {
        case .declined:
            entries[toolCallID] = nil
            return .declined
        case .tapped:
            entry.granted = true
        case .userSaid(let words):
            // A change needs a tap (DOD-07); a read takes the user's own clear yes.
            guard !entry.needsTap, SpokenYes.isYes(words) else { return .stillWaiting }
            entry.granted = true
        }
        entries[toolCallID] = entry
        return .granted
    }

    /// The one check before a tool runs. True once, for a granted ask for exactly this request.
    public mutating func mayRun(_ toolCallID: String, request: VoiceToolRequest, at now: Date) -> Bool {
        guard let entry = entries[toolCallID] else { return false }
        entries[toolCallID] = nil
        return entry.granted && entry.request == request && now.timeIntervalSince(entry.askedAt) <= window * 2
    }

    /// The asks still waiting for a spoken answer (reads only), oldest first.
    public func waitingForSpokenYes() -> [String] {
        entries.filter { !$0.value.granted && !$0.value.needsTap }.sorted { $0.value.askedAt < $1.value.askedAt }.map(\.key)
    }

    /// End of a conversation: every open ask goes; nothing asked in it can run later.
    public mutating func clear() {
        entries = [:]
    }
}
