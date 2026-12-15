//  RadioMetadataUI.swift
//  Aerio
//
//  Radio metadata sources: the copy shared by Settings, the Radio Mode
//  sheet, and the Delay sheet, and a reader view so a small piece of a
//  large view can follow the song without re-rendering the rest.

import SwiftUI

/// Re-renders its content when the radio metadata center publishes.
struct RadioNowPlayingReader<Content: View>: View {
    @ObservedObject private var center = RadioNowPlayingCenter.shared
    @ViewBuilder let content: (RadioNowPlayingCenter) -> Content

    var body: some View { content(center) }
}

/// Keep the station image while a cover loads or if its URL fails. A
/// different song never inherits the previous image's loading state.
struct RadioTrackArtwork<Fallback: View>: View {
    let url: URL?
    let side: CGFloat
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let url, let target = DispatcharrRequestGate.unlessHeld(url) {
            AsyncImage(url: target) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: min(12, side * 0.16), style: .continuous))
                        .accessibilityHidden(true)
                } else {
                    fallback()
                }
            }
            .id(target)
            .frame(width: side, height: side)
        } else {
            fallback()
        }
    }
}

/// List rows read the shared batch results without observing every update
/// to the player or invalidating the entire channel list.
struct RadioListRowReader<Content: View>: View {
    let channelID: String
    @ViewBuilder let content: (RadioTrack?, URL?) -> Content
    @State private var track: RadioTrack?
    @State private var stationLogo: URL?

    private func refresh() {
        let engine = RadioNowPlayingCenter.shared.engine
        let next = engine.nowPlaying(for: channelID)?.track
        let logo = engine.stationLogo(for: channelID)
        if track != next { track = next }
        if stationLogo != logo { stationLogo = logo }
    }

    var body: some View {
        content(track, stationLogo)
            .onAppear { refresh() }
            .onChange(of: channelID) { _, _ in refresh() }
            .onReceive(RadioNowPlayingCenter.shared.rowUpdates) { refresh() }
    }
}

enum RadioMetadataCopy {
    static let pageTitle = "Radio Metadata"
    static let rowSubtitleOff = "Off"
    static func rowSubtitle(sources: Int) -> String { sources == 1 ? "1 source" : "\(sources) sources" }
    static let intro = "Shows the song playing on radio channels, from a service you run. A service usually covers one radio network. Each radio channel uses the first source in the list that matches it."
    static let sourcesHeader = "Sources"
    static let sourcesFooter = "The order is priority. Channels no source matches keep the regular guide text."
    static let addSource = "Add Source"
    static let editSource = "Edit Source"
    static let serviceURL = "Service URL"
    static let serviceURLPlaceholder = "http://192.168.1.10:8080"
    static let serviceURLHelper = "No user name or password in the URL: it syncs to your other devices. Put a credential in the token."
    static let token = "Token"
    static let tokenPlaceholder = "Optional"
    static let tokenHelper = "Sent as a bearer token. Enter it again if the service's host, port, or HTTP/HTTPS scheme changes."
    static let delay = "Delay"
    static func delayValue(_ s: Int) -> String { s == 0 ? "None" : "\(s) s" }
    static let delayHelper = "How far behind live the stream plays, so the song shown matches what you hear. Set it by ear with Which Song Just Started? while a matched channel plays in Radio Mode."
    static func delayTooLong(max: Int) -> String { "This service keeps \(max) seconds of history, less than this Delay. Channels may show the regular guide text instead." }
    static let moveUp = "Move Up"
    static let moveDown = "Move Down"
    static let removeSource = "Remove Source"
    static let save = "Save"
    static let refreshHeader = "Updates"
    static let minimumRefresh = "Minimum Refresh"
    static let minimumRefreshFooter = "AerioTV never asks a source more often than this."
    static let liveUpdates = "Live Updates"
    static let liveUpdatesFooter = "Uses a live connection when a source offers one, so songs change as soon as the source knows. Off asks at the Minimum Refresh interval."
    static let test = "Test"
    static let testing = "Testing…"
    static let testFooterInactive = "Make this playlist the active one to match its channels."

    // Results (section 4.1)
    static let refusedToken = "The service refused the token."
    static let unavailable = "The service is unavailable right now."
    static let notV1 = "This address does not answer as a radio metadata service."
    static let useHTTPS = "This domain only allows secure connections. Use https:// or an IP address."
    static let badRequest = "The service rejected AerioTV's request. It is asked again after the next launch or a settings change."
    static func serviceLine(_ info: RadioMetadataServiceInfo) -> String {
        [info.name ?? "Radio metadata service", info.version].compactMap { $0 }.joined(separator: " ")
    }
    static func matched(_ n: Int, of m: Int) -> String { "matched \(n) of \(m)" }

    // URL problems
    static func urlProblem(_ p: RadioMetadataURLProblem) -> String {
        switch p {
        case .empty: return "Enter the service's URL."
        case .notHTTP: return "Use an http:// or https:// URL."
        case .noHost: return "The URL needs a host name or IP address."
        case .hasCredentials: return "Remove the user name and password from the URL. Put a credential in the token."
        }
    }

    // Delay by ear (section 5.1)
    static let whichSongStarted = "Which Song Just Started?"
    static let whichSongIntro = "Pick the song you just heard start. AerioTV sets this source's Delay from it."
    static let notListedYet = "Not listed yet? Wait a moment, then refresh."
    static let refresh = "Refresh"
    static let loading = "Loading…"
    static let noTracks = "The service has no recent songs for this channel."
    static func delaySet(_ s: Int) -> String { "Delay set to \(delayValue(s))." }
    static func currentDelay(_ s: Int) -> String { "Current Delay: \(delayValue(s))" }
    static let done = "Done"
    static let cancel = "Cancel"
}

/// Settings verdicts for a source (section 4.1), as one line.
enum RadioMetadataVerdictLine {
    static func line(for failure: RadioMetadataFailure, url: URL?) -> String {
        let hstsDomain = url.map(RadioMetadataURL.isPlainHTTPOnHSTSDomain) ?? false
        if failure.looksLikeSecureConnectionProblem || (hstsDomain && failure.verdict == .unavailable) {
            return RadioMetadataCopy.useHTTPS
        }
        switch failure.verdict {
        case .refused: return RadioMetadataCopy.refusedToken
        case .unavailable: return RadioMetadataCopy.unavailable
        case .notV1: return RadioMetadataCopy.notV1
        }
    }

    /// One line for a source's state from the engine (nil: nothing known).
    static func line(for report: RadioMetadataSourceReport?, url: URL?) -> String? {
        guard let report else { return nil }
        if report.stopped == .refused { return RadioMetadataCopy.refusedToken }
        if report.stopped == .badRequest { return RadioMetadataCopy.badRequest }
        if let f = report.lastFailure, report.info == nil { return line(for: f, url: url) }
        guard let info = report.info else { return nil }
        var s = RadioMetadataCopy.serviceLine(info) + ", " + RadioMetadataCopy.matched(report.matched, of: report.offered)
        if let f = report.lastFailure { s += ". " + line(for: f, url: url) }
        return s
    }
}
