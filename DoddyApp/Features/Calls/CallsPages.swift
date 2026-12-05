import DoddyCore
import SwiftUI

// The pages under Settings › Phone calls (owner review, 12 Nov 2026: one long list of eight sections
// became three pages and a short hub). Each page takes the hub's `CallsModel`, so what one page
// changes is what the others show; the model only shows what the server reported.
// Decision: docs/decisions/2026-11-12-phone-calls-hub.md.
// Compiled in hosted CI only; NOT RUN on a device.

extension View {
    /// The look every phone-calls page shares: the canvas, a small title bar, and nothing tappable
    /// while the model is talking to the server. Each page sets its own navigation title as a literal, so the
    /// string collector (tools/build_strings_catalog.py) finds it.
    func callsPage(model: CallsModel) -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(Theme.canvas)
            .navigationBarTitleDisplayMode(.inline)
            .disabled(model.isWorking)
            .overlay { if model.isWorking { ProgressView() } }
    }
}

/// What the server last said about a change, as the last section of a page.
struct CallsMessage: View {
    let model: CallsModel

    var body: some View {
        if let message = model.message {
            Section {
                Label(message, systemImage: "info.circle")
                    .accessibilityIdentifier("calls.message")
            }
        }
    }
}

// MARK: Call Doddy

/// Doddy's number, whether Doddy knows it's you, and the PIN he asks for on every call.
struct CallDoddyPage: View {
    let model: CallsModel
    @State private var pinInput = ""

    var body: some View {
        Form {
            if let s = model.settings {
                if !s.available.inbound {
                    Section {
                        Text("Doddy's phone line isn't set up on the server yet. Calls start working once it is.")
                    }
                }
                numberSection(s)
                recogniseSection(s)
                pinSection(s)
            }
            CallsMessage(model: model)
        }
        .navigationTitle("Call Doddy")
        .callsPage(model: model)
    }

    @ViewBuilder
    private func numberSection(_ s: CallSettings) -> some View {
        if let number = s.doddyNumber, let url = URL(string: "tel:\(number)") {
            Section {
                StatusRow(title: "Doddy's number", value: number)
                // iPad has no phone; the number above is for calling from a phone (ADR-437).
                if DeviceSupport.hasPhoneCalls {
                    Link("Call Doddy", destination: url)
                        .accessibilityIdentifier("calls.callDoddy")
                }
            }
        }
    }

    @ViewBuilder
    private func recogniseSection(_ s: CallSettings) -> some View {
        Section {
            StatusRow(
                title: "Your number",
                value: s.phoneVerified
                    ? NSLocalizedString("Verified", comment: "Phone calls: the person's number has been checked")
                    : NSLocalizedString("Not verified", comment: "Phone calls: the person's number hasn't been checked"))
            if !s.phoneVerified {
                NavigationLink("Verify my number") { UpdatesSettingsView() }
            }
            Toggle("Answer calls from my number", isOn: Binding(
                get: { s.inboundEnabled },
                set: { on in Task { await model.setInbound(on) } }))
                .disabled(!s.phoneVerified)
                .accessibilityIdentifier("calls.inbound")
        } header: {
            Text("So Doddy knows it's you")
        } footer: {
            if !s.phoneVerified {
                Text("First verify your phone number, so Doddy knows it's you calling.")
            }
        }
    }

    @ViewBuilder
    private func pinSection(_ s: CallSettings) -> some View {
        Section {
            StatusRow(
                title: "PIN",
                value: s.pinLocked
                    ? NSLocalizedString("Locked for a few minutes", comment: "Phone calls: too many wrong PINs")
                    : s.pinSet ? NSLocalizedString("Set", comment: "") : NSLocalizedString("Not set", comment: ""))
            SecureField(s.pinSet ? "New PIN (6–8 digits)" : "PIN (6–8 digits)", text: $pinInput)
                .keyboardType(.numberPad)
                .textContentType(.newPassword)
                .accessibilityIdentifier("calls.pin")
            Button(s.pinSet ? "Change PIN" : "Set PIN") {
                Task { await model.setPIN(pinInput); pinInput = "" }
            }
            .disabled(pinInput.count < 6)
            if s.pinSet {
                Button("Remove PIN", role: .destructive) { Task { await model.removePIN() } }
            }
        } header: {
            Text("Your PIN")
        } footer: {
            Text("On every call, Doddy asks for this PIN before looking at your memories or taking a note, because a caller's number can be faked. After five wrong tries PIN entry locks, for longer each time, and you get a notification.")
        }
    }
}

