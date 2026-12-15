//  RadioMetadataWire.swift
//  Aerio
//
//  Radio metadata sources, pure: the v1 wire format of
//  docs/RadioMetadataSource.md section 4. Parsing is lenient where the spec
//  says so (unknown fields, absent optionals) and strict where it says a
//  200 is still a failure (not a JSON object, no `channels`, section 4.5).
//  Request bodies are built here too, so Scripts/radio-metadata-tests can
//  check both directions.
//
//  Pure: no UIKit, no SwiftData, no singletons.

import Foundation

// MARK: - Times (section 3: RFC 3339, UTC, optional fractional seconds)

enum RadioMetadataTime {
    /// Parses `2026-12-10T15:02:11Z`, with optional fractional seconds of any
    /// length and a `Z` or `±HH:MM` offset. Nil for anything else.
    static func parse(_ s: String) -> Date? {
        let b = Array(s.utf8)
        guard b.count >= 20 else { return nil }
        func digits(_ from: Int, _ n: Int) -> Int? {
            guard from + n <= b.count else { return nil }
            var v = 0
            for i in from..<(from + n) {
                let c = b[i]
                guard c >= 48, c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        guard let year = digits(0, 4), b[4] == 45, let month = digits(5, 2), b[7] == 45,
              let day = digits(8, 2), b[10] == 84 || b[10] == 116,
              let hour = digits(11, 2), b[13] == 58, let minute = digits(14, 2), b[16] == 58,
              let second = digits(17, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }
        var i = 19
        var fraction = 0.0
        if i < b.count, b[i] == 46 {
            i += 1
            var scale = 0.1
            let start = i
            while i < b.count, b[i] >= 48, b[i] <= 57 {
                fraction += Double(b[i] - 48) * scale
                scale /= 10
                i += 1
            }
            guard i > start else { return nil }
        }
        guard i < b.count else { return nil }
        var offset = 0
        switch b[i] {
        case 90, 122:
            i += 1
        case 43, 45:
            guard let oh = digits(i + 1, 2), b.count > i + 3, b[i + 3] == 58, let om = digits(i + 4, 2) else { return nil }
            offset = (oh * 3600 + om * 60) * (b[i] == 43 ? 1 : -1)
            i += 6
        default:
            return nil
        }
        guard i == b.count else { return nil }
        let days = daysFromCivil(year, month, day)
        let secs = Double(days * 86_400 + hour * 3600 + minute * 60 + second - offset) + fraction
        return Date(timeIntervalSince1970: secs)
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar
    /// (Howard Hinnant's days_from_civil).
    private static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (m + 9) % 12
        let doy = (153 * mp + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

// MARK: - Lenient JSON readers

enum RadioMetadataJSON {
    /// The body as a JSON object, or nil (not JSON, or JSON that is not an
    /// object: an HTML page, `null`, an array).
    static func object(_ data: Data) -> [String: Any]? {
        guard let first = data.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }),
              first == UInt8(ascii: "{") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func isNull(_ v: Any?) -> Bool { v is NSNull }

    /// A JSON number that is not a boolean and is finite.
    static func double(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    static func int(_ v: Any?) -> Int? {
        guard let d = double(v), d >= Double(Int32.min), d <= Double(Int32.max) else { return nil }
        return Int(d.rounded(.down))
    }

    /// A string, trimmed; nil when absent, not a string, or blank.
    static func string(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// An absolute http or https URL (sections 4.2 and 4.3).
    static func webURL(_ v: Any?) -> URL? {
        guard let s = string(v), let u = URL(string: s),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host?.isEmpty == false else { return nil }
        return u
    }

    static func body(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}

// MARK: - GET /v1 (section 4.1)

struct RadioMetadataServiceInfo: Equatable, Sendable {
    var name: String?
    var version: String?
    var transports: [String] = ["poll"]
    var minPollSeconds = 10
    var maxIDs = 500
    var maxHistorySeconds = 600

    var offersSSE: Bool { transports.contains("sse") }

    /// Nil when the body is not a JSON object: the service does not speak v1.
    static func parse(_ data: Data) -> RadioMetadataServiceInfo? {
        guard let o = RadioMetadataJSON.object(data) else { return nil }
        var info = RadioMetadataServiceInfo()
        info.name = RadioMetadataJSON.string(o["name"])
        info.version = RadioMetadataJSON.string(o["version"])
        if let t = o["transports"] as? [Any] {
            let names = t.compactMap { RadioMetadataJSON.string($0) }
            if !names.isEmpty { info.transports = names }
        }
        if let v = RadioMetadataJSON.int(o["min_poll_seconds"]), v >= 1 { info.minPollSeconds = v }
        if let v = RadioMetadataJSON.int(o["max_ids"]), v >= 1 { info.maxIDs = v }
        if let v = RadioMetadataJSON.int(o["max_history_seconds"]), v >= 0 { info.maxHistorySeconds = v }
        return info
    }
}

// MARK: - POST /v1/resolve (section 4.2)

/// What AerioTV sends about one radio channel. `key` is the channel's id
/// in AerioTV (`ChannelDisplayItem.id`).
struct RadioChannelDescriptor: Hashable, Codable, Sendable {
    var key: String
    var name: String
    var number: String?
    var group: String?
    var tvgID: String?

    /// Changes whenever anything sent about the channel changes, so a
    /// cached match is reused only for an unchanged descriptor (section 4.2).
    var fingerprint: String {
        [key, name, number ?? "\u{1}", group ?? "\u{1}", tvgID ?? "\u{1}"].joined(separator: "\u{0}")
    }

    var wire: [String: Any] {
        var d: [String: Any] = ["key": key, "name": name]
        if let number, !number.isEmpty { d["number"] = number }
        if let group, !group.isEmpty { d["group"] = group }
        if let tvgID, !tvgID.isEmpty { d["tvg_id"] = tvgID } else { d["tvg_id"] = NSNull() }
        return d
    }
}

/// One channel's match: a station of the source that answered.
struct RadioStationMatch: Hashable, Codable, Sendable {
    var id: String
    var name: String?
    var logoURL: URL?
}

struct RadioMetadataResolveAnswer: Equatable, Sendable {
    var catalog: String?
    /// Matched keys only. A key answered `null`, or left out, has no match.
    var matches: [String: RadioStationMatch]

    static func requestBody(_ channels: [RadioChannelDescriptor]) -> Data {
        RadioMetadataJSON.body(["channels": channels.map(\.wire)])
    }

    /// Nil when the answer is not the expected JSON: a failure (section 4.5).
    static func parse(_ data: Data, keys: [String]) -> RadioMetadataResolveAnswer? {
        guard let o = RadioMetadataJSON.object(data), let channels = o["channels"] as? [String: Any] else { return nil }
        var matches: [String: RadioStationMatch] = [:]
        for key in keys {
            guard let m = channels[key] as? [String: Any], let id = RadioMetadataJSON.string(m["id"]) else { continue }
            matches[key] = RadioStationMatch(id: id, name: RadioMetadataJSON.string(m["name"]),
                                             logoURL: RadioMetadataJSON.webURL(m["logo_url"]))
        }
        return RadioMetadataResolveAnswer(catalog: o["catalog"] as? String, matches: matches)
    }
}

// MARK: - POST /v1/nowplaying and /v1/events (sections 4.3 and 4.4)

enum RadioTrackKind: String, Sendable {
    case song, talk, sports, other
}

struct RadioTrack: Equatable, Sendable {
    var title: String
    var startedAt: Date
    var endedAt: Date?
    var artist: String?
    var album: String?
    var artworkURL: URL?
    var duration: Double?
    var show: String?
    var subtitle: String?
    /// Nil when the service did not say; unknown values read as `.other`.
    var kind: RadioTrackKind?
}

struct RadioStationEntry: Equatable, Sendable {
    var rev: String?
    /// Newest first.
    var tracks: [RadioTrack]
}

enum RadioStationUpdate: Equatable, Sendable {
    case entry(RadioStationEntry)
    /// `null`: the service has no such station (section 4.3).
    case noSuchStation
    /// Present but not valid: ignored, and not a success (section 4.5).
    case invalid(String)
}

struct RadioMetadataNowPlayingAnswer: Equatable, Sendable {
    /// Seconds. 0 when absent or invalid (section 4.5): the interval then
    /// falls back to Minimum refresh and `min_poll_seconds`.
    var pollAfter: Int
    var pollAfterValid: Bool
    var catalog: String?
    /// Only the ids the answer carries. An absent id is not in the map.
    var channels: [String: RadioStationUpdate]

    static func requestBody(ids: [String], known: [String: String], historySeconds: Int) -> Data {
        var body: [String: Any] = ["ids": ids, "history_seconds": max(historySeconds, 0)]
        if !known.isEmpty { body["known"] = known }
        return RadioMetadataJSON.body(body)
    }

    /// Nil when the answer is not the expected JSON (section 4.5). An event
    /// (section 4.4) is the same shape without `poll_after`.
    static func parse(_ data: Data) -> RadioMetadataNowPlayingAnswer? {
        guard let o = RadioMetadataJSON.object(data) else { return nil }
        return parse(object: o)
    }

    static func parse(object o: [String: Any]) -> RadioMetadataNowPlayingAnswer? {
        guard let channels = o["channels"] as? [String: Any] else { return nil }
        var out: [String: RadioStationUpdate] = [:]
        for (id, raw) in channels {
            out[id] = parseUpdate(raw)
        }
        var pollAfter = 0
        var valid = false
        if let d = RadioMetadataJSON.double(o["poll_after"]), d >= 1 {
            pollAfter = Int(min(d, 86_400).rounded(.up))
            valid = true
        }
        return RadioMetadataNowPlayingAnswer(pollAfter: pollAfter, pollAfterValid: valid,
                                             catalog: o["catalog"] as? String, channels: out)
    }

    static func parseUpdate(_ raw: Any) -> RadioStationUpdate {
        if raw is NSNull { return .noSuchStation }
        guard let e = raw as? [String: Any] else { return .invalid("entry is not an object") }
        guard let ts = e["tracks"] as? [Any] else { return .invalid("no tracks array") }
        var tracks: [RadioTrack] = []
        tracks.reserveCapacity(ts.count)
        for (i, rawTrack) in ts.enumerated() {
            guard let t = rawTrack as? [String: Any] else { return .invalid("track \(i) is not an object") }
            guard let title = RadioMetadataJSON.string(t["title"]) else { return .invalid("track \(i) has no title") }
            guard let s = t["started_at"] as? String, let start = RadioMetadataTime.parse(s) else {
                return .invalid("track \(i) has no started_at")
            }
            var end: Date?
            if let raw = t["ended_at"], !(raw is NSNull) {
                guard let s = raw as? String, let d = RadioMetadataTime.parse(s) else { return .invalid("track \(i) has a bad ended_at") }
                guard d >= start else { return .invalid("track \(i) ends before it starts") }
                end = d
            }
            var track = RadioTrack(title: title, startedAt: start, endedAt: end)
            track.artist = RadioMetadataJSON.string(t["artist"])
            track.album = RadioMetadataJSON.string(t["album"])
            track.artworkURL = RadioMetadataJSON.webURL(t["artwork_url"])
            if let d = RadioMetadataJSON.double(t["duration"]), d > 0 { track.duration = d }
            track.show = RadioMetadataJSON.string(t["show"])
            track.subtitle = RadioMetadataJSON.string(t["subtitle"])
            if let k = RadioMetadataJSON.string(t["kind"]) {
                track.kind = RadioTrackKind(rawValue: k) ?? .other
            }
            tracks.append(track)
        }
        tracks.sort { $0.startedAt > $1.startedAt }
        return .entry(RadioStationEntry(rev: e["rev"] as? String, tracks: tracks))
    }
}

// MARK: - Errors (section 4.5)

struct RadioMetadataErrorBody: Equatable, Sendable {
    var code: String?
    var message: String?

    static func parse(_ data: Data) -> RadioMetadataErrorBody {
        guard let o = RadioMetadataJSON.object(data) else { return RadioMetadataErrorBody() }
        return RadioMetadataErrorBody(code: RadioMetadataJSON.string(o["error"]), message: RadioMetadataJSON.string(o["message"]))
    }
}

// MARK: - Server-sent events (section 4.4)

/// Reads an event stream line by line. `URLSession`'s line sequence drops
/// blank lines, so an event is dispatched on its `data` line, which the
/// spec requires to be the event's only data line and its last line.
struct RadioMetadataSSEParser: Sendable {
    enum Item: Equatable, Sendable {
        case event(name: String, data: String)
        /// A comment line (`: ping`).
        case comment
        /// A `retry` field, in milliseconds.
        case retry(Int)
    }

    private var eventName: String?

    init() {}

    mutating func feed(_ rawLine: String) -> Item? {
        var line = Substring(rawLine)
        if line.hasSuffix("\r") { line = line.dropLast() }
        if line.isEmpty {
            eventName = nil
            return nil
        }
        if line.first == ":" { return .comment }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event":
            eventName = String(value)
            return nil
        case "data":
            let name = eventName ?? "message"
            eventName = nil
            return .event(name: name, data: String(value))
        case "retry":
            guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let ms = Int(value) else { return nil }
            return .retry(ms)
        default:
            return nil
        }
    }
}
