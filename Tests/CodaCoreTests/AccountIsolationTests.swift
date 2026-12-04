import Foundation
import Testing
@testable import CodaCore

private final class DeferredAPIProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [String: DeferredAPIProtocol] = [:]
        func set(_ value: DeferredAPIProtocol) { lock.lock(); pending[value.request.url!.path] = value; lock.unlock() }
        func get(_ path: String? = nil) -> DeferredAPIProtocol? {
            lock.lock(); defer { lock.unlock() }
            if let path { return pending[path] }
            return pending.values.first
        }
        func remove(_ value: DeferredAPIProtocol) { lock.lock(); pending[value.request.url!.path] = nil; lock.unlock() }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.state.set(self) }
    // A cancelled or timed-out load must not leave a stale registry entry:
    // a later poll could pick it up and "finish" a request whose client is
    // already gone, silently losing the reply (the same single-slot bug the
    // ImageCache harness had). finish() already removes live entries.
    override func stopLoading() { Self.state.remove(self) }
    func finish(token: String? = "old-session-returned-late", code: Int = 200) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: token.map { ["Set-Cookie": "MUSIC_U=\($0); Path=/; Secure"] })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"code\":\(code)}".utf8))
        client?.urlProtocolDidFinishLoading(self)
        Self.state.remove(self)
    }
}

private struct DeferredReplyTimeout: Error {}

