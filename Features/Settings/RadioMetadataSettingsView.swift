//  RadioMetadataSettingsView.swift
//  Aerio
//
//  Settings > playlist > Radio Metadata (docs/RadioMetadataSource.md
//  section 5.1): the playlist's ordered sources (Service URL, Token,
//  Delay), Minimum Refresh, Live Updates, and Test. Every change is stored
//  at once, like the catch-up time offset; a source's URL and token are
//  saved with Save, which then reports what the service answered
//  (section 4.1).

import Combine
import SwiftUI

@MainActor
final class RadioMetadataSettingsModel: ObservableObject {
    let playlistID: UUID
    @Published private(set) var settings: RadioMetadataSettings
    /// Test results by source key.
    @Published private(set) var testLines: [String: (text: String, ok: Bool)] = [:]
    @Published private(set) var isTesting = false
    @Published private(set) var testedInactive = false
    private var bag: Set<AnyCancellable> = []

    init(playlistID: UUID) {
        self.playlistID = playlistID
        settings = RadioMetadataStore.settings(for: playlistID)
        NotificationCenter.default.publisher(for: .radioMetadataSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &bag)
        RadioNowPlayingCenter.shared.$revision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
    }

    private func reload() {
        let s = RadioMetadataStore.settings(for: playlistID)
        if s != settings {
            testLines = [:]
            settings = s
        }
    }

    private func store(_ s: RadioMetadataSettings) {
        testLines = [:]
        settings = s
        RadioMetadataStore.save(s, for: playlistID, origin: .user)
    }

    var isActivePlaylist: Bool { RadioNowPlayingCenter.shared.loadedPlaylistID == playlistID }

    func source(_ id: String?) -> RadioMetadataSource? {
        guard let id else { return nil }
        return settings.sources.first { $0.key == id.lowercased() }
    }

    /// Live failures and recoveries take precedence over a past Test.
    func statusLine(for s: RadioMetadataSource) -> (text: String, ok: Bool)? {
        guard RadioNowPlayingCenter.shared.activePlaylistID == playlistID,
              let report = RadioNowPlayingCenter.shared.engine.report(sourceKey: s.key),
              let text = RadioMetadataVerdictLine.line(for: report, url: Self.url(s.url)) else { return testLines[s.key] }
        return (text, report.stopped == nil && report.lastFailure == nil)
    }

    func report(for s: RadioMetadataSource) -> RadioMetadataSourceReport? {
        guard RadioNowPlayingCenter.shared.activePlaylistID == playlistID else { return nil }
        return RadioNowPlayingCenter.shared.engine.report(sourceKey: s.key)
    }

    static func url(_ raw: String) -> URL? {
        if case .success(let u) = RadioMetadataURL.validate(raw) { return u }
        return nil
    }

    func setMinRefresh(_ v: Int) {
        var s = settings
        s.minRefreshSeconds = v
        store(s)
    }

    func setLiveUpdates(_ v: Bool) {
        var s = settings
        s.liveUpdates = v
        store(s)
    }

    func move(_ id: String, by delta: Int) {
        var s = settings
        guard let i = s.sources.firstIndex(where: { $0.key == id.lowercased() }) else { return }
        let j = i + delta
        guard s.sources.indices.contains(j) else { return }
        s.sources.swapAt(i, j)
        store(s)
    }

    func remove(_ id: String) {
        var s = settings
        s.sources.removeAll { $0.key == id.lowercased() }
        testLines[id.lowercased()] = nil
        store(s)
    }

    func setDelay(_ seconds: Int, for id: String) {
        RadioMetadataStore.setDelay(seconds, sourceID: id, playlistID: playlistID)
        reload()
    }

    /// Adds a source at the end, or updates one. Returns its id.
    @discardableResult
    func upsert(id: String?, url: URL, token: String?, delay: Int) -> String {
        var s = settings
        let sid: String
        if let id, let i = s.sources.firstIndex(where: { $0.key == id.lowercased() }) {
            s.sources[i].url = url.absoluteString
            s.sources[i].delaySeconds = RadioMetadataSettings.clampDelay(delay)
            sid = s.sources[i].id
        } else {
            let new = RadioMetadataSource(url: url.absoluteString, delaySeconds: delay)
            s.sources.append(new)
            sid = new.id
        }
        if let token { RadioMetadataStore.setToken(token, for: sid, url: url) }
        store(s)
        return sid
    }

