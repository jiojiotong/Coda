// SPDX-License-Identifier: AGPL-3.0-or-later
// Protocol and playback reference: libresoda 5edd2ff. See ThirdPartyNotices/Qishui-API.md.
import Foundation
import CryptoKit

final class QishuiNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension QishuiMusicAPI {
    private static let browserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    // The signer URL and token are supplied by the owning QishuiMusicAPI
    // instance. Remote signers must use HTTPS; HTTP is accepted only for an
    // explicit loopback signer used by a developer on the same machine.
    private static let trackPath = "/luna/pc/track_v2"
    private static let mediaV2Path = "/luna/media_v2"
    /// Account-wide pay entitlement ("看广告免费听" lands here as
    /// `benefit_base.play_entitlement.expire_at`). POST with
    /// `{"includes": [...]}`; see 汽水音乐 21.9.0
    /// `CommerceInfoApi` / `CommerceInfoIncludeKey`.
    private static let commerceInfoPath = "/luna/commerce/v2/commerce_info"
    
    struct PlaybackResource: Sendable {
        let url: String
        let durationMS: Int
        let bitrate: Int?
        let size: Int
        let format: String
        let quality: String
        let playAuth: String

        var sampleRate: Double = 0
        var bitDepth: Int = 0
        var verifiedLevel: AudioQuality? = nil

        var level: AudioQuality {
            if let verifiedLevel { return verifiedLevel }
            if AudioQualityCheck.isLossless(format) {
                return AudioQualityCheck.losslessTier(sampleRate: sampleRate, bitDepth: bitDepth)
            }
            let name = quality.lowercased()
            if name.contains("highest") { return .exhigh }
            if name.contains("higher") { return .higher }
            if let bitrate, bitrate >= 256_000 { return .exhigh }
            if let bitrate, bitrate >= 160_000 { return .higher }
            return .standard
        }

        var rank: Int { AudioQuality.allCases.firstIndex(of: level) ?? 0 }

        var potentialRank: Int {
            // A level read from the file itself is not a guess any more.
            if verifiedLevel != nil { return rank }
            let name = quality.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
            guard !AudioQualityCheck.isLossy(format) else { return rank }
            if name.contains("hires") { return AudioQuality.allCases.firstIndex(of: .hires) ?? rank }
            if name.contains("lossless") { return max(rank, AudioQuality.allCases.firstIndex(of: .lossless) ?? rank) }
            return rank
        }
    }

    struct PlaybackRequest: Hashable {
        let trackID: String
        let quality: AudioQuality?
    }

    final class PlaybackJob {
        let id = UUID()
        var waiters: Set<UUID> = []
        var task: Task<PlaybackResource, Error>?
    }

    struct PreparedPlayback {
        let resource: PlaybackResource
        let expiry: Date
    }

    func resetPlaybackPreparation() {
        for job in playbackJobs.values { job.task?.cancel() }
        playbackJobs.removeAll()
        preparedPlayback.removeAll()
    }

    func lyric(trackID: String) async throws -> LyricResponse {
        let pc = try? await pcWebTrack(trackID)
        let original = pc.flatMap { Self.lyrics(in: $0) }
        if let original, original.tlyric != nil { return original }
        try Task.checkCancellation()
        do {
            let body = try await seoTrack(trackID, timeout: original == nil ? nil : 3)
            if let response = Self.lyrics(in: body, preferredOriginal: original) { return response }
            // Qishui serves no lyric for an instrumental and marks the track
            // itself: vocal 1 is sung, 2 is instrumental.
            if (Self.track(in: body)["vocal"] as? NSNumber)?.intValue == 2 {
                return AlternativeLyricsAPI.instrumentalResponse()
            }
            throw AlternativeLyricsAPI.Failure.noMatch
        } catch {
            try Task.checkCancellation()
            if let original { return original }
            throw error
        }
    }

    private static func lyrics(in body: [String: Any], preferredOriginal: LyricResponse? = nil) -> LyricResponse? {
        let seo = body["seo_track"] as? [String: Any]
        let payloads = [body["lyric"], seo?["lyric"], track(in: body)["lyric"]]
            .compactMap { $0 as? [String: Any] }
        let translation = payloads.lazy.compactMap { payload -> String? in
            let translations = payload["translations"] as? [String: String]
            let languages = payload["lang_translations"] as? [String: [String: Any]]
            return [translations?["cn"], languages?["CHINESE"]?["content"] as? String]
                .compactMap { $0 }.first { !LyricsParser.parseLRC($0).isEmpty }
        }.first
        var response = preferredOriginal ?? payloads.lazy.compactMap { payload -> LyricResponse? in
            guard let content = payload["content"] as? String else { return nil }
            // Qishui's word offsets are relative to the line start, like KRC.
            return (try? AlternativeLyricsAPI.parseKRC(content)) ?? (try? AlternativeLyricsAPI.response(lrc: content))
        }.first
        if let translation {
            response?.tlyric = .init(lyric: translation)
        }
        return response
    }

    private func webTrack(_ trackID: String) async throws -> [String: Any] {
        do {
            return try await pcWebTrack(trackID)
        } catch {
            try Task.checkCancellation()
            return try await seoTrack(trackID)
        }
    }

    private func pcWebTrack(_ trackID: String) async throws -> [String: Any] {
        try await send(host: .pc, path: Self.trackPath, query: [
            "track_id": trackID, "media_type": "track", "aid": "386088",
            "device_platform": "web", "channel": "pc_web"
        ], cookie: nil, userAgent: Self.browserAgent).0
    }

    private func seoTrack(_ trackID: String, timeout: TimeInterval? = nil) async throws -> [String: Any] {
        try await send(host: .app, path: "/luna/h5/seo_track",
            query: ["track_id": trackID, "device_platform": "web"], cookie: nil,
            userAgent: Self.browserAgent, timeout: timeout).0
    }

    func playback(trackID: String, quality: AudioQuality? = nil) async throws -> PlaybackResource {
        try Task.checkCancellation()
        let account = credentials
        let request = PlaybackRequest(trackID: trackID, quality: quality)
        let time = now()
        preparedPlayback = preparedPlayback.filter { $0.value.expiry > time }
        if let prepared = preparedPlayback[request], let url = URL(string: prepared.resource.url),
           FileManager.default.fileExists(atPath: url.path) {
            return prepared.resource
        }
        let job: PlaybackJob
        if let active = playbackJobs[request] {
            job = active
        } else {
            job = PlaybackJob()
            let jobID = job.id
            playbackJobs[request] = job
            job.task = Task {
                defer {
                    if playbackJobs[request]?.id == jobID { playbackJobs[request] = nil }
                }
                let resource = try await resolvePlayback(trackID: trackID, quality: quality)
                try Task.checkCancellation()
                if URL(string: resource.url)?.isFileURL == true {
                    if preparedPlayback.count >= 4,
                       let oldest = preparedPlayback.min(by: { $0.value.expiry < $1.value.expiry })?.key {
                        preparedPlayback[oldest] = nil
                    }
                    preparedPlayback[request] = .init(resource: resource, expiry: now().addingTimeInterval(600))
                }
                return resource
            }
        }
        guard let task = job.task else { throw CancellationError() }
        let jobID = job.id
        let waiter = UUID()
        job.waiters.insert(waiter)
        return try await withTaskCancellationHandler {
            let resource = try await task.value
            try Task.checkCancellation()
            guard isCurrentSession(account) else { throw CancellationError() }
            return resource
        } onCancel: {
            Task { @MainActor in
                guard let job = self.playbackJobs[request], job.id == jobID else { return }
                job.waiters.remove(waiter)
                // Give a foreground switch time to take over the next track's prefetch.
                try? await Task.sleep(for: .milliseconds(250))
                guard job.waiters.isEmpty, self.playbackJobs[request]?.id == jobID else { return }
                self.playbackJobs[request] = nil
                task.cancel()
            }
        }
    }

