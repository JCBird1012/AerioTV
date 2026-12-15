//  RadioMetadataSettings.swift
//  Aerio
//
//  Radio metadata sources, pure: a playlist's `radioMetadata` object
//  (docs/RadioMetadataSource.md section 5.2) and the numbers and rules of
//  sections 4.5, 5.1, 5.3, and 5.4 that do not need any state.
//
//  Pure: no UIKit, no SwiftData, no singletons.

import Foundation

// MARK: - The radioMetadata object (section 5.2)

struct RadioMetadataSource: Equatable, Hashable, Sendable, Identifiable {
    /// UUID string made when the source is added; the same on every device.
    /// Compared without case (Apple writes uppercase, Android lowercase).
    var id: String
    var url: String
    var delaySeconds: Int

    init(id: String = UUID().uuidString, url: String, delaySeconds: Int = 0) {
        self.id = id
        self.url = url
        self.delaySeconds = RadioMetadataSettings.clampDelay(delaySeconds)
    }

    /// The id as the Keychain and caches key it, so case never splits a
    /// source from its token.
    var key: String { id.lowercased() }
}

struct RadioMetadataSettings: Equatable, Sendable {
    static let minRefreshChoices = [15, 30, 60, 120]
    static let defaultMinRefreshSeconds = 30
    static let maxDelaySeconds = 300

    /// Priority order. Empty means off.
    var sources: [RadioMetadataSource] = []
    var minRefreshSeconds = RadioMetadataSettings.defaultMinRefreshSeconds
    var liveUpdates = false

    var isOn: Bool { !sources.isEmpty }

    static func clampDelay(_ s: Int) -> Int { min(max(s, 0), maxDelaySeconds) }

    /// The wire object. Key order is fixed so equal settings encode equally.
    var jsonObject: [String: Any] {
        [
            "sources": sources.map { ["id": $0.id, "url": $0.url, "delaySeconds": $0.delaySeconds] as [String: Any] },
            "minRefreshSeconds": minRefreshSeconds,
            "liveUpdates": liveUpdates,
        ]
    }

    var jsonData: Data {
        (try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// Reads a present object. A field that is missing or of the wrong type
    /// takes its default (section 5.2), and a source without an id or a URL
    /// is dropped, as is a second source with the same id.
    init(jsonObject o: [String: Any]) {
        var seen = Set<String>()
        for raw in (o["sources"] as? [Any]) ?? [] {
            guard let s = raw as? [String: Any],
                  let id = RadioMetadataJSON.string(s["id"]),
                  let url = RadioMetadataJSON.string(s["url"]),
                  seen.insert(id.lowercased()).inserted else { continue }
            sources.append(RadioMetadataSource(id: id, url: url, delaySeconds: RadioMetadataJSON.int(s["delaySeconds"]) ?? 0))
        }
        if let m = RadioMetadataJSON.int(o["minRefreshSeconds"]), Self.minRefreshChoices.contains(m) {
            minRefreshSeconds = m
        }
        if let b = o["liveUpdates"] as? NSNumber, CFGetTypeID(b) == CFBooleanGetTypeID() {
            liveUpdates = b.boolValue
        }
    }

    init(sources: [RadioMetadataSource] = [], minRefreshSeconds: Int = RadioMetadataSettings.defaultMinRefreshSeconds, liveUpdates: Bool = false) {
        self.sources = sources
        self.minRefreshSeconds = Self.minRefreshChoices.contains(minRefreshSeconds) ? minRefreshSeconds : Self.defaultMinRefreshSeconds
        self.liveUpdates = liveUpdates
    }

    init?(jsonData: Data) {
        guard let o = RadioMetadataJSON.object(jsonData) else { return nil }
        self.init(jsonObject: o)
    }
}

// MARK: - Service URL (sections 3 and 5.1)

enum RadioMetadataURLProblem: Error, Equatable, Sendable {
    case empty
    case notHTTP
    case noHost
    /// A user name or password in the URL: it syncs, so a credential goes
    /// in the token instead (section 3).
    case hasCredentials
}

enum RadioMetadataURL {
    /// The base URL for requests, or why it can't be one. Surrounding spaces
    /// and trailing slashes are dropped; a path (a reverse-proxy prefix) is
    /// kept.
    static func validate(_ raw: String) -> Result<URL, RadioMetadataURLProblem> {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .failure(.empty) }
        guard var comps = URLComponents(string: s), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return .failure(.notHTTP) }
        guard let host = comps.host, !host.isEmpty else { return .failure(.noHost) }
        if comps.user != nil || comps.password != nil { return .failure(.hasCredentials) }
        while comps.percentEncodedPath.hasSuffix("/") { comps.percentEncodedPath.removeLast() }
        guard let url = comps.url else { return .failure(.notHTTP) }
        return .success(url)
    }

    /// The URL for `path` (`/v1`, `/v1/resolve`, ...) under a base URL.
    static func endpoint(_ base: URL, _ path: String) -> URL {
        base.appendingPathComponent(path)
    }

