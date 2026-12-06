import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private final class OutboxTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

private final class OutboxMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func outboxJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

private func readRequestBody(_ req: URLRequest) -> Data {
    if let body = req.httpBody { return body }
    guard let stream = req.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        bytes.append(contentsOf: buffer.prefix(count))
    }
    return bytes
}

@Suite("MessageOutbox", .serialized)
@MainActor
struct MessageOutboxTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OutboxMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-outbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.outbox.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @Test("Outbox store externalizes attachments, cleans up on empty save, enforces 24h/7d windows and orphan GC")
    func outboxStoreLifecycleAndGC() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let att = OutgoingImageAttachment(id: "att-1", data: "aGVsbG8taW1hZ2U=", mimeType: "image/png", fileName: "shot.png")
        let quote = ChatMessage(
            id: "q-1",
            chatJid: "web:ws#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "quoted text",
            timestamp: "2026-12-06T00:00:00Z",
            isFromMe: true
        )

        let freshInFlight = PendingOutgoingMessage(
            id: "11111111-1111-1111-1111-111111111111",
            sessionKey: "web:ws#agent:s1",
            content: "in-flight before kill",
            attachments: [att],
            mode: .queue,
            timestamp: "2026-12-06T01:00:00Z",
            createdAt: now.addingTimeInterval(-60),
            isSending: true,
            quotedReply: quote,
            draftText: "in-flight before kill"
        )
        let expired25h = PendingOutgoingMessage(
            id: "22222222-2222-2222-2222-222222222222",
            sessionKey: "web:ws#agent:s1",
            content: "older than 24h",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-05T00:00:00Z",
            createdAt: now.addingTimeInterval(-(25 * 3600)),
            isSending: false
        )
        let pruned8d = PendingOutgoingMessage(
            id: "33333333-3333-3333-3333-333333333333",
            sessionKey: "web:ws#agent:s1",
            content: "older than 7d",
            attachments: [],
            mode: .queue,
            timestamp: "2026-11-28T00:00:00Z",
            createdAt: now.addingTimeInterval(-(8 * 24 * 3600)),
            isSending: false
        )

        HCMessageOutboxStore.saveSync([freshInFlight, expired25h, pruned8d], in: dir)

        // Drop an orphan file into attachments/ to verify GC removes it on load.
        let orphanURL = dir.appendingPathComponent("attachments/orphan.b64", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanURL)

        let restored = try HCMessageOutboxStore.load(in: dir, now: now)
        #expect(restored.count == 2)
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))

        let first = try #require(restored.first { $0.id == freshInFlight.id })
        #expect(!first.isSending)
        #expect(first.canAutoRetry)
        #expect(first.attachments == [att])
        #expect(first.quotedReply?.id == "q-1")
        #expect(first.draftText == "in-flight before kill")

        let second = try #require(restored.first { $0.id == expired25h.id })
        #expect(!second.canAutoRetry)

        // Clearing all pending entries removes outbox.json and attachments/ completely (0-byte steady state).
        HCMessageOutboxStore.saveSync([], in: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("outbox.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("attachments").path))
    }

    @Test("App restart replays persisted clientMessageId without duplicate execution and clears restored draft")
    func restartReplaysClientMessageIdAndHandlesDeduplicatedAck() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            OutboxMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let keychain = OutboxTestCredentialStore(creds)
        let lock = NSLock()
        nonisolated(unsafe) var sentClientIds: [String] = []
        nonisolated(unsafe) var failMessages = true

        OutboxMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { lock.withLock { sentClientIds.append(cid) } }
                }
                if lock.withLock({ failMessages }) {
                    throw URLError(.notConnectedToInternet)
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-msg-1","timestamp":"2026-12-06T10:00:00Z","disposition":"started","runId":"old-run-1","deduplicated":true}"#
                )
            case "/api/groups/web:ios/messages":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"srv-msg-1","chat_jid":"web:ios#agent:s1","sender":"u1","sender_name":"alice","content":"跨重启不重复","timestamp":"2026-12-06T10:00:00Z","is_from_me":false}],"hasMore":false}"#
                )
            case "/api/follow-ups":
                return outboxJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        // 1. Process 1 sends message while offline -> persisted to disk with its clientMessageId.
        let store1 = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store1.restoreSavedSessionNow()
        store1.selectedWorkspaceJid = "web:ios"
        store1.selectedSessionId = "s1"
        store1.composerText = "跨重启不重复"
        let firstSent = await store1.sendCurrentDraft()
        #expect(!firstSent)
        let originalPending = try #require(store1.pendingOutgoing.values.first)
        let originalId = originalPending.id
        #expect(lock.withLock { sentClientIds } == [originalId])

        // 2. Simulate process restart: brand-new AppStore with same keychain/defaults/outboxRoot.
        // Server is now reachable and responds with `deduplicated: true`.
        lock.withLock { failMessages = false }
        let store2 = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store2.restoreSavedSessionNow()
        for task in store2.sharedData.outboxDrainTasks.values { await task.value }

        // 3. Same clientMessageId was replayed; outbox & draft are cleared; no stuck streaming spinner.
        let recorded = lock.withLock { sentClientIds }
        #expect(recorded.count == 2)
        #expect(recorded[0] == originalId)
        #expect(recorded[1] == originalId)
        #expect(store2.pendingOutgoing.isEmpty)
        #expect(store2.composerText.isEmpty)
        #expect(store2.activeRunIdBySessionKey[SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")] == nil)
        #expect(try HCMessageOutboxStore.load(in: store2.outboxDirectory).isEmpty)
    }

    @Test("Weak network triggers automatic backoff retry reusing clientMessageId and drains on network restore")
    func weakNetworkBackoffAndNetworkRestoredDrain() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            OutboxMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let lock = NSLock()
        nonisolated(unsafe) var clientIds: [String] = []
        nonisolated(unsafe) var attempts = 0

        OutboxMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { lock.withLock { clientIds.append(cid) } }
                }
                let current = lock.withLock {
                    attempts += 1
                    return attempts
                }
                if current <= 2 {
                    return outboxJSONResponse(url: req.url!, status: 503, body: #"{"error":"service unavailable"}"#)
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-msg-2","timestamp":"2026-12-06T10:05:00Z","disposition":"started","runId":"run-2"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [.milliseconds(20), .milliseconds(40)],
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        store.composerText = "弱网自动重发"

        let initialResult = await store.sendCurrentDraft()
        #expect(!initialResult)
        let pendingId = try #require(store.pendingOutgoing.values.first?.id)
        #expect(store.pendingOutgoing[pendingId]?.isWaitingAutoRetry == true)

        // Wait for the fast backoff retries (20ms + 40ms) to complete.
        for _ in 0..<40 {
            if store.pendingOutgoing.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(store.pendingOutgoing.isEmpty)
        let ids = lock.withLock { clientIds }
        #expect(ids.count == 3)
        #expect(Set(ids) == [pendingId])
    }

    @Test("Per-session FIFO ordering blocks later messages behind a 4xx permanent failure until discarded")
    func perSessionFIFOOrderingAndPermanentFailure() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            OutboxMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let lock = NSLock()
        nonisolated(unsafe) var deliveredContents: [String] = []

        OutboxMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                let content = (try? JSONDecoder().decode(HCJSON.self, from: body)["content"].string) ?? ""
                if content == "first-bad" {
                    return outboxJSONResponse(url: req.url!, status: 400, body: #"{"error":"invalid message"}"#)
                }
                lock.withLock { deliveredContents.append(content) }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-second","timestamp":"2026-12-06T10:10:00Z","disposition":"started"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [.milliseconds(20)],
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()

        let now = Date()
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")
        let m1 = PendingOutgoingMessage(
            id: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            sessionKey: key,
            content: "first-bad",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:09:00Z",
            createdAt: now.addingTimeInterval(-10),
            isSending: false
        )
        let m2 = PendingOutgoingMessage(
            id: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
            sessionKey: key,
            content: "second-ok",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:09:05Z",
            createdAt: now.addingTimeInterval(-5),
            isSending: false
        )
        store.pendingOutgoing = [m1.id: m1, m2.id: m2]
        store.persistPendingOutbox()

        await store.drainPendingOutbox(resetRetryBudget: true)

        // m1 failed with 400 -> non-retryable, and m2 MUST NOT jump ahead of m1.
        #expect(store.pendingOutgoing[m1.id]?.canAutoRetry == false)
        #expect(store.pendingOutgoing[m2.id] != nil)
        #expect(lock.withLock { deliveredContents }.isEmpty)

        // Discarding m1 unblocks m2 and delivers it automatically.
        store.discardPendingMessage(m1.id)
        for _ in 0..<40 {
            if store.pendingOutgoing.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.pendingOutgoing.isEmpty)
        #expect(lock.withLock { deliveredContents } == ["second-ok"])
    }

    @Test("Sign-out clears on-disk outbox while non-destructive identity switch preserves per-account outbox")
    func accountIsolationAndSignOutCleanup() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://a.example.com"
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        let dirA = try #require(store.outboxDirectory)
        let pendingA = PendingOutgoingMessage(
            id: "cccccccc-cccc-cccc-cccc-cccccccccccc",
            sessionKey: "web:ios#agent:s1",
            content: "server A message",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:15:00Z",
            isSending: false
        )
        store.pendingOutgoing = [pendingA.id: pendingA]
        store.persistPendingOutbox()
        #expect(try HCMessageOutboxStore.load(in: dirA).count == 1)

        // Non-destructive identity retirement (e.g. server switch) hides in-memory state but keeps disk outbox.
        _ = store.retireIdentity(clearCredentials: false, revokeSession: false)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(try HCMessageOutboxStore.load(in: dirA).count == 1)

        // Switching to Server B sees no messages from Server A.
        store.serverURLString = "https://b.example.com"
        store.activateIdentity(serverURL: "https://b.example.com", username: "bob")
        store.loadPersistedOutbox()
        #expect(store.pendingOutgoing.isEmpty)

        // Switching back to Server A restores its outbox; explicit sign-out wipes it from disk.
        store.serverURLString = "https://a.example.com"
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        store.loadPersistedOutbox()
        #expect(store.pendingOutgoing[pendingA.id]?.content == "server A message")

        await store.signOut()
        #expect(store.pendingOutgoing.isEmpty)
        #expect(try HCMessageOutboxStore.load(in: dirA).isEmpty)
    }

    @Test("Manual resend of restored draft after restart reuses persisted clientMessageId; >24h entries never auto-replay")
    func manualResendAfterRestartAnd24hAutoReplayGuard() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            OutboxMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let lock = NSLock()
        nonisolated(unsafe) var sentIds: [String] = []

        OutboxMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { lock.withLock { sentIds.append(cid) } }
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-manual-1","timestamp":"2026-12-06T11:00:00Z","disposition":"started"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()

        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")
        let expiredId = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        let expired = PendingOutgoingMessage(
            id: expiredId,
            sessionKey: key,
            content: "too old to auto-replay",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-05T00:00:00Z",
            createdAt: Date().addingTimeInterval(-(25 * 3600)),
            isSending: false
        )
        HCMessageOutboxStore.saveSync([expired], in: store.outboxDirectory)
        store.loadPersistedOutbox()
        await store.drainPendingOutbox(resetRetryBudget: true)

        // >24h entry must NOT be auto-replayed silently.
        #expect(lock.withLock { sentIds }.isEmpty)
        #expect(store.pendingOutgoing[expiredId]?.canAutoRetry == false)

        // Now test fresh persisted entry where user taps Send manually on the restored draft text.
        let freshId = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        let fresh = PendingOutgoingMessage(
            id: freshId,
            sessionKey: key,
            content: "手动重发草稿",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:59:00Z",
            createdAt: Date().addingTimeInterval(-30),
            isSending: true,
            draftText: "手动重发草稿"
        )
        HCMessageOutboxStore.saveSync([fresh], in: store.outboxDirectory)
        store.loadPersistedOutbox()
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        store.composerText = "手动重发草稿"

        let ok = await store.sendCurrentDraft()
        #expect(ok)
        #expect(lock.withLock { sentIds } == [freshId])
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.composerText.isEmpty)
    }

    private func withStore(
        delays: [Duration] = [],
        _ test: (AppStore, URL) async throws -> Void
    ) async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let root = try makeTempDir()
        let url = try #require(URL(string: "https://outbox.example.com"))
        let creds = ServerCredentials(serverURL: url.absoluteString, username: "alice", sessionToken: "tok.sig")
        let store = AppStore(keychain: OutboxTestCredentialStore(creds), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(),
                             stateCacheDirectory: root, outboxRetryDelays: delays,
                             autoRestore: false, enableWebSocket: false)
        defer {
            store.cancelAllOutboxTasks()
            OutboxMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: creds.username)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: creds.sessionToken, session: store.urlSession)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        try await test(store, #require(store.outboxDirectory))
    }

    private func item(_ id: String, created: Date = Date(), session: String = "s1") -> PendingOutgoingMessage {
        PendingOutgoingMessage(id: id, sessionKey: SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: session),
                               content: id, attachments: [], mode: .queue,
                               timestamp: ISO8601DateFormatter().string(from: created), createdAt: created, isSending: false)
    }

    @Test("Composer and manual retry cannot bypass a backing-off head")
    func liveFIFO() async throws {
        try await withStore(delays: [.seconds(60)]) { store, dir in
            let lock = NSLock()
            nonisolated(unsafe) var sent: [String] = []
            OutboxMockURLProtocol.handler = { req in
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                let count = lock.withLock { sent.append(text); return sent.count }
                return outboxJSONResponse(url: req.url!, status: count == 1 ? 503 : 200,
                                          body: #"{"success":true,"disposition":"sent"}"#)
            }
            store.composerText = "A"
            #expect(await store.sendCurrentDraft() == false)
            let head = try #require(store.pendingOutgoing.values.first)
            store.composerText = "B"
            await store.sendCurrentDraft()
            #expect(lock.withLock { sent } == ["A"])
            #expect(try HCMessageOutboxStore.load(in: dir).count == 2)
            let tail = try #require(store.pendingOutgoing.values.first { $0.content == "B" })
            await store.retryPendingMessage(tail.id)
            #expect(lock.withLock { sent } == ["A"])
            #expect(store.sharedData.outboxRetryTasks[head.sessionKey] != nil)
            await store.retryPendingMessage(head.id)
            #expect(lock.withLock { sent } == ["A", "A", "B"])
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Attachment or manifest write failure stops POST and preserves the composer", arguments: ["attachments", "outbox.json"])
    func diskFailure(_ obstacle: String) async throws {
        try await withStore { store, dir in
            OutboxMockURLProtocol.handler = { req in
                if req.url?.path == "/api/messages" { Issue.record("Sent without durable storage") }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let path = dir.appendingPathComponent(obstacle)
            if obstacle == "attachments" {
                try Data().write(to: path)
            } else {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            store.composerText = "keep"
            store.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            #expect(await store.sendCurrentDraft() == false)
            #expect(store.composerText == "keep")
            #expect(store.composerAttachments.count == 1)
            #expect(store.chatError != nil)
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Failed manifest replacement keeps the previous attachment files")
    func failedManifestGC() async throws {
        try await withStore { _, dir in
            let files = dir.appendingPathComponent("attachments")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let old = files.appendingPathComponent("old.b64")
            try Data("aA==".utf8).write(to: old)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            HCMessageOutboxStore.saveSync([item("new")], in: dir)
            #expect(FileManager.default.fileExists(atPath: old.path))
        }
    }

    @Test("Same-second messages keep arrival order across restart")
    func sameSecond() async throws {
        try await withStore { store, dir in
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 2)
            let first = item("z", created: start.addingTimeInterval(0.1))
            let second = item("a", created: start.addingTimeInterval(0.9))
            HCMessageOutboxStore.saveSync([second, first], in: dir)
            store.loadPersistedOutbox()
            let restored = try #require(store.pendingOutgoing[first.id])
            #expect(restored.createdAt == first.createdAt)
            #expect(restored.createdAt < (store.pendingOutgoing[second.id]?.createdAt ?? .distantPast))
        }
    }

    @Test("Entry 51 is rejected without eviction or sending")
    func capacity() async throws {
        try await withStore { store, dir in
            OutboxMockURLProtocol.handler = { req in
                if req.url?.path == "/api/messages" { Issue.record("Sent past capacity") }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            for index in 0..<50 {
                let message = item(String(index), session: "other")
                store.pendingOutgoing[message.id] = message
            }
            store.persistPendingOutbox()
            store.composerText = "51"
            #expect(await store.sendCurrentDraft() == false)
            #expect(store.chatError != nil)
            #expect(store.composerText == "51")
            #expect(store.pendingOutgoing.count == 50)
            let saved = try HCMessageOutboxStore.load(in: dir)
            #expect(Set(saved.map(\.id)) == Set(store.pendingOutgoing.keys))
        }
    }

    @Test("Automatic replay leaves another conversation's recording active")
    func automaticVoice() async throws {
        try await withStore { store, _ in
            OutboxMockURLProtocol.handler = { req in
                outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            store.voiceDictation.state = .recording
            store.pendingOutgoing["a"] = item("a", session: "other")
            await store.drainPendingOutbox()
            #expect(store.pendingOutgoing.isEmpty)
            #expect(store.voiceDictation.state == .recording)
        }
    }

    @Test("A 401 on send retires the account and clears attachments")
    func unauthorizedSend() async throws {
        try await withStore { store, dir in
            OutboxMockURLProtocol.handler = { req in
                outboxJSONResponse(url: req.url!, status: 401, body: "{}")
            }
            store.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            #expect(await store.sendCurrentDraft() == false)
            await store.identityCleanupTask?.value
            #expect(store.connectionState == .signedOut)
            #expect(store.keychain.load() == nil)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test("A second session can expire while the first request is pending")
    func expiresDuringDrain() async throws {
        try await withStore { store, _ in
            let first = item("first")
            let start = Date()
            let nearExpiry = item("second", created: start.addingTimeInterval(-86399), session: "s2")
            store.pendingOutgoing = [first.id: first, nearExpiry.id: nearExpiry]
            OutboxMockURLProtocol.handler = { req in
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                #expect(text == "first")
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            await store.drainPendingOutbox(now: {
                store.pendingOutgoing[first.id] == nil ? start.addingTimeInterval(2) : start
            })
            #expect(store.pendingOutgoing[nearExpiry.id]?.canAutoRetry == false)
        }
    }

    @Test("Recovered ACK preserves newer drafts from another window")
    func multiWindowAck() async throws {
        try await withStore { store, _ in
            store.composerText = "sent"
            var message = item("sent")
            message.draftText = "sent"
            store.pendingOutgoing[message.id] = message
            let stale = store.makeWindowStore()
            store.selectedSessionId = "other"
            store.composerText = "new"
            let key = try #require(store.activeSessionKey)
            store.acknowledgePendingMessage(message.id)
            #expect(AppStore.loadLocalDrafts(from: store.userDefaults)[store.draftKey(key)]?.text == "new")
            #expect(stale.draftsBySessionKey[store.draftKey(message.sessionKey)] == nil)
        }
    }

    @Test("Edit recovers image-only and captioned quotes without duplicating attachments", arguments: ["", "caption"])
    func editAfterRestart(_ text: String) async throws {
        try await withStore { store, dir in
            let key = try #require(store.activeSessionKey)
            let quote = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "ref",
                                    timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
            let photo = OutgoingImageAttachment(data: "aA==")
            let pending = PendingOutgoingMessage(id: "p", sessionKey: key, content: "quoted", attachments: [photo],
                                                 mode: .queue, timestamp: quote.timestamp, isSending: false,
                                                 quotedReply: quote, draftText: text)
            HCMessageOutboxStore.saveSync([pending], in: dir)
            store.loadPersistedOutbox()
            store.composerText = text
            store.editPendingMessage(pending.id)
            #expect(store.composerText == text)
            #expect(store.composerAttachments == [photo])
            #expect(store.replyingToMessage?.id == quote.id)
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Restored quoted photo and steer reuse the exact original body")
    func restoredRequest() async throws {
        try await withStore { store, _ in
            let key = try #require(store.activeSessionKey)
            let lock = NSLock()
            nonisolated(unsafe) var bodies: [HCJSON] = []
            OutboxMockURLProtocol.handler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: #"{"messages":[],"items":[]}"#)
                }
                let json = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))
                let count = lock.withLock { bodies.append(json); return bodies.count }
                return outboxJSONResponse(url: req.url!, status: count == 1 ? 400 : 200, body: #"{"success":true}"#)
            }
            store.composerText = "caption"
            store.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            store.replyingToMessage = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "ref",
                                                 timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
            #expect(await store.sendCurrentDraft(mode: .steer) == false)
            let next = AppStore(keychain: store.keychain, userDefaults: store.userDefaults,
                                cloudStore: InMemoryKeyValueCloudStore(), urlSession: store.urlSession,
                                stateCacheDirectory: store.stateCacheRootDirectory, autoRestore: false, enableWebSocket: false)
            next.activateIdentity(serverURL: store.serverURLString, username: "alice")
            next.apiClient = store.apiClient
            next.connectionState = .connected(demo: false)
            next.loadPersistedOutbox()
            await next.selectSession(workspaceJid: "web:ios", sessionId: "s1")
            #expect(next.composerAttachments == store.composerAttachments)
            #expect(next.replyingToMessage?.id == "q")
            let scene = next.makeWindowStore()
            await scene.selectSession(workspaceJid: "web:ios", sessionId: "s1")
            #expect(scene.composerAttachments == store.composerAttachments)
            #expect(scene.replyingToMessage?.id == "q")
            #expect(await scene.sendCurrentDraft())
            let sent = lock.withLock { bodies }
            #expect(sent.count == 2)
            #expect(sent.first == sent.last)
            #expect(next.pendingOutgoing.isEmpty)
        }
    }

    @Test("Scene sending state tracks a replay started and finished by the owner")
    func sceneSendingState() async throws {
        try await withStore { store, _ in
            let scene = store.makeWindowStore()
            let key = try #require(store.activeSessionKey)
            store.sendingSessionKeys.insert(key)
            await scene.selectSession(workspaceJid: "web:ios", sessionId: "s1")
            #expect(scene.isSending)
            store.sendingSessionKeys.remove(key)
            #expect(!scene.isSending)
        }
    }

    @Test("Late echo and discard advance only their own queue", arguments: [true, false])
    func advanceQueue(_ echo: Bool) async throws {
        try await withStore(delays: [.seconds(60)]) { store, _ in
            let lock = NSLock()
            nonisolated(unsafe) var sent: [String] = []
            OutboxMockURLProtocol.handler = { req in
                guard req.url?.path == "/api/messages" else { return outboxJSONResponse(url: req.url!, body: "{}") }
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                lock.withLock { sent.append(text) }
                return outboxJSONResponse(url: req.url!, status: text == "B" ? 200 : 503, body: #"{"success":true}"#)
            }
            await store.sendCurrentDraft(overrideText: "A")
            let head = try #require(store.pendingOutgoing.values.first)
            await store.sendCurrentDraft(overrideText: "B")
            store.selectedSessionId = "s2"
            await store.sendCurrentDraft(overrideText: "C")
            if echo {
                store.reconcilePendingEcho(ChatMessage(id: "srv", chatJid: head.sessionKey, sender: "alice",
                    senderName: "Alice", content: "A", timestamp: head.timestamp, isFromMe: false, clientMessageId: head.id))
            } else {
                store.discardPendingMessage(head.id)
            }
            for _ in 0..<50 {
                if store.pendingOutgoing.count == 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            for task in store.sharedData.outboxDrainTasks.values { await task.value }
            #expect(lock.withLock { sent } == ["A", "C", "B"])
            #expect(store.pendingOutgoing.values.map(\.content) == ["C"])
            #expect(store.sharedData.outboxRetryTasks[head.sessionKey] == nil)
        }
    }

    @Test("Unreadable attachments preserve the manifest and prevent overwriting or partial replay")
    func temporarilyUnavailablePhoto() async throws {
        try await withStore { store, dir in
            let photo = OutgoingImageAttachment(data: "aA==")
            let pending = PendingOutgoingMessage(id: "p", sessionKey: "web:ios#agent:s1", content: "photo",
                attachments: [photo], mode: .queue, timestamp: "2026-12-06T00:00:00Z", isSending: false)
            HCMessageOutboxStore.saveSync([pending], in: dir)
            let files = dir.appendingPathComponent("attachments")
            let saved = dir.appendingPathComponent("temporarily-unavailable")
            try FileManager.default.moveItem(at: files, to: saved)
            store.loadPersistedOutbox()
            #expect(store.chatError != nil)
            #expect(store.pendingOutgoing.isEmpty)
            store.composerText = "new"
            #expect(await store.sendCurrentDraft() == false)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("outbox.json").path))
            try FileManager.default.moveItem(at: saved, to: files)
            store.loadPersistedOutbox()
            #expect(store.pendingOutgoing["p"]?.attachments == [photo])
        }
    }

    @Test("A reset pauses replay durably before the server can clear history")
    func resetWhilePending() async throws {
        try await withStore { store, dir in
            let pending = item("before-reset")
            store.pendingOutgoing[pending.id] = pending
            store.persistPendingOutbox()
            OutboxMockURLProtocol.handler = { req in
                let snapshot = try HCMessageOutboxStore.load(in: dir)
                #expect(snapshot.first?.canAutoRetry == false)
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            await store.clearActiveHistory()
            #expect(store.pendingOutgoing.isEmpty)
            let saved = try HCMessageOutboxStore.load(in: dir)
            #expect(saved.isEmpty)
        }
    }

    @Test("An automatic replay returns to the outbox after a timeout for a new deadline check")
    func retryDeadline() async throws {
        try await withStore { store, _ in
            let pending = item("deadline")
            store.pendingOutgoing[pending.id] = pending
            let lock = NSLock()
            nonisolated(unsafe) var attempts = 0
            OutboxMockURLProtocol.handler = { req in
                if req.url?.path == "/api/messages" { lock.withLock { attempts += 1 } }
                throw URLError(.timedOut)
            }
            await store.drainPendingOutbox()
            #expect(lock.withLock { attempts } == 1)
        }
    }
}
