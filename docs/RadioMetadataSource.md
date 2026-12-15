# Radio metadata source (v1)

**Status:** draft, 2026-12-10. Apple implements listening, the Live TV
channel list, and every sync path of section 5.2.
Android does not implement it yet.
AerioTV for Apple and AerioTV for Android both implement this contract. This
file is meant to be identical in both repos at `docs/RadioMetadataSource.md`,
like `docs/DeviceSetupHandoff.md`, so change both in the same session. Where
the two apps use different names, this file gives the Apple name, marked
"Apple:". Android names are added when Android implements it.

## 1. Overview

### 1.1 Why

Radio does not fit the EPG model. An EPG describes programs that last hours
and is refreshed every few hours, so a playlist's guide data usually lists a
radio channel as one block per day ("SiriusXM Hits 1"). What a listener wants
to know is the song on air, and that changes every few minutes.

That information exists, but not where AerioTV already looks. A playlist's
radio streams often carry audio only, with no song information, and the
regular EPG cannot keep up. Song data comes from sources specific to each
radio network, each with its own API, keys, and rate limits. Building those
into AerioTV would tie the app to particular providers.

This proposal keeps AerioTV free of provider-specific code while still
enriching radio channels with what is actually playing. A small HTTP contract
lets a service run by the user do the provider-specific work.

### 1.2 What it is

A radio metadata source is an optional HTTP service, run by the user, that
gives AerioTV near real-time "now playing" data (song, artist, album,
artwork) for radio channels.

AerioTV knows nothing about where the data comes from. Matching a channel to
a station, fetching and filtering upstream data, and holding upstream API keys
all happen in the service. Any service that implements this file works, so a
user swaps one for another by changing a URL.

A service usually covers one radio network, so a playlist holds an ordered
list of sources: for example a SiriusXM service first and an iHeartRadio
service second. Each radio channel uses the first source that matches it
(section 4.2).

- Scope: only channels AerioTV treats as radio: Dispatcharr
  `effective_is_radio`, M3U `radio="true"`, Xtream `radio_streams` (Apple:
  `ChannelDisplayItem.isRadio`). Other channels are never sent.
- Now playing data is held in memory only. It is never written to the EPG
  cache and never replaces programmes in the guide (Apple: `GuideStore`).
  Only resolve matches are kept on the device (section 4.2).
- It never affects playback. A service that is down, slow, or wrong only
  means the regular EPG text shows instead.

## 2. Roles

| Side | Does | Never does |
|------|------|------------|
| AerioTV | Sends descriptors of its radio channels to its sources in order (section 4.2), asks each source for now playing for the stations it needs (section 4.3), applies the user's delay and the player's position (section 5.4), displays the result | Contain provider names, matching rules, upstream URLs, or upstream keys |
| Service | Matches descriptors to stations, polls upstream sources, drops ads and fillers, keeps timestamped track history, tells AerioTV when to ask again | Receive stream URLs or playlist credentials |

## 3. Conventions

- Base URL: set by the user for each source (section 5.1), e.g.
  `http://192.168.1.10:8080`. Every path below is relative to it. It must not
  contain a user name or password, because it syncs between devices
  (section 5.2); a credential goes in the token.
- Reachability: `https://` works everywhere, and plain `http://` works to IP
  addresses and most domains. Apple: AerioTV reaches the service only through
  `URLSession` (section 5.3), which always upgrades domains whose top-level
  domain is on the HSTS preload list (`.app`, `.dev`, `.page`, and others) to
  HTTPS, so plain `http://` to such a host fails. Use `https://` or an IP
  address for it.
- Bodies are UTF-8 JSON. Requests with a body send
  `Content-Type: application/json`. Responses are `application/json`,
  except the event stream (section 4.4).
- Times are RFC 3339 in UTC with a `Z` suffix. Fractional seconds are
  optional.
- Both sides ignore fields they do not know. An optional field that is
  absent or `null` means "unknown".
- AerioTV sends `Accept-Encoding: gzip`. Services should compress.
- Auth: if the user sets a token, AerioTV sends
  `Authorization: Bearer <token>` on every request. A service that needs a
  token answers 401 without one.
- AerioTV sends `User-Agent: AerioTV/<version> (<platform>)`.
- Two kinds of identifier, both opaque strings:

  | Name | Owner | Meaning |
  |------|-------|---------|
  | `key` | AerioTV | The channel's id in AerioTV (Apple: `ChannelDisplayItem.id`). The service echoes it back and never interprets it. Unique within one request. |
  | `id` | Service | A station, e.g. `sxm:hits1` (ids in this file are made up; each service picks its own scheme). AerioTV never parses it. It must stay stable while the station exists, because AerioTV caches resolve results. It only needs to be unique within one service: AerioTV keeps ids per source. |

