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
    /// The load that waits for the source to allow a request.
    @State private var waitTask: Task<Void, Never>?

    private var center: RadioNowPlayingCenter { RadioNowPlayingCenter.shared }

    private var currentDelay: Int? { center.source(for: channelID)?.source.delaySeconds }

    private func open() {
        guard openedAt == nil else { return }
        openedAt = Date()
        lag = center.currentLag()
        debugLog("[RADIO-META] delay sheet opened (lag \(Int(lag))s)")
        Task { await load() }
    }

    /// Refresh: a pending wait gives way to a load now. Never called from
    /// the wait itself, which would cancel the request it is about to send.
    private func reload() {
        waitTask?.cancel()
        waitTask = nil
        Task { await load() }
    }

    private func load() async {
        loading = true
        failure = nil
        let r = await center.engine.history(for: channelID)
        refreshAt = center.engine.historyRefreshAvailableAt(for: channelID)
        switch r {
        case .success(let t):
            loading = false
            tracks = t
        case .failure(.waiting(let until)):
            // The source's backoff, Retry-After, or min_poll_seconds: ask
            // again by itself once it allows (section 4.5).
            refreshAt = until
            let wait = max(until.timeIntervalSinceNow, 0) + 0.1
            waitTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                guard !Task.isCancelled else { return }
                waitTask = nil
                await load()
            }
        case .failure(.stopped(let stop)):
            loading = false
            failure = stop == .refused ? RadioMetadataCopy.refusedToken : RadioMetadataCopy.badRequest
        case .failure(.noMatch):
            loading = false
            failure = RadioMetadataCopy.noTracks
        case .failure(.failed(let f)):
            loading = false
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
            Button(RadioMetadataCopy.refresh) { reload() }
                .disabled(loading || setLine != nil || ctx.date < refreshAt)
        }
    }

    var body: some View {
        content
            .onAppear(perform: open)
            .onDisappear { waitTask?.cancel() }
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
