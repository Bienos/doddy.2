import DoddyCore
import SwiftUI

// "Waiting for you" (phase 3, the daily brief). What the server's gate held back instead of interrupting, per kind, from
// `GET /v1/brief`: the kind's name, how many and the reasons in fixed words, nothing of the items' words. One row per kind
// (`DailyBriefState.groups`): the server's rows per source and reason are put together, so a name never shows twice. A tap
// opens the screen where that kind lives (`WaitingPlace`). Opened from the daily brief's notification
// (ServerPushKind.brief). Every line is from `BriefWords` (DoddyCore, tested in both languages); a failed load says so and
// offers Try again.
// Each row also has "Why this?" (each reason code in fixed words, `WhyThisText`, never model text) and, when the row holds
// kinds Doddy tells on his own, one "Less like this" (`PUT /v1/brief/less-like-this`, once per reason in the row): the
// server lowers those kinds for this person so they no longer interrupt. "Show these again" on the same row, or in
// Settings, undoes it. It only ever lowers (DOD-10).
// "Why this?" on a notification (PushFeedback.swift) opens this screen with `focus`: that reason, explained at the top.

struct WaitingForYouView: View {
    /// The reason "Why this?" on a notification asked to explain; nil when opened any other way.
    var focus: ProactiveReason?
    let open: (WaitingPlace) -> Void
    @Environment(\.dismiss) private var dismiss
    private let language = NotificationLanguage.current

