//  RadioNowPlayingCenter.swift
//  Aerio
//
//  Radio metadata sources in the app (docs/RadioMetadataSource.md
//  section 5): feeds the engine the active playlist's settings and radio
//  channels, listening and list visibility, the app's state, and battery
//  saver, and publishes what to show. Now playing data
//  lives in memory only; it never reaches the EPG cache or GuideStore.
//
//  Listening (section 5.3) is the channel Radio Mode plays, or a radio
//  channel playing alone in the full-screen player.

import AVFoundation
import Combine
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class RadioNowPlayingCenter: ObservableObject {
    static let shared = RadioNowPlayingCenter()

    /// What to show for the listening channel; nil shows the regular EPG
    /// text. Republished only when the channel or the track changes.
    @Published private(set) var current: RadioNowPlaying?
    /// Bumped when matches or a source's state change (logo fallback,
    /// Settings reports, the Delay sheet's availability).
    @Published private(set) var revision = 0

    let engine: RadioMetadataEngine
    private let transport: RadioMetadataURLSessionTransport
    private var bag: Set<AnyCancellable> = []
    private var ticker: Timer?
    private var started = false
    private var appActive = true
    private var listVisible = false
    private var pathMonitor: NWPathMonitor?
    private var allowsBrowsing = false
    /// Only mounted radio rows subscribe. A clock tick can cross a delayed
    /// track boundary even without a new response.
    let rowUpdates = PassthroughSubject<Void, Never>()

    private init() {
        let transport = RadioMetadataURLSessionTransport()
        self.transport = transport
        engine = RadioMetadataEngine(transport: transport,
                                     userAgent: DeviceInfo.defaultUserAgent,
                                     cacheStore: RadioMetadataFileCacheStore.shared)
        engine.drivesItself = true
        engine.log = { debugLog($0) }
        engine.lagProvider = { RadioNowPlayingCenter.listeningLag() }
        engine.onChange = { [weak self] in self?.engineChanged() }
    }

    /// Called once at launch, after the player singletons exist.
    func start() {
        guard !started else { return }
        started = true
        ChannelStore.shared.$channels
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshInputs() }
            .store(in: &bag)
        ChannelStore.shared.$isLoading
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshInputs() } }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: .radioMetadataSettingsDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshInputs() }
            .store(in: &bag)
        // Defaults notifications run on the writer's queue (including EPG
        // cache workers). Hop to main before the first actor-isolated closure.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .map { _ in RadioMetadataStore.credentialsSyncOn }
            .prepend(RadioMetadataStore.credentialsSyncOn)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.refreshInputs() }
            .store(in: &bag)
        RadioModeSession.shared.$isActive
            .merge(with: PlayerSession.shared.$mode.map { _ in false })
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshListening() } }
            .store(in: &bag)
        MultiviewStore.shared.$tiles
            .map { $0.map(\.item.id) }
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshListening() } }
            .store(in: &bag)
        NowPlayingManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshListening() }
            .store(in: &bag)
        #if canImport(UIKit)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.setAppActive(true) }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.setAppActive(false) }
            .store(in: &bag)
        #endif
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.engine.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled) }
            .store(in: &bag)
        engine.setLowPower(ProcessInfo.processInfo.isLowPowerModeEnabled)
        refreshInputs()
        refreshListening()
    }

    // MARK: What to show

    /// Section 5.4 for one channel, now. Nil: show the regular EPG text.
    func nowPlaying(for channelID: String) -> RadioNowPlaying? {
        engine.nowPlaying(for: channelID)
    }

    /// The track line for the Radio Mode card, sheet, and banner.
    func trackLine(for channelID: String?) -> String? {
        song(for: channelID)?.trackLine
    }

    func song(for channelID: String?) -> RadioNowPlaying? {
        guard let channelID, current?.channelKey == channelID else { return nil }
        return current
    }

    /// Permit a cover served by the configured metadata service itself
    /// (including LAN hosts), or an ordinary allowed image target.
    func artworkURL(for channelID: String?) -> URL? {
        guard let song = song(for: channelID), let url = song.track.artworkURL,
              url.user == nil, url.password == nil else { return nil }
        let key = engine.assignments[song.channelKey]?.source
        let source = engine.config?.sources.first { $0.key == key }
        if let source, let origin = RadioMetadataURL.origin(source.url), RadioMetadataURL.origin(url) == origin { return url }
        return LogoFetcher.isAllowedTarget(url) ? url : nil
    }

    /// The channel's logo on these surfaces: the playlist's, else the
    /// match's `logo_url` (section 5.5).
    func logo(for channel: ChannelDisplayItem) -> URL? {
        channel.logoURL ?? engine.stationLogo(for: channel.id)
    }

    /// Whether a channel has a match, so the Delay sheet can be offered.
    func isMatched(_ channelID: String) -> Bool {
        engine.assignments[channelID] != nil
    }

    /// The listening channel's source, for the Delay sheet.
    func source(for channelID: String) -> (playlistID: UUID, source: RadioMetadataSource)? {
        guard let a = engine.assignments[channelID], let cfg = engine.config, let pid = UUID(uuidString: cfg.playlistID),
              let s = RadioMetadataStore.settings(for: pid).sources.first(where: { $0.key == a.source }) else { return nil }
        return (pid, s)
    }

    /// The active playlist, when its channels are the ones the engine has.
    var activePlaylistID: UUID? {
        engine.config.flatMap { UUID(uuidString: $0.playlistID) }
    }

    /// The playlist whose radio channels are loaded, sources or not.
    var loadedPlaylistID: UUID? {
        let store = ChannelStore.shared
        guard let id = store.activeServer?.id, store.channelServerID == id else { return nil }
        return id
    }

    /// One `GET /v1` for Settings (section 4.1).
    func probe(url: URL, token: String?) async -> Result<RadioMetadataServiceInfo, RadioMetadataFailure> {
        await RadioMetadataEngine.probeInfo(transport: transport, url: url, token: token, userAgent: DeviceInfo.defaultUserAgent)
    }

    /// The listening player's lag now, for the Delay sheet (section 5.1).
    func currentLag() -> TimeInterval { Self.listeningLag() }

    // MARK: Inputs

    func setListVisible(_ visible: Bool) {
        guard listVisible != visible else { return }
        listVisible = visible
        refreshBrowsing()
        refreshTicker()
    }

    private func refreshBrowsing() {
        guard listVisible, appActive, engine.config != nil else {
            engine.setBrowsing(false)
            return
        }
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            pathMonitor = monitor
            monitor.pathUpdateHandler = { @Sendable [weak self] path in
                let allowed = path.status == .satisfied && !path.isConstrained
                Task { @MainActor in
                    guard let self else { return }
                    self.allowsBrowsing = allowed
                    self.refreshBrowsing()
                }
            }
            monitor.start(queue: .main)
        }
        engine.setBrowsing(allowsBrowsing)
    }

    private func refreshInputs() {
        let store = ChannelStore.shared
        guard let server = store.activeServer, store.channelServerID == server.id else {
            engine.update(config: nil, channels: nil)
            refreshBrowsing()
            refreshTicker()
            return
        }
        let settings = RadioMetadataStore.settings(for: server.id)
        let config = RadioMetadataEngineConfig.make(playlistID: server.id.uuidString, settings: settings,
                                                    token: RadioMetadataStore.token(for:url:))
        // An empty list is a playlist switching or reloading, not one
        // without radio channels: matches stay until channels arrive.
        let all = store.channels
        let channels: [RadioChannelDescriptor]? = (all.isEmpty || store.isLoading) ? nil
            : all.filter(\.isRadio).map(Self.descriptor)
        engine.update(config: config, channels: channels)
        refreshBrowsing()
        refreshListening()
    }

    static func descriptor(_ c: ChannelDisplayItem) -> RadioChannelDescriptor {
        let number = c.number.trimmingCharacters(in: .whitespaces)
        let tvg = c.tvgID?.trimmingCharacters(in: .whitespaces)
        return RadioChannelDescriptor(key: c.id, name: c.name, number: number.isEmpty ? nil : number,
                                      group: c.group.isEmpty ? nil : c.group,
                                      tvgID: (tvg?.isEmpty ?? true) ? nil : tvg)
    }

    /// The channel being listened to (section 5.3): Radio Mode's, or a
    /// radio channel playing alone in the full-screen player while the app
    /// is in front.
    private static func listeningChannel(appActive: Bool) -> ChannelDisplayItem? {
        let radio = RadioModeSession.shared
        if radio.isActive { return radio.channel }
        guard appActive, PlayerSession.shared.mode != .idle, !NowPlayingManager.shared.isMinimized else { return nil }
        let tiles = MultiviewStore.shared.tiles
        guard tiles.count == 1, let tile = tiles.first, tile.kind == .live, tile.item.isRadio else { return nil }
        return tile.item
    }

    private func refreshListening() {
        guard started else { return }
        let ch = Self.listeningChannel(appActive: appActive)
        engine.setListening(ch?.id)
        refreshTicker()
        recompute()
    }

    private func refreshTicker() {
        let needed = engine.config != nil && (engine.listeningKey != nil || (listVisible && appActive))
        if needed, ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { RadioNowPlayingCenter.shared.refreshDisplays() }
            }
        } else if !needed {
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func setAppActive(_ active: Bool) {
        guard active != appActive else { return }
        appActive = active
        // A synchronizable Keychain item may have arrived while away.
        if active { refreshInputs() }
        engine.setAppActive(active)
        refreshBrowsing()
        refreshListening()
    }

    private func engineChanged() {
        revision &+= 1
        refreshDisplays()
    }

    private func refreshDisplays() {
        recompute()
        if listVisible && appActive { rowUpdates.send() }
    }

    /// `t` moves every second; republish only when what is shown changes.
    private func recompute() {
        let next = engine.listeningKey.flatMap { engine.nowPlaying(for: $0) }
        if next?.displayKey != current?.displayKey { current = next }
    }

    // MARK: Lag (section 5.4)

    /// How far the listening player is behind its normal live position:
    /// its distance from the newest data minus the live offset it keeps,
    /// never below 0. Apple TV exposes no player here, so it reads 0 (a
    /// player that cannot tell uses 0).
    private static func listeningLag() -> TimeInterval {
        #if os(iOS)
        let tileID = RadioModeSession.shared.isActive ? MultiviewStore.shared.audioTileID : MultiviewStore.shared.tiles.first?.id
        guard let tileID, let player = MultiviewCompositeTaps.shared.player(tileID: tileID),
              let item = player.currentItem,
              let range = item.seekableTimeRanges.last?.timeRangeValue else { return 0 }
        let end = CMTimeRangeGetEnd(range).seconds
        let pos = player.currentTime().seconds
        guard end.isFinite, pos.isFinite else { return 0 }
        var normal = 0.0
        if item.configuredTimeOffsetFromLive.isValid, item.configuredTimeOffsetFromLive.seconds.isFinite {
            normal = item.configuredTimeOffsetFromLive.seconds
        } else if item.recommendedTimeOffsetFromLive.isValid, item.recommendedTimeOffsetFromLive.seconds.isFinite {
            normal = item.recommendedTimeOffsetFromLive.seconds
        }
        return max(0, end - pos - normal)
        #else
        return 0
        #endif
    }
}