## 4. Endpoints

| Method and path | Required | Purpose |
| ----------------- | ---------- | --------- |
| `GET /v1` | Yes | Service info and capabilities |
| `POST /v1/resolve` | Yes | Match AerioTV's radio channels to stations |
| `POST /v1/nowplaying` | Yes | Current track and recent history for stations |
| `POST /v1/events` | No | The same data as a Server-Sent Events stream |

### 4.1 `GET /v1`

```json
{
  "name": "aerio-radio-meta",
  "version": "0.1.0",
  "transports": ["poll", "sse"],
  "min_poll_seconds": 10,
  "max_ids": 500,
  "max_history_seconds": 900
}
```

| Field | Type | Default | Meaning |
| ------- | ------ | --------- | --------- |
| `name` | string | none | Free text, shown in Settings |
| `version` | string | none | Free text, shown in Settings |
| `transports` | array of string | `["poll"]` | `poll` (section 4.3) and, optionally, `sse` (section 4.4) |
| `min_poll_seconds` | integer | 10 | AerioTV never polls this source more often than this |
| `max_ids` | integer | 500 | Most keys per resolve request and most ids per now playing request or stream. AerioTV splits larger sets. |
| `max_history_seconds` | integer | 600 | Largest `history_seconds` the service honours. At least 300, the largest Delay, is recommended, so every Delay works (section 5.1). |

A 200 with a JSON object means the service speaks v1.

When the URL or token is saved, or on Test (section 5.1), Settings reports
the answer: a 401 or 403 means the service refused the token; a 429, a 5xx,
a timeout, or a network error means it is unavailable right now; any other
answer (404, an HTML page, a JSON body that is not an object) means it does
not speak v1.

AerioTV also calls `GET /v1` once per app session before the first other
call to that source. There, every failure is handled as in section 4.5:
AerioTV backs off and calls `GET /v1` again before anything else goes to
that source.

### 4.2 `POST /v1/resolve`

Request:

```json
{
  "channels": [
    { "key": "1042", "name": "SXM 2 - Hits 1", "number": "2", "group": "SiriusXM", "tvg_id": "SXMHits1.us" },
    { "key": "1043", "name": "Some Local FM", "number": "900", "group": "Radio", "tvg_id": null }
  ]
}
```

| Field | Type | Required | Meaning |
| ------- | ------ | ---------- | --------- |
| `key` | string | Yes | The channel's id in AerioTV (Apple: `ChannelDisplayItem.id`) |
| `name` | string | Yes | Channel name (Apple: `.name`) |
| `number` | string | No | Channel number, a string so `2.1` survives (Apple: `.number`). When the playlist gives none, AerioTV sends the channel's position in the list, so a service should not match on it alone (section 6). |
| `group` | string | No | Channel group name (Apple: `.group`) |
| `tvg_id` | string | No | The channel's tvg-id (Apple: `.tvgID`) |

Response:

```json
{
  "catalog": "2026-12-10T15:00:00Z",
  "channels": {
    "1042": { "id": "sxm:hits1", "name": "SiriusXM Hits 1", "logo_url": "https://example.invalid/logo/hits1.png" },
    "1043": null
  }
}
```

- Every requested key appears. `null` means no match. A missing key counts
  as `null`.
- Several keys may map to the same `id` (an HD and an SD copy of a channel).
- `name` in a match is optional. Settings uses it to show what each channel
  matched.
- `logo_url` in a match is optional: the station's logo, an absolute http or
  https URL, square, 300 px or larger preferred. AerioTV keeps it with the
  match and uses it only for a channel the playlist gives no logo
  (section 5.5). The playlist's logo always wins. A changed logo comes with
  a changed `catalog`.
- `catalog` is optional, an opaque version of the service's station list,
  logos, and matching rules. It reappears in section 4.3 and 4.4 responses; when it
  differs from the value AerioTV resolved against, AerioTV resolves again.
  It is compared only when present: an answer without it leaves the last
  value alone, so a service that never sends it has a catalog that never
  changes. A service whose ids can change (lost
  state, a new id scheme) sends `catalog` and changes it whenever they do,
  so AerioTV resolves again instead of polling ids that no longer exist.

With several sources, AerioTV resolves lazily, in list order:

1. The first source gets every radio channel.
2. Each later source gets only the channels that no earlier source matched.
3. Channels that no source matches keep the regular EPG.

