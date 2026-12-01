import DoddyCore
import SwiftUI

// Fare watches (owner, 1 Dec 2026). The notification about a deal is discreet (no route, dates or price on the lock
// screen), so this sheet is where the person sees them: one card per watch from `GET /v1/fare-watches` (route, departure
// window, limit, last check, the newest deal with Kiwi.com's price and the time of that check, and a button that opens
// Kiwi.com's page in Safari, as the flight cards on Trips do), and "Stop watching" after a confirmation. Every line is
// from `FareWatchWords` (DoddyCore, tested in both languages) and every fact is what the server last said. Nothing is
// booked here. Reached from Trips (its row shows once the server has said fare watches are on) and from a tap on a deal's
// notification (ServerPushKind.fareWatch). Cards arrive once (`arrivesInOrder`); under Reduce Motion nothing moves.

// MARK: The row on Trips

/// "Fare watches" on Trips: shown only while the server keeps them on.
struct FareWatchesRow: View {
    let action: () -> Void
    private let language = NotificationLanguage.current

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                DoddySymbolTile(systemImage: "airplane.circle")
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: FareWatchWords.title(language))
                        .font(.system(.headline, design: .rounded, weight: .bold))
                        .foregroundStyle(Theme.ink)
                    Text(verbatim: FareWatchWords.rowSubtitle(language))
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
            }
            .doddyCard(padding: 14)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(DoddyTapStyle())
        .accessibilityIdentifier("trips.fareWatches.row")
    }
}

// MARK: The screen

struct FareWatchesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private let model = FareWatchesModel.shared
    private let language = NotificationLanguage.current
    @State private var confirmStop = false
    @State private var toStop: FareWatch?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    introCard
                    if let problem = model.state.loadProblem {
                        Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .foregroundStyle(Theme.error)
                            .doddyCard(padding: 14)
                            .accessibilityIdentifier("fareWatches.loadProblem")
                    }
                    if let message = model.state.message {
                        Label { Text(verbatim: message) } icon: { Image(systemName: "info.circle") }
                            .foregroundStyle(Theme.ink)
                            .doddyCard(padding: 14)
                            .accessibilityIdentifier("fareWatches.message")
                    }
                    watches
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
                .readableColumn()
            }
            .background(Theme.canvas)
            .foregroundStyle(Theme.ink)
            .navigationTitle(FareWatchWords.title(language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(FareWatchWords.done(language)) { dismiss() } }
            }
            .confirmationDialog(FareWatchWords.stopAsk(language), isPresented: $confirmStop, titleVisibility: .visible, presenting: toStop) { watch in
                Button(FareWatchWords.stopConfirm(language), role: .destructive) {
                    Task { await model.stop(watch) }
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.refresh() }
        }
        .accessibilityIdentifier("trips.fareWatches")
    }

    private var introCard: some View {
        HStack(alignment: .top, spacing: 12) {
            DoddySymbolTile(systemImage: "airplane.circle")
            Text(verbatim: FareWatchWords.intro(language))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .doddyCard(padding: 14)
    }

    @ViewBuilder private var watches: some View {
        switch model.state.phase {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text(verbatim: FareWatchWords.loading(language)).font(.subheadline).foregroundStyle(Theme.secondaryText)
            }
            .accessibilityElement(children: .combine)
        case .off:
            Text(verbatim: FareWatchWords.off(language))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("fareWatches.off")
        case .noServer:
            Text(verbatim: FareWatchWords.noServer(language))
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("fareWatches.noServer")
        case .loaded:
            if model.state.isEmpty {
                Text(verbatim: FareWatchWords.empty(language))
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("fareWatches.empty")
            } else {
                ForEach(Array(model.state.watches.enumerated()), id: \.element.id) { index, watch in
                    FareWatchCard(watch: watch, language: language, busy: model.state.busy.contains(watch.id),
                                  open: { url in openURL(url) }) {
                        toStop = watch
                        confirmStop = true
                    }
                    .arrivesInOrder(index)
                }
            }
        }
    }
}

