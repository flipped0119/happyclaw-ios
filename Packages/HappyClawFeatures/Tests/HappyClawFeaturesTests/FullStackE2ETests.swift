import CryptoKit
import Foundation
import Network
import Testing
@testable import HappyClawCore
@testable import HappyClawFeatures
@testable import HappyClawKit

/// Full-stack loopback E2E tests driving the real `AppStore` + `HappyClawAPIClient` +
/// `HappyClawWebSocketClient` over real `URLSession` HTTP/1.1 and RFC 6455 WebSocket connections.
/// Wire shapes match `/Users/cosine/happyclaw/src/web.ts` and `src/turn-trace.ts` byte-for-byte.
@Suite("Full-Stack Loopback E2E")
struct FullStackE2ETests {
    @Test("End-to-end streaming, thinking isolation, queued follow-ups, reconnect snapshot, and zero dropped messages")
    @MainActor
    func fullStackBuild5EndToEndFlow() async throws {
        let server = try await LoopbackHappyClawServer()
        defer { server.stop() }

        let defaults = UserDefaults(suiteName: "happyclaw.e2e.\(UUID().uuidString)")!
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let store = AppStore(
            keychain: EphemeralKeychain(),
            userDefaults: defaults,
            urlSession: session,
            enableWebSocket: true
        )

        // 1. Real login + initial workspace/session/messages/follow-ups/WS bootstrap
        await store.signIn(
            serverURL: "http://127.0.0.1:\(server.port)",
            username: "e2e-tester",
            password: "e2e-password"
        )
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.workspaces.count == 1)
        #expect(store.selectedWorkspaceJid == LoopbackHappyClawServer.workspaceJid)
        #expect(store.selectedSessionId == LoopbackHappyClawServer.sessionId)
        #expect(store.activeMessages.count == 2)

        // Wait for live WebSocket connection to be established
        let connected = await waitUntil(timeoutMs: 3000) {
            store.wsConnected && server.wsConnectionCount >= 1
        }
        #expect(connected)

        // 2. Historical Turn Trace lazy load (validates SQLite integer is_from_me/has_trace,
        //    optional StepQuestion fields, and TraceEventRecord timestamp/detail wire shapes)
        let historicalReply = try #require(store.activeMessages.first(where: { $0.id == "m-hist-assistant" }))
        #expect(historicalReply.isFromMe == true)
        #expect(historicalReply.hasTrace == true)
        #expect(historicalReply.turnId == "turn-hist-1")

        await store.loadTurnTrace(for: historicalReply)
        let resolvedHistSteps = try #require(store.turnTrace(for: historicalReply)?.resolvedSteps)
        #expect(resolvedHistSteps.contains(where: { $0.kind == .thinking && ($0.text?.contains("历史深度思考") ?? false) }))
        #expect(resolvedHistSteps.contains(where: { $0.kind == .tool && $0.toolName == "AskUserQuestion" }))
        let questionStep = try #require(resolvedHistSteps.first(where: { $0.toolName == "AskUserQuestion" }))
        #expect(questionStep.questions?.first?.options == ["继续发布", "先看日志"])
        #expect(questionStep.questions?.first?.multiSelect == false)
        #expect(questionStep.questions?.first?.descriptions == [])

        // 3. Send live message -> server starts run -> streams main thinking + nested subagent thinking (isolated)
        await store.sendCurrentDraft(overrideText: "执行端到端回归测试", mode: .queue)
        #expect(store.activeMessages.contains(where: { $0.content == "执行端到端回归测试" && !$0.isFromMe }))