So a channel that more than one source could match uses the first one, and
list order is priority. A wrong match is fixed in that service (an alias or
an exclusion) or by moving the source down the list.

If a source fails during resolve (any section 4.5 error), AerioTV keeps that
source's matches from its last successful resolve, provided the source still
has the same id, URL, and token. It reuses a match only if that channel's
descriptor has not changed. On first use, or after any of those values
change, that source has no cached match for the affected channel and it
continues to the next source.

While the app is active, AerioTV retries a failed source's resolve on the
section 4.5 backoff, except after a 401 or 403, which wait for the user to
change something, and a 400, which waits as section 4.5 says. The first success from that source, the retry or any
other request, runs the whole pass again from the top, so priority comes
back.

Removing a source drops its cached matches and metadata. Changing a source's
URL or token drops that source's cached matches and metadata before resolving
again. Reordering sources triggers a new pass in the new order; matches from
an unreachable source may be reused only for channels not already claimed by
an earlier source.

AerioTV runs the whole pass again when any of these happens:

- the playlist's set of radio channels, or any descriptor, changes;
- a source is added, removed, or moved, or its URL or token changes;
- any source's `catalog` changes;
- a source that failed in the last pass succeeds again;
- a source answers `null` for a station (section 4.3), at most once every
  10 minutes per playlist, so a service that keeps doing so cannot cause a
  loop;
- 24 hours have passed since the last pass.

The matches are kept on the device, not synced, so opening the app does not
resolve again unless one of these applies. AerioTV never polls a channel that
no source matched.

### 4.3 `POST /v1/nowplaying`

Request:

```json
{ "ids": ["sxm:hits1", "sxm:rock"], "known": { "sxm:hits1": "9a12", "sxm:rock": "b41c" }, "history_seconds": 150 }
```

| Field | Type | Required | Meaning |
| ------- | ------ | ---------- | --------- |
| `ids` | array of string | Yes | 1 to `max_ids` station ids, without duplicates |
| `known` | object | No | Station id to the `rev` AerioTV holds for it. The service leaves out a station whose `rev` still matches. AerioTV leaves out a station it needs in full, for example after the Delay or the player's lag (section 5.4) grows and it needs more history. |
| `history_seconds` | integer | No | Default 0. Return every track whose time on air overlaps the last `history_seconds`, not only the current one. 0 means only the track on air now, so during a break `tracks` is empty. Clamped to `max_history_seconds`. |

Response (here `sxm:hits1` is unchanged, so it is left out):

```json
{
  "poll_after": 24,
  "catalog": "2026-12-10T15:00:00Z",
  "channels": {
    "sxm:rock": {
      "rev": "c07e",
      "tracks": [
        {
          "title": "Please Forgive Me",
          "artist": "Bryan Adams",
          "album": "So Far So Good",
          "artwork_url": "https://example.invalid/art/rock.jpg",
          "kind": "song",
          "started_at": "2026-12-10T15:02:11Z"
        },
        {
          "title": "Summer of '69",
          "artist": "Bryan Adams",
          "kind": "song",
          "started_at": "2026-12-10T14:58:40Z",
          "ended_at": "2026-12-10T15:02:11Z"
        }
      ]
    }
  }
}
```

| Field | Type | Required | Meaning |
| ------- | ------ | ---------- | --------- |
| `poll_after` | integer | Yes | Seconds, 1 or more. The earliest time new data can exist, e.g. until the service's next upstream refresh plus a little jitter. May be 120 or more for slow sources. |
| `catalog` | string | No | As in section 4.2 |
| `channels` | object | Yes | Station id to station entry |

`channels` rules:

- A requested id appears when it is not in `known`, or when its `rev` differs
  from the one in `known`. Otherwise it is left out, and AerioTV keeps what it
  holds for it.
- An entry replaces everything AerioTV holds for that station.
- `null` for an id means the service has no such station: it never had it,
  or the station has left its catalog. AerioTV drops it and runs the
  resolve pass again (section 4.2). A station the service still carries but
  has nothing to show for is an entry with empty `tracks`, never `null`.
- AerioTV ignores ids it did not ask for.
- A service may ignore `known` and `history_seconds` and always send full
  current data. That is valid.

A station entry is `{ "rev": "...", "tracks": [...] }`.

- `rev` is optional and opaque. It changes whenever the station's history
  changes: a new track, an `ended_at` being set, a field corrected on any
  track the service still holds, or the entry being emptied or restored
  around an upstream failure (below). Tracks ageing out of a window do not
  count, and `rev` never depends on `history_seconds`, so a window moving on
  never changes it. AerioTV may then hold tracks older than its window,
  which is harmless because section 5.4 picks by time. A hash of
  every track the service holds for the station works and survives a service
  restart, as long as old tracks are only dropped when a new one starts. A
  hash of the newest track alone is not enough: it misses corrections to
  older tracks. Without `rev`, AerioTV never lists the station in `known`, so
  it always gets it in full.