    /// Section 5.1: `GET /v1` against every source, then a full resolve
    /// pass (the active playlist only: its channels are the loaded ones).
    func runTest() async {
        guard !isTesting else { return }
        isTesting = true
        defer { isTesting = false }
        testLines = [:]
        let center = RadioNowPlayingCenter.shared
        if center.activePlaylistID == playlistID {
            testedInactive = false
            for r in await center.engine.runTest() {
                let url = settings.sources.first { $0.key == r.key }.flatMap { Self.url($0.url) }
                let text = RadioMetadataVerdictLine.line(for: r, url: url) ?? RadioMetadataCopy.unavailable
                testLines[r.key] = (text, r.stopped == nil && r.lastFailure == nil)
            }
            return
        }
        testedInactive = true
        for s in settings.sources {
            guard let url = Self.url(s.url) else { continue }
            switch await center.probe(url: url, token: RadioMetadataStore.token(for: s.id, url: url)) {
            case .success(let info): testLines[s.key] = (RadioMetadataCopy.serviceLine(info), true)
            case .failure(let f): testLines[s.key] = (RadioMetadataVerdictLine.line(for: f, url: url), false)
            }
        }
    }
}

// MARK: - Entry row

/// The row on the playlist detail page.
struct RadioMetadataSettingsRow: View {
    let server: ServerConnection
    @State private var sourceCount = 0

    var body: some View {
        SettingsRow(icon: "music.note.list", iconColor: .accentPrimary, title: RadioMetadataCopy.pageTitle,
                    subtitle: sourceCount == 0 ? RadioMetadataCopy.rowSubtitleOff : RadioMetadataCopy.rowSubtitle(sources: sourceCount))
            .onAppear { sourceCount = RadioMetadataStore.settings(for: server.id).sources.count }
            .onReceive(NotificationCenter.default.publisher(for: .radioMetadataSettingsDidChange)) { _ in
                sourceCount = RadioMetadataStore.settings(for: server.id).sources.count
            }
    }
}

// MARK: - Page

struct RadioMetadataSettingsView: View {
    @StateObject private var model: RadioMetadataSettingsModel

    init(server: ServerConnection) {
        _model = StateObject(wrappedValue: RadioMetadataSettingsModel(playlistID: server.id))
    }

    private var minRefreshBinding: Binding<Int> {
        Binding(get: { model.settings.minRefreshSeconds }, set: { model.setMinRefresh($0) })
    }

    private var liveBinding: Binding<Bool> {
        Binding(get: { model.settings.liveUpdates }, set: { model.setLiveUpdates($0) })
    }

    private var refreshChoices: [SettingsChoice<Int>] {
        RadioMetadataSettings.minRefreshChoices.map { SettingsChoice($0, "\($0) seconds") }
    }

    private func sourceTitle(_ s: RadioMetadataSource) -> String {
        guard let u = RadioMetadataSettingsModel.url(s.url), let host = u.host else { return s.url }
        return u.port.map { "\(host):\($0)" } ?? host
    }

    private func sourceSubtitle(_ s: RadioMetadataSource) -> String {
        var parts = ["\(RadioMetadataCopy.delay): \(RadioMetadataCopy.delayValue(s.delaySeconds))"]
        if let line = model.statusLine(for: s) { parts.append(line.text) }
        return parts.joined(separator: "\n")
    }

    var body: some View {
        #if os(tvOS)
        tvBody
        #else
        iosBody
        #endif
    }

    // MARK: iOS

