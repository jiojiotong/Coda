import Foundation

/// One source's backend health, kept in memory only (see CustomSourceStore).
/// The script-load state lives in `CustomSourceStore.Status`; this is about
/// whether the backend behind the script is alive: a script can load fine
/// and still serve dead addresses (410s, 522s, .ogg, placeholder audio).
struct SourceHealth: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case untested
        case checking
        case ok
        case failed
    }

    var status: Status
    var checkedAt: Date?
    /// Failure reason (one line); "正常" when ok.
    var detail: String?
}

/// The strict verdict of a single address liveness probe. Unlike
/// `CustomUnblockSource.stream`, a probe failure here is a verdict, not a
/// reason to play anyway.
enum URLProbeOutcome: Sendable {
    case playable(byteCount: Double?, contentType: String?)
    /// A non-2xx HTTP status (410, 404, 502, 522, …).
    case deadHTTP(status: Int)
    /// No response within the probe timeout.
    case timeout
    /// Any other URLSession error, as its localized description.
    case network(String)
    /// The address is audio iOS cannot play (.ogg, .opus, video, …).
    /// Carries the offending suffix (".ogg") or MIME type, for the message.
    case notAudio(contentType: String?)
    /// A preview / placeholder file, not the track.
    case placeholder
    case invalidURL
}

/// The health check for one imported LX source. Script loading is done by the
/// caller (`CustomSourceStore.checkHealth`); this runs the functional probe
/// (search, or a known-ID musicUrl for sources that cannot search) and the
/// strict address liveness check. Pure detection: it never touches playback
/// state, the kw song-ID cache, the audio cache, or the official probes.
enum SourceHealthCheck {
    /// The test song, searched by "artist title" first.
    static let testKeyword = "周杰伦 晴天"
    /// Fallback keyword when the full keyword finds nothing.
    static let testKeywordFallback = "晴天"
    /// The test song's known KuWo ID, for sources that cannot search.
    static let testKnownKWID = "MUSIC_228908"
    /// The test song's duration, 4:19.
    static let testKnownDurationMS = 259_000
    /// One search step may take at most this long before the fallback runs.
    static let searchTimeout: TimeInterval = 8
    /// One source's whole check may take at most this long.
    static let perSourceTimeout: TimeInterval = 30
    /// With an unknown duration, an address smaller than this is a placeholder.
    static let placeholderByteFloor = 300_000
    /// How many sources "全部检测" runs at once.
    static let maxConcurrentChecks = 3

    /// Platforms tried for the search probe, in order: kw first — it is the
    /// channel the resolver itself searches, and the two search-capable
    /// sources (非常刀 / 溯音) both serve it.
    private static let probeSearchPlatforms = ["kw", "mg", "wy", "tx", "kg"]
    /// The search action names scripts declare; 全豆 declares `musicSearch`.
    private static let searchActions = ["search", "musicSearch"]

    /// Runs the whole single-source check inside the per-source time budget.
    /// Never throws: every failure is a `.failed` health. `source` is
    /// accepted for the caller's symmetry; the detection itself only needs
    /// the runtime and its capabilities.
    static func check(source: CustomSource, runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async -> SourceHealth {
        await withTaskGroup(of: SourceHealth.self) { group in
            group.addTask { await Self.run(runtime: runtime, capabilities: capabilities) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(perSourceTimeout * 1_000_000_000))
                return SourceHealth(status: .failed, checkedAt: Date(), detail: "检测超时（30 秒无响应）")
            }
            let first = await group.next() ?? SourceHealth(status: .failed, checkedAt: Date(), detail: "检测超时（30 秒无响应）")
            group.cancelAll()
            return first
        }
    }

    /// One line, for failure details built from error text.
    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Probe

