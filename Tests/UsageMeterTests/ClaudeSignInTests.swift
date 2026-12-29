import Foundation
import XCTest
@testable import UsageMeterCore

/// Every test uses a temporary home, a stubbed network and a fake keychain, so
/// none can touch the real login.
final class ClaudeSignInTests: XCTestCase {
    private var home: URL!
    private let now = Date()

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("signin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        StubProtocol.reset()
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func login(access: String = "old", refresh: String? = "r-\(UUID().uuidString)",
                       expiresIn: TimeInterval = -60, refreshExpiresIn: TimeInterval = 86400) -> Data {
        var oauth: [String: Any] = [
            "accessToken": access,
            "expiresAt": Int(now.addingTimeInterval(expiresIn).timeIntervalSince1970 * 1000),
            "refreshTokenExpiresAt": Int(now.addingTimeInterval(refreshExpiresIn).timeIntervalSince1970 * 1000),
            "scopes": ["user:profile", "user:mcp_servers"]
        ]
        oauth["refreshToken"] = refresh
        return try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth, "other": "kept"])
    }

    private var loginFile: URL { home.appendingPathComponent(".claude/.credentials.json") }

    private func reader(keychain: @escaping @Sendable () -> CredentialLookup<Data> = { .notFound }) -> ClaudeAPIUsageReader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return ClaudeAPIUsageReader(session: URLSession(configuration: configuration), timeout: 2, keychainLookup: keychain)
    }

    private func writeCachedUsage() throws {
        let url = home.appendingPathComponent("Library/Caches/UsageMeter/claude-usage.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(StubProtocol.usage.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: url.path)
    }

    func testNoStoredLoginNeedsSignInButStillShowsLastKnownUsage() throws {
        try writeCachedUsage()
        let result = reader().readUsage(home: home, now: now)
        XCTAssertTrue(result.signInNeeded)
        XCTAssertEqual(result.usage?.shortWindow.isStale, true)
        XCTAssertEqual(StubProtocol.requests.count, 0)
    }

    func testUnreadableKeychainIsNotReportedAsSignedOut() {
        let result = reader(keychain: { .unreadable }).readUsage(home: home, now: now)
        XCTAssertFalse(result.signInNeeded)
        XCTAssertEqual(result.failureReason, .credentialsUnreadable)
    }

    func testRejectedRenewalAndTokenNeedsSignInAndIsNotRetried() throws {
        try login().write(to: loginFile)
        StubProtocol.token = (400, #"{"error":"invalid_grant"}"#)
        StubProtocol.usageResponse = (401, "{}")
        XCTAssertTrue(reader().readUsage(home: home, now: now).signInNeeded)
        XCTAssertTrue(reader().readUsage(home: home, now: now).signInNeeded)
        XCTAssertEqual(StubProtocol.requests.filter { $0.path.hasSuffix("/token") }.count, 1)
        XCTAssertEqual(reader().localSignIn(home: home, now: now), .needed)
    }

    func testServerTroubleIsNotReportedAsSignedOut() throws {
        for status in [400, 403, 429, 500, 502] {
            StubProtocol.reset()
            try? FileManager.default.removeItem(at: home.appendingPathComponent("Library"))
            try login().write(to: loginFile)
            StubProtocol.token = (status, "<html>")
            StubProtocol.usageResponse = (401, "{}")
            XCTAssertFalse(reader().readUsage(home: home, now: now).signInNeeded, "HTTP \(status)")
        }
    }

    func testRenewalKeepsScopesAndOtherDataAndReleasesLock() throws {
        try login().write(to: loginFile)
        let result = reader().readUsage(home: home, now: now)
        XCTAssertFalse(result.signInNeeded)
        XCTAssertNotNil(result.usage)
        let request = try XCTUnwrap(StubProtocol.requests.first { $0.path.hasSuffix("/token") })
        XCTAssertEqual(request.body["scope"] as? String, "user:profile user:mcp_servers")

        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: loginFile)) as? [String: Any])
        let oauth = try XCTUnwrap(saved["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["accessToken"] as? String, "new")
        XCTAssertEqual(oauth["refreshToken"] as? String, "new-refresh")
        XCTAssertEqual(saved["other"] as? String, "kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/.oauth_refresh.lock").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/.claude.lock"))
    }

    func testDoesNotRenewWhileClaudeCodeHoldsEitherLock() throws {
        for lock in [".claude/.oauth_refresh.lock", ".claude.lock"] {
            StubProtocol.reset()
            StubProtocol.usageResponse = (401, "{}")
            try login().write(to: loginFile)
            let url = home.appendingPathComponent(lock)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertFalse(reader().readUsage(home: home, now: now).signInNeeded)
            XCTAssertFalse(StubProtocol.requests.contains { $0.path.hasSuffix("/token") })
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "someone else's lock was removed")
            try FileManager.default.removeItem(at: url)
        }
    }

    func testAbandonedLockIsTakenOver() throws {
        let url = home.appendingPathComponent(".claude/.oauth_refresh.lock")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: url.path)
        let lock = try XCTUnwrap(ClaudeRefreshLock.acquire(home: home))
        XCTAssertNil(ClaudeRefreshLock.acquire(home: home))
        lock.release()
        XCTAssertNotNil(ClaudeRefreshLock.acquire(home: home))
    }

    func testUsesLoginRenewedByClaudeCodeInTheMeantime() throws {
        let reads = Counter()
        let stale = login(access: "old"), renewed = login(access: "theirs", expiresIn: 3600)
        let result = reader(keychain: { .found(reads.next() == 1 ? stale : renewed) }).readUsage(home: home, now: now)
        XCTAssertNotNil(result.usage)
        XCTAssertFalse(StubProtocol.requests.contains { $0.path.hasSuffix("/token") })
    }

    func testOldLoginFileDoesNotHideCurrentKeychainLogin() throws {
        try login(access: "old-file", refresh: nil).write(to: loginFile)
        let current = login(access: "current", expiresIn: 3600)
        let subject = reader(keychain: { .found(current) })
        XCTAssertEqual(subject.localSignIn(home: home, now: now), .ok)
        XCTAssertFalse(subject.readUsage(home: home, now: now).signInNeeded)
    }

    func testLocalSignInWithoutNetwork() {
        let lapsed = login(), over = login(refreshExpiresIn: -1)
        XCTAssertEqual(reader(keychain: { .found(lapsed) }).localSignIn(home: home, now: now), .needsCheck)
        XCTAssertEqual(reader(keychain: { .found(over) }).localSignIn(home: home, now: now), .needed)
        XCTAssertEqual(reader().localSignIn(home: home, now: now), .needed)
        XCTAssertEqual(reader(keychain: { .unreadable }).localSignIn(home: home, now: now), .ok)
    }

    func testSignInSessionOutcomes() throws {
        func run(_ script: String, timeout: TimeInterval = 5, cancel: Bool = false) throws -> ClaudeSignInSession.Outcome? {
            let done = expectation(description: script)
            let box = Box()
            let session = ClaudeSignInSession()
            try session.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: timeout) {
                box.value = $0
                done.fulfill()
            }
            if cancel { session.cancel() }
            wait(for: [done], timeout: 8)
            return box.value
        }
        XCTAssertEqual(try run("exit 0"), .signedIn)
        XCTAssertEqual(try run("exit 1"), .failed)
        XCTAssertEqual(try run("exec sleep 20", cancel: true), .cancelled)
        XCTAssertEqual(try run("exec sleep 20", timeout: 0.2), .timedOut)
        // stdin must stay open, or the CLI's "paste code" prompt could end it.
        XCTAssertEqual(try run("read line", timeout: 0.5), .timedOut)
    }
}

private final class Box: @unchecked Sendable { var value: ClaudeSignInSession.Outcome? }

private final class Counter: @unchecked Sendable {
    private var count = 0
    func next() -> Int { count += 1; return count }
}

private final class StubProtocol: URLProtocol {
    static let usage = #"{"five_hour":{"utilization":12,"resets_at":null},"seven_day":{"utilization":34,"resets_at":null}}"#
    nonisolated(unsafe) static var usageResponse = (200, usage)
    nonisolated(unsafe) static var token = (200, "")
    nonisolated(unsafe) static var requests: [(path: String, body: [String: Any])] = []

    static func reset() {
        usageResponse = (200, usage)
        token = (200, #"{"access_token":"new","refresh_token":"new-refresh","expires_in":28800}"#)
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        var data = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        Self.requests.append((url.path, body))
        let (status, text) = url.path.hasSuffix("/token") ? Self.token : Self.usageResponse
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
