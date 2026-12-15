// Radio metadata source client tests (docs/RadioMetadataSource.md). The
// engine runs against FakeService, an in-memory service that follows the
// contract (known and rev, catalog, errors), with a clock the tests move.

import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL \(line): \(msg)") }
}

func eq<T: Equatable>(_ a: T, _ b: T, _ msg: String, line: Int = #line) {
    check(a == b, "\(msg): expected \(b), got \(a)", line: line)
}

let t0 = Date(timeIntervalSince1970: 1_797_000_000)

func iso(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: d)
}

// MARK: - Fakes

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

struct Req {
    var method: String
    var path: String
    var body: [String: Any]
    var auth: String?
}

/// One service. Matching is by exact channel name.
final class FakeService: @unchecked Sendable {
    var infoBody = #"{"name":"fake","version":"1.0","transports":["poll","sse"],"min_poll_seconds":10,"max_ids":500,"max_history_seconds":900}"#
    var stations: [String: String] = [:]
    var catalog: String? = "c1"
    /// Station id to its entry JSON, or "null".
    var entries: [String: String] = [:]
    var revs: [String: String] = [:]
    var pollAfter = "24"
    /// Path to queued failures (status, body, headers), used first.
    var queued: [String: [(Int, String, [String: String])]] = [:]
    var sticky: [String: (Int, String, [String: String])] = [:]
    var tooManyAbove: Int?
    var requests: [Req] = []
    var streams: [(URLRequest) -> RadioMetadataStreamResponse] = []

    func count(_ path: String) -> Int { requests.filter { $0.path == path }.count }

    func answer(_ request: URLRequest) -> RadioMetadataHTTPResponse {
        let path = request.url!.path
        let body = request.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        requests.append(Req(method: request.httpMethod ?? "GET", path: path, body: body,
                            auth: request.value(forHTTPHeaderField: "Authorization")))
        if var q = queued[path], !q.isEmpty {
            let f = q.removeFirst()
            queued[path] = q
            return RadioMetadataHTTPResponse(status: f.0, headers: f.2, body: Data(f.1.utf8))
        }
        if let f = sticky[path] { return RadioMetadataHTTPResponse(status: f.0, headers: f.2, body: Data(f.1.utf8)) }
        func ok(_ s: String) -> RadioMetadataHTTPResponse { RadioMetadataHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(s.utf8)) }
        switch path {
        case "/v1":
            return ok(infoBody)
        case "/v1/resolve":
            let chans = body["channels"] as? [[String: Any]] ?? []
            if let m = tooManyAbove, chans.count > m {
                return RadioMetadataHTTPResponse(status: 413, headers: [:], body: Data(#"{"error":"too_many_ids"}"#.utf8))
            }
            var out: [String: Any] = [:]
            for c in chans {
                let key = c["key"] as! String
                let name = c["name"] as! String
                out[key] = stations[name].map { ["id": $0, "name": name, "logo_url": "https://logo.test/\($0).png"] as [String: Any] } ?? NSNull()
            }
            var o: [String: Any] = ["channels": out]
            if let catalog { o["catalog"] = catalog }
            return ok(String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!)
        case "/v1/nowplaying":
            let ids = body["ids"] as? [String] ?? []
            let known = body["known"] as? [String: String] ?? [:]
            var parts: [String] = []
            for id in ids {
                if let rev = revs[id], known[id] == rev { continue }
                parts.append("\"\(id)\":\(entries[id] ?? "null")")
            }
            var s = "{\"poll_after\":\(pollAfter),\"channels\":{\(parts.joined(separator: ","))}"
            if let catalog { s += ",\"catalog\":\"\(catalog)\"" }
            return ok(s + "}")
        default:
            return RadioMetadataHTTPResponse(status: 404, headers: [:], body: Data("<html>".utf8))
        }
    }
}

/// Routes by host to a FakeService.
final class Router: RadioMetadataTransport, @unchecked Sendable {
    private let lock = NSLock()
    var services: [String: FakeService] = [:]

    func send(_ request: URLRequest) async throws -> RadioMetadataHTTPResponse {
        guard let r = lock.withLock({ services[request.url!.host!]?.answer(request) }) else { throw URLError(.cannotConnectToHost) }
        return r
    }

    func openStream(_ request: URLRequest) async throws -> RadioMetadataStreamResponse {
        let r: RadioMetadataStreamResponse? = lock.withLock {
            guard let svc = services[request.url!.host!] else { return nil }
            let body = request.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
            svc.requests.append(Req(method: "POST", path: request.url!.path, body: body, auth: nil))
            guard !svc.streams.isEmpty else { return RadioMetadataStreamResponse(status: 503, headers: [:], body: Data(), lines: nil) }
            return svc.streams.removeFirst()(request)
        }
        guard let r else { throw URLError(.cannotConnectToHost) }
        return r
    }
}

/// Hold one answer, even if the caller cancels it, so a test can force the
/// completion order of a configuration change or an overlapping request.
actor PausedTransport: RadioMetadataTransport {
    let router: Router
    let path: String
    private var arrived: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<Void, Never>?
    private var paused = false
    private(set) var wasCancelled = false

    init(_ router: Router, path: String) { self.router = router; self.path = path }

    func waitForRequest() async {
        if !paused { await withCheckedContinuation { arrived = $0 } }
    }

    func release() { response?.resume(); response = nil }

    func send(_ request: URLRequest) async throws -> RadioMetadataHTTPResponse {
        let answer = try await router.send(request)
        if !paused, request.url?.path == path {
            paused = true
            arrived?.resume()
            arrived = nil
            await withCheckedContinuation { response = $0 }
            wasCancelled = Task.isCancelled
        }
        return answer
    }

    func openStream(_ request: URLRequest) async throws -> RadioMetadataStreamResponse {
        try await router.openStream(request)
    }
}

@MainActor final class MemCache: RadioMetadataCacheStore {
    var store: [String: RadioMetadataResolveCache] = [:]
    func load(playlistID: String) -> RadioMetadataResolveCache? { store[playlistID] }
    func save(_ cache: RadioMetadataResolveCache, playlistID: String) { store[playlistID] = cache }
    func remove(playlistID: String) { store[playlistID] = nil }
}

/// A stream whose lines the test pushes.
final class LineFeed: @unchecked Sendable {
    let stream: AsyncThrowingStream<String, Error>
    let cont: AsyncThrowingStream<String, Error>.Continuation
    init() {
        var c: AsyncThrowingStream<String, Error>.Continuation!
        stream = AsyncThrowingStream { c = $0 }
        cont = c
    }
    func send(_ lines: String...) { for l in lines { cont.yield(l) } }
    var response: RadioMetadataStreamResponse {
        RadioMetadataStreamResponse(status: 200, headers: ["content-type": "text/event-stream"], body: Data(), lines: stream)
    }
}

func track(_ title: String, _ start: Date, _ end: Date? = nil, artist: String? = nil, extra: String = "") -> String {
    var s = "{\"title\":\"\(title)\",\"started_at\":\"\(iso(start))\""
    if let end { s += ",\"ended_at\":\"\(iso(end))\"" }
    if let artist { s += ",\"artist\":\"\(artist)\"" }
    return s + extra + "}"
}

func entry(_ rev: String?, _ tracks: [String]) -> String {
    let r = rev.map { "\"rev\":\"\($0)\"," } ?? ""
    return "{\(r)\"tracks\":[\(tracks.joined(separator: ","))]}"
}

func ch(_ key: String, _ name: String, number: String? = nil, group: String? = nil, tvg: String? = nil) -> RadioChannelDescriptor {
    RadioChannelDescriptor(key: key, name: name, number: number, group: group, tvgID: tvg)
}

func src(_ key: String, _ host: String, delay: Int = 0, token: String? = nil) -> RadioMetadataEngineSource {
    RadioMetadataEngineSource(key: key, url: URL(string: "http://\(host)")!, token: token, delaySeconds: delay)
}

func cfg(_ sources: [RadioMetadataEngineSource], minRefresh: Int = 30, live: Bool = false, playlist: String = "P1") -> RadioMetadataEngineConfig {
    RadioMetadataEngineConfig(playlistID: playlist, sources: sources, minRefreshSeconds: minRefresh, liveUpdates: live)
}

/// Lets stream tasks (which hop through the transport off the main actor)
/// deliver what was sent.
func spin() async {
    for _ in 0..<10 {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 3_000_000)
    }
}