// MARK: One watch

private struct FareWatchCard: View {
    let watch: FareWatch
    let language: NotificationLanguage
    let busy: Bool
    let open: (URL) -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: watch.route)
                .font(.system(.title3, design: .rounded, weight: .bold))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: FareWatchWords.windowLine(watch, language)).font(.subheadline)
            Text(verbatim: FareWatchWords.tripLine(watch, language)).font(.footnote).foregroundStyle(Theme.secondaryText)
            DoddyTag(text: FareWatchWords.limitLine(watch, language), systemImage: "tag")
            checkedLine
            if let lowest = FareWatchWords.lowestLine(watch, language) {
                Text(verbatim: lowest).font(.footnote).foregroundStyle(Theme.secondaryText)
            }
            if let failed = FareWatchWords.failedChecksLine(watch, language) {
                Label { Text(verbatim: failed) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
            if let deal = watch.latestDeal {
                dealBox(deal)
            } else {
                Text(verbatim: FareWatchWords.noDeal(language)).font(.footnote).foregroundStyle(Theme.secondaryText)
            }
            HStack {
                Spacer(minLength: 0)
                Button(role: .destructive, action: onStop) {
                    Label { Text(verbatim: FareWatchWords.stop(language)) } icon: { Image(systemName: "bell.slash") }
                }
                .buttonStyle(DoddyOutlineButtonStyle())
                .disabled(busy)
                .accessibilityIdentifier("fareWatches.stop")
            }
        }
        .doddyCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fareWatches.card")
    }

    @ViewBuilder private var checkedLine: some View {
        if let raw = watch.lastCheckedAt, let date = ServerDates.parse(raw) {
            Text(verbatim: "\(FareWatchWords.checkedLabel(language)): \(DateText.full(date))")
                .font(.footnote).foregroundStyle(Theme.secondaryText)
        } else {
            Text(verbatim: FareWatchWords.neverChecked(language)).font(.footnote).foregroundStyle(Theme.secondaryText)
        }
    }

    private func dealBox(_ deal: FareDeal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                DoddyTag(text: FareWatchWords.dealTitle(language), systemImage: "bell.fill", strong: true)
                Text(verbatim: FareWatchWords.price(deal, language))
                    .font(.system(.title2, design: .rounded, weight: .heavy))
                    .foregroundStyle(Theme.ink)
            }
            .accessibilityElement(children: .combine)
            Text(verbatim: FareWatchWords.whyLine(deal, language)).font(.footnote).foregroundStyle(Theme.secondaryText)
            Text(verbatim: FareWatchWords.outboundLine(deal, language)).font(.footnote)
            if let back = FareWatchWords.returnLine(deal, language) {
                Text(verbatim: back).font(.footnote)
            }
            if let airlines = FareWatchWords.airlinesLine(deal) {
                Text(verbatim: airlines).font(.footnote).foregroundStyle(Theme.secondaryText)
            }
            if let checked = ServerDates.parse(deal.checkedAt) {
                Text(verbatim: "\(FareWatchWords.dealCheckedLabel(language)): \(DateText.full(checked))")
                    .font(.footnote).foregroundStyle(Theme.secondaryText)
            }
            Label { Text(verbatim: FareWatchWords.sourceNote(language)).fixedSize(horizontal: false, vertical: true) } icon: {
                Image(systemName: "info.circle")
            }
            .font(.footnote)
            .foregroundStyle(Theme.secondaryText)
            // Only Kiwi.com's own https page; any other stored address shows no button (FareDeal.kiwiURL).
            if let url = deal.kiwiURL {
                Button { open(url) } label: {
                    Label { Text(verbatim: FareWatchWords.openKiwi(language)) } icon: { Image(systemName: "arrow.up.right") }
                }
                .buttonStyle(DoddyInkButtonStyle())
                .accessibilityIdentifier("fareWatches.openKiwi")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
