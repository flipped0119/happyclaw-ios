import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit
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
        #expect(HappyClawColorScheme.allCases.count == 3)
        #expect(HappyClawAppearanceMode.allCases.count == 3)

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        firstStore.appearance = AppearancePreferences(
            colorScheme: .teal,
            appearanceMode: .dark,
            useAnthropicSerif: true
        )

        let reloadedStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        #expect(reloadedStore.appearance.colorScheme == .teal)
        #expect(reloadedStore.appearance.appearanceMode == .dark)
        #expect(reloadedStore.appearance.useAnthropicSerif == true)
    }

    @Test("Session restore preserves Keychain on transient errors and clears only on 401")
    func restoreSessionKeychainBehavior() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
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

    @Test("Failed message send restores composer draft instead of dropping user input")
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
}