    private enum Phase { case loading, noServer, failed, loaded(DailyBriefState) }
    @State private var phase: Phase = .loading
    @State private var explained: Set<String> = []
    @State private var busy = false
    @State private var feedbackFailed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let focus { focusCard(focus) }
                    HStack(alignment: .top, spacing: 12) {
                        DoddySymbolTile(systemImage: "tray")
                        Text(verbatim: BriefWords.intro(language))
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .doddyCard(padding: 14)
                    content
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
                .readableColumn()
            }
            .background(Theme.canvas)
            .foregroundStyle(Theme.ink)
            .navigationTitle(BriefWords.title(language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(BriefWords.done(language)) { dismiss() } }
            }
            .refreshable { await load() }
            .task { await load() }
        }
        .accessibilityIdentifier("home.waitingForYou")
    }

    /// "Why this?" from a notification: the reason in fixed words and, for a kind Doddy tells on his own, its own
    /// "Less like this", which shows the server's answer once it is loaded.
    private func focusCard(_ reason: ProactiveReason) -> some View {
        let state = loadedState
        let lessened = state?.isLessened(reason.rawValue) == true
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: BriefWords.whyThisNotification(language))
                .font(.system(.headline, design: .rounded, weight: .bold))
            VStack(alignment: .leading, spacing: 4) {
                WhyThisText(reason: reason)
                if lessened {
                    Text("You asked for less like this, so these no longer interrupt you.")
                }
            }
            .font(.footnote)
            .foregroundStyle(Theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            if reason.canLessen, state != nil {
                Button(lessened ? "Show these again" : "Less like this") {
                    Task { await setLessLikeThis([reason], on: !lessened) }
                }
                .buttonStyle(DoddyOutlineButtonStyle())
                .disabled(busy)
                .accessibilityIdentifier("waitingForYou.focus.lessLikeThis")
            }
        }
        .doddyCard(padding: 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("waitingForYou.focus")
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text(verbatim: BriefWords.loading(language)).font(.subheadline).foregroundStyle(Theme.secondaryText)
            }
            .accessibilityElement(children: .combine)
        case .noServer:
            Text(verbatim: BriefWords.noServer(language)).font(.subheadline).foregroundStyle(Theme.secondaryText)
        case .failed:
            VStack(alignment: .leading, spacing: 10) {
                Label { Text(verbatim: BriefWords.loadFailed(language)) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(Theme.error)
                Button(BriefWords.tryAgain(language)) { Task { await load() } }
                    .buttonStyle(DoddyOutlineButtonStyle())
            }
            .doddyCard(padding: 14)
            .accessibilityIdentifier("waitingForYou.loadProblem")
        case .loaded(let state) where state.waiting.isEmpty:
            Text(verbatim: BriefWords.empty(language))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("waitingForYou.empty")
        case .loaded(let state):
            if feedbackFailed {
                Label("Couldn't save that. Nothing changed.", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Theme.error)
                    .accessibilityIdentifier("waitingForYou.feedbackProblem")
            }
            ForEach(Array(state.groups.enumerated()), id: \.element.id) { index, group in
                row(group, in: state).arrivesInOrder(index)
            }
        }
    }

    private func row(_ group: WaitingGroup, in state: DailyBriefState) -> some View {
        let shown = explained.contains(group.id)
        let lessened = state.isLessened(group)
        let change = state.lessLikeThisChanges(for: group)
        return VStack(alignment: .leading, spacing: 10) {
            Button { open(group.place) } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: BriefWords.kind(group.kind, language))
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(Theme.ink)
                        Text(verbatim: BriefWords.groupLine(group, language))
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondaryText)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(DoddyTapStyle())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("waitingForYou.row")

            if shown {
                VStack(alignment: .leading, spacing: 4) {
                    // Each reason in the row once, in fixed words; a code this build doesn't know reads generically.
                    if group.reasons.isEmpty {
                        WhyThisText(reason: nil)
                    } else {
                        ForEach(group.reasons, id: \.self) { WhyThisText(reason: $0) }
                    }
                    Text("It wasn't urgent, so it waited here for your daily brief instead of a notification.")
                    if lessened {
                        Text("You asked for less like this, so these no longer interrupt you.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("waitingForYou.why")
            }

            HStack(spacing: 8) {
                Button(shown ? "Hide why" : "Why this?") {
                    if shown { explained.remove(group.id) } else { explained.insert(group.id) }
                }
                .buttonStyle(DoddyOutlineButtonStyle())
                .accessibilityIdentifier("waitingForYou.whyButton")
                // One per kind: it lowers every reason in the row Doddy tells on his own, or brings them all back.
                if !change.reasons.isEmpty {
                    Button(lessened ? "Show these again" : "Less like this") {
                        Task { await setLessLikeThis(change.reasons, on: change.on) }
                    }
                    .buttonStyle(DoddyOutlineButtonStyle())
                    .disabled(busy)
                    .accessibilityIdentifier("waitingForYou.lessLikeThis")
                }
                Spacer(minLength: 0)
            }
        }
        .doddyCard(padding: 14)
        .accessibilityElement(children: .contain)
    }

    private var loadedState: DailyBriefState? {
        if case .loaded(let state) = phase { return state }
        return nil
    }

    private func load() async {
        guard let client = ServerConfig.client() else { phase = .noServer; return }
        do {
            phase = .loaded(try await client.dailyBrief())
        } catch {
            phase = .failed
        }
    }

    /// The screen shows what the server kept after each answer; a failure stops there, says so, and reads the list again
    /// so the rows show what the server really has (a row may then be half lowered, and its button finishes the rest).
    private func setLessLikeThis(_ reasons: [ProactiveReason], on: Bool) async {
        guard let client = ServerConfig.client() else { return }
        busy = true
        defer { busy = false }
        for reason in reasons {
            do {
                phase = .loaded(try await client.setLessLikeThis(reason, on: on))
            } catch {
                feedbackFailed = true
                if let fresh = try? await client.dailyBrief() { phase = .loaded(fresh) }
                return
            }
        }
        feedbackFailed = false
    }
}

/// "Why this?": the gate's reason code in fixed words (`ProactiveReason`, DoddyCore). Never model text.
struct WhyThisText: View {
    let reason: ProactiveReason?

    var body: some View {
        switch reason {
        case .priceBelowLimit: Text("A price you watch dropped below the limit you set.")
        case .watchStopped: Text("A price watch you set up stopped checking.")
        case .fareBelowLimit: Text("A flight you watch is within your price limit.")
        case .fareBelowTypical: Text("A flight you watch is cheaper than usual for that route.")
        case .dealFound: Text("A leaflet offer matched something you watch.")
        case .storyOnTopic: Text("A story matched a topic on your radar.")
        case .taskDone, .taskFailed: Text("A task you gave Doddy finished.")
        case .itemReady, .itemNeedsLook, .itemFailed: Text("Something you asked Doddy to make is ready.")
        case .callAnswered: Text("A call Doddy made for you has an answer.")
        case .fileReady, .fileFailed: Text("A file you asked for is ready.")
        case .radarSummary: Text("Your radar's daily summary, at the time you chose.")
        case nil: Text("Something you asked Doddy to keep an eye on changed.")
        }
    }
}
