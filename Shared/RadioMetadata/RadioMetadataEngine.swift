//  RadioMetadataEngine.swift
//  Aerio
//
//  Radio metadata sources: the client side of docs/RadioMetadataSource.md
//  for one playlist (the active one, whose channels are loaded). It runs
//  the resolve pass (section 4.2), asks for now playing for the station
//  being listened to by polling (4.3) or an event stream (4.4), applies the
//  error rules (4.5) and the scheduling rules (5.3), and picks what to
//  show (5.4). Browsing the channel list shares polling with listening;
//  the rows themselves only read the in-memory results.
//
//  Foundation only, with the transport, clock, and cache store injected,
//  so Scripts/radio-metadata-tests drives it with canned answers. Logs
//  carry counts and station ids only, never a URL or a token.

import CryptoKit
import Foundation

// MARK: - Inputs

/// One source as the engine uses it: Settings plus its token.
struct RadioMetadataEngineSource: Equatable, Sendable {
    /// The source id, lowercased (ids compare without case).
    var key: String
    var url: URL
    var token: String?
    var delaySeconds: Int

    /// Changes when the URL or token does: the source's cached matches and
    /// held data then go (section 4.2).
    var identity: String {
        let digest = SHA256.hash(data: Data((token ?? "").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return url.absoluteString + "\n" + digest
    }
}

struct RadioMetadataEngineConfig: Equatable, Sendable {
    var playlistID: String
    /// Priority order.
    var sources: [RadioMetadataEngineSource]
    var minRefreshSeconds: Int
    var liveUpdates: Bool

    /// Resolve the token for the exact URL that will receive it.
    static func make(playlistID: String, settings: RadioMetadataSettings,
                     token: (String, URL) -> String?) -> RadioMetadataEngineConfig {
        let sources = settings.sources.compactMap { s -> RadioMetadataEngineSource? in
            guard case .success(let url) = RadioMetadataURL.validate(s.url) else { return nil }
            return RadioMetadataEngineSource(key: s.key, url: url, token: token(s.id, url), delaySeconds: s.delaySeconds)
        }
        return RadioMetadataEngineConfig(playlistID: playlistID, sources: sources,
                                         minRefreshSeconds: settings.minRefreshSeconds, liveUpdates: settings.liveUpdates)
    }
}

// MARK: - Outputs

/// What to show for a channel (section 5.4).
struct RadioNowPlaying: Equatable, Sendable {
    var channelKey: String
    var track: RadioTrack
    /// `t`: the moment the audio being heard went out on air.
    var onAirTime: Date
    /// The match's station logo, for a channel the playlist gives none.
    var stationLogoURL: URL?

    /// Seconds into the track at `t`, for a progress bar (section 5.5).
    var elapsed: TimeInterval { max(0, onAirTime.timeIntervalSince(track.startedAt)) }

    /// The second display line: the artist, else the subtitle (section 5.5).
    var secondLine: String? { track.artist ?? track.subtitle }

    /// One line for the Radio Mode card, sheet, and banner.
    var trackLine: String {
        guard let second = secondLine else { return track.title }
        return "\(track.title) · \(second)"
    }

    /// Changes whenever anything a surface shows changes: the track, a
    /// corrected field on it (artist, subtitle, artwork, duration, start),
    /// or the station logo. Not `t`, which moves every second.
    var displayKey: String {
        [channelKey, track.title, secondLine ?? "", track.album ?? "", track.artworkURL?.absoluteString ?? "",
         stationLogoURL?.absoluteString ?? "", track.duration.map { String($0) } ?? "",
         String(track.startedAt.timeIntervalSince1970)].joined(separator: "\u{1}")
    }
}

/// One source's state, for Settings and the Test action (section 5.1).
struct RadioMetadataSourceReport: Equatable, Sendable {
    enum Stop: Equatable, Sendable { case badRequest, refused }

    var key: String
    var info: RadioMetadataServiceInfo?
    var lastFailure: RadioMetadataFailure?
    var stopped: Stop?
    /// N and M of "matched N of M": the channels it matched, and the ones
    /// that reached it (no earlier source matched them).
    var matched: Int
    var offered: Int
    var delayExceedsHistory: Bool
}

/// Why the Delay sheet's list did not load (section 5.1).
enum RadioMetadataHistoryError: Error, Equatable, Sendable {
    /// The channel has no match, or its station is gone.
    case noMatch
    /// The source is stopped (section 4.5).
    case stopped(RadioMetadataSourceReport.Stop)
    /// Not before this time: the source's backoff or `Retry-After`, or
    /// `min_poll_seconds` since its last now-playing request.
    case waiting(until: Date)
    case failed(RadioMetadataFailure)
}

// MARK: - Device cache (section 4.2: matches kept on the device, not synced)

struct RadioMetadataResolveCache: Codable, Equatable, Sendable {
    struct CachedMatch: Codable, Equatable, Sendable {
        var match: RadioStationMatch
        /// The descriptor fingerprint the match was made for.
        var descriptor: String
    }

    struct Source: Codable, Equatable, Sendable {
        var identity: String
        var catalog: String?
        var failedLastPass: Bool
        /// Its last successful resolve: channel key to match.
        var lastGood: [String: CachedMatch]
    }

    struct Assignment: Codable, Equatable, Sendable {
        var source: String
        var match: RadioStationMatch
    }

    var passAt: Date
    var sourcesFingerprint: String
    var channelsFingerprint: String
    var assignments: [String: Assignment]
    var sources: [String: Source]
}

@MainActor
protocol RadioMetadataCacheStore: AnyObject {
    func load(playlistID: String) -> RadioMetadataResolveCache?
    func save(_ cache: RadioMetadataResolveCache, playlistID: String)
    func remove(playlistID: String)
}

// MARK: - Engine

@MainActor
final class RadioMetadataEngine {
    typealias Assignment = RadioMetadataResolveCache.Assignment

    struct StationKey: Hashable, Sendable {
        var source: String
        var id: String
    }

    struct Held: Equatable, Sendable {
        var rev: String?
        var tracks: [RadioTrack]
        /// How far back the data reaches (section 5.3).
        var from: Date
        var success: Date
        var streamed: Bool
    }

    private final class StreamState {
        let gen: Int
        let station: String
        let window: Int
        let delay: Int
        let known: [String: String]
        let connectedAt: Date
        var opened = false
        var lastActivity: Date
        var task: Task<Void, Never>?

        init(gen: Int, station: String, window: Int, delay: Int, known: [String: String], at: Date) {
            self.gen = gen
            self.station = station
            self.window = window
            self.delay = delay
            self.known = known
            connectedAt = at
            lastActivity = at
        }
    }

    private final class SourceState {
        var config: RadioMetadataEngineSource
        /// From `GET /v1` this session (section 4.1).
        var info: RadioMetadataServiceInfo?
        var helloTask: Task<RadioMetadataFailure?, Never>?
        var requests: [UUID: Task<RadioMetadataHTTPResponse, Error>] = [:]
        var stopped: RadioMetadataSourceReport.Stop?
        var failures = 0
        var lastFailure: RadioMetadataFailure?
        /// A success resets exponential backoff, but cannot shorten an
        /// explicit Retry-After received by a concurrent request.
        var backoffUntil: Date?
        var retryAfterUntil: Date?
        var blockedUntil: Date? {
            guard let retryAfterUntil else { return backoffUntil }
            return max(retryAfterUntil, backoffUntil ?? .distantPast)
        }
        var resolveRetryAt: Date?
        var failedLastPass = false
        /// The catalog AerioTV resolved against.
        var catalog: String?
        var lastGood: [String: RadioMetadataResolveCache.CachedMatch] = [:]
        /// A poll, hello, or resolve retry in flight.
        var busy = false
        var historyWaiters = 0
        var nextPollAt: Date?
        var lastPollAt: Date?
        var browseIDs: Set<String> = []
        var nextBrowseAt: Date?
        var browseInterval: TimeInterval?
        /// The current poll interval (section 5.3).
        var interval: TimeInterval?
        var stream: StreamState?
        var reconnectAt: Date?
        /// The stream's `retry`, kept across reconnects as an event source
        /// keeps its reconnection time (WHATWG).
        var streamRetry = RadioMetadataRules.defaultRetry
        var failedConnects = 0
        /// Three failed connects in a row: polling for the rest of the session.
        var pollOnly = false

        init(config: RadioMetadataEngineSource) { self.config = config }

        var key: String { config.key }
        var maxHistory: Int { info?.maxHistorySeconds ?? RadioMetadataServiceInfo().maxHistorySeconds }
        var minPoll: Int { info?.minPollSeconds ?? RadioMetadataServiceInfo().minPollSeconds }
    }

    // Dependencies
    private let transport: RadioMetadataTransport
    private let clock: @Sendable () -> Date
    private weak var cacheStore: RadioMetadataCacheStore?
    private let userAgent: String
    var log: (String) -> Void = { _ in }
    /// Matches or held data changed: what to show may have too.
    var onChange: (() -> Void)?
    /// The app sets this so the engine schedules its own wake-ups; tests
    /// call `tick()` by hand.
    var drivesItself = false
    /// The player's lag behind its normal live position (section 5.4), for
    /// the listening channel only.
    var lagProvider: (() -> TimeInterval)?

    // Inputs
    private(set) var config: RadioMetadataEngineConfig?
    private(set) var channels: [RadioChannelDescriptor]?
    private(set) var listeningKey: String?
    private(set) var browsing = false
    private(set) var appActive = true
    private(set) var lowPower = false

    // State
    private var sources: [String: SourceState] = [:]
    private(set) var assignments: [String: Assignment] = [:] {
        didSet {
            // Build once per resolve, not on every tick or row appearance.
            var ids: [String: Set<String>] = [:]
            for a in assignments.values { ids[a.source, default: []].insert(a.match.id) }
            for s in sources.values {
                let updated = ids[s.key] ?? []
                if !updated.isSubset(of: s.browseIDs) { s.nextBrowseAt = nil }
                s.browseIDs = updated
            }
        }
    }
    private(set) var held: [StationKey: Held] = [:]
    /// Stations answered `null`: not asked for again until the next pass.
    private var gone: Set<StationKey> = []
    private var passDue: String?
    private var passTask: Task<Void, Never>?
    private(set) var lastPassAt: Date?
    private var lastNullPass: Date?
    /// A `null` arrived inside the 10-minute window: its pass runs then
    /// (rate-limited, not dropped, as `gone` stations are not polled again).
    private var nullPassAt: Date?
    private var resolvedSourcesFP: String?
    private var resolvedChannelsFP: String?
    private var channelsFP: String?
    private var generation = 0
    private var streamGen = 0
    private var wakeTask: Task<Void, Never>?

    init(transport: RadioMetadataTransport, userAgent: String, cacheStore: RadioMetadataCacheStore?,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.userAgent = userAgent
        self.cacheStore = cacheStore
        self.clock = clock
    }

    // MARK: Inputs

    /// The playlist's settings and its radio channels (nil: not loaded yet).
    func update(config new: RadioMetadataEngineConfig?, channels newChannels: [RadioChannelDescriptor]?) {
        let effective = (new?.sources.isEmpty ?? true) ? nil : new
        if effective?.playlistID != config?.playlistID || effective == nil {
            let hadConfig = config != nil
            if let old = config, effective == nil, new?.playlistID == old.playlistID {
                // Turned off, or every source removed: drop its cached matches.
                cacheStore?.remove(playlistID: old.playlistID)
            }
            resetAll()
            config = effective
            setChannels(newChannels)
            guard let effective else {
                if hadConfig { onChange?() }
                return
            }
            for s in effective.sources { sources[s.key] = SourceState(config: s) }
            loadCache()
            onChange?()
            tick()
            return
        }
        guard let effective, let old = config else { return }
        var changed = false
        let newKeys = Set(effective.sources.map(\.key))
        for key in Array(sources.keys) where !newKeys.contains(key) {
            dropSource(key)
            changed = true
        }
        for sc in effective.sources {
            if let s = sources[sc.key] {
                if s.config.identity != sc.identity {
                    dropSource(sc.key)
                    sources[sc.key] = SourceState(config: sc)
                    changed = true
                } else if s.config != sc {
                    s.config = sc
                    liftBadRequest(s)
                }
            } else {
                sources[sc.key] = SourceState(config: sc)
                changed = true
            }
        }
        if old.minRefreshSeconds != effective.minRefreshSeconds || old.liveUpdates != effective.liveUpdates {
            for s in sources.values {
                liftBadRequest(s)
                s.pollOnly = false
                s.failedConnects = 0
                closeStream(s)
            }
        }
        config = effective
        let channelsChanged = setChannels(newChannels)
        if channelsChanged {
            for s in sources.values { liftBadRequest(s) }
        }
        // A pass may already have accumulated matches for a removed source
        // before suspending on another one. Never publish that partial pass.
        if let passTask, changed || channelsChanged || old.sources.map(\.key) != effective.sources.map(\.key) {
            passTask.cancel()
            passDue = "resolve inputs changed"
        }
        if changed || channelsChanged { onChange?() }
        tick()
    }

    func setListening(_ key: String?) {
        guard key != listeningKey else { return }
        listeningKey = key
        for s in sources.values {
            closeStream(s)
            s.nextPollAt = nil
        }
        onChange?()
        tick()
    }

    func setBrowsing(_ on: Bool) {
        guard on != browsing else { return }
        browsing = on
        tick()
    }

    func setAppActive(_ active: Bool) {
        guard active != appActive else { return }
        appActive = active
        tick()
    }

    func setLowPower(_ on: Bool) {
        guard on != lowPower else { return }
        lowPower = on
        if on { for s in sources.values { closeStream(s) } }
        tick()
    }

    // MARK: What to show (section 5.4)

    func nowPlaying(for channelKey: String) -> RadioNowPlaying? {
        guard let a = assignments[channelKey], let s = sources[a.source] else { return nil }
        let now = clock()
        let lag = channelKey == listeningKey ? currentLag() : 0
        let t = RadioMetadataRules.onAirTime(now: now, delay: s.config.delaySeconds, lag: lag)
        if now.timeIntervalSince(t) > TimeInterval(s.maxHistory) { return nil }
        guard let h = held[StationKey(source: s.key, id: a.match.id)] else { return nil }
        let listening = listeningKey.flatMap { assignments[$0] }
        let isListening = listening?.source == a.source && listening?.match.id == a.match.id
        let interval = isListening ? s.interval : s.browseInterval
        let pollInterval: TimeInterval? = h.streamed ? nil : (interval ?? minimumGap(s))
        if RadioMetadataRules.isStale(lastSuccess: h.success, now: now, pollInterval: pollInterval) { return nil }
        guard let track = RadioMetadataRules.pick(h.tracks, at: t) else { return nil }
        return RadioNowPlaying(channelKey: channelKey, track: track, onAirTime: t, stationLogoURL: a.match.logoURL)
    }

    /// The match's station logo for a channel, whether or not data is held.
    func stationLogo(for channelKey: String) -> URL? { assignments[channelKey]?.match.logoURL }

    func report(sourceKey: String) -> RadioMetadataSourceReport? {
        guard let s = sources[sourceKey.lowercased()] else { return nil }
        let matched = assignments.values.filter { $0.source == s.key }.count
        return RadioMetadataSourceReport(
            key: s.key, info: s.info, lastFailure: s.lastFailure, stopped: s.stopped,
            matched: matched, offered: reached(s).count,
            delayExceedsHistory: s.info.map { s.config.delaySeconds > $0.maxHistorySeconds } ?? false)
    }

    // MARK: Scheduling

    private var isRunning: Bool { config != nil && (appActive || listeningKey != nil) }
    private var isBrowsing: Bool { browsing && appActive && channels != nil }

    /// Does whatever is due: a resolve pass, resolve retries, the listening
    /// poll or stream, stream watchdogs.
    func tick() {
        guard isRunning, let config else {
            for s in sources.values { closeStream(s) }
            cancelWake()
            return
        }
        let now = clock()
        // A cached failure can be due before the playlist loads. Leave all
        // pass triggers pending until there are descriptors to resolve.
        if channels != nil, passTask == nil, let at = nullPassAt, at <= now {
            lastNullPass = now
            if passDue == nil { passDue = "a station is gone" }
        }
        if channels != nil, passTask == nil, let reason = passDue ?? inputsPassReason(now) {
            startPass(reason)
        }
        if appActive, channels != nil, passTask == nil {
            for sc in config.sources {
                guard let s = sources[sc.key], let at = s.resolveRetryAt, at <= now, !s.busy, s.stopped == nil else { continue }
                if let until = s.blockedUntil, until > now {
                    s.resolveRetryAt = until
                    continue
                }
                startResolveRetry(s)
            }
        }
        let listening = listeningKey.flatMap { assignments[$0] }
        for sc in config.sources {
            guard let s = sources[sc.key] else { continue }
            service(s, listening: listening?.source == sc.key ? listening?.match.id : nil, now: now)
        }
        scheduleWake(now)
    }

    /// Waits for every request in flight, for tests and the Test action.
    func settle() async {
        for _ in 0..<100 {
            if let p = passTask { await p.value; continue }
            let busy = sources.values.contains { $0.busy || $0.helloTask != nil }
            if !busy { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func inputsPassReason(_ now: Date) -> String? {
        guard let config, !config.sources.isEmpty, channels != nil else { return nil }
        if resolvedSourcesFP != sourcesFingerprint() { return lastPassAt == nil ? "first use" : "sources changed" }
        if resolvedChannelsFP != channelsFP { return "radio channels changed" }
        if let last = lastPassAt, now.timeIntervalSince(last) >= RadioMetadataRules.passEvery { return "24 hours since the last pass" }
        return nil
    }

    private func nextWake(_ now: Date) -> Date? {
        guard let config else { return nil }
        var wake: Date?
        func consider(_ d: Date?) {
            // A deadline already past was acted on by this tick, or waits
            // on something whose end ticks again (a request in flight, a
            // pass, the channels, a stop): waking for it would spin.
            guard let d, d > now else { return }
            if wake == nil || d < wake! { wake = d }
        }
        if let last = lastPassAt { consider(last.addingTimeInterval(RadioMetadataRules.passEvery)) }
        consider(nullPassAt)
        for sc in config.sources {
            guard let s = sources[sc.key] else { continue }
            if appActive { consider(s.resolveRetryAt) }
            if isBrowsing, !s.browseIDs.isEmpty, s.stopped == nil {
                consider(s.nextBrowseAt)
                consider(s.blockedUntil)
                consider(s.lastPollAt?.addingTimeInterval(TimeInterval(s.minPoll)))
            }
        }
        if let key = listeningKey, let a = assignments[key], let s = sources[a.source], s.stopped == nil {
            consider(s.blockedUntil)
            if let st = s.stream {
                consider((st.opened ? st.lastActivity : st.connectedAt).addingTimeInterval(RadioMetadataRules.streamTimeout))
            } else {
                consider(s.reconnectAt)
                consider(s.nextPollAt)
                // The min_poll_seconds floor can hold a poll past nextPollAt.
                consider(s.lastPollAt?.addingTimeInterval(TimeInterval(s.minPoll)))
            }
            // t moves while the lag grows (a pause): look again soon.
            consider(now.addingTimeInterval(5))
        }
        return wake
    }

    private func scheduleWake(_ now: Date) {
        guard drivesItself else { return }
        cancelWake()
        guard let at = nextWake(now) else { return }
        // Waking early is harmless (tick schedules again); a far deadline
        // must not overflow the nanoseconds.
        let delay = min(max(at.timeIntervalSince(now), 0.05), RadioMetadataRules.passEvery)
        wakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    private func cancelWake() {
        wakeTask?.cancel()
        wakeTask = nil
    }

    // MARK: Resolve (section 4.2)

    func requestPass(_ reason: String) {
        if passDue == nil { passDue = reason }
        tick()
    }

    @discardableResult
    private func startPass(_ reason: String) -> Task<Void, Never> {
        let gen = generation
        let task = Task { [weak self] in
            await self?.runPass(reason: reason, gen: gen)
            guard let self, gen == self.generation else { return }
            self.passTask = nil
            self.tick()
        }
        passTask = task
        return task
    }

    /// Each source gets the channels no earlier source matched; a source
    /// that fails keeps its last good matches for unchanged descriptors.
    private func runPass(reason: String, gen: Int) async {
        guard !Task.isCancelled, gen == generation, let config, let channels else { return }
        // Only a pass that actually starts consumes its pending triggers.
        passDue = nil
        nullPassAt = nil
        let sourcesFP = sourcesFingerprint()
        let chFP = channelsFP
        log("[RADIO-META] resolve pass (\(reason)): \(channels.count) radio channels, \(config.sources.count) sources")
        var remaining = channels
        var result: [String: Assignment] = [:]
        for sc in config.sources {
            guard !Task.isCancelled, gen == generation, let s = sources[sc.key] else { return }
            s.resolveRetryAt = nil
            if remaining.isEmpty { continue }
            var got: [String: RadioStationMatch] = [:]
            let now = clock()
            var outcome: RadioMetadataFailure?
            if s.stopped != nil {
                // Stopped by a 400, 401, or 403: no request until the user
                // changes something (or, for a 400, the next session), but
                // its earlier matches stand like any failed source's
                // (section 4.2), so lower sources do not take its channels.
                outcome = s.lastFailure ?? .unexpectedBody
            } else if let until = s.blockedUntil, until > now {
                outcome = s.lastFailure ?? .unexpectedBody
                s.resolveRetryAt = until
            } else {
                switch await resolve(s, remaining) {
                case .success(let answer):
                    guard !Task.isCancelled, gen == generation, sources[sc.key] === s else { return }
                    got = answer.matches
                    var good: [String: RadioMetadataResolveCache.CachedMatch] = [:]
                    for c in remaining { if let m = answer.matches[c.key] { good[c.key] = .init(match: m, descriptor: c.fingerprint) } }
                    s.lastGood = good
                    if let c = answer.catalog { s.catalog = c }
                    s.failedLastPass = false
                    noteSuccess(s, duringPass: true)
                    log("[RADIO-META] \(s.key.prefix(8)): matched \(got.count) of \(remaining.count)")
                case .failure(let f):
                    guard !Task.isCancelled, gen == generation, sources[sc.key] === s else { return }
                    handleFailure(s, f, what: "resolve")
                    outcome = f
                    if s.stopped == nil { s.resolveRetryAt = s.blockedUntil }
                }
            }
            if outcome != nil {
                s.failedLastPass = true
                for c in remaining {
                    if let cm = s.lastGood[c.key], cm.descriptor == c.fingerprint { got[c.key] = cm.match }
                }
                log("[RADIO-META] \(s.key.prefix(8)): unavailable, kept \(got.count) earlier matches")
            }
            var rest: [RadioChannelDescriptor] = []
            for c in remaining {
                if let m = got[c.key] { result[c.key] = Assignment(source: s.key, match: m) } else { rest.append(c) }
            }
            remaining = rest
        }
        guard gen == generation else { return }
        finishPass(result, sourcesFP: sourcesFP, channelsFP: chFP)
    }

    private func finishPass(_ result: [String: Assignment], sourcesFP: String, channelsFP: String?) {
        let old = assignments
        assignments = result
        resolvedSourcesFP = sourcesFP
        resolvedChannelsFP = channelsFP
        lastPassAt = clock()
        gone.removeAll()
        let live = Set(result.values.map { StationKey(source: $0.source, id: $0.match.id) })
        held = held.filter { live.contains($0.key) }
        if let key = listeningKey, old[key] != result[key] {
            for s in sources.values {
                closeStream(s)
                s.nextPollAt = nil
            }
        }
        persist()
        log("[RADIO-META] resolve pass done: \(result.count) of \(channels?.count ?? 0) radio channels matched")
        onChange?()
    }

    private func startResolveRetry(_ s: SourceState) {
        s.resolveRetryAt = nil
        s.busy = true
        let gen = generation
        let chans = reached(s)
        Task { [weak self] in
            guard let self else { return }
            let failure: RadioMetadataFailure?
            if chans.isEmpty {
                failure = await self.ensureHello(s)
            } else {
                switch await self.resolve(s, chans) {
                case .success: failure = nil
                case .failure(let f): failure = f
                }
            }
            guard gen == self.generation, self.sources[s.config.key] === s else { return }
            s.busy = false
            if let failure {
                self.handleFailure(s, failure, what: "resolve retry")
                if s.stopped == nil { s.resolveRetryAt = s.blockedUntil }
            } else {
                self.noteSuccess(s)
            }
            self.tick()
        }
    }

    /// The channels a source is offered: those no earlier source matched.
    private func reached(_ s: SourceState) -> [RadioChannelDescriptor] {
        guard let config, let channels else { return [] }
        let earlier = Set(config.sources.prefix { $0.key != s.key }.map(\.key))
        return channels.filter { c in
            guard let a = assignments[c.key] else { return true }
            return !earlier.contains(a.source)
        }
    }

    private func resolve(_ s: SourceState, _ chans: [RadioChannelDescriptor]) async -> Result<RadioMetadataResolveAnswer, RadioMetadataFailure> {
        if let f = await ensureHello(s) { return .failure(f) }
        var answer = RadioMetadataResolveAnswer(catalog: nil, matches: [:])
        let size = max(s.info?.maxIDs ?? 500, 1)
        var start = 0
        while start < chans.count {
            let chunk = Array(chans[start..<min(start + size, chans.count)])
            if let f = await resolveBatch(s, chunk, into: &answer) { return .failure(f) }
            start += size
        }
        return .success(answer)
    }

    private func resolveBatch(_ s: SourceState, _ chans: [RadioChannelDescriptor],
                              into answer: inout RadioMetadataResolveAnswer) async -> RadioMetadataFailure? {
        let body = RadioMetadataResolveAnswer.requestBody(chans)
        switch await send(s, method: "POST", path: "/v1/resolve", body: body) {
        case .failure(.status(413, _, _)) where chans.count > 1:
            let half = chans.count / 2
            if let f = await resolveBatch(s, Array(chans[..<half]), into: &answer) { return f }
            return await resolveBatch(s, Array(chans[half...]), into: &answer)
        case .failure(let f):
            return f
        case .success(let resp):
            guard let a = RadioMetadataResolveAnswer.parse(resp.body, keys: chans.map(\.key)) else { return .unexpectedBody }
            answer.matches.merge(a.matches) { _, new in new }
            if let c = a.catalog { answer.catalog = c }
            return nil
        }
    }

    // MARK: Hello (section 4.1)

    /// `GET /v1` once per app session before anything else goes to a
    /// source. Nil on success.
    private func ensureHello(_ s: SourceState) async -> RadioMetadataFailure? {
        if s.info != nil { return nil }
        if let t = s.helloTask { return await t.value }
        let task = Task { [weak self] () -> RadioMetadataFailure? in
            guard let self else { return .cancelled }
            switch await self.send(s, method: "GET", path: "/v1", body: nil) {
            case .failure(let f):
                return f
            case .success(let resp):
                guard let info = RadioMetadataServiceInfo.parse(resp.body) else { return .unexpectedBody }
                s.info = info
                self.log("[RADIO-META] \(s.key.prefix(8)): \(info.name ?? "service") \(info.version ?? ""), transports=\(info.transports.joined(separator: ",")) min_poll=\(info.minPollSeconds) max_ids=\(info.maxIDs) max_history=\(info.maxHistorySeconds)")
                return nil
            }
        }
        s.helloTask = task
        let f = await task.value
        s.helloTask = nil
        return f
    }

    // MARK: Failures (section 4.5)

    private func handleFailure(_ s: SourceState, _ f: RadioMetadataFailure, what: String) {
        if f == .cancelled { return }
        s.failures += 1
        s.lastFailure = f
        var wait = RadioMetadataRules.backoff(failures: s.failures)
        switch f {
        case .status(400, _, _): s.stopped = .badRequest
        case .status(401, _, _), .status(403, _, _): s.stopped = .refused
        case .status(429, _, let ra):
            if let ra {
                wait = max(ra, 1)
                s.retryAfterUntil = max(s.retryAfterUntil ?? .distantPast, clock().addingTimeInterval(wait))
            }
        default: break
        }
        if let stop = s.stopped {
            closeStream(s)
            log("[RADIO-META] \(s.key.prefix(8)): \(what) failed (\(f.logDescription)); stopped (\(stop == .refused ? "token refused" : "bad request"))")
            onChange?()
            return
        }
        s.backoffUntil = clock().addingTimeInterval(wait)
        log("[RADIO-META] \(s.key.prefix(8)): \(what) failed (\(f.logDescription)); retrying in \(Int(wait))s")
    }

    /// A 400 stop ends when the settings or channel descriptors change
    /// (section 4.5). A source that failed its last pass asks again at
    /// once; its success runs the whole pass again (noteSuccess).
    private func liftBadRequest(_ s: SourceState) {
        guard s.stopped == .badRequest else { return }
        s.stopped = nil
        if s.failedLastPass { s.resolveRetryAt = clock() }
    }

    private func noteSuccess(_ s: SourceState, duringPass: Bool = false) {
        s.failures = 0
        s.backoffUntil = nil
        if let until = s.retryAfterUntil, until > clock() { return }
        s.retryAfterUntil = nil
        s.lastFailure = nil
        // The first success from a source that failed in the last pass runs
        // the whole pass again, so priority comes back (section 4.2).
        if s.failedLastPass, !duringPass {
            s.failedLastPass = false
            if passDue == nil { passDue = "a source answers again" }
        }
    }

    // MARK: Listening and browsing (section 5.3)

    private func currentLag() -> TimeInterval {
        guard let lag = lagProvider?(), lag.isFinite else { return 0 }
        return max(lag, 0)
    }

    private func minimumGap(_ s: SourceState) -> TimeInterval {
        RadioMetadataRules.minimumGap(minRefresh: config?.minRefreshSeconds ?? 30, minPoll: s.minPoll, lowPower: lowPower)
    }

    private func usesStream(_ s: SourceState) -> Bool {
        (config?.liveUpdates ?? false) && !lowPower && !s.pollOnly && (s.info?.offersSSE ?? false)
    }

    private func service(_ s: SourceState, listening station: String?, now: Date) {
        let browseDue = isBrowsing && !s.browseIDs.isEmpty && (s.nextBrowseAt ?? .distantPast) <= now
        if station == nil { closeStream(s) }
        guard station != nil || browseDue, s.stopped == nil else { return }
        if let until = s.blockedUntil, until > now { return }
        if s.info == nil {
            if !s.busy, s.helloTask == nil { startHello(s) }
            return
        }
        let lag = station == nil ? 0 : currentLag()
        let t = RadioMetadataRules.onAirTime(now: now, delay: s.config.delaySeconds, lag: lag)
        var listenDue: Date?
        if let station, !gone.contains(StationKey(source: s.key, id: station)), now.timeIntervalSince(t) <= TimeInterval(s.maxHistory) {
            let h = held[StationKey(source: s.key, id: station)]
            let needsOlder = h.map { $0.from > t } ?? false
            if usesStream(s) {
                serviceStream(s, station: station, t: t, lag: lag, needsOlder: needsOlder, now: now)
            } else {
                closeStream(s)
                var due = h == nil ? Date.distantPast : (s.nextPollAt ?? .distantPast)
                if needsOlder, let last = s.lastPollAt { due = min(due, last.addingTimeInterval(minimumGap(s))) }
                listenDue = due
            }
        } else {
            closeStream(s)
        }
        guard !s.busy, s.historyWaiters == 0 else { return }
        if let until = s.blockedUntil, until > now { return }
        if let last = s.lastPollAt, last.addingTimeInterval(TimeInterval(s.minPoll)) > now { return }
        // If browsing would delay a listening poll, merge both at its deadline.
        if let due = listenDue, due > now, due.timeIntervalSince(now) < TimeInterval(s.minPoll) { return }
        let listeningID = (listenDue ?? .distantFuture) <= now ? station : nil
        var ids = listeningID.map { [$0] } ?? []
        if browseDue, s.config.delaySeconds <= s.maxHistory {
            // The listening station has its own clock or a live stream. Other
            // channels pointing to the same station share its held history.
            ids += s.browseIDs.filter { $0 != station && !gone.contains(StationKey(source: s.key, id: $0)) }.sorted()
        }
        guard !ids.isEmpty else { return }
        startPoll(s, ids: ids, listening: listeningID, browsing: browseDue, lag: listeningID == nil ? 0 : lag, now: now)
    }

    private func serviceStream(_ s: SourceState, station: String, t: Date, lag: TimeInterval, needsOlder: Bool, now: Date) {
        if let st = s.stream {
            if st.station != station || st.delay != s.config.delaySeconds || (st.opened && needsOlder) {
                closeStream(s)
                s.reconnectAt = nil
            } else {
                let activity = st.opened ? st.lastActivity : st.connectedAt
                if now.timeIntervalSince(activity) >= RadioMetadataRules.streamTimeout { endStream(s, st, failure: .timedOut) }
                return
            }
        }
        if (s.reconnectAt ?? .distantPast) <= now {
            connect(s, station: station, t: t, lag: lag, now: now)
        }
    }

    private func startHello(_ s: SourceState) {
        s.busy = true
        let gen = generation
        Task { [weak self] in
            guard let self else { return }
            let f = await self.ensureHello(s)
            guard gen == self.generation, self.sources[s.config.key] === s else { return }
            s.busy = false
            if let f { self.handleFailure(s, f, what: "service info") } else { self.noteSuccess(s) }
            self.onChange?()
            self.tick()
        }
    }

    private func knownFor(_ s: SourceState, station: String, t: Date) -> [String: String] {
        guard let h = held[StationKey(source: s.key, id: station)], let rev = h.rev, h.from <= t else { return [:] }
        return [station: rev]
    }

    private func startPoll(_ s: SourceState, ids: [String], listening: String?, browsing: Bool, lag: TimeInterval, now: Date) {
        let window = RadioMetadataRules.historySeconds(delay: s.config.delaySeconds, lag: lag, maxHistory: s.maxHistory)
        var known: [String: String] = [:]
        for id in ids {
            let t = RadioMetadataRules.onAirTime(now: now, delay: s.config.delaySeconds, lag: id == listening ? lag : 0)
            if let h = held[StationKey(source: s.key, id: id)], h.from <= t { known[id] = h.rev }
        }
        s.busy = true
        s.lastPollAt = now
        let gen = generation
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.poll(s, ids: ids, known: known, window: window, gen: gen)
            guard gen == self.generation, self.sources[s.config.key] === s else { return }
            s.busy = false
            switch outcome {
            case .success(let pollAfter):
                self.noteSuccess(s)
                let interval = RadioMetadataRules.pollInterval(pollAfter: pollAfter, minRefresh: self.config?.minRefreshSeconds ?? 30,
                                                               minPoll: s.minPoll, lowPower: self.lowPower)
                if let listening, let key = self.listeningKey, self.assignments[key]?.match.id == listening {
                    s.interval = interval
                    s.nextPollAt = self.clock().addingTimeInterval(interval)
                }
                if browsing {
                    let gap = max(interval, self.lowPower ? 120 : 60)
                    s.browseInterval = gap
                    s.nextBrowseAt = self.clock().addingTimeInterval(gap)
                }
            case .failure(let f):
                self.handleFailure(s, f, what: "now playing")
                if listening != nil { s.nextPollAt = s.blockedUntil }
                if browsing { s.nextBrowseAt = s.blockedUntil }
            }
            self.onChange?()
            self.tick()
        }
    }

    /// One now-playing round for `ids`, applied batch by batch so a batch's
    /// stations have their success even when a later one fails. Returns the
    /// largest `poll_after`.
    private func poll(_ s: SourceState, ids: [String], known: [String: String], window: Int,
                      gen: Int) async -> Result<Int, RadioMetadataFailure> {
        var pollAfter = 0
        let size = max(s.info?.maxIDs ?? 500, 1)
        var start = 0
        while start < ids.count {
            // Listening is first. Leave the next browsing round due when
            // the list disappears partway through a large playlist.
            if start > 0, !isBrowsing { return .failure(.cancelled) }
            let chunk = Array(ids[start..<min(start + size, ids.count)])
            if let f = await pollBatch(s, chunk, known: known, window: window, gen: gen, pollAfter: &pollAfter) { return .failure(f) }
            start += size
        }
        return .success(pollAfter)
    }

    private func pollBatch(_ s: SourceState, _ ids: [String], known: [String: String], window: Int, gen: Int,
                           pollAfter: inout Int) async -> RadioMetadataFailure? {
        var bknown: [String: String] = [:]
        for id in ids { bknown[id] = known[id] }
        let body = RadioMetadataNowPlayingAnswer.requestBody(ids: ids, known: bknown, historySeconds: window)
        switch await send(s, method: "POST", path: "/v1/nowplaying", body: body) {
        case .failure(.status(413, _, _)) where ids.count > 1:
            let half = ids.count / 2
            if let f = await pollBatch(s, Array(ids[..<half]), known: known, window: window, gen: gen, pollAfter: &pollAfter) { return f }
            return await pollBatch(s, Array(ids[half...]), known: known, window: window, gen: gen, pollAfter: &pollAfter)
        case .failure(let f):
            return f
        case .success(let resp):
            guard let answer = RadioMetadataNowPlayingAnswer.parse(resp.body) else { return .unexpectedBody }
            guard gen == generation, sources[s.config.key] === s else { return .cancelled }
            if !answer.pollAfterValid { log("[RADIO-META] \(s.key.prefix(8)): answer without a valid poll_after") }
            pollAfter = max(pollAfter, answer.pollAfter)
            checkCatalog(s, answer.catalog)
            apply(s, ids: ids, updates: answer.channels, window: window, streamed: false, known: bknown)
            return nil
        }
    }

    /// Compared only when present (section 4.2). The value seen becomes the
    /// one resolved against, so a service whose resolve answers carry no
    /// catalog cannot cause a pass on every poll.
    private func checkCatalog(_ s: SourceState, _ catalog: String?) {
        guard let catalog, catalog != s.catalog else { return }
        s.catalog = catalog
        if passDue == nil { passDue = "a catalog changed" }
    }

    /// `known` is what a full answer (a poll, or a stream's first event) was
    /// asked with: there a station outside `known` must be present. Nil for
    /// a stream's later events, which carry only changes.
    private func apply(_ s: SourceState, ids: [String], updates: [String: RadioStationUpdate], window: Int,
                       streamed: Bool, known: [String: String]?) {
        let now = clock()
        for id in ids {
            let k = StationKey(source: s.key, id: id)
            switch updates[id] {
            case nil:
                if let known, known[id] == nil {
                    log("[RADIO-META] \(s.key.prefix(8)): \(id) left out of a full answer")
                    continue
                }
                if var h = held[k] {
                    h.success = now
                    h.streamed = streamed
                    held[k] = h
                }
            case .noSuchStation?:
                held[k] = nil
                gone.insert(k)
                log("[RADIO-META] \(s.key.prefix(8)): \(id) is null: no such station")
                if let last = lastNullPass, now.timeIntervalSince(last) < RadioMetadataRules.nullResolveEvery {
                    if nullPassAt == nil { nullPassAt = last.addingTimeInterval(RadioMetadataRules.nullResolveEvery) }
                } else {
                    lastNullPass = now
                    if passDue == nil { passDue = "a station is gone" }
                }
            case .invalid(let why)?:
                log("[RADIO-META] \(s.key.prefix(8)): entry for \(id) is not valid: \(why)")
            case .entry(let e)?:
                held[k] = Held(rev: e.rev, tracks: e.tracks, from: now.addingTimeInterval(-TimeInterval(window)),
                               success: now, streamed: streamed)
            }
        }
    }

    // MARK: Live updates (sections 4.4 and 5.3)

    private func connect(_ s: SourceState, station: String, t: Date, lag: TimeInterval, now: Date) {
        let window = RadioMetadataRules.historySeconds(delay: s.config.delaySeconds, lag: lag, maxHistory: s.maxHistory)
        let known = knownFor(s, station: station, t: t)
        streamGen += 1
        let st = StreamState(gen: streamGen, station: station, window: window, delay: s.config.delaySeconds, known: known, at: now)
        s.stream = st
        s.lastPollAt = now
        let body = RadioMetadataNowPlayingAnswer.requestBody(ids: [station], known: known, historySeconds: window)
        let request = RadioMetadataRequest.make(base: s.config.url, path: "/v1/events", method: "POST", body: body,
                                                token: s.config.token, userAgent: userAgent,
                                                timeout: RadioMetadataRules.streamTimeout, accept: "text/event-stream")
        let gen = st.gen
        let key = s.key
        let transport = self.transport
        log("[RADIO-META] \(key.prefix(8)): opening a stream for \(station)")
        st.task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let resp = try await transport.openStream(request)
                guard let self else { return }
                guard resp.status == 200 else {
                    self.streamEnded(key, gen, .from(status: resp.status, headers: resp.headers, body: resp.body))
                    return
                }
                guard (resp.header("content-type") ?? "").lowercased().hasPrefix("text/event-stream"), let lines = resp.lines else {
                    self.streamEnded(key, gen, .unexpectedBody)
                    return
                }
                var parser = RadioMetadataSSEParser()
                for try await line in lines {
                    if Task.isCancelled { return }
                    self.streamLine(key, gen, parser.feed(line))
                }
                self.streamEnded(key, gen, nil)
            } catch {
                self?.streamEnded(key, gen, .from(error))
            }
        }
    }

    private func streamLine(_ key: String, _ gen: Int, _ item: RadioMetadataSSEParser.Item?) {
        guard let s = sources[key], let st = s.stream, st.gen == gen else { return }
        let now = clock()
        guard let item else {
            if st.opened { st.lastActivity = now }
            return
        }
        switch item {
        case .retry(let ms):
            s.streamRetry = max(TimeInterval(ms) / 1000, 0.5)
        case .comment:
            // A ping keeps an open stream, and its station's data, alive.
            guard st.opened else { return }
            st.lastActivity = now
            let k = StationKey(source: s.key, id: st.station)
            if var h = held[k] {
                h.success = now
                h.streamed = true
                held[k] = h
            }
        case .event(let name, let data):
            if st.opened { st.lastActivity = now }
            guard name == "nowplaying" else { return }
            guard let o = RadioMetadataJSON.object(Data(data.utf8)),
                  let answer = RadioMetadataNowPlayingAnswer.parse(object: o) else {
                if st.opened {
                    log("[RADIO-META] \(s.key.prefix(8)): event is not a now-playing answer")
                } else {
                    endStream(s, st, failure: .unexpectedBody)
                }
                return
            }
            if !st.opened {
                switch answer.channels[st.station] {
                case nil where st.known[st.station] == nil, .invalid?:
                    endStream(s, st, failure: .unexpectedBody)
                    return
                default:
                    break
                }
                st.opened = true
                st.lastActivity = now
                s.failedConnects = 0
                noteSuccess(s)
                log("[RADIO-META] \(s.key.prefix(8)): stream open")
                checkCatalog(s, answer.catalog)
                apply(s, ids: [st.station], updates: answer.channels, window: st.window, streamed: true, known: st.known)
            } else {
                checkCatalog(s, answer.catalog)
                apply(s, ids: [st.station], updates: answer.channels, window: st.window, streamed: true, known: nil)
            }
            onChange?()
            tick()
        }
    }

    private func streamEnded(_ key: String, _ gen: Int, _ failure: RadioMetadataFailure?) {
        guard let s = sources[key], let st = s.stream, st.gen == gen else { return }
        endStream(s, st, failure: failure)
    }

    /// A stream ended: an open one reconnects after `retry`; a connect that
    /// never delivered its first event is a failed request (section 4.5),
    /// and three in a row go back to polling (section 5.3).
    private func endStream(_ s: SourceState, _ st: StreamState, failure: RadioMetadataFailure?) {
        guard s.stream === st else { return }
        s.stream = nil
        st.task?.cancel()
        let now = clock()
        if st.opened {
            s.reconnectAt = now.addingTimeInterval(s.streamRetry)
            log("[RADIO-META] \(s.key.prefix(8)): stream closed (\(failure?.logDescription ?? "end")); reconnecting in \(Int(s.streamRetry))s")
        } else {
            s.failedConnects += 1
            handleFailure(s, failure ?? .unexpectedBody, what: "stream connect \(s.failedConnects) of \(RadioMetadataRules.maxFailedConnects)")
            s.reconnectAt = s.blockedUntil
            if s.failedConnects >= RadioMetadataRules.maxFailedConnects {
                s.pollOnly = true
                s.nextPollAt = s.blockedUntil
                log("[RADIO-META] \(s.key.prefix(8)): back to polling")
            }
        }
        tick()
    }

    private func closeStream(_ s: SourceState) {
        guard let st = s.stream else { return }
        s.stream = nil
        st.task?.cancel()
    }

    // MARK: Delay by ear (section 5.1)

    /// Reserve the next polling slot while the sheet waits. An automatic
    /// poll due at the same instant must not move the deadline every time.
    func historyWhenReady(for channelKey: String, waitUntil: (Date) async throws -> Void) async -> Result<[RadioTrack], RadioMetadataHistoryError> {
        guard let a = assignments[channelKey], let s = sources[a.source] else { return .failure(.noMatch) }
        s.historyWaiters += 1
        defer {
            s.historyWaiters -= 1
            tick()
        }
        while !Task.isCancelled, sources[a.source] === s, assignments[channelKey] == a {
            let result = await history(for: channelKey)
            guard case .failure(.waiting(let until)) = result else { return result }
            do { try await waitUntil(until) } catch { break }
        }
        return .failure(.failed(.cancelled))
    }

    /// Every track the channel's source holds within its
    /// `max_history_seconds`, newest first. Like any request it waits for
    /// the section 4.5 rules: never to a stopped source, never during its
    /// backoff or `Retry-After`, and no sooner than `min_poll_seconds` after
    /// the last now-playing request.
    func history(for channelKey: String) async -> Result<[RadioTrack], RadioMetadataHistoryError> {
        guard let a = assignments[channelKey], let s = sources[a.source] else { return .failure(.noMatch) }
        if let stop = s.stopped { return .failure(.stopped(stop)) }
        let ready = historyRefreshAvailableAt(for: channelKey)
        if ready > clock() { return .failure(.waiting(until: ready)) }
        if let f = await ensureHello(s) {
            handleFailure(s, f, what: "service info")
            return .failure(s.stopped.map { .stopped($0) } ?? .failed(f))
        }
        guard !Task.isCancelled, sources[a.source] === s, assignments[channelKey] == a else { return .failure(.failed(.cancelled)) }
        if let stop = s.stopped { return .failure(.stopped(stop)) }
        // A shared hello may have resumed another caller first.
        let afterHello = historyRefreshAvailableAt(for: channelKey)
        if afterHello > clock() { return .failure(.waiting(until: afterHello)) }
        let window = s.maxHistory
        s.lastPollAt = clock()
        var pollAfter = 0
        if let f = await pollBatch(s, [a.match.id], known: [:], window: window, gen: generation, pollAfter: &pollAfter) {
            handleFailure(s, f, what: "history")
            return .failure(s.stopped.map { .stopped($0) } ?? .failed(f))
        }
        noteSuccess(s)
        onChange?()
        // A null answer: the station is gone.
        guard let h = held[StationKey(source: s.key, id: a.match.id)] else { return .failure(.noMatch) }
        return .success(h.tracks.sorted { $0.startedAt > $1.startedAt })
    }

    /// When the Delay sheet may ask: after the source's backoff or
    /// `Retry-After`, and `min_poll_seconds` after its last now-playing
    /// request.
    func historyRefreshAvailableAt(for channelKey: String) -> Date {
        guard let a = assignments[channelKey], let s = sources[a.source] else { return .distantPast }
        var at = s.lastPollAt.map { $0.addingTimeInterval(TimeInterval(s.minPoll)) } ?? .distantPast
        if let until = s.blockedUntil, until > at { at = until }
        return at
    }

    // MARK: Test (section 5.1)

    /// `GET /v1` against every source as a fresh session, then a full
    /// resolve pass. One report per source, in order.
    func runTest() async -> [RadioMetadataSourceReport] {
        guard let config else { return [] }
        for s in sources.values {
            if let until = s.retryAfterUntil, until > clock() { continue }
            s.info = nil
            s.stopped = nil
            s.failures = 0
            s.backoffUntil = nil
            s.lastFailure = nil
            s.pollOnly = false
            s.failedConnects = 0
        }
        for sc in config.sources {
            guard let s = sources[sc.key] else { continue }
            if let until = s.retryAfterUntil, until > clock() { continue }
            if let f = await ensureHello(s) { handleFailure(s, f, what: "service info") }
        }
        if let p = passTask { await p.value }
        if channels != nil {
            await startPass("Test").value
        }
        return self.config?.sources.compactMap { report(sourceKey: $0.key) } ?? []
    }

    /// One `GET /v1`, outside any session: what Settings reports when a
    /// source's URL or token is saved (section 4.1).
    nonisolated static func probeInfo(transport: RadioMetadataTransport, url: URL, token: String?,
                                      userAgent: String) async -> Result<RadioMetadataServiceInfo, RadioMetadataFailure> {
        let request = RadioMetadataRequest.make(base: url, path: "/v1", method: "GET", body: nil, token: token,
                                                userAgent: userAgent, timeout: RadioMetadataRules.requestTimeout)
        do {
            let resp = try await transport.send(request)
            guard resp.status == 200 else { return .failure(.from(status: resp.status, headers: resp.headers, body: resp.body)) }
            guard let info = RadioMetadataServiceInfo.parse(resp.body) else { return .failure(.unexpectedBody) }
            return .success(info)
        } catch {
            return .failure(.from(error))
        }
    }

    // MARK: Plumbing

    private func send(_ s: SourceState, method: String, path: String, body: Data?) async -> Result<RadioMetadataHTTPResponse, RadioMetadataFailure> {
        // Recheck before every batch, including a 413 split or a request
        // resumed after a shared hello. An ID can already name a new URL.
        guard !Task.isCancelled, sources[s.key] === s, s.stopped == nil else { return .failure(.cancelled) }
        if let until = s.retryAfterUntil, until > clock() { return .failure(.cancelled) }
        let request = RadioMetadataRequest.make(base: s.config.url, path: path, method: method, body: body,
                                                token: s.config.token, userAgent: userAgent,
                                                timeout: RadioMetadataRules.requestTimeout)
        let id = UUID()
        let task = Task { [transport] in
            try Task.checkCancellation()
            return try await transport.send(request)
        }
        s.requests[id] = task
        defer { s.requests[id] = nil }
        do {
            let resp = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard !Task.isCancelled, sources[s.key] === s else { return .failure(.cancelled) }
            guard resp.status == 200 else { return .failure(.from(status: resp.status, headers: resp.headers, body: resp.body)) }
            return .success(resp)
        } catch {
            return .failure(.from(error))
        }
    }

    @discardableResult
    private func setChannels(_ new: [RadioChannelDescriptor]?) -> Bool {
        guard new != channels else { return false }
        let fp = new.map(Self.fingerprint)
        let changed = fp != channelsFP
        channels = new
        channelsFP = fp
        if let new {
            let keys = Set(new.map(\.key))
            assignments = assignments.filter { keys.contains($0.key) }
        }
        return changed
    }

    private static func fingerprint(_ channels: [RadioChannelDescriptor]) -> String {
        var h = SHA256()
        for f in channels.map(\.fingerprint).sorted() {
            h.update(data: Data(f.utf8))
            h.update(data: Data([0xFF]))
        }
        return h.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func sourcesFingerprint() -> String {
        (config?.sources ?? []).map { "\($0.key)\n\($0.identity)" }.joined(separator: "\n\n")
    }

    private func dropSource(_ key: String) {
        guard let s = sources.removeValue(forKey: key) else { return }
        cancelRequests(s)
        held = held.filter { $0.key.source != key }
        gone = gone.filter { $0.source != key }
        assignments = assignments.filter { $0.value.source != key }
    }

    private func cancelRequests(_ s: SourceState) {
        closeStream(s)
        s.helloTask?.cancel()
        for request in s.requests.values { request.cancel() }
    }

    private func resetAll() {
        generation += 1
        for s in sources.values { cancelRequests(s) }
        passTask?.cancel()
        passTask = nil
        cancelWake()
        sources = [:]
        assignments = [:]
        held = [:]
        gone = []
        passDue = nil
        lastPassAt = nil
        lastNullPass = nil
        nullPassAt = nil
        resolvedSourcesFP = nil
        resolvedChannelsFP = nil
    }

    private func loadCache() {
        guard let config, let cache = cacheStore?.load(playlistID: config.playlistID) else { return }
        for (key, c) in cache.sources {
            guard let s = sources[key], s.config.identity == c.identity else { continue }
            s.lastGood = c.lastGood
            s.catalog = c.catalog
            s.failedLastPass = c.failedLastPass
            if c.failedLastPass { s.resolveRetryAt = clock() }
        }
        assignments = cache.assignments.filter { a in
            guard let s = sources[a.value.source], let c = cache.sources[a.value.source] else { return false }
            return s.config.identity == c.identity
        }
        if let channels {
            let keys = Set(channels.map(\.key))
            assignments = assignments.filter { keys.contains($0.key) }
        }
        lastPassAt = cache.passAt
        resolvedSourcesFP = cache.sourcesFingerprint
        resolvedChannelsFP = cache.channelsFingerprint
        log("[RADIO-META] cached matches: \(assignments.count)")
    }

    private func persist() {
        guard let config, let cacheStore else { return }
        var cache = RadioMetadataResolveCache(passAt: lastPassAt ?? clock(), sourcesFingerprint: resolvedSourcesFP ?? "",
                                              channelsFingerprint: resolvedChannelsFP ?? "", assignments: assignments, sources: [:])
        for (key, s) in sources {
            cache.sources[key] = .init(identity: s.config.identity, catalog: s.catalog, failedLastPass: s.failedLastPass, lastGood: s.lastGood)
        }
        cacheStore.save(cache, playlistID: config.playlistID)
    }
}