        server.broadcastWS([
            "type": "run_started",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "runId": "run-e2e-1",
        ])
        server.broadcastWS([
            "type": "stream_event",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "event": [
                "eventType": "thinking_delta",
                "text": "**规划检查项**\n主 Agent 正在检查核心路径。",
            ],
        ])
        // Nested subagent thinking MUST NOT overwrite or pollute main thinking!
        server.broadcastWS([
            "type": "stream_event",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "event": [
                "eventType": "thinking_delta",
                "text": "子 Agent 内部草稿不应混入主思考",
                "isNested": true,
                "parentToolUseId": "tool-agent-sub-1",
            ],
        ])
        server.broadcastWS([
            "type": "stream_event",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "event": [
                "eventType": "tool_use_start",
                "toolUseId": "tool-read-1",
                "toolName": "Read",
                "toolInputSummary": "ChatFeatureView.swift",
            ],
        ])
        server.broadcastWS([
            "type": "stream_event",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "event": [
                "eventType": "tool_result",
                "toolUseId": "tool-read-1",
                "toolName": "Read",
                "toolResultPreview": "OK 200 lines",
            ],
        ])
        server.broadcastWS([
            "type": "stream_event",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "event": [
                "eventType": "text_delta",
                "text": "端到端检查已完成，所有核心链路正常。",
            ],
        ])

        let streamArrived = await waitUntil(timeoutMs: 3000) {
            store.activeReducer.isStreaming
                && store.activeReducer.partialText == "端到端检查已完成，所有核心链路正常。"
                && store.activeReducer.steps.count >= 2
        }
        #expect(streamArrived)
        #expect(store.activeReducer.combinedThinkingText.contains("主 Agent 正在检查核心路径"))
        #expect(!store.activeReducer.combinedThinkingText.contains("子 Agent 内部草稿"))

        // 4. Mid-run queued follow-ups (1:1 Web queue panel) + live edit / moveUp / cancel actions
        await store.sendCurrentDraft(overrideText: "第一条排队追问", mode: .queue)
        await store.sendCurrentDraft(overrideText: "第二条排队追问", mode: .queue)

        let queueSynced = await waitUntil(timeoutMs: 3000) {
            store.activeFollowUps.count == 2
        }
        #expect(queueSynced)
        // Queued follow-ups stay in the composer dock and never leak into the transcript
        #expect(!store.activeMessages.contains(where: { $0.content == "第一条排队追问" }))
        #expect(!store.activeMessages.contains(where: { $0.content == "第二条排队追问" }))

        let firstFollowUpId = try #require(store.activeFollowUps.first?.id)
        let secondFollowUpId = try #require(store.activeFollowUps.last?.id)

        // Edit 2nd queued item
        let edited = await store.actOnFollowUp(
            messageId: secondFollowUpId,
            action: .edit,
            content: "第二条追问（已编辑）"
        )
        #expect(edited)
        let editReflected = await waitUntil(timeoutMs: 2000) {
            store.activeFollowUps.first(where: { $0.id == secondFollowUpId })?.content == "第二条追问（已编辑）"
        }
        #expect(editReflected)

        // Move 2nd item up to #1
        let moved = await store.actOnFollowUp(messageId: secondFollowUpId, action: .moveUp)
        #expect(moved)
        let moveReflected = await waitUntil(timeoutMs: 2000) {
            store.activeFollowUps.first?.id == secondFollowUpId
        }
        #expect(moveReflected)

        // Cancel original 1st item
        let cancelled = await store.actOnFollowUp(messageId: firstFollowUpId, action: .cancel)
        #expect(cancelled)
        let cancelReflected = await waitUntil(timeoutMs: 2000) {
            store.activeFollowUps.count == 1 && store.activeFollowUps.first?.id == secondFollowUpId
        }
        #expect(cancelReflected)

        // 5. Server sends `run_finished` BEFORE `new_message` (zero blank flash!)
        //    Then sends `new_message` using web.ts:2606 format (base chatJid + agentId) + `message_trace`
        server.broadcastWS([
            "type": "run_finished",
            "chatJid": LoopbackHappyClawServer.runtimeJid,
            "runId": "run-e2e-1",
            "reason": "completed",
            "finishedAt": "2026-12-06T01:10:00.000Z",
        ])