@Suite("Account response isolation", .serialized)
struct AccountIsolationTests {
    /// The deferred reply is delivered by hand via `finish`, so awaiting the
    /// request task has no deadline of its own: if a delivery is ever lost,
    /// the await would hang the suite instead of failing. Race it against a
    /// deadline. A timeout throws a distinct error, so it can never pass for
    /// the expected server error in the `throws:` expectations below.
    private static func awaitReply<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw DeferredReplyTimeout()
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    @Test(arguments: [200, 301, 500])
    func serverLogoutUsesAnIsolatedSessionAndSurfacesFailures(code: Int) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAPIProtocol.self]
        let logoutClient = NeteaseClient(configuration: configuration, persistsCookies: false)
        let liveClient = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
        liveClient.setCookies(["MUSIC_U": "synthetic-old"])
        let cookies = liveClient.authenticationCookies()
        try liveClient.clearAuthCookies()
        let logout = Task { try await NeteaseAPI.logout(detachedCookies: cookies, using: logoutClient) }
        for _ in 0..<200 where DeferredAPIProtocol.state.get("/eapi/logout") == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pending = try #require(DeferredAPIProtocol.state.get("/eapi/logout"))
        let usesOldSession = pending.request.value(forHTTPHeaderField: "Cookie")?.contains("MUSIC_U=synthetic-old") == true
        #expect(usesOldSession)
        liveClient.setCookies(["MUSIC_U": "synthetic-new"])
        pending.finish(code: code)
        if code == 200 { try await Self.awaitReply(logout) }
        else { await #expect(throws: NeteaseAPIError.self) { try await Self.awaitReply(logout) } }
        let keptNewSession = liveClient.cookie(named: "MUSIC_U") == "synthetic-new"
        let ignoredResponseCookie = logoutClient.cookie(named: "MUSIC_U") == "synthetic-old"
        #expect(keptNewSession && ignoredResponseCookie)
    }

    @Test func concurrentCookieWritesPersistTheLatestCompleteSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = NeteaseClient(cookieDirectory: root)
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            client.setCookies(["fixture-\(index)": String(index)])
        }
        client.setCookies(["MUSIC_U": "synthetic-session"])
        try client.clearAuthCookies()
        let reopened = NeteaseClient(cookieDirectory: root)
        #expect(!reopened.isLoggedIn && reopened.authenticationFingerprint == nil)
        for index in 0..<100 { #expect(reopened.cookie(named: "fixture-\(index)") == String(index)) }
    }

    @Test func rejectedRenewalCannotBindANewCookieToThePreviousIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-rejected-renewal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAPIProtocol.self]
        let client = NeteaseClient(cookieDirectory: root, configuration: configuration)
        client.setCookies(["MUSIC_U": "synthetic-before"])
        let before = client.authenticationFingerprint
        let refreshing = Task { try await client.eapi("/login/token/refresh") }
        for _ in 0..<200 where DeferredAPIProtocol.state.get() == nil { try await Task.sleep(for: .milliseconds(5)) }
        let reply = try #require(DeferredAPIProtocol.state.get())
        reply.finish(token: "synthetic-rejected", code: 301)
        _ = try await Self.awaitReply(refreshing)
        #expect(client.authenticationFingerprint != before)
    }

    @Test(arguments: [false, true])
    func anonymousRequestSurvivesALoginThatFinishesFirst(carriesSession: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-anonymous-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAPIProtocol.self]
        let client = NeteaseClient(cookieDirectory: root, configuration: configuration)
        let request = Task { try await client.eapi("/test-only") }
        for _ in 0..<200 where DeferredAPIProtocol.state.get() == nil { try await Task.sleep(for: .milliseconds(5)) }
        let pending = try #require(DeferredAPIProtocol.state.get())
        client.setCookies(["MUSIC_U": "synthetic-session-a"])
        if carriesSession {
            // A late login reply for another session must not be taken as this one's.
            pending.finish()
            await #expect(throws: CancellationError.self) { _ = try await Self.awaitReply(request) }
        } else {
            // Plain data from before the login is not the new account's, but it
            // is not stale either: the page that asked can still show it.
            pending.finish(token: nil)
            #expect(try await !Self.awaitReply(request).isEmpty)
        }
        #expect(client.cookie(named: "MUSIC_U") == "synthetic-session-a")
    }

    @Test(arguments: [false, true], ["/test-only", "/login/token/refresh"])
    func lateResponseCannotRestoreLoggedOutCredentials(switchAccount: Bool, path: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-auth-isolation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAPIProtocol.self]
        let client = NeteaseClient(cookieDirectory: root, configuration: configuration)
        client.setCookies(["MUSIC_U": "synthetic-session-a"])
        let request = Task { try await client.eapi(path) }
        for _ in 0..<200 where DeferredAPIProtocol.state.get() == nil { try await Task.sleep(for: .milliseconds(5)) }
        let pending = try #require(DeferredAPIProtocol.state.get())
        try client.clearAuthCookies()
        if switchAccount { client.setCookies(["MUSIC_U": "synthetic-session-b"]) }
        pending.finish()
        await #expect(throws: CancellationError.self) { _ = try await Self.awaitReply(request) }
        let reloaded = NeteaseClient(cookieDirectory: root)
        // Check a Boolean so assertion diagnostics never echo cookie material.
        let expected = switchAccount ? "synthetic-session-b" : nil
        let unchanged = reloaded.cookie(named: "MUSIC_U") == expected
        #expect(unchanged)
    }

    @Test func renewalPreservesOfflineBindingAndDoesNotRollBackFromAnOlderReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-renewal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeferredAPIProtocol.self]
        let client = NeteaseClient(cookieDirectory: root, configuration: configuration)
        client.setCookies(["MUSIC_U": "synthetic-before"])
        let binding = try #require(client.authenticationFingerprint)
        let profile = try JSONDecoder().decode(UserProfile.self, from: Data("{\"userId\":1,\"nickname\":\"Fixture\"}".utf8))
        let snapshot = AccountSnapshotStorage(url: root.appendingPathComponent("account.json"))
        try snapshot.save(.init(authenticationFingerprint: binding, profile: profile, likedTrackIDs: [42], playlists: [], savedAt: Date()))
        let older = Task { try await client.eapi("/test-only") }
        for _ in 0..<200 where DeferredAPIProtocol.state.get("/eapi/test-only") == nil { try await Task.sleep(for: .milliseconds(5)) }
        let oldReply = try #require(DeferredAPIProtocol.state.get("/eapi/test-only"))
        let refresh = Task { try await client.eapi("/login/token/refresh") }
        for _ in 0..<200 where DeferredAPIProtocol.state.get("/eapi/login/token/refresh")?.request.url?.path != "/eapi/login/token/refresh" { try await Task.sleep(for: .milliseconds(5)) }
        let renewed = try #require(DeferredAPIProtocol.state.get("/eapi/login/token/refresh"))
        #expect(renewed.request.value(forHTTPHeaderField: "Cookie")?.contains("__coda_session_binding") == false)
        renewed.finish(token: "synthetic-renewed")
        _ = try await Self.awaitReply(refresh)
        #expect(client.authenticationFingerprint == binding)
        #expect(snapshot.load(fingerprint: client.authenticationFingerprint)?.likedTrackIDs == [42])
        oldReply.finish(token: "synthetic-before")
        _ = try await Self.awaitReply(older)
        let keptRenewedToken = client.cookie(named: "MUSIC_U") == "synthetic-renewed"
        #expect(keptRenewedToken)
        let reopened = NeteaseClient(cookieDirectory: root, configuration: configuration)
        #expect(reopened.authenticationFingerprint == binding)
        #expect(snapshot.load(fingerprint: reopened.authenticationFingerprint)?.profile.userId == 1)
        let afterRestart = Task { try await reopened.eapi("/test-only") }
        for _ in 0..<200 where DeferredAPIProtocol.state.get() == nil { try await Task.sleep(for: .milliseconds(5)) }
        let restartedRequest = try #require(DeferredAPIProtocol.state.get())
        #expect(restartedRequest.request.value(forHTTPHeaderField: "Cookie")?.contains("__coda_session_binding") == false)
        restartedRequest.finish(token: "synthetic-renewed")
        _ = try await Self.awaitReply(afterRestart)
        reopened.setCookies(["MUSIC_U": "different-login"])
        #expect(snapshot.load(fingerprint: reopened.authenticationFingerprint) == nil)
    }
}
