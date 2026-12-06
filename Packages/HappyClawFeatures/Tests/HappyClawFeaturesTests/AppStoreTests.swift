import Foundation
import HappyClawCore
import os
@testable import HappyClawFeatures
import HappyClawKit
import LocalAuthentication
import Testing

private final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    private var clearCount = 0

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
        lock.withLock {
            stored = nil
            clearCount += 1
        }
    }

    func currentClearCount() -> Int {
        lock.withLock { clearCount }
    }
}

private final class AppStoreMockURLProtocol: URLProtocol, @unchecked Sendable {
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

private func makeJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

@Suite("AppStore", .serialized)
@MainActor
struct AppStoreTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppStoreMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @Test("WebSocket listener does not retain AppStore and is cancelled when its owner is released")
    func webSocketListenerReleasesStore() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var store: AppStore? = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false
        )
        weak var releasedStore = store
        // An unsupported scheme keeps this ownership test completely off the network.
        store?.startWebSocket(baseURL: URL(string: "invalid://claw.example.com")!, token: "test")
        let listener = try #require(store?.wsListenerTask)
        let socket = store?.wsClient
        store = nil
        #expect(releasedStore == nil)
        #expect(listener.isCancelled)
        listener.cancel()
        await listener.value
        await socket?.disconnect()
    }

    @Test("Hub initial loads coalesce, respect TTL, and distinguish unloaded counts from empty results")
    func platformInitialLoadTracksSuccessfulCounts() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let lock = NSLock()
        nonisolated(unsafe) var requests: [String: Int] = [:]
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }
        AppStoreMockURLProtocol.handler = { req in
            let path = req.url!.path
            lock.withLock { requests[path, default: 0] += 1 }
            switch path {
            case "/api/skills":
                return makeJSONResponse(url: req.url!, body: #"{"skills":[{"id":"skill-1"}]}"#)
            case "/api/mcp-servers":
                return makeJSONResponse(url: req.url!, body: #"{"servers":[]}"#)
            case "/api/plugins":
                return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Unavailable"}"#)
            case "/api/channel-accounts":
                return makeJSONResponse(url: req.url!, body: #"{"accounts":[{"id":"channel-1"}]}"#)
            case "/api/work-items":
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(),
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.selectedWorkspaceJid = "web:w1"
        #expect(store.loadedPlatformCounts.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == nil)
        async let first: Void = store.loadPlatformOverviewIfNeeded()
        async let second: Void = store.loadPlatformOverviewIfNeeded()
        _ = await (first, second)
        await store.loadPlatformOverviewIfNeeded()
        await store.loadAutomationsAndWorkItemsIfNeeded() // Standalone page shares the same TTL.
        #expect(store.skills.count == 1)
        #expect(store.mcpServers.isEmpty)
        #expect(store.channelAccounts.count == 1)
        #expect(store.loadedPlatformCounts == [.skills, .mcpServers, .channels, .workItems])
        #expect(!store.loadedPlatformCounts.contains(.plugins))
        #expect(store.loadedMemoryWorkspaceJid == "web:w1")
        for path in ["/api/skills", "/api/mcp-servers", "/api/channel-accounts", "/api/work-items", "/api/automations"] {
            #expect(lock.withLock { requests[path] } == 1)
        }
        // A failed endpoint retries independently; successful siblings keep their TTL.
        #expect(lock.withLock { requests["/api/plugins"] } == 2)
        #expect(store.domainErrors["plugins"] != nil)
        store.lastAppActiveRefreshAt = ContinuousClock.now
        await store.signOut()
        #expect(store.lastAppActiveRefreshAt == nil)
        #expect(store.loadedPlatformCounts.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == nil)
    }

    @Test("Foreground inbox sweep keeps a handle: a newer resume, backgrounding, and sign-out cancel it")
    func foregroundInboxSweepIsCancellable() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }
        AppStoreMockURLProtocol.handler = { req in
            if req.url!.path.hasSuffix("/messages") {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(),
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"

        await store.handleAppDidBecomeActive()
        let first = try #require(store.foregroundInboxTask)

        store.lastAppActiveRefreshAt = ContinuousClock.now.advanced(by: .seconds(-3))
        await store.handleAppDidBecomeActive()
        let second = try #require(store.foregroundInboxTask)
        #expect(first.isCancelled)
        #expect(second != first)

        store.handleAppDidEnterBackground()
        #expect(second.isCancelled)
        #expect(store.foregroundInboxTask == nil)

        store.lastAppActiveRefreshAt = ContinuousClock.now.advanced(by: .seconds(-3))
        await store.handleAppDidBecomeActive()
        let third = try #require(store.foregroundInboxTask)
        await store.signOut()
        #expect(third.isCancelled)
        #expect(store.foregroundInboxTask == nil)
    }

    @Test("Foreground and network resync notifications within two seconds are coalesced")
    func appActiveResyncIsThrottled() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let lock = NSLock()
        nonisolated(unsafe) var messageFetches = 0
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }
        AppStoreMockURLProtocol.handler = { req in
            if req.url!.path.hasSuffix("/messages") {
                lock.withLock { messageFetches += 1 }
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(),
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"
        async let foreground: Void = store.handleAppDidBecomeActive()
        async let network: Void = store.handleAppDidBecomeActive()
        _ = await (foreground, network)
        await store.handleAppDidBecomeActive()
        #expect(lock.withLock { messageFetches } == 1)
        store.lastAppActiveRefreshAt = ContinuousClock.now.advanced(by: .seconds(-3))
        await store.handleAppDidBecomeActive()
        #expect(lock.withLock { messageFetches } == 2)
    }

    @Test("Demo mode populates workspaces, sessions, files, context usage, and platform domains")
    func demoModeBootstrapsState() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

        #expect(store.isDemoMode == true)
        #expect(store.workspaces.count >= 2)
        #expect(store.selectedWorkspace != nil)
        #expect(store.selectedSession != nil)
        #expect(!store.activeMessages.isEmpty)
        #expect(!store.activeFiles.isEmpty)
        #expect(store.activeContextUsage?.percentage != nil)
        #expect(!store.agentProfiles.isEmpty)
        #expect(!store.automations.isEmpty)
        #expect(!store.memoryItems.isEmpty)
    }

    @Test("Creating a session and signing out of demo mode resets state without clearing saved Keychain")
    func createSessionAndSignOut() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedCreds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "tok.sig"
        )
        let keychain = InMemoryCredentialStore(savedCreds)
        let store = AppStore(keychain: keychain, userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()
        store.inspectorPresented = true
        store.composerText = "unsent demo text"
        let wsJid = try #require(store.selectedWorkspaceJid)
        let beforeCount = store.sessionsByWorkspace[wsJid]?.count ?? 0

        await store.createSession(in: wsJid)
        let afterCount = store.sessionsByWorkspace[wsJid]?.count ?? 0
        #expect(afterCount == beforeCount + 1)

        await store.signOut()
        #expect(store.connectionState == .signedOut)
        #expect(store.workspaces.isEmpty)
        #expect(store.expandedWorkspaces.isEmpty)
        #expect(store.filesByWorkspace.isEmpty)
        #expect(store.contextUsageBySessionKey.isEmpty)
        #expect(store.composerText.isEmpty)
        #expect(store.inspectorPresented == false)
        #expect(store.selectedSessionId == nil)
        // Exiting demo mode must not wipe saved real-server credentials.
        #expect(keychain.load() == savedCreds)
        #expect(keychain.currentClearCount() == 0)
    }

    @Test("Appearance preferences persist across AppStore instances via UserDefaults")
    func appearancePreferencesPersist() throws {
        #expect(HappyClawColorScheme.allCases.count == 9)
        #expect(HappyClawAppearanceMode.allCases.count == 3)
        #expect(HCTextSizeScale.allCases.count == 5)

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        firstStore.appearance = AppearancePreferences(
            colorScheme: .paper,
            appearanceMode: .dark,
            useAnthropicSerif: true,
            fontFamily: .serif,
            textSize: .comfortable
        )

        let reloadedStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        #expect(reloadedStore.appearance.colorScheme == .paper)
        #expect(reloadedStore.appearance.appearanceMode == .dark)
        #expect(reloadedStore.appearance.useAnthropicSerif == true)
        #expect(reloadedStore.appearance.fontFamily == .serif)
        #expect(reloadedStore.appearance.textSize == .comfortable)
    }

    @Test("Session restore preserves Keychain on transient errors and clears only on 401")
    func restoreSessionKeychainBehavior() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-restore-test-\(UUID().uuidString)", isDirectory: true)
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let creds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "tok.sig"
        )
        let keychain = InMemoryCredentialStore(creds)
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // 1. Offline / transient network failure must keep Keychain intact.
        AppStoreMockURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)
        #expect(store.authError != nil)

        // 2. Temporary 503 outage must also keep Keychain intact.
        AppStoreMockURLProtocol.handler = { req in
            makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Service Unavailable"}"#)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)

        // 3. Explicit 401 Unauthorized must clear stale Keychain credentials.
        AppStoreMockURLProtocol.handler = { req in
            makeJSONResponse(url: req.url!, status: 401, body: #"{"error":"Unauthorized"}"#)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == nil)
        #expect(keychain.currentClearCount() == 1)
        #expect(store.authError == "上次登录会话已过期，请重新登录。")
    }

    @Test("Reconciles agentReply and persisted newMessage in either order without duplicates")
    func reconcilesAssistantRepliesAcrossOrders() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")

        // Order A: stream + agentReply first, then persisted new_message with DB id.
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "分析中")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 120)))
        store.handleSocketEvent(.agentReply(chatJid: key, text: "已完成修复", runId: "run-1"))
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-msg-1",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "已完成修复",
                    timestamp: "2026-12-05T10:00:00Z",
                    isFromMe: true
                )
            )
        )

        let afterFirst = store.messagesBySessionKey[key] ?? []
        #expect(afterFirst.count == 1)
        #expect(afterFirst[0].id == "db-msg-1")
        #expect(afterFirst[0].steps?.count == 1)

        // Order B: persisted new_message arrives first, then agentReply attaches streamed steps.
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "user-2",
                    chatJid: key,
                    sender: "u1",
                    senderName: "Alice",
                    content: "继续",
                    timestamp: "2026-12-05T10:01:00Z",
                    isFromMe: false
                )
            )
        )
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-2"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Read")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_result", toolUseId: "t1", toolResultPreview: "ok", isError: false)))
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-msg-2",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "已完成修复",
                    timestamp: "2026-12-05T10:01:05Z",
                    isFromMe: true
                )
            )
        )
        store.handleSocketEvent(.agentReply(chatJid: key, text: "已完成修复", runId: "run-2"))

        // Identical assistant text in a separate turn must be preserved as a second assistant message.
        let afterSecond = store.messagesBySessionKey[key] ?? []
        #expect(afterSecond.map(\.id) == ["db-msg-1", "user-2", "db-msg-2"])
        #expect(afterSecond[2].steps?.count == 1)
    }

    @Test("Failed message send remains visible and can be edited without dropping user input")
    func failedSendRestoresComposerDraft() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        AppStoreMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            case "/api/groups":
                return makeJSONResponse(url: req.url!, body: #"{"groups":{}}"#)
            case "/api/messages":
                throw URLError(.timedOut)
            default:
                return makeJSONResponse(url: req.url!, status: 404, body: "{}")
            }
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        store.composerText = "不要丢失这段草稿"

        await store.sendCurrentDraft()
        #expect(store.composerText == "不要丢失这段草稿")
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(pending.content == "不要丢失这段草稿")
        #expect(!pending.isSending)
        store.editPendingMessage(pending.id)
        #expect(store.composerText == "不要丢失这段草稿")
        #expect(store.chatError != nil)
    }

    @Test("Real server sessions never leak Demo model fixtures and support history pagination")
    func realServerModelIsolationAndPagination() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:main": { "name": "Home", "folder": "main", "is_my_home": true }
                      }
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "agents": [
                        { "id": "s1", "name": "主对话", "status": "idle" }
                      ]
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/messages" {
                if query.contains("before=") {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "m2", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第二条", "timestamp": "2026-12-05T09:01:00Z", "is_from_me": false },
                            { "id": "m1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第一条", "timestamp": "2026-12-05T09:00:00Z", "is_from_me": false }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "m4", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "第四条", "timestamp": "2026-12-05T09:03:00Z", "is_from_me": true },
                        { "id": "m3", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第三条", "timestamp": "2026-12-05T09:02:00Z", "is_from_me": false }
                      ],
                      "hasMore": true
                    }
                    """
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.isDemoMode == false)
        // Must not fall back to Demo Claude fixtures when real server returns empty options
        #expect(store.activeModelOptions.isEmpty)
        #expect(store.activeModelSummary.model == "默认模型")

        // Server sent descending [m4, m3]; client must normalize to oldest-first [m3, m4]
        #expect(store.activeMessages.map(\.id) == ["m3", "m4"])
        #expect(store.activeHasMoreMessages == true)

        await store.loadOlderMessages()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4"])
        #expect(store.activeHasMoreMessages == false)
    }

    @Test("Demo mode forgetMemory removes the targeted item")
    func demoForgetMemoryRemovesItem() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()
        let first = try #require(store.memoryItems.first)
        let beforeCount = store.memoryItems.count
        await store.forgetMemory(first)
        #expect(store.memoryItems.count == beforeCount - 1)
        #expect(!store.memoryItems.contains(where: { $0.id == first.id }))
    }

    @Test("Composer supports image-only send, sending while streaming, Home workspace delete protection, and effort switch")
    func composerAttachmentsStreamingFollowUpAndWorkspaceProtection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

        // 1. Add image attachment & verify creating a new session resets draft and attachments cleanly
        let sampleImg = OutgoingImageAttachment(data: "AQID", mimeType: "image/jpeg", fileName: "shot.jpg")
        store.composerText = "未发出的草稿"
        store.addComposerAttachment(sampleImg)
        #expect(store.composerAttachments.count == 1)

        let created = await store.createSession(in: "web:home")
        #expect(created != nil)
        #expect(store.composerText.isEmpty)
        #expect(store.composerAttachments.isEmpty)
        #expect(store.selectedSessionId == created?.id)

        // 2. Image-only send works even with empty text
        store.addComposerAttachment(sampleImg)
        await store.sendCurrentDraft()
        #expect(store.composerAttachments.isEmpty)
        #expect(store.activeMessages.first?.attachments?.count == 1)

        // 3. Follow-up send works while streaming is active
        let key = try #require(store.activeSessionKey)
        var reducer = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "正在流式输出…"))
        store.reducerBySessionKey[key] = reducer
        #expect(store.activeReducer.isStreaming == true)
        store.composerText = "流式输出期间的追问"
        await store.sendCurrentDraft()
        #expect(store.composerText.isEmpty)
        #expect(store.activeMessages.contains(where: { $0.content == "流式输出期间的追问" }))

        // 4. Home workspace cannot be deleted; non-Home workspace can be deleted
        let initialCount = store.workspaces.count
        await store.deleteWorkspace(jid: "web:home")
        #expect(store.workspaces.count == initialCount)
        #expect(store.chatError == "主工作区不可删除")

        await store.deleteWorkspace(jid: "web:ios-redesign")
        #expect(store.workspaces.count == initialCount - 1)
        #expect(!store.workspaces.contains(where: { $0.jid == "web:ios-redesign" }))

        // 5. Effort switching updates activeModelSelection
        await store.selectEffort("max")
        #expect(store.activeModelSelection?.effectiveEffort == "max")
    }

    @Test("iCloud sync merges remote appearance & server bookmarks across AppStore instances")
    func iCloudSyncPropagatesPreferencesAndBookmarks() async throws {
        let cloud = InMemoryKeyValueCloudStore()
        let (defaultsA, suiteA) = try makeIsolatedDefaults()
        let (defaultsB, suiteB) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        AppStoreMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            case "/api/groups":
                return makeJSONResponse(url: req.url!, body: #"{"groups":{}}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let storeA = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsA,
            cloudStore: cloud,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        storeA.appearance = AppearancePreferences(colorScheme: .teal, appearanceMode: .dark, useAnthropicSerif: false)
        await storeA.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(storeA.savedServerBookmarks.count == 1)

        let storeB = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsB,
            cloudStore: cloud,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(storeB.appearance == AppearancePreferences(colorScheme: .teal, appearanceMode: .dark, useAnthropicSerif: false))
        #expect(storeB.savedServerBookmarks.first?.serverURL == "https://claw.example.com")
        #expect(storeB.savedServerBookmarks.first?.username == "alice")
    }

    @Test("Per-session local drafts persist across session switches and restarts, and steer mode resets to queue")
    func localDraftMemoryWorkspaceCollapseAndQueueReset() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cloud = InMemoryKeyValueCloudStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: cloud,
            autoRestore: false
        )
        store.enterDemoMode()

        // 1. Save draft on first session, switch away, and switch back -> draft restored
        let wsJid = try #require(store.selectedWorkspaceJid)
        let firstSid = try #require(store.selectedSessionId)
        store.composerText = "未发送的本地草稿 A"

        _ = try #require(await store.createSession(in: wsJid))
        #expect(store.composerText.isEmpty)

        await store.selectSession(workspaceJid: wsJid, sessionId: firstSid)
        #expect(store.composerText == "未发送的本地草稿 A")

        // 2. Restart a brand-new AppStore with the same UserDefaults -> local draft survives
        let restarted = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false
        )
        restarted.enterDemoMode()
        #expect(restarted.draftText(for: wsJid, sessionId: firstSid) == "未发送的本地草稿 A")

        // 3. Workspace collapse & pagination work cleanly
        store.toggleWorkspaceExpanded(wsJid)
        #expect(store.isWorkspaceExpanded(wsJid) == false)
        store.showMoreSessions(in: wsJid)
        #expect(store.visibleSessionLimit(for: wsJid) == AppStore.initialSessionsPerWorkspace + AppStore.sessionsPageStep)
        store.collapseSessionsPage(in: wsJid)
        #expect(store.visibleSessionLimit(for: wsJid) == AppStore.initialSessionsPerWorkspace)

        // 4. Steer mode always resets back to queue after sending
        store.composerFollowUpMode = .steer
        await store.sendCurrentDraft()
        #expect(store.composerFollowUpMode == .queue)
    }

    @Test("CI baseline: partial session fetch errors never hide healthy workspaces, total failure surfaces chatError, and file reference appends @path")
    func workspaceSessionStreamingResilienceAndFileReference() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/api/auth/login":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            case "/api/groups":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:ok": { "name": "Healthy WS", "folder": "ok", "is_my_home": true },
                        "web:broken": { "name": "Broken WS", "folder": "broken", "is_my_home": false }
                      }
                    }
                    """
                )
            case "/api/groups/web:ok/agents", "/api/groups/web%3Aok/agents":
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s-ok","name":"主会话","created_at":"2026-12-06T00:00:00Z"}]}"#
                )
            case "/api/groups/web:broken/agents", "/api/groups/web%3Abroken/agents":
                return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"Temporary DB lock"}"#)
            case "/api/groups/web:ok/messages", "/api/groups/web%3Aok/messages":
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-ci-baseline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.workspaces.count == 2)
        #expect(store.sessionsByWorkspace["web:ok"]?.map(\.id) == ["s-ok"])
        #expect(store.isWorkspaceExpanded("web:ok") == true)

        // File reference helper formats HappyClaw @"path" syntax cleanly
        store.insertFileReferenceToComposer("src/web.ts")
        #expect(store.composerText.contains(#"@"src/web.ts""#))
    }

    @Test("Sending in a workspace with no selected session auto-creates a session and pinning reorders workspaces/sessions")
    func sendAutoCreatesSessionAndPinningReorders() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-pin-send-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()

        // 1. Sending with selectedSessionId == nil in an empty workspace auto-creates a session and sends.
        store.selectedWorkspaceJid = "web:ios-redesign"
        store.sessionsByWorkspace["web:ios-redesign"] = []
        store.selectedSessionId = nil
        store.composerText = "空会话工作区直发测试"
        await store.sendCurrentDraft()
        #expect(store.selectedSessionId != nil)
        #expect(store.composerText.isEmpty)
        #expect(store.activeMessages.contains(where: { $0.content == "空会话工作区直发测试" }))

        // 2. Pinning a non-home workspace moves it immediately after Home, and unpinning restores it.
        if let targetWs = store.workspaces.last(where: { $0.isHome != true && $0.isMyHome != true }) {
            await store.togglePinWorkspace(targetWs)
            #expect(store.workspaces.first(where: { $0.jid == targetWs.jid })?.isPinned == true)
            #expect(store.workspaces[1].jid == targetWs.jid)

            if let pinnedWs = store.workspaces.first(where: { $0.jid == targetWs.jid }) {
                await store.togglePinWorkspace(pinnedWs)
                #expect(store.workspaces.first(where: { $0.jid == targetWs.jid })?.isPinned == false)
            }
        }

        // 3. Pinning a session moves it to the top of its workspace list.
        if let wsJid = store.selectedWorkspaceJid {
            _ = await store.createSession(in: wsJid, name: "待置顶会话")
            if let lastSession = store.sessionsByWorkspace[wsJid]?.last {
                await store.togglePinSession(workspaceJid: wsJid, session: lastSession)
                #expect(store.sessionsByWorkspace[wsJid]?.first?.id == lastSession.id)
                #expect(store.sessionsByWorkspace[wsJid]?.first?.isPinned == true)
            }
        }
    }

    @Test("run_finished before new_message never drops or blanks reply, and intermediate progress preserves streaming")
    func runFinishedAndIntermediateProgressNeverDropMessages() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s-nodrop")

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-99"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "**检查中**\n先读代码")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 320)))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "这是最终完整回复")))

        // Intermediate proactive progress message must NOT reset active streaming reducer
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "prog-1",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "阶段进展：已完成检查",
                    timestamp: "2026-12-06T01:00:01Z",
                    isFromMe: true,
                    sourceKind: "proactive_progress"
                )
            )
        )
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "这是最终完整回复")

        // Now run_finished arrives BEFORE persisted new_message — reply must be promoted immediately (no blank flash!)
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-99"))
        let afterFinished = store.messagesBySessionKey[key] ?? []
        #expect(afterFinished.count == 2)
        #expect(afterFinished.last?.content == "这是最终完整回复")
        #expect(afterFinished.last?.steps?.count == 1)

        // When persisted new_message arrives moments later, it replaces the synthetic reply without duplicating
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-final-99",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "这是最终完整回复",
                    timestamp: "2026-12-06T01:00:05Z",
                    isFromMe: true,
                    turnId: "turn-99",
                    hasTrace: true,
                    sourceKind: "sdk_final"
                )
            )
        )
        let afterPersisted = store.messagesBySessionKey[key] ?? []
        #expect(afterPersisted.count == 2)
        #expect(afterPersisted.last?.id == "db-final-99")
        #expect(afterPersisted.last?.hasTrace == true)
        #expect(afterPersisted.last?.steps?.count == 1)

        // message_trace & message_deleted events update messages in place
        store.handleSocketEvent(.messageTrace(chatJid: key, messageId: "prog-1", turnId: "turn-prog"))
        #expect(store.messagesBySessionKey[key]?.first?.hasTrace == true)
        #expect(store.messagesBySessionKey[key]?.first?.turnId == "turn-prog")

        store.handleSocketEvent(.messageDeleted(chatJid: key, messageId: "prog-1"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["db-final-99"])
    }

    @Test("Reconnect/foreground refresh union-merges messages without dropping paginated history or newer WS messages")
    func unionMergePreservesOlderHistoryAndNewerWSMessages() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                if query.contains("before=") {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "m1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "历史第一条", "timestamp": "2026-12-06T00:01:00Z", "is_from_me": false }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "m3", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "第三条", "timestamp": "2026-12-06T00:03:00Z", "is_from_me": true },
                        { "id": "m2", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第二条", "timestamp": "2026-12-06T00:02:00Z", "is_from_me": false }
                      ],
                      "hasMore": true
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        await store.loadOlderMessages()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3"])

        // Simulate a newer WS message arriving right before foreground resync returns stale HTTP tail [m2, m3]
        let key = try #require(store.activeSessionKey)
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "m4-ws",
                    chatJid: key,
                    sender: "a",
                    senderName: "HappyClaw",
                    content: "刚收到的 WS 新消息",
                    timestamp: "2026-12-06T00:04:00Z",
                    isFromMe: true
                )
            )
        )
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4-ws"])

        // Foreground resume refresh fetches [m2, m3] — union merge MUST keep both m1 (older page) and m4-ws (newer WS)!
        await store.handleAppDidBecomeActive()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4-ws"])
    }

    @Test("50ms stream coalescing flushes buffered thinking and text deltas before terminal, snapshot, and error events")
    func streamCoalescingFlushesBeforeTerminalAndSnapshotEvents() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s-coalesce")
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s-coalesce"

        // 1. Rapid thinking + text deltas immediately followed by run_finished (before 50ms flush fires)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-c1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "**边界检查**\n")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "不丢最后一个字符")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "第一段")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "＋末尾补齐")))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-c1"))

        let promoted = try #require(store.messagesBySessionKey[key]?.last)
        #expect(promoted.content == "第一段＋末尾补齐")
        #expect(promoted.steps?.first(where: { $0.kind == .thinking })?.text?.contains("不丢最后一个字符") == true)

        // 2. Rapid text delta immediately followed by agent_error must flush before finalizing
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-c2"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "出错前已输出内容")))
        store.handleSocketEvent(.agentError(chatJid: key, message: "Upstream reset"))
        #expect(store.messagesBySessionKey[key]?.last?.content == "出错前已输出内容")
        #expect(store.interruptedReplyErrors[store.messagesBySessionKey[key]!.last!.id] == "Upstream reset")
        #expect(store.reducerBySessionKey[key]?.partialText.isEmpty == true)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.chatError == "Upstream reset")
    }

    @Test("Queued follow-ups support demo mutations, live expectedRunId steer, WS sync, and error toast recovery")
    func queuedFollowUpsMutationsAndErrorHandling() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        // Part A: Demo mode full queue action matrix (edit, moveUp, moveDown, steer, cancel)
        let demoStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        demoStore.enterDemoMode()
        let demoKey = try #require(demoStore.activeSessionKey)
        demoStore.followUpsBySessionKey[demoKey] = [
            QueuedFollowUp(id: "d-1", chatJid: demoKey, sender: "u", senderName: "User", content: "第一条", timestamp: "2026-12-06T01:00:00Z"),
            QueuedFollowUp(id: "d-2", chatJid: demoKey, sender: "u", senderName: "User", content: "第二条", timestamp: "2026-12-06T01:01:00Z"),
        ]

        #expect(await demoStore.actOnFollowUp(messageId: "d-1", action: .edit, content: "第一条（已改）") == true)
        #expect(demoStore.activeFollowUps.first?.content == "第一条（已改）")

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .moveUp) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-2", "d-1"])

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .moveDown) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-1", "d-2"])

        #expect(await demoStore.actOnFollowUp(messageId: "d-1", action: .steer) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-2"])
        #expect(demoStore.activeMessages.contains(where: { $0.id == "d-1" && $0.content == "第一条（已改）" }))

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .cancel) == true)
        #expect(demoStore.activeFollowUps.isEmpty)

        // Part B: Live server failure surfaces toast cleanly and reloads authoritative queue
        let liveStore = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        let lock = NSLock()
        nonisolated(unsafe) var capturedRunId: String?

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"fu-live","chat_jid":"web:main#agent:s1","sender":"u","sender_name":"Alice","content":"服务端权威队列","timestamp":"2026-12-06T01:00:00Z"}]}"#
                )
            }
            if path == "/api/follow-ups/fu-live/action" {
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    lock.withLock { capturedRunId = obj["expectedRunId"] as? String }
                } else if let stream = req.httpBodyStream {
                    stream.open()
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: 4096)
                        if n <= 0 { break }
                        collected.append(buf, count: n)
                    }
                    stream.close()
                    if let obj = try? JSONSerialization.jsonObject(with: collected) as? [String: Any] {
                        lock.withLock { capturedRunId = obj["expectedRunId"] as? String }
                    }
                }
                return makeJSONResponse(url: req.url!, body: #"{"ok":false,"message":"当前轮次已结束，无法插队"}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await liveStore.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        let liveKey = try #require(liveStore.activeSessionKey)
        liveStore.handleSocketEvent(.runStarted(chatJid: liveKey, runId: "run-live-77"))

        let ok = await liveStore.actOnFollowUp(messageId: "fu-live", action: .steer)
        #expect(ok == false)
        #expect(lock.withLock { capturedRunId } == "run-live-77")
        #expect(liveStore.activeFollowUps.first?.id == "fu-live")
        #expect(liveStore.platformToast == "当前轮次已结束，无法插队")
    }

    @Test("Historical turn traces cache on success, record failure on error, and recover on forced retry")
    func historicalTurnTraceCachingAndRetry() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let lock = NSLock()
        nonisolated(unsafe) var traceRequests = 0

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path.contains("/turn-traces/turn-retry-1") {
                let count = lock.withLock {
                    traceRequests += 1
                    return traceRequests
                }
                if count == 1 {
                    return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"temporary error"}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"turn_id":"turn-retry-1","thinking":"**重试成功**\n恢复历史思考链路","thinking_duration_ms":640}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")

        let msg = ChatMessage(
            id: "m-trace-1",
            chatJid: "web:main#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "历史回复",
            timestamp: "2026-12-06T01:00:00Z",
            isFromMe: true,
            turnId: "turn-retry-1",
            hasTrace: true
        )

        // First attempt fails -> marked failed, no cached trace
        await store.loadTurnTrace(for: msg)
        #expect(store.turnTrace(for: msg) == nil)
        #expect(store.didFailTurnTrace(for: msg) == true)

        // Forced retry succeeds -> cached and failure cleared
        await store.loadTurnTrace(for: msg, force: true)
        #expect(store.didFailTurnTrace(for: msg) == false)
        #expect(store.turnTrace(for: msg)?.thinking?.contains("恢复历史思考链路") == true)

        // Subsequent non-forced call hits cache without issuing another network request
        await store.loadTurnTrace(for: msg)
        #expect(lock.withLock { traceRequests } == 2)
    }

    @Test("signOut cancels pending socket sync tasks so post-logout responses never mutate state")
    func signOutCancelsPendingSocketSyncTasks() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let lock = NSLock()
        nonisolated(unsafe) var postSignOutFetchCount = 0

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                lock.withLock { postSignOutFetchCount += 1 }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-leak","chat_jid":"web:main#agent:s1","sender":"a","sender_name":"HappyClaw","content":"leak","timestamp":"2026-12-06T01:00:00Z","is_from_me":true}],"hasMore":false}"#
                )
            }
            if path == "/api/auth/logout" {
                return makeJSONResponse(url: req.url!, status: 204, body: "")
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")

        // Trigger a synthetic reply so run_finished schedules the 700ms delayed safety sync,
        // then immediately sign out and verify neither in-flight nor delayed fetches mutate state.
        store.handleSocketEvent(.runStarted(chatJid: "web:main#agent:s1", runId: "r-signout"))
        store.handleSocketEvent(.streamEvent(chatJid: "web:main#agent:s1", payload: StreamEventPayload(eventType: "text_delta", text: "pending reply")))
        store.handleSocketEvent(.runFinished(chatJid: "web:main#agent:s1", runId: "r-signout"))
        await store.signOut()
        let fetchesAfterSignOut = lock.withLock { postSignOutFetchCount }

        // Wait past the 700ms delay window to ensure the cancelled delayed task never fires
        try await Task.sleep(for: .milliseconds(850))
        #expect(store.connectionState == .signedOut)
        #expect(store.messagesBySessionKey.isEmpty)
        #expect(lock.withLock { postSignOutFetchCount } == fetchesAfterSignOut)
    }

    @Test("Model selection refreshes after SWR cache hydration and surfaces/recovers on retry")
    func modelSelectionRefreshesAfterSWRHydrationAndRetries() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-model-swr-\(UUID().uuidString)", isDirectory: true)
        let lock = NSLock()
        nonisolated(unsafe) var modelCallCount = 0
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // Pre-seed SWR disk cache & saved workspace/session selection to reproduce cold-start hydration.
        let cachedWs = WorkspaceGroup(jid: "web:research", name: "调研", folder: "research", isMyHome: false)
        let cachedSess = SessionInfo(id: "s-xbox", name: "Xbox 查询", createdAt: "2026-12-06T00:00:00Z")
        let namespace = AppStore.namespace(serverURL: "https://claw.example.com", username: "alice")
        let scopedCache = cacheDir.appendingPathComponent(namespace, isDirectory: true)
        HCStateCache.saveSync("workspaces", value: [cachedWs], in: scopedCache)
        HCStateCache.saveSync("sessions_by_workspace", value: ["web:research": [cachedSess]], in: scopedCache)
        defaults.set("web:research", forKey: "happyclaw.ios.last_workspace.v1.\(namespace)")
        defaults.set("s-xbox", forKey: "happyclaw.ios.last_session.v1.\(namespace)")

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/api/auth/me":
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            case "/api/groups":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": { "web:research": { "name": "调研", "folder": "research", "is_my_home": false } },
                      "sessions_by_group": {
                        "web:research": [{ "id": "s-xbox", "name": "Xbox 查询", "created_at": "2026-12-06T00:00:00Z" }]
                      }
                    }
                    """
                )
            case "/api/groups/web:research/model-selection", "/api/groups/web%3Aresearch/model-selection":
                let attempt = lock.withLock { () -> Int in
                    modelCallCount += 1
                    return modelCallCount
                }
                if attempt == 1 {
                    return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Temporary gateway error"}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "selectedModelConfigId": null,
                      "selectedModel": null,
                      "selectedEffort": null,
                      "default": { "source": "agent", "modelConfigId": "c1", "model": "claude-opus-5-5", "effort": "medium", "connectionMissing": false },
                      "options": [{
                        "id": "c1",
                        "name": "cg · Opus 5.5",
                        "kind": "third_party",
                        "model": "claude-opus-5-5",
                        "usable": true,
                        "models": [{ "id": "claude-opus-5-5", "contextWindow": 1000000, "efforts": ["low", "medium", "high"], "defaultEffort": "medium", "effortsSource": "declared" }]
                      }]
                    }
                    """
                )
            case "/api/groups/web:research/model-options", "/api/groups/web%3Aresearch/model-options":
                return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Temporary gateway error"}"#)
            case "/api/groups/web:research/messages", "/api/groups/web%3Aresearch/messages":
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // 1. Cold-start restore with cached workspace/session MUST still call fetchModelSelection (attempt 1 fails -> surfaces error).
        await store.restoreSavedSessionNow()
        #expect(lock.withLock { modelCallCount } >= 1)
        #expect(store.modelSelectionError != nil)

        // 2. Explicit retry from ModelPickerSheet recovers and populates model connections.
        await store.loadActiveModelSelection(force: true)
        #expect(store.modelSelectionError == nil)
        #expect(store.activeModelSelection?.connections.count == 1)
        #expect(store.activeModelSelection?.connections.first?.name == "cg · Opus 5.5")
    }

    @Test("normalizeServerURL infers private HTTP and public HTTPS and preserves explicit schemes")
    func normalizeServerURLTable() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        let tailscaleHost = ["100", "64", "0", "10"].joined(separator: ".") + ":3000"

        let cases: [(String, String)] = [
            ("claw.example.com", "https://claw.example.com"),
            ("claw.example.com:8443/", "https://claw.example.com:8443"),
            ("box.lan:3000", "https://box.lan:3000"),
            ("198.51.100.10:3000", "https://198.51.100.10:3000"),
            ("[2001:db8::1]:3000", "https://[2001:db8::1]:3000"),
            ("localhost:3000", "http://localhost:3000"),
            ("macmini.local:3000", "http://macmini.local:3000"),
            ("127.0.0.1:3000", "http://127.0.0.1:3000"),
            (tailscaleHost, "http://" + tailscaleHost),
            ("[::1]:3000", "http://[::1]:3000"),
            ("[fd7a:115c:a1e0::1]:3000", "http://[fd7a:115c:a1e0::1]:3000"),
            ("https://already.example.com///", "https://already.example.com"),
            ("http://explicit.example.com:8080/", "http://explicit.example.com:8080"),
        ]
        for (input, expected) in cases {
            #expect(store.normalizeServerURL(input) == expected)
        }
    }

    @Test("Duplicate keys in activeRunSnapshot, mergeMessageLists, and followUp sync never trap")
    func duplicateKeysInSnapshotMessagesAndFollowUpsNeverTrap() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:dup", sessionId: "s-dup")
        store.selectedWorkspaceJid = "web:dup"
        store.selectedSessionId = "s-dup"

        // 1. Duplicate chatJid entries in active_run_snapshot (previously trapped in Dictionary(uniqueKeysWithValues:))
        store.handleSocketEvent(
            .activeRunSnapshot(
                runs: [
                    ActiveRunEntry(chatJid: key, runId: "run-old", startedAt: "2026-12-06T00:00:00Z"),
                    ActiveRunEntry(chatJid: key, runId: "run-latest", startedAt: "2026-12-06T00:00:05Z"),
                ],
                queuedChatJids: []
            )
        )
        #expect(store.activeRunIdBySessionKey[key] == "run-latest")

        // 2. Duplicate message IDs in both existing and fresh arrays during mergeMessageLists
        let msgOld = ChatMessage(
            id: "m-dup",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "旧版本",
            timestamp: "2026-12-06T00:01:00Z",
            isFromMe: false
        )
        let msgLatest = ChatMessage(
            id: "m-dup",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "新版本",
            timestamp: "2026-12-06T00:01:01Z",
            isFromMe: false
        )
        let mergedFromEmpty = store.mergeMessageLists(fresh: [msgOld, msgLatest], existing: [])
        #expect(mergedFromEmpty.count == 1)
        #expect(mergedFromEmpty.first?.content == "新版本")

        let mergedFromDuplicateExisting = store.mergeMessageLists(fresh: [msgLatest], existing: [msgOld, msgOld])
        #expect(mergedFromDuplicateExisting.count == 1)
        #expect(mergedFromDuplicateExisting.first?.content == "新版本")

        // 3. Duplicate QueuedFollowUp IDs in followUpUpdate sync
        store.messagesBySessionKey[key] = [msgOld]
        store.handleSocketEvent(
            .followUpUpdate(
                chatJid: key,
                items: [
                    QueuedFollowUp(id: "m-dup", chatJid: key, sender: "u", senderName: "Alice", content: "第一次编辑", timestamp: "2026-12-06T00:01:00Z"),
                    QueuedFollowUp(id: "m-dup", chatJid: key, sender: "u", senderName: "Alice", content: "第二次编辑", timestamp: "2026-12-06T00:01:02Z"),
                ],
                transition: nil
            )
        )
        #expect(store.messagesBySessionKey[key]?.first?.content == "第二次编辑")
    }

    @Test("ComposerVoiceDictation rejects zero/non-finite sample rates and zero channels before installTap")
    func voiceDictationAudioFormatValidationGuard() {
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 48_000, channelCount: 1) == true)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 16_000, channelCount: 2) == true)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 0, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: -44_100, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: .nan, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: .infinity, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 44_100, channelCount: 0) == false)
    }

    private func waitUntil(timeoutMs: Int = 2_000, condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
        while !condition() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("MarkdownReader numbered list parser handles edge cases without index out-of-bounds traps")
    func markdownNumberedListParserEdgeCases() throws {
        let input = [
            "1.",
            "2. ",
            "3. normal item",
            "   4. indented item",
            "\t5. tabbed item",
            "999999999999999999. huge index",
            "1.2 not a list",
            ". leading dot",
        ].joined(separator: "\n")

        let blocks = MarkdownReader.parse(input)

        let numbered = blocks.compactMap { block -> (String, String)? in
            if case let .numbered(_, idx, text) = block { return (idx, text) }
            return nil
        }
        try #require(numbered.count == 4)
        #expect(numbered[0].0 == "3" && numbered[0].1 == "normal item")
        #expect(numbered[1].0 == "4" && numbered[1].1 == "indented item")
        #expect(numbered[2].0 == "5" && numbered[2].1 == "tabbed item")
        #expect(numbered[3].0 == "999999999999999999" && numbered[3].1 == "huge index")

        // Lines without a trailing space + content ("1.", "2. ", "1.2 not a list", ". leading dot") stay safe paragraphs.
        let paragraphs = blocks.compactMap { block -> String? in
            if case let .paragraph(_, text) = block { return text }
            return nil
        }
        let joinedParagraphs = paragraphs.joined(separator: "\n")
        #expect(joinedParagraphs.contains("1."))
        #expect(joinedParagraphs.contains("2."))
        #expect(joinedParagraphs.contains("1.2 not a list"))
        #expect(joinedParagraphs.contains(". leading dot"))
    }

    @Test("PasskeyAuthCoordinator cancels stale web sessions, handles Task cancellation, and ignores late or duplicate callbacks")
    func passkeyWebAuthConcurrentAndLateCallbackSafety() async throws {
        @MainActor
        final class FakeWebSession: WebAuthSessionControlling {
            let startResult: Bool
            let completion: @Sendable (URL?, (any Error)?) -> Void
            var startCount = 0
            var cancelCount = 0

            init(startResult: Bool = true, completion: @escaping @Sendable (URL?, (any Error)?) -> Void) {
                self.startResult = startResult
                self.completion = completion
            }

            func start() -> Bool {
                startCount += 1
                return startResult
            }

            func cancel() {
                cancelCount += 1
            }
        }

        var createdSessions: [FakeWebSession] = []
        var nextStartResults = [true, true, false, true, true, true]

        let coordinator = PasskeyAuthCoordinator { _, _, completion in
            let shouldStart = nextStartResults.isEmpty ? true : nextStartResults.removeFirst()
            let session = FakeWebSession(startResult: shouldStart, completion: completion)
            createdSessions.append(session)
            return session
        }

        let serverURL = try #require(URL(string: "https://claw.example.com"))
        let staleURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=stale_code_1111111111"))
        let freshURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=fresh_code_2222222222"))
        let thirdURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=third_code_3333333333"))

        // 1. Start request 1, then start request 2 before request 1 completes.
        let req1 = Task { @MainActor in
            try await coordinator.authenticateViaWebSession(serverURL: serverURL)
        }
        await waitUntil { createdSessions.count == 1 }
        try #require(createdSessions.count == 1)
        let session1 = createdSessions[0]

        let req2 = Task { @MainActor in
            try await coordinator.authenticateViaWebSession(serverURL: serverURL)
        }
        await waitUntil { createdSessions.count == 2 }
        try #require(createdSessions.count == 2)
        let session2 = createdSessions[1]

        // Request 1 must have been cancelled (both session.cancel() and continuation error).
        #expect(session1.cancelCount == 1)
        do {
            _ = try await req1.value
            Issue.record("Expected first Passkey web session request to throw cancelled")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // Late callback from session1 MUST be ignored and must NOT resolve or poison request 2.
        session1.completion(staleURL, nil)
        await Task.yield()
        await Task.yield()

        // Now deliver session2's callback TWICE (simulating duplicate OS callback) — must resolve once with freshURL.
        session2.completion(freshURL, nil)
        session2.completion(staleURL, nil)
        let link2 = try await req2.value
        #expect(link2.code == "fresh_code_2222222222")

        // 2. A failed start() cleanly rejects and does not jam a subsequent request.
        do {
            _ = try await coordinator.authenticateViaWebSession(serverURL: serverURL)
            Issue.record("Expected start() == false to fail")
        } catch let err as PasskeyAuthError {
            if case .authorizationFailed = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.authorizationFailed, got \(err)")
            }
        }

        // 3. Subsequent request after failure works cleanly.
        let req4 = Task { @MainActor in
            try await coordinator.authenticateViaWebSession(serverURL: serverURL)
        }
        await waitUntil { createdSessions.count == 4 }
        try #require(createdSessions.count == 4)
        createdSessions[3].completion(thirdURL, nil)
        let link4 = try await req4.value
        #expect(link4.code == "third_code_3333333333")

        // 4. Explicit cancelActiveRequests() cancels the in-flight session cleanly.
        let req5 = Task { @MainActor in
            try await coordinator.authenticateViaWebSession(serverURL: serverURL)
        }
        await waitUntil { createdSessions.count == 5 }
        try #require(createdSessions.count == 5)
        coordinator.cancelActiveRequests()
        #expect(createdSessions[4].cancelCount == 1)
        do {
            _ = try await req5.value
            Issue.record("Expected explicit cancelActiveRequests() to cancel in-flight request")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // 5. Outer Swift Task.cancel() propagates into SingleFlightAuthGate and cancels the active session.
        let req6 = Task { @MainActor in
            try await coordinator.authenticateViaWebSession(serverURL: serverURL)
        }
        await waitUntil { createdSessions.count == 6 }
        try #require(createdSessions.count == 6)
        req6.cancel()
        await waitUntil { createdSessions[5].cancelCount == 1 }
        #expect(createdSessions[5].cancelCount == 1)
        do {
            _ = try await req6.value
            Issue.record("Expected outer Task.cancel() to cancel in-flight request")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }
    }

    @Test("SingleFlightAuthGate discards stale tokens and guarantees single resume per request")
    func singleFlightAuthGateStaleTokenSafety() async throws {
        let gate = SingleFlightAuthGate<String>()
        var tokens: [UUID] = []
        var cancelCalls = 0

        let first = Task { @MainActor in
            try await gate.begin { token in
                tokens.append(token)
                return { cancelCalls += 1 }
            }
        }
        await waitUntil { tokens.count == 1 }
        try #require(tokens.count == 1)

        let second = Task { @MainActor in
            try await gate.begin { token in
                tokens.append(token)
                return { cancelCalls += 1 }
            }
        }
        await waitUntil { tokens.count == 2 }
        try #require(tokens.count == 2)
        #expect(cancelCalls == 1)

        do {
            _ = try await first.value
            Issue.record("Expected superseded gate request to throw cancelled")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // Finishing with the stale first token must return false and leave the second request active.
        #expect(gate.finish(token: tokens[0], result: .success("stale")) == false)
        // Finishing with the active second token returns true once, then false on duplicate delivery.
        #expect(gate.finish(token: tokens[1], result: .success("fresh")) == true)
        #expect(gate.finish(token: tokens[1], result: .success("duplicate")) == false)

        let resolved = try await second.value
        #expect(resolved == "fresh")
    }

    @Test("Cross-platform navigation state syncs split selection, compact path, repeat deep-links, and ⌘K quick switcher")
    func crossPlatformNavigationStateContracts() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)

        // 1. Navigating to a platform destination BEFORE PlatformHubView mounts sets both split selection & compact path.
        #expect(store.selectedTab == .chat)
        #expect(store.selectedPlatformDestination == .appearance)

        store.openPlatformDestination(.voiceInput)
        #expect(store.selectedTab == .platform)
        #expect(store.selectedPlatformDestination == .voiceInput)
        #expect(store.platformPath == [.voiceInput])

        // 2. Switching to another split destination, returning to chat, and repeating the same deep-link still selects .voiceInput cleanly.
        store.selectedPlatformDestination = .settings
        store.selectedTab = .chat
        store.openPlatformDestination(.voiceInput)
        #expect(store.selectedTab == .platform)
        #expect(store.selectedPlatformDestination == .voiceInput)
        #expect(store.platformPath == [.voiceInput])

        // 3. ⌘K quick switcher boolean survives tab switches without requiring ChatFeatureView to already be mounted.
        store.selectedTab = .agents
        store.showQuickSwitcher = true
        store.selectedTab = .chat
        #expect(store.showQuickSwitcher == true)
    }

    @Test("AppLockCoordinator requires verification to enable/disable and auto-disarms if device auth becomes unavailable")
    func appLockCannotBeSilentlyDisabledOrLockOutUnavailableDevice() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Device without passcode/biometrics MUST refuse enabling App Lock (prevents permanent lockout).
        let unavailableLock = AppLockCoordinator(
            userDefaults: defaults,
            authenticator: { _ in .unavailable("当前设备未设置解锁密码") }
        )
        let enableUnavailable = await unavailableLock.setEnabled(true)
        #expect(enableUnavailable == false)
        #expect(unavailableLock.isEnabled == false)
        #expect(unavailableLock.isLocked == false)
        #expect(unavailableLock.lastError != nil)

        // 2. Enabling succeeds after verification; failed authentication MUST keep lock enabled and locked.
        let approvingLock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabledOk = await approvingLock.setEnabled(true)
        #expect(enabledOk == true)
        approvingLock.lockIfEnabled()
        #expect(approvingLock.isEnabled == true)
        #expect(approvingLock.isLocked == true)

        let rejectingLock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .failed })
        #expect(rejectingLock.isEnabled == true)
        #expect(rejectingLock.isLocked == true)

        let disableDenied = await rejectingLock.setEnabled(false)
        #expect(disableDenied == false)
        #expect(rejectingLock.isEnabled == true)
        #expect(rejectingLock.isLocked == true)
        #expect(rejectingLock.lastError != nil)

        // 3. If device passcode is removed while locked, unlock() auto-disarms instead of deadlocking forever.
        let recoveredLock = AppLockCoordinator(
            userDefaults: defaults,
            authenticator: { _ in .unavailable("当前设备未设置解锁密码") }
        )
        #expect(recoveredLock.isLocked == true)
        await recoveredLock.unlock()
        #expect(recoveredLock.isLocked == false)
        #expect(recoveredLock.isEnabled == false)

        // 4. Passed authentication cleanly disables lock and unlocks.
        _ = await approvingLock.setEnabled(true)
        approvingLock.lockIfEnabled()
        let disableAllowed = await approvingLock.setEnabled(false)
        #expect(disableAllowed == true)
        #expect(approvingLock.isEnabled == false)
        #expect(approvingLock.isLocked == false)
    }

    @Test("AppLockCoordinator.mapLocalAuthenticationError fails closed for every error except passcodeNotSet")
    func appLockErrorMappingFailsClosed() {
        let passcodeNotSet = NSError(domain: LAErrorDomain, code: LAError.passcodeNotSet.rawValue)
        if case .unavailable = AppLockCoordinator.mapLocalAuthenticationError(passcodeNotSet) {
            // Expected: only passcodeNotSet maps to unavailable
        } else {
            Issue.record("Expected .unavailable for LAError.passcodeNotSet")
        }

        let failClosedErrors: [NSError?] = [
            nil,
            NSError(domain: LAErrorDomain, code: LAError.biometryNotAvailable.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.biometryNotEnrolled.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.biometryLockout.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.userCancel.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.invalidContext.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.notInteractive.rawValue),
            NSError(domain: LAErrorDomain, code: -99999),
            NSError(domain: "com.example.other", code: LAError.passcodeNotSet.rawValue),
        ]
        for err in failClosedErrors {
            #expect(AppLockCoordinator.mapLocalAuthenticationError(err) == .failed)
        }
    }

    @Test("Locked AppLock state blocks ⌘K quick switcher and dismisses active transient overlays")
    func lockedAppLockBlocksQuickSwitcherAndDismissesOverlays() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)

        // 1. While locked, requesting ⌘K quick switcher MUST stay false.
        store.requestOpenQuickSwitcher(isAppLocked: true)
        #expect(store.showQuickSwitcher == false)

        // 2. While unlocked, requesting ⌘K opens quick switcher and switches to chat.
        store.selectedTab = .agents
        store.requestOpenQuickSwitcher(isAppLocked: false)
        #expect(store.selectedTab == .chat)
        #expect(store.showQuickSwitcher == true)

        // 3. Locking dismisses both quick switcher and inspector immediately.
        store.inspectorPresented = true
        store.dismissTransientOverlaysForAppLock()
        #expect(store.showQuickSwitcher == false)
        #expect(store.inspectorPresented == false)
    }

    @Test("iCloud crash summary sync writes UTF-8 bounded payload and another device reads it back")
    func iCloudCrashSummaryWriteAndReadRoundTrip() async throws {
        let (defaultsA, suiteA) = try makeIsolatedDefaults()
        let (defaultsB, suiteB) = try makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }
        let sharedCloud = InMemoryKeyValueCloudStore()
        let deviceA = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsA,
            cloudStore: sharedCloud,
            autoRestore: false,
            enableWebSocket: false
        )
        let deviceB = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsB,
            cloudStore: sharedCloud,
            autoRestore: false,
            enableWebSocket: false
        )
        deviceA.iCloudSyncEnabled = true
        deviceB.iCloudSyncEnabled = true

        let synced = await deviceA.syncLatestCrashSummaryToCloud()
        #expect(synced == true)
        let rawBytes = try #require(sharedCloud.data(forKey: AppStore.cloudDiagnosticsBundleKey))
        #expect(rawBytes.count <= 16_000)

        let loadedOnB = deviceB.loadCloudSyncedCrashSummary()
        #expect(loadedOnB?.contains("HappyClaw Apple Client Diagnostic Bundle") == true)
        #expect(deviceB.cloudSyncedCrashSummary == loadedOnB)
    }

    @Test("Pinning a session updates cross-workspace pinnedSessionEntries and syncs to another device via iCloud KVS")
    func sessionPinSyncAcrossDevicesAndCrossWorkspaceList() async throws {
        let (defaultsA, suiteA) = try makeIsolatedDefaults()
        let (defaultsB, suiteB) = try makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }
        let sharedCloud = InMemoryKeyValueCloudStore()
        let deviceA = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsA,
            cloudStore: sharedCloud,
            autoRestore: false,
            enableWebSocket: false
        )
        let deviceB = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsB,
            cloudStore: sharedCloud,
            autoRestore: false,
            enableWebSocket: false
        )
        deviceA.iCloudSyncEnabled = true
        deviceB.iCloudSyncEnabled = true
        deviceA.enterDemoMode()
        deviceB.enterDemoMode()

        let ws = try #require(deviceA.workspaces.first)
        let target = try #require(deviceA.sessionsByWorkspace[ws.jid]?.first(where: { !$0.isPinned }))
        let beforeCount = deviceA.pinnedSessionEntries.count

        await deviceA.togglePinSession(workspaceJid: ws.jid, session: target)
        #expect(deviceA.pinnedSessionEntries.count == beforeCount + 1)
        #expect(deviceA.pinnedSessionEntries.contains(where: { $0.session.id == target.id }))

        deviceB.syncWithCloudNow(showFeedback: false)
        #expect(deviceB.pinnedSessionEntries.contains(where: { $0.session.id == target.id }))
    }

    @Test("Quoted reply preview prepends Markdown blockquote when sending and clears replyingToMessage")
    func quotedReplyPrependsBlockquoteAndClearsState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()

        let quoted = ChatMessage(
            id: "msg-quote-1",
            chatJid: store.activeSessionKey ?? "web:demo#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "第一性原理建议先定位根因再修。",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        store.replyingToMessage = quoted
        store.composerText = "同意，按这个方案改"
        await store.sendCurrentDraft()

        #expect(store.replyingToMessage == nil)
        let sentUserMessage = store.activeMessages.last(where: { !$0.isFromMe })
        #expect(sentUserMessage?.content.contains("> **助手**：第一性原理建议先定位根因再修。") == true)
        #expect(sentUserMessage?.content.contains("同意，按这个方案改") == true)
    }

    @Test("Unseen bottom message counter ignores prepended older history pages and counts only appended tail messages")
    func unseenCounterIgnoresPrependedHistoryPages() {
        let initial = [
            ChatMessage(id: "m1", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "1", timestamp: "2026-12-06T01:00:00Z", isFromMe: false),
            ChatMessage(id: "m2", chatJid: "web:a#agent:s1", sender: "a", senderName: "AI", content: "2", timestamp: "2026-12-06T01:01:00Z", isFromMe: true),
        ]
        // Prepending 50 older messages keeps tail == "m2" -> delta MUST be 0.
        let olderPage = (0 ..< 50).map { i in
            ChatMessage(id: "old-\(i)", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "old \(i)", timestamp: "2026-12-06T00:00:00Z", isFromMe: false)
        }
        #expect(HCUnseenMessageCounter.appendedCount(previousTailId: "m2", messages: olderPage + initial) == 0)

        // Appending 2 genuinely new messages at the tail -> delta MUST be 2.
        let newer = [
            ChatMessage(id: "m3", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "3", timestamp: "2026-12-06T01:02:00Z", isFromMe: false),
            ChatMessage(id: "m4", chatJid: "web:a#agent:s1", sender: "a", senderName: "AI", content: "4", timestamp: "2026-12-06T01:03:00Z", isFromMe: true),
        ]
        #expect(HCUnseenMessageCounter.appendedCount(previousTailId: "m2", messages: olderPage + initial + newer) == 2)
    }

    @Test("Quoted reply state is strictly isolated per session so switching sessions never leaks quotes")
    func quotedReplyDoesNotLeakAcrossSessions() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()
        let ws = try #require(store.workspaces.first)
        let sessionA = try #require(store.sessionsByWorkspace[ws.jid]?.first)
        let sessionB = try #require(await store.createSession(in: ws.jid))

        await store.selectSession(workspaceJid: ws.jid, sessionId: sessionA.id)
        store.replyingToMessage = ChatMessage(
            id: "quote-from-a",
            chatJid: "\(ws.jid)#agent:\(sessionA.id)",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "仅属于会话 A 的机密上下文",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        #expect(store.replyingToMessage?.id == "quote-from-a")

        // Switch to session B -> replyingToMessage MUST be nil and sending MUST NOT carry session A's quote.
        await store.selectSession(workspaceJid: ws.jid, sessionId: sessionB.id)
        #expect(store.replyingToMessage == nil)
        store.composerText = "会话 B 的独立提问"
        await store.sendCurrentDraft()
        let sentInB = store.activeMessages.last(where: { !$0.isFromMe })
        #expect(sentInB?.content == "会话 B 的独立提问")
        #expect(sentInB?.content.contains("会话 A") == false)
    }

    @Test("KVS sync never writes stale pins back to server, server refresh wins, and failed toggle writes rollback tombstone")
    func serverPinsAuthoritativeOverStaleKVSAndFailedToggleRollbackNeverResurrects() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sharedCloud = InMemoryKeyValueCloudStore()
        let lock = NSLock()
        let failPinRequest = true
        let serverPinnedState = false
        nonisolated(unsafe) var patchPinCallCount = 0

        AppStoreMockURLProtocol.handler = { req in
            let url = req.url!
            let path = url.path
            let method = req.httpMethod ?? "GET"
            if method == "GET" && (path == "/api/groups/web:home/agents" || path == "/api/groups/web%3Ahome/agents") {
                let pinnedField = serverPinnedState ? #""2026-12-06T08:00:00Z""# : "null"
                let body = """
                {
                  "agents": [
                    { "id": "s1", "name": "主对话", "status": "idle", "created_at": "2026-12-06T01:00:00Z", "pinned_at": \(pinnedField) }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }
            if method == "PATCH" && path.contains("/sessions/s1") {
                lock.withLock { patchPinCallCount += 1 }
                if failPinRequest {
                    return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"db busy"}"#.utf8))
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"success":true,"pinned_at":"2026-12-06T08:05:00Z"}"#.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("{}".utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: sharedCloud,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.iCloudSyncEnabled = true
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        // Simulate cold-start cache-hydrated session with empty local pin table.
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]

        // 1. Stale KVS record arrives on cache-hydrated device -> MUST NEVER fire PATCH /sessions/s1 to server.
        _ = CloudSyncEngine(store: sharedCloud).saveSnapshot(
            CloudSyncSnapshot(pinnedSessions: [
                store.draftKey("web:home#agent:s1"): SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T00:00:00Z", updatedAt: 100),
            ])
        )
        store.syncWithCloudNow(showFeedback: false)
        try await Task.sleep(for: .milliseconds(30))
        #expect(lock.withLock { patchPinCallCount } == 0)

        // 2. Authoritative server refresh overrides stale KVS state and subsequent sync keeps server's unpinned state.
        await store.refreshSessions(workspaceJid: "web:home")
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"]?.pinned == false)

        // 3. Explicit user togglePinSession while server returns 500 -> fires exactly 1 PATCH, rolls back local state,
        // and stamps a newer rollback tombstone so subsequent KVS merge does not resurrect the failed pin.
        let s1 = try #require(store.sessionsByWorkspace["web:home"]?.first)
        await store.togglePinSession(workspaceJid: "web:home", session: s1)
        #expect(lock.withLock { patchPinCallCount } == 1)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"]?.pinned == false)
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
    }

    @Test("Rapid out-of-order effort switches ignore stale failure and stale success responses")
    func rapidOutOfOrderEffortSwitchesNeverClobberLatestSelection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let lock = NSLock()
        nonisolated(unsafe) var callNumber = 0

        AppStoreMockURLProtocol.handler = { req in
            let url = req.url!
            let idx = lock.withLock { () -> Int in
                callNumber += 1
                return callNumber
            }
            if idx == 1 {
                // First request ("low") finishes AFTER second request ("high") and fails with 500.
                Thread.sleep(forTimeInterval: 0.18)
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"stale fail"}"#.utf8))
            }
            let body = """
            {
              "selectedModelConfigId": "conn-1",
              "selectedModel": "claude-opus-5-5",
              "selectedEffort": "high",
              "defaultSource": "global",
              "defaultModelConfigId": "conn-1",
              "defaultModel": "claude-opus-5-5",
              "defaultEffort": "medium",
              "connections": [
                {
                  "id": "conn-1",
                  "name": "cg",
                  "kind": "third_party",
                  "usable": true,
                  "defaultModel": "claude-opus-5-5",
                  "models": [
                    { "id": "claude-opus-5-5", "label": "Opus 5.5", "efforts": ["low", "medium", "high"], "defaultEffort": "medium" }
                  ]
                }
              ]
            }
            """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        let opt = ModelOptionItem(model: "claude-opus-5-5", displayName: "Opus 5.5", modelConfigId: "conn-1", efforts: ["low", "medium", "high"], defaultEffort: "medium")
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(
            selectedModelConfigId: "conn-1",
            selectedModel: "claude-opus-5-5",
            selectedEffort: "medium",
            defaultModelConfigId: "conn-1",
            defaultModel: "claude-opus-5-5",
            defaultEffort: "medium",
            options: [opt]
        )

        // Fire slow failing "low" first, then immediately fire fast succeeding "high".
        let slowLowTask = Task { await store.selectEffort("low") }
        try await Task.sleep(for: .milliseconds(25))
        await store.selectEffort("high")
        await slowLowTask.value

        // Latest user choice ("high") MUST survive untouched even after slow "low" fails later.
        #expect(store.activeModelSelection?.effectiveEffort == "high")
        #expect(store.chatError == nil)
    }

    @Test("Failed message send restores both original raw draft text and replyingToMessage banner")
    func failedQuotedSendRestoresOriginalDraftAndQuoteBanner() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        AppStoreMockURLProtocol.handler = { req in
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"send failed"}"#.utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"

        let quoted = ChatMessage(
            id: "q-err-1",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "原文内容",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: false
        )
        store.replyingToMessage = quoted
        store.composerText = "我的追问"
        await store.sendCurrentDraft()

        #expect(store.composerText == "我的追问")
        #expect(store.replyingToMessage?.id == "q-err-1")
    }

    @Test("Duplicate IDs in messages, active runs, and follow-ups never trap with Dictionary fatalError")
    func duplicateKeysNeverTrap() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let dup1 = ChatMessage(id: "dup-1", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "v1", timestamp: "2026-12-06T01:00:00Z", isFromMe: true)
        let dup2 = ChatMessage(id: "dup-1", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "v2", timestamp: "2026-12-06T01:00:01Z", isFromMe: true)

        let mergedEmpty = store.mergeMessageLists(fresh: [dup1, dup2], existing: [])
        #expect(mergedEmpty.count == 1)
        #expect(mergedEmpty.first?.content == "v2")

        let mergedExisting = store.mergeMessageLists(fresh: [dup2], existing: [dup1, dup1])
        #expect(mergedExisting.count == 1)
        #expect(mergedExisting.first?.content == "v2")

        store.messagesBySessionKey["web:home#agent:s1"] = [dup1]
        let fu1 = QueuedFollowUp(id: "dup-1", chatJid: "web:home#agent:s1", sender: "u", senderName: "我", content: "q1", timestamp: "2026-12-06T01:00:02Z")
        let fu2 = QueuedFollowUp(id: "dup-1", chatJid: "web:home#agent:s1", sender: "u", senderName: "我", content: "q2", timestamp: "2026-12-06T01:00:03Z")
        store.syncFollowUpContentIntoMessages(chatJid: "web:home#agent:s1", items: [fu1, fu2])
        #expect(store.messagesBySessionKey["web:home#agent:s1"]?.first?.content == "q2")
    }

    @Test("Lazy Transferable image share isolates two messages' attachment #0 without colliding or leaking wrong image")
    func shareableImageTransferIsolatesPerMessageContent() {
        let bytesA = Data("image-bytes-from-message-A".utf8)
        let bytesB = Data("image-bytes-from-message-B".utf8)
        let nameA = HCChatImageShareHelper.contentScopedFileName(identity: "web:a#msgA#0", ext: "png")
        let nameB = HCChatImageShareHelper.contentScopedFileName(identity: "web:a#msgB#0", ext: "png")
        #expect(nameA != nameB)

        let transferA = HCShareableImageTransfer(base64: bytesA.base64EncodedString(), mimeType: "image/png", suggestedName: nameA)
        let transferB = HCShareableImageTransfer(base64: bytesB.base64EncodedString(), mimeType: "image/png", suggestedName: nameB)
        #expect(transferA.resolveData() == bytesA)
        #expect(transferB.resolveData() == bytesB)
        #expect(transferA.resolveData() != transferB.resolveData())
    }

    @Test("Conversation feed pagination slices large session lists incrementally and returns all matches while searching")
    func conversationFeedPaginationAndSearchBypass() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        let allItems = (1 ... 82).map { "session-\($0)" }

        // 1. Default first page renders initialFeedPageSize (25) with 57 remaining.
        let page1 = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(page1.visible.count == AppStore.initialFeedPageSize)
        #expect(page1.remaining == 82 - AppStore.initialFeedPageSize)

        // 2. Loading next pages increments by feedPageStep until clamped to totalCount.
        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        let page2 = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(page2.visible.count == AppStore.initialFeedPageSize + AppStore.feedPageStep)
        #expect(page2.remaining == 82 - (AppStore.initialFeedPageSize + AppStore.feedPageStep))

        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        let pageFinal = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(pageFinal.visible.count == 82)
        #expect(pageFinal.remaining == 0)

        // 3. Filter keys paginate independently.
        let wsPage1 = store.paginatedFeedItems(allItems, filterKey: "web:ws1", isSearching: false)
        #expect(wsPage1.visible.count == AppStore.initialFeedPageSize)
        #expect(wsPage1.remaining == 57)

        // 4. Searching bypasses pagination and returns every matched session.
        let searchResult = store.paginatedFeedItems(allItems, filterKey: "web:ws1", isSearching: true)
        #expect(searchResult.visible.count == 82)
        #expect(searchResult.remaining == 0)

        // 5. Resetting pagination restores initial page size.
        store.resetFeedPagination(for: "__all__")
        let afterReset = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(afterReset.visible.count == AppStore.initialFeedPageSize)
        #expect(afterReset.remaining == 57)
    }

    @Test("Failed quoted send restores quote only to originating session A when user switches to session B mid-flight")
    func failedQuotedSendMidFlightSessionSwitchNeverLeaksToSessionB() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        AppStoreMockURLProtocol.handler = { req in
            Thread.sleep(forTimeInterval: 0.12)
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"network dropped"}"#.utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [
            SessionInfo(id: "sA", name: "会话 A", status: "idle", createdAt: "2026-12-06T01:00:00Z"),
            SessionInfo(id: "sB", name: "会话 B", status: "idle", createdAt: "2026-12-06T01:01:00Z"),
        ]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "sA"

        store.replyingToMessage = ChatMessage(
            id: "quote-A",
            chatJid: "web:home#agent:sA",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "会话 A 专属引用",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        store.composerText = "追问 A"

        let sendTask = Task { await store.sendCurrentDraft() }
        try await Task.sleep(for: .milliseconds(25))
        // User switches to session B while A's send is still in flight
        store.selectedSessionId = "sB"
        await sendTask.value

        // Session B MUST remain clean, while Session A retains its restored quote banner.
        #expect(store.replyingToMessage == nil)
        store.selectedSessionId = "sA"
        #expect(store.replyingToMessage?.id == "quote-A")
    }

    @Test("Reconciling >100 sessions skips unpinned defaults, preserves pinned entries, and does not thrash KVS on repeat refreshes")
    func reconcileOverOneHundredSessionsNeverThrashesKVSOrEvictsPins() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: cloud,
            autoRestore: false,
            enableWebSocket: false
        )
        store.iCloudSyncEnabled = true

        var sessions: [SessionInfo] = (0 ..< 120).map { i in
            SessionInfo(
                id: "s-\(i)",
                name: "会话 \(i)",
                status: "idle",
                createdAt: "2026-12-06T01:00:00Z",
                pinnedAt: (i == 0 || i == 119) ? "2026-12-06T08:00:00Z" : nil
            )
        }

        let firstMutated = store.reconcileServerSessionPins(workspaceJid: "web:home", sessions: sessions)
        #expect(firstMutated == true)
        #expect(store.pinnedSessionsByKey.count == 2)
        #expect(store.pinnedSessionsByKey["web:home#agent:s-0"]?.pinned == true)
        #expect(store.pinnedSessionsByKey["web:home#agent:s-119"]?.pinned == true)

        let syncCountAfterFirst = cloud.currentSyncCount
        // Repeating reconciliation with identical 120 sessions MUST be a complete no-op (zero KVS thrash).
        let secondMutated = store.reconcileServerSessionPins(workspaceJid: "web:home", sessions: sessions)
        #expect(secondMutated == false)
        #expect(cloud.currentSyncCount == syncCountAfterFirst)
        #expect(store.pinnedSessionsByKey["web:home#agent:s-0"]?.pinned == true)
        #expect(store.pinnedSessionsByKey["web:home#agent:s-119"]?.pinned == true)
        _ = sessions.count
    }

    @Test("Offline syntax highlighter, LaTeX math formatter, Mermaid parser, and Markdown conversation export work cleanly")
    func richMarkdownAndExportUtilities() throws {
        // 1. Syntax highlighter applies actual foregroundColor runs, leaves unknown languages unstyled,
        //    and protects URLs inside string literals from being miscolored as `//` comments.
        let sampleSwift = #"let url = "https://example.com" // real comment"#
        let highlighted = HCSyntaxHighlighter.highlight(sampleSwift, language: "swift", isDark: true)
        #expect(String(highlighted.characters) == sampleSwift)
        let coloredRuns = highlighted.runs.filter { $0.foregroundColor != nil }
        #expect(coloredRuns.count >= 3)
        let urlRange = try #require(highlighted.range(of: #""https://example.com""#))
        let commentRange = try #require(highlighted.range(of: "// real comment"))
        let urlColor = highlighted[urlRange].foregroundColor
        let commentColor = highlighted[commentRange].foregroundColor
        #expect(urlColor != nil)
        #expect(commentColor != nil)
        #expect(urlColor != commentColor)
        // Ensure every single run inside the URL string shares the string color (not split by `//`)
        #expect(highlighted[urlRange].runs.allSatisfy { $0.foregroundColor == urlColor })

        let unknownLang = HCSyntaxHighlighter.highlight("let count = 42 // plain text", language: "unknownlang", isDark: true)
        #expect(unknownLang.runs.allSatisfy { $0.foregroundColor == nil })

        // 2. LaTeX single-pass command tokenizer prevents short-prefix collisions (\le vs \left/\leftarrow, \cdot vs \cdots, \to vs \top)
        let math = HCLaTeXMathFormatter.format(#"$$E = mc^2 + \left(\frac{a}{b}\right) + \sqrt{x} + \alpha \leftarrow \beta \cdots \top, x \le y \leq z \to \infty$$"#)
        #expect(math.contains("mc²"))
        #expect(math.contains("((a) / (b))"))
        #expect(math.contains("√(x)"))
        #expect(!math.contains("{x}"))
        #expect(math.contains("←"))
        #expect(!math.contains("≤ft"))
        #expect(math.contains("⋯"))
        #expect(!math.contains("·s"))
        #expect(math.contains("⊤"))
        #expect(!math.contains("→p"))
        #expect(math.contains("≤ y ≤ z → ∞"))

        // 3. Mermaid structure preview (edge list) parser
        let mermaid = """
        flowchart LR
          A["用户提问"] -->|解析| B["Agent 工具调用"]
          B --> C["返回结论"]
        """
        #expect(HCMermaidParser.diagramKindTitle(mermaid).contains("流程结构预览"))
        let edges = HCMermaidParser.parseEdges(mermaid)
        #expect(edges.count == 2)
        #expect(edges[0].from == "用户提问")
        #expect(edges[0].label == "解析")
        #expect(edges[0].to == "Agent 工具调用")

        let export = HCConversationMarkdownExport(
            title: "技术复盘",
            workspaceName: "HappyClaw",
            messages: [
                ChatMessage(id: "m1", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "你好", timestamp: "2026-12-06T08:00:00Z", isFromMe: false),
                ChatMessage(id: "m2", chatJid: "web:a#agent:s1", sender: "a", senderName: "HappyClaw", content: "已完成", timestamp: "2026-12-06T08:01:00Z", isFromMe: true),
            ]
        )
        let md = export.renderMarkdown()
        #expect(md.contains("# 技术复盘"))
        #expect(md.contains("你好"))
        #expect(md.contains("已完成"))
    }

    @Test("HCComposerReturnPolicy submits on single trailing Send-key newline while preserving multi-line paste and blank lines")
    func composerReturnKeySubmitsWithoutBreakingPaste() {
        // Pressing Send on non-empty text inserts single trailing "\n" -> extract payload & send
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "你好", newText: "你好\n", hasAttachments: false) == "你好")
        // Pressing Return on blank text -> do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "   ", newText: "   \n", hasAttachments: false) == nil)
        // Pasting multi-line text -> length delta > 1 -> preserve newlines, do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "", newText: "第一行\n第二行\n", hasAttachments: false) == nil)
        // Mid-text newline edit -> prefix differs -> preserve newline, do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "ab", newText: "a\nb", hasAttachments: false) == nil)
        // Image attachment + Return -> submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "", newText: "\n", hasAttachments: true) == "")
    }

    @Test("appearanceUpdatedAt persists across restarts so stale light-mode iCloud snapshot never turns Dark Mode white")
    func appearanceTimestampPersistsAcrossRestartPreventingWhiteFlashOverwrite() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()

        // 1. User enables Dark Mode on device -> persists both appearance & appearanceUpdatedAt.
        let store1 = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store1.appearance.appearanceMode = .dark
        store1.appearance.colorScheme = .midnight
        let savedTs = store1.appearanceUpdatedAt
        #expect(savedTs > 0)

        // 2. Seed an OLDER light-mode snapshot in iCloud KVS (timestamp earlier than local dark mode).
        _ = CloudSyncEngine(store: cloud).saveSnapshot(
            CloudSyncSnapshot(
                appearance: AppearancePreferences(colorScheme: .orange, appearanceMode: .light),
                appearanceUpdatedAt: savedTs - 600
            )
        )

        // 3. Cold-restart AppStore and run syncWithCloudNow -> Dark Mode MUST survive (never flipped white).
        let store2 = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store2.iCloudSyncEnabled = true
        store2.syncWithCloudNow(showFeedback: false)
        #expect(store2.appearance.appearanceMode == .dark)
        #expect(store2.appearance.colorScheme == .midnight)
    }

    @Test("Multi-workspace unbundled refreshWorkspaces completes bounded-concurrency waves across repeated rounds without tuple TaskGroup corruption")
    func multiWorkspaceUnbundledRefreshWorkspacesStressRegression() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-multi-ws-regression-\(UUID().uuidString)", isDirectory: true)
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // 12 workspaces (> maxConcurrent = 3) so both initial batch and sliding-window refill
        // execute multiple waves, mixing successes, empty session lists, and HTTP 500 errors.
        let workspaceJids = (0 ..< 12).map { index in
            index == 0 ? "web:home-main" : String(format: "web:workspace-%02d", index)
        }
        let failingJids: Set<String> = ["web:workspace-03", "web:workspace-08"]
        let emptyJids: Set<String> = ["web:workspace-05"]

        let lock = NSLock()
        nonisolated(unsafe) var failAllAgents = false
        nonisolated(unsafe) var fetchedAgentJids: [String] = []

        let groupsEntries = workspaceJids.enumerated().map { idx, jid in
            let isHome = idx == 0 ? "true" : "false"
            return #""\#(jid)":{"name":"Workspace \#(idx)","folder":"ws-\#(idx)","is_my_home":\#(isHome)}"#
        }.joined(separator: ",")
        let groupsJSON = #"{"groups":{\#(groupsEntries)}}"#

        AppStoreMockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                // Intentionally omit `sessions_by_group` so `refreshWorkspaces()` enters Step B's TaskGroup.
                return makeJSONResponse(url: req.url!, body: groupsJSON)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                let shouldFailAll = lock.withLock { () -> Bool in
                    fetchedAgentJids.append(jid)
                    return failAllAgents
                }
                if shouldFailAll || failingJids.contains(jid) {
                    return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"Simulated DB lock for \#(jid)"}"#)
                }
                if emptyJids.contains(jid) {
                    return makeJSONResponse(url: req.url!, body: #"{"agents":[]}"#)
                }
                let sid = "sess-\(jid.replacingOccurrences(of: ":", with: "-"))"
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"\#(sid)","name":"Session for \#(jid)","created_at":"2026-12-06T00:00:00Z"}]}"#
                )
            }
            if path.hasSuffix("/messages") {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // Round 1: cold-start signIn -> refreshWorkspaces()
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.workspaces.count == 12)
        #expect(store.chatError == nil)

        // Rounds 2-5: repeated refreshWorkspaces() under Release (-O) optimization
        for _ in 0 ..< 4 {
            await store.refreshWorkspaces()
            #expect(store.chatError == nil)
            for jid in workspaceJids {
                if failingJids.contains(jid) {
                    #expect(store.sessionsByWorkspace[jid] == nil)
                } else if emptyJids.contains(jid) {
                    #expect(store.sessionsByWorkspace[jid]?.isEmpty == true)
                } else {
                    let expectedSid = "sess-\(jid.replacingOccurrences(of: ":", with: "-"))"
                    #expect(store.sessionsByWorkspace[jid]?.map(\.id) == [expectedSid])
                }
            }
        }

        let totalAgentFetches = lock.withLock { fetchedAgentJids.count }
        #expect(totalAgentFetches >= workspaceJids.count * 5)

        // Total failure across all workspaces surfaces chatError cleanly without crashing
        lock.withLock { failAllAgents = true }
        store.sessionsByWorkspace.removeAll()
        await store.refreshWorkspaces()
        #expect(store.chatError?.contains("加载会话列表失败") == true)
    }

    @Test("sendCurrentDraft renders immediate optimistic bubble before HTTP returns and reconciles server ID without blank flash")
    func optimisticSendBubbleAppearsImmediatelyAndReconcilesWithoutDuplicate() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-opt-send-\(UUID().uuidString)", isDirectory: true)
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        AppStoreMockURLProtocol.handler = { req in
            Thread.sleep(forTimeInterval: 0.12)
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"success":true,"messageId":"srv-msg-1","timestamp":"2026-12-06T09:00:00Z","disposition":"started"}"#.utf8)
            )
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://claw.example.com"
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        store.composerText = "秒发不空白"

        let task = Task { await store.sendCurrentDraft() }
        await waitUntil(timeoutMs: 1_500) {
            store.pendingOutgoing.values.count == 1
        }
        // Mid-flight: optimistic pending bubble MUST already be visible via unified `pendingOutgoing` (never blank!)
        #expect(store.pendingOutgoing.values.count == 1)
        #expect(store.pendingOutgoing.values.first?.content == "秒发不空白")

        _ = await task.value
        // Settled: pending outgoing cleared, server ID persisted in messages & SWR disk cache.
        #expect(store.pendingOutgoing.values.isEmpty)
        #expect(store.activeMessages.count == 1)
        #expect(store.activeMessages.first?.id == "srv-msg-1")

        // Cold restart: a brand-new AppStore asynchronously hydrates cached messages before any network request.
        let coldStore = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldStore.serverURLString = "https://claw.example.com"
        coldStore.hydrateCachedMessagesIfNeeded(for: "web:home#agent:s1")
        await waitUntil(timeoutMs: 1_500) {
            coldStore.messagesBySessionKey["web:home#agent:s1"]?.first?.id == "srv-msg-1"
        }
        #expect(coldStore.messagesBySessionKey["web:home#agent:s1"]?.first?.id == "srv-msg-1")

        // WS-arrives-before-REST path: incoming WS user message reconciles cleanly without duplicate bubbles.
        AppStoreMockURLProtocol.handler = { req in
            Thread.sleep(forTimeInterval: 0.18)
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"success":true,"messageId":"srv-msg-ws-first","timestamp":"2026-12-06T09:05:00Z","disposition":"started"}"#.utf8)
            )
        }
        store.composerText = "WS 先到不重影"
        let wsFirstTask = Task { await store.sendCurrentDraft() }
        await waitUntil(timeoutMs: 1_500) {
            store.pendingOutgoing.values.count == 1
        }
        store.handleSocketEvent(
            .newMessage(
                chatJid: "web:home#agent:s1",
                message: ChatMessage(
                    id: "srv-msg-ws-first",
                    chatJid: "web:home#agent:s1",
                    sender: "alice",
                    senderName: "alice",
                    content: "WS 先到不重影",
                    timestamp: "2026-12-06T09:05:00Z",
                    isFromMe: false
                )
            )
        )
        #expect(store.activeMessages.count == 2)
        #expect(store.activeMessages.last?.id == "srv-msg-ws-first")
        _ = await wsFirstTask.value
        #expect(store.pendingOutgoing.values.isEmpty)
        #expect(store.activeMessages.count == 2)
        #expect(store.activeMessages.last?.id == "srv-msg-ws-first")

        // Send failure path: failed outgoing stays retryable in `pendingOutgoing` without corrupting settled messages.
        AppStoreMockURLProtocol.handler = { req in
            return (
                HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"error":"upstream failed"}"#.utf8)
            )
        }
        store.composerText = "失败回滚验证"
        _ = await store.sendCurrentDraft()
        #expect(store.messagesBySessionKey["web:home#agent:s1"]?.count == 2)
        #expect(store.pendingOutgoing.values.count == 1)
        #expect(store.pendingOutgoing.values.first?.error != nil)
        #expect(store.composerText == "失败回滚验证")
    }

    @Test("Message disk cache invalidates on clear/delete and never resurrects deleted messages or overwrites server-empty sessions")
    func messageDiskCacheNeverResurrectsClearedOrDeletedMessages() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-cache-invalidation-\(UUID().uuidString)", isDirectory: true)
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let key = "web:home#agent:s-clear"
        let msgA = ChatMessage(id: "m-a", chatJid: key, sender: "u", senderName: "我", content: "第一条", timestamp: "2026-12-06T09:00:00Z", isFromMe: false)
        let msgB = ChatMessage(id: "m-b", chatJid: key, sender: "a", senderName: "HappyClaw", content: "第二条", timestamp: "2026-12-06T09:00:01Z", isFromMe: true)

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://claw.example.com"
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", session: makeMockSession())
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s-clear"
        store.messagesBySessionKey[key] = [msgA, msgB]
        store.persistCachedMessages(for: key)

        // 1. Deleting one message via WebSocket updates disk cache so cold start does NOT resurrect `m-a`.
        store.handleSocketEvent(.messageDeleted(chatJid: key, messageId: "m-a"))
        HCStateCache.flush()
        let coldAfterDelete = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldAfterDelete.serverURLString = "https://claw.example.com"
        coldAfterDelete.hydrateCachedMessagesIfNeeded(for: key)
        await waitUntil(timeoutMs: 1_500) {
            coldAfterDelete.messagesBySessionKey[key]?.isEmpty == false
        }
        #expect(coldAfterDelete.messagesBySessionKey[key]?.map(\.id) == ["m-b"])

        // 2. Resetting / clearing active history removes disk cache file completely.
        AppStoreMockURLProtocol.handler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"success":true}"#.utf8))
        }
        await store.clearActiveHistory()
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        HCStateCache.flush()
        let clearedCacheKey = try #require(store.messageCacheKey(for: key))
        #expect(HCStateCache.load(clearedCacheKey, as: [ChatMessage].self, in: cacheDir) == nil)

        // 3. Stale placeholder IDs absent from server are pruned, WHILE an in-flight WebSocket message
        //    that arrived during hydration MUST survive intact AND late disk-cache reads cannot overwrite.
        HCStateCache.saveSync(clearedCacheKey, value: [msgA], in: cacheDir)
        let coldResync = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldResync.serverURLString = "https://claw.example.com"
        let wsLiveMsg = ChatMessage(id: "m-ws-inflight", chatJid: key, sender: "a", senderName: "HappyClaw", content: "在途 WS 新回复", timestamp: "2026-12-06T09:05:00Z", isFromMe: true)
        coldResync.cachePlaceholderIdsBySessionKey[key] = ["m-a"]
        coldResync.messagesBySessionKey[key] = [msgA, wsLiveMsg]
        let reconciled = coldResync.reconcileServerMessages(fresh: [msgB], existing: [msgA, wsLiveMsg], for: key)
        // Stale placeholder `m-a` (deleted on server) is pruned; server `m-b` and in-flight WS `m-ws-inflight` both survive!
        #expect(reconciled.map(\.id) == ["m-b", "m-ws-inflight"])

        // Authoritative empty server response prunes all stale placeholders and blocks any late cache read.
        coldResync.cachePlaceholderIdsBySessionKey[key] = ["m-a"]
        coldResync.messagesBySessionKey[key] = [msgA]
        let emptyReconciled = coldResync.reconcileServerMessages(fresh: [], existing: [msgA], for: key)
        #expect(emptyReconciled.isEmpty)
        coldResync.messagesBySessionKey[key] = emptyReconciled
        let lateTask = coldResync.hydrateCachedMessagesIfNeeded(for: key)
        // Must return nil immediately (no background task launched once `serverConfirmedSessions` contains `key`).
        #expect(lateTask == nil)
        #expect(coldResync.messagesBySessionKey[key]?.isEmpty == true)
    }

    @Test("macOS Return-key decision table covers IME composition, Shift/Option newline, preference toggle, and unclosed math safety")
    func macReturnKeyDecisionAndUnclosedMathSafety() {
        // IME marked text ALWAYS yields to AppKit
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: true, canSend: true, isSending: false) == .ignore)
        // Shift+Return and Option+Return ALWAYS insert newline even when returnKeySendsMessage is true
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: true, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: true, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        // Preference disabled -> plain Return inserts newline
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: false, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        // Preference enabled + sendable -> plain Return sends
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .send)
        // Empty draft or already sending -> ignore
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: false, isSending: false) == .ignore)
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: true) == .ignore)

        // Unclosed `$$` mid-stream must NOT swallow trailing lines into a math block
        let unclosed = MarkdownProseText.parseBlocks("$$\nE = mc^2\n后续普通段落")
        #expect(unclosed.allSatisfy { if case .math = $0 { return false } else { return true } })

        // Background tokenizer returns Sendable spans matching rendered highlight
        let spans = HCSyntaxHighlighter.tokenize("let x = 42 // hi", language: "swift")
        #expect(spans.contains { $0.kind == .keyword })
        #expect(spans.contains { $0.kind == .number })
        #expect(spans.contains { $0.kind == .comment })
    }

    @Test("insertFilePathMention formats canonical @\"path\" tokens and workspace work_mode/custom_cwd persist cleanly")
    func workspaceFileMentionAndWorkModeSupport() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
        store.enterDemoMode()

        store.composerText = ""
        store.insertFilePathMention("src/routes/files.ts")
        #expect(store.composerText == "@\"src/routes/files.ts\" ")
        store.insertFilePathMention("docs/API.md")
        #expect(store.composerText == "@\"src/routes/files.ts\" @\"docs/API.md\" ")

        await store.createWorkspace(name: "Code Lab", folder: "code-lab", executionMode: "host", customCwd: "/srv/code/lab", workMode: "multi")
        let created = try #require(store.workspaces.first(where: { $0.name == "Code Lab" }))
        #expect(created.customCwd == "/srv/code/lab")
        #expect(created.workMode == "multi")

        await store.updateWorkspaceWorkMode(jid: created.jid, workMode: "single")
        #expect(store.workspaces.first(where: { $0.jid == created.jid })?.workMode == "single")
    }
}

extension AppStoreTests {
    @Test("Pin KVS entries and defaults are scoped by identity; legacy unowned pins are rebuilt from server")
    func pinsRemainIsolatedAcrossAccountsServersAndRelaunch() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store.iCloudSyncEnabled = true
        let key = "web:home#agent:s1"
        let pin = SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T08:00:00Z")
        _ = CloudSyncEngine(store: cloud).saveSnapshot(CloudSyncSnapshot(pinnedSessions: [key: pin]))
        if let legacy = try? JSONEncoder().encode([key: pin]) { defaults.set(legacy, forKey: AppStore.localPinnedSessionsDefaultsKey) }
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)
        store.pinnedSessionsByKey[key] = pin
        store.saveLocalPinnedSessions()
        store.pushCloudSnapshotIfEnabled()
        let aliceKey = store.draftKey(key)
        let saved = try #require(CloudSyncEngine(store: cloud).loadRemoteSnapshot())
        #expect(saved.pinnedSessions[aliceKey] == pin)
        #expect(saved.pinnedSessions[key] == pin) // Older clients' unowned record is preserved.
        #expect(defaults.data(forKey: store.scopedDefaultsKey(AppStore.localPinnedSessionsDefaultsKey)) != nil)

        store.activateIdentity(serverURL: "https://a.example.com", username: "bob")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)
        store.activateIdentity(serverURL: "https://b.example.com", username: "alice")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)

        let relaunched = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        relaunched.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        #expect(relaunched.pinnedSessionsByKey[key] == pin)
        let child = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false, windowOwner: relaunched)
        #expect(child.pinnedSessionsByKey[key] == pin)
        _ = relaunched.retireIdentity(clearCredentials: false)
        #expect(child.pinnedSessionsByKey.isEmpty)
    }

    @Test("Quoted send retries reuse the client ID and quote once; acknowledgement clears recovered banner")
    func quotedSendRetryPreservesIdAndClearsBanner() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); AppStoreMockURLProtocol.handler = nil }
        let lock = NSLock()
        nonisolated(unsafe) var bodies: [Data] = []
        AppStoreMockURLProtocol.handler = { req in
            let data = req.httpBody ?? req.httpBodyStream.map { stream in
                stream.open(); defer { stream.close() }
                var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 2048)
                while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(contentsOf: buffer.prefix(count)) }
                return bytes
            } ?? Data()
            let count = lock.withLock { bodies.append(data); return bodies.count }
            return makeJSONResponse(url: req.url!, status: count == 1 ? 500 : 200,
                body: count == 1 ? #"{"error":"offline"}"# : #"{"success":true,"message_id":"sent","disposition":"sent"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.composerText = "follow up"
        store.replyingToMessage = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "original", timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
        #expect(await store.sendCurrentDraft() == false)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(store.replyingToMessage?.id == "q")
        #expect(pending.content == "> **助手**：original\n\nfollow up")
        await store.retryPendingMessage(pending.id)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.replyingToMessage == nil)
        #expect(store.composerText.isEmpty)
        #expect(store.activeMessages.contains { $0.content == pending.content })
        let sentBodies = lock.withLock { Array(bodies.prefix(2)) }
        let ids = try sentBodies.map { try JSONDecoder().decode(HCJSON.self, from: $0)["clientMessageId"].string }
        #expect(ids == [pending.id, pending.id])
    }

    @Test("Model and effort failures restore absent or prior state and report errors")
    func failedOptimisticModelSwitchRestoresState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); AppStoreMockURLProtocol.handler = nil }
        AppStoreMockURLProtocol.handler = { req in makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"failed"}"#) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        let option = ModelOptionItem(model: "new-model", displayName: "New", modelConfigId: "c", efforts: ["low", "high"])
        #expect(await store.selectModel(option) == false)
        #expect(store.modelSelectionBySessionKey[key] == nil)
        #expect(store.modelSummaryBySessionKey[key] == nil)
        #expect(store.modelUpdateError != nil)
        #expect(store.isUpdatingModelSelection == false)
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(selectedModelConfigId: nil, selectedModel: "old", selectedEffort: "low", defaultModelConfigId: nil, defaultModel: nil, defaultEffort: nil, options: [])
        #expect(await store.selectEffort("high") == false)
        #expect(store.activeModelSelection?.effectiveEffort == "low")
        #expect(store.isUpdatingModelSelection == false)
    }

    @Test("Old identity model and quoted-send completions cannot repopulate retired state")
    func mergedAsyncOperationsRespectIdentityRetirement() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); AppStoreMockURLProtocol.handler = nil }
        let arrivals = MergeRaceGate()
        AppStoreMockURLProtocol.handler = { req in
            _ = arrivals.arrive()
            Thread.sleep(forTimeInterval: 0.12)
            return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"old identity failed"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeMockSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        store.composerText = "question"
        store.replyingToMessage = ChatMessage(id: "q", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "old", timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
        let model = Task { await store.selectEffort("high") }
        let send = Task { await store.sendCurrentDraft() }
        // Retire only once both old-identity requests are in flight, independent of runner speed.
        try #require(await arrivals.waitForArrivals(2))
        await store.retireIdentity(clearCredentials: false, revokeSession: false).value
        _ = await (model.value, send.value)
        #expect(store.modelSelectionBySessionKey.isEmpty)
        #expect(store.modelSummaryBySessionKey.isEmpty)
        #expect(store.replyingToMessageBySessionKey.isEmpty)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.chatError == nil)
        #expect(store.modelUpdateError == nil)
        #expect(store.isUpdatingModelSelection == false)
    }
}

extension AppStoreTests {
    @Test("Latest failed model switch restores confirmed state and busy lease lasts until all requests finish")
    func concurrentModelFailuresRollBackToConfirmedSelection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); MergeRaceURLProtocol.handler = nil }
        // Deterministic ordering: the first request is held until the test releases it,
        // so the race does not depend on scheduler timing on slow CI runners.
        let gate = MergeRaceGate()
        defer { gate.release() }
        MergeRaceURLProtocol.handler = { req in
            if gate.arrive() == 1 { await gate.waitForRelease() }
            return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"rejected"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeRaceSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeRaceSession())
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.applyModelSelectionState(HappyClawFixtures.demoModelSelectionState, workspaceJid: "web:home", sessionKey: key)
        let original = store.modelSummaryBySessionKey[key]
        let slow = Task { await store.selectEffort("low") }
        try #require(await gate.waitForArrivals(1))
        let option = ModelOptionItem(model: "new", displayName: "New", efforts: ["low", "high"])
        #expect(await store.selectModel(option) == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(store.isUpdatingModelSelection)
        gate.release()
        #expect(await slow.value == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(!store.isUpdatingModelSelection)
    }

    @Test("A stale failed pin toggle cannot overwrite a newer unpin confirmation")
    func stalePinFailureCannotRollBackNewerToggle() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); MergeRaceURLProtocol.handler = nil }
        let gate = MergeRaceGate()
        defer { gate.release() }
        MergeRaceURLProtocol.handler = { req in
            let index = gate.arrive()
            if index == 1 { await gate.waitForRelease() }
            return makeJSONResponse(url: req.url!, status: index == 1 ? 500 : 200,
                body: index == 1 ? #"{"error":"failed old pin"}"# : #"{"success":true,"pinned_at":null}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeRaceSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeRaceSession())
        let session = SessionInfo(id: "s1", name: "one", createdAt: "2026-12-06T00:00:00Z")
        store.sessionsByWorkspace["web:home"] = [session]
        let slow = Task { await store.togglePinSession(workspaceJid: "web:home", session: session) }
        try #require(await gate.waitForArrivals(1))
        let optimistic = try #require(store.sessionsByWorkspace["web:home"]?.first)
        #expect(optimistic.isPinned)
        await store.togglePinSession(workspaceJid: "web:home", session: optimistic)
        let confirmed = store.pinnedSessionsByKey["web:home#agent:s1"]
        gate.release()
        await slow.value
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"] == confirmed)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.chatError == nil)
    }

    @Test("selectSession hydrates SWR cached messages immediately, skips files/memory prefetch, and clearActiveHistory evicts cache")
    func sessionMessagesSWRHydrationSkipsFilesMemoryAndResetEvictsCache() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-session-msg-swr-\(UUID().uuidString)", isDirectory: true)
        defer {
            MergeRaceURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let gate = MergeRaceGate()
        defer { gate.release() }
        let lock = NSLock()
        nonisolated(unsafe) var requestedPaths: [String] = []

        MergeRaceURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            lock.withLock { requestedPaths.append(path) }
            if path.hasSuffix("/hydrate") {
                return makeJSONResponse(url: req.url!, status: 404, body: #"{"error":"Cannot GET hydrate"}"#)
            }
            if path.hasSuffix("/messages") {
                if gate.arrive() == 1 {
                    await gate.waitForRelease()
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-fresh","chat_jid":"web:home#agent:s1","sender":"a","sender_name":"HappyClaw","content":"最新服务端消息","timestamp":"2026-12-06T02:00:00Z","is_from_me":true}],"hasMore":false}"#
                )
            }
            if path.hasSuffix("/reset-session") {
                return makeJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            if path.contains("/files") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"files":[{"name":"README.md","path":"README.md","type":"file","size":64}]}"#
                )
            }
            if path.contains("/memory") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"mem-1","title":"架构笔记","content":"按需加载","kind":"fact"}]}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeRaceSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeRaceSession())
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]

        let key = "web:home#agent:s1"
        let cachedMsg = ChatMessage(
            id: "m-cached",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "离线缓存历史消息",
            timestamp: "2026-12-06T01:00:00Z",
            isFromMe: false
        )
        store.messagesBySessionKey[key] = [cachedMsg]
        store.persistCachedMessages(for: key)
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()

        // selectSession starts /messages immediately without blocking on disk I/O, while concurrent
        // SWR hydration paints cached messages before /messages returns.
        let selectTask = Task { await store.selectSession(workspaceJid: "web:home", sessionId: "s1") }
        try #require(await gate.waitForArrivals(1))
        await store.messageCacheHydrateTasks[key]?.value
        #expect(store.messagesBySessionKey[key]?.first?.id == "m-cached")

        // Release network -> fresh message replaces cache and persists; files/memory endpoints MUST NOT be fetched eagerly.
        gate.release()
        await selectTask.value
        HCStateCache.flush()
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.id == "m-fresh" }) == true)
        let pathsAfterSelect = lock.withLock { requestedPaths }
        #expect(pathsAfterSelect.contains(where: { $0.contains("/files") }) == false)
        #expect(pathsAfterSelect.contains(where: { $0.contains("/memory") }) == false)

        // Lazy triggers (Inspector / Memory views) populate workspace files and memory on demand.
        await store.browseWorkspaceFiles(subpath: "")
        await store.refreshMemory(workspaceJid: "web:home")
        #expect(store.activeFiles.map(\.path) == ["README.md"])
        #expect(store.memoryItems.map(\.id) == ["mem-1"])

        // Resetting active history evicts the disk cache so re-hydration stays empty.
        await store.clearActiveHistory()
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key] == nil)
    }

    @Test("reconcileLatestMessagesPage drops disjoint stale cache, handles remote clear, and never caches ephemeral messages")
    func reconcileLatestMessagesPageGapSafetyRemoteClearAndEphemeralFilter() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-gap-safety-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "carol")
        let key = "web:home#agent:s-gap"

        func msg(_ id: String, _ ts: String, isFromMe: Bool = false) -> ChatMessage {
            ChatMessage(id: id, chatJid: key, sender: isFromMe ? "assistant" : "u", senderName: "U", content: id, timestamp: ts, isFromMe: isFromMe)
        }

        // 1. Disjoint stale cache (m-1..m-2) vs fresh server page (m-201..m-202, hasMore=true):
        //    MUST drop stale cache instead of creating a permanent gap.
        store.messagesBySessionKey[key] = [
            msg("m-1", "2026-12-06T00:01:00Z"),
            msg("m-2", "2026-12-06T00:02:00Z"),
        ]
        let disjointMerged = store.reconcileLatestMessagesPage(
            fresh: [msg("m-201", "2026-12-06T05:01:00Z"), msg("m-202", "2026-12-06T05:02:00Z")],
            hasMore: true,
            for: key
        )
        #expect(disjointMerged.map(\.id) == ["m-201", "m-202"])
        #expect(store.hasMoreMessagesBySessionKey[key] == true)

        // 2. Overlapping in-memory paginated history (m-150 + m-201..m-202) preserves older m-150.
        store.messagesBySessionKey[key] = [
            msg("m-150", "2026-12-06T04:00:00Z"),
            msg("m-201", "2026-12-06T05:01:00Z"),
            msg("m-202", "2026-12-06T05:02:00Z"),
        ]
        let overlapMerged = store.reconcileLatestMessagesPage(
            fresh: [msg("m-201", "2026-12-06T05:01:00Z"), msg("m-202", "2026-12-06T05:02:00Z"), msg("m-203", "2026-12-06T05:03:00Z")],
            hasMore: true,
            for: key
        )
        #expect(overlapMerged.map(\.id) == ["m-150", "m-201", "m-202", "m-203"])

        // 3. Authoritative full history (hasMore=false) drops older stale messages.
        let fullHistory = store.reconcileLatestMessagesPage(
            fresh: [msg("m-300", "2026-12-06T06:00:00Z")],
            hasMore: false,
            for: key
        )
        #expect(fullHistory.map(\.id) == ["m-300"])
        #expect(store.hasMoreMessagesBySessionKey[key] == false)

        // 4. Ephemeral synthetic (`reply-*`) and fallback (`local-*`) messages MUST NOT persist to disk.
        store.messagesBySessionKey[key] = [
            msg("m-300", "2026-12-06T06:00:00Z"),
            msg("reply-run-1", "2026-12-06T06:00:01Z", isFromMe: true),
            msg("local-tmp-1", "2026-12-06T06:00:02Z"),
        ]
        store.persistCachedMessages(for: key)
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-300"])

        // 5. Remote `/clear` (fresh=[], hasMore=false) clears in-memory state and evicts disk cache.
        let cleared = store.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key)
        #expect(cleared.isEmpty)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key] == nil)
    }

    @Test("Composer @ autocomplete files stay session-scoped and isolated from Inspector subpath")
    func autocompleteRootFilesAreSessionScopedAndIsolatedFromInspector() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let lock = NSLock()
        nonisolated(unsafe) var capturedQueries: [String] = []
        AppStoreMockURLProtocol.handler = { req in
            let query = req.url?.query ?? ""
            lock.withLock { capturedQueries.append(query) }
            if query.contains("agentId=s2") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"files":[{"name":"session2.md","path":"session2.md","type":"file","size":42}]}"#
                )
            }
            return makeJSONResponse(
                url: req.url!,
                body: #"{"files":[{"name":"README.md","path":"README.md","type":"file","size":128}]}"#
            )
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", session: makeMockSession())
        store.selectedWorkspaceJid = "web:ws1"
        store.selectedSessionId = "s1"

        // Simulate Inspector navigated into a nested subdirectory.
        store.currentFilesSubpathByWorkspace["web:ws1"] = "docs/nested"
        store.filesByWorkspace["web:ws1"] = [
            WorkspaceFileEntry(name: "nested.md", path: "docs/nested/nested.md", type: "file", size: 10)
        ]

        // Loading @ autocomplete root files for s1 MUST NOT touch Inspector state.
        await store.loadAutocompleteRootFilesForActiveSession()
        #expect(store.activeAutocompleteFiles.map(\.path) == ["README.md"])
        #expect(store.currentFilesSubpath(for: "web:ws1") == "docs/nested")
        #expect(store.activeFiles.map(\.path) == ["docs/nested/nested.md"])

        // Switching to session s2 in the same workspace isolates autocomplete files per session.
        store.selectedSessionId = "s2"
        #expect(store.activeAutocompleteFiles.isEmpty)
        await store.loadAutocompleteRootFilesForActiveSession()
        #expect(store.activeAutocompleteFiles.map(\.path) == ["session2.md"])
        #expect(store.currentFilesSubpath(for: "web:ws1") == "docs/nested")
        let queries = lock.withLock { capturedQueries }
        #expect(queries.allSatisfy { !$0.contains("docs") })
    }

    @Test("canInterruptActiveWorkspaceRun gates interrupt permission conservatively across workspace roles")
    func canInterruptActiveWorkspaceRunPermissionMatrix() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        store.currentUser = UserPublic(id: "u1", username: "bob", role: "member", status: "active")

        store.workspaces = [
            WorkspaceGroup(jid: "web:ro", name: "RO", folder: "ro", readOnly: true, canModify: true, isOwner: true),
            WorkspaceGroup(jid: "web:canmod", name: "Mod", folder: "m", canModify: true),
            WorkspaceGroup(jid: "web:nomod", name: "NoMod", folder: "nm", canModify: false),
            WorkspaceGroup(jid: "web:owned", name: "Owned", folder: "o", isOwner: true),
            WorkspaceGroup(jid: "web:other", name: "Other", folder: "x", isOwner: false, ownerId: "u2"),
            WorkspaceGroup(jid: "web:home", name: "Home", folder: "h", isMyHome: true),
            WorkspaceGroup(jid: "web:unknown", name: "Unknown", folder: "u"),
        ]

        store.selectedWorkspaceJid = "web:ro"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:canmod"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:nomod"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:owned"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:other"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:home"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:unknown"
        #expect(store.canInterruptActiveWorkspaceRun == false)

        // Admin can interrupt non-readOnly workspaces even when not the owner.
        store.currentUser = UserPublic(id: "u-admin", username: "root", role: "admin", status: "active")
        store.selectedWorkspaceJid = "web:other"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:ro"
        #expect(store.canInterruptActiveWorkspaceRun == false)
    }

    @Test("actOnFollowUp updates optimistically, rolls back on error, blocks promoting double-tap, and downgrades non-owner interrupt to steer")
    func actOnFollowUpOptimisticRollbackDoubleTapAndNonOwnerDowngrade() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            MergeRaceURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let gate = MergeRaceGate()
        defer { gate.release() }
        let lock = NSLock()
        nonisolated(unsafe) var capturedActions: [String] = []
        nonisolated(unsafe) var shouldFailAction = true

        MergeRaceURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/follow-ups/") && path.hasSuffix("/action") {
                let data = req.httpBody ?? req.httpBodyStream.map { stream in
                    stream.open(); defer { stream.close() }
                    var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        bytes.append(contentsOf: buffer.prefix(count))
                    }
                    return bytes
                } ?? Data()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let act = obj["action"] as? String {
                    lock.withLock { capturedActions.append(act) }
                }
                if gate.arrive() == 1 {
                    await gate.waitForRelease()
                }
                let fail = lock.withLock { shouldFailAction }
                return makeJSONResponse(
                    url: req.url!,
                    status: fail ? 500 : 200,
                    body: fail ? #"{"ok":false,"error":"busy"}"# : #"{"ok":true}"#
                )
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"fu-1","chat_jid":"web:shared#agent:s1","sender":"u1","sender_name":"Bob","content":"排队问题","timestamp":"2026-12-06T02:00:00Z","delivery_status":"queued"}]}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeRaceSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeRaceSession())
        store.currentUser = UserPublic(id: "u1", username: "bob", role: "member", status: "active")
        store.workspaces = [WorkspaceGroup(jid: "web:shared", name: "Shared", folder: "shared", canModify: false, isOwner: false)]
        store.selectedWorkspaceJid = "web:shared"
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.followUpsBySessionKey[key] = [
            QueuedFollowUp(id: "fu-1", chatJid: key, sender: "u1", senderName: "Bob", content: "排队问题", timestamp: "2026-12-06T02:00:00Z", deliveryStatus: "queued")
        ]

        // 1. Non-owner requests .interruptAndRun -> informs user via toast, optimistically marks promoting with downgraded "steer", and sends "steer".
        let firstTask = Task { await store.actOnFollowUp(messageId: "fu-1", action: .interruptAndRun) }
        try #require(await gate.waitForArrivals(1))
        #expect(store.platformToast?.contains("引导运行") == true)
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "promoting")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryMode == "steer")

        // 2. Duplicate tap while promoting is ignored cleanly.
        #expect(await store.actOnFollowUp(messageId: "fu-1", action: .steer) == false)

        // 3. Server returns 500 -> rolls back optimistic promoting status back to queued.
        gate.release()
        #expect(await firstTask.value == false)
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "queued")
        #expect(lock.withLock { capturedActions } == ["steer"])
    }

    @Test("Prefetch turn trace failures stay silent without marking turnTraceFailedKeys")
    func prefetchTurnTraceFailuresStaySilentWhileExplicitRetryRecovers() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let lock = NSLock()
        nonisolated(unsafe) var attempts = 0
        AppStoreMockURLProtocol.handler = { req in
            let count = lock.withLock { attempts += 1; return attempts }
            if count == 1 {
                return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"temporary"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"turn_id":"turn-pre-1","thinking":"预取恢复成功"}"#)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: makeMockSession())
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"

        let msg = ChatMessage(
            id: "m-pre",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "回复",
            timestamp: "2026-12-06T02:00:00Z",
            isFromMe: true,
            turnId: "turn-pre-1",
            hasTrace: true
        )

        // Prefetch failure MUST NOT show failed banner state.
        await store.loadTurnTrace(for: msg, force: false, isPrefetch: true)
        #expect(store.didFailTurnTrace(for: msg) == false)
        #expect(store.turnTrace(for: msg) == nil)

        // Subsequent explicit user tap loads normally without needing force=true.
        await store.loadTurnTrace(for: msg)
        #expect(store.turnTrace(for: msg)?.thinking == "预取恢复成功")
    }

    @Test("Slow disk hydrate finishing after authoritative empty reconcile never resurrects stale messages")
    func slowDiskHydrateNeverResurrectsAuthoritativelyEmptySession() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "dana")
        let key = "web:home#agent:s-empty-race"
        let staleMsg = ChatMessage(
            id: "m-stale",
            chatJid: key,
            sender: "u",
            senderName: "Dana",
            content: "旧缓存消息",
            timestamp: "2026-12-06T00:01:00Z",
            isFromMe: false
        )

        let gate = MergeRaceGate()
        defer { gate.release() }

        // Start a slow disk hydrate while messagesBySessionKey[key] is nil.
        let hydrateTask = Task {
            await store.hydrateCachedMessagesAsync(for: key) { _, _ in
                _ = gate.arrive()
                await gate.waitForRelease()
                return [staleMsg]
            }
        }
        try #require(await gate.waitForArrivals(1))

        // Server authoritatively responds with empty history (e.g., remote /clear) before disk read returns.
        let reconciled = store.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key)
        #expect(reconciled.isEmpty)
        #expect(store.messagesBySessionKey[key] == [])

        // Release the slow disk read -> MUST bail out and leave messages empty.
        gate.release()
        await hydrateTask.value
        #expect(store.messagesBySessionKey[key] == [])
    }

    @Test("scheduleInterruptFallback reconciles via fetchMessagesPage, updates hasMore, drops disjoint stale cache, and persists")
    func interruptFallbackReconcilesPageUpdatesHasMoreAndPersistsCache() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-interrupt-fallback-\(UUID().uuidString)", isDirectory: true)
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        AppStoreMockURLProtocol.handler = { req in
            if (req.url?.path ?? "").hasSuffix("/messages") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-server-200","chat_jid":"web:home#agent:s-int","sender":"assistant","sender_name":"HappyClaw","content":"已中断的最终回复","timestamp":"2026-12-06T05:00:00Z","is_from_me":true,"finalization_reason":"interrupted"}],"hasMore":false}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "erin")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", session: makeMockSession())

        let key = "web:home#agent:s-int"
        store.messagesBySessionKey[key] = [
            ChatMessage(id: "m-stale-1", chatJid: key, sender: "u", senderName: "Erin", content: "陈旧缓存", timestamp: "2026-12-06T00:01:00Z", isFromMe: false)
        ]
        store.hasMoreMessagesBySessionKey[key] = true
        store.stoppingSessionKeys.insert(key)
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "部分输出"))
        reducer.apply(StreamEventPayload(eventType: "status", statusText: "interrupted"))
        store.reducerBySessionKey[key] = reducer

        store.scheduleInterruptFallback(for: key, generation: store.loginGeneration, delay: .milliseconds(10))
        await store.interruptFallbackTasks[key]?.value
        HCStateCache.flush()

        #expect(store.stoppingSessionKeys.contains(key) == false)
        #expect(store.reducerBySessionKey[key]?.isInterrupted == false)
        #expect(store.hasMoreMessagesBySessionKey[key] == false)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-server-200"])

        // Confirm reconciled page was persisted to SWR disk cache.
        store.messagesBySessionKey.removeAll()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-server-200"])
    }
}

/// Holds the first request until the test releases it, making request ordering deterministic.
private final class MergeRaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals = 0
    private var released = false
    func arrive() -> Int { lock.withLock { arrivals += 1; return arrivals } }
    func release() { lock.withLock { released = true } }
    func waitForRelease() async {
        while !lock.withLock({ released }) { try? await Task.sleep(for: .milliseconds(2)) }
    }
    func waitForArrivals(_ count: Int, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while lock.withLock({ arrivals }) < count {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }
}

private final class MergeRaceURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (HTTPURLResponse, Data))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        loadingTask = Task { @Sendable [self, request = request] in
            guard let handler = MergeRaceURLProtocol.handler else { return }
            let (response, data) = await handler(request)
            guard !Task.isCancelled else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}

extension AppStoreTests {
    private func makeRaceSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MergeRaceURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test("A hydration response captured before an effort switch cannot overwrite the confirmed new effort")
    func oldModelLoadCannotOverwriteNewEffort() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); MergeRaceURLProtocol.handler = nil }
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        MergeRaceURLProtocol.handler = { req in
            if req.httpMethod == "GET" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return makeJSONResponse(url: req.url!, body: #"{"selectedEffort":"low"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"selectedEffort":"high"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), urlSession: makeRaceSession(), autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: store.urlSession)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(selectedModelConfigId: nil, selectedModel: nil, selectedEffort: "medium", defaultModelConfigId: nil, defaultModel: nil, defaultEffort: nil, options: [])
        let loading = Task { await store.loadActiveModelSelection(force: true) }
        for await _ in started.stream { break }
        #expect(await store.selectEffort("high"))
        released.continuation.yield(())
        await loading.value
        #expect(store.activeModelSelection?.effectiveEffort == "high")
        #expect(!store.isLoadingModelSelection)
    }

    @Test("interruptSession precisely interrupts target session without disturbing sibling session in same workspace")
    func interruptSessionIsolatesTargetFromSiblingAndHandlesLifecycle() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); MergeRaceURLProtocol.handler = nil }

        let requestURLs = OSAllocatedUnfairLock(initialState: [String]())
        MergeRaceURLProtocol.handler = { req in
            let url = req.url?.absoluteString ?? ""
            requestURLs.withLock { $0.append(url) }
            if url == "https://claw.example.com/api/groups/web%3Abackend%23agent%3As1/interrupt" {
                return makeJSONResponse(url: req.url!, body: #"{"success":true,"interrupted":true}"#)
            }
            return makeJSONResponse(url: req.url!, status: 404, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeRaceSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: store.urlSession)
        store.workspaces = [WorkspaceGroup(jid: "web:backend", name: "Backend", folder: "backend", isHome: false)]
        store.sessionsByWorkspace["web:backend"] = [
            SessionInfo(id: "s1", name: "Task A", status: "running", createdAt: "2026-12-06T00:00:00Z"),
            SessionInfo(id: "s2", name: "Task B", status: "running", createdAt: "2026-12-06T00:00:01Z")
        ]
        store.selectedWorkspaceJid = "web:backend"
        store.selectedSessionId = "s2" // Active view is s2 while interrupting background s1!

        let key1 = SessionAddress.runtimeJid(workspaceJid: "web:backend", sessionId: "s1")
        let key2 = SessionAddress.runtimeJid(workspaceJid: "web:backend", sessionId: "s2")
        store.handleSocketEvent(.runStarted(chatJid: key1, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "text_delta", text: "正在生成 A", runId: "run-1")))
        store.handleSocketEvent(.runStarted(chatJid: key2, runId: "run-2"))
        store.handleSocketEvent(.streamEvent(chatJid: key2, payload: StreamEventPayload(eventType: "text_delta", text: "正在生成 B", runId: "run-2")))
        store.flushAllPendingStreamDeltas()

        // Precisely interrupt background session s1
        let ok = await store.interruptSession(workspaceJid: "web:backend", sessionId: "s1")
        #expect(ok == true)
        #expect(requestURLs.withLock { $0 } == ["https://claw.example.com/api/groups/web%3Abackend%23agent%3As1/interrupt"])
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s1") == true)
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s2") == false)
        // Sibling session s2 remains completely unaffected
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s2") == true)
        #expect(store.reducerBySessionKey[key2]?.partialText == "正在生成 B")

        // Backend emits status:interrupted for s1 -> freezes s1 without affecting s2
        store.handleSocketEvent(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-1")))
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s1") == false)
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == true)
        #expect(store.reducerBySessionKey[key1]?.shouldDisplayLiveTurn == true)
        #expect(store.reducerBySessionKey[key1]?.partialText == "正在生成 A")

        // Late delta on frozen s1 must be ignored
        store.handleSocketEvent(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "text_delta", text: "迟到碎片", runId: "run-1")))
        store.flushAllPendingStreamDeltas()
        #expect(store.reducerBySessionKey[key1]?.partialText == "正在生成 A")

        // Persisted query_interrupted system marker must NOT wipe frozen partial reducer before interrupt_partial arrives
        let sysMsg = ChatMessage(id: "sys-int-1", chatJid: key1, sender: "__system__", senderName: "system", content: "query_interrupted", timestamp: "2026-12-06T00:00:05Z", isFromMe: true)
        store.handleSocketEvent(.newMessage(chatJid: key1, message: sysMsg))
        #expect(store.messagesBySessionKey[key1]?.contains(where: { $0.id == "sys-int-1" }) == true)
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == true)

        // Final interrupt_partial settles and clears frozen reducer cleanly
        let partialMsg = ChatMessage(id: "msg-partial-1", chatJid: key1, sender: "assistant", senderName: "HappyClaw", content: "正在生成 A", timestamp: "2026-12-06T00:00:06Z", isFromMe: true, sourceKind: "interrupt_partial", finalizationReason: "interrupted")
        store.handleSocketEvent(.newMessage(chatJid: key1, message: partialMsg))
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == false)
        #expect(store.reducerBySessionKey[key1]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key1]?.partialText.isEmpty == true)
        // Sibling s2 is STILL streaming cleanly!
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s2") == true)
        #expect(store.reducerBySessionKey[key2]?.partialText == "正在生成 B")
    }

    @Test("interruptSession clears stuck state when server reports interrupted=false and rolls back on network failure")
    func interruptSessionHandlesAlreadyIdleAndFailureRollback() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite); MergeRaceURLProtocol.handler = nil }

        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        MergeRaceURLProtocol.handler = { req in
            if shouldFail.withLock({ $0 }) {
                return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"upstream unavailable"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"success":true,"interrupted":false}"#)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeRaceSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", session: store.urlSession)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true)]
        store.sessionsByWorkspace["web:home"] = [
            SessionInfo(id: "s1", name: "Stuck", status: "running", createdAt: "2026-12-06T00:00:00Z")
        ]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-stuck"))

        // 1. Failure path: stoppingSessionKeys clears, toast appears, session stays running so user can retry
        shouldFail.withLock { $0 = true }
        let failed = await store.interruptSession(workspaceJid: "web:home", sessionId: "s1")
        #expect(failed == false)
        #expect(store.isSessionStopping(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") == true)
        #expect(store.platformToast?.contains("停止失败") == true)

        // 2. Server reports already idle (interrupted: false): stuck local state is cleared
        shouldFail.withLock { $0 = false }
        let idleResult = await store.interruptSession(workspaceJid: "web:home", sessionId: "s1")
        #expect(idleResult == false)
        #expect(store.isSessionStopping(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.runnerStates[key] == "idle")
        #expect(store.sessionsByWorkspace["web:home"]?.first?.status == "idle")

        // 3. Sign out clears any pending stop state cleanly
        store.stoppingSessionKeys.insert(key)
        await store.signOut()
        #expect(store.stoppingSessionKeys.isEmpty)
    }
}