// MARK: - Times

do {
    let d = RadioMetadataTime.parse("2026-12-10T15:02:11Z")
    eq(d?.timeIntervalSince1970, 1_796_914_931, "plain Z")
    eq(RadioMetadataTime.parse("2026-12-10T15:02:11.5Z")?.timeIntervalSince1970, 1_796_914_931.5, "fraction")
    eq(RadioMetadataTime.parse("2026-12-10T15:02:11.123456789Z").map { ($0.timeIntervalSince1970 * 1000).rounded() }, 1_796_914_931_123, "nanoseconds")
    eq(RadioMetadataTime.parse("2026-12-10T16:02:11+01:00")?.timeIntervalSince1970, 1_796_914_931, "offset")
    eq(RadioMetadataTime.parse("2026-12-10t15:02:11z")?.timeIntervalSince1970, 1_796_914_931, "lowercase t and z")
    check(RadioMetadataTime.parse("2026-12-10 15:02:11Z") == nil, "space separator rejected")
    check(RadioMetadataTime.parse("2026-12-10T15:02:11") == nil, "no zone rejected")
    check(RadioMetadataTime.parse("2026-13-10T15:02:11Z") == nil, "month 13 rejected")
    check(RadioMetadataTime.parse("2026-12-10T15:02:11.Z") == nil, "empty fraction rejected")
    eq(RadioMetadataTime.parse("1969-12-31T23:59:59Z")?.timeIntervalSince1970, -1, "before the epoch")
    eq(RadioMetadataTime.parse("2000-02-29T00:00:00Z")?.timeIntervalSince1970, 951_782_400, "leap day")
}

// MARK: - Wire