- `tracks` is newest first. An empty array means nothing displayable is known
  (an ad break, or the source has nothing).
- Freshness is the service's job. AerioTV only sees whether the service
  answers, not whether the service's upstream still works, so a service that
  kept serving held tracks after its upstream died would show the last track
  forever (section 5.4). When a station has had no successful upstream
  refresh for about 10 minutes, the service sends it with empty `tracks` and
  a new `rev` until the upstream recovers. A station the upstream simply
  stops listing while it keeps working (a long song, a quiet channel) keeps
  its last track; that is not a failure.

Track fields:

| Field | Type | Required | Meaning |
| ------- | ------ | ---------- | --------- |
| `title` | string | Yes | Song title, or the segment or show name for talk and sports |
| `started_at` | time | Yes | When it went on air. A source without timestamps uses the time the service first saw it. |
| `ended_at` | time | No | Set once it is over. Absent on the item still on air. |
| `artist` | string | No | One display string. The service joins multiple artists. |
| `album` | string | No | |
| `artwork_url` | string | No | Absolute http or https URL. Square, 300 px or larger, preferred. |
| `duration` | number | No | Expected length in seconds, when known. Lets AerioTV draw a progress bar. |
| `show` | string | No | On-air show name, e.g. a DJ show playing the song |
| `subtitle` | string | No | One more display line, for any `kind`: a game score ("SJ 3 - LA 6 • Final"), a segment topic, a tagline. Not the show name, which is `show`. |
| `kind` | string | No | `song`, `talk`, `sports`, or `other`. Unknown values read as `other`. |

Ads, promos, and fillers never appear. The service drops them, and a gap
between one track's `ended_at` and the next track's `started_at` is how a
break shows.

### 4.4 `POST /v1/events` (optional)

Offered only when `transports` includes `sse`. The request body is the same
as section 4.3. AerioTV adds `Accept: text/event-stream`. The response
uses `Content-Type: text/event-stream` and stays open.

```
retry: 5000

event: nowplaying
data: {"catalog":"2026-12-10T15:00:00Z","channels":{"sxm:hits1":{"rev":"9a12","tracks":[...]},"sxm:rock":{"rev":"c07e","tracks":[...]}}}

: ping

event: nowplaying
data: {"channels":{"sxm:rock":{"rev":"d211","tracks":[...]}}}

```

- The format is the WHATWG HTML "Server-sent events" format. Every event is
  `event: nowplaying`, and its `data` is a section 4.3 response without
  `poll_after`. Events carry no `id` line; `known` does that job.
- The first event follows the section 4.3 rules for `known`. It is sent as
  soon as the stream opens, without waiting for an upstream refresh, even
  when every station matched `known` (`"channels": {}`). It confirms the
  stream and delivers `catalog`. Each later event carries only the stations
  that changed.
- Each event has exactly one `data` line, it is the last line of the event,
  and the JSON in it has no newlines. A client can then act on the `data`
  line alone.
- The service sends a comment line (`: ping`) at least every 15 seconds. That
  keeps proxies and NAT mappings from closing an idle connection and lets
  AerioTV detect a dead one.
- The service may close the stream at any time. AerioTV reconnects after the
  `retry` value (default 5 seconds), with `known` rebuilt from what it holds,
  so nothing is missed and nothing unchanged is sent again. `retry` applies
  only after a stream that delivered its first event; a failed connect
  follows section 4.5 (section 5.3).
- Services behind nginx should send `X-Accel-Buffering: no`, or turn off
  proxy buffering, so events are not held back.

### 4.5 Errors

Error bodies: `{ "error": "<code>", "message": "<text>" }`.

| Status | Code | AerioTV does |
| -------- | ------ | -------------- |
| 400 | `bad_request` | Logs it and stops asking this source until its settings or channel descriptors change, or the next app session (section 4.1), so a fixed app build recovers without the user doing anything |
| 401, 403 | `unauthorized` | Stops. Settings shows that the service refused the token. |
| 413 | `too_many_ids` | Splits the request in half and retries |
| 429 | `rate_limited` | Waits `Retry-After` seconds (Apple caps this at one day), or backs off. Another request succeeding does not shorten an explicit wait. |
| 5xx, timeout, network error | any | Backs off: 15 s, doubling, at most 10 minutes. A success resets it. |
| Any other status | any | Backs off as for 5xx |