        let syntheticPromoted = await waitUntil(timeoutMs: 2000) {
            !store.activeReducer.isStreaming
                && store.activeMessages.contains(where: {
                    $0.isFromMe && $0.content == "端到端检查已完成，所有核心链路正常。"
                })
        }
        #expect(syntheticPromoted)
        let syntheticReply = try #require(store.activeMessages.last)
        #expect(syntheticReply.steps?.contains(where: { $0.kind == .thinking }) == true)

        // Now deliver the durable `new_message` with base chatJid + separate agentId (exact web.ts:2606 shape!)
        server.appendPersistedMessage([
            "id": "m-live-assistant-1",
            "chat_jid": LoopbackHappyClawServer.runtimeJid,
            "sender": "assistant",
            "sender_name": "HappyClaw",
            "content": "端到端检查已完成，所有核心链路正常。",
            "timestamp": "2026-12-06T01:10:01.000Z",
            "is_from_me": true,
            "turn_id": "turn-live-1",
        ])
        server.broadcastWS([
            "type": "new_message",
            "chatJid": LoopbackHappyClawServer.workspaceJid,
            "agentId": LoopbackHappyClawServer.sessionId,
            "message": [
                "id": "m-live-assistant-1",
                "chat_jid": LoopbackHappyClawServer.runtimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": "端到端检查已完成，所有核心链路正常。",
                "timestamp": "2026-12-06T01:10:01.000Z",
                "is_from_me": true,
                "turn_id": "turn-live-1",
            ],
        ])

        let durableMerged = await waitUntil(timeoutMs: 2000) {
            store.activeMessages.contains(where: { $0.id == "m-live-assistant-1" })
        }
        #expect(durableMerged)
        // Must NOT duplicate the synthetic reply!
        let matchingReplies = store.activeMessages.filter {
            $0.isFromMe && $0.content == "端到端检查已完成，所有核心链路正常。"
        }
        #expect(matchingReplies.count == 1)
        #expect(matchingReplies.first?.id == "m-live-assistant-1")
        #expect(matchingReplies.first?.steps?.contains(where: { $0.kind == .thinking }) == true)

        // Announce `message_trace` (exact web.ts:2664 shape)
        server.broadcastWS([
            "type": "message_trace",
            "chatJid": LoopbackHappyClawServer.workspaceJid,
            "agentId": LoopbackHappyClawServer.sessionId,
            "messageChatJid": LoopbackHappyClawServer.runtimeJid,
            "messageId": "m-live-assistant-1",
            "turnId": "turn-live-1",
        ])
        let traceFlagUpdated = await waitUntil(timeoutMs: 2000) {
            store.activeMessages.first(where: { $0.id == "m-live-assistant-1" })?.hasTrace == true
        }
        #expect(traceFlagUpdated)

        // 6. Test `message_deleted` WS frame (exact web.ts:2637 shape)
        server.broadcastWS([
            "type": "new_message",
            "chatJid": LoopbackHappyClawServer.workspaceJid,
            "agentId": LoopbackHappyClawServer.sessionId,
            "message": [
                "id": "m-ephemeral-delete",
                "chat_jid": LoopbackHappyClawServer.runtimeJid,
                "sender": "user-1",
                "sender_name": "Tester",
                "content": "临时待撤回消息",
                "timestamp": "2026-12-06T01:10:05.000Z",
                "is_from_me": false,
            ],
        ])
        let tempArrived = await waitUntil(timeoutMs: 2000) {
            store.activeMessages.contains(where: { $0.id == "m-ephemeral-delete" })
        }
        #expect(tempArrived)

        server.broadcastWS([
            "type": "message_deleted",
            "chatJid": LoopbackHappyClawServer.workspaceJid,
            "agentId": LoopbackHappyClawServer.sessionId,
            "messageChatJid": LoopbackHappyClawServer.runtimeJid,
            "messageId": "m-ephemeral-delete",
        ])
        let tempDeleted = await waitUntil(timeoutMs: 2000) {
            !store.activeMessages.contains(where: { $0.id == "m-ephemeral-delete" })
        }
        #expect(tempDeleted)

