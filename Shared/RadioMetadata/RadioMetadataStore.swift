//  RadioMetadataStore.swift
//  Aerio
//
//  Radio metadata sources: where a playlist's sources live on this device
//  (docs/RadioMetadataSource.md sections 5.1 and 5.2).
//    - the radioMetadata object: UserDefaults `radioMetadata.<playlist UUID>`
//      (JSON), the same per-playlist pattern as
//      `catchupTimeOffsetMinutes.<playlist UUID>`
//    - each token: Keychain `radioMetadataToken_<source id>`, a local item
//      plus a synchronizable copy under the same rules as `apiKey_<id>` and
//      `password_<id>` (Credentials sync)
//    - the resolve matches: a file per playlist in Application Support
//      (Caches on tvOS), never synced
//  Never logs a URL or a token.

import Foundation
import SwiftData

extension Notification.Name {
    /// A playlist's radio metadata settings or a token changed. userInfo:
    /// "playlistID" (UUID) when one playlist's settings changed, "origin"
    /// (RadioMetadataStore.Origin raw value).
    static let radioMetadataSettingsDidChange = Notification.Name("radioMetadataSettingsDidChange")
}

@MainActor
enum RadioMetadataStore {
    /// Where a change came from. A user edit is what Dispatcharr Sync and
    /// iCloud carry onwards; an applied copy is not sent back.
    enum Origin: String {
        case user, iCloud, handoff, dispatcharrSync
    }

    // MARK: Keys

    nonisolated static func settingsKey(_ playlistID: UUID) -> String { "radioMetadata.\(playlistID.uuidString)" }

    /// Set once the playlist had a source on this device or this device
    /// received the object: from then on the playlist's iCloud record always
    /// carries it, also with no sources (section 5.2).
    nonisolated static func seenKey(_ playlistID: UUID) -> String { "radioMetadataSeen.\(playlistID.uuidString)" }

    /// When a user last changed the settings here (Unix ms), and whether
    /// that change still has to reach Dispatcharr Sync (schema 4.11b).
    nonisolated static func editedAtKey(_ playlistID: UUID) -> String { "radioMetadataEditedAt.\(playlistID.uuidString)" }
    nonisolated static func pendingKey(_ playlistID: UUID) -> String { "radioMetadataPending.\(playlistID.uuidString)" }

    /// Source ids compare without case; the Keychain slot uses the
    /// uppercase form Apple writes.
    nonisolated static func tokenKey(_ sourceID: String) -> String { "radioMetadataToken_\(sourceID.uppercased())" }

    // MARK: Settings