A 200 whose body is not the expected JSON (an HTML page from a proxy, a
captive portal, or a bot challenge) is a failure, never empty data, and
backs off as for 5xx. So is a JSON object without its `channels` object.
A missing or invalid `poll_after` (absent, not a number, or below 1) is
tolerated and read as 0, so the interval falls back to Minimum refresh and
`min_poll_seconds`. A station entry that is not valid (no `tracks` array, or
a track without `title` or `started_at`) is ignored and is not a success for
that station (section 5.4).

All of this applies to the one source that answered. Other sources carry on.

## 5. AerioTV behaviour

### 5.1 Settings

Per playlist: an ordered list of sources (empty means off), plus two
settings for the whole playlist. Different playlists can use different
sources.

Each source:

| Setting | Values | Default |
| --------- | -------- | --------- |
| Service URL | An `http://` or `https://` URL with no user name or password in it | None, required |
| Token | Optional string | Empty |
| Delay | 0 to 300 seconds. Shifts metadata to match the stream, which usually runs behind live. Per source, because each network's streams can lag differently. | 0 |

The whole playlist:

| Setting | Values | Default |
| --------- | -------- | --------- |
| Minimum refresh | 15, 30, 60, or 120 seconds | 30 |
| Live updates | Use `/v1/events` when a source offers it. The default may change after testing (section 8). | Off |

Sources can be reordered; the order is priority (section 4.2). Each source
has an id, a UUID made when it is added, which stays the same on every device.

When a source's Delay is more than its `max_history_seconds`, Settings warns
that the source keeps too little history for that Delay. Up to that point
the delayed track is always in the response, because a response includes
every track on air at some point in the requested window (section 4.3).
AerioTV still uses the source; a channel whose delayed track is no longer in
the history shows the regular EPG text (section 5.4).

Apple storage: the `radioMetadata` object (section 5.2) in UserDefaults keyed
by the playlist's UUID, the same pattern as
`catchupTimeOffsetMinutes.<playlist UUID>`. Each token in the Keychain as
`radioMetadataToken_<source id, uppercase>`: a local item, plus a synchronizable copy
under the same rules as `apiKey_<id>` and `password_<id>` (section 5.2).
The Keychain item includes the service origin (scheme, host, and effective port).
A path change keeps the token. Changing the origin requires a token for the
new origin, even if the source id stays the same. Settings and device setup
also use only a matching token. Tokens from earlier test builds without an
origin must be entered again.

A Test action runs `GET /v1` against every source, then a full resolve pass,
then shows one line per source: "<name> <version>, matched N of M", where M
is the number of channels that reached that source. A plain-HTTP URL that
fails on an HSTS-preloaded domain gets a message to use `https://` or an IP
address.

Setting the Delay by ear: while a matched radio channel plays, AerioTV offers
"Which song just started?". Opening it records the time and the player's lag
(section 5.4). AerioTV asks the channel's source for that station with
`history_seconds` set to `max_history_seconds` and lists the tracks, newest
first. The user picks the one they just heard start, and that source's Delay
becomes the recorded time minus the track's `started_at` minus the recorded
lag, rounded to the second and clamped to 0 to 300. A late source may not
list the song yet, so the sheet offers a refresh, no more often than
`min_poll_seconds`, with a hint such as "Not listed yet? Wait a moment."
The waiting sheet takes the next available polling slot ahead of an
automatic poll. Dismissing the sheet releases that slot.
Waiting does not change the result, because the time was recorded when the
sheet opened. With a service that only has first-seen times, the result can
be off by up to its upstream refresh interval.

### 5.2 Sync

The settings follow the playlist everywhere a playlist travels, the same way
the catch-up offset does. Unlike the catch-up offset, they also use
Dispatcharr Sync, the only path that carries them between Apple and Android
devices on its own.

| Path | Plain values | Token |
| ------ | -------------- | ------- |
| Playlist sync (Apple: the playlist's iCloud record, `SyncManager.serializeRecord`; Android: the playlist's Google Drive record) | `radioMetadata` object, below | The same path as the playlist's own sign-in, keyed by source id. Apple: a synchronizable copy in iCloud Keychain. Android: the Drive Credentials file. Never in the playlist record. |
| Set up another device (`docs/DeviceSetupHandoff.md`, in `playlist`) | `radioMetadata` object, sent only when `sources` is not empty | `token` in each source entry, sent only when set. The handoff payload is already encrypted. |
| Dispatcharr Sync, Dispatcharr playlists only (`docs/DispatcharrSyncSchema.md` section 4.11b) | `radioMetadata` category, the same object, written and applied by the base (signed-in) profile only; a change made under another profile is kept pending and participates in the normal merge at the next base-profile session | Never. Source URLs are not secrets; tokens are. |