    /// Scheme and port changes can point to a different service on the same host.
    static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty,
              let port = RedirectAuthPolicy.effectivePort(url) else { return nil }
        return "\(scheme)://\(host):\(port)"
    }

    /// Top-level domains on the HSTS preload list, which `URLSession`
    /// always upgrades to HTTPS, so plain `http://` to them fails (section 3).
    static let hstsPreloadedTLDs: Set<String> = [
        "android", "app", "bank", "boo", "chrome", "dad", "day", "dev", "eat", "esq", "fly", "foo",
        "gle", "gmail", "google", "hangout", "how", "ing", "insurance", "meet", "meme", "mov", "new",
        "nexus", "page", "phd", "prof", "rsvp", "search", "soy", "youtube", "zip",
    ]

    /// Whether a plain-HTTP URL points at a domain that HSTS preloading
    /// forces to HTTPS. IP addresses never are.
    static func isPlainHTTPOnHSTSDomain(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased(),
              !host.contains(":"), host.contains(where: { $0.isLetter }),
              let tld = host.split(separator: ".").last else { return false }
        return hstsPreloadedTLDs.contains(String(tld))
    }
}

/// The origin and bearer token travel together in a single Keychain item.
/// The playlist record may arrive before or after that item. Neither a
/// changed record nor an unbound token is proof of a new destination.
enum RadioMetadataToken {
    static func storedValue(_ token: String, for url: URL) -> String? {
        guard let origin = RadioMetadataURL.origin(url), !token.isEmpty else { return nil }
        return String(decoding: RadioMetadataJSON.body(["origin": origin, "token": token]), as: UTF8.self)
    }

    static func read(_ value: String?, for url: URL) -> String? {
        guard let value, let origin = RadioMetadataURL.origin(url),
              let item = RadioMetadataJSON.object(Data(value.utf8)), item["origin"] as? String == origin else { return nil }
        return RadioMetadataJSON.string(item["token"])
    }
}

// MARK: - Rules (sections 4.2, 4.5, 5.1, 5.3, 5.4)

enum RadioMetadataRules {
    /// 5.4: data older than this (plus the poll interval) is stale.
    static let staleAfter: TimeInterval = 600
    /// 5.3: the margin added to Delay plus lag for `history_seconds`.
    static let historyMargin: TimeInterval = 120
    /// 5.3: a stream with nothing for this long is dead (three missed pings),
    /// and a connect without its first event by then has failed.
    static let streamTimeout: TimeInterval = 45
    static let maxFailedConnects = 3
    /// 4.5 backoff.
    static let backoffStart: TimeInterval = 15
    static let backoffMax: TimeInterval = 600
    /// 4.5: the longest `Retry-After` honoured, so a nonsense value cannot
    /// park a source for years or overflow a timer.
    static let maxRetryAfter: TimeInterval = 86_400
    /// 4.2: a `null` station resolves again at most this often per playlist.
    static let nullResolveEvery: TimeInterval = 600
    /// 4.2: a full pass at least this often.
    static let passEvery: TimeInterval = 86_400
    /// 4.4: reconnect after a closed stream when the service sent no `retry`.
    static let defaultRetry: TimeInterval = 5
    static let requestTimeout: TimeInterval = 30

    /// The wait after the n-th failure in a row (1 based): 15 s, doubling,
    /// at most 10 minutes (section 4.5).
    static func backoff(failures: Int) -> TimeInterval {
        let n = max(failures, 1) - 1
        return min(backoffStart * pow(2, Double(min(n, 10))), backoffMax)
    }

    /// The listening poll interval (section 5.3), doubled under battery saver.
    static func pollInterval(pollAfter: Int, minRefresh: Int, minPoll: Int, lowPower: Bool) -> TimeInterval {
        TimeInterval(max(pollAfter, minRefresh, minPoll)) * (lowPower ? 2 : 1)
    }

    /// The shortest wait between requests to a source when `poll_after` does
    /// not apply: a refetch of older history (section 5.3).
    static func minimumGap(minRefresh: Int, minPoll: Int, lowPower: Bool) -> TimeInterval {
        TimeInterval(max(minRefresh, minPoll)) * (lowPower ? 2 : 1)
    }

    /// `history_seconds` a station needs: Delay plus lag plus 120, clamped to
    /// `max_history_seconds` (section 5.3).
    static func historySeconds(delay: Int, lag: TimeInterval, maxHistory: Int) -> Int {
        let need = Int((TimeInterval(delay) + max(lag, 0) + historyMargin).rounded(.up))
        return min(need, max(maxHistory, 0))
    }

    /// The moment the audio being heard went out on air (section 5.4).
    static func onAirTime(now: Date, delay: Int, lag: TimeInterval) -> Date {
        now.addingTimeInterval(-TimeInterval(delay) - max(lag, 0))
    }

    /// The newest track on air at `t`: started at or before `t`, and either
    /// not ended or ended after `t` (section 5.4).
    static func pick(_ tracks: [RadioTrack], at t: Date) -> RadioTrack? {
        var best: RadioTrack?
        for tr in tracks where tr.startedAt <= t && (tr.endedAt.map { $0 > t } ?? true) {
            if best == nil || tr.startedAt > best!.startedAt { best = tr }
        }
        return best
    }

    /// Whether held data is stale (section 5.4). `pollInterval` is the
    /// station's current interval when it is polled, nil when streamed.
    static func isStale(lastSuccess: Date, now: Date, pollInterval: TimeInterval?) -> Bool {
        now.timeIntervalSince(lastSuccess) > staleAfter + (pollInterval ?? 0)
    }

    /// The Delay set by ear (section 5.1): the time the sheet opened, minus
    /// the picked track's start, minus the lag then, rounded and clamped.
    static func delayByEar(openedAt: Date, startedAt: Date, lag: TimeInterval) -> Int {
        let d = openedAt.timeIntervalSince(startedAt) - max(lag, 0)
        return RadioMetadataSettings.clampDelay(Int(d.rounded()))
    }
}