        // 7. Foreground resume (`handleAppDidBecomeActive`):
        //    Simulate missed message persisted while backgrounded + active run snapshot on reconnect!
        server.appendPersistedMessage([
            "id": "m-missed-while-bg",
            "chat_jid": LoopbackHappyClawServer.runtimeJid,
            "sender": "assistant",
            "sender_name": "HappyClaw",
            "content": "后台期间到达的消息绝不丢失",
            "timestamp": "2026-12-06T01:11:00.000Z",
            "is_from_me": true,
        ])
        server.configureReconnectSnapshot(
            runId: "run-e2e-2",
            thinkingText: "**恢复重连思考**\n重连后从 stream_snapshot 恢复实时思考。",
            partialText: "重连恢复的流式输出…"
        )

        let priorWSCount = server.wsConnectionCount
        await store.handleAppDidBecomeActive()

        let recovered = await waitUntil(timeoutMs: 4000) {
            server.wsConnectionCount > priorWSCount
                && store.activeMessages.contains(where: { $0.id == "m-missed-while-bg" })
                && store.activeReducer.isStreaming
                && store.activeReducer.partialText == "重连恢复的流式输出…"
                && store.activeReducer.combinedThinkingText.contains("重连后从 stream_snapshot 恢复实时思考")
        }
        #expect(recovered)
        // Older historical messages and live messages remain intact (union merge!)
        #expect(store.activeMessages.contains(where: { $0.id == "m-hist-user" }))
        #expect(store.activeMessages.contains(where: { $0.id == "m-hist-assistant" }))
        #expect(store.activeMessages.contains(where: { $0.id == "m-live-assistant-1" }))
        #expect(store.activeMessages.contains(where: { $0.id == "m-missed-while-bg" }))

        await store.signOut()
    }
}

// MARK: - Helpers

private final class EphemeralKeychain: CredentialStoring, @unchecked Sendable {
    private var stored: ServerCredentials?
    func load() -> ServerCredentials? { stored }
    func save(_ credentials: ServerCredentials) throws { stored = credentials }
    func clear() { stored = nil }
}

@MainActor
private func waitUntil(
    timeoutMs: Int,
    pollMs: Int = 25,
    condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(pollMs))
    }
    return condition()
}

// MARK: - Minimal Real TCP HTTP/1.1 + RFC 6455 WebSocket HappyClaw Loopback Server