    nonisolated static func settings(for playlistID: UUID) -> RadioMetadataSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey(playlistID)),
              let s = RadioMetadataSettings(jsonData: data) else { return RadioMetadataSettings() }
        return s
    }

    nonisolated static func hasBeenSeen(_ playlistID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: seenKey(playlistID))
    }

    nonisolated static func editedAt(_ playlistID: UUID) -> Int64 {
        Int64(UserDefaults.standard.double(forKey: editedAtKey(playlistID)))
    }

    nonisolated static func isPending(_ playlistID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: pendingKey(playlistID))
    }

    nonisolated static func setPending(_ playlistID: UUID, _ on: Bool) {
        if on { UserDefaults.standard.set(true, forKey: pendingKey(playlistID)) } else { UserDefaults.standard.removeObject(forKey: pendingKey(playlistID)) }
    }

    /// Only a user edit is pending for Dispatcharr. The iCloud playlist
    /// backup follows both user edits and a changed Dispatcharr copy.
    static func save(_ new: RadioMetadataSettings, for playlistID: UUID, origin: Origin) {
        let ud = UserDefaults.standard
        let old = settings(for: playlistID)
        let unchanged = old == new && ud.data(forKey: settingsKey(playlistID)) != nil
        if !unchanged { ud.set(new.jsonData, forKey: settingsKey(playlistID)) }
        if new.isOn || origin != .user { ud.set(true, forKey: seenKey(playlistID)) }
        if unchanged { return }
        // Tokens of removed sources go with them (section 4.2: removing a
        // source drops what AerioTV holds for it), the iCloud Keychain copy
        // included: a removal applied from iCloud, Dispatcharr Sync, or a
        // handoff is a removal everywhere, and one that came from a device
        // without iCloud Keychain (Android) would otherwise leave that copy
        // where nothing can reach it any more.
        let kept = Set(new.sources.map(\.key))
        for s in old.sources where !kept.contains(s.key) && !isUsed(s.key, outside: playlistID) {
            deleteToken(for: s.id, includingSynced: true)
        }
        if origin == .user {
            ud.set(Double(Date().timeIntervalSince1970 * 1000), forKey: editedAtKey(playlistID))
            setPending(playlistID, true)
        }
        debugLog("[RADIO-META] settings \(origin.rawValue) for \(playlistID.uuidString.prefix(8)): sources=\(new.sources.count) minRefresh=\(new.minRefreshSeconds) live=\(new.liveUpdates)")
        NotificationCenter.default.post(name: .radioMetadataSettingsDidChange, object: nil,
                                        userInfo: ["playlistID": playlistID, "origin": origin.rawValue])
        if origin == .user || origin == .dispatcharrSync { pushPlaylistRecords() }
    }

    /// One source's Delay, as the user set it (Settings or by ear).
    static func setDelay(_ seconds: Int, sourceID: String, playlistID: UUID) {
        var s = settings(for: playlistID)
        guard let i = s.sources.firstIndex(where: { $0.key == sourceID.lowercased() }) else { return }
        let d = RadioMetadataSettings.clampDelay(seconds)
        guard s.sources[i].delaySeconds != d else { return }
        s.sources[i].delaySeconds = d
        save(s, for: playlistID, origin: .user)
    }

    /// Forgets everything about a deleted playlist, except the tokens of
    /// `keepingTokensFor` (sources another playlist took over in a merge).
    static func removeAll(for playlistID: UUID, keepingTokensFor kept: Set<String> = []) {
        let s = settings(for: playlistID)
        for source in s.sources where !kept.contains(source.key) && !isUsed(source.key, outside: playlistID) {
            deleteToken(for: source.id, includingSynced: true)
        }
        let ud = UserDefaults.standard
        for key in [settingsKey(playlistID), seenKey(playlistID), editedAtKey(playlistID), pendingKey(playlistID)] {
            ud.removeObject(forKey: key)
        }
        RadioMetadataFileCacheStore.shared.remove(playlistID: playlistID.uuidString)
        NotificationCenter.default.post(name: .radioMetadataSettingsDidChange, object: nil, userInfo: ["playlistID": playlistID])
    }

    // MARK: Tokens

    nonisolated static var credentialsSyncOn: Bool {
        UserDefaults.standard.bool(forKey: "iCloudSyncEnabled") && SyncCategory.credentials.isEnabled
    }

    nonisolated static func tokenChangedAtKey(_ sourceID: String) -> String {
        "syncCredentialChangedAt.radioMetadataToken.\(sourceID.uppercased())"
    }

    /// The source's token. With Credentials sync on, in the same order as a
    /// playlist's sign-in (ServerConnection.resolveCredential: the iCloud
    /// Keychain copy first). With it off, only this device's own copy: a
    /// token stays on the device it was entered on (section 5.2), so a
    /// synced copy left from before is never used, and clearing the token
    /// here really clears it. Nil when none.
    nonisolated static func token(for sourceID: String, url: URL) -> String? {
        let key = tokenKey(sourceID)
        if credentialsSyncOn, let token = RadioMetadataToken.read(KeychainHelper.load(key: key, synchronizable: true), for: url) {
            return token
        }
        return RadioMetadataToken.read(KeychainHelper.load(key: key), for: url)
    }

    /// A token entered (or received) on this device: kept locally, and in
    /// iCloud Keychain while Credentials sync is on. Empty clears it.
    static func setToken(_ raw: String?, for sourceID: String, url: URL, origin: Origin = .user) {
        let token = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let slot = tokenKey(sourceID)
        if token.isEmpty {
            // A cloud copy may already belong to the new address while
            // this device is still editing the old one.
            let local = RadioMetadataToken.read(KeychainHelper.load(key: slot), for: url) != nil
            let synced = credentialsSyncOn && RadioMetadataToken.read(KeychainHelper.load(key: slot, synchronizable: true), for: url) != nil
            guard local || synced else { return }
            if local {
                KeychainHelper.delete(slot)
                UserDefaults.standard.removeObject(forKey: tokenChangedAtKey(sourceID))
            }
            if synced { KeychainHelper.delete(slot, synchronizable: true) }
        } else {
            guard let value = RadioMetadataToken.storedValue(token, for: url) else { return }
            KeychainHelper.save(value, for: slot)
            if credentialsSyncOn { KeychainHelper.save(value, for: slot, synchronizable: true) }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: tokenChangedAtKey(sourceID))
        }
        debugLog("[RADIO-META] token \(token.isEmpty ? "cleared" : "set") for source \(sourceID.prefix(8)) (\(origin.rawValue))")
        NotificationCenter.default.post(name: .radioMetadataSettingsDidChange, object: nil, userInfo: ["origin": origin.rawValue])
    }

    static func deleteToken(for sourceID: String, includingSynced: Bool) {
        KeychainHelper.delete(tokenKey(sourceID))
        if includingSynced { KeychainHelper.delete(tokenKey(sourceID), synchronizable: true) }
        UserDefaults.standard.removeObject(forKey: tokenChangedAtKey(sourceID))
    }

    /// Whether another playlist on this device has the source (one copied
    /// over in a merge): its token stays.
    private static func isUsed(_ sourceKey: String, outside playlistID: UUID) -> Bool {
        let prefix = "radioMetadata."
        let own = settingsKey(playlistID)
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) && key != own {
            guard let id = UUID(uuidString: String(key.dropFirst(prefix.count))) else { continue }
            if settings(for: id).sources.contains(where: { $0.key == sourceKey }) { return true }
        }
        return false
    }

    /// Every source id of every playlist on this device (for the iCloud
    /// Keychain copy and clear paths).
    nonisolated static func allSourceIDs(playlistIDs: [UUID]) -> [String] {
        playlistIDs.flatMap { settings(for: $0).sources.map(\.id) }
    }

    // MARK: iCloud

    /// The object for the playlist's iCloud record, or nil while it stays
    /// out (section 5.2: until the playlist had a source here, or this
    /// device received the object).
    nonisolated static func recordObject(for playlistID: UUID) -> [String: Any]? {
        let s = settings(for: playlistID)
        guard s.isOn || hasBeenSeen(playlistID) else { return nil }
        return s.jsonObject
    }

    // MARK: Set up another device (docs/DeviceSetupHandoff.md)

    /// The payload's `radioMetadata`, with each source's token when set;
    /// nil when the playlist has no sources.
    static func handoffPart(for playlistID: UUID) -> SetupProtocol.RadioMetadataPart? {
        let s = settings(for: playlistID)
        guard s.isOn else { return nil }
        let sources = s.sources.compactMap { source -> SetupProtocol.RadioMetadataPart.Source? in
            guard case .success(let url) = RadioMetadataURL.validate(source.url) else { return nil }
            return .init(id: source.id, url: source.url, delaySeconds: source.delaySeconds, token: token(for: source.id, url: url))
        }
        guard !sources.isEmpty else { return nil }
        debugLog("[SETUP] payload radioMetadata sources=\(sources.count) tokens=\(sources.filter { $0.token != nil }.count)")
        return SetupProtocol.RadioMetadataPart(sources: sources, minRefreshSeconds: s.minRefreshSeconds, liveUpdates: s.liveUpdates)
    }

    /// A received payload's sources replace this device's; each token is
    /// stored as one entered here.
    static func applyHandoff(_ part: SetupProtocol.RadioMetadataPart, to playlistID: UUID) {
        let object: [String: Any] = [
            "sources": part.sources.map { ["id": $0.id, "url": $0.url, "delaySeconds": $0.delaySeconds] as [String: Any] },
            "minRefreshSeconds": part.minRefreshSeconds,
            "liveUpdates": part.liveUpdates,
        ]
        let settings = RadioMetadataSettings(jsonObject: object)
        guard settings.isOn else { return }
        save(settings, for: playlistID, origin: .handoff)
        for s in part.sources {
            if let t = s.token, !t.isEmpty, case .success(let url) = RadioMetadataURL.validate(s.url) {
                setToken(t, for: s.id, url: url, origin: .handoff)
            }
        }
    }

    private static func pushPlaylistRecords() {
        guard let ctx = WatchProgressManager.modelContext,
              let servers = try? ctx.fetch(FetchDescriptor<ServerConnection>()) else { return }
        SyncManager.shared.pushServers(servers.filter { !$0.isGone })
    }
}

// MARK: - Device cache of resolve matches (section 4.2)

@MainActor
final class RadioMetadataFileCacheStore: RadioMetadataCacheStore {
    static let shared = RadioMetadataFileCacheStore()

    /// Application Support, or Caches on tvOS, which has no writable
    /// Application Support (AppCacheDirectory).
    private var directory: URL? {
        AppCacheDirectory.url.appendingPathComponent("RadioMetadata", isDirectory: true)
    }

    private func file(_ playlistID: String) -> URL? {
        directory?.appendingPathComponent("\(playlistID).json")
    }

    func load(playlistID: String) -> RadioMetadataResolveCache? {
        guard let url = file(playlistID), let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return try? d.decode(RadioMetadataResolveCache.self, from: data)
    }

    func save(_ cache: RadioMetadataResolveCache, playlistID: String) {
        guard let dir = directory, let url = file(playlistID) else { return }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        guard let data = try? e.encode(cache) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func remove(playlistID: String) {
        guard let url = file(playlistID) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
