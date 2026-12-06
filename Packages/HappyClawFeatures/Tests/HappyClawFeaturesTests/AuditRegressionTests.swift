import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class AuditCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { self.credentials = credentials } }
    func load() -> ServerCredentials? { lock.withLock { credentials } }
    func clear() { lock.withLock { credentials = nil } }
}

private final class AuditURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        loadingTask = Task { @Sendable [self, request = request] in
            let (status, body) = await AuditURLProtocol.handler?(request) ?? (200, "{}")
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}

private actor AuditRequests {
    var paths: [String] = []
    var authorizations: [String?] = []
    func record(_ request: URLRequest) {
        paths.append(request.url!.path)
        authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
    }
}

@Suite("Audit AppStore regressions", .serialized)
@MainActor
struct AuditRegressionTests {
    private func makeStore(cloudStore: InMemoryKeyValueCloudStore = InMemoryKeyValueCloudStore(), defaults: UserDefaults? = nil, cloudEnabled: Bool = true) -> AppStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditURLProtocol.self]
        let defaults = defaults ?? UserDefaults(suiteName: "hc-audit-\(UUID())")!
        defaults.set(cloudEnabled, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: AuditCredentials(), userDefaults: defaults,
                             cloudStore: cloudStore, urlSession: URLSession(configuration: config),
                             stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-audit-\(UUID())"),
                             autoRestore: false, enableWebSocket: false)
        connect(store)
        return store
    }

    private func connect(_ store: AppStore, server: String = "https://a.example.com", username: String = "alice") {
        store.serverURLString = server
        store.activateIdentity(serverURL: server, username: username)
        store.currentUser = UserPublic(id: username, username: username)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: server)!, sessionToken: "old-token", session: store.urlSession)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:same"
        store.selectedSessionId = "same"
    }

    @Test("Server, user and login generations isolate drafts, cache and transient state")
    func identityIsolation() async {
        let store = makeStore()
        defer { AuditURLProtocol.handler = nil }
        let key = store.activeSessionKey!
        let originalNamespace = store.identityNamespace
        let originalGeneration = store.loginGeneration
        let cache = store.stateCacheDirectory
        store.composerText = "secret"
        store.followUpsBySessionKey[key] = []
        store.activeRunIdBySessionKey[key] = "run"
        store.turnTraceFailedKeys.insert("trace")
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        await store.signOut()
        #expect(!store.isCurrentGeneration(originalGeneration))
        #expect(store.followUpsBySessionKey.isEmpty && store.activeRunIdBySessionKey.isEmpty)
        #expect(store.turnTraceFailedKeys.isEmpty && store.composerAttachments.isEmpty)
        #expect(store.draftsBySessionKey["\(originalNamespace)::\(key)"]?.text == "secret")
        #expect(store.composerText.isEmpty)
        connect(store, server: "https://b.example.com")
        #expect(store.identityNamespace != originalNamespace)
        #expect(store.stateCacheDirectory != cache)
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
        connect(store, username: "bob")
        #expect(store.identityNamespace != originalNamespace)
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
    }

    @Test("Late workspace response cannot repopulate a switched account or disk cache")
    func lateWorkspaceResponse() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/groups" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"groups":[{"jid":"web:old","name":"old","folder":"old"}],"sessions_by_group":{}}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let refresh = Task { await store.refreshWorkspaces() }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store, server: "https://b.example.com")
        released.continuation.yield(())
        await refresh.value
        #expect(store.workspaces.isEmpty)
        let cached: [WorkspaceGroup]? = HCStateCache.load("workspaces", in: store.stateCacheDirectory)
        #expect(cached == nil)
    }

    @Test("Repeated started acknowledgements retain buffered text and completed runs stay finished")
    func repeatedRunStart() {
        let store = makeStore()
        let key = store.activeSessionKey!
        store.startRun(chatJid: key, runId: "run")
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "hello")))
        store.startRun(chatJid: key, runId: "run")
        store.flushAllPendingStreamDeltas()
        #expect(store.activeReducer.partialText == "hello")
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run"))
        store.startRun(chatJid: key, runId: "run")
        #expect(!store.activeReducer.isStreaming)
        store.startRun(chatJid: key, runId: "new-run")
        #expect(store.activeReducer.partialText.isEmpty)
        #expect(store.activeReducer.isStreaming)
        store.startRun(chatJid: key, runId: "run")
        #expect(store.activeRunId == "new-run")
    }

    @Test("Streaming content before REST started survives WS starts with or without a run ID", arguments: [true, false])
    func websocketBeforeSendResponse(knownRunId: Bool) async {
        let store = makeStore()
        let key = store.activeSessionKey!
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                await store.handleSocketEvent(.runStarted(chatJid: key, runId: knownRunId ? "early-run" : nil))
                await store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "early text")))
                await store.flushAllPendingStreamDeltas()
                return (200, #"{"success":true,"disposition":"started","runId":"early-run","messageId":"sent"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "hello"
        await store.sendCurrentDraft()
        store.flushAllPendingStreamDeltas()
        #expect(store.activeReducer.partialText == "early text")
    }

    @Test("A direct request that survives logout cannot write its result or its error")
    func lateSessionResponse() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path.hasSuffix("/agents") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"agents":[{"id":"old","name":"old"}]}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let refresh = Task { await store.refreshSessions(workspaceJid: "web:same") }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store, server: "https://b.example.com")
        released.continuation.yield(())
        await refresh.value
        #expect(store.sessionsByWorkspace.isEmpty)
        #expect(store.chatError == nil)
    }

    @Test("Attachments and failed sends remain attached to their original conversation")
    func failedSendAfterSwitch() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (403, #"{"error":"denied"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "draft A"
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        let send = Task { await store.sendCurrentDraft() }
        for await _ in started.stream { break }
        await store.selectSession(workspaceJid: "web:same", sessionId: "B")
        #expect(store.composerAttachments.isEmpty)
        store.composerText = "draft B"
        released.continuation.yield(())
        await send.value
        #expect(store.composerText == "draft B")
        #expect(store.composerAttachments.isEmpty)
        await store.selectSession(workspaceJid: "web:same", sessionId: "same")
        #expect(store.composerText == "draft A")
        #expect(store.composerAttachments.count == 1)
        let pending = store.pendingOutgoing.values.first
        #expect(pending?.content == "draft A")
        #expect(pending?.attachments.count == 1)
        #expect(pending?.isSending == false)
        if let id = pending?.id { store.editPendingMessage(id) }
        #expect(store.composerText == "draft A")
        #expect(store.composerAttachments.count == 1)
    }

    @Test("Late photo loading targets the original session and ignores retired identities")
    func latePhoto() async {
        let store = makeStore()
        let key = store.activeSessionKey!
        let generation = store.loginGeneration
        AuditURLProtocol.handler = { _ in (200, "{}") }
        defer { AuditURLProtocol.handler = nil }
        await store.selectSession(workspaceJid: "web:same", sessionId: "B")
        let attachment = OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png")
        store.addComposerAttachment(attachment, to: key, generation: generation)
        #expect(store.composerAttachments.isEmpty)
        await store.selectSession(workspaceJid: "web:same", sessionId: "same")
        #expect(store.composerAttachments == [attachment])
        await store.signOut()
        store.addComposerAttachment(attachment, to: key, generation: generation)
        #expect(store.composerAttachments.isEmpty && store.attachmentsBySessionKey.isEmpty)
    }

    @Test("A failed capability remains retryable when sibling endpoints succeed")
    func partialCapabilities() async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            if request.url!.path.contains("plugins") { return (403, #"{"error":"forbidden"}"#) }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        await store.loadCapabilitiesIfNeeded()
        #expect(store.domainErrors["plugins"]?.hasPrefix("加载插件失败") == true)
        #expect(store.platformToast == nil)
        #expect(!store.refreshCoalescer.isFresh("plugins", ttl: 45))
        #expect(store.refreshCoalescer.isFresh("skills", ttl: 45))
        await store.loadCapabilitiesIfNeeded()
        let paths = await requests.paths
        #expect(paths.filter { $0.contains("plugins") }.count == 2)
    }

    @Test("Signout unregisters APNs using the old client before logout")
    func unregisterPush() async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            return (200, #"{"success":true}"#)
        }
        defer { AuditURLProtocol.handler = nil }
        await store.syncAPNsTokenToServer("abc123")
        try? store.keychain.save(ServerCredentials(serverURL: store.serverURLString, username: "alice", sessionToken: "old-token"))
        store.apiClient = nil // A transient restore failure may have released the client.
        await store.signOut()
        let paths = await requests.paths
        let unregister = paths.firstIndex(of: "/api/push/apns/unregister")
        let logout = paths.firstIndex(of: "/api/auth/logout")
        #expect(unregister != nil && logout != nil)
        if let unregister, let logout {
            #expect(unregister < logout)
            let authorizations = await requests.authorizations
            #expect(authorizations[unregister] == "Bearer old-token")
        }
    }

    @Test("Message copies preserve workflow snapshots across refresh and trace updates")
    func workflowMerge() {
        let store = makeStore()
        let key = store.activeSessionKey!
        let workflow = WorkflowRunSnapshot(taskId: "task", summary: "workflow")
        let existing = ChatMessage(id: "m", chatJid: key, sender: "assistant", senderName: "HappyClaw", content: "reply", timestamp: "2026-12-06", isFromMe: true, workflowRuns: [workflow])
        let incoming = ChatMessage(id: "m", chatJid: key, sender: "assistant", senderName: "HappyClaw", content: "reply", timestamp: "2026-12-06", isFromMe: true)
        #expect(store.mergeMessage(incoming: incoming, existing: existing).workflowRuns == [workflow])
        store.messagesBySessionKey[key] = [existing]
        store.handleSocketEvent(.messageTrace(chatJid: key, messageId: "m", turnId: "turn"))
        #expect(store.activeMessages.first?.workflowRuns == [workflow])
    }

    @Test("Scheme inference uses HTTP for private hosts and HTTPS for public hosts")
    func secureServerDefaults() {
        let store = makeStore()
        for host in ["claw.example.com:8443", "203.0.113.1:8080"] {
            #expect(store.normalizeServerURL(host) == "https://\(host)")
        }
        for host in ["10.0.0.1:3000", "localhost:8080", "[::1]:8443"] {
            #expect(store.normalizeServerURL(host) == "http://\(host)")
        }
        #expect(store.normalizeServerURL(" http://localhost:3000/ ") == "http://localhost:3000")
    }
    @Test("Logout preserves own and other identities' persisted drafts with or without iCloud", arguments: [true, false])
    func logoutPreservesDrafts(cloudEnabled: Bool) async throws {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud, cloudEnabled: cloudEnabled)
        AuditURLProtocol.handler = { _ in (200, "{}") }
        defer { AuditURLProtocol.handler = nil }
        let ownKey = store.draftKey(store.activeSessionKey!)
        let otherKey = AppStore.namespace(serverURL: "https://b.example.com", username: "bob") + "::other"
        store.draftsBySessionKey[otherKey] = SyncedDraft(text: "other identity")
        store.composerText = "keep me"
        store.pushCloudSnapshotIfEnabled()
        let cloudBefore = cloud.data(forKey: CloudSyncEngine.snapshotKey)
        let deletionsBefore = store.draftDeletions
        await store.signOut()
        #expect(store.draftDeletions == deletionsBefore)
        #expect(cloud.data(forKey: CloudSyncEngine.snapshotKey) == cloudBefore)
        let saved = AppStore.loadLocalDrafts(from: store.userDefaults)
        #expect(saved[ownKey]?.text == "keep me")
        #expect(saved[otherKey]?.text == "other identity")
        connect(store)
        #expect(store.draftText(for: "web:same", sessionId: "same") == "keep me")
        if cloudEnabled {
            let secondDevice = makeStore(cloudStore: cloud)
            #expect(secondDevice.draftText(for: "web:same", sessionId: "same") == "keep me")
        }
    }

    @Test("Legacy drafts migrate once at identity activation, preserving newer namespaced data")
    func migrateLegacyDrafts() throws {
        let defaults = UserDefaults(suiteName: "hc-migration-\(UUID())")!
        let namespace = AppStore.namespace(serverURL: "https://a.example.com", username: "alice")
        let legacyKey = SessionAddress.runtimeJid(workspaceJid: "web:same", sessionId: "same")
        let otherKey = AppStore.namespace(serverURL: "https://b.example.com", username: "bob") + "::other"
        let drafts = [legacyKey: SyncedDraft(text: "legacy", updatedAt: 10),
                      namespace + "::collision": SyncedDraft(text: "newer", updatedAt: 20),
                      "collision": SyncedDraft(text: "older", updatedAt: 10),
                      otherKey: SyncedDraft(text: "other", updatedAt: 10)]
        defaults.set(try JSONEncoder().encode(drafts), forKey: AppStore.localDraftsDefaultsKey)
        // A demo visit must not claim pre-upgrade drafts for its synthetic identity.
        let unconnected = AppStore(keychain: AuditCredentials(), userDefaults: defaults,
                                   cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
        unconnected.enterDemoMode()
        #expect(AppStore.loadLocalDrafts(from: defaults)[legacyKey]?.text == "legacy")
        let store = makeStore(defaults: defaults, cloudEnabled: false)
        #expect(store.draftText(for: "web:same", sessionId: "same") == "legacy")
        let saved = AppStore.loadLocalDrafts(from: defaults)
        #expect(saved[legacyKey] == nil && saved["collision"] == nil)
        #expect(saved[namespace + "::collision"]?.text == "newer")
        #expect(saved[otherKey]?.text == "other")
        connect(store, server: "https://b.example.com", username: "bob")
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
        #expect(store.draftsBySessionKey == saved)
    }

    @Test("Legacy cloud drafts migrate on import after activation")
    func migrateCloudDrafts() {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud)
        let key = store.activeSessionKey!
        CloudSyncEngine(store: cloud).saveSnapshot(CloudSyncSnapshot(drafts: [key: SyncedDraft(text: "cloud legacy")]))
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.draftsBySessionKey[key] == nil)
        #expect(store.draftsBySessionKey[store.draftKey(key)]?.text == "cloud legacy")
        #expect(CloudSyncEngine(store: cloud).loadRemoteSnapshot()?.drafts[key] == nil)
    }

    @Test("Run start deduplication keeps only the eight most recent IDs per session")
    func boundedRunIds() {
        let store = makeStore()
        let key = store.activeSessionKey!
        for index in 0..<20 { store.startRun(chatJid: key, runId: "run-\(index)") }
        #expect(store.startedRunIdsBySessionKey[key] == (12..<20).map { "run-\($0)" })
        store.startRun(chatJid: "other", runId: "other-run")
        store.startRun(chatJid: key, runId: "run-19")
        #expect(store.startedRunIdsBySessionKey[key]?.count == 8)
        #expect(store.startedRunIdsBySessionKey["other"] == ["other-run"])
    }

    @Test("Absent optional capabilities do not show errors or toasts", arguments: [404, 405])
    func unsupportedDomains(status: Int) async {
        let store = makeStore()
        store.domainErrors["plugins"] = "stale error"
        AuditURLProtocol.handler = { _ in (status, #"{"error":"unsupported"}"#) }
        defer { AuditURLProtocol.handler = nil }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.isEmpty)
        #expect(store.platformToast == nil)
        #expect(store.refreshCoalescer.isFresh("plugins", ttl: 45))
    }

    @Test("Batch refresh aggregates real failures into one readable summary")
    func platformFailureSummary() async {
        let store = makeStore()
        AuditURLProtocol.handler = { _ in (500, #"{"error":"unavailable"}"#) }
        defer { AuditURLProtocol.handler = nil }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.count == 10)
        #expect(store.domainErrors["workItems"]?.hasPrefix("加载工作项失败") == true)
        #expect(store.domainErrors["memory"]?.hasPrefix("加载记忆失败") == true)
        #expect(store.platformToast?.hasPrefix("部分平台数据加载失败：") == true)
        #expect(store.platformToast?.contains("MCP 服务") == true)
        #expect(store.platformToast?.contains("workItems") == false)
    }

    @Test("Initial memory loads share refresh errors, retry failures and cache unsupported endpoints", arguments: [404, 405, 500])
    func initialMemoryErrors(status: Int) async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            if request.url!.path == "/api/work-items" { return (200, #"{"items":[]}"#) }
            return request.url!.path.hasPrefix("/api/memory/") ? (status, "{}") : (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        await store.loadPlatformOverviewIfNeeded()
        #expect(store.loadedMemoryWorkspaceJid == nil)
        #expect((store.domainErrors["memory"] != nil) == (status == 500))
        await store.loadPlatformOverviewIfNeeded()
        let paths = await requests.paths
        #expect(paths.filter { $0.hasPrefix("/api/memory/") }.count == (status == 500 ? 2 : 1))
        #expect(store.loadedPlatformCounts == [.skills, .mcpServers, .plugins, .channels, .workItems])
        #expect(store.platformToast == nil)
        AuditURLProtocol.handler = { request in (200, request.url!.path == "/api/work-items" ? #"{"items":[]}"# : "{}") }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == store.selectedWorkspaceJid)
    }

    @Test("Late initial memory results cannot write into a new generation or workspace", arguments: [true, false])
    func lateInitialMemory(switchIdentity: Bool) async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path.hasPrefix("/api/memory/") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"items":[{"id":"old","kind":"fact","title":"old","content":"old"}]}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let load = Task { await store.loadPlatformOverviewIfNeeded() }
        for await _ in started.stream { break }
        if switchIdentity {
            await store.signOut()
            connect(store) // Same workspace JID, different login generation.
        } else {
            store.selectedWorkspaceJid = "web:other"
        }
        released.continuation.yield(())
        await load.value
        #expect(store.memoryItems.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == nil)
        #expect(store.domainErrors["memory"] == nil)
        #expect(!store.refreshCoalescer.isFresh("memory-web:same", ttl: 30))
    }

    @Test("Late ASR status cannot overwrite the next identity")
    func lateASRStatus() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/audio/transcribe/status" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"configured":true,"model":"old-model"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let load = Task { await store.refreshServerAudioTranscribeStatus() }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store)
        released.continuation.yield(())
        await load.value
        #expect(!store.serverAudioTranscribeStatus.configured)
        #expect(store.serverAudioTranscribeStatus.model == nil)
    }

    @Test("Pending sends appear immediately, keep newer drafts and retry with the same attachments and key")
    func optimisticSendAndRetry() async throws {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (500, #"{"error":"offline"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "original"
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        let send = Task { await store.sendCurrentDraft(mode: .steer) }
        for await _ in started.stream { break }
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(store.activeMessages.contains { $0.id == pending.id && $0.deliveryStatus == "sending" })
        #expect(UUID(uuidString: pending.id) != nil)
        #expect(pending.attachments.count == 1)
        store.composerText = "newer draft"
        released.continuation.yield(())
        #expect(await send.value == false)
        #expect(store.composerText == "newer draft")
        #expect(store.activeMessages.contains { $0.id == pending.id && $0.deliveryStatus == "failed" })
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages" {
                // URLSession may supply the body via a stream; API transport tests cover its encoding.
                return (200, #"{"messageId":"sent","timestamp":"2026-12-06T10:00:00Z","disposition":"steered"}"#)
            }
            return (200, #"{"items":[]}"#)
        }
        await store.retryPendingMessage(pending.id)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.messagesBySessionKey[pending.sessionKey]?.last?.attachments?.count == 1)
        #expect(store.composerText == "newer draft")
    }

    @Test("Agent failures promote streamed text and tool-only traces into interrupted history", arguments: [true, false])
    func interruptedReply(text: Bool) async throws {
        let store = makeStore()
        let key = store.activeSessionKey!
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-failed"))
        if text { store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "partial"))) }
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool", toolName: "Bash", toolInputSummary: "run command")))
        store.handleSocketEvent(.agentError(chatJid: key, message: "provider failed"))
        let reply = try #require(store.activeMessages.last)
        #expect(reply.content == (text ? "partial" : ""))
        #expect(reply.steps?.contains { $0.toolUseId == "tool" } == true)
        #expect(store.interruptedReplyErrors[reply.id] == "provider failed")
        #expect(!store.activeReducer.isStreaming)
        #expect(store.activeReducer.steps.isEmpty)
    }

    @Test("Memory validation and write failure agree with the form and stay in the memory domain")
    func memoryWriteValidation() async {
        let store = makeStore()
        #expect(!AppStore.isValidMemory(title: "Title", content: " \n"))
        #expect(!AppStore.isValidMemory(title: " \n", content: "Body"))
        #expect(AppStore.isValidMemory(title: "Title", content: "Body"))
        #expect(await store.addMemory(kind: .fact, title: "Title", content: "") == false)
        #expect(store.domainErrors["memoryAction"] != nil)
        AuditURLProtocol.handler = { _ in (500, #"{"error":"save failed"}"#) }
        defer { AuditURLProtocol.handler = nil }
        #expect(await store.addMemory(kind: .fact, title: "Title", content: "Body") == false)
        #expect(store.domainErrors["memoryAction"] != nil)
        #expect(store.memoryItems.isEmpty)
        #expect(store.chatError == nil)
    }

    @Test("Model writes update optimistically, reject duplicates, roll back on failure and preserve supported effort")
    func modelSelectionFailureAndEffort() async throws {
        let store = makeStore()
        let key = store.activeSessionKey!
        store.applyModelSelectionState(HappyClawFixtures.demoModelSelectionState, workspaceJid: "web:same", sessionKey: key)
        let original = store.modelSummaryBySessionKey[key]
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { _ in
            started.continuation.yield(())
            for await _ in released.stream { break }
            return (500, #"{"error":"model failed"}"#)
        }
        defer { AuditURLProtocol.handler = nil }
        let option = ModelOptionItem(model: "next", displayName: "Next", efforts: ["medium", "high"], defaultEffort: "medium")
        let selecting = Task { await store.selectModel(option) }
        for await _ in started.stream { break }
        #expect(store.isUpdatingModelSelection)
        #expect(store.activeModelSummary.model == "next")
        #expect(store.activeModelSummary.effort == "high")
        #expect(await store.selectModel(option) == false)
        #expect(store.activeModelSummary.model == "next")
        released.continuation.yield(())
        #expect(await selecting.value == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(store.modelUpdateError != nil)
        #expect(!store.isUpdatingModelSelection)
        store.connectionState = .connected(demo: true)
        #expect(await store.selectEffort("high"))
        #expect(await store.selectModel(option))
        #expect(store.activeModelSummary.effort == "high")
        let limited = ModelOptionItem(model: "limited", displayName: "Limited", efforts: ["low"], defaultEffort: "low")
        #expect(await store.selectModel(limited))
        #expect(store.activeModelSummary.effort == "low")
    }

    @Test("Sibling effort switching uses the same serialized, rollback-safe model mutation")
    func siblingEffortFailurePreservesSelection() async throws {
        let store = makeStore()
        let low = ModelOptionItem(model: "custom-model-low", displayName: "Low", modelConfigId: "conn", efforts: [])
        let high = ModelOptionItem(model: "custom-model-high", displayName: "High", modelConfigId: "conn", efforts: ["high"], defaultEffort: "high")
        let selection = SessionModelSelectionState(selectedModelConfigId: "conn", selectedModel: high.model,
            selectedEffort: "high", defaultModelConfigId: "conn", defaultModel: high.model,
            defaultEffort: "high", options: [low, high])
        let key = try #require(store.activeSessionKey)
        store.applyModelSelectionState(selection, workspaceJid: "web:same", sessionKey: key)
        let confirmed = store.activeModelSummary
        let target = try #require(selection.effortSwitchTargets.first { $0.effort == "low" })
        #expect(!target.passEffort)
        AuditURLProtocol.handler = { _ in (500, #"{"error":"switch failed"}"#) }
        defer { AuditURLProtocol.handler = nil }
        await store.applyEffortTarget(target, in: selection)
        #expect(store.activeModelSummary == confirmed)
        #expect(store.modelUpdateError != nil)
        #expect(!store.isUpdatingModelSelection)
        store.connectionState = .connected(demo: true)
        await store.applyEffortTarget(target, in: selection)
        #expect(store.activeModelSummary.model == low.model)
        #expect(store.activeModelSummary.effort == nil)
    }

    @Test("Failed pairing and password server switches preserve identity, socket, draft and credentials", arguments: [true, false])
    func failedServerSwitch(pairing: Bool) async throws {
        let store = makeStore()
        try store.keychain.save(ServerCredentials(serverURL: store.serverURLString, username: "alice", sessionToken: "old-token"))
        let generation = store.loginGeneration
        let client = store.apiClient
        store.wsConnected = true
        store.composerText = "keep draft"
        AuditURLProtocol.handler = { _ in (403, #"{"error":"expired"}"#) }
        defer { AuditURLProtocol.handler = nil }
        if pairing {
            let link = try #require(HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=expired-pair-code-123456"))
            await store.redeemPairingLink(link)
        } else {
            await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "bad")
        }
        #expect(store.loginGeneration == generation)
        #expect(store.apiClient === client)
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.serverURLString == "https://a.example.com")
        #expect(store.keychain.load()?.sessionToken == "old-token")
        #expect(store.wsConnected && store.composerText == "keep draft")
        #expect(store.authError != nil)
        #expect(!store.isSwitchingServer)
    }

    @Test("Successful pairing retires the old identity only after validation; stale pairing cannot log in", arguments: [true, false])
    func stagedPairingCommit(commit: Bool) async throws {
        let store = makeStore()
        let originalGeneration = store.loginGeneration
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            if request.url!.path == "/api/auth/pair-codes/redeem" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"success":true,"session_token":"new-token","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
            }
            if request.url!.path == "/api/groups" { return (200, #"{"groups":{}}"#) }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let link = try #require(HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=new-pair-code-123456"))
        let switchTask = Task { await store.redeemPairingLink(link) }
        for await _ in started.stream { break }
        #expect(store.loginGeneration == originalGeneration)
        #expect(store.currentUser?.username == "alice")
        #expect(!(await requests.paths).contains("/api/auth/logout"))
        if !commit { await store.signOut() }
        released.continuation.yield(())
        await switchTask.value
        if commit {
            #expect(store.currentUser?.username == "bob")
            #expect(store.keychain.load()?.sessionToken == "new-token")
            #expect(store.loginGeneration != originalGeneration)
            #expect((await requests.paths).contains("/api/auth/logout"))
        } else {
            #expect(store.currentUser == nil)
            #expect(store.connectionState == .signedOut)
            #expect(store.keychain.load() == nil)
        }
    }

    @Test("Cancel sign-in ignores a late successful response and preserves login form preferences")
    func cancelSignIn() async {
        let store = makeStore()
        await store.signOut()
        store.loginMethod = "password"
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { _ in
            started.continuation.yield(())
            for await _ in released.stream { break }
            return (200, #"{"success":true,"session_token":"late","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
        }
        defer { AuditURLProtocol.handler = nil }
        let signIn = Task { await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "password") }
        for await _ in started.stream { break }
        store.cancelAuthentication()
        released.continuation.yield(())
        await signIn.value
        #expect(store.connectionState == .signedOut)
        #expect(store.currentUser == nil)
        #expect(store.loginUsername == "bob" && store.loginMethod == "password")
    }

    @Test("Question answer failures return false, preserve the composer and reuse the failed request on retry")
    func questionAnswerFailure() async throws {
        let store = makeStore()
        store.composerText = "unrelated draft"
        AuditURLProtocol.handler = { _ in (500, #"{"error":"answer rejected"}"#) }
        defer { AuditURLProtocol.handler = nil }
        #expect(await store.sendCurrentDraft(overrideText: "selected answer", mode: .queue) == false)
        let failed = try #require(store.pendingOutgoing.values.first)
        #expect(await store.sendCurrentDraft(overrideText: "selected answer", mode: .queue) == false)
        #expect(store.pendingOutgoing.count == 1)
        #expect(store.pendingOutgoing[failed.id]?.content == "selected answer")
        #expect(store.composerText == "unrelated draft")
    }

    @Test("A loading session stays marked until hydration finishes, and captured reset targets remain stable")
    func sessionLoadingAndResetTarget() async throws {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path.hasSuffix("/hydrate") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let selecting = Task { await store.selectSession(workspaceJid: "web:same", sessionId: "loading") }
        for await _ in started.stream { break }
        let key = try #require(store.activeSessionKey)
        #expect(store.loadingMessageKeys.contains(key))
        released.continuation.yield(())
        await selecting.value
        #expect(!store.loadingMessageKeys.contains(key))
        store.connectionState = .connected(demo: true)
        store.messagesBySessionKey[key] = [ChatMessage(id: "message", chatJid: key, sender: "me", senderName: "Me", content: "delete target", timestamp: "2026-12-06T10:00:00Z", isFromMe: false)]
        store.selectedSessionId = "other"
        let other = store.activeSessionKey!
        store.messagesBySessionKey[other] = [ChatMessage(id: "other", chatJid: other, sender: "me", senderName: "Me", content: "keep", timestamp: "2026-12-06T10:00:00Z", isFromMe: false)]
        await store.clearActiveHistory(sessionKey: key)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        #expect(store.messagesBySessionKey[other]?.count == 1)
    }

    @Test("MFA server switch keeps the old identity and challenge after failure, then commits the validated new session")
    func stagedMFASwitch() async {
        let store = makeStore()
        let generation = store.loginGeneration
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/auth/login" { return (200, #"{"mfa_required":true,"challenge":"challenge"}"#) }
            return (401, #"{"error":"invalid code"}"#)
        }
        defer { AuditURLProtocol.handler = nil }
        await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "password")
        #expect(store.loginGeneration == generation)
        #expect(store.currentUser?.username == "alice")
        #expect(store.mfaChallenge == "challenge")
        await store.submitTwoFactor(code: "bad")
        #expect(store.loginGeneration == generation)
        #expect(store.mfaChallenge == "challenge")
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/auth/login/2fa" {
                #expect(request.url?.host == "b.example.com")
                return (200, #"{"session_token":"new-token","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
            }
            if request.url!.path == "/api/groups" { return (200, #"{"groups":{}}"#) }
            return (200, "{}")
        }
        await store.submitTwoFactor(code: "123456")
        #expect(store.currentUser?.username == "bob")
        #expect(store.loginGeneration != generation)
        #expect(store.mfaChallenge == nil)
    }

    @Test("Every session switch and failed-message retry ends the current dictation lifecycle")
    func dictationLifecycle() async throws {
        let store = makeStore()
        store.voiceDictation.state = .recording
        store.selectedSessionId = "other"
        #expect(store.voiceDictation.state == .idle)
        store.voiceDictation.state = .transcribing
        store.selectedWorkspaceJid = "web:other"
        #expect(store.voiceDictation.state == .idle)
        AuditURLProtocol.handler = { _ in (500, #"{"error":"offline"}"#) }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "draft"
        store.voiceDictation.state = .recording
        #expect(await store.sendCurrentDraft() == false)
        #expect(store.voiceDictation.state == .idle)
        let pending = try #require(store.pendingOutgoing.values.first)
        store.voiceDictation.state = .recording
        await store.retryPendingMessage(pending.id)
        #expect(store.voiceDictation.state == .idle)
    }

    @Test("HCWorkspaceDirectoryLayout emits isolated sibling rows with unique IDs, pagination, and search expansion")
    func workspaceDirectoryLayoutBuilder() {
        let home = WorkspaceGroup(
            jid: "web:home",
            name: "Admin Home",
            folder: "home",
            isHome: true,
            isMyHome: true
        )
        let project = WorkspaceGroup(
            jid: "web:oncall",
            name: "报销财务 Oncall",
            folder: "oncall",
            isHome: false,
            isMyHome: false
        )
        let emptyWs = WorkspaceGroup(
            jid: "web:empty",
            name: "空工作区",
            folder: "empty",
            isHome: false,
            isMyHome: false
        )
        let projectSessions: [SessionInfo] = (1...8).map { i in
            SessionInfo(
                id: "s-\(i)",
                name: "会话 \(i)",
                status: i == 1 ? "running" : "idle",
                createdAt: "2026-12-06T00:00:00Z",
                lastMessagePreview: i == 7 ? "特殊关键词匹配" : nil
            )
        }
        let sessionsByWs: [String: [SessionInfo]] = [
            home.jid: [SessionInfo(id: "main", name: "主对话", createdAt: "2026-12-06T00:00:00Z")],
            project.jid: projectSessions,
            emptyWs.jid: [],
        ]

        // 1. Collapsed home + expanded project (paginated to 6) + expanded empty workspace
        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [home, project, emptyWs],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { $0 != home.jid },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )

        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.map(\.id) == [
            "ws-header#web:home",
            "ws-header#web:oncall",
            "web:oncall#s-1",
            "web:oncall#s-2",
            "web:oncall#s-3",
            "web:oncall#s-4",
            "web:oncall#s-5",
            "web:oncall#s-6",
            "ws-more#web:oncall",
            "ws-header#web:empty",
            "ws-empty#web:empty",
        ])

        // Swipe scopes are strictly isolated per sibling row and directly drive HCDirectoryRowActionsModifier
        #expect(rows[0].swipeScope == .workspace(workspace: home, canDeleteAndPin: false))
        #expect(rows[1].swipeScope == .workspace(workspace: project, canDeleteAndPin: true))
        for (offset, sessionIdx) in (2...7).enumerated() {
            #expect(rows[sessionIdx].swipeScope == .session(workspace: project, session: projectSessions[offset]))
        }
        #expect(rows[8].swipeScope == .disabled)
        #expect(rows[9].swipeScope == .workspace(workspace: emptyWs, canDeleteAndPin: true))
        #expect(rows[10].swipeScope == .disabled)

        if case let .workspaceHeader(_, _, count, hasRunning, isExpanded, _) = rows[1].kind {
            #expect(count == 8)
            #expect(hasRunning == true)
            #expect(isExpanded == true)
        } else {
            Issue.record("Expected workspaceHeader row for web:oncall")
        }
        if case let .showMore(jid, remaining) = rows[8].kind {
            #expect(jid == project.jid)
            #expect(remaining == 2)
        } else {
            Issue.record("Expected showMore row for web:oncall")
        }

        // 2. Expanded beyond initial limit emits collapse row instead of showMore
        let fullyExpanded = HCWorkspaceDirectoryLayout.rows(
            workspaces: [project],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in true },
            visibleSessionLimit: { _ in 12 },
            initialSessionsPerWorkspace: 6
        )
        #expect(fullyExpanded.last?.id == "ws-collapse#web:oncall")
        #expect(fullyExpanded.last?.swipeScope == .disabled)

        // 3. Loading empty workspace emits loading row with .disabled swipeScope
        let loadingRows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [emptyWs],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: true,
            isWorkspaceExpanded: { _ in true },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )
        #expect(loadingRows.map(\.id) == ["ws-header#web:empty", "ws-loading#web:empty"])
        #expect(loadingRows[1].swipeScope == .disabled)

        // 4. Search auto-expands collapsed workspaces and bypasses pagination for matching previews
        let searchRows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [project],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "特殊关键词",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )
        #expect(searchRows.map(\.id) == ["ws-header#web:oncall", "web:oncall#s-7"])
        #expect(searchRows[0].swipeScope == .workspace(workspace: project, canDeleteAndPin: true))
        #expect(searchRows[1].swipeScope == .session(workspace: project, session: projectSessions[6]))
    }

}