    private static func run(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async -> SourceHealth {
        guard !capabilities.isEmpty else {
            return failed("脚本没有声明可用的平台")
        }
        if let platform = searchPlatform(declaredActions: runtime.declaredActions) {
            return await searchProbe(runtime: runtime, capabilities: capabilities, platform: platform)
        }
        guard capabilities["kw"] != nil else {
            return SourceHealth(status: .untested, checkedAt: Date(), detail: "该源没有可检测的平台")
        }
        return await knownIDProbe(runtime: runtime, capabilities: capabilities)
    }

    /// The first platform whose script declares a search action, if any.
    /// Declaration only — no network request.
    private static func searchPlatform(declaredActions: [String: [String]]) -> String? {
        probeSearchPlatforms.first { platform in
            let actions = declaredActions[platform] ?? []
            return searchActions.contains { actions.contains($0) }
        }
    }

    /// Search probe: search for the test song, take the first usable hit,
    /// fetch its address and verify the address. Retries once with the bare
    /// title, mirroring the resolver's kw retry (keyword → bare title).
    private static func searchProbe(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities, platform: String) async -> SourceHealth {
        var lastFailure: String?
        for keyword in [testKeyword, testKeywordFallback] {
            do {
                let hits = try await searchWithTimeout(runtime: runtime, platform: platform, keyword: keyword)
                if let found = firstUsableID(in: hits) {
                    let durationMS = CustomUnblockSource.milliseconds(fromInterval: found.interval) ?? 0
                    return await musicURLProbe(runtime: runtime, capabilities: capabilities, platform: platform,
                                               songID: found.id, interval: found.interval ?? "00:00", durationMS: durationMS)
                }
                lastFailure = nil
            } catch HealthCheckError.searchTimeout {
                lastFailure = "搜索超时（8 秒无响应）"
            } catch {
                lastFailure = "搜索失败：\(oneLine(error.localizedDescription))"
            }
        }
        if let lastFailure { return failed(lastFailure) }
        return failed("搜不到测试歌曲")
    }

    /// Known-ID probe: for sources without search, fetch the address of the
    /// known test song on kw directly. The musicInfo is built by hand — the
    /// probe must not go through KWSongLookup (it would search and cache).
    private static func knownIDProbe(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async -> SourceHealth {
        await musicURLProbe(runtime: runtime, capabilities: capabilities, platform: "kw",
                             songID: testKnownKWID, interval: CustomUnblockSource.interval(testKnownDurationMS),
                             durationMS: testKnownDurationMS)
    }

    /// Fetches the address for one song ID and verifies it. Shared by both
    /// probes: search only proves the backend answers, the address verdict
    /// comes from the liveness check.
    private static func musicURLProbe(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities, platform: String, songID: String, interval: String, durationMS: Int) async -> SourceHealth {
        let info = musicInfoDict(platform: platform, songID: songID, interval: interval)
        let token = CustomUnblockSource.token(for: .standard, declared: capabilities[platform] ?? [])
        let address: String
        do {
            address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
        } catch LXScriptRuntime.RuntimeError.requestTimedOut {
            return failed("取地址超时（15 秒）")
        } catch LXScriptRuntime.RuntimeError.script(let message) {
            let emptyAddress = String(localized: "音源没有返回有效地址")
            if message == emptyAddress { return failed(emptyAddress) }
            return failed("拿不到播放地址：\(oneLine(message))")
        } catch {
            return failed("拿不到播放地址：\(oneLine(error.localizedDescription))")
        }
        guard !address.isEmpty else { return failed("音源没有返回有效地址") }
        return health(from: await CustomUnblockSource.probeURL(address, durationMS: durationMS))
    }

    /// The LX `musicInfo` for the test song. Same fields the resolver builds
    /// (see `CustomUnblockSource.musicInfo`), but by hand: the probe must not
    /// trigger a song lookup or write any cache.
    private static func musicInfoDict(platform: String, songID: String, interval: String) -> [String: Any] {
        [
            "name": testKeywordFallback,
            "singer": "周杰伦",
            "albumName": "",
            "interval": interval,
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
            "songmid": songID,
        ]
    }

    /// The first hit whose title is the test song (bracket-stripped titles
    /// count, so "晴天 (Live)" still proves the backend answers) and whose
    /// ID is a real song ID, not a script placeholder. No singer or duration
    /// gate: the probe only asks whether the backend is alive.
    private static func firstUsableID(in hits: [[String: Any]]) -> (id: String, interval: String?)? {
        let wanted = AudioSourceTrackMatcher.normalized(testKeywordFallback)
        let wantedStripped = AudioSourceTrackMatcher.normalized(AudioSourceTrackMatcher.stripped(testKeywordFallback))
        for hit in hits {
            guard let id = CustomUnblockSource.kwSongID(from: hit) else { continue }
            let title = hit["name"] as? String ?? ""
            let titleOK = AudioSourceTrackMatcher.normalized(title) == wanted
                || (!wantedStripped.isEmpty
                    && AudioSourceTrackMatcher.normalized(AudioSourceTrackMatcher.stripped(title)) == wantedStripped)
            guard titleOK else { continue }
            return (id, hit["interval"] as? String)
        }
        return nil
    }

    /// One search step with the health check's own 8-second budget, shorter
    /// than the runtime's 15-second call timeout. The hits are boxed because
    /// `[[String: Any]]` is not Sendable and a task group needs Sendable
    /// results; the box is created by the search task and only read by the
    /// parent, never mutated.
    private struct SearchHits: @unchecked Sendable {
        let list: [[String: Any]]
    }

    private enum HealthCheckError: Error {
        case searchTimeout
    }

    private static func searchWithTimeout(runtime: LXScriptRuntime, platform: String, keyword: String) async throws -> [[String: Any]] {
        try await withThrowingTaskGroup(of: SearchHits.self) { group in
            group.addTask { SearchHits(list: try await runtime.search(platform: platform, keyword: keyword)) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(searchTimeout * 1_000_000_000))
                throw HealthCheckError.searchTimeout
            }
            guard let first = try await group.next() else { throw HealthCheckError.searchTimeout }
            group.cancelAll()
            return first.list
        }
    }

    // MARK: - Verdicts

    private static func failed(_ detail: String) -> SourceHealth {
        SourceHealth(status: .failed, checkedAt: Date(), detail: detail)
    }

    /// Maps a strict probe verdict to the one-line health the row shows.
    private static func health(from outcome: URLProbeOutcome) -> SourceHealth {
        switch outcome {
        case .playable:
            return SourceHealth(status: .ok, checkedAt: Date(), detail: "正常")
        case .deadHTTP(let status):
            if status == 410 || status == 404 {
                return failed("播放地址已失效（HTTP \(status)）")
            }
            return failed("后端错误（HTTP \(status)）")
        case .timeout:
            return failed("后端无响应（超时）")
        case .network:
            return failed("网络错误")
        case .notAudio(let contentType):
            return failed("地址是 \(contentType ?? "未知格式")，iOS 无法播放")
        case .placeholder:
            return failed("地址是试听/占位音频")
        case .invalidURL:
            return failed("音源没有返回有效地址")
        }
    }
}