    private func resolvePlayback(trackID: String, quality: AudioQuality?) async throws -> PlaybackResource {
        let streams = try await playbackStreams(trackID: trackID)
        let limit = quality.flatMap { AudioQuality.allCases.firstIndex(of: $0) }
        let ordered = streams.sorted { ($0.rank, $0.bitrate ?? 0, $0.size) > ($1.rank, $1.bitrate ?? 0, $1.size) }
        let matching = ordered.filter { stream in limit.map { $0 >= stream.rank } ?? true }
        let account = credentials
        var lastError: Error = QishuiError.unavailable
        let verifiesPremium = limit.map { $0 >= (AudioQuality.allCases.firstIndex(of: .lossless) ?? 0) } ?? true
        let candidates: [PlaybackResource]
        if matching.isEmpty {
            candidates = Array(ordered.reversed())
        } else if verifiesPremium {
            // Read each uncertain encrypted stream's real tier from its header
            // first, so only the stream that is actually best is downloaded in full.
            let checked = await Self.headerVerified(matching, session: session, agent: Self.browserAgent)
            try Task.checkCancellation()
            candidates = checked.sorted { ($0.potentialRank, $0.bitrate ?? 0, $0.size) > ($1.potentialRank, $1.bitrate ?? 0, $1.size) }
        } else {
            candidates = matching
        }
        var aboveLimit: PlaybackResource?
        for stream in candidates {
            do {
                let prepared = try await prepare(stream, trackID: trackID)
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                if !verifiesPremium || matching.isEmpty { return prepared }
                if let limit, prepared.rank > limit {
                    if aboveLimit.map({ prepared.rank < $0.rank }) ?? true { aboveLimit = prepared }
                    continue
                }
                // B7: one song, one download. Candidates are best-first by
                // header-verified tier, so the first file within the limit is
                // the best available; preparing further tiers only stacks
                // whole-file copies of the same song in the cache.
                return prepared
            } catch {
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                lastError = error
            }
        }
        if let result = aboveLimit { return result }
        throw lastError
    }

    /// `unifiedNames` titles the tiers like the other platforms (used when
    /// Qishui serves another platform's gray track).
    func playbackQualityOptions(trackID: String, unifiedNames: Bool = false) async throws -> [AudioQualityOption] {
        let streams = try await playbackStreams(trackID: trackID)
        return Dictionary(grouping: streams, by: \.level).compactMap { level, streams in
            guard let stream = streams.max(by: { ($0.bitrate ?? 0, $0.size) < ($1.bitrate ?? 0, $1.size) }) else { return nil }
            guard unifiedNames else {
                return .qishui(quality: level, bitrate: stream.bitrate, byteCount: stream.size, durationMS: stream.durationMS)
            }
            return .init(quality: level, title: AudioQualityOption.unifiedTitle(
                quality: level, reportedBitrate: stream.bitrate.map(Double.init),
                byteCount: Double(stream.size), durationSeconds: Double(stream.durationMS) / 1000))
        }
    }