```json
"radioMetadata": {
  "sources": [
    { "id": "3F2A6C1E-8B4D-4C2A-9E1F-0A7B5C3D2E10", "url": "http://192.168.1.10:8080", "delaySeconds": 45 },
    { "id": "9C1D4E2B-7A3F-4B6C-8D0E-1F2A3B4C5D6E", "url": "http://192.168.1.10:8081", "delaySeconds": 15 }
  ],
  "minRefreshSeconds": 30,
  "liveUpdates": false
}
```

- `sources` is in priority order. An empty array means off.
- In playlist sync, a writer leaves the object out until the playlist has
  had at least one source on that device or the device has received the
  object. From then on it always sends the whole object, also when `sources`
  is empty, so turning radio metadata off on one device turns it off on the
  others. An absent object leaves the receiver's settings untouched, which is
  also how records from older builds look. So a device that never had
  sources, for example one just updated, cannot wipe sources another device
  set up.
- A present object replaces all of the receiver's values. A field missing
  from it takes its default.
- Source ids compare without case (Apple writes uppercase, Android
  lowercase), so each token stays with its source.
- For a Dispatcharr playlist with Dispatcharr Sync on, the Dispatcharr Sync
  copy wins over the playlist record's (`docs/DispatcharrSyncSchema.md`
  section 10a, Rule 1). The playlist record keeps carrying it as a backup.
- `token` never appears in a playlist sync record.
- Tokens follow the same rules as the playlist's own sign-in, including the
  Credentials item in Sync Categories. With it off, a token stays on the
  device it was entered on. Clearing synced credentials (Apple: Delete
  Credentials from iCloud) clears the synced tokens too, and leaves each
  device's local copy.
- The token is included in the encrypted device-setup handoff only when set.
- Adding `radioMetadata` to the handoff payload changes
  `docs/DeviceSetupHandoff.md`, in both repos, in the same session. A change
  to the object's shape also changes `docs/DispatcharrSyncSchema.md`
  section 4.11b, in both repos, the same day.

### 5.3 When AerioTV asks

Two interests, merged by one scheduler into a single request per source per
round:

| Interest | Ids | Interval | Runs while |
|----------|-----|----------|------------|
| Listening | The radio channel playing (Radio Mode or the full-screen player), asked of its source only | The largest of `poll_after`, Minimum refresh, and `min_poll_seconds` | The app is active, and in the background while Radio Mode audio plays where the platform allows it |
| Browsing | Every matched radio channel in the playlist, each asked of its own source | The largest of `poll_after`, Minimum refresh, `min_poll_seconds`, and 60 seconds | The Live TV list or guide is on screen and the app is active |

Apple runs the browsing interest while the Live TV list is visible,
including filtered results. The guide grid does not yet request it.
The playing station is included once when polls coincide, and left out
of browsing polls when covered by a live stream.

`poll_after`, `min_poll_seconds`, `max_ids`, backoff, and Live updates
streams are all per source.

- Apart from the Test action and the "Which song just started?" sheet
  (section 5.1), nothing else ever sends a request. Scrolling only reads
  from memory.
- When the browsing set first appears, rows show the regular EPG until the
  first response lands.
- Battery saver (Apple: Low Power Mode) doubles every interval and turns Live
  updates off.
- On a constrained network (Apple: Low Data Mode), browsing stops; listening
  continues.
- A now-playing request has one `history_seconds` for all its ids: the
  largest that any of them needs. A station needs its source's Delay plus
  its lag (section 5.4) plus 120, clamped to `max_history_seconds`.
- The data AerioTV holds for a station reaches back to when it last received
  an entry for it, minus the `history_seconds` of that request or stream.
  When that point is later than the station's `t` (section 5.4), for example
  after a long pause or a rewind, AerioTV asks again with the station left
  out of `known` (section 4.3). That request goes out as soon as Minimum
  refresh, `min_poll_seconds`, and any backoff allow, without waiting for
  `poll_after`: the service already holds the older tracks. The 120 seconds
  of margin keeps small changes in the lag from causing a new request.
- While a station's `t` is more than `max_history_seconds` before now,
  AerioTV does not ask for it.