// MARK: Doddy calls you

/// Whether Doddy may call, the button that makes him call now, the calls booked for later, and the morning call.
struct DoddyCallsYouPage: View {
    let model: CallsModel
    /// The time and days, then the card, after the Morning call switch was turned on (or Change time or days).
    @State private var settingUpMorning = false

    var body: some View {
        Form {
            if let s = model.settings {
                consentSection(s)
                if !s.phoneVerified {
                    Section {
                        Text("Doddy only calls a number you have verified.")
                        NavigationLink("Verify my number") { UpdatesSettingsView() }
                    }
                }
                if s.available.outbound {
                    scheduledSection(s)
                }
                morningSection(s)
            }
        }
        .navigationTitle("Doddy calls you")
        .callsPage(model: model)
        .sheet(isPresented: $settingUpMorning) {
            MorningCallSetupSheet(model: model, active: model.morning?.call)
        }
    }

    /// The answer to "Call me now" shows right under the button, not at the bottom of a long page.
    @ViewBuilder
    private func consentSection(_ s: CallSettings) -> some View {
        Section {
            Toggle("Doddy may call me", isOn: Binding(
                get: { s.outboundConsent },
                set: { on in Task { await model.setOutbound(on) } }))
                .disabled(!s.phoneVerified)
                .accessibilityIdentifier("calls.outbound")
            if !s.available.outbound {
                Text("Doddy's phone line isn't set up on the server yet.")
                    .foregroundStyle(Theme.secondaryText)
            } else if s.outboundConsent {
                Button("Call me now") { Task { await model.callMeNow() } }
                    .accessibilityIdentifier("calls.callMeNow")
            }
            if let message = model.message {
                Label(message, systemImage: "info.circle")
                    .accessibilityIdentifier("calls.message")
            }
        } footer: {
            Text(CallConsent.text)
        }
    }

