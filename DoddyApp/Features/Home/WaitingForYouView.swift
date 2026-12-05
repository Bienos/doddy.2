import DoddyCore
import SwiftUI

// "Waiting for you" (phase 3, the daily brief). What the server's gate held back instead of interrupting, per kind, from
// `GET /v1/brief`: the kind's name and how many, nothing of the items' words. A tap opens the screen where that kind lives
// (`WaitingPlace`). Opened from the daily brief's notification (ServerPushKind.brief). Every line is from `BriefWords`
// (DoddyCore, tested in both languages); a failed load says so and offers Try again.
// Each row also has "Why this?" (the reason code in fixed words, `WhyThisText`, never model text) and, for kinds Doddy
// tells on his own, "Less like this" (`PUT /v1/brief/less-like-this`): the server lowers that kind for this person so it
// no longer interrupts. "Show these again" on the same row, or in Settings, undoes it. It only ever lowers (DOD-10).

struct WaitingForYouView: View {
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
            ForEach(Array(state.waiting.enumerated()), id: \.element.id) { index, item in
                row(item, lessened: state.isLessened(item.reason)).arrivesInOrder(index)
            }
        }
    }

    private func row(_ item: WaitingItem, lessened: Bool) -> some View {
        let shown = explained.contains(item.id)
        return VStack(alignment: .leading, spacing: 10) {
            Button { open(item.place) } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: BriefWords.kind(item.source, language))
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .foregroundStyle(Theme.ink)
                        Text(verbatim: BriefWords.count(item.count, language))
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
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
                    WhyThisText(reason: item.why)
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
                    if shown { explained.remove(item.id) } else { explained.insert(item.id) }
                }
                .buttonStyle(DoddyOutlineButtonStyle())
                .accessibilityIdentifier("waitingForYou.whyButton")
                if let why = item.why, why.canLessen {
                    Button(lessened ? "Show these again" : "Less like this") {
                        Task { await setLessLikeThis(why, on: !lessened) }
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

    private func load() async {
        guard let client = ServerConfig.client() else { phase = .noServer; return }
        do {
            phase = .loaded(try await client.dailyBrief())
        } catch {
            phase = .failed
        }
    }

    /// The screen shows what the server kept; a failure leaves the rows as they were and says so.
    private func setLessLikeThis(_ reason: ProactiveReason, on: Bool) async {
        guard let client = ServerConfig.client() else { return }
        busy = true
        defer { busy = false }
        do {
            phase = .loaded(try await client.setLessLikeThis(reason, on: on))
            feedbackFailed = false
        } catch {
            feedbackFailed = true
        }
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