- With Live updates on and `sse` offered, the listening interest uses a
  stream instead of polling. AerioTV closes it when listening stops, and
  goes back to polling after 3 failed connects in a row. A connect that does
  not deliver its first event (section 4.4) within the stream's timeout
  (below) has failed; pings do not count toward it. A failed connect is a
  failed request under section 4.5: a 400, 401, or 403 stops the source, a
  429 waits for `Retry-After`, and anything else backs off from 15 seconds.
  When what the
  stream covers changes (the channel playing; its source or station id
  after a resolve pass; its source's Delay; or the data held no longer
  reaching back to `t`, as above), AerioTV closes the stream and, if the
  channel still has a match, opens a new one to that source with
  the new `ids` and `history_seconds`, with `known` following section 4.3.
  A channel left with no match shows the regular EPG text.
- Every request, polls and streams alike, goes directly through the
  platform's standard HTTP client. Apple: `URLSession`, never `HTTPRouter` or
  `NWHTTPClient`. The stream's request timeout (about 45 seconds, three
  missed pings) is how a dead connection is noticed.

### 5.4 Picking what to show

Let `t` be the moment the audio being heard went out on air: now minus the
Delay of the channel's source, minus the player's lag.

- The Delay is how far behind live the listener hears the stream during
  normal live playback, everything included: the stream's own lag and the
  distance a live player normally keeps from the stream's newest data. That
  distance differs a little between players, so a Delay synced from another
  device can be a few seconds off.
