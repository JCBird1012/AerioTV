//  RadioDelayByEarView.swift
//  Aerio
//
//  "Which Song Just Started?" (docs/RadioMetadataSource.md section 5.1):
//  opened while a matched radio channel plays, it records the time and the
//  player's lag at once, lists the songs the channel's source holds, and
//  sets that source's Delay from the one the user heard start. Waiting for
//  a late source to list the song, and refreshing, never changes the
//  result: the time was recorded when the sheet opened.

import SwiftUI

struct RadioDelayByEarView: View {
    let channelID: String
    let channelName: String

    @Environment(\.dismiss) private var dismiss
    @State private var openedAt: Date?
    @State private var lag: TimeInterval = 0
    @State private var tracks: [RadioTrack] = []
    @State private var loading = true
    @State private var failure: String?
    @State private var refreshAt = Date.distantPast
    @State private var setLine: String?
    @State private var refreshID = 0

    private var center: RadioNowPlayingCenter { RadioNowPlayingCenter.shared }

    private var currentDelay: Int? { center.source(for: channelID)?.source.delaySeconds }

    private func open() {
        guard openedAt == nil else { return }
        openedAt = Date()
        lag = center.currentLag()
        debugLog("[RADIO-META] delay sheet opened (lag \(Int(lag))s)")
    }

    private func load() async {
        open()
        loading = true
        failure = nil
        let r = await center.engine.historyWhenReady(for: channelID) { until in
            let wait = min(max(until.timeIntervalSinceNow, 0), RadioMetadataRules.maxRetryAfter)
            try await Task.sleep(for: .seconds(wait))
        }
        guard !Task.isCancelled else { return }
        refreshAt = center.engine.historyRefreshAvailableAt(for: channelID)
        loading = false
        switch r {
        case .success(let t):
            tracks = t
        case .failure(.waiting(let until)):
            refreshAt = until
        case .failure(.stopped(let stop)):
            failure = stop == .refused ? RadioMetadataCopy.refusedToken : RadioMetadataCopy.badRequest
        case .failure(.noMatch):
            failure = RadioMetadataCopy.noTracks
        case .failure(.failed(let f)):
            let url = center.source(for: channelID).flatMap { RadioMetadataSettingsModel.url($0.source.url) }
            failure = RadioMetadataVerdictLine.line(for: f, url: url)
        }
    }

    private func pick(_ t: RadioTrack) {
        guard let openedAt, let src = center.source(for: channelID) else { return }
        let d = RadioMetadataRules.delayByEar(openedAt: openedAt, startedAt: t.startedAt, lag: lag)
        RadioMetadataStore.setDelay(d, sourceID: src.source.id, playlistID: src.playlistID)
        debugLog("[RADIO-META] delay set by ear: \(d)s")
        setLine = RadioMetadataCopy.delaySet(d)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { dismiss() }
    }

    private func trackRow(_ t: RadioTrack) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title)
                    .scaledFont(.bodyMedium.weight(.semibold))
                    .lineLimit(1)
                if let second = t.artist ?? t.subtitle {
                    Text(second)
                        .scaledFont(.labelSmall)
                        .foregroundColor(Color.contrastText(.textSecondary))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(t.startedAt, style: .time)
                .scaledFont(.labelSmall.monospacedDigit())
                .foregroundColor(Color.contrastText(.textTertiary))
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusBlock: some View {
        if let setLine {
            Label(setLine, systemImage: "checkmark.circle.fill")
                .foregroundColor(.statusOnline)
        } else if loading {
            Text(RadioMetadataCopy.loading).settingsFooterStyle()
        } else if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.statusWarning)
        } else if tracks.isEmpty {
            Text(RadioMetadataCopy.noTracks).settingsFooterStyle()
        }
    }

    /// Refresh, no sooner than `min_poll_seconds` after the last request.
    private var refreshButton: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Button(RadioMetadataCopy.refresh) { refreshID += 1 }
                .disabled(loading || setLine != nil || ctx.date < refreshAt)
        }
    }

    var body: some View {
        // Dismissing cancels the wait or HTTP request and releases the slot.
        content.task(id: refreshID) { await load() }
    }

    #if os(tvOS)
    private var content: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(RadioMetadataCopy.whichSongStarted)
                        .scaledFont(.system(size: 38, weight: .bold))
                    Text("\(channelName). \(RadioMetadataCopy.whichSongIntro)")
                        .settingsFooterStyle()
                    if let d = currentDelay {
                        Text(RadioMetadataCopy.currentDelay(d)).settingsFooterStyle()
                    }
                    statusBlock
                    ForEach(Array(tracks.enumerated()), id: \.offset) { _, t in
                        Button { pick(t) } label: {
                            trackRow(t)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 12)
                        }
                        .disabled(setLine != nil)
                    }
                    Text(RadioMetadataCopy.notListedYet).settingsFooterStyle()
                    HStack(spacing: 24) {
                        refreshButton
                        Button(RadioMetadataCopy.done) { dismiss() }
                    }
                }
                .padding(60)
            }
        }
    }
    #else
    private var content: some View {
        NavigationStack {
            List {
                Section {
                    statusBlock
                    ForEach(Array(tracks.enumerated()), id: \.offset) { _, t in
                        Button { pick(t) } label: { trackRow(t) }
                            .buttonStyle(.plain)
                            .disabled(setLine != nil)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(RadioMetadataCopy.whichSongIntro)
                        if let d = currentDelay { Text(RadioMetadataCopy.currentDelay(d)) }
                    }
                    .settingsFooterStyle()
                    .textCase(nil)
                } footer: {
                    Text(RadioMetadataCopy.notListedYet).settingsFooterStyle()
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(channelName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(RadioMetadataCopy.done) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { refreshButton }
            }
        }
        .presentationDetents([.medium, .large])
    }
    #endif
}