private final class LoopbackHappyClawServer: @unchecked Sendable {
    static let workspaceJid = "web:ws-e2e-main"
    static let sessionId = "sess-e2e-1"
    static let runtimeJid = "\(workspaceJid)#agent:\(sessionId)"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "happyclaw.e2e.loopback")
    private let lock = NSLock()
    private(set) var port: UInt16

    private var wsClients: [NWConnection] = []
    private var _wsConnectionCount = 0
    private var persistedMessages: [[String: Any]]
    private var queuedFollowUps: [[String: Any]] = []
    private var nextMessageCounter = 1
    private var reconnectSnapshot: (runId: String, thinkingText: String, partialText: String)?

    var wsConnectionCount: Int {
        lock.withLock { _wsConnectionCount }
    }

    init() async throws {
        self.persistedMessages = [
            [
                "id": "m-hist-user",
                "chat_jid": Self.runtimeJid,
                "sender": "user-1",
                "sender_name": "E2E User",
                "content": "历史提问",
                "timestamp": "2026-12-06T00:01:00.000Z",
                "is_from_me": 0,
            ],
            [
                "id": "m-hist-assistant",
                "chat_jid": Self.runtimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": "这是带历史思考和步骤的回复。",
                "timestamp": "2026-12-06T00:01:10.000Z",
                "is_from_me": 1,
                "turn_id": "turn-hist-1",
                "has_trace": 1,
            ],
        ]

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        self.port = 0

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        let serverQueue = self.queue
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim(), let p = listener.port?.rawValue {
                        cont.resume(returning: p)
                    }
                case let .failed(err):
                    if resumed.claim() {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: serverQueue)
        }
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
        let clients = lock.withLock { () -> [NWConnection] in
            let list = wsClients
            wsClients.removeAll()
            return list
        }
        for c in clients {
            c.cancel()
        }
    }

    func appendPersistedMessage(_ msg: [String: Any]) {
        lock.withLock {
            persistedMessages.append(msg)
        }
    }

    func configureReconnectSnapshot(runId: String, thinkingText: String, partialText: String) {
        lock.withLock {
            reconnectSnapshot = (runId, thinkingText, partialText)
        }
    }

    func broadcastWS(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        let frame = Self.makeWSTextFrame(text)
        let clients = lock.withLock { wsClients }
        for conn in clients {
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHTTPRequest(on: conn, buffer: Data())
    }

    private func readHTTPRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var nextBuffer = buffer
            if let content { nextBuffer.append(content) }

            let headerEndMarker = Data("\r\n\r\n".utf8)
            guard let headerRange = nextBuffer.range(of: headerEndMarker) else {
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
                return
            }

            let headerData = nextBuffer[..<headerRange.lowerBound]
            let bodyStart = headerRange.upperBound
            let headerStr = String(decoding: headerData, as: UTF8.self)
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                conn.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                conn.cancel()
                return
            }
            let method = String(parts[0])
            let rawTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let availableBody = nextBuffer.count - bodyStart
            if availableBody < contentLength {
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
                return
            }

            let bodyData = nextBuffer[bodyStart ..< (bodyStart + contentLength)]

            if headers["upgrade"]?.lowercased() == "websocket",
               let wsKey = headers["sec-websocket-key"] {
                self.upgradeToWebSocket(conn: conn, key: wsKey)
                return
            }

            self.routeHTTP(conn: conn, method: method, rawTarget: rawTarget, bodyData: Data(bodyData))
        }
    }

    private func upgradeToWebSocket(conn: NWConnection, key: String) {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()
        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            let snapshot = self.lock.withLock { () -> (runId: String, thinkingText: String, partialText: String)? in
                self.wsClients.append(conn)
                self._wsConnectionCount += 1
                return self.reconnectSnapshot
            }
            if let snapshot {
                self.sendWSPayload(conn: conn, payload: [
                    "type": "active_run_snapshot",
                    "runs": [[
                        "chatJid": Self.runtimeJid,
                        "runId": snapshot.runId,
                        "startedAt": "2026-12-06T01:10:55.000Z",
                        "phase": "running",
                    ]],
                    "queuedChatJids": [],
                ])
                self.sendWSPayload(conn: conn, payload: [
                    "type": "stream_snapshot",
                    "chatJid": Self.runtimeJid,
                    "runId": snapshot.runId,
                    "snapshot": [
                        "partialText": snapshot.partialText,
                        "thinkingText": snapshot.thinkingText,
                        "isThinking": false,
                        "thinkingDurationMs": 1400,
                        "awaitingModel": false,
                        "activeTools": [],
                        "turnId": "turn-reconnect-2",
                    ],
                ])
            }
            self.drainWSClientFrames(conn: conn)
        })
    }

    private func sendWSPayload(conn: NWConnection, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        conn.send(content: Self.makeWSTextFrame(text), completion: .contentProcessed { _ in })
    }

    private func drainWSClientFrames(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.lock.withLock {
                    self.wsClients.removeAll { $0 === conn }
                }
                conn.cancel()
                return
            }
            // Reply Pong to Ping frames (opcode 0x9 -> 0xA)
            if let data = content, let first = data.first, (first & 0x0F) == 0x09 {
                let pong = Data([0x8A, 0x00])
                conn.send(content: pong, completion: .contentProcessed { _ in })
            }
            self.drainWSClientFrames(conn: conn)
        }
    }

    private func routeHTTP(conn: NWConnection, method: String, rawTarget: String, bodyData: Data) {
        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        let bodyJSON = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

        switch (method, path) {
        case ("POST", "/api/auth/login"):
            sendJSON(
                conn: conn,
                status: "200 OK",
                extraHeaders: ["Set-Cookie": "happyclaw_session=e2e-session-token-123; Path=/; HttpOnly"],
                object: [
                    "user": [
                        "id": "user-1",
                        "username": "e2e-tester",
                        "display_name": "E2E Tester",
                        "role": "admin",
                        "status": "active",
                    ],
                    "session_token": "e2e-session-token-123",
                ]
            )

        case ("POST", "/api/auth/logout"):
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("GET", "/api/groups"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "groups": [
                    Self.workspaceJid: [
                        "jid": Self.workspaceJid,
                        "name": "主工作区",
                        "folder": "main",
                        "isHome": true,
                        "isMyHome": true,
                        "interactionMode": "assistant",
                    ],
                ],
            ])

        case ("GET", let p) where p.hasSuffix("/agents"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "agents": [[
                    "id": Self.sessionId,
                    "name": "E2E 主会话",
                    "kind": "conversation",
                    "status": "idle",
                    "created_at": "2026-12-06T00:00:00.000Z",
                ]],
            ])

        case ("GET", let p) where p.contains("/turn-traces/"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "turn_id": "turn-hist-1",
                "thinking": "**历史深度思考**\n先检查配置再向用户确认。",
                "thinking_duration_ms": 2300,
                "steps": [
                    [
                        "id": "step-think-1",
                        "kind": "thinking",
                        "at": 1_765_000_000_000.0,
                        "endedAt": 1_765_000_002_300.0,
                        "status": "done",
                        "text": "**历史深度思考**\n先检查配置再向用户确认。",
                        "title": "历史深度思考",
                        "durationMs": 2300,
                    ],
                    [
                        "id": "step-q-1",
                        "kind": "tool",
                        "at": 1_765_000_002_400.0,
                        "endedAt": 1_765_000_002_600.0,
                        "status": "done",
                        "toolUseId": "tu-q-1",
                        "toolName": "AskUserQuestion",
                        "questions": [[
                            "question": "下一步要执行什么？",
                            "options": ["继续发布", "先看日志"],
                        ]],
                    ],
                ],
                "trace": [[
                    "id": "tr-1",
                    "timestamp": 1_765_000_002_400.0,
                    "kind": "tool",
                    "title": "工具 AskUserQuestion",
                    "detail": "options=2",
                ]],
                "steps_dropped": 0,
                "created_at": "2026-12-06T00:01:10.000Z",
            ])

        case ("GET", let p) where p.hasSuffix("/messages"):
            let msgs = lock.withLock { Array(persistedMessages.reversed()) }
            sendJSON(conn: conn, status: "200 OK", object: [
                "messages": msgs,
                "hasMore": false,
            ])

        case ("GET", "/api/follow-ups"):
            let items = lock.withLock { queuedFollowUps }
            sendJSON(conn: conn, status: "200 OK", object: ["items": items])

        case ("POST", "/api/messages"):
            let content = (bodyJSON["content"] as? String) ?? ""
            let (msgId, isQueued, itemsSnapshot) = lock.withLock { () -> (String, Bool, [[String: Any]]) in
                let idx = nextMessageCounter
                nextMessageCounter += 1
                let id = "m-user-\(idx)"
                if idx == 1 {
                    let msg: [String: Any] = [
                        "id": id,
                        "chat_jid": Self.runtimeJid,
                        "sender": "user-1",
                        "sender_name": "E2E Tester",
                        "content": content,
                        "timestamp": "2026-12-06T01:09:50.000Z",
                        "is_from_me": false,
                    ]
                    persistedMessages.append(msg)
                    return (id, false, queuedFollowUps)
                } else {
                    let item: [String: Any] = [
                        "id": id,
                        "chat_jid": Self.runtimeJid,
                        "sender": "user-1",
                        "sender_name": "E2E Tester",
                        "content": content,
                        "timestamp": "2026-12-06T01:09:5\(idx).000Z",
                        "delivery_mode": "queue",
                        "delivery_status": "queued",
                        "delivery_priority": idx,
                    ]
                    queuedFollowUps.append(item)
                    return (id, true, queuedFollowUps)
                }
            }
            sendJSON(conn: conn, status: "200 OK", object: [
                "success": true,
                "messageId": msgId,
                "timestamp": "2026-12-06T01:09:55.000Z",
                "disposition": isQueued ? "queued" : "started",
                "runId": "run-e2e-1",
            ])
            if isQueued {
                broadcastWS([
                    "type": "follow_up_update",
                    "chatJid": Self.workspaceJid,
                    "agentId": Self.sessionId,
                    "items": itemsSnapshot,
                ])
            }

        case ("POST", let p) where p.hasPrefix("/api/follow-ups/") && p.hasSuffix("/action"):
            let trimmed = p.replacingOccurrences(of: "/api/follow-ups/", with: "")
                .replacingOccurrences(of: "/action", with: "")
            let msgId = trimmed.removingPercentEncoding ?? trimmed
            let action = (bodyJSON["action"] as? String) ?? ""
            let itemsSnapshot = lock.withLock { () -> [[String: Any]] in
                switch action {
                case "edit":
                    if let idx = queuedFollowUps.firstIndex(where: { ($0["id"] as? String) == msgId }),
                       let nextText = bodyJSON["content"] as? String {
                        queuedFollowUps[idx]["content"] = nextText
                    }
                case "move_up":
                    if let idx = queuedFollowUps.firstIndex(where: { ($0["id"] as? String) == msgId }), idx > 0 {
                        queuedFollowUps.swapAt(idx, idx - 1)
                    }
                case "move_down":
                    if let idx = queuedFollowUps.firstIndex(where: { ($0["id"] as? String) == msgId }), idx + 1 < queuedFollowUps.count {
                        queuedFollowUps.swapAt(idx, idx + 1)
                    }
                case "cancel", "steer":
                    queuedFollowUps.removeAll { ($0["id"] as? String) == msgId }
                default:
                    break
                }
                return queuedFollowUps
            }
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true, "message": "updated"])
            broadcastWS([
                "type": "follow_up_update",
                "chatJid": Self.workspaceJid,
                "agentId": Self.sessionId,
                "items": itemsSnapshot,
            ])

        case ("GET", let p) where p.hasSuffix("/context-usage"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "usedTokens": 12400,
                "contextWindow": 200000,
                "percentage": 6.2,
            ])

        case ("GET", let p) where p.hasSuffix("/files"):
            sendJSON(conn: conn, status: "200 OK", object: ["entries": []])

        case ("GET", let p) where p.hasSuffix("/model-options"):
            sendJSON(conn: conn, status: "200 OK", object: ["options": []])

        case ("GET", let p) where p.contains("/model"):
            sendJSON(conn: conn, status: "200 OK", object: [
                "effective": [
                    "model": "claude-opus-4-6",
                    "effort": "high",
                    "connectionName": "Anthropic",
                ],
                "available": [],
            ])

        default:
            sendJSON(conn: conn, status: "200 OK", object: [:])
        }
    }

    private func sendJSON(
        conn: NWConnection,
        status: String,
        extraHeaders: [String: String] = [:],
        object: Any
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var response = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func makeWSTextFrame(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var frame = Data()
        frame.append(0x81) // FIN + text frame
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= Int(UInt16.max) {
            frame.append(126)
            var len = UInt16(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var len = UInt64(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
