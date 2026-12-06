import DoddyCore
import SwiftUI

/// Home (ADR-545): a calm screen after the owner's "I'm here" mockup. Doddy sits cross-legged in
/// the middle and is the Talk button; under him an orange dot, "I'm here." and "Tap Doddy to talk";
/// at the bottom Messages (the typed conversation, ADR-585), Files (a sheet, ADR-633) and + (Save a detail). Everything else Home
/// used to list lives in the ••• menu. Cards appear only while something needs the user (a due
/// reminder, a storage problem, an unfinished note, a one-time offer they can dismiss).
///
/// Talking happens here (ADR-595): a tap on Doddy starts the conversation on Home. While it runs,
/// the words under him stay the same (a greeting and "Tap Doddy to finish"), the bottom bar becomes
/// Mute and End, and Transcript opens the whole conversation as a sheet.
/// Remembers when the eyes last followed the finger (ADR-604). A class on purpose: `@State` of a
/// plain value would invalidate Home on every write.
private final class FingerFollowThrottle {
    var last: TimeInterval = 0
}

struct HomeView: View {
    @Binding var selectedTab: AppTab
    @Binding var showFind: Bool
    @Binding var path: [UUID]

    @Environment(MemoryStore.self) private var store
    @Environment(ProfileStore.self) private var profiles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var modal: MemoryModal?
    /// The first visit of a morning waves before he sits (ADR-380).
    @State private var waving = false
    /// A tap on Doddy: he hops and perks up (listening pose) as the conversation opens.
    @State private var perking = false
    @State private var tapHops = 0
    /// When the eyes last took the finger's position; a touch sample is 120 Hz, they need 30 (ADR-604).
    /// A reference, so writing it does not make Home redraw.
    @State private var follow = FingerFollowThrottle()
    /// Files (ADR-633): what Doddy made and the recordings. It took Memories' place; notes and lists are in
    /// Settings › Doddy's memory.
    @State private var showFiles = false
    @State private var showAsk = false
    /// The + menu (5 Nov 2026): a photo for Doddy to look at opens Messages with it above the box.
    @State private var showPhotoCamera = false
    @State private var showPhotoLibrary = false
    @State private var photoForMessages: AssistantImage?
    /// "Attach a file" (7 Nov 2026): a file for Doddy to read opens Messages with it above the box.
    @State private var choosingFile = false
    @State private var fileForMessages: AssistantFile?
    @State private var tool: HomeTool?
    /// Translate (ADR-215): the start sheet, and what the user chose on it.
    @State private var showTranslator = false
    @State private var translatorChoice: TranslatorSetup?
    @State private var showCapabilities = false
    /// A feature tapped in What I can do, opened once that sheet has gone (decision 2026-11-09-what-i-can-do).
    @State private var abilityToOpen: DoddyAbility?
    @State private var showToday = false
    /// Tasks handed to Doddy (ADR-570): the list and each result card.
    @State private var showErrands = false
    /// The stories behind what the person follows (ADR-656).
    @State private var showFollowing = false
    /// Phone calls (owner, 9 Nov 2026): calling Doddy, Doddy calling you and calls Doddy makes for you,
    /// from Home's menu as well as Settings › Notifications › Phone calls.
    @State private var showCalls = false
    /// This week's leaflets and the basket (SHOPPING.md 2).
    @State private var showDeals = false
    /// Shopping in one place: "Find me this", watched prices and the leaflets (ShoppingHubView).
    @State private var showShopping = false
    /// Poland-first public information: IMGW, GIOŚ, NBP, InPost handoff and existing leaflets.
    @State private var showPolandPack = false
    /// The food-delivery apps (Uber Eats, Wolt, Glovo, Pyszne.pl), each a tap away (decision 2026-11-11-food-button).
    @State private var showFood = false
    /// Trips found in booking emails (decision 2026-11-11-travel-agent-plan, TRAVEL_EMAILS.md).
    @State private var showTrips = false
    /// Fare watches, opened by a tap on a fare-watch push (owner, 1 Dec 2026).
    @State private var showFareWatches = false
    /// "Waiting for you", opened by a tap on the daily brief's push: what the server held back, per kind.
    @State private var showWaiting = false
    /// Where a row of "Waiting for you" asked to go, opened once that sheet has closed.
    @State private var waitingPlace: WaitingPlace?
    /// The reason "Why this?" on a notification asked "Waiting for you" to explain; nil when opened any other way.
    @State private var waitingFocus: ProactiveReason?
    @AppStorage(PreferenceKey.hideCharacterArt) private var hideCharacterArt = false
    /// First visit (ADR-326): until a conversation has really connected, Home keeps to talking and
    /// holds back the voice picker (ADR-443) and the Back Tap and Today offers.
    @AppStorage(PreferenceKey.hadFirstConversation) private var hadFirstConversation = false
    /// For when the "Open Doddy faster" card comes back after "Later" (ADR-559).
    @AppStorage(PreferenceKey.connectedConversations) private var connectedConversations = 0
    @AppStorage(VoiceConnection.calendar.preferenceKey) private var calendarOn = false
    @AppStorage(VoiceConnection.reminders.preferenceKey) private var remindersOn = false
    private var router: ShortcutRouter { .shared }
    /// The conversation started on Home (ADR-595).
    private var conversation: HomeConversation { .shared }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        header
                        notices
                        Spacer(minLength: 24)
                        character
                        status
                            .opacity(showFiles ? 0 : 1)
                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 24)
                    // Centred when it fits; scrolls when cards or large text make it taller.
                    .frame(minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                // Motion v2 (ADR-560): his eyes follow a finger anywhere on Home. Simultaneous, so
                // taps and scrolling work as before; a finger on him is his touch area's.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            // At most 30 times a second (ADR-604): every sample ran the motion engine.
                            let uptime = ProcessInfo.processInfo.systemUptime
                            guard uptime - follow.last >= 1.0 / 30 else { return }
                            follow.last = uptime
                            DoddyDirector.shared.fingerElsewhere(x: Double(value.location.x), y: Double(value.location.y))
                        }
                        .onEnded { _ in DoddyDirector.shared.fingerElsewhereLifted() }
                )
            }
            .safeAreaInset(edge: .bottom) {
                bottomBar
                    .opacity(showFiles ? 0 : 1)
            }
            .background(Theme.canvas.ignoresSafeArea())
            // ADR-596, ADR-665: the island grows to the sides with his waves while he talks on Home.
            .overlay(alignment: .top) {
                if let live = conversation.live {
                    IslandExtension(look: islandLook(live))
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: conversation.live == nil)
            // A file Doddy started making (owner, 13 Nov 2026): a small note drops out of the island for a few
            // seconds instead of the pop-up card. Nothing on it needs a tap; the file arrives in Messages.
            .overlay(alignment: .top) {
                if let note = conversation.live?.madeFileNote {
                    MadeFileIslandNote(document: note.document, keptInMessages: note.keptInMessages) {
                        conversation.live?.dismissMadeFileNote()
                    }
                    .id(note.id)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.4, anchor: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.2), value: conversation.live?.madeFileNote?.id)
            .animation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.2), value: showFiles)
            .toolbar(.hidden, for: .navigationBar, .tabBar)
            .navigationDestination(for: UUID.self) { MemoryOrListView(id: $0) }
            .sheet(item: $modal) { _ in CaptureView() }
            .sheet(isPresented: $showErrands) { ErrandsView() }
            .sheet(isPresented: $showCalls) { HomeCallsSheet() }
            .sheet(isPresented: $showFollowing) { FollowingView() }
            .sheet(isPresented: $showDeals) { DealsView() }
            .sheet(isPresented: $showShopping) { ShoppingHubView() }
            .sheet(isPresented: $showFood) { FoodView() }
            .sheet(isPresented: $showPolandPack) { PolandPackView() }
            .sheet(isPresented: $showTrips, onDismiss: { TripsModel.shared.reload() }) { TripsView() }
            .sheet(isPresented: $showFareWatches) { FareWatchesView() }
            .sheet(isPresented: $showWaiting, onDismiss: openWaitingPlace) {
                WaitingForYouView(focus: waitingFocus, open: { place in waitingPlace = place; showWaiting = false })
            }
            .sheet(isPresented: Binding(get: { router.isRecordingsPresented }, set: { router.isRecordingsPresented = $0 })) { RecordingsView() }
            .sheet(isPresented: $showCapabilities, onDismiss: openAbility) { CapabilitiesSheet(open: { abilityToOpen = $0 }) }
            .sheet(isPresented: $showFiles) { FilesSheet() }
            // A finished call's push, tapped (ADR-730): Files, where Calls lists the recaps.
            .sheet(isPresented: Binding(get: { router.isCallRecapsPresented }, set: { router.isCallRecapsPresented = $0 })) { FilesSheet() }
            .sheet(isPresented: $showToday) {
                TodaySheet(openSettings: { showToday = false; selectedTab = .settings })
            }
            .sheet(item: $tool) { tool in
                switch tool {
                case .focus: FocusView()
                case .stopwatch: StopwatchView()
                // The kitchen timer and the wind-down (ADR-780).
                case .timer: CountdownView(purpose: .timer)
                case .windDown: CountdownView(purpose: .windDown)
                }
            }
            // A product link shared from Safari or a shop app with "Check the price": the Shopping screen opens, and its
            // "Check this" card takes the link (ShoppingHubView). Nothing is read from the shop until the person taps.
            .onChange(of: router.priceCheckLink, initial: true) { _, link in
                guard link != nil, scope.shows(.priceWatch), !showShopping else { return }
                showShopping = true
            }
            // A screen Doddy opened by voice (`open_screen`, decision 2026-11-27-voice-first-doddy). RootView already took
            // the tabs; Home opens its own sheets. A feature this build hides opens nothing.
            .onChange(of: router.screenRequest, initial: true) { _, screen in
                guard let screen, ![.home, .notes, .lists, .settings].contains(screen) else { return }
                router.screenRequest = nil
                if let feature = screen.feature, !scope.shows(feature) { return }
                switch screen {
                case .today: showToday = true
                case .tasks: showErrands = true
                case .messages: showAsk = true
                case .files: showFiles = true
                case .radar: showFollowing = true
                case .calls: showCalls = true
                case .shopping: showShopping = true
                case .deals: showDeals = true
                case .trips: showTrips = true
                case .food: showFood = true
                case .myCity: showPolandPack = true
                case .whatICanDo: showCapabilities = true
                case .recordings: router.openRecordings()
                case .home, .notes, .lists, .settings: break
                }
            }
            // A finished task's or file's push, tapped: Messages, where Doddy's message about it is.
            .onChange(of: router.isMessagesRequested, initial: true) { _, requested in
                guard requested else { return }
                router.isMessagesRequested = false
                showAsk = true
            }
            // A radar story's push, tapped (decision 2026-11-13-radar-fixes): On my radar, where "Doddy spotted" lists it.
            .onChange(of: router.isRadarRequested, initial: true) { _, requested in
                guard requested else { return }
                router.isRadarRequested = false
                guard scope.shows(.following) else { return }
                showFollowing = true
            }
            // The daily brief's push, tapped: "Waiting for you", where what the server held back is listed per kind.
            .onChange(of: router.isBriefRequested, initial: true) { _, requested in
                guard requested else { return }
                router.isBriefRequested = false
                // "Why this?" on a notification names the reason to explain at the top; a tap on the brief names none.
                waitingFocus = router.briefFocus
                router.briefFocus = nil
                showWaiting = true
            }
            // A fare watch's push, tapped (owner, 1 Dec 2026): Fare watches, where the deal and its Kiwi.com link are.
            .onChange(of: router.isFareWatchesRequested, initial: true) { _, requested in
                guard requested else { return }
                router.isFareWatchesRequested = false
                guard scope.shows(.following) else { return }
                showFareWatches = true
            }
            // A price-alert push, tapped (decision 2026-11-14-price-alerts-screen): Shopping opens, and it opens Price alerts and
            // clears the request. Where Shopping is hidden in this build, nothing opens and the request is dropped.
            .onChange(of: router.isPriceAlertsRequested, initial: true) { _, requested in
                guard requested else { return }
                guard scope.shows(.deals) else {
                    router.isPriceAlertsRequested = false
                    return
                }
                guard !showShopping else { return }
                showShopping = true
            }
            .fullScreenCover(isPresented: $showAsk, onDismiss: { photoForMessages = nil; fileForMessages = nil }) {
                MessagesView(repository: store.environment.messageThreadRepository, photo: photoForMessages,
                             file: fileForMessages, openSettings: { selectedTab = .settings })
            }
            .attachFileImporter(isPresented: $choosingFile) { file in
                fileForMessages = file
                showAsk = true
            }
            .askAboutPhotoSources(showCamera: $showPhotoCamera, showLibrary: $showPhotoLibrary) { photo in
                photoForMessages = photo
                showAsk = true
            }
            // The conversation opens once the start sheet has gone away.
            .sheet(isPresented: $showTranslator, onDismiss: {
                if let choice = translatorChoice {
                    translatorChoice = nil
                    router.openTranslator(choice)
                }
            }) { TranslatorStartView(chosen: $translatorChoice) }
        }
        .foregroundStyle(Theme.ink)
        // ADR-654, ADR-665: while he talks the island's strip is wider than the gap in the status bar.
        .statusBarHidden(conversation.live != nil)
        // Motion v2: each sheet and cover from Home hides him in the frame it starts. Ask isn't
        // one of them (MV4: its cover carries him up on its composer), and the Files sheet
        // isn't either: the calm Home lifts him above it (ADR-545), and he rides with the box.
        .coversDoddy(modal != nil || showPhotoCamera || showPhotoLibrary || choosingFile || showCalls || showCapabilities || tool != nil || showTranslator || showToday || showPolandPack)
        // A note pushed over Home covers him where he stands.
        .onChange(of: path.count, initial: true) { _, depth in
            DoddyDirector.shared.pageChanged(on: .home, open: depth > 0, detail: false)
        }
    }

    // MARK: Top

    private var header: some View {
        ZStack {
            DoddyWordmark()
            HStack {
                // Also after a drop Home tells about (ADR-687): the transcript still has the lines.
                if conversation.live != nil || conversation.droppedNotice != nil {
                    transcriptButton
                }
                // One small mark while Doddy has a call going for the person; nothing otherwise.
                ActiveCallBadge()
                Spacer()
                // "Show screen" (decision 2026-11-09-doddy-looks-at-the-screen) is a capsule over Mute and End
                // while Doddy talks (owner review, 13 Nov 2026). After the conversation, a small mark stays here
                // only while the screen is still shared, so it can be stopped from Home. It comes and goes with
                // Messages, whose server reads the picture.
                if conversation.live == nil, scope.shows(Feature.messages) {
                    ScreenShareCapsule(compact: true)
                }
                moreMenu
            }
        }
        .frame(minHeight: 44)
        // The island's strip hangs nothing below the island (ADR-665), so the header stays put.
        .padding(.top, 8)
    }

    private func islandLook(_ live: VoiceSessionController) -> IslandExtension.Look {
        if live.isMuted { return .quiet }
        switch live.phase {
        case .speaking: return .speaking
        case .listening: return .listening
        default: return .quiet
        }
    }

    /// Opens the whole conversation as a sheet (ADR-595); closing it doesn't end the conversation.
    private var transcriptButton: some View {
        Button { router.isVoicePresented = true } label: {
            Label("Transcript", systemImage: "text.bubble")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .background(Theme.quietSurface, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(DoddyPressStyle())
        .foregroundStyle(Theme.ink)
        .accessibilityIdentifier("home.transcript")
    }

    /// What used to be listed down Home (ADR-545): the tools, the voice picker, the other tabs and
    /// the privacy page.
    private var moreMenu: some View {
        Menu {
            Section {
                // Settings first: it is the way to Doddy's memory too (ADR-633), so it stays on the menu's
                // first screen at the largest text size, whatever tools are added below it.
                Button { selectedTab = .settings } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                    .accessibilityIdentifier("home.menu.settings")
                // Each item below is a feature's way in; the build's scope decides which exist (decision 2026-11-07-release-scope).
                if scope.shows(.translator) {
                    Button { showTranslator = true } label: { Label("Translate", systemImage: "character.bubble") }
                        .disabled(!canTalk)
                        .accessibilityHint("Doddy translates between you and someone who speaks another language.")
                        .accessibilityIdentifier("home.translate")
                }
                // "Find something" left the menu on 10 Nov 2026 (owner: unclear here). Find stays on the notes
                // screen (Settings › Doddy's memory › Notes) and in a conversation ("what did I save about…").
                // Tasks handed to Doddy's background worker (ADR-570).
                if scope.shows(.errands) {
                    Button { showErrands = true } label: { Label("Tasks", systemImage: "checklist") }
                        .accessibilityIdentifier("home.tasks")
                }
                // Phone calls (owner, 9 Nov 2026): the same screen as Settings › Notifications › Phone calls, which
                // leads to Calls for you. It says itself when the server or the phone line isn't set up yet.
                if scope.shows(.phoneCalls) {
                    Button { showCalls = true } label: { Label("Phone calls", systemImage: "phone") }
                        .accessibilityIdentifier("home.calls")
                }
                // Focus, the timers and the stopwatch left this menu on 10 Nov 2026 (owner: "lepiej to schować i po prostu
                // wywoływać to na komendę do Doddy'ego", decision 2026-11-10-timers-by-voice). A conversation starts them;
                // one that runs shows on Home (`RunningTimersView`), and a tap there opens its screen with Pause and Stop.
                // Today only points to Settings until something is connected (ADR-326).
                if hadFirstConversation || calendarOn || remindersOn {
                    Button { showToday = true } label: { Label("Today", systemImage: "calendar") }
                        .accessibilityIdentifier("home.today")
                }
            }
            // The "Doddy is an AI, not a person." header left this menu on 11 Nov 2026 (owner: "nie chcę używać słowa AI
            // w ogóle w mówieniu o Dodim … usuń tam Dodi AI"); asked directly, Doddy still says what he is (DOD-03).
            Section {
                // Leaflets read on request (SHOPPING.md 2). In this section, not the first: there it pushed the
                // menu's first item off its first screen at the largest text size (the dark, largest-text UI test,
                // MemoryJourneyTests). Settings, which leads to Doddy's memory too (ADR-633), heads the menu.
                if scope.shows(.deals) {
                    Button { showDeals = true } label: { Label("Cheapest this week", systemImage: "cart") }
                        .accessibilityIdentifier("home.deals")
                }
                // Shopping in one place (owner, 11 Nov 2026): typing "Find me this", the searches handed over and
                // watched prices. Shown when tasks are, because that is what a search is. "Cheapest this week"
                // keeps its own row above: UI tests and Home's leaflet card open it directly.
                if scope.shows(.errands) {
                    Button { showShopping = true } label: { Label("Shopping", systemImage: "bag") }
                        .accessibilityIdentifier("home.shopping")
                }
                // The food-delivery apps the owner adds to (11 Nov 2026): one row each, opened from here, nothing sent.
                Button { showFood = true } label: { Label("Food", systemImage: "fork.knife") }
                    .accessibilityIdentifier("home.food")
                // My city (was Poland Pack, "Polska na co dzień", until 13 Nov 2026): the weather, warnings, air and NBP
                // rates, read from official sources only when opened; no startup request.
                Button { showPolandPack = true } label: {
                    Label(NotificationLanguage.current == .polish ? "Moje miasto" : "My city",
                          systemImage: "building.2")
                }
                .accessibilityIdentifier("home.polandPack")
                // The feed of what the person follows (ADR-656): the publishers' stories, no AI line.
                // Named "On my radar" since 10 Nov 2026 (owner: "Na radarze"; was "Following").
                if scope.shows(.following) {
                    Button { showFollowing = true } label: { Label("On my radar", systemImage: "dot.radiowaves.left.and.right") }
                        .accessibilityIdentifier("home.following")
                }
                // Trips from booking emails (owner, 11 Nov 2026: "the full list next to Tasks"). In this section,
                // not the first, for the same reason as the leaflets above. Gmail is read only from its own button.
                if scope.shows(.onlineAccounts) {
                    Button { showTrips = true } label: { Label("Trips", systemImage: "airplane") }
                        .accessibilityIdentifier("home.trips")
                }
                // What is built and what isn't, from the capability catalog (T35/T42, ADR-195, ADR-548).
                Button { showCapabilities = true } label: { Label("What I can do", systemImage: "sparkles") }
                    .accessibilityIdentifier("home.capabilities")
                // What leaves this iPhone left this menu on 9 Nov 2026 (owner, decision 2026-11-09-phone-calls-on-home-menu)
                // to make room for Phone calls; it is on Settings › Privacy, as it has been since ADR-580.
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(Theme.ink)
        .accessibilityLabel("More")
        .accessibilityIdentifier("home.more")
    }

    /// Only what needs the user now. Each card hides itself when there is nothing to show.
    private var notices: some View {
        VStack(spacing: 12) {
            // A focus, a timer, a wind-down or the stopwatch that runs now (decision 2026-11-10-timers-by-voice): they
            // start by voice, so this is where one is seen and, through its screen, paused or stopped.
            RunningTimersView { tool = $0 }
            DueRemindersView()
            // A payment that was sent and never confirmed (ADR-736): hidden unless payments were once switched on.
            UnconfirmedPaymentsBanner()
            // "Less like this" from a notification that the server didn't confirm (PushFeedback.swift, DOD-08).
            PushFeedbackNotice()
            if let problem = store.environment.storageProblem {
                ProblemView(message: problem, showsDoddy: true, onDoddysScreen: true)
            }
            // "Continue what I was saving" (ADR-362): opens the capture screen with it.
            if let draft = UnfinishedNoteStore.shared.book.newest {
                UnfinishedNoteCard(note: draft, more: UnfinishedNoteStore.shared.book.notes.count - 1) { modal = .capture }
            }
            // A task Doddy finished in the background since the user last looked (ADR-570).
            if scope.shows(.errands), let finished = ErrandsModel.shared.newestUnseen {
                errandFinishedCard(finished)
            }
            // The next trip, while one is close (owner: "Karta na Home, gdy jest wyjazd"), from the trips saved here.
            if scope.shows(.onlineAccounts), let trip = TripsModel.shared.homeTrip {
                TripHomeCardView(trip: trip) { showTrips = true }
            }
            // Leaflets looked up by voice (ADR-666): the list waits on its screen, one tap away.
            if scope.shows(.deals), DealsModel.shared.homeCardDue, let result = DealsModel.shared.lastResult {
                dealsCard(result)
            }
            if profiles.shouldOfferIntroduction {
                getToKnowCard
            }
            // Back Tap exists only on iPhone (ADR-337), and waits for the first conversation (ADR-326).
            // After "Later" it comes back once, three conversations on; never once a way is in use (ADR-559).
            // One thing at a time: it waits while the drop notice is up (ADR-687).
            if router.setup.cardDue(connectedConversations: connectedConversations), DeviceSupport.hasBackTap, hadFirstConversation,
               conversation.droppedNotice == nil {
                backTapCard
            }
        }
        .padding(.top, 12)
    }

    // MARK: Doddy

    /// Doddy is the Talk button.
    private var character: some View {
        Button(action: talk) {
            Group {
                if DoddyDirector.shared.isActive {
                    // Motion v2: this picture becomes the persistent Doddy, drawn on the stage
                    // overlaid below (the same 210 pt box, so nothing else on Home moves). A tap
                    // anywhere in the box still talks; a touch on him leans him and a tap on him
                    // talks (MV5).
                    Color.clear
                } else if waving {
                    // The first visit of a morning waves (ADR-380), then he sits.
                    DoddyMotionView(motion: .wave, height: 190)
                } else {
                    // Worried after a drop (ADR-687): the pack's one worried pose, as on any failed screen.
                    AliveDoddy(pose: conversation.droppedNotice != nil ? .facepalm : (perking ? .listening : .crosslegged),
                               height: 190, hopTrigger: tapHops)
                }
            }
            .frame(height: 210, alignment: .bottom)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(DoddyPressStyle())
        .disabled(!canTalk)
        .accessibilityLabel(conversation.live == nil ? Text("Talk to Doddy") : Text("End the conversation"))
        .accessibilityIdentifier("home.talk")
        // Motion v2: his stage is the picture's floor, 31 pt above the box's bottom. It is laid over
        // the button, not inside it: a button is one accessibility element and would swallow the
        // stage's frame (hosted run 39454393739 read the whole 210 pt box as "the stage"). No visible
        // line, because the calm Home's mockup has none.
        .overlay(alignment: .bottom) {
            if DoddyDirector.shared.isActive {
                StageLine(visible: false).padding(.bottom, 31)
            }
        }
        // With Files open he moves up above the sheet.
        .offset(y: showFiles ? -120 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: waving)
        .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.3), value: perking)
        .task { await waveOnce() }
    }

    @ViewBuilder
    private var status: some View {
        if let live = conversation.live {
            liveStatus(live)
        } else if let dropped = conversation.droppedNotice {
            droppedStatus(dropped)
        } else {
            restStatus
        }
    }

    /// After a conversation dropped in the middle (ADR-687): his words under him, and the way back.
    /// Says nothing about what was saved, because Home doesn't know. The words are the owner's.
    private func droppedStatus(_ notice: HomeDropNotice) -> some View {
        VStack(spacing: 8) {
            Text(verbatim: notice.title)
                .font(.title.weight(.bold)).tracking(-0.5)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.dropped.title")
            Text(verbatim: notice.line)
                .font(.body)
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
            // What Doddy last heard, as a draft (ADR-700): the transcript's own card, so it is saved
            // only on Save as note, read back by the store, and dropped by Discard.
            if let held = conversation.controller, held.recovery != nil || held.recoverySaved != nil {
                RecoveryDraftCard(controller: held)
                    .padding(.top, 12)
            }
            Button(action: talk) {
                Label { Text(verbatim: notice.button) } icon: { Image(systemName: "waveform") }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!canTalk)
            .padding(.top, 14)
            .accessibilityIdentifier("home.reconnect")
        }
        .frame(maxWidth: .infinity)
        .modifier(FacepalmWhileShown())
    }

    /// While he talks: the same two lines all the way through (owner, 5 Nov 2026), so nothing on Home
    /// changes with listening, thinking or speaking. His state is on the island, the Mute button says
    /// Mute or Unmute, and the words of the conversation are one tap away on Transcript.
    private func liveStatus(_ live: VoiceSessionController) -> some View {
        VStack(spacing: 12) {
            ReadyDot()
                .padding(.top, 14)
            Text(greeting)
                .font(.largeTitle.weight(.bold)).tracking(-1)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.liveStatus")
            Text("Tap Doddy to finish")
                .font(.title3)
                .foregroundStyle(Theme.secondaryText)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var restStatus: some View {
        VStack(spacing: 12) {
            ReadyDot()
                .padding(.top, 14)
            Text(greeting)
                .font(.largeTitle.weight(.bold)).tracking(-1)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.greeting")
            Group {
                if canTalk {
                    Text("Tap Doddy to talk")
                } else {
                    Text("Talking isn't available right now. You can type instead.")
                }
            }
            .font(.title3)
            .foregroundStyle(Theme.secondaryText)
            .multilineTextAlignment(.center)
            if !hadFirstConversation && canTalk {
                Text("Try saying: \u{201C}Remember the gate code is 4821.\u{201D} I'll ask before I keep anything.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                    .accessibilityIdentifier("home.firstHint")
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Bottom

    @ViewBuilder
    private var bottomBar: some View {
        if let live = conversation.live {
            talkBar(live)
        } else {
            restBar
        }
    }

    /// While he talks (ADR-595): Mute and End, where Messages and Files are, with "Show screen" over them.
    private func talkBar(_ live: VoiceSessionController) -> some View {
        VStack(spacing: 8) {
            if scope.shows(Feature.messages) {
                ScreenShareCapsule()
            }
            muteAndEnd(live)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func muteAndEnd(_ live: VoiceSessionController) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await live.toggleMute() }
            } label: {
                Group {
                    if live.isMuted {
                        Label("Unmute", systemImage: "mic.slash")
                    } else {
                        Label("Mute", systemImage: "mic")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 56)
                .foregroundStyle(Theme.canvas)
                .background(Theme.ink, in: Capsule())
            }
            .buttonStyle(DoddyPressStyle())
            .disabled(live.longTurn != .off)
            .accessibilityIdentifier("home.mute")
            Button {
                Task { await live.stop() }
            } label: {
                Label("End", systemImage: "phone.down")
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Theme.quietSurface, in: Capsule())
            }
            .buttonStyle(DoddyPressStyle())
            .accessibilityIdentifier("home.end")
        }
        .font(.body.weight(.semibold))
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(Theme.ink)
    }

    private var restBar: some View {
        HStack(spacing: 12) {
            // "Messages" and "Files" with their icons need more room than a narrow iPhone or a longer
            // language gives them (Polish: "Wiadomości", "Pliki"): then Messages is its icon alone,
            // still named "Messages" for VoiceOver.
            ViewThatFits(in: .horizontal) {
                bottomPill(messagesShowsTitle: true)
                bottomPill(messagesShowsTitle: false)
            }
            plusMenu
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    /// + (5 Nov 2026): show Doddy something, or write it down. A photo or a file (7 Nov) goes to Messages with a
    /// question (Doddy says what it is or reads it); a note opens the capture screen as + always did.
    private var plusMenu: some View {
        Menu {
            if CameraCapture.isAvailable, store.environment.capabilities.isAvailable(.textAssistant) {
                Button { showPhotoCamera = true } label: { Label("Take a photo", systemImage: "camera") }
                    .accessibilityIdentifier("home.save.camera")
            }
            if store.environment.capabilities.isAvailable(.textAssistant) {
                Button { showPhotoLibrary = true } label: { Label("Choose a photo", systemImage: "photo") }
                    .accessibilityIdentifier("home.save.photo")
                Button { choosingFile = true } label: { Label("Attach a file", systemImage: "paperclip") }
                    .accessibilityIdentifier("home.save.file")
            }
            Button { modal = .capture } label: { Label("New note", systemImage: "square.and.pencil") }
                .disabled(!store.isStorageAvailable)
                .accessibilityIdentifier("home.save.note")
        } label: {
            Image(systemName: "plus")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.canvas)
                .frame(width: 56, height: 56)
                .background(Theme.ink, in: Circle())
        }
        .accessibilityLabel("Add")
        .accessibilityIdentifier("home.save")
    }

    private func bottomPill(messagesShowsTitle: Bool) -> some View {
        HStack(spacing: 0) {
            Button { showAsk = true } label: {
                Group {
                    if messagesShowsTitle {
                        Label("Messages", systemImage: "bubble.left")
                    } else {
                        Label("Messages", systemImage: "bubble.left").labelStyle(.iconOnly)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(DoddyPressStyle())
            .disabled(!store.environment.capabilities.isAvailable(.textAssistant))
            .accessibilityIdentifier("home.ask")
            // Files Doddy made on his server (ADR-633): with the feature (decision 2026-11-07-release-scope), the pill is Messages alone.
            if scope.shows(.files) {
                Rectangle().fill(Theme.separator).frame(width: 1, height: 24)
                Button { showFiles = true } label: {
                    Label("Files", systemImage: "folder")
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(DoddyPressStyle())
                .accessibilityIdentifier("home.files")
            }
        }
        .font(.body.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(minHeight: 56)
        .background(Theme.quietSurface, in: Capsule())
    }

    // MARK: Actions

    private var canTalk: Bool { store.environment.capabilities.isAvailable(.voiceInput) }

    /// What I can do's rows that open something on Home. Calls open inside that sheet; talking and reminders
    /// happen in a conversation, so their rows open nothing.
    /// A row of "Waiting for you" was tapped: the screen where those items wait, once that sheet has closed.
    private func openWaitingPlace() {
        guard let place = waitingPlace else { return }
        waitingPlace = nil
        switch place {
        case .priceAlerts: router.priceAlertsOpened()
        case .fareWatches: router.fareWatchesOpened()
        case .radar: router.radarOpened()
        case .calls: router.callRecapsOpened()
        case .messages: router.messagesOpened()
        case .shopping: if scope.shows(.priceWatch) { showShopping = true }
        }
    }

    private func openAbility() {
        guard let ability = abilityToOpen else { return }
        abilityToOpen = nil
        switch ability {
        case .notes, .lists: selectedTab = .memories
        case .messages: showAsk = true
        case .tasks: showErrands = true
        case .leaflets: showDeals = true
        case .talk, .reminders, .phoneCalls, .callsForYou, .translator: break
        }
    }

    /// Which features this build shows (decision 2026-11-07-release-scope). Read each time, so the Debug toggle shows on the next draw.
    private var scope: ReleaseScope { ReleaseScopeStore.current }

    /// Start in the tap's turn (ADR-595), with the hop alongside it. Only animation cleanup waits:
    /// a decorative hop must never add latency before account, token or provider setup.
    private func talk() {
        guard canTalk else { return }
        guard !reduceMotion, !hideCharacterArt, conversation.live == nil else {
            conversation.talk(store: store, profile: profiles.profile)
            return
        }
        tapHops &+= 1
        perking = true
        conversation.talk(store: store, profile: profiles.profile)
        Task {
            // Keep the previous visual lifetime (0.35 + 0.8 s), outside the start path.
            try? await Task.sleep(for: .seconds(1.15))
            perking = false
        }
    }

    /// Once per launch, when Home appears: the first time on a morning he waves (ADR-380), then
    /// sits. Waits a moment first.
    private func waveOnce() async {
        // Motion v2: the one persistent Doddy has his own daily welcome (ADR-555).
        guard !HomeIdle.played, !reduceMotion, !hideCharacterArt, !DoddyDirector.shared.isActive else { return }
        try? await Task.sleep(for: .seconds(0.6))
        guard !Task.isCancelled, !HomeIdle.played else { return }
        HomeIdle.played = true
        guard HomeIdle.wavesThisMorning(now: .now) else { return }
        waving = true
        // The wave rests on the open hand a moment before he sits.
        try? await Task.sleep(for: .seconds(DoddyMotion.wave.duration + 0.8))
        waving = false
    }

    /// Uses only the approved name; without one, "I'm here."
    private var greeting: String {
        if let name = profiles.profile.value(.name) { return "Hi, \(name)." }
        return NSLocalizedString("I'm here.", comment: "")
    }

    /// "Done: Rzym, 7 dni": opens Tasks. Its words come from this iPhone's store, never from the push.
    private func errandFinishedCard(_ errand: StoredErrand) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button { showErrands = true } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Label(errand.state == .done
                          ? String(format: NSLocalizedString("Done: %@", comment: ""), errand.title)
                          : String(format: NSLocalizedString("Couldn't finish: %@", comment: ""), errand.title),
                          systemImage: errand.state == .done ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.headline)
                        .multilineTextAlignment(.leading)
                    Group {
                        if errand.state == .done { Text("See what Doddy found.") } else { Text("See why.") }
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.errandFinished")

            Button { ErrandsModel.shared.markSeen(errand.id) } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not now")
        }
        .padding(16)
        .background(Theme.quietSurface, in: RoundedRectangle(cornerRadius: 18))
    }

    /// "Leaflet offers": the items, how many leaflets were read, and Show, which opens "Cheapest this week"
    /// on that answer. The cross puts it away; opening the screen any other way does too.
    private func dealsCard(_ result: DealsResult) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                DealsModel.shared.homeCardSeen()
                showDeals = true
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Leaflet offers", systemImage: "cart")
                        .font(.headline)
                    Text(result.items.map(\.query).joined(separator: ", "))
                        .font(.subheadline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(String(format: NSLocalizedString("Leaflets read: %lld", comment: "on the Home card after a leaflet search"), result.readChainCount))
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                    Text("Show")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.dealsFound")

            Button { DealsModel.shared.homeCardSeen() } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not now")
        }
        .padding(16)
        .background(Theme.quietSurface, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: One-time offers (unchanged from the old Home)

    /// A small, dismissible invitation. It never blocks Home or starts voice, and the answer
    /// flow opens only after the user taps it.
    private var getToKnowCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                Task { await profiles.reopenIntroduction() }
            } label: {
                VStack(alignment: .leading, spacing: 9) {
                    Label("Let's get to know each other", systemImage: "bubble.left.and.bubble.right")
                        .font(.headline)
                        .multilineTextAlignment(.leading)
                    Text("Two quick questions. Skip either one. Change your answers anytime.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                        .multilineTextAlignment(.leading)
                    if let problem = profiles.progressSaveProblem {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(Theme.error)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Choose what Doddy calls you and how he should respond. You can skip or edit later.")
            .accessibilityIdentifier("home.getToKnow")

            Button {
                Task { await profiles.finishIntroduction(saved: false) }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not now")
            .accessibilityIdentifier("home.getToKnow.dismiss")
        }
        .padding(16)
        .background(Theme.quietSurface, in: RoundedRectangle(cornerRadius: 18))
    }

    /// Offered once; "Later" hides it (Settings can reopen the guide). Never shown as done
    /// unless the user reported a successful tap test.
    /// One slim row (owner, 3 Nov 2026, ADR-699): tap it to see the ways, tap the cross for "Later".
    /// Two ways, Back Tap and a button; no Siri here. The words are `OpenWaysOffer.rowTitle/rowLine`.
    private var backTapCard: some View {
        let language = NotificationLanguage.current
        return HStack(spacing: 4) {
            Button { router.isSetupPresented = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(Theme.orangeCue)
                        .frame(width: 40, height: 40)
                        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.separator, lineWidth: 1))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: OpenWaysOffer.rowTitle(language))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                        Text(verbatim: OpenWaysOffer.rowLine(language))
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.backTap.setup")
            Button { router.setup.send(.deferSetup) } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Later")
            .accessibilityIdentifier("home.backTap.later")
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.quietSurface, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.separator, lineWidth: 1))
    }
}

/// While the drop notice shows, the one Doddy on Home does the facepalm where he stands: told the
/// same way a problem view tells him (`ProblemView`), so there is no second picture of him.
private struct FacepalmWhileShown: ViewModifier {
    @State private var reported = false

    func body(content: Content) -> some View {
        content
            .onAppear { report(DoddyDirector.shared.isActive) }
            .onDisappear { report(false) }
    }

    private func report(_ shown: Bool) {
        guard shown != reported else { return }
        reported = shown
        DoddyDirector.shared.problemShown(shown)
    }
}

// MARK: - Doddy, alive

/// Doddy at rest on Home (ADR-545): one of the owner's pack poses, never redrawn. He breathes (a
/// slow rise anchored at his feet), sways a little, and every so often gives a small hop; a tap
/// hops him too. Still under Reduce Motion, with his pictures hidden, or with the app in the
/// background. The pictures are single drawings, so he doesn't blink or move his face.
private struct AliveDoddy: View {
    let pose: IslandPose
    let height: CGFloat
    let hopTrigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PreferenceKey.hideCharacterArt) private var hideCharacterArt = false
    @State private var idleHops = 0
    @State private var start = Date()

    private var still: Bool { reduceMotion || hideCharacterArt || scenePhase != .active }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { context in
            let t = still ? 0 : context.date.timeIntervalSince(start)
            // 0…1, one breath every 3.6 s; and a slow sway, −1…1 every 9 s.
            let breath = (1 - cos(t * 2 * .pi / 3.6)) / 2
            let sway = sin(t * 2 * .pi / 9)
            WholeDoddyView(pose: pose, height: height)
                .id(pose)
                .transition(.opacity)
                .scaleEffect(x: 1 - breath * 0.008, y: 1 + breath * 0.022, anchor: .bottom)
                .rotationEffect(.degrees(sway * 1.4), anchor: .bottom)
        }
        .keyframeAnimator(initialValue: Hop(), trigger: hopTrigger &+ idleHops) { content, hop in
            content
                .scaleEffect(x: hop.stretchX, y: hop.stretchY, anchor: .bottom)
                .offset(y: hop.lift)
        } keyframes: { _ in
            KeyframeTrack(\.lift) {
                CubicKeyframe(0, duration: 0.1)
                CubicKeyframe(-16, duration: 0.18)
                SpringKeyframe(0, duration: 0.42, spring: .bouncy)
            }
            KeyframeTrack(\.stretchY) {
                CubicKeyframe(0.93, duration: 0.1)
                CubicKeyframe(1.05, duration: 0.18)
                SpringKeyframe(1, duration: 0.42, spring: .bouncy)
            }
            KeyframeTrack(\.stretchX) {
                CubicKeyframe(1.06, duration: 0.1)
                CubicKeyframe(0.97, duration: 0.18)
                SpringKeyframe(1, duration: 0.42, spring: .bouncy)
            }
        }
        .task(id: still) {
            guard !still else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double.random(in: 8...13)))
                guard !Task.isCancelled else { return }
                idleHops &+= 1
            }
        }
    }
}

private struct Hop {
    var lift: CGFloat = 0
    var stretchX: CGFloat = 1
    var stretchY: CGFloat = 1
}

/// The orange dot under Doddy: a slow pulse that says he's there. Still under Reduce Motion.
private struct ReadyDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(Theme.orangeCue)
            .frame(width: 12, height: 12)
            .phaseAnimator(reduceMotion ? [false] : [false, true]) { dot, up in
                dot.scaleEffect(up ? 1.3 : 1).opacity(up ? 0.65 : 1)
            } animation: { _ in .easeInOut(duration: 1.2) }
            .accessibilityHidden(true)
    }
}

/// Buttons on the new Home shrink a touch while pressed.
private struct DoddyPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

// MARK: - Sheets from Home

// Today's sheet is `TodaySheet` in Features/Today.

private enum HomeTool: String, Identifiable {
    case focus, stopwatch, timer, windDown
    var id: String { rawValue }
}

/// Doddy's own timers that run now, one small row each (decision 2026-11-10-timers-by-voice). Since they left Home's
/// ••• menu they start in a conversation, so this is how a running or paused one is seen without the Lock Screen
/// or the island (an iPad, Live Activities off), and a tap opens its screen with Pause and Stop. Nothing shows when
/// none runs. The time ticks by itself, so Home isn't redrawn every second.
private struct RunningTimersView: View {
    let open: (HomeTool) -> Void

    private var focus: FocusSession? { FocusController.shared.session.flatMap { $0.isOver ? nil : $0 } }
    private var stopwatch: Stopwatch? { StopwatchController.shared.watch.flatMap { $0.isOver ? nil : $0 } }
    private func countdown(_ purpose: CountdownSession.Purpose) -> CountdownSession? {
        CountdownController.shared.session(purpose).flatMap { $0.isOver ? nil : $0 }
    }

    var body: some View {
        let timer = countdown(.timer), windDown = countdown(.windDown)
        if focus != nil || stopwatch != nil || timer != nil || windDown != nil {
            VStack(spacing: 8) {
                if let focus {
                    row(.focus, paused: focus.isPaused) {
                        Label("Focus", systemImage: "timer")
                    } time: {
                        clock(endsAt: focus.endsAt, remaining: focus.remaining(at: Date()))
                    }
                }
                if let timer {
                    row(.timer, paused: timer.isPaused) {
                        Label("Timer", systemImage: "timer.circle")
                    } time: {
                        clock(endsAt: timer.endsAt, remaining: timer.remaining(at: Date()))
                    }
                }
                if let windDown {
                    row(.windDown, paused: windDown.isPaused) {
                        Label("Wind down", systemImage: "moon")
                    } time: {
                        clock(endsAt: windDown.endsAt, remaining: windDown.remaining(at: Date()))
                    }
                }
                if let stopwatch {
                    row(.stopwatch, paused: stopwatch.isPaused) {
                        Label("Stopwatch", systemImage: "stopwatch")
                    } time: {
                        if let from = stopwatch.countsFrom {
                            IslandElapsedText(startedAt: from)
                        } else {
                            Text(verbatim: Stopwatch.clock(stopwatch.elapsed(at: Date()))).monospacedDigit()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// A running countdown ticks down to its end; a paused one shows the time left as it stopped.
    @ViewBuilder
    private func clock(endsAt: Date?, remaining: TimeInterval) -> some View {
        if let endsAt {
            IslandCountdownText(end: endsAt)
        } else {
            Text(verbatim: DoddyToolAttributes.clock(remaining)).monospacedDigit()
        }
    }

    private func row<Name: View, Time: View>(_ tool: HomeTool, paused: Bool, @ViewBuilder name: () -> Name,
                                             @ViewBuilder time: () -> Time) -> some View {
        Button { open(tool) } label: {
            HStack(spacing: 10) {
                name()
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if paused {
                    Text("Paused")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                time()
                    .font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(Theme.quietSurface, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(DoddyPressStyle())
        .foregroundStyle(Theme.ink)
        .accessibilityHint("Opens its screen with Pause and Stop.")
        .accessibilityIdentifier("home.running.\(tool.rawValue)")
    }
}

/// Whether Home's once-a-launch greeting has played (ADR-313, ADR-380).
@MainActor
enum HomeIdle {
    static var played = false

    /// The day Home last waved (ADR-380), on this iPhone only. Not a note.
    static let waveDayKey = "home.lastWaveDay"

    /// True the first time it is asked on a morning; it then records the day (`MorningWave`).
    static func wavesThisMorning(now: Date, defaults: UserDefaults = .standard) -> Bool {
        guard let day = MorningWave.dayToRecord(now: now, lastWaveDay: defaults.string(forKey: waveDayKey)) else { return false }
        defaults.set(day, forKey: waveDayKey)
        return true
    }
}

/// The newest unfinished note on Home (ADR-362): Continue opens it on the capture screen; Discard
/// removes it after asking. It is a draft, not a note.
private struct UnfinishedNoteCard: View {
    let note: UnfinishedNote
    let more: Int
    let onContinue: () -> Void
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Unfinished note", systemImage: "doc.badge.clock").font(.headline)
            Text(verbatim: note.preview())
                .lineLimit(2)
            Text(String(format: NSLocalizedString("Not saved yet · last changed %@", comment: ""),
                        note.updatedAt.formatted(date: .abbreviated, time: .shortened)))
                .font(.caption).foregroundStyle(Theme.secondaryText)
            if more > 0 {
                Text(String(format: NSLocalizedString("%lld more unfinished notes; each opens when you start a new note.", comment: ""), more))
                    .font(.caption).foregroundStyle(Theme.secondaryText)
            }
            HStack(spacing: 12) {
                Button(action: onContinue) {
                    HStack { Text("Continue"); Spacer(); Image(systemName: "square.and.pencil") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("home.unfinishedNote.continue")
                Button("Discard") { confirmDiscard = true }
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(16)
        .background(Theme.quietSurface, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityIdentifier("home.unfinishedNote")
        .confirmationDialog("Discard this unfinished note?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { UnfinishedNoteStore.shared.remove(id: note.id) }
            Button("Keep it", role: .cancel) {}
        } message: { Text("It was never saved, so it can't be brought back.") }
    }
}

/// Home › ••• › Phone calls (owner, 9 Nov 2026): the Settings screen in a sheet with Done, so it opens
/// from Home without leaving it. Calls for you is a row on that screen.
private struct HomeCallsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CallsSettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