do {
    let info = RadioMetadataServiceInfo.parse(Data("{}".utf8))
    eq(info, RadioMetadataServiceInfo(), "empty object takes every default")
    eq(info?.maxHistorySeconds, 600, "default max_history_seconds")
    check(RadioMetadataServiceInfo.parse(Data("<html>".utf8)) == nil, "HTML is not v1")
    check(RadioMetadataServiceInfo.parse(Data("[]".utf8)) == nil, "array is not v1")
    check(RadioMetadataServiceInfo.parse(Data("null".utf8)) == nil, "null is not v1")
    let full = RadioMetadataServiceInfo.parse(Data(#"{"name":"x","transports":["poll","sse"],"min_poll_seconds":5.0,"max_ids":0,"max_history_seconds":true}"#.utf8))
    check(full?.offersSSE == true, "sse offered")
    eq(full?.minPollSeconds, 5, "5.0 reads as 5")
    eq(full?.maxIDs, 500, "max_ids 0 is invalid: default")
    eq(full?.maxHistorySeconds, 600, "a boolean is not a number")
}

do {
    let body = RadioMetadataResolveAnswer.requestBody([ch("1", "A", number: "2", tvg: "x.us"), ch("2", "B")])
    let o = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
    let cs = o["channels"] as! [[String: Any]]
    eq(cs[0]["number"] as? String, "2", "number sent as a string")
    eq(cs[0]["tvg_id"] as? String, "x.us", "tvg_id sent")
    check(cs[1]["tvg_id"] is NSNull, "absent tvg_id is null")
    check(cs[1]["number"] == nil, "absent number left out")

    let a = RadioMetadataResolveAnswer.parse(Data(#"{"catalog":"v2","channels":{"1":{"id":"s:1","name":"One","logo_url":"https://l/1.png"},"2":null,"3":{"name":"no id"},"4":{"id":"s:4","logo_url":"ftp://x"}}}"#.utf8), keys: ["1", "2", "3", "4", "5"])
    eq(a?.catalog, "v2", "catalog")
    eq(a?.matches["1"], RadioStationMatch(id: "s:1", name: "One", logoURL: URL(string: "https://l/1.png")), "full match")
    check(a?.matches["2"] == nil && a?.matches["3"] == nil && a?.matches["5"] == nil, "null, no id, and missing are no match")
    eq(a?.matches["4"]?.logoURL, nil, "a logo_url that is not http(s) is dropped")
    check(RadioMetadataResolveAnswer.parse(Data(#"{"catalog":"v2"}"#.utf8), keys: ["1"]) == nil, "no channels object: failure")
}

do {
    let now = t0
    let json = """
    {"poll_after":24.2,"catalog":"c","channels":{
      "a":{"rev":"r","tracks":[\(track("Old", now - 300, now - 60)),\(track("New", now - 60, artist: "X", extra: #","kind":"weather","duration":180,"subtitle":"S","artwork_url":"https://a/1.jpg""#))]},
      "b":null,
      "c":{"tracks":[{"title":"","started_at":"\(iso(now))"}]},
      "d":{"rev":"q"},
      "e":{"tracks":[\(track("Bad", now, now - 1))]}
    }}
    """
    let a = RadioMetadataNowPlayingAnswer.parse(Data(json.utf8))!
    eq(a.pollAfter, 25, "poll_after rounds up")
    check(a.pollAfterValid, "poll_after valid")
    guard case .entry(let e)? = a.channels["a"] else { fatalError("a") }
    eq(e.tracks.map(\.title), ["New", "Old"], "tracks newest first")
    eq(e.tracks[0].kind, .other, "unknown kind reads as other")
    eq(e.tracks[0].duration, 180, "duration")
    eq(e.tracks[0].subtitle, "S", "subtitle")
    eq(e.tracks[1].kind, nil, "absent kind stays unknown")
    eq(a.channels["b"], .noSuchStation, "null is no such station")
    check({ if case .invalid? = a.channels["c"] { return true }; return false }(), "empty title is invalid")
    check({ if case .invalid? = a.channels["d"] { return true }; return false }(), "no tracks array is invalid")
    check({ if case .invalid? = a.channels["e"] { return true }; return false }(), "ending before starting is invalid")
    let noPA = RadioMetadataNowPlayingAnswer.parse(Data(#"{"channels":{}}"#.utf8))!
    eq(noPA.pollAfter, 0, "missing poll_after reads as 0")
    check(!noPA.pollAfterValid, "and is flagged")
    eq(RadioMetadataNowPlayingAnswer.parse(Data(#"{"poll_after":0.5,"channels":{}}"#.utf8))?.pollAfter, 0, "poll_after below 1 reads as 0")
    check(RadioMetadataNowPlayingAnswer.parse(Data(#"{"poll_after":5}"#.utf8)) == nil, "no channels: failure")
    let req = try! JSONSerialization.jsonObject(with: RadioMetadataNowPlayingAnswer.requestBody(ids: ["a"], known: [:], historySeconds: 150)) as! [String: Any]
    check(req["known"] == nil, "empty known left out")
    eq(req["history_seconds"] as? Int, 150, "history_seconds sent")
}

do {
    var p = RadioMetadataSSEParser()
    eq(p.feed("retry: 5000"), .retry(5000), "retry")
    eq(p.feed("event: nowplaying"), nil, "event name held")
    eq(p.feed(#"data: {"channels":{}}"#), .event(name: "nowplaying", data: #"{"channels":{}}"#), "dispatched on the data line")
    eq(p.feed("data:x"), .event(name: "message", data: "x"), "no event line: message, no space needed")
    eq(p.feed(": ping"), .comment, "comment")
    eq(p.feed("event: nowplaying\r"), nil, "CR stripped")
    eq(p.feed(""), nil, "blank line resets")
    eq(p.feed("data: y"), .event(name: "message", data: "y"), "reset event name")
    eq(p.feed("retry: 5s"), nil, "non-numeric retry ignored")
    eq(p.feed("id: 4"), nil, "id ignored")
}

// MARK: - Settings

do {
    let s = RadioMetadataSettings(jsonObject: [
        "sources": [
            ["id": "3F2A6C1E-8B4D-4C2A-9E1F-0A7B5C3D2E10", "url": "http://192.168.1.10:8080", "delaySeconds": 45],
            ["id": "3f2a6c1e-8b4d-4c2a-9e1f-0a7b5c3d2e10", "url": "http://dup", "delaySeconds": 1],
            ["id": "B", "url": "http://b", "delaySeconds": 999],
            ["url": "http://no-id"],
        ],
        "minRefreshSeconds": 45,
    ])
    eq(s.sources.count, 2, "duplicate id (any case) and id-less source dropped")
    eq(s.sources[1].delaySeconds, 300, "delay clamped")
    eq(s.minRefreshSeconds, 30, "45 is not a choice: default")
    eq(s.liveUpdates, false, "missing liveUpdates: default")
    let round = RadioMetadataSettings(jsonData: s.jsonData)
    eq(round, s, "JSON round trip")
    eq(RadioMetadataSettings(jsonObject: [:]), RadioMetadataSettings(), "empty object is all defaults")
    check(!RadioMetadataSettings().isOn, "no sources: off")

    func url(_ s: String) -> String? { if case .success(let u) = RadioMetadataURL.validate(s) { return u.absoluteString }; return nil }
    eq(url(" http://192.168.1.10:8080/ "), "http://192.168.1.10:8080", "trimmed")
    eq(url("https://radio.example.com/sxm//"), "https://radio.example.com/sxm", "path kept, slashes dropped")
    check(RadioMetadataURL.validate("http://user:pw@host") == .failure(.hasCredentials), "credentials refused")
    check(RadioMetadataURL.validate("ftp://host") == .failure(.notHTTP), "ftp refused")
    check(RadioMetadataURL.validate("192.168.1.10:8080") == .failure(.notHTTP), "missing scheme refused")
    check(RadioMetadataURL.validate("") == .failure(.empty), "empty")
    eq(RadioMetadataURL.endpoint(URL(string: "https://h/p")!, "/v1/resolve").absoluteString, "https://h/p/v1/resolve", "endpoint under a prefix")
    eq(RadioMetadataURL.endpoint(URL(string: "https://h/p?x=1#top")!, "/v1").absoluteString, "https://h/p/v1?x=1#top", "append paths before the query and fragment")
    check(RadioMetadataURL.isPlainHTTPOnHSTSDomain(URL(string: "http://radio.home.app")!), ".app over http")
    check(!RadioMetadataURL.isPlainHTTPOnHSTSDomain(URL(string: "https://radio.home.app")!), "https is fine")
    check(!RadioMetadataURL.isPlainHTTPOnHSTSDomain(URL(string: "http://192.168.1.10:8080")!), "IP is fine")
    check(!RadioMetadataURL.isPlainHTTPOnHSTSDomain(URL(string: "http://nas.local")!), ".local is fine")
}

// A settings update can change the URL without changing the source id.
do {
    let saved = RadioMetadataToken.storedValue("sample", for: URL(string: "https://A.test/prefix")!)
    func configuredToken(_ url: String) -> String? {
        let settings = RadioMetadataSettings(sources: [.init(id: "same", url: url)])
        return RadioMetadataEngineConfig.make(playlistID: "P", settings: settings) { _, destination in
            RadioMetadataToken.read(saved, for: destination)
        }.sources.first?.token
    }
    eq(configuredToken("https://a.test:443/moved"), "sample", "same origin with an explicit default port")
    eq(configuredToken("https://b.test"), nil, "a synced host change cannot redirect a token")
    eq(configuredToken("https://a.test:8443"), nil, "other service on the same host")
    eq(configuredToken("http://a.test:443"), nil, "no downgrade on the original port")
    eq(RadioMetadataToken.read("unbound", for: URL(string: "https://a.test")!), nil, "no origin proof")
}

// MARK: - Rules

do {
    eq((1...7).map { RadioMetadataRules.backoff(failures: $0) }, [15, 30, 60, 120, 240, 480, 600], "backoff doubles to 10 minutes")
    eq(RadioMetadataRules.pollInterval(pollAfter: 24, minRefresh: 30, minPoll: 10, lowPower: false), 30, "Minimum refresh floor")
    eq(RadioMetadataRules.pollInterval(pollAfter: 125, minRefresh: 30, minPoll: 10, lowPower: true), 250, "battery saver doubles")
    eq(RadioMetadataRules.historySeconds(delay: 45, lag: 10.2, maxHistory: 900), 176, "Delay + lag + 120, rounded up")
    eq(RadioMetadataRules.historySeconds(delay: 300, lag: 600, maxHistory: 600), 600, "clamped to max_history_seconds")
    let a = RadioTrack(title: "A", startedAt: t0 - 300, endedAt: t0 - 60)
    let b = RadioTrack(title: "B", startedAt: t0 - 50)
    eq(RadioMetadataRules.pick([b, a], at: t0)?.title, "B", "current")
    eq(RadioMetadataRules.pick([b, a], at: t0 - 100)?.title, "A", "delayed")
    eq(RadioMetadataRules.pick([b, a], at: t0 - 55)?.title, nil, "in the break between them")
    eq(RadioMetadataRules.pick([b, a], at: t0 - 60)?.title, nil, "ended_at is exclusive")
    eq(RadioMetadataRules.pick([b, a], at: t0 - 400)?.title, nil, "before everything")
    check(!RadioMetadataRules.isStale(lastSuccess: t0, now: t0 + 600 + 30, pollInterval: 30), "10 min + interval: not stale")
    check(RadioMetadataRules.isStale(lastSuccess: t0, now: t0 + 631, pollInterval: 30), "past it: stale")
    check(RadioMetadataRules.isStale(lastSuccess: t0, now: t0 + 601, pollInterval: nil), "streamed: 10 min")
    eq(RadioMetadataRules.delayByEar(openedAt: t0, startedAt: t0 - 47.6, lag: 2), 46, "Delay by ear rounds")
    eq(RadioMetadataRules.delayByEar(openedAt: t0, startedAt: t0 + 5, lag: 0), 0, "clamped at 0")
    eq(RadioMetadataRules.delayByEar(openedAt: t0, startedAt: t0 - 900, lag: 0), 300, "clamped at 300")
    eq(RadioMetadataFailure.from(status: 429, headers: ["retry-after": "20000000000"], body: Data()),
       .status(429, code: nil, retryAfter: 86_400), "a nonsense Retry-After is capped at a day")
    eq(RadioMetadataFailure.from(status: 429, headers: ["retry-after": "120"], body: Data()),
       .status(429, code: nil, retryAfter: 120), "a normal one is kept")
}

// MARK: - Engine

@MainActor func makeEngine(_ router: RadioMetadataTransport, _ clock: FakeClock, cache: MemCache? = nil, logs: Bool = false) -> RadioMetadataEngine {
    let e = RadioMetadataEngine(transport: router, userAgent: "AerioTV/test (macOS)", cacheStore: cache, clock: { clock.now })
    if logs { e.log = { print("  log: \($0)") } }
    return e
}

@MainActor func run() async {
    // Resolve across two sources: list order is priority.
    do {
        let clock = FakeClock(t0)
        let a = FakeService(), b = FakeService()
        a.stations = ["SXM 2 - Hits 1": "sxm:hits1"]
        b.stations = ["SXM 2 - Hits 1": "other:hits", "Local FM": "ihr:local"]
        let router = Router()
        router.services = ["a.test": a, "b.test": b]
        let cache = MemCache()
        let e = makeEngine(router, clock, cache: cache)
        let chans = [ch("1042", "SXM 2 - Hits 1"), ch("1043", "Local FM"), ch("1044", "Nobody")]
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: chans)
        await e.settle()
        eq(a.requests.map(\.path), ["/v1", "/v1/resolve"], "hello, then resolve")
        eq(e.assignments["1042"]?.source, "a", "first source wins the shared channel")
        eq(e.assignments["1043"]?.match.id, "ihr:local", "second source gets the rest")
        check(e.assignments["1044"] == nil, "no match: regular EPG")
        let bKeys = (b.requests.last!.body["channels"] as! [[String: Any]]).map { $0["key"] as! String }
        eq(bKeys, ["1043", "1044"], "later sources only see unmatched channels")
        eq(e.report(sourceKey: "a")?.matched, 1, "a matched 1")
        eq(e.report(sourceKey: "a")?.offered, 3, "of 3")
        eq(e.report(sourceKey: "b")?.offered, 2, "b was offered 2")
        eq(e.stationLogo(for: "1042"), URL(string: "https://logo.test/sxm:hits1.png"), "logo_url kept with the match")

        // A new engine on the same device: nothing goes out (section 4.2).
        a.requests = []; b.requests = []
        let e2 = makeEngine(router, clock, cache: cache)
        e2.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: chans)
        await e2.settle()
        eq(a.requests.count + b.requests.count, 0, "cached matches: no resolve on launch")
        eq(e2.assignments["1043"]?.source, "b", "cached assignment")

        // Reordering runs a pass in the new order.
        e2.update(config: cfg([src("b", "b.test"), src("a", "a.test")]), channels: chans)
        await e2.settle()
        eq(e2.assignments["1042"]?.source, "b", "after the move b wins")

        // 24 hours later a pass runs again.
        a.requests = []; b.requests = []
        clock.advance(86_400)
        e2.tick()
        await e2.settle()
        eq(b.count("/v1/resolve"), 1, "daily pass")
    }

    // A failed source keeps its last good matches for unchanged descriptors.
    do {
        let clock = FakeClock(t0)
        let a = FakeService(), b = FakeService()
        a.stations = ["Hits 1": "sxm:hits1", "Pop": "sxm:pop"]
        b.stations = ["Hits 1": "b:hits", "Pop 2": "b:pop"]
        let router = Router()
        router.services = ["a.test": a, "b.test": b]
        let cache = MemCache()
        let e = makeEngine(router, clock, cache: cache)
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: [ch("1", "Hits 1"), ch("2", "Pop")])
        await e.settle()
        eq(e.assignments["2"]?.source, "a", "pop on a")
        a.sticky["/v1/resolve"] = (503, "", [:])
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: [ch("1", "Hits 1"), ch("2", "Pop 2")])
        await e.settle()
        eq(e.assignments["1"]?.source, "a", "unchanged descriptor keeps a's cached match")
        eq(e.assignments["2"]?.source, "b", "changed descriptor goes on to b")
        // a answers again on its retry: the whole pass runs from the top.
        a.sticky = [:]
        a.stations["Pop 2"] = "sxm:pop"
        a.requests = []
        clock.advance(16)
        e.tick()
        await e.settle()
        await e.settle()
        check(a.count("/v1/resolve") >= 2, "retry, then a full pass")
        eq(e.assignments["2"]?.source, "a", "priority comes back")

        // A changed token drops the source's cached matches.
        a.sticky["/v1/resolve"] = (503, "", [:])
        e.update(config: cfg([src("a", "a.test", token: "new"), src("b", "b.test")]), channels: [ch("1", "Hits 1"), ch("2", "Pop 2")])
        await e.settle()
        eq(e.assignments["1"]?.source, "b", "no cached match after a token change")
        eq(a.requests.last?.auth, "Bearer new", "token sent as Bearer")
    }

    // Removing a source during hello or a resolve must cancel the HTTP
    // request and prevent every later batch, even with another source left.
    for path in ["/v1", "/v1/resolve"] {
        let a = FakeService(), b = FakeService(), router = Router()
        a.infoBody = #"{"max_ids":2}"#
        b.stations = ["One": "new"]
        router.services = ["a.test": a, "b.test": b]
        let gate = PausedTransport(router, path: path)
        let e = makeEngine(gate, FakeClock(t0))
        let channels = [ch("1", "One"), ch("2", "Two"), ch("3", "Three"), ch("4", "Four"), ch("5", "Five")]
        let second = src("b", "b.test")
        e.update(config: cfg([src("a", "a.test", token: "old"), second]), channels: channels)
        await gate.waitForRequest()
        let sent = a.requests.count
        e.update(config: cfg([second]), channels: channels)
        await gate.release()
        await e.settle()
        check(await gate.wasCancelled, "cancel the removed source's in-flight \(path)")
        eq(a.requests.count, sent, "no more requests to the removed source after \(path)")
        eq(e.assignments["1"]?.source, "b", "the remaining source resolves normally")
    }

    // A cached resolve failure is due on launch, before channels are loaded.
    do {
        let clock = FakeClock(t0), a = FakeService(), router = Router(), cache = MemCache()
        router.services = ["a.test": a]
        a.stations = ["One": "one"]
        a.sticky["/v1/resolve"] = (503, "", [:])
        let config = cfg([src("a", "a.test")]), channels = [ch("1", "One")]
        let first = makeEngine(router, clock, cache: cache)
        first.update(config: config, channels: channels)
        await first.settle()
        a.sticky = [:]
        clock.advance(600)
        let e = makeEngine(router, clock, cache: cache)
        e.update(config: config, channels: nil)
        await e.settle()
        e.update(config: config, channels: channels)
        await e.settle()
        eq(e.assignments["1"]?.match.id, "one", "recovered source matches as soon as the same channels load")

        // A null arriving during another reload must not lose its pass either.
        e.update(config: config, channels: nil)
        e.setListening("1")
        await e.settle()
        a.stations["One"] = "replacement"
        e.update(config: config, channels: channels)
        await e.settle()
        eq(e.assignments["1"]?.match.id, "replacement", "deferred null pass resolves the new station")
    }

    // 413 splits a resolve.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["A": "s:a", "B": "s:b", "C": "s:c"]
        a.tooManyAbove = 1
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "A"), ch("2", "B"), ch("3", "C")])
        await e.settle()
        eq(e.assignments.count, 3, "split until each batch fits")
    }

    // Live TV list: one batch per source, even before selecting a station.
    do {
        let clock = FakeClock(t0), a = FakeService(), b = FakeService(), router = Router()
        router.services = ["a.test": a, "b.test": b]
        a.infoBody = #"{"max_ids":2}"#
        a.stations = ["One": "one", "One HD": "one", "Two": "two", "Three": "three"]
        for id in ["one", "two", "three"] {
            a.entries[id] = entry("r", [track(id, t0 - 90, artist: "Artist")])
            a.revs[id] = "r"
        }
        b.stations = ["Four": "four"]
        b.entries["four"] = entry(nil, [track("Other", t0 - 10)])
        b.pollAfter = "180"
        let e = makeEngine(router, clock)
        e.setBrowsing(true)
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]),
                 channels: [ch("1", "One"), ch("1h", "One HD"), ch("2", "Two"), ch("3", "Three"), ch("4", "Four"), ch("5", "Unknown")])
        await e.settle()
        let polls = a.requests.filter { $0.path == "/v1/nowplaying" }
        eq(polls.count, 2, "max_ids splits a large station list")
        eq(polls.flatMap { $0.body["ids"] as? [String] ?? [] }.sorted(), ["one", "three", "two"], "HD duplicate only asked once")
        eq(b.requests.last?.body["ids"] as? [String], ["four"], "only the other service's own station")
        eq(e.nowPlaying(for: "1h")?.trackLine, "one · Artist", "station metadata for an unplayed channel")
        eq(e.nowPlaying(for: "4")?.track.title, "Other", "the second source has its own results")
        eq(e.nowPlaying(for: "5"), nil, "unmatched channel falls back to the guide")
        clock.advance(30); e.setBrowsing(false); e.setBrowsing(true); await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "leaving and reopening does not bypass the interval")
        clock.advance(30); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 4, "list refreshes at 60 seconds")
        eq(b.count("/v1/nowplaying"), 1, "the second service's poll_after wins")
        for r in a.requests.filter({ $0.path == "/v1/nowplaying" }).suffix(2) {
            let ids = r.body["ids"] as? [String] ?? []
            eq(r.body["known"] as? [String: String], Dictionary(uniqueKeysWithValues: ids.map { ($0, "r") }), "known scoped to batch")
        }
        e.setAppActive(false); clock.advance(180); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 4, "no background browsing")
        e.setBrowsing(false); e.setAppActive(true); await e.settle()
        eq(b.count("/v1/nowplaying"), 1, "hidden list does not poll")
    }

    // Playback and the list share a round and the largest history window.
    do {
        let clock = FakeClock(t0), a = FakeService(), router = Router()
        router.services = ["a.test": a]
        a.stations = ["One": "one", "Two": "two"]
        for id in ["one", "two"] {
            a.entries[id] = entry("r", [track("Current", t0 - 20), track("Earlier", t0 - 90, t0 - 20)])
        }
        let e = makeEngine(router, clock)
        e.lagProvider = { 40 }
        e.setBrowsing(true)
        e.setListening("1")
        e.update(config: cfg([src("a", "a.test", delay: 10)]), channels: [ch("1", "One"), ch("2", "Two")])
        await e.settle()
        eq(a.count("/v1/nowplaying"), 1, "combined initial poll")
        eq(a.requests.last?.body["ids"] as? [String], ["one", "two"], "listening station first, exactly once")
        eq(a.requests.last?.body["history_seconds"] as? Int, 170, "lag included in the common window")
        eq(e.nowPlaying(for: "1")?.track.title, "Earlier", "the playing row follows audio lag")
        eq(e.nowPlaying(for: "2")?.track.title, "Current", "other rows follow the station, not the player")
        clock.advance(30); e.tick(); await e.settle()
        eq(a.requests.last?.body["ids"] as? [String], ["one"], "listening keeps its faster interval")
        clock.advance(30); e.tick(); await e.settle()
        eq(a.requests.last?.body["ids"] as? [String], ["one", "two"], "rounds due together are merged")
        e.setAppActive(false); clock.advance(60); e.tick(); await e.settle()
        eq(a.requests.last?.body["ids"] as? [String], ["one"], "background audio alone keeps polling")
    }

    // Streaming covers only the selected station. Low Power doubles the list floor.
    do {
        let clock = FakeClock(t0), a = FakeService(), router = Router(), feed = LineFeed()
        router.services = ["a.test": a]
        a.streams = [{ _ in feed.response }]
        a.stations = ["One": "one", "Two": "two"]
        a.entries["two"] = entry("r", [track("Other", t0 - 10)])
        let e = makeEngine(router, clock)
        e.setBrowsing(true); e.setListening("1")
        e.update(config: cfg([src("a", "a.test")], live: true), channels: [ch("1", "One"), ch("2", "Two")])
        await e.settle(); await spin()
        feed.send("event: nowplaying", "data: {\"channels\":{\"one\":\(entry("r", [track("Live", t0 - 10)]))}}")
        await spin()
        clock.advance(10); e.tick(); await e.settle()
        eq(a.requests.last?.body["ids"] as? [String], ["two"], "do not poll the streamed station")
        eq(e.nowPlaying(for: "1")?.track.title, "Live", "browsing does not replace the live stream")
        eq(e.nowPlaying(for: "2")?.track.title, "Other", "browsing works alongside live updates")
        e.setListening(nil); e.setLowPower(true)
        a.entries["one"] = entry("r", [track("Live", t0 - 10)])
        clock.advance(120); e.tick(); await e.settle()
        let count = a.count("/v1/nowplaying")
        clock.advance(60); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), count, "no list poll at 60s under battery saver")
        clock.advance(60); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), count + 1, "battery saver list poll after 120s")
    }

    // Listening: poll, known and rev, picking at t, staleness.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("Song A", t0 - 60, artist: "Artist A"), track("Song B", t0 - 300, t0 - 60)])
        a.revs["sxm:hits1"] = "r1"
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test", delay: 30)]), channels: [ch("1042", "Hits 1")])
        await e.settle()
        eq(a.count("/v1/nowplaying"), 0, "nothing is asked for until someone listens")
        e.setListening("1042")
        await e.settle()
        let r1 = a.requests.last!
        eq(r1.path, "/v1/nowplaying", "listening asks")
        eq(r1.body["ids"] as? [String], ["sxm:hits1"], "the station")
        eq(r1.body["history_seconds"] as? Int, 150, "Delay + 120")
        check(r1.body["known"] == nil, "nothing known yet")
        eq(e.nowPlaying(for: "1042")?.track.title, "Song A", "t = now - 30: Song A")
        eq(e.nowPlaying(for: "1042")?.trackLine, "Song A · Artist A", "track line")
        clock.advance(10)
        e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 1, "not before the interval (max of 24, 30, 10)")
        clock.advance(21)
        e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "after 30 s")
        eq(a.requests.last!.body["known"] as? [String: String], ["sxm:hits1": "r1"], "known carries the rev")
        // Unchanged: left out of the answer, still a success.
        clock.advance(31)
        e.tick(); await e.settle()
        eq(e.nowPlaying(for: "1042")?.track.title, "Song A", "kept")
        // Service down: data goes stale after 10 minutes plus the interval.
        a.sticky["/v1/nowplaying"] = (503, #"{"error":"unavailable"}"#, [:])
        for _ in 0..<40 {
            clock.advance(20)
            e.tick(); await e.settle()
        }
        eq(e.nowPlaying(for: "1042"), nil, "stale after failures")
        let fails = a.requests.filter { $0.path == "/v1/nowplaying" }.count
        check(fails < 12, "backoff keeps retries few (\(fails))")
        // Recovery.
        a.sticky = [:]
        clock.advance(600)
        e.tick(); await e.settle()
        eq(e.nowPlaying(for: "1042")?.track.title, "Song A", "back after recovery")
    }

    // The lag grows (a pause): t moves back past the held data.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("Now", t0 - 60), track("Before", t0 - 600, t0 - 60)])
        a.revs["sxm:hits1"] = "r1"
        a.pollAfter = "120"
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        nonisolated(unsafe) var lag: TimeInterval = 0
        e.lagProvider = { lag }
        e.update(config: cfg([src("a", "a.test", delay: 30)]), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        eq(e.nowPlaying(for: "1")?.track.title, "Now", "live")
        lag = 200
        clock.advance(31)
        e.tick(); await e.settle()
        let r = a.requests.last!
        eq(a.count("/v1/nowplaying"), 2, "asked again before poll_after (120)")
        check(r.body["known"] == nil, "station left out of known")
        eq(r.body["history_seconds"] as? Int, 350, "Delay + lag + 120")
        eq(e.nowPlaying(for: "1")?.track.title, "Before", "the paused audio's track")
        eq(e.nowPlaying(for: "2"), nil, "no match, nothing")
    }

    // null: no such station; a pass at most every 10 minutes.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        await e.settle()
        eq(a.count("/v1/resolve"), 2, "null runs the pass again")
        for _ in 0..<5 {
            clock.advance(60)
            e.tick(); await e.settle()
        }
        eq(a.count("/v1/resolve"), 2, "not again within 10 minutes")
        let polls = a.count("/v1/nowplaying")
        clock.advance(240)
        e.tick(); await e.settle()
        eq(a.count("/v1/resolve"), 2, "still inside the window at 540 s")
        eq(a.count("/v1/nowplaying"), polls, "a gone station is not polled")
        clock.advance(61)
        e.tick(); await e.settle(); await e.settle()
        eq(a.count("/v1/resolve"), 3, "the second null's pass runs when the window ends, not never")
        check(a.count("/v1/nowplaying") > polls, "and the station is asked for again")
    }

    // A changed catalog resolves again; an absent one says nothing.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("A", t0 - 10)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        a.catalog = nil
        clock.advance(31); e.tick(); await e.settle()
        eq(a.count("/v1/resolve"), 1, "absent catalog: no pass")
        a.catalog = "c2"
        clock.advance(31); e.tick(); await e.settle(); await e.settle()
        eq(a.count("/v1/resolve"), 2, "changed catalog: pass")
        clock.advance(31); e.tick(); await e.settle()
        eq(a.count("/v1/resolve"), 2, "only once")
    }

    // Errors: 400 and 401 stop; 429 waits for Retry-After; HTML is a failure.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("A", t0 - 10)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        await e.settle()
        a.queued["/v1/nowplaying"] = [(429, "", ["retry-after": "100"])]
        e.setListening("1")
        await e.settle()
        clock.advance(90); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 1, "waits Retry-After")
        clock.advance(11); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "then asks")
        a.queued["/v1/nowplaying"] = [(200, "<html>captive</html>", [:])]
        clock.advance(31); e.tick(); await e.settle()
        eq(e.report(sourceKey: "a")?.lastFailure, .unexpectedBody, "HTML 200 is a failure")
        clock.advance(14); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 3, "backing off 15 s")
        clock.advance(2); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 4, "after 15 s")
        a.sticky["/v1/nowplaying"] = (400, #"{"error":"bad_request"}"#, [:])
        clock.advance(31); e.tick(); await e.settle()
        eq(e.report(sourceKey: "a")?.stopped, .badRequest, "400 stops")
        let n = a.count("/v1/nowplaying")
        clock.advance(900); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), n, "nothing more")
        a.sticky = [:]
        e.update(config: cfg([src("a", "a.test", delay: 5)]), channels: [ch("1", "Hits 1")])
        await e.settle()
        check(a.count("/v1/nowplaying") > n, "a settings change lifts the 400 stop")
        a.sticky["/v1/nowplaying"] = (401, #"{"error":"unauthorized"}"#, [:])
        clock.advance(31); e.tick(); await e.settle()
        eq(e.report(sourceKey: "a")?.stopped, .refused, "401: refused token")
        eq(e.report(sourceKey: "a")?.lastFailure?.verdict, .refused, "Settings verdict")
    }

    // A late resolve success must not clear a newer explicit Retry-After.
    do {
        let clock = FakeClock(t0), a = FakeService(), router = Router(), cache = MemCache()
        router.services = ["a.test": a]
        a.stations = ["One": "one"]
        a.entries["one"] = entry("r", [track("A", t0 - 10)])
        let config = cfg([src("a", "a.test")])
        let first = makeEngine(router, clock, cache: cache)
        first.update(config: config, channels: [ch("1", "One")])
        await first.settle()
        let gate = PausedTransport(router, path: "/v1/resolve")
        let e = makeEngine(gate, clock, cache: cache)
        e.update(config: config, channels: [ch("1", "One"), ch("2", "Two")])
        await gate.waitForRequest()
        a.queued["/v1/nowplaying"] = [(429, "", ["retry-after": "120"])]
        e.setListening("1")
        await spin()
        eq(e.historyRefreshAvailableAt(for: "1"), t0 + 120, "the poll set a deadline during resolve")
        await gate.release()
        await e.settle()
        clock.advance(11); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 1, "the concurrent resolve did not lift the rate limit")
        eq(await e.history(for: "1"), .failure(.waiting(until: t0 + 120)), "history still honours the deadline")
        clock.advance(109); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "polling resumes at the deadline")
    }

    // A source that fails GET /v1 backs off and says hello again first.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.queued["/v1"] = [(502, "", [:])]
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        await e.settle()
        eq(a.requests.map(\.path), ["/v1"], "nothing after a failed hello")
        clock.advance(16); e.tick(); await e.settle(); await e.settle()
        eq(a.requests.map(\.path), ["/v1", "/v1", "/v1/resolve", "/v1/resolve"], "hello again, the retry, then the full pass")
        eq(e.assignments["1"]?.match.id, "sxm:hits1", "matched")
    }

    // Live updates: an event stream for the listening station.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        let router = Router()
        router.services = ["a.test": a]
        let feed = LineFeed()
        a.streams = [{ _ in feed.response }]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test", delay: 0)], live: true), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        await spin()
        let sreq = a.requests.last!
        eq(sreq.path, "/v1/events", "stream instead of polling")
        eq(a.count("/v1/nowplaying"), 0, "no poll")
        feed.send("retry: 2000", ": ping", "event: nowplaying")
        feed.send("data: {\"catalog\":\"c1\",\"channels\":{\"sxm:hits1\":\(entry("r1", [track("Streamed", t0 - 5)]))}}")
        await spin()
        eq(e.nowPlaying(for: "1")?.track.title, "Streamed", "first event applied")
        for _ in 0..<22 {
            clock.advance(30)
            feed.send(": ping")
            await spin()
            e.tick()
        }
        eq(e.nowPlaying(for: "1")?.track.title, "Streamed", "pings are successes: not stale at 660 s")
        clock.advance(46)
        e.tick()
        eq(e.report(sourceKey: "a")?.lastFailure, nil, "an open stream's silence is not a failure")
        eq(a.count("/v1/events"), 1, "closed after 45 s of silence, reconnect pending")
        let feed1 = LineFeed()
        a.streams = [{ _ in feed1.response }]
        clock.advance(3); e.tick(); await spin()
        eq(a.count("/v1/events"), 2, "reconnected after retry")
        feed1.send("event: nowplaying", "data: {\"channels\":{}}")
        await spin()
        eq(a.requests.last!.body["known"] as? [String: String], ["sxm:hits1": "r1"], "reconnect sent known")
        feed1.send("event: nowplaying", "data: {\"channels\":{\"sxm:hits1\":\(entry("r2", [track("Next", clock.now - 1)]))}}")
        await spin()
        eq(e.nowPlaying(for: "1")?.track.title, "Next", "later event replaces")
        // The service closes it: reconnect after retry (2 s), known rebuilt.
        let feed2 = LineFeed()
        a.streams = [{ _ in feed2.response }]
        feed1.cont.finish()
        await spin()
        let before = a.count("/v1/events")
        clock.advance(1); e.tick(); await spin()
        eq(a.count("/v1/events"), before, "not before retry")
        clock.advance(1.5); e.tick(); await spin()
        eq(a.count("/v1/events"), before + 1, "reconnected")
        eq(a.requests.last!.body["known"] as? [String: String], ["sxm:hits1": "r2"], "known rebuilt")
        // Pings alone never open a stream: no first event within 45 s fails it.
        feed2.send(": ping", ": ping")
        await spin()
        clock.advance(46); e.tick(); await spin()
        eq(e.report(sourceKey: "a")?.lastFailure, .timedOut, "no first event: failed connect")
        // Two more failed connects (503s): back to polling.
        a.streams = []
        clock.advance(16); e.tick(); await spin()
        clock.advance(31); e.tick(); await spin()
        a.entries["sxm:hits1"] = entry("r3", [track("Polled", clock.now - 1)])
        clock.advance(61); e.tick(); await e.settle()
        eq(a.requests.last!.path, "/v1/nowplaying", "three failed connects: polling")
        eq(e.nowPlaying(for: "1")?.track.title, "Polled", "polled data")
    }

    // A first event that leaves out a station it should carry fails the connect.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        let router = Router()
        router.services = ["a.test": a]
        let feed = LineFeed()
        a.streams = [{ _ in feed.response }]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")], live: true), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle(); await spin()
        feed.send("event: nowplaying", #"data: {"channels":{}}"#)
        await spin()
        eq(e.report(sourceKey: "a")?.lastFailure, .unexpectedBody, "empty first event without known: failed")
    }

    // Test action and Delay by ear.
    do {
        let clock = FakeClock(t0)
        let a = FakeService(), b = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("A", t0 - 30), track("B", t0 - 200, t0 - 30), track("C", t0 - 400, t0 - 200)])
        b.sticky["/v1"] = (401, "", [:])
        let router = Router()
        router.services = ["a.test": a, "b.test": b]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: [ch("1", "Hits 1"), ch("2", "Other")])
        await e.settle()
        let reports = await e.runTest()
        eq(reports.map(\.key), ["a", "b"], "one line per source")
        eq(reports[0].info?.name, "fake", "name")
        eq(reports[0].matched, 1, "matched 1")
        eq(reports[0].offered, 2, "of 2")
        eq(reports[1].stopped, .refused, "b refused the token")
        eq(reports[1].offered, 1, "b reached by 1")
        let h = await e.history(for: "1")
        eq((try? h.get())?.map(\.title), ["A", "B", "C"], "history, newest first")
        eq(a.requests.last!.body["history_seconds"] as? Int, 900, "max_history_seconds")
        eq(e.historyRefreshAvailableAt(for: "1"), t0.addingTimeInterval(10), "refresh after min_poll_seconds")
    }

    // A stopped source keeps its earlier matches: lower sources do not take
    // its channels, and nothing is sent to it.
    do {
        let clock = FakeClock(t0)
        let a = FakeService(), b = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        b.stations = ["Hits 1": "b:hits1", "Pop": "b:pop"]
        a.entries["sxm:hits1"] = entry("r1", [track("A", t0 - 10)])
        let router = Router()
        router.services = ["a.test": a, "b.test": b]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        eq(e.assignments["1"]?.source, "a", "a matched")
        a.sticky["/v1/nowplaying"] = (401, #"{"error":"unauthorized"}"#, [:])
        clock.advance(31); e.tick(); await e.settle()
        eq(e.report(sourceKey: "a")?.stopped, .refused, "a refused the token")
        let sent = a.requests.count
        b.requests = []
        e.update(config: cfg([src("a", "a.test"), src("b", "b.test")]), channels: [ch("1", "Hits 1"), ch("2", "Pop")])
        await e.settle()
        eq(a.requests.count, sent, "nothing sent to the stopped source")
        eq(e.assignments["1"]?.source, "a", "its cached match stands")
        let bKeys = (b.requests.last?.body["channels"] as? [[String: Any]])?.compactMap { $0["key"] as? String }
        eq(bKeys, ["2"], "b is offered only the new channel")

        // The Delay sheet's request respects the stop too.
        let h = await e.history(for: "1")
        check({ if case .failure(.stopped(.refused)) = h { return true }; return false }(), "history: stopped")
        eq(a.requests.count, sent, "history sent nothing")
    }

    // The Delay sheet waits for min_poll_seconds and for backoff.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        a.entries["sxm:hits1"] = entry("r1", [track("A", t0 - 10)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        e.setListening("1")
        await e.settle()
        let polls = a.count("/v1/nowplaying")
        clock.advance(3)
        let early = await e.history(for: "1")
        eq(early, .failure(.waiting(until: t0.addingTimeInterval(10))), "3 s after a poll: wait for min_poll_seconds")
        eq(a.count("/v1/nowplaying"), polls, "nothing sent")
        clock.advance(8)
        a.queued["/v1/nowplaying"] = [(429, "", ["retry-after": "100"])]
        let limited = await e.history(for: "1")
        check({ if case .failure(.failed(.status(429, _, _))) = limited { return true }; return false }(), "a 429")
        let blocked = await e.history(for: "1")
        eq(blocked, .failure(.waiting(until: t0.addingTimeInterval(111))), "then Retry-After")
        clock.advance(101)
        let ok = await e.history(for: "1")
        eq((try? ok.get())?.map(\.title), ["A"], "after it, the list")
    }

    // At equal intervals a fast listening poll used to win the slot forever.
    do {
        let clock = FakeClock(t0), a = FakeService(), router = Router()
        router.services = ["a.test": a]
        a.infoBody = #"{"min_poll_seconds":30,"max_history_seconds":900}"#
        a.stations = ["One": "one"]
        a.entries["one"] = entry("r", [track("A", t0 - 10)])
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "One")])
        e.setListening("1")
        await e.settle()
        var waits = 0
        let h = await e.historyWhenReady(for: "1") { until in
            waits += 1
            if waits > 1 { throw CancellationError() }
            clock.advance(until.timeIntervalSince(clock.now))
            e.tick(); await e.settle()
            clock.advance(0.1)
        }
        eq((try? h.get())?.first?.title, "A", "sheet receives the first available slot")
        eq(a.requests.last?.body["history_seconds"] as? Int, 900, "full history, not a listening poll")
        eq(a.count("/v1/nowplaying"), 2, "one request at the shared deadline")
        _ = await e.historyWhenReady(for: "1") { _ in throw CancellationError() }
        clock.advance(30); e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 3, "dismissal releases the next slot to normal polling")
    }

    // What the lock screen follows: every shown field, never t.
    do {
        let base = RadioNowPlaying(channelKey: "1", track: RadioTrack(title: "A", startedAt: t0), onAirTime: t0, stationLogoURL: nil)
        var later = base
        later.onAirTime = t0 + 30
        eq(later.displayKey, base.displayKey, "t moving does not change it")
        var art = base
        art.track.artworkURL = URL(string: "https://a/1.jpg")
        check(art.displayKey != base.displayKey, "artwork corrected")
        var album = base
        album.track.album = "Album"
        check(album.displayKey != base.displayKey, "album corrected in the radio sheet")
        var dur = base
        dur.track.duration = 200
        check(dur.displayKey != base.displayKey, "duration corrected")
        var sub = base
        sub.track.subtitle = "SJ 3 - LA 6"
        check(sub.displayKey != base.displayKey, "subtitle corrected")
        var logo = base
        logo.stationLogoURL = URL(string: "https://l/1.png")
        check(logo.displayKey != base.displayKey, "station logo changed")
    }

    // Turning it off drops the cached matches.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["Hits 1": "sxm:hits1"]
        let router = Router()
        router.services = ["a.test": a]
        let cache = MemCache()
        let e = makeEngine(router, clock, cache: cache)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "Hits 1")])
        await e.settle()
        check(cache.store["P1"] != nil, "cached")
        e.update(config: cfg([]), channels: [ch("1", "Hits 1")])
        check(cache.store["P1"] == nil, "removed when off")
        check(e.assignments.isEmpty, "no matches")
    }

    // min_poll_seconds is a floor for every poll: a channel switch back and
    // forth, or the Delay sheet's request, never brings the next one sooner.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["One": "s:1", "Two": "s:2"]
        a.entries["s:1"] = entry("r1", [track("A", t0 - 20)])
        a.entries["s:2"] = entry("r2", [track("B", t0 - 20)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "One"), ch("2", "Two")])
        e.setListening("1")
        await e.settle()
        clock.advance(10)
        e.setListening("2")
        await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "a new station after min_poll_seconds")
        clock.advance(1)
        e.setListening("1")
        await e.settle()
        eq(a.count("/v1/nowplaying"), 2, "switching back 1 s later waits")
        clock.advance(9)
        e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), 3, "then asks")
        // A poll at t0 + 20 is next due at t0 + 50; the sheet asks at t0 + 48.
        clock.advance(28)
        _ = await e.history(for: "1")
        let n = a.count("/v1/nowplaying")
        clock.advance(2)
        e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), n, "the poll due 2 s after the sheet's request waits")
        clock.advance(8)
        e.tick(); await e.settle()
        eq(a.count("/v1/nowplaying"), n + 1, "until min_poll_seconds after it")
    }

    // A 400 on resolve: a settings change asks again and matches.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["One": "s:1"]
        a.sticky["/v1/resolve"] = (400, #"{"error":"bad_request"}"#, [:])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "One")])
        await e.settle()
        eq(e.report(sourceKey: "a")?.stopped, .badRequest, "400 stops")
        a.sticky = [:]
        e.update(config: cfg([src("a", "a.test", delay: 5)]), channels: [ch("1", "One")])
        await e.settle(); await e.settle()
        eq(e.assignments["1"]?.source, "a", "a Delay change resolves again")
    }

    // A Retry-After of centuries waits a day at most.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["One": "s:1"]
        a.entries["s:1"] = entry("r1", [track("A", t0 - 20)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        e.update(config: cfg([src("a", "a.test")]), channels: [ch("1", "One")])
        e.setListening("1")
        await e.settle()
        a.queued["/v1/nowplaying"] = [(429, "", ["retry-after": "20000000000"])]
        clock.advance(31); e.tick(); await e.settle()
        let h = await e.history(for: "1")
        eq(h, .failure(.waiting(until: clock.now.addingTimeInterval(86_400))), "the Delay sheet waits a day, not centuries")
    }

    // After three failed connects the engine polls, and its own wake-ups
    // wait for the next deadline instead of a reconnect time already past.
    do {
        let clock = FakeClock(t0)
        let a = FakeService()
        a.stations = ["One": "s:1"]
        a.entries["s:1"] = entry("r1", [track("A", t0 - 20)])
        let router = Router()
        router.services = ["a.test": a]
        let e = makeEngine(router, clock)
        nonisolated(unsafe) var ticks = 0
        e.lagProvider = { ticks += 1; return 0 }
        e.update(config: cfg([src("a", "a.test")], live: true), channels: [ch("1", "One")])
        e.setListening("1")
        await e.settle(); await spin()
        for wait in [16.0, 31, 61] {
            clock.advance(wait)
            e.tick(); await spin()
        }
        await e.settle()
        eq(e.nowPlaying(for: "1")?.track.title, "A", "polling after three failed connects")
        e.drivesItself = true
        e.tick()
        ticks = 0
        try? await Task.sleep(nanoseconds: 300_000_000)
        e.drivesItself = false
        check(ticks <= 1, "no wake-ups every 50 ms (\(ticks) in 0.3 s)")
    }
}

await run()

print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
