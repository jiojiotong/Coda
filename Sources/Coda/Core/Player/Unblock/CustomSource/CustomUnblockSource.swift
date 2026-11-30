import Foundation

/// The user's imported custom sources, as one unblock source. Each enabled
/// script is tried in list order; within a script, the track's own platform
/// goes first (with its own song ID), then NetEase, QQ Music and KuGou, whose
/// song IDs Coda can find by search, and finally KuWo, whose song ID comes
/// from the script's own search.
struct CustomUnblockSource: UnblockSource {
    let id = AudioSourceID.custom

    /// Platforms Coda can supply a song ID for, in fallback order. kw is last:
        /// its song ID comes from the script's own `search` action (see `musicInfo`),
        /// not from Coda's platform APIs, so it only runs after wy/tx/kg miss.
    static let searchablePlatforms = ["wy", "tx", "kg", "kw"]
    /// LX quality tokens from lowest to highest.
    static let tokenOrder = ["128k", "320k", "flac", "flac24bit"]
    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = 96_000

    func isAvailable() async -> Bool {
        await CustomSourceStore.shared.hasEnabledSources
    }

    func isSignedIn() async -> Bool { false }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        let ids = await CustomSourceStore.shared.enabledSources.map(\.id)
        var lastError: Error?
        for sourceID in ids {
            try Task.checkCancellation()
            let runtime: LXScriptRuntime
            let capabilities: LXScriptRuntime.Capabilities
            do {
                (runtime, capabilities) = try await CustomSourceStore.shared.runtime(for: sourceID)
            } catch {
                lastError = error
                continue
            }
            for platform in Self.platforms(for: query.origin, declared: capabilities) {
                try Task.checkCancellation()
                do {
                    guard let info = try await Self.musicInfo(platform: platform, query: query, runtime: runtime) else { continue }
                    let token = Self.token(for: quality, declared: capabilities[platform] ?? [])
                    let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                    if let stream = await Self.stream(address, durationMS: query.durationMS, quality: quality) { return stream }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
        }
        // An error means "try again later"; only a clean miss is remembered.
        if let lastError { throw lastError }
        return nil
    }

    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        var options: [AudioQualityOption] = []
        for tier: AudioQuality in [.standard, .exhigh, .lossless, .hires] {
            guard let stream = try? await resolve(query, quality: tier), let served = stream.quality,
                  !options.contains(where: { $0.quality == served }) else { continue }
            options.append(.init(quality: served, title: stream.title ?? AudioQualityOption.unifiedTitle(quality: served)))
        }
        return options
    }

    // MARK: - Platforms and tiers

    static func platforms(for origin: MusicProvider, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = switch origin {
        case .netease: "wy"
        case .qq: "tx"
        case .kugou: "kg"
        case .qishui, .bodian: nil
        }
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }

    /// The highest declared token not above the wanted tier; the lowest when
    /// all are above it; the wanted token when the script lists none.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let wanted: String
        switch quality {
        case .standard: wanted = "128k"
        case .higher, .exhigh: wanted = "320k"
        case .lossless: wanted = "flac"
        case .hires, .jyeffect, .sky, .jymaster: wanted = "flac24bit"
        }
        let known = tokenOrder.filter(declared.contains)
        guard !known.isEmpty, let limit = tokenOrder.firstIndex(of: wanted) else { return wanted }
        return known.last { tokenOrder.firstIndex(of: $0)! <= limit } ?? known[0]
    }

    // MARK: - Song IDs

    /// The LX `musicInfo` for one platform, or nil when Coda cannot find the song there.
    static func musicInfo(platform: String, query: UnblockQuery, runtime: LXScriptRuntime) async throws -> [String: Any]? {
        var info: [String: Any] = [
            "name": query.title,
            "singer": query.artists.joined(separator: "、"),
            "albumName": query.album,
            "interval": interval(query.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            guard let id = try await NeteaseSongLookup.shared.songID(for: query) else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = query.origin == .qq ? query.qqMid : nil
            var mediaMid = query.origin == .qq ? query.qqMediaMid : nil
            var songID = query.origin == .qq ? query.platformSongID : nil
            if mid == nil {
                let api = await UnblockSessionPool.shared.qqAPI()
                let song = try await UnblockMatchCache.shared.song(.qq, query) {
                    try await api.searchSongs(keyword: query.keyword, limit: 10)
                }
                mid = song?.qqMid
                mediaMid = song?.qqMediaMid
                songID = song?.id
            }
            guard let mid else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
        case "kg":
            var hash = query.origin == .kugou ? query.kugouHash : nil
            var albumAudioID = query.origin == .kugou ? query.kugouAlbumAudioID : nil
            if hash == nil {
                let api = await UnblockSessionPool.shared.kugouAPI()
                let song = try await UnblockMatchCache.shared.song(.kugou, query) {
                    try await api.searchSongs(keyword: query.keyword, limit: 10)
                }
                hash = song?.kugouHash
                albumAudioID = song?.kugouAlbumAudioId
            }
            guard let hash else { return nil }
            info["hash"] = hash.uppercased()
            info["songmid"] = albumAudioID ?? hash.uppercased()
            info["albumAudioId"] = albumAudioID ?? ""
            case "kw":
            // KuWo has no Coda-side song lookup: ask this script to search and
                // take the song ID from the matched hit. A search failure is a
            // clean miss (nil), never an error: kw is additive and must not
            // turn a track that wy/tx/kg already miss into a resolve error.
            let id = try? await KWSongLookup.shared.songID(for: query) {
                let hits = try await runtime.search(platform: "kw", keyword: query.keyword)
                if let id = Self.matchKW(query: query, in: hits) { return id }
                // Some script backends match the whole keyword literally; the
                // trailing artist can zero the results. Retry once with the
                // bare title before giving up.
                if query.keyword != query.title {
                    let retried = try await runtime.search(platform: "kw", keyword: query.title)
                    if let id = Self.matchKW(query: query, in: retried) { return id }
                }
                // A version-marked track (DJ版/remix) ranks below the original
                // in the backend, so the plain title search never returns it,
                // and the bracketed title matches nothing literally. Retry
                // once with the version word as its own keyword
                // ("第57次取消发送 DJ") before giving up.
                if let versionKeyword = Self.versionSearchKeyword(for: query.title) {
                    let versioned = try await runtime.search(platform: "kw", keyword: versionKeyword)
                    return Self.matchKW(query: query, in: versioned)
                }
                return nil
            }
            guard let id else { return nil }
            info["songmid"] = id
            default:
            return nil
        }
        return info
    }

    /// The kw song ID of the best same-recording search hit, or nil.
    /// Same gates as `AudioSourceTrackMatcher.score` — exact title (or
    /// bracket-stripped title), duration within ±5 seconds when the script
    /// reports one, no version-marker conflict — except the artist gate:
    /// the script's singer often carries an alias in brackets (KuWo returns
    /// "菲菲公主（陆绮菲）" where Coda's query artist is "陆绮菲"), so set
    /// containment is relaxed to substring containment in either direction.
    /// Script search often reports no duration ("00:00"): an unknown
    /// duration skips the duration gate instead of rejecting the hit.
    /// Title + singer + version markers still have to match, so this cannot
    /// pick a different recording.
    private static func matchKW(query: UnblockQuery, in results: [[String: Any]]) -> String? {
        var best: (id: String, score: Int)?
        for result in results {
            guard let id = kwSongID(from: result) else { continue }
            // Script search often reports no duration ("00:00"): an unknown
            // duration skips the duration gate instead of rejecting the hit.
            let durationMS = milliseconds(fromInterval: result["interval"] as? String)
            if let durationMS, query.durationMS > 0,
            abs(durationMS - query.durationMS) > AudioSourceTrackMatcher.maximumDurationDifferenceMS {
                continue
            }
            let title = result["name"] as? String ?? ""
            let exactTitle = AudioSourceTrackMatcher.normalized(title) == AudioSourceTrackMatcher.normalized(query.title)
            guard exactTitle || (!AudioSourceTrackMatcher.normalized(AudioSourceTrackMatcher.stripped(query.title)).isEmpty
                                     && AudioSourceTrackMatcher.normalized(AudioSourceTrackMatcher.stripped(title)) == AudioSourceTrackMatcher.normalized(AudioSourceTrackMatcher.stripped(query.title)))
            else { continue }
            guard !hasKWVersionConflict(original: query.title, candidate: title) else { continue }
            let expected = query.artists.map(AudioSourceTrackMatcher.normalized).filter { !$0.isEmpty }
            let singer = result["singer"] as? String ?? ""
            let offered = singer.split(whereSeparator: { "/&、,，;；".contains($0) })
                .map { AudioSourceTrackMatcher.normalized(String($0)) }
                .filter { !$0.isEmpty }
            // A DJ/remix version's performer is the remixer, not the
            // original artist (a DJ版 by 承桓 is remixed by Zyboy忠宇 /
            // DJ阿智 on KuWo), so when both sides carry the same dj/remix
            // marker the version itself is the identity and the singer
            // gate is skipped. The title gate above and the
            // version-marker gate still have to match.
            let versionMarkers = Set(kwVersionMarkers.filter { AudioSourceTrackMatcher.normalized(query.title).contains($0) })
            let isRemixVersion = versionMarkers.contains("dj") || versionMarkers.contains("remix")
            if !isRemixVersion {
                guard let primary = expected.first else { return nil }
                guard offered.contains(where: { $0.contains(primary) || primary.contains($0) }) else { continue }
            }
            var score = 100
            if let durationMS, query.durationMS > 0 { score -= abs(durationMS - query.durationMS) / 100 }
            if exactTitle { score += 20 }
            if !query.album.isEmpty, AudioSourceTrackMatcher.normalized(result["albumName"] as? String ?? "") == AudioSourceTrackMatcher.normalized(query.album) { score += 15 }
            if Set(offered) == Set(expected) { score += 10 }
            if best == nil || score > best!.score { best = (id, score) }
        }
        return best?.id
    }

    /// The kw song ID of one script-search hit. Reads the top-level fields
    /// only (`songmid`, then `songId`, then `id`); the `meta` subtree is not
    /// consulted. Rejects the script's synthetic placeholder IDs
    /// (`kw_<timestamp>_<page>`, `mg_<timestamp>_<page>`): they are not real
    /// song IDs and `musicUrl` cannot play them.
    static func kwSongID(from result: [String: Any]) -> String? {
        if let id = result["songmid"] as? String, !id.isEmpty { return id }
        if let id = result["songId"] as? String, !id.isEmpty { return id }
        if let id = result["songId"] as? Int { return String(id) }
        if let id = result["id"] as? String, !id.isEmpty,
           !id.hasPrefix("kw_"), !id.hasPrefix("mg_") { return id }
        if let id = result["id"] as? Int { return String(id) }
        return nil
    }

    /// Parses a script-search `interval` ("mm:ss") to milliseconds.
    /// Returns nil for "00:00", empty or malformed values: nil means the
    /// duration is unknown, and callers skip the duration gate for it.
    static func milliseconds(fromInterval value: String?) -> Int? {
        guard let value else { return nil }
        let parts = value.split(separator: ":")
        guard parts.count == 2, let minutes = Int(parts[0]), let seconds = Int(parts[1]),
              minutes >= 0, seconds >= 0, seconds < 60 else { return nil }
        let total = minutes * 60 + seconds
        guard total > 0 else { return nil }
        return total * 1000
    }

    /// Same marker list as `AudioSourceTrackMatcher.versionMarkers`; keep the
    /// two in sync. A different version (live / remix / 伴奏 / …) must not be
    /// picked when the original has none, or vice versa.
    private static let kwVersionMarkers = [
        "live", "remix", "伴奏", "dj", "cover", "翻唱", "instrumental", "karaoke", "现场", "纯音乐"
    ]

    private static func hasKWVersionConflict(original: String, candidate: String) -> Bool {
        let originalMarkers = Set(kwVersionMarkers.filter { AudioSourceTrackMatcher.normalized(original).contains($0) })
        let candidateMarkers = Set(kwVersionMarkers.filter { AudioSourceTrackMatcher.normalized(candidate).contains($0) })
        return originalMarkers != candidateMarkers
    }

    /// The search keyword for a version-marked track: the bracket-stripped
    /// title plus the version word ("第57次取消发送 DJ"). Only for dj/remix
    /// markers, whose versions the backend ranks below the original and
    /// whose bracketed title matches nothing literally. Returns nil when
    /// the title carries no dj/remix marker.
    private static func versionSearchKeyword(for title: String) -> String? {
        let base = AudioSourceTrackMatcher.stripped(title)
        guard !AudioSourceTrackMatcher.normalized(base).isEmpty else { return nil }
        let normalizedTitle = AudioSourceTrackMatcher.normalized(title)
        if normalizedTitle.contains("dj") { return base + " DJ" }
        if normalizedTitle.contains("remix") { return base + " remix" }
        return nil
    }

    static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: - Stream check

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Reads the first bytes of the address to learn its format and size, and
    /// drops previews: a short file over a full-length track reads as a very
    /// low bitrate. Servers that refuse the probe still get to play.
    static func stream(_ address: String, durationMS: Int, quality: AudioQuality) async -> UnblockStream? {
        guard let url = URL(string: address) else { return nil }
        guard let probe = await probe(url) else { return UnblockStream(url: url, quality: nil) }
        let seconds = Double(durationMS) / 1000
        let bitrate = AudioQualityOption.estimatedBitrate(byteCount: probe.byteCount, durationSeconds: seconds)
        if let bitrate, bitrate < minimumBitrate { return nil }
        // A source that ignores the requested tier (it always serves FLAC)
        // wastes data on a low-tier request: a 128k ask must not come back
        // as a 22 MB FLAC. Skip it so the resolver tries the next source.
        if quality == .standard, let bitrate, bitrate > 512_000 { return nil }
        let served = AudioQualityCheck.flacTier(header: probe.header)
            ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 })
        let title = served.map {
            AudioQualityOption.unifiedTitle(quality: $0, reportedBitrate: nil,
                                            byteCount: probe.byteCount, durationSeconds: seconds)
        }
        return UnblockStream(url: url, quality: served, bitrate: bitrate.map { Int($0) }, title: title)
    }

    private struct Probe {
        let header: Data
        let byteCount: Double?
    }

    private static func probe(_ url: URL) async -> Probe? {
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("bytes=0-41", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return nil }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        return Probe(header: header, byteCount: total)
    }

    /// Strict version of `probe(_:)` for the source health check: a probe
    /// failure is a verdict here, not a reason to play anyway. Returns the
    /// first matching outcome, in the order below. `durationMS <= 0` means
    /// the duration is unknown (the script reported "00:00"), and the
    /// placeholder gate falls back to an absolute byte floor.
    static func probeURL(_ address: String, durationMS: Int) async -> URLProbeOutcome {
        guard let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return .invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("bytes=0-41", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await probeSession.bytes(for: request)
        } catch let error as URLError where error.code == .timedOut {
            return .timeout
        } catch {
            return .network(SourceHealthCheck.oneLine(error.localizedDescription))
        }
        guard let http = response as? HTTPURLResponse else {
            return .network(URLError(.badServerResponse).localizedDescription)
        }
        guard (200...299).contains(http.statusCode) else { return .deadHTTP(status: http.statusCode) }
        // Content-type gate: the MIME type first, the URL suffix when the
        // server sends none. The label prefers the suffix (".ogg") so the
        // row can name the format.
        let mimeType = http.mimeType?.lowercased()
        let suffix = url.pathExtension.lowercased()
        if ["ogg", "opus", "ogv", "webm"].contains(suffix) {
            return .notAudio(contentType: ".\(suffix)")
        }
        if let mimeType, mimeType == "audio/ogg" || mimeType == "audio/opus" || mimeType.hasPrefix("video/") {
            return .notAudio(contentType: mimeType)
        }
        // Read the first bytes, like probe(_:) does; a failure here is a
        // timeout or a network error, not a bad address.
        do {
            var count = 0
            for try await _ in bytes {
                count += 1
                if count == 42 { break }
            }
        } catch let error as URLError where error.code == .timedOut {
            return .timeout
        } catch {
            return .network(SourceHealthCheck.oneLine(error.localizedDescription))
        }
        // Placeholder gate: a short file over a full-length track reads as a
        // very low bitrate (the 181 KB voice clip for a 4-minute song is
        // ~6 kbps). Total size comes from Content-Range (206) or
        // Content-Length (200), same as probe(_:); unknown size skips the gate.
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        if let total {
            if durationMS > 0 {
                let seconds = Double(durationMS) / 1000
                if seconds > 0, total * 8 / seconds < minimumBitrate { return .placeholder }
            } else if total < Double(SourceHealthCheck.placeholderByteFloor) {
                return .placeholder
            }
        }
        return .playable(byteCount: total, contentType: http.mimeType)
    }
}

/// Finds the KuWo song ID of a track by asking one enabled script to search.
/// Shared like NeteaseSongLookup so playback, tier switches and the quality
/// menu search kw only once per track: the kw song ID (e.g. MUSIC_455702205)
/// is the same on every script that carries the song, so the first script's
/// search result serves all of them. Only the song ID is cached, never the
/// playback address: kw addresses are time-limited signatures, fetched fresh.
actor KWSongLookup {
    static let shared = KWSongLookup()
    private static let lifetime: TimeInterval = 10 * 60

    private var entries: [UnblockQuery: (expiry: Date, task: Task<String?, Error>)] = [:]

    func songID(for query: UnblockQuery, search: @escaping @Sendable () async throws -> String?) async throws -> String? {
        let now = Date()
        entries = entries.filter { $0.value.expiry > now }
        let task: Task<String?, Error>
        if let entry = entries[query] {
            task = entry.task
        } else {
            task = Task { try await search() }
            entries[query] = (now.addingTimeInterval(Self.lifetime), task)
        }
        do {
            return try await task.value
        } catch {
            // Errors are transient; only a definite answer is remembered.
            entries[query] = nil
            throw error
        }
    }
}