    /// Calls booked for later by voice (ADR-754): when, what Doddy will say, and Cancel while waiting.
    @ViewBuilder
    private func scheduledSection(_ s: CallSettings) -> some View {
        let quiet = s.quietHours ?? .standard
        Section {
            if let problem = model.scheduledProblem {
                Text(problem)
                    .foregroundStyle(Theme.secondaryText)
            } else if model.scheduled.isEmpty {
                Text("None. Ask Doddy, for example “Call me at six about the cake.”")
                    .foregroundStyle(Theme.secondaryText)
            }
            ForEach(model.scheduled) { call in
                VStack(alignment: .leading, spacing: 4) {
                    Text(DateText.full(call.atDate))
                        .font(.body)
                    if let reason = call.reason {
                        Text(verbatim: "“\(reason)”")
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Text(Self.scheduledState(call))
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                    if call.canCancel {
                        Button("Cancel this call", role: .destructive) { Task { await model.cancel(call) } }
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("calls.scheduled.cancel")
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Calls you booked")
        } footer: {
            Text(String(format: NSLocalizedString("Doddy doesn't call in quiet hours (%@–%@ in your iPhone's time zone) unless you allowed it on the call's card. Turning off \"Doddy may call me\" cancels the calls still waiting.", comment: ""), quiet.start, quiet.end))
        }
    }

    /// The morning call (decision 2026-11-14-morning-call; the switch, owner 15 Nov 2026): a switch that shows only what
    /// the server last said (`MorningCallSwitch`), its schedule, the last days' calls and one tap to stop it. On opens the
    /// time and days and then the card; only the card's button books it (DOD-07). Off stops it at once (DOD-05).
    /// Shown while Doddy's phone line is set up, and while a morning call is still set up so it can be stopped.
    @ViewBuilder
    private func morningSection(_ s: CallSettings) -> some View {
        if let problem = model.morningProblem {
            Section("Morning call") {
                Text(problem)
                    .foregroundStyle(Theme.secondaryText)
                // Nothing is shown as on or off while the server's state isn't known.
                Button("Try again") { Task { await model.refresh() } }
                    .accessibilityIdentifier("calls.morning.retry")
                morningMessage
            }
        } else if let status = model.morning, MorningCallSwitch.isShown(settings: s, status: status) {
            let toggle = MorningCallSwitch(settings: s, status: status)
            Section {
                Toggle("Morning call", isOn: Binding(
                    get: { toggle.isOn },
                    set: { on in
                        // The switch moves only when the server says so: on opens the card, off asks the server to stop.
                        if on, !toggle.isOn {
                            settingUpMorning = true
                        } else if !on, toggle.isOn {
                            Task { await model.stopMorningCalls() }
                        }
                    }))
                    .disabled(!toggle.isEnabled)
                    .accessibilityIdentifier("calls.morning.switch")
                if let blocker = toggle.blocker {
                    Text(blocker.localized)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .accessibilityIdentifier("calls.morning.blocker")
                }
                if toggle.isOn, let call = status.call {
                    if let days = call.dayList {
                        let schedule = MorningCallDraft(time: call.time, days: days, timeZoneID: call.timeZone).scheduleText(.current)
                        Text(verbatim: schedule)
                            .font(.body)
                    } else {
                        Text(verbatim: call.time)
                            .font(.body)
                    }
                    Text(String(format: NSLocalizedString("Time in %@", comment: "Morning call: the zone its time is in"), call.timeZone))
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                    if let next = call.nextDate {
                        Text(String(format: NSLocalizedString("Next call: %@", comment: ""), DateText.full(next)))
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    if toggle.canChange {
                        Button("Change time or days") { settingUpMorning = true }
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("calls.morning.change")
                    }
                    Button("Stop the morning calls", role: .destructive) { Task { await model.stopMorningCalls() } }
                        .frame(minHeight: 44)
                        .disabled(model.isWorking)
                        .accessibilityIdentifier("calls.morning.stop")
                } else if toggle.blocker == nil {
                    Text("Off. Turn it on to choose the time and days, or ask Doddy, for example “Call me every day at 8 with the plan of the day.”")
                        .foregroundStyle(Theme.secondaryText)
                }
                morningMessage
                ForEach(Array(status.recent.enumerated()), id: \.offset) { _, day in
                    Text(verbatim: "\(DateText.full(ServerDates.parse(day.at))) · \(Self.scheduledState(state: day.state, errorCode: day.errorCode))")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
            } header: {
                Text("Morning call")
            } footer: {
                Text("Each morning Doddy says the date and only what its server holds for you that day: calls you booked, notes waiting, results of tasks you handed over, new stories on your radar and when the daily news comes. It can't see your calendar or reminders. Each day is checked again before it rings, and quiet hours apply.")
            }
        }
    }

    /// What the server said about the last change to the morning call, next to its switch rather than at the top.
    @ViewBuilder
    private var morningMessage: some View {
        if let message = model.morningMessage {
            Label(message, systemImage: "info.circle")
                .accessibilityIdentifier("calls.morning.message")
        }
    }

    /// What happened to a booked call, from the server's state only.
    static func scheduledState(_ call: ScheduledCall) -> String {
        scheduledState(state: call.state, errorCode: call.errorCode)
    }

    /// The same for one day of a morning call (decision 2026-11-14-morning-call), which can also end because the
    /// morning calls were stopped or replaced.
    static func scheduledState(state: String, errorCode: String?) -> String {
        switch state {
        case "scheduled": NSLocalizedString("Waiting. Doddy's server will call you then.", comment: "")
        case "placing": NSLocalizedString("Doddy's server is placing this call.", comment: "")
        case "placed": NSLocalizedString("Placed: the phone service accepted the call.", comment: "")
        case "cancelled" where errorCode == "cancelled_by_user": NSLocalizedString("You cancelled it.", comment: "")
        case "cancelled" where errorCode == "morning_calls_stopped": NSLocalizedString("Not called: you stopped the morning calls.", comment: "")
        case "cancelled" where errorCode == "replaced": NSLocalizedString("Not called: a new morning call replaced it.", comment: "")
        case "cancelled": NSLocalizedString("Cancelled: your number or your consent to calls changed.", comment: "")
        case "skipped_quiet_hours": NSLocalizedString("Not called: it was quiet hours in your iPhone's time zone.", comment: "")
        case "missed": NSLocalizedString("Not called: Doddy's server couldn't place it in time.", comment: "")
        case "limit": NSLocalizedString("Not called: Doddy had already tried to call as many times as it may.", comment: "")
        case "failed" where errorCode == "not_configured":
            NSLocalizedString("Not called: Doddy's phone line wasn't set up on its server.", comment: "")
        case "failed" where errorCode == "reason_unreadable":
            NSLocalizedString("Not called: Doddy's server couldn't read what the call was about.", comment: "")
        case "failed": NSLocalizedString("Not called: the phone service turned it down.", comment: "")
        case "unknown": NSLocalizedString("Not sure: Doddy couldn't confirm whether the call was placed. It won't try again.", comment: "")
        default: NSLocalizedString("Doddy couldn't tell what happened to this call.", comment: "")
        }
    }
}

// MARK: Memory, texts and history

/// The three things that are not about one call: memories Doddy may use on a call, texts to Doddy
/// (ADR-753) and the export of your phone and text history.
struct CallsOptionsPage: View {
    @Environment(MemoryStore.self) private var store
    let model: CallsModel

    var body: some View {
        Form {
            reachOutSection
            briefSection
            if let s = model.settings {
                memorySection(s)
                textsSection(s)
                historySection
            }
            CallsMessage(model: model)
        }
        .navigationTitle("Memory, texts and history")
        .callsPage(model: model)
        // The export is a file on this iPhone; it goes when you leave the page that made it.
        .onDisappear { model.clearExport() }
    }

    @ViewBuilder
    private func memorySection(_ s: CallSettings) -> some View {
        Section {
            Toggle("Let Doddy use my memories on calls", isOn: Binding(
                get: { s.memoryCopy.enabled },
                set: { on in Task { await model.setMemoryCopy(on, records: store.memories) } }))
                .accessibilityIdentifier("calls.memoryCopy")
            if s.memoryCopy.enabled {
                StatusRow(title: "Memories kept for calls", value: "\(s.memoryCopy.count)")
                if case .failed(let error) = MemoryCopySync.shared.status {
                    Label(String(format: NSLocalizedString("Last update failed: %@", comment: ""), error), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.error)
                }
            }
        } header: {
            Text("Memory on calls")
        } footer: {
            Text("Off by default. When on, an encrypted copy of your memories is kept on the Doddy messaging server so Doddy can answer from them on a call, after your PIN. The server can read this copy in order to answer, so it is not end-to-end encrypted. What Doddy reads out is processed by ElevenLabs. Turning this off deletes the copy.")
        }
    }

    /// Doddy reaching you on his own (decision 2026-11-30-doddy-reaches-you): the two switches as the server has them,
    /// never assumed. A notification first; a text only when no notification can reach you; otherwise it waits here.
    @ViewBuilder
    private var reachOutSection: some View {
        Section {
            if let r = model.reachOut {
                Toggle("Notifications from Doddy", isOn: Binding(
                    get: { r.notifications },
                    set: { on in Task { await model.setReachOut(notifications: on) } }))
                    .accessibilityIdentifier("reachOut.notifications")
                Toggle("Texts when a notification can't reach me", isOn: Binding(
                    get: { r.texts },
                    set: { on in Task { await model.setReachOut(texts: on) } }))
                    .accessibilityIdentifier("reachOut.texts")
                if r.texts, !r.textsPossible {
                    Label("Texts also need your verified number with Texts from Doddy on.", systemImage: "info.circle")
                        .font(.footnote)
                }
            } else if let problem = model.reachOutProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.error)
                Button("Try again") { Task { await model.refresh() } }
            }
        } header: {
            Text("When Doddy reaches you")
        } footer: {
            Text("Doddy tells you himself when a task he worked on is done, a call he made has an answer, a file is ready or a price you watch drops. A notification first; a text to your own number only when a notification can't reach you, never in quiet hours and only a few a day. Neither says what the task found: that waits in the app. Turning notifications off also stops news and deal alerts.")
        }
    }

    /// The daily brief (`server/messaging/src/dailyBrief.ts`): its switch and time as the server has them, never assumed.
    /// A time in quiet hours is refused by the server and the picker goes back to what it kept.
    @ViewBuilder
    private var briefSection: some View {
        let language = NotificationLanguage.current
        Section {
            if let b = model.brief {
                Toggle(isOn: Binding(
                    get: { b.enabled },
                    set: { on in Task { await model.setBrief(enabled: on) } })) {
                    Text(verbatim: BriefWords.toggle(language))
                }
                .accessibilityIdentifier("brief.enabled")
                if b.enabled {
                    DatePicker(selection: Binding(
                        get: { Self.date(b.clock) },
                        set: { date in Task { await model.setBrief(time: Self.time(date)) } }),
                        displayedComponents: .hourAndMinute) {
                        Text(verbatim: BriefWords.time(language))
                    }
                    .accessibilityIdentifier("brief.time")
                }
                // "Less like this" given on Waiting for you, undone here for every kind at once (DOD-10: back to the
                // default, never above it).
                if !b.lessLikeThis.isEmpty {
                    LabeledContent("Kinds you asked for less of", value: "\(b.lessLikeThis.count)")
                    Button("Show these again") { Task { await model.showAllAgain() } }
                        .accessibilityIdentifier("brief.showAgain")
                }
                if let message = model.briefMessage {
                    Label { Text(verbatim: message) } icon: { Image(systemName: "info.circle") }
                        .font(.footnote)
                }
            } else if let problem = model.briefProblem {
                Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(Theme.error)
                Button("Try again") { Task { await model.refresh() } }
            }
        } footer: {
            Text(verbatim: BriefWords.footer(language))
        }
    }

    private static func date(_ clock: (hour: Int, minute: Int)) -> Date {
        Calendar.current.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: Date()) ?? Date()
    }

    private static func time(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return DailyBriefState.time(hour: parts.hour ?? 8, minute: parts.minute ?? 30)
    }

    /// Texts to Doddy (ADR-753): the switch is shown as on only once the server says so.
    @ViewBuilder
    private func textsSection(_ calls: CallSettings) -> some View {
        let t = model.textSettings ?? .off
        Section {
            if let number = t.doddyNumber ?? calls.doddyNumber {
                StatusRow(title: "Doddy's number", value: number)
            }
            if model.textSettings == nil, let problem = model.textsProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.error)
                Button("Try again") { Task { await model.refresh() } }
            }
            ForEach(t.pauses, id: \.self) { pause in
                Label(pause.localized, systemImage: "pause.circle")
                    .font(.footnote)
            }
            Toggle("Accept texts from my number", isOn: Binding(
                get: { t.inboundEnabled },
                set: { on in Task { await model.setTextsToDoddy(on) } }))
                .disabled(model.textSettings == nil || (!t.inboundEnabled && t.inboundBlocker != nil))
                .accessibilityIdentifier("texts.inbound")
            Text(TextsToDoddyConsent.text)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
            if model.textSettings != nil, !t.inboundEnabled, let blocker = t.inboundBlocker {
                Label(blocker.localized, systemImage: "info.circle")
                    .font(.footnote)
            }
        } header: {
            Text("Texts to Doddy")
        } footer: {
            Text("Off by default. Only texts from your verified number count; texts from anyone else are dropped without a reply. Each text waits here as a note, while there's room for 20 notes and up to 30 texts an hour. Doddy does not answer them, and no AI reads them. Texts aren't encrypted between phone networks.")
        }
    }

    private var historySection: some View {
        Section {
            Button("Export phone and text history") { Task { await model.exportHistory() } }
                .accessibilityIdentifier("texts.export")
            if let file = model.historyFile {
                ShareLink(item: file) { Label("Share the export", systemImage: "square.and.arrow.up") }
            }
        } header: {
            Text("Your phone and text history")
        } footer: {
            Text("A file with your calls, the status of texts between you and Doddy, and the notes waiting here. The text of messages isn't in it: Doddy's server erases it once a message is sent. Doddy's server also asks Twilio to delete its records of each call and text, a day later unless the server is set up otherwise. The file is removed from this iPhone when you leave this screen.")
        }
    }
}
