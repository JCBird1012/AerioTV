//  RadioMetadataTransport.swift
//  Aerio
//
//  Radio metadata sources: HTTP. Every request goes directly through
//  URLSession, never HTTPRouter or NWHTTPClient
//  (docs/RadioMetadataSource.md section 5.3). The engine talks to a
//  RadioMetadataTransport so Scripts/radio-metadata-tests can drive it with
//  canned answers.

import Foundation

struct RadioMetadataHTTPResponse: Sendable {
    var status: Int
    /// Header names lowercased.
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct RadioMetadataStreamResponse: Sendable {
    var status: Int
    var headers: [String: String]
    /// The body of a non-200 answer (capped), empty otherwise.
    var body: Data
    /// The event stream's lines, for a 200.
    var lines: AsyncThrowingStream<String, Error>?

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

protocol RadioMetadataTransport: Sendable {
    func send(_ request: URLRequest) async throws -> RadioMetadataHTTPResponse
    func openStream(_ request: URLRequest) async throws -> RadioMetadataStreamResponse
}

// MARK: - Failures (section 4.5)

enum RadioMetadataFailure: Error, Equatable, Sendable {
    /// A non-200 answer: its status, the `error` code of its body, and
    /// `Retry-After` in seconds when it sent one.
    case status(Int, code: String?, retryAfter: TimeInterval?)
    /// A 200 that is not the expected JSON (a proxy page, a captive portal,
    /// a bot challenge, or JSON without `channels`).
    case unexpectedBody
    case timedOut
    /// A URLError code (no route, refused, TLS, ...).
    case network(Int)
    case cancelled

    static func from(_ error: Error) -> RadioMetadataFailure {
        if let f = error as? RadioMetadataFailure { return f }
        if error is CancellationError { return .cancelled }
        guard let u = error as? URLError else { return .network(URLError.Code.unknown.rawValue) }
        switch u.code {
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        default: return .network(u.code.rawValue)
        }
    }

    static func from(status: Int, headers: [String: String], body: Data) -> RadioMetadataFailure {
        let err = RadioMetadataErrorBody.parse(body)
        var retryAfter: TimeInterval?
        if let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespaces), let n = Int(raw), n >= 0 {
            retryAfter = min(TimeInterval(n), RadioMetadataRules.maxRetryAfter)
        }
        return .status(status, code: err.code, retryAfter: retryAfter)
    }

    /// How Settings reports a `GET /v1` answer (section 4.1).
    enum Verdict: Equatable, Sendable {
        /// 401 or 403.
        case refused
        /// 429, 5xx, a timeout, or a network error: try later.
        case unavailable
        /// Anything else: 404, an HTML page, JSON that is not an object.
        case notV1
    }

    var verdict: Verdict {
        switch self {
        case .status(let s, _, _):
            if s == 401 || s == 403 { return .refused }
            if s == 429 || (500...599).contains(s) { return .unavailable }
            return .notV1
        case .unexpectedBody: return .notV1
        case .timedOut, .network, .cancelled: return .unavailable
        }
    }

    /// A URLError that a plain-HTTP request to an HSTS-preloaded domain, or
    /// a TLS problem, produces.
    var looksLikeSecureConnectionProblem: Bool {
        guard case .network(let code) = self else { return false }
        return code == URLError.appTransportSecurityRequiresSecureConnection.rawValue
            || (-1206 ... -1200).contains(code)
    }

    /// A short form for logs: never a URL, never a body.
    var logDescription: String {
        switch self {
        case .status(let s, let code, _): return code.map { "\(s) \($0)" } ?? "\(s)"
        case .unexpectedBody: return "200 but not the expected JSON"
        case .timedOut: return "timed out"
        case .network(let code): return "network error \(code)"
        case .cancelled: return "cancelled"
        }
    }
}

// MARK: - Requests (section 3)

enum RadioMetadataRequest {
    static func make(base: URL, path: String, method: String, body: Data?, token: String?,
                     userAgent: String, timeout: TimeInterval, accept: String = "application/json") -> URLRequest {
        var r = URLRequest(url: RadioMetadataURL.endpoint(base, path), cachePolicy: .reloadIgnoringLocalCacheData,
                           timeoutInterval: timeout)
        r.httpMethod = method
        // URLSession's own Accept-Encoding (gzip, deflate, br) covers the
        // spec's gzip and keeps its transparent decompression.
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token, !token.isEmpty {
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        r.httpShouldHandleCookies = false
        return r
    }
}

// MARK: - URLSession

final class RadioMetadataURLSessionTransport: RadioMetadataTransport {
    private let session: URLSession
    /// Event streams: the request timeout (no byte for this long) is how a
    /// dead stream is noticed (section 5.3), and there is no overall limit.
    private let streamSession: URLSession

    init() {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = RadioMetadataRules.requestTimeout
        c.timeoutIntervalForResource = 120
        session = URLSession(configuration: c)

        let s = URLSessionConfiguration.ephemeral
        s.urlCache = nil
        s.requestCachePolicy = .reloadIgnoringLocalCacheData
        s.httpShouldSetCookies = false
        s.httpCookieAcceptPolicy = .never
        s.waitsForConnectivity = false
        s.timeoutIntervalForRequest = RadioMetadataRules.streamTimeout
        s.timeoutIntervalForResource = 7 * 86_400
        streamSession = URLSession(configuration: s)
    }

    func send(_ request: URLRequest) async throws -> RadioMetadataHTTPResponse {
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        return RadioMetadataHTTPResponse(status: http?.statusCode ?? 0, headers: Self.headers(http), body: data)
    }

    func openStream(_ request: URLRequest) async throws -> RadioMetadataStreamResponse {
        let (bytes, response) = try await streamSession.bytes(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let headers = Self.headers(http)
        let task = bytes.task
        guard status == 200 else {
            var body = Data()
            for try await b in bytes {
                body.append(b)
                if body.count >= 64 * 1024 { break }
            }
            task.cancel()
            return RadioMetadataStreamResponse(status: status, headers: headers, body: body, lines: nil)
        }
        let lines = AsyncThrowingStream<String, Error> { cont in
            let reader = Task {
                do {
                    for try await line in bytes.lines { cont.yield(line) }
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in
                reader.cancel()
                task.cancel()
            }
        }
        return RadioMetadataStreamResponse(status: status, headers: headers, body: Data(), lines: lines)
    }

    private static func headers(_ r: HTTPURLResponse?) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in r?.allHeaderFields ?? [:] {
            if let k = k as? String, let v = v as? String { out[k.lowercased()] = v }
        }
        return out
    }
}
