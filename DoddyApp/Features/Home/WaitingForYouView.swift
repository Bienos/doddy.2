import DoddyCore
import SwiftUI

// "Waiting for you" (phase 3, the daily brief). What the server's gate held back instead of interrupting, per kind, from
// `GET /v1/brief`: the kind's name and how many, nothing of the items' words. A tap opens the screen where that kind lives
// (`WaitingPlace`). Opened from the daily brief's notification (ServerPushKind.brief). Every line is from `BriefWords`
// (DoddyCore, tested in both languages); a failed load says so and offers Try again.

struct WaitingForYouView: View {
    let open: (WaitingPlace) -> Void
    @Environment(\.dismiss) private var dismiss
    private let language = NotificationLanguage.current

    private enum Phase { case loading, noServer, failed, loaded([WaitingItem]) }
    @State private var phase: Phase = .loading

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
        case .loaded(let items) where items.isEmpty:
            Text(verbatim: BriefWords.empty(language))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("waitingForYou.empty")
        case .loaded(let items):
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item).arrivesInOrder(index)
            }
        }
    }

    private func row(_ item: WaitingItem) -> some View {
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
            .doddyCard(padding: 14)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(DoddyTapStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("waitingForYou.row")
    }

    private func load() async {
        guard let client = ServerConfig.client() else { phase = .noServer; return }
        do {
            phase = .loaded(try await client.dailyBrief().waiting)
        } catch {
            phase = .failed
        }
    }
}