    private func playbackStreams(trackID: String) async throws -> [PlaybackResource] {
        let account = credentials
        // B2 probe: per-path outcomes for the settings diagnostic page.
        // Initial values describe "not attempted yet"; each path overwrites
        // its own pair when it resolves, and every exit records the probe.
        var signedOutcome = isLoggedIn ? "未完成" : "未登录"
        var signedRange = "未取到"
        var webOutcome = "未完成"
        var webRange = "未取到"
    var mediaV2Outcome = isLoggedIn ? "未完成" : "未登录"
    var mediaV2Range = "未取到"
        let mediaV2 = isLoggedIn ? Task {
        try await mediaV2Streams(trackID: trackID)
    } : nil
    let signed = isLoggedIn ? Task {
            try await signedPCPost(path: Self.trackPath, payload: [
                "track_id": trackID, "media_type": "track", "queue_type": "favorite_track_playlist", "scene_name": "library"
            ])
        } : nil
        defer { signed?.cancel(); mediaV2?.cancel() }
        let web: Result<[PlaybackResource], Error>
        var fullDuration = 0
        do {
            let body = try await webTrack(trackID)
            fullDuration = Self.integer(Self.number(Self.track(in: body)["duration"]))
            webRange = Self.probeRangeText(track: Self.track(in: body), fullMS: fullDuration)
            let streams = try await resolveStreams(body, fallbackDuration: fullDuration)
            webOutcome = "成功（\(streams.count) 条流）"
            web = .success(streams)
        } catch {
            webOutcome = "失败：\(Self.probeErrorText(error))"
            web = .failure(error)
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        // A1: the web path already has full-length audio — do not wait for
        // the signed path. resolveStreams only returns full-length
        // candidates (preview streams never enter the array; see
        // playbackResources), so a web success means complete audio is in
        // hand. The deferred signed?.cancel() stops the in-flight signer
        // request on this early return.
        if case .success(let webStreams) = web, !webStreams.isEmpty {
            // B2: A1 early return — the signed path never resolved.
            recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: nil))
            return webStreams
        }
        // B5: try the app `media_v2` path before the signed PC path. It can
    // serve full-length audio for free (limited-free) tracks; only its
    // signer, login and cancellation failures escape, the rest fall through.
    if let mediaV2 {
        do {
            let result = try await withTaskCancellationHandler {
                try await mediaV2.value
            } onCancel: {
                mediaV2.cancel()
            }
            mediaV2Outcome = result.outcome
            mediaV2Range = result.range
            if !result.streams.isEmpty {
                recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: nil))
                return result.streams + ((try? web.get()) ?? [])
            }
        } catch {
            if error is CancellationError { throw error }
            mediaV2Outcome = "失败：\(Self.probeErrorText(error))"
            try Task.checkCancellation()
            guard isCurrentSession(account) else { throw CancellationError() }
        }
    }
    if let signed {
            do {
                let body = try await withTaskCancellationHandler {
                    try await signed.value
                } onCancel: {
                    signed.cancel()
                }
                try Task.checkCancellation()
                signedRange = Self.probeRangeText(track: Self.track(in: body), fullMS: fullDuration)
                let streams = try await resolveStreams(body, fallbackDuration: fullDuration)
                signedOutcome = "成功（\(streams.count) 条流）"
                guard isCurrentSession(account) else { throw CancellationError() }
                // B2: signed path won; record before returning.
                recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: nil))
                return streams + ((try? web.get()) ?? [])
            } catch {
                signedOutcome = "失败：\(Self.probeErrorText(error))"
                try Task.checkCancellation()
                guard isCurrentSession(account) else { throw CancellationError() }
                if case .failure = web {
                    // B2: both paths failed; the signed error is what the caller sees.
                    recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: Self.probeErrorText(error)))
                    throw error
                }
            }
        }
        // B2: signed path absent (guest) or failed with web succeeding.
        if case .failure(let webError) = web {
            recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: Self.probeErrorText(webError)))
        } else {
            recordPlaybackProbe(QishuiPlaybackProbe(trackID: trackID, at: now(), signed: signedOutcome, signedRange: signedRange, web: webOutcome, webRange: webRange, mediaV2: mediaV2Outcome, mediaV2Range: mediaV2Range, finalError: nil))
        }
        return try web.get()
    }

    func signedPCPost(path: String, payload: [String: Any]) async throws -> [String: Any] {
        guard isLoggedIn else { throw QishuiError.expiredLogin }
        return try await signedPCRequest(path: path, payload: payload)
    }

    /// Signed PC request. A nil payload sends a GET with `parameters` in the query;
    /// anonymous callers (search) use it too, since upstream now drops unsigned search
    /// requests with an empty 200 body.
    func signedPCRequest(path: String, parameters: [String: String] = [:], payload: [String: Any]? = nil) async throws -> [String: Any] {
        let account = credentials
        let timestamp = Int64(now().timeIntervalSince1970 * 1000)
        let device = String(timestamp)
        let query = [
            "aid": "386088", "app_name": "luna_pc", "region": "cn", "geo_region": "cn", "os_region": "cn",
            "sim_region": "", "device_id": device, "cdid": "", "iid": String(timestamp + 1),
            "version_name": "3.3.0", "version_code": "30030000", "channel": "official", "build_mode": "master",
            "network_carrier": "", "ac": "wifi", "tz_name": "Asia/Shanghai", "resolution": "",
            "device_platform": "windows", "device_type": "Windows", "os_version": "Windows 11",
            "fp": device
        ].merging(parameters) { _, new in new }
        var components = URLComponents(string: Host.pc.rawValue + path)!
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let bytes = try payload.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) }
        let method = bytes == nil ? "GET" : "POST"
        var headers = [
            "User-Agent": "LunaPC/3.3.0(359450208)", "x-luna-background-type": "foreground",
            "x-luna-is-background-req": "0", "x-luna-is-local-user": "1"
        ]
        // The signer rejects an empty Cookie header, so anonymous requests omit it.
        let cookie = Self.accountCookie(account)
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        if let bytes {
            headers["Content-Type"] = "application/json; charset=utf-8"
            headers["X-SS-STUB"] = bytes.md5Hex().uppercased()
        }
        guard let signerURL = activeSignerURL, let signerToken = activeSignerToken else { throw QishuiError.signerFailed }
        var sign = URLRequest(url: signerURL, timeoutInterval: 10)
        sign.httpMethod = "POST"
        sign.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sign.setValue("Bearer " + signerToken, forHTTPHeaderField: "Authorization")
        sign.httpBody = try JSONSerialization.data(withJSONObject: [
            "url": components.url!.absoluteString, "method": method, "body": bytes.map { String(decoding: $0, as: UTF8.self) } ?? "",
            "headers": headers, "ts_ms": timestamp
        ])
        let signed: Data, signerResponse: URLResponse
        do {
            (signed, signerResponse) = try await session.data(for: sign, delegate: QishuiNoRedirect())
        } catch {
            try Task.checkCancellation()
            throw QishuiError.signerFailed
        }
        guard let status = (signerResponse as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let signature = try? JSONSerialization.jsonObject(with: signed) as? [String: Any],
              signature["ok"] as? Bool != false else { throw QishuiError.signerFailed }
        let returned = (signature["headers"] as? [String: Any] ?? [:]).merging(signature) { first, _ in first }
        for key in ["x-helios", "x-medusa"] {
            guard let value = returned.first(where: { $0.key.lowercased() == key })?.value as? String,
                  !value.isEmpty, !value.contains(where: \.isNewline) else { throw QishuiError.signerFailed }
            headers[key] = value
        }
        for (field, name) in [("ms_token", "msToken"), ("a_bogus", "a_bogus")] {
            if let value = signature[field] as? String, !value.isEmpty {
                components.queryItems?.append(URLQueryItem(name: name, value: value))
            }
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.httpBody = bytes
        request.allHTTPHeaderFields = headers
        let (data, response) = try await session.data(for: request, delegate: QishuiNoRedirect())
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              !data.isEmpty else { throw QishuiError.signerFailed }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw QishuiError.invalidResponse }
        try Self.validate(body)
        return body
    }

    /// Signed Luna app request. Same signing flow as `signedPCRequest`
    /// (URL -> body -> headers -> signer -> x-helios/x-medusa -> request),
    /// but with the official app host, the app query set and the okhttp
    /// user agent. Used by the `media_v2` playback path.
    func signedAppRequest(path: String, payload: [String: Any]) async throws -> (body: [String: Any]?, diag: String) {
    guard isLoggedIn else { throw QishuiError.expiredLogin }
    let account = credentials
    let timestamp = Int64(now().timeIntervalSince1970 * 1000)
    // One stable device identity for the app host: generated once and kept
    // in UserDefaults; iid, cdid and device_id all use it.
    let deviceID: String = {
        let key = "qishui.app.device_id"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }()
    let osVersion = ProcessInfo.processInfo.operatingSystemVersion
    let deviceModel: String = {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }()
    let query = [
        "aid": "8478",
        "app_name": "luna",
        "device_platform": "android",
        "version_code": "100219030",
        "version_name": "21.9.0",
        "channel": "appstore",
        "package": "com.luna.music",
        "ssmix": "a",
        "_rticket": String(timestamp),
        "iid": deviceID,
        "cdid": deviceID,
        "device_id": deviceID,
        "resolution": "",
        "device_model": deviceModel,
        "os_version": "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
        "language": String(Locale.preferredLanguages.first?.prefix(2) ?? "zh"),
        "tz_name": TimeZone.current.identifier
    ]
    var components = URLComponents(string: Host.app.rawValue + path)!
    components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
    let method = "POST"
    var headers = [
        "User-Agent": "okhttp/3.12.13.19"
    ]
    // The signer rejects an empty Cookie header, so anonymous requests omit it.
    let cookie = Self.accountCookie(account)
    if !cookie.isEmpty { headers["Cookie"] = cookie }
    headers["Content-Type"] = "application/json; charset=utf-8"
    headers["X-SS-STUB"] = bytes.md5Hex().uppercased()
    guard let signerURL = activeSignerURL, let signerToken = activeSignerToken else { throw QishuiError.signerFailed }
    var sign = URLRequest(url: signerURL, timeoutInterval: 10)
    sign.httpMethod = "POST"
    sign.setValue("application/json", forHTTPHeaderField: "Content-Type")
    sign.setValue("Bearer " + signerToken, forHTTPHeaderField: "Authorization")
    sign.httpBody = try JSONSerialization.data(withJSONObject: [
        "url": components.url!.absoluteString, "method": method, "body": String(decoding: bytes, as: UTF8.self),
        "headers": headers, "ts_ms": timestamp
    ])
    let signed: Data, signerResponse: URLResponse
    do {
        (signed, signerResponse) = try await session.data(for: sign, delegate: QishuiNoRedirect())
    } catch {
        try Task.checkCancellation()
        throw QishuiError.signerFailed
    }
    guard let status = (signerResponse as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
        let signature = try? JSONSerialization.jsonObject(with: signed) as? [String: Any],
        signature["ok"] as? Bool != false else { throw QishuiError.signerFailed }
    let returned = (signature["headers"] as? [String: Any] ?? [:]).merging(signature) { first, _ in first }
    for key in ["x-helios", "x-medusa"] {
        guard let value = returned.first(where: { $0.key.lowercased() == key })?.value as? String,
            !value.isEmpty, !value.contains(where: \.isNewline) else { throw QishuiError.signerFailed }
        headers[key] = value
    }
    for (field, name) in [("ms_token", "msToken"), ("a_bogus", "a_bogus")] {
        if let value = signature[field] as? String, !value.isEmpty {
            components.queryItems?.append(URLQueryItem(name: name, value: value))
        }
    }
    try Task.checkCancellation()
    guard isCurrentSession(account) else { throw CancellationError() }
    var request = URLRequest(url: components.url!)
    request.httpMethod = method
    request.httpBody = bytes
    request.allHTTPHeaderFields = headers
    let (data, response) = try await session.data(for: request, delegate: QishuiNoRedirect())
    try Task.checkCancellation()
    guard isCurrentSession(account) else { throw CancellationError() }
    let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
    var diag = "status=\(httpStatus) len=\(data.count)"
    guard (200..<300).contains(httpStatus), !data.isEmpty else { return (nil, diag) }
    let parsed = try? JSONSerialization.jsonObject(with: data)
    guard let body = parsed as? [String: Any] else { return (nil, diag + " json=bad") }
    diag += " keys=" + body.keys.sorted().joined(separator: ",")
    try Self.validate(body)
    return (body, diag)
}

    /// Account pay entitlement, i.e. what "看广告免费听" grants.
    ///
    /// The ad itself is served by 穿山甲 and the reward is confirmed
    /// server-to-server, so a third-party client can never mint one. What it
    /// *can* do is read the entitlement the account already earned in the
    /// official app and play inside its window — no `track_param` needed.
    struct PlayEntitlement: Sendable {
        /// `benefit_base.play_entitlement.expire_at` (seconds); nil when the
        /// server did not return one.
        let expireAt: TimeInterval?
        /// `incentive.available` — whether another ad reward is claimable now.
        let adAvailable: Bool?
        /// `incentive.cooldown_end_time` — when the next ad reward unlocks.
        let cooldownEnd: TimeInterval?
        let diag: String

        var isActive: Bool {
            guard let expireAt else { return false }
            return expireAt > Date().timeIntervalSince1970
        }
    }

    /// Reads `/luna/commerce/v2/commerce_info`. Never throws: playback must
    /// keep working when the entitlement read fails.
    func playEntitlement() async throws -> PlayEntitlement {
        do {
            let (body, diag) = try await signedAppRequest(path: Self.commerceInfoPath, payload: [
                "includes": ["benefit_base", "incentive", "activity_free_vip", "PlayEntitlement"],
            ])
            guard let body else {
                return .init(expireAt: nil, adAvailable: nil, cooldownEnd: nil, diag: "commerce_info 空响应(\(diag))")
            }
            let benefit = body["benefit_base"] as? [String: Any] ?? [:]
            let play = benefit["play_entitlement"] as? [String: Any]
                ?? benefit["playEntitlement"] as? [String: Any] ?? [:]
            let incentive = body["incentive"] as? [String: Any] ?? [:]
            var expireAt = Self.number(play["expire_at"] ?? play["expireAt"])
            if expireAt > 10_000_000_000 { expireAt /= 1000 }
            var cooldown = Self.number(incentive["cooldown_end_time"] ?? incentive["cooldownEndTime"])
            if cooldown > 10_000_000_000 { cooldown /= 1000 }
            let available = incentive["available"] as? Bool
            let keys = ["benefit_base", "incentive"].filter { body[$0] != nil }.joined(separator: ",")
            return .init(
                expireAt: expireAt > 0 ? expireAt : nil,
                adAvailable: available,
                cooldownEnd: cooldown > 0 ? cooldown : nil,
                diag: "commerce_info keys=\(keys.isEmpty ? "无" : keys) expire=\(expireAt > 0 ? "有" : "无") ad=\(available.map { String($0) } ?? "未知")")
        } catch {
            if error is CancellationError { throw error }
            return .init(expireAt: nil, adAvailable: nil, cooldownEnd: nil, diag: "commerce_info 取失败(\(Self.probeErrorText(error)))")
        }
    }

/// `media_v2` playback path (B5): the official app's free
    /// limited-free route. Returns the streams plus the two probe strings
    /// for `recordPlaybackProbe` (the caller records them). Never records
    /// signer values or full playback URLs; the `urlPlayerInfo` excerpt in
    /// the probe has its URLs redacted.
    private func mediaV2Streams(trackID: String) async throws -> (streams: [PlaybackResource], outcome: String, range: String) {
        // Diag round 2 (2026-12-02 probe verdict): PC track_v2 carries
        // check_context but no limitedFreeInfo, and media_v2 still answered
        // 200/len=0 with check_context forwarded. This round (a) fetches the
        // App search wrapper (NetTrackWrapper carries limitedFreeInfo),
        // (b) tries media_v2 param shapes the app actually sends — assembled
        // param, JSON null (app first call), key absent — stopping at the
        // first non-empty body, (c) if the body issues limitedFreeInfo but
        // only a preview, retries once with its param (the app backfill
        // loop). Structure only in probes; sign forwarded, never logged.
        var diags: [String] = []
        // Read the account's pay entitlement first: when it is active the
        // official app plays normally and never touches limited-free params.
        let entitlement = try await playEntitlement()
        diags.append("权益 \(entitlement.diag)")
        var checkContext: String?
        var param: [String: Any]?
        var query = ""
        do {
            let trackBody = try await signedPCPost(path: Self.trackPath, payload: [
                "track_id": trackID, "media_type": "track", "queue_type": "favorite_track_playlist", "scene_name": "library"
            ])
            let found = Self.entitlementFields(in: trackBody)
            diags.append(found.diag)
            checkContext = found.checkContext
            param = found.limitedFreeParam
            let t = Self.track(in: trackBody)
            let name = Self.string(t["name"])
            let artist = ((t["artists"] as? [[String: Any]])?.first).map { Self.string($0["name"]) } ?? ""
            query = [name, artist].filter { !$0.isEmpty }.joined(separator: " ")
            let tpKeys = (trackBody["track_player"] as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "无"
            diags.append("track_player keys=\(tpKeys)")
        } catch {
            if error is CancellationError { throw error }
            diags.append("trackResp=取失败(\(Self.probeErrorText(error)))")
        }
        if !query.isEmpty {
            do {
                let (searchBody, searchDiag) = try await signedAppRequest(path: "/luna/search/track", payload: [
                    "q": query, "search_type": "track"
                ])
                diags.append("search \(searchDiag)")
                if let searchBody {
                    let w = Self.searchWrapper(in: searchBody, trackID: trackID)
                    diags.append(w.diag)
                    if param == nil { param = w.limitedFreeParam }
                    if checkContext == nil { checkContext = w.checkContext }
                }
            } catch {
                if error is CancellationError { throw error }
                diags.append("search取失败(\(Self.probeErrorText(error)))")
            }
        } else {
            diags.append("search=无query跳过")
        }
        // Official app order (verified against 汽水音乐 21.9.0's
        // `MediaRepo.W` + `NetMediaRequest`): a normal play sends NO
        // `track_param` at all and does add `video_param.enable_dash`.
        // `limited_free_param` belongs to the new-user / cold-start
        // limited-free path (`LimitConfig.LimitedFreeScene` only has
        // Disabled / DiversionColdStart / NewUserWithoutLogin), so it is
        // tried last instead of first. An ad-reward unlock is an account
        // `play_entitlement.expire_at` — it needs no param either.
        var attempts: [(label: String, trackParam: [String: Any]?)] = [("A官方普通", nil)]
        if let param {
            attempts.append(("B带param", ["limited_free_param": param]))
        }
        attempts.append(("Cparam=null", ["limited_free_param": NSNull()]))
        var body: [String: Any]?
        var appDiag = ""
        for attempt in attempts {
            var mediaItem: [String: Any] = [
                "id": trackID,
                "type": "track",
                "video_param": ["enable_dash": false],
            ]
            if let trackParam = attempt.trackParam {
                mediaItem["track_param"] = trackParam
            }
            if let checkContext, !checkContext.isEmpty {
                mediaItem["check_context"] = checkContext
            }
            let (b, d) = try await signedAppRequest(path: Self.mediaV2Path, payload: [
                "media": [mediaItem],
                "scene": "load_complete_entity_when_player_play",
                "scene_name": "player_play",
                "queue_type": "search_one_track",
            ])
            diags.append("\(attempt.label) \(d)")
            if let b {
                let media = (b["media"] as? [[String: Any]])
                    ?? ((b["data"] as? [String: Any])?["media"] as? [[String: Any]])
                    ?? []
                if media.contains(where: { Self.string($0["id"]) == trackID }) {
                    body = b
                    appDiag = d
                    break
                }
            }
        }
        guard let body else {
            return ([], "media_v2空响应", diags.joined(separator: "; "))
        }
        var parsed = try await parseMediaV2(body: body, trackID: trackID)
        guard parsed.itemFound else {
            return ([], "media_v2无media(hit=\(parsed.hit))", diags.joined(separator: "; "))
        }
        if parsed.streams.isEmpty || parsed.previewOnly, let lf = parsed.limitedFree,
           let retryParam = Self.limitedFreeParam(from: lf) {
            var mediaItem: [String: Any] = [
                "id": trackID, "type": "track",
                "track_param": ["limited_free_param": retryParam],
                "video_param": ["enable_dash": false],
            ]
            if let checkContext, !checkContext.isEmpty {
                mediaItem["check_context"] = checkContext
            }
            let (b2, d2) = try await signedAppRequest(path: Self.mediaV2Path, payload: [
                "media": [mediaItem],
                "scene": "load_complete_entity_when_player_play",
                "scene_name": "player_play",
                "queue_type": "search_one_track",
            ])
            diags.append("D回填 \(d2)")
            if let b2 {
                let p2 = try await parseMediaV2(body: b2, trackID: trackID)
                if p2.itemFound && (p2.streams.count > parsed.streams.count || (parsed.previewOnly && !p2.previewOnly)) {
                    parsed = p2
                    appDiag = d2
                }
            }
        }
        let lfKeys = parsed.limitedFree.map { $0.keys.sorted().joined(separator: ",") } ?? ""
        let outcome = "成功（\(parsed.streams.count) 条流）; hit=\(parsed.hit); " + appDiag
        let range = diags.joined(separator: "; ") + "; limitedFreeInfo=\(parsed.limitedFree != nil ? "yes" : "no")\(lfKeys.isEmpty ? "" : "(\(lfKeys))"); limited_free=\(parsed.limitedFreeFlag); expire=\(parsed.expired ? "expired" : "valid"); quality=\(parsed.quality); urlPlayerInfo=\(parsed.urlPlayerInfo.isEmpty ? "none" : parsed.redacted)"
        return (parsed.streams, outcome, range)
    }

    private func parseMediaV2(body: [String: Any], trackID: String) async throws -> (streams: [PlaybackResource], hit: String, itemFound: Bool, limitedFree: [String: Any]?, limitedFreeFlag: Bool, expired: Bool, quality: String, urlPlayerInfo: String, redacted: String, previewOnly: Bool) {
        let topMedia = body["media"] as? [[String: Any]]
        let dataMedia = (body["data"] as? [String: Any])?["media"] as? [[String: Any]]
        let media = topMedia ?? dataMedia ?? []
        let hit = topMedia != nil ? "media" : (dataMedia != nil ? "data.media" : "none")
        guard let item = media.first(where: { Self.string($0["id"]) == trackID }) else {
            return ([], hit, false, nil, false, false, "", "", "", false)
        }
        let entity = item["entity"] as? [String: Any] ?? [:]
        let wrapper = (entity["trackWrapper"] as? [String: Any])
            ?? (entity["track_wrapper"] as? [String: Any])
            ?? (item["trackWrapper"] as? [String: Any])
            ?? (item["track_wrapper"] as? [String: Any])
            ?? [:]
        let track = wrapper["track"] as? [String: Any] ?? [:]
        let limitedFree = wrapper["limitedFreeInfo"] as? [String: Any]
            ?? wrapper["limited_free_info"] as? [String: Any]
            ?? track["limitedFreeInfo"] as? [String: Any]
            ?? track["limited_free_info"] as? [String: Any]
        let playerInfo = wrapper["playerInfo"] as? [String: Any]
            ?? wrapper["player_info"] as? [String: Any]
            ?? track["playerInfo"] as? [String: Any]
            ?? track["player_info"] as? [String: Any] ?? [:]
        let preview = wrapper["preview"] as? [String: Any]
            ?? track["preview"] as? [String: Any] ?? [:]
        let trackDurationMS = Self.integer(Self.number(track["duration"]))
        var fullDuration = trackDurationMS
        if fullDuration <= 0, let webBody = try? await webTrack(trackID) {
            fullDuration = Self.integer(Self.number(Self.track(in: webBody)["duration"]))
        }
        let previewStartMS = Self.integer(Self.number(preview["start"]))
        let previewDurationMS = Self.integer(Self.number(preview["duration"]))
        let playableRange: [String: Any] = preview.isEmpty ? [:] : ["start": previewStartMS, "duration": previewDurationMS]
        let trackDict: [String: Any] = ["duration": fullDuration, "playable_range": playableRange]
        let urlPlayerInfo = Self.string(playerInfo["urlPlayerInfo"] ?? playerInfo["url_player_info"])
        var expireAt = Self.number(playerInfo["expireAt"] ?? playerInfo["expire_at"])
        if expireAt > 10_000_000_000 { expireAt /= 1000 }
        let playerDict: [String: Any] = ["video_model": urlPlayerInfo, "expire_at": expireAt]
        let streams: [PlaybackResource]
        do {
            streams = try Self.playbackResources(track: trackDict, player: playerDict, fullMS: fullDuration)
        } catch QishuiError.previewOnly {
            // Keep the media item so the caller can retry with the server-issued
            // limited-free parameter instead of treating a preview as a fatal
            // parse error.
            streams = []
        } catch QishuiError.unavailable {
            streams = []
        }
        let limitedFreeFlag = Self.boolean(limitedFree?["limited_free"] ?? limitedFree?["limitedFree"] ?? limitedFree?["is_limited_free"])
        let expired = expireAt > 0 && expireAt <= Date().timeIntervalSince1970
        let quality = streams.map(\.quality).first ?? ""
        let redacted: String = {
            let prefix = String(urlPlayerInfo.prefix(500))
            guard let regex = try? NSRegularExpression(pattern: "https?://[^\\s\"\\\\]+") else { return prefix }
            return regex.stringByReplacingMatches(in: prefix, range: NSRange(prefix.startIndex..., in: prefix), withTemplate: "[url]")
        }()
        let previewOnly = !preview.isEmpty && previewDurationMS > 0 && fullDuration > 0 && previewDurationMS < fullDuration
        return (streams, hit, true, limitedFree, limitedFreeFlag, expired, quality, urlPlayerInfo, redacted, previewOnly)
    }

    /// Diag round 2: find this track's NetTrackWrapper in an App search
    /// response (resultGroups[].data[].entity.trackWrapper) and lift its
    /// entitlement fields. Structure only in diagnostics.
    private static func searchWrapper(in body: [String: Any], trackID: String) -> (checkContext: String?, limitedFreeParam: [String: Any]?, diag: String) {
        let groups = body["resultGroups"] as? [[String: Any]]
            ?? body["result_groups"] as? [[String: Any]]
            ?? (body["data"] as? [String: Any])?["resultGroups"] as? [[String: Any]]
            ?? (body["data"] as? [String: Any])?["result_groups"] as? [[String: Any]] ?? []
        var wrappers: [[String: Any]] = []
        for g in groups {
            for item in (g["data"] as? [[String: Any]] ?? []) {
                if let entity = item["entity"] as? [String: Any],
                   let w = (entity["trackWrapper"] as? [String: Any]) ?? (entity["track_wrapper"] as? [String: Any]) {
                    wrappers.append(w)
                }
            }
        }
        guard let w = wrappers.first(where: { string(($0["track"] as? [String: Any])?["id"]) == trackID }) else {
            return (nil, nil, "searchWrapper=无（共\(wrappers.count)个）")
        }
        let matched = string((w["track"] as? [String: Any])?["id"]) == trackID
        let info = w["limitedFreeInfo"] as? [String: Any] ?? w["limited_free_info"] as? [String: Any]
        let wTrack = w["track"] as? [String: Any] ?? [:]
        let cc = string(w["check_context"] ?? w["checkContext"] ?? wTrack["check_context"] ?? wTrack["checkContext"])
        var param: [String: Any]?
        var infoDiag = "lfInfo=无"
        if let info {
            if let built = limitedFreeParam(from: info) {
                param = built
                infoDiag = "lfInfo=有（\(info.keys.sorted().joined(separator: ","))） param=已组装"
            } else {
                infoDiag = "lfInfo=有 param=过期未带"
            }
        }
        return (cc.isEmpty ? nil : cc, param, "searchWrapper=\(matched ? "命中" : "未命中取首个"); \(infoDiag); check_context=\(cc.isEmpty ? "无" : "有(len=\(cc.count))")")
    }

    /// Diag: locate server-issued entitlement fields in a track response.
    /// Searches the shapes Coda already parses (body / track / track_info /
    /// seo_track) plus wrapper nests. Returns structure-only diagnostics;
    /// the `sign` value is forwarded inside the param, never logged.
    private static func entitlementFields(in body: [String: Any]) -> (checkContext: String?, limitedFreeParam: [String: Any]?, diag: String) {
        let seo = body["seo_track"] as? [String: Any]
        let candidates: [[String: Any]] = [
            body,
            track(in: body),
            seo ?? [:],
            seo?["track"] as? [String: Any] ?? [:],
            body["trackWrapper"] as? [String: Any] ?? [:],
            body["entity"] as? [String: Any] ?? [:],
        ]
        var checkContext: String?
        var info: [String: Any]?
        for dict in candidates {
            let cc = string(dict["check_context"] ?? dict["checkContext"])
            if checkContext == nil, !cc.isEmpty { checkContext = cc }
            if info == nil {
                info = dict["limitedFreeInfo"] as? [String: Any]
                    ?? dict["limited_free_info"] as? [String: Any]
            }
        }
        var param: [String: Any]?
        var infoDiag = "lfInfo=无"
        if let info {
            let keys = info.keys.sorted().joined(separator: ",")
            if let built = limitedFreeParam(from: info) {
                param = built
                infoDiag = "lfInfo=有(\(keys)) param=已组装"
            } else {
                infoDiag = "lfInfo=有(\(keys)) param=过期未带"
            }
        }
        let ccDiag = checkContext.map { "check_context=有(len=\($0.count))" } ?? "check_context=无"
        let topKeys = body.keys.sorted().joined(separator: ",")
        let trackKeys = track(in: body).keys.sorted().joined(separator: ",")
        return (checkContext, param, "trackResp keys=\(topKeys); trackKeys=\(trackKeys); \(ccDiag); \(infoDiag)")
    }

    /// B5 §3.4: copy the 12 NetLimitedFreeParam fields from a
    /// NetLimitedFreeInfo. Returns nil when expireTime has passed.
    private static func limitedFreeParam(from info: [String: Any]) -> [String: Any]? {
        var expireMS = number(info["expireTime"] ?? info["expire_time"])
        if expireMS > 0, expireMS <= 10_000_000_000 { expireMS *= 1000 }
        if expireMS > 0, expireMS <= Date().timeIntervalSince1970 * 1000 { return nil }
        var param: [String: Any] = ["fromOtherQueue": false, "isLoginSupport": false, "isLogoutSupport": false]
        for key in ["limitedFree", "expireTime", "sign", "signVersion", "limitedFreeType", "interceptType", "rewindPrevInterceptType", "trackValue", "lunaCommercialStyle"] {
            if let value = info[key] { param[key] = value }
        }
        return param
    }

    private static func track(in body: [String: Any]) -> [String: Any] {
        let seo = body["seo_track"] as? [String: Any]
        return [body["track"], body["track_info"], seo?["track"]]
            .compactMap { $0 as? [String: Any] }.first { !$0.isEmpty } ?? [:]
    }
    
    /// B2: one-line `playable_range` readout for the probe. Mirrors the
    /// `restricted` test in `playbackResources` but never throws and never
    /// changes what the caller does with the streams.
    private static func probeRangeText(track: [String: Any], fullMS: Int) -> String {
        let range = track["playable_range"] as? [String: Any] ?? [:]
        guard !range.isEmpty else { return "无 playable_range" }
        let start = integer(number(range["start"]))
        let ms = integer(number(range["duration"]))
        guard fullMS > 0 else { return "start=\(start) duration=\(ms)/全长未知" }
        let restricted = start != 0 || (ms > 0 && ms < fullMS - 1000)
        return "start=\(start) duration=\(ms)/全长\(fullMS)\(restricted ? "（仅试听）" : "（完整）")"
    }
    
    /// B2: short error text for the probe. `QishuiError` carries the exact
    /// Chinese strings the user sees (e.g. previewOnly); anything else falls
    /// back to the system description.
    private static func probeErrorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func resolveStreams(_ body: [String: Any], fallbackDuration: Int) async throws -> [PlaybackResource] {
        let seo = body["seo_track"] as? [String: Any]
        let track = Self.track(in: body)
        let player = body["track_player"] as? [String: Any] ?? seo?["track_player"] as? [String: Any] ?? [:]
        let duration = Self.number(track["duration"])
        let fullMS = duration > 0 ? Self.integer(duration) : fallbackDuration
        do {
            return try Self.playbackResources(track: track, player: player, fullMS: fullMS)
        } catch {
            guard let url = Self.mediaURL(Self.string(player["url_player_info"])) else { throw error }
            var request = URLRequest(url: url)
            request.setValue(Self.browserAgent, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request, delegate: QishuiNoRedirect())
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = body["Result"] as? [String: Any] ?? body["result"] as? [String: Any],
                  let info = result["Data"] as? [String: Any] ?? result["data"] as? [String: Any] else { throw error }
            return try Self.playbackResources(track: track, player: [
                "video_model": info["PlayInfoList"] ?? info["play_info_list"] ?? []
            ], fullMS: fullMS)
        }
    }

    static func playbackResource(track: [String: Any], player: [String: Any]) throws -> PlaybackResource {
        let streams = try playbackResources(track: track, player: player)
        guard let best = streams.max(by: { ($0.rank, $0.bitrate ?? 0, $0.size) < ($1.rank, $1.bitrate ?? 0, $1.size) }) else {
            throw QishuiError.unavailable
        }
        return best
    }

    private static func playbackResources(track: [String: Any], player: [String: Any], fullMS: Int? = nil) throws -> [PlaybackResource] {
        let full = fullMS ?? integer(number(track["duration"]))
        guard full > 0 else { throw QishuiError.unavailable }
        let expiry = number(player["expire_at"])
        guard expiry <= 0 || expiry > Date().timeIntervalSince1970 else { throw QishuiError.unavailable }
        var model = player["video_model"]
        for _ in 0..<3 {
            guard let text = model as? String else { break }
            model = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        }
        var candidates: [PlaybackResource] = []
        var preview = false
        let range = track["playable_range"] as? [String: Any] ?? [:]
        let playableMS = number(range["duration"])
        let restricted = number(range["start"]) != 0 || (playableMS > 0 && playableMS < Double(full) - 1000)

        func collect(_ node: Any?, durationMS: Double, auth: String, depth: Int) {
            guard depth < 12 else { return }
            if let list = node as? [Any] {
                for entry in list { collect(entry, durationMS: durationMS, auth: auth, depth: depth + 1) }
                return
            }
            guard let entry = node as? [String: Any] else { return }
            let meta = entry["video_meta"] as? [String: Any] ?? [:]
            let encryption = entry["encrypt_info"] as? [String: Any] ?? entry["EncryptInfo"] as? [String: Any] ?? entry["encryptInfo"] as? [String: Any] ?? [:]
            let ownAuth = [entry["play_auth"], entry["PlayAuth"], entry["spade_a"], encryption["spade_a"], encryption["SpadeA"], encryption["spadeA"], encryption["PlayAuth"], encryption["play_auth"]]
                .map(string).first { !$0.isEmpty } ?? auth
            let duration = number(entry["video_duration"] ?? entry["duration"] ?? entry["Duration"] ?? meta["duration"])
            let ms = duration > 0 ? (duration > 1000 ? duration : duration * 1000) : durationMS
            let addresses = ["main_url", "main_play_url", "MainPlayUrl", "MainUrl", "url", "backup_url", "backup_play_url", "BackupPlayUrl", "BackupUrl", "backup_url_1"]
            if let url = addresses.lazy.compactMap({ mediaURL(string(entry[$0])) }).first {
                if restricted || (ms > 0 && ms < Double(full) - 1000) {
                    preview = true
                } else if ms > 0 {
                    let rawRate = [entry["bitrate"], entry["Bitrate"], entry["BitRate"], meta["bitrate"], meta["real_bitrate"]]
                        .lazy.map(number).first { $0 > 0 } ?? 0
                    let bitrate = integer(AudioQualityCheck.bitrateBPS(rawRate) ?? 0)
                    let size = integer(number(entry["size"] ?? entry["Size"] ?? entry["file_size"] ?? meta["size"]))
                    let quality = string(entry["quality"] ?? entry["Quality"] ?? entry["definition"] ?? meta["quality"] ?? entry["gear_des_key"])
                    let formats = [entry["codec_type"], meta["codec_type"], entry["format"], entry["Format"], entry["vtype"], meta["format"]]
                        .map(string).map { $0.lowercased() }
                    let format = formats.first { AudioQualityCheck.isLossless($0) || AudioQualityCheck.isLossy($0) }
                        ?? formats.first { !$0.isEmpty } ?? ""
                    let sampleRate = number(entry["sample_rate"] ?? meta["sample_rate"] ?? entry["SampleRate"])
                    let bitDepth = integer(number(entry["bit_depth"] ?? meta["bit_depth"] ?? entry["BitDepth"]))
                    candidates.append(.init(url: url.absoluteString, durationMS: full, bitrate: bitrate > 0 ? bitrate : nil,
                                            size: size, format: format, quality: quality, playAuth: ownAuth,
                                            sampleRate: sampleRate, bitDepth: bitDepth))
                }
            }
            for child in entry.values { collect(child, durationMS: ms, auth: ownAuth, depth: depth + 1) }
        }
        collect(model, durationMS: 0, auth: "", depth: 0)
        guard !candidates.isEmpty else { throw preview ? QishuiError.previewOnly : QishuiError.unavailable }
        return candidates
    }

    private static func integer(_ value: Double) -> Int {
        guard value > 0, value < Double(Int.max) else { return 0 }
        return Int(value)
    }

    nonisolated private static func mediaURL(_ address: String) -> URL? {
        guard let url = URL(string: address), url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              ["douyin.com", "qishui.com", "douyinvod.com", "bytedance.com", "bytedance.net", "bytecdn.cn",
               "bytecdntp.com", "snssdk.com", "byted.org", "bytevcloud.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { return nil }
        return url
    }

    private func prepare(_ stream: PlaybackResource, trackID: String) async throws -> PlaybackResource {
        guard !stream.playAuth.isEmpty else {
            var checked = stream
            if stream.potentialRank > stream.rank || [.lossless, .hires].contains(stream.level) {
                checked.verifiedLevel = await AudioQualityCheck.remoteTier(url: stream.url, session: session, bitrate: stream.bitrate.map(Double.init))
            }
            return checked
        }
        guard let url = Self.mediaURL(stream.url) else { throw QishuiError.unavailable }
        let account = credentials
        let key = try QishuiAudio.key(from: stream.playAuth)
        // CDN signatures change per request. The media path and encryption key identify the asset.
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let version = path.isEmpty || path == "/" ? stream.url : path
        let identity = [userID, trackID, version, stream.quality, stream.format, String(stream.size), key.base64EncodedString()]
        let identifier = SHA256.hash(data: try JSONEncoder().encode(identity))
            .map { String(format: "%02x", $0) }.joined()
        let destination = QishuiAudio.directory.appendingPathComponent(identifier).appendingPathExtension("m4a")
        if !FileManager.default.fileExists(atPath: destination.path) {
            let download = try await Self.downloadMedia(url, expectedSize: stream.size, session: session, agent: Self.browserAgent)
            defer { try? FileManager.default.removeItem(at: download) }
            try Task.checkCancellation()
            let decrypt = Task.detached(priority: .utility) {
                try QishuiAudio.decryptFile(download, to: destination, key: key)
            }
            try await withTaskCancellationHandler {
                try await decrypt.value
            } onCancel: {
                decrypt.cancel()
            }
        }
        try Task.checkCancellation()
        guard isCurrentSession(account) else { throw CancellationError() }
        let verified = AudioQualityCheck.localTier(url: destination, bitrate: stream.bitrate.map(Double.init), fallback: stream.level)
        return .init(url: destination.absoluteString, durationMS: stream.durationMS, bitrate: stream.bitrate,
                     size: stream.size, format: stream.format, quality: stream.quality, playAuth: "",
                     sampleRate: stream.sampleRate, bitDepth: stream.bitDepth, verifiedLevel: verified)
    }

    // MARK: - Faster media transfer

    /// Encrypted streams whose name promises more than their metadata proves
    /// get their real tier from the file header (a few KB, unencrypted).
    nonisolated static func headerVerified(_ streams: [PlaybackResource], session: URLSession,
                                           agent: String) async -> [PlaybackResource] {
        await withTaskGroup(of: (Int, AudioQuality?).self) { group in
            for (index, stream) in streams.enumerated()
            where !stream.playAuth.isEmpty && stream.verifiedLevel == nil && stream.potentialRank > stream.rank {
                guard let url = mediaURL(stream.url) else { continue }
                group.addTask {
                    guard let header = await fetchHeader(url, session: session, agent: agent) else { return (index, nil) }
                    return (index, QishuiAudio.headerTier(header))
                }
            }
            var result = streams
            for await (index, tier) in group {
                if let tier { result[index].verifiedLevel = tier }
            }
            return result
        }
    }

    /// The file's `ftyp` + `moov`, fetched with Range requests.
    nonisolated static func fetchHeader(_ url: URL, session: URLSession, agent: String) async -> Data? {
        func range(_ upper: Int) async -> Data? {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=0-\(upper - 1)", forHTTPHeaderField: "Range")
            guard let (data, response) = try? await session.data(for: request, delegate: QishuiNoRedirect()),
                  let status = (response as? HTTPURLResponse)?.statusCode, status == 206 || status == 200 else { return nil }
            return data
        }
        guard var data = await range(64 * 1024) else { return nil }
        if QishuiAudio.headerLength(data) == nil, data.count >= 64 * 1024,
           let needed = moovEnd(in: data), needed <= 4 * 1024 * 1024 {
            guard let more = await range(needed) else { return nil }
            data = more
        }
        return QishuiAudio.headerLength(data) == nil ? nil : data
    }

    /// Where `moov` ends, from the box sizes at the start of `data`.
    nonisolated private static func moovEnd(in data: Data) -> Int? {
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = data[cursor..<cursor + 4].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(decoding: data[cursor + 4..<cursor + 8], as: UTF8.self)
            guard size >= 8 else { return nil }
            if type == "moov" { return cursor + size }
            cursor += size
        }
        return nil
    }

    nonisolated static let parallelDownloadThreshold = 4 * 1024 * 1024
    nonisolated static let parallelDownloadParts = 4

    /// Downloads the whole media file. Large files come down as four Range
    /// parts at once; a CDN that refuses ranges gets one plain request.
    nonisolated static func downloadMedia(_ url: URL, expectedSize: Int, session: URLSession, agent: String) async throws -> URL {
        if expectedSize >= parallelDownloadThreshold,
           let file = try await parallelDownload(url, size: expectedSize, session: session, agent: agent) {
            return file
        }
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let (download, response) = try await session.download(for: request, delegate: QishuiNoRedirect())
        let count = (try? download.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard (response as? HTTPURLResponse)?.statusCode == 200, count > 0, count >= expectedSize,
              count <= 256 * 1024 * 1024 else {
            try? FileManager.default.removeItem(at: download)
            throw QishuiError.unavailable
        }
        return download
    }

    /// Nil when the CDN does not honour the ranges (or the size disagrees), so
    /// the caller falls back to one request; cancellation is passed through.
    nonisolated private static func parallelDownload(_ url: URL, size: Int, session: URLSession, agent: String) async throws -> URL? {
        let parts = parallelDownloadParts
        let step = (size + parts - 1) / parts
        let ranges = (0..<parts).map { index in (index * step)..<min(size, (index + 1) * step) }.filter { !$0.isEmpty }
        let pieces: [Int: URL]
        do {
            pieces = try await withThrowingTaskGroup(of: (Int, URL).self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        var request = URLRequest(url: url)
                        request.setValue(agent, forHTTPHeaderField: "User-Agent")
                        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
                        let (file, response) = try await session.download(for: request, delegate: QishuiNoRedirect())
                        let http = response as? HTTPURLResponse
                        let count = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                        let total = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
                        guard http?.statusCode == 206, count == range.count, total == nil || total == size else {
                            try? FileManager.default.removeItem(at: file)
                            throw QishuiError.unavailable
                        }
                        return (index, file)
                    }
                }
                var collected: [Int: URL] = [:]
                do {
                    for try await (index, file) in group { collected[index] = file }
                } catch {
                    collected.values.forEach { try? FileManager.default.removeItem(at: $0) }
                    throw error
                }
                return collected
            }
        } catch {
            try Task.checkCancellation()
            return nil
        }
        defer { pieces.values.forEach { try? FileManager.default.removeItem(at: $0) } }
        let joined = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: joined.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        do {
            let output = try FileHandle(forWritingTo: joined)
            defer { try? output.close() }
            for index in ranges.indices {
                guard let piece = pieces[index] else { throw QishuiError.unavailable }
                try output.write(contentsOf: Data(contentsOf: piece, options: .mappedIfSafe))
            }
        } catch {
            try? FileManager.default.removeItem(at: joined)
            return nil
        }
        return joined
    }
}