    #if !os(tvOS)
    private var iosBody: some View {
        List {
            Section {
                ForEach(Array(model.settings.sources.enumerated()), id: \.element.id) { i, s in
                    NavigationLink {
                        RadioMetadataSourceEditor(model: model, sourceID: s.id)
                    } label: {
                        SettingsRow(icon: "\(i + 1).circle", iconColor: .accentPrimary, title: sourceTitle(s),
                                    subtitle: sourceSubtitle(s))
                    }
                    .listRowBackground(Color.cardBackground)
                }
                .onDelete { offsets in
                    for i in offsets { model.remove(model.settings.sources[i].id) }
                }
                NavigationLink {
                    RadioMetadataSourceEditor(model: model, sourceID: nil)
                } label: {
                    SettingsRow(icon: "plus.circle", iconColor: .accentPrimary, title: RadioMetadataCopy.addSource)
                }
                .listRowBackground(Color.cardBackground)
            } header: {
                VStack(alignment: .leading, spacing: 12) {
                    Text(RadioMetadataCopy.intro)
                        .settingsFooterStyle()
                        .textCase(nil)
                    Text(RadioMetadataCopy.sourcesHeader).sectionHeaderStyle()
                }
            } footer: {
                Text(RadioMetadataCopy.sourcesFooter).settingsFooterStyle()
            }

            if model.settings.isOn {
                Section {
                    SettingsChoicePicker(RadioMetadataCopy.minimumRefresh, options: refreshChoices,
                                         selection: minRefreshBinding, footer: RadioMetadataCopy.minimumRefreshFooter)
                        .listRowBackground(Color.cardBackground)
                    Toggle(isOn: liveBinding) {
                        Text(RadioMetadataCopy.liveUpdates).scaledFont(.bodyMedium)
                    }
                    .tint(.accentPrimary)
                    .listRowBackground(Color.cardBackground)
                } header: {
                    Text(RadioMetadataCopy.refreshHeader).sectionHeaderStyle()
                } footer: {
                    Text(RadioMetadataCopy.liveUpdatesFooter).settingsFooterStyle()
                }

                Section {
                    Button {
                        Task { await model.runTest() }
                    } label: {
                        SettingsRow(icon: "checkmark.seal", iconColor: .accentPrimary,
                                    title: model.isTesting ? RadioMetadataCopy.testing : RadioMetadataCopy.test,
                                    isBusy: model.isTesting)
                    }
                    .disabled(model.isTesting)
                    .listRowBackground(Color.cardBackground)
                } footer: {
                    if model.testedInactive && !model.isTesting {
                        Text(RadioMetadataCopy.testFooterInactive).settingsFooterStyle()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .settingsPhoneTabBarChrome()
        .background(Color.appBackground)
        .navigationTitle(RadioMetadataCopy.pageTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
    #endif

    // MARK: tvOS

    #if os(tvOS)
    private var tvBody: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            TVSettingsPane(title: RadioMetadataCopy.pageTitle) {
                Text(RadioMetadataCopy.intro)
                    .settingsFooterStyle()
                    .padding(.horizontal, 20)
                    .fixedSize(horizontal: false, vertical: true)
                SettingsSection(RadioMetadataCopy.sourcesHeader, style: .plain) {
                    ForEach(Array(model.settings.sources.enumerated()), id: \.element.id) { i, s in
                        TVSettingsNavRow(destination: RadioMetadataSourceEditor(model: model, sourceID: s.id)
                                            .trackedAsClassicSettingsChild(RadioMetadataCopy.editSource),
                                         logTitle: RadioMetadataCopy.editSource) {
                            SettingsRow(icon: "\(i + 1).circle", iconColor: .accentPrimary, title: sourceTitle(s),
                                        subtitle: sourceSubtitle(s))
                        }
                    }
                    TVSettingsNavRow(destination: RadioMetadataSourceEditor(model: model, sourceID: nil)
                                        .trackedAsClassicSettingsChild(RadioMetadataCopy.addSource),
                                     logTitle: RadioMetadataCopy.addSource) {
                        SettingsRow(icon: "plus.circle", iconColor: .accentPrimary, title: RadioMetadataCopy.addSource)
                    }
                    Text(RadioMetadataCopy.sourcesFooter)
                        .settingsFooterStyle()
                        .padding(.horizontal, 20)
                }
                if model.settings.isOn {
                    SettingsSection(RadioMetadataCopy.refreshHeader, style: .plain) {
                        SettingsChoicePicker(RadioMetadataCopy.minimumRefresh, options: refreshChoices,
                                             selection: minRefreshBinding, footer: RadioMetadataCopy.minimumRefreshFooter)
                        TVSettingsToggleRow(icon: "dot.radiowaves.left.and.right", iconColor: .accentPrimary,
                                            title: RadioMetadataCopy.liveUpdates, subtitle: "",
                                            isOn: liveBinding, onChange: { _ in })
                        Text(RadioMetadataCopy.liveUpdatesFooter)
                            .settingsFooterStyle()
                            .padding(.horizontal, 20)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SettingsSection(RadioMetadataCopy.test, style: .plain) {
                        TVSettingsTileActionRow(icon: "checkmark.seal",
                                                title: model.isTesting ? RadioMetadataCopy.testing : RadioMetadataCopy.test,
                                                titleColor: .accentPrimary, isBusy: model.isTesting) {
                            Task { await model.runTest() }
                        }
                        .disabled(model.isTesting)
                        if model.testedInactive && !model.isTesting {
                            Text(RadioMetadataCopy.testFooterInactive)
                                .settingsFooterStyle()
                                .padding(.horizontal, 20)
                        }
                    }
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
    #endif
}

// MARK: - One source

struct RadioMetadataSourceEditor: View {
    @ObservedObject var model: RadioMetadataSettingsModel
    /// Nil: a new source, added at the end on Save.
    let sourceID: String?

    @State private var url = ""
    @State private var savedToken = ""
    @State private var savedOrigin: String?
    @State private var typedToken: String?
    @State private var delay = 0
    @State private var savedID: String?
    @State private var saving = false
    @State private var result: (text: String, ok: Bool)?
    @State private var probedInfo: RadioMetadataServiceInfo?
    @State private var loaded = false
    @State private var confirmRemove = false
    @Environment(\.dismiss) private var dismiss

    private var currentID: String? { sourceID ?? savedID }
    private var current: RadioMetadataSource? { model.source(currentID) }
    private var index: Int? { currentID.flatMap { id in model.settings.sources.firstIndex { $0.key == id.lowercased() } } }

    private static let delayStops = Array(stride(from: 0, through: 300, by: 5))

    /// A prefilled value is never a token the user typed for a new origin.
    private var tokenBinding: Binding<String> {
        Binding(get: {
            if let typedToken { return typedToken }
            guard let savedOrigin, let u = RadioMetadataSettingsModel.url(url),
                  RadioMetadataURL.origin(u) == savedOrigin else { return "" }
            return savedToken
        }, set: { typedToken = $0 })
    }

    private var maxHistory: Int? {
        if let current, let info = model.report(for: current)?.info { return info.maxHistorySeconds }
        return probedInfo?.maxHistorySeconds
    }

    private var delayBinding: Binding<Int> {
        Binding(get: { delay }, set: { v in
            delay = RadioMetadataSettings.clampDelay(v)
            // An existing source's Delay is stored at once, like the
            // catch-up offset; a new one's goes in with Save.
            if let id = currentID { model.setDelay(delay, for: id) }
        })
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let s = current {
            url = s.url
            delay = s.delaySeconds
            if let u = RadioMetadataSettingsModel.url(s.url) {
                savedOrigin = RadioMetadataURL.origin(u)
                savedToken = RadioMetadataStore.token(for: s.id, url: u) ?? ""
            }
        }
    }

    private func save() {
        switch RadioMetadataURL.validate(url) {
        case .failure(let p):
            result = (RadioMetadataCopy.urlProblem(p), false)
        case .success(let u):
            url = u.absoluteString
            let id = model.upsert(id: currentID, url: u, token: typedToken, delay: delay)
            savedID = id
            typedToken = nil
            savedOrigin = RadioMetadataURL.origin(u)
            let token = RadioMetadataStore.token(for: id, url: u)
            savedToken = token ?? ""
            result = nil
            saving = true
            Task {
                let r = await RadioNowPlayingCenter.shared.probe(url: u, token: token)
                saving = false
                switch r {
                case .success(let info):
                    probedInfo = info
                    result = (RadioMetadataCopy.serviceLine(info), true)
                case .failure(let f):
                    result = (RadioMetadataVerdictLine.line(for: f, url: u), false)
                }
            }
        }
    }

    private var title: String { currentID == nil ? RadioMetadataCopy.addSource : RadioMetadataCopy.editSource }

    private var resultView: some View {
        Group {
            if saving {
                Text(RadioMetadataCopy.testing).settingsFooterStyle()
            } else if let result {
                Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .scaledFont(.labelSmall)
                    .foregroundColor(result.ok ? .statusOnline : .statusWarning)
            }
        }
    }

    @ViewBuilder
    private var delayWarning: some View {
        if let maxHistory, delay > maxHistory {
            Label(RadioMetadataCopy.delayTooLong(max: maxHistory), systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.labelSmall)
                .foregroundColor(.statusWarning)
        }
    }

    var body: some View {
        content
            .onAppear(perform: load)
            .confirmationDialog(RadioMetadataCopy.removeSource, isPresented: $confirmRemove, titleVisibility: .visible) {
                Button(RadioMetadataCopy.removeSource, role: .destructive) {
                    if let id = currentID { model.remove(id) }
                    dismiss()
                }
                Button(RadioMetadataCopy.cancel, role: .cancel) {}
            }
    }

    #if os(tvOS)
    private var content: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            TVSettingsPane(title: title) {
                SettingsSection(RadioMetadataCopy.serviceURL, style: .plain) {
                    SettingsTextField(RadioMetadataCopy.serviceURL, placeholder: RadioMetadataCopy.serviceURLPlaceholder,
                                      text: $url, helper: RadioMetadataCopy.serviceURLHelper, keyboardType: .URL)
                    SettingsTextField(RadioMetadataCopy.token, placeholder: RadioMetadataCopy.tokenPlaceholder,
                                      text: tokenBinding, helper: RadioMetadataCopy.tokenHelper, isSecure: true)
                    HStack(spacing: 16) {
                        TVCompactButton(title: RadioMetadataCopy.save, role: .primary, disabled: saving) { save() }
                        resultView
                    }
                    .padding(.horizontal, 20)
                }
                SettingsSection(RadioMetadataCopy.delay, style: .plain) {
                    TVSettingsStepperRow(title: RadioMetadataCopy.delay, stops: Self.delayStops + (Self.delayStops.contains(delay) ? [] : [delay]),
                                         value: delayBinding, label: RadioMetadataCopy.delayValue)
                    delayWarning.padding(.horizontal, 20)
                    Text(RadioMetadataCopy.delayHelper)
                        .settingsFooterStyle()
                        .padding(.horizontal, 20)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let i = index {
                    SettingsSection(RadioMetadataCopy.sourcesHeader, style: .plain) {
                        if i > 0 {
                            TVSettingsTileActionRow(icon: "arrow.up", title: RadioMetadataCopy.moveUp) {
                                if let id = currentID { model.move(id, by: -1) }
                            }
                        }
                        if i < model.settings.sources.count - 1 {
                            TVSettingsTileActionRow(icon: "arrow.down", title: RadioMetadataCopy.moveDown) {
                                if let id = currentID { model.move(id, by: 1) }
                            }
                        }
                        TVSettingsTileActionRow(icon: "trash", iconColor: .statusLive, title: RadioMetadataCopy.removeSource,
                                                titleColor: .statusLive) {
                            confirmRemove = true
                        }
                    }
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
    #else
    private var content: some View {
        List {
            Section {
                SettingsTextField(RadioMetadataCopy.serviceURL, placeholder: RadioMetadataCopy.serviceURLPlaceholder,
                                  text: $url, helper: RadioMetadataCopy.serviceURLHelper, keyboardType: .URL)
                    .listRowBackground(Color.cardBackground)
                SettingsTextField(RadioMetadataCopy.token, placeholder: RadioMetadataCopy.tokenPlaceholder,
                                  text: tokenBinding, helper: RadioMetadataCopy.tokenHelper, isSecure: true)
                    .listRowBackground(Color.cardBackground)
                HStack(spacing: 12) {
                    Button(RadioMetadataCopy.save) { save() }
                        .buttonStyle(SettingsPrimaryButtonStyle(accent: .accentPrimary))
                        .disabled(saving)
                    resultView
                    Spacer(minLength: 0)
                }
                .listRowBackground(Color.cardBackground)
            }

            Section {
                Stepper(value: delayBinding, in: 0...RadioMetadataSettings.maxDelaySeconds, step: 5) {
                    HStack {
                        Text(RadioMetadataCopy.delay).scaledFont(.bodyMedium)
                        Spacer()
                        Text(RadioMetadataCopy.delayValue(delay))
                            .scaledFont(.bodyMedium.monospacedDigit())
                            .foregroundColor(Color.contrastText(.textSecondary))
                    }
                }
                .listRowBackground(Color.cardBackground)
                delayWarning.listRowBackground(Color.cardBackground)
            } footer: {
                Text(RadioMetadataCopy.delayHelper).settingsFooterStyle()
            }

            if let i = index {
                Section {
                    if i > 0 {
                        Button { if let id = currentID { model.move(id, by: -1) } } label: {
                            SettingsRow(icon: "arrow.up", iconColor: .accentPrimary, title: RadioMetadataCopy.moveUp)
                        }
                        .listRowBackground(Color.cardBackground)
                    }
                    if i < model.settings.sources.count - 1 {
                        Button { if let id = currentID { model.move(id, by: 1) } } label: {
                            SettingsRow(icon: "arrow.down", iconColor: .accentPrimary, title: RadioMetadataCopy.moveDown)
                        }
                        .listRowBackground(Color.cardBackground)
                    }
                    Button { confirmRemove = true } label: {
                        SettingsRow(icon: "trash", iconColor: .statusLive, title: RadioMetadataCopy.removeSource,
                                    titleColor: .statusLive)
                    }
                    .listRowBackground(Color.cardBackground)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .settingsPhoneTabBarChrome()
        .background(Color.appBackground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
    #endif
}