- The lag is how far playback is behind that normal live position: the
  player's distance from the stream's newest data minus the distance it
  normally keeps there (Apple: the player's configured live offset), never
  below 0. It is 0 during normal live playback, grows while paused, after a
  rewind, or in catch-up playback, and shrinks as playback catches up. A
  player that cannot tell uses 0. Only the channel being listened to has a
  lag; every other station uses 0.

Comparing `t`, from the device's clock, with `started_at`, from the
service's, assumes both clocks are synchronised (NTP). A Delay set by ear
(section 5.1) also absorbs the device's clock offset, so a Delay synced from
another device may need setting again on a device whose clock is off.

If `t` is more than `max_history_seconds` before now, AerioTV shows the
regular EPG text. Otherwise it shows the newest track with `started_at` at
or before `t` and either no `ended_at` or an `ended_at` after `t`. If there
is none, or if the station's data is stale, AerioTV shows the regular EPG
text instead.

Data is stale when its last success is older than 10 minutes, plus the
station's current poll interval when it is polled rather than streamed
(section 5.3, after any battery-saver doubling). A success is a section 4.3
request that asked for the station, or anything (an event or a `: ping`)
delivered by an open section 4.4 stream that covers it. A station left out
of a response because its `rev` matched still counts as a success. So a long
`poll_after` never expires good data, and data still disappears about 10
minutes after requests start failing. When the service's own upstream fails
instead, the service empties the station after about 10 minutes
(section 4.3), with the same result.

### 5.5 Where it shows

First step (listening):

| Surface | Change |
| --------- | -------- |
| System media controls (Apple: lock screen and Control Center) | Title = track title, artist = track artist, else `subtitle`, album = channel name. Artwork = `artwork_url`, falling back to the channel logo. With `duration`, a progress bar whose elapsed time is `t` minus `started_at` (section 5.4), so it follows the delayed audio. |
| Radio Mode card and sheet (phones and tablets) | Track artwork and song information. The sheet shows a larger cover and the album name when available. |
| Radio Mode banner (TVs) | Track artwork and track line under the channel name |
| Full-screen player, a radio channel playing alone (its audio-only card) | Track artwork and track line in place of "Audio Only" |
| Live TV channel list | The current track title and artist (or subtitle) replace the programme text and timeline. The channel keeps its logo and expanded guide schedule. |

If track artwork is missing or fails to load, the playback surfaces fall
back to the station's usual logo. Later step: separate search results and
the current cell of a radio channel in the guide. The guide never gets a
block per song.

On these surfaces, in both steps, "the channel logo" of a channel the
playlist gives no logo is its match's `logo_url` (section 4.2). The
playlist's logo always wins.

Not affected: the EPG disk cache, Multiview tiles, and on Apple, Top Shelf
and CarPlay lists.

### 5.6 Privacy

AerioTV sends each source, for radio channels only:

- channel names, numbers, groups, tvg-ids, and AerioTV's channel ids, for
  the channels no earlier source matched;
- which of its stations AerioTV wants data for, which shows what is being
  listened to.

It never sends stream URLs, playlist credentials, or Dispatcharr keys. The
tokens are never logged, and source URLs are logged only through the app's
log sanitizer (Apple: `DebugLogger.sanitize`).

## 6. Notes for service authors

This section is guidance, not part of the contract.

- Scope: a service usually covers one radio network. Return `null` for
  channels that are not yours: AerioTV then offers them to the next source
  in the user's list.
- Matching: return `null` rather than guessing. A wrong match also keeps
  later sources from ever seeing that channel. A useful order is:
  1. an exact `tvg_id`;
  2. a channel number taken from the name (e.g. `SXM 2 - Hits 1`) checked
     against the source's channel numbers;
  3. a normalised name, with brand words, punctuation, and number prefixes
     removed;
  4. aliases the user configures.
- Upstream: prefer one all-stations request per refresh, shared by every
  client, over one request per station. For sources that only offer
  per-station data, poll only stations some client asked for in the last few
  minutes.
- Upstream API keys live in the service's own config, never in AerioTV.
- Auth: on a home network a token is optional. When the service can be
  reached from outside it, for example through a reverse proxy, require one:
  check `Authorization: Bearer <token>` against a token in the service's own
  config, compare in constant time, answer 401 when it is missing or wrong,
  and serve over `https://` so the token never travels in the clear.
- Reverse proxies: AerioTV cannot complete a proxy's own login, so the proxy
  lets the service's paths through and the service checks the token. In
  Pangolin that is a "Bypass Auth" rule for `/v1/*`, the same way `/api/*`
  works for Dispatcharr. Pangolin's Header Auth does not fit: it expects
  `Authorization: Basic`, while AerioTV sends the token in that same header
  as `Bearer`.
- Record first-seen times when a source has no timestamps, and keep at least
  `max_history_seconds` of history per station.
- Quiet stations: when a working upstream stops listing a station for a
  while (a long song, a quiet channel), keep its last item on air until the
  upstream reports a new one. Answer `null` only for stations that have left
  your catalog, because `null` makes AerioTV resolve again.
- Upstream failure: tie expiry to the upstream's health, not to how old a
  track is (section 4.3). Include the expired state in the `rev` hash, so
  the emptied entry and the one after recovery each get a new `rev`.
- Be lenient: AerioTV stops asking after a 400 (section 4.5). De-duplicate
  `ids` and `key`s, answer an empty `ids` with empty `channels`, clamp
  numbers that are out of range, and answer 400 only for a body you cannot
  use (not JSON, or a required field missing or of the wrong type).
- `catalog`: a short hash of the station list (ids and logos included) and
  the matching config works. It survives a restart unchanged, and it changes
  when ids do (section 4.2).
- Set `poll_after` to the time until your next upstream refresh plus 1 to 5
  seconds of jitter. Asking sooner cannot return anything new.
- Latency: AerioTV can show a track only once you report it. If your
  upstream reports tracks later than the stream's lag, the previous track
  shows at the start of each new one for the difference, and no Delay fixes
  that. Prefer the fastest upstream.
- Serve `https://`, or plain `http://` on an IP address, if the host's
  domain is on the HSTS preload list (section 3).
- Hosting: a standalone service works for every playlist type. A Dispatcharr
  plugin can also implement this contract, using the `persistent_service`,
  `network_listener`, and `outbound_network` plugin capabilities (Dispatcharr
  PR #1851, 2026-10-25). It listens on its own port, not under Dispatcharr's
  API, so that port has to be published, and granting `network_listener`
  needs a Dispatcharr restart.
- Smallest valid service:
  - `GET /v1` returns `{}`;
  - resolve matches `tvg_id` exactly and returns `null` for the rest;
  - now playing ignores `known` and `history_seconds`, and returns each
    station's current track with `started_at` and `"poll_after": 60`.

## 7. Example

```sh
curl -s http://192.168.1.10:8080/v1

curl -s -X POST http://192.168.1.10:8080/v1/resolve \
  -H 'Content-Type: application/json' \
  -d '{"channels":[{"key":"1042","name":"SXM 2 - Hits 1","number":"2","tvg_id":"SXMHits1.us"}]}'

curl -s -X POST http://192.168.1.10:8080/v1/nowplaying \
  -H 'Content-Type: application/json' \
  -d '{"ids":["sxm:hits1"],"history_seconds":150}'

curl -sN -X POST http://192.168.1.10:8080/v1/events \
  -H 'Content-Type: application/json' -H 'Accept: text/event-stream' \
  -d '{"ids":["sxm:hits1"]}'
```

## 8. Open questions

- Live updates default: off for now. Revisit after testing on real networks.
- Android token sync: the shape of a token entry in the Drive Credentials
  file is not defined yet. The Android code was not checked for this draft;
  decide it, and confirm that file is the right home, when Android implements
  this, and record it in section 5.2.
