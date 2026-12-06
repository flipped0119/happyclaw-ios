import Foundation
import Testing
@testable import HappyClawKit

private actor MockWebSocketScript {
    struct Attempt: Sendable {
        let openError: (any Error)?
        let messages: [WebSocketRawMessage]
        let receiveError: (any Error)?
    }

    private var attempts: [Attempt]
    private(set) var recordedRequests: [URLRequest] = []
    private(set) var recordedBackoffs: [UInt64] = []

    init(attempts: [Attempt]) {
        self.attempts = attempts
    }

    func nextAttempt(for request: URLRequest) -> Attempt {
        recordedRequests.append(request)
        if attempts.isEmpty {
            return Attempt(openError: URLError(.cannotConnectToHost), messages: [], receiveError: nil)
        }
        return attempts.removeFirst()
    }

    func recordBackoff(_ seconds: UInt64) {
        recordedBackoffs.append(seconds)
    }
}

private actor TransportState {
    private var messages: [WebSocketRawMessage] = []
    private var receiveError: (any Error)?
    private var closed = false
    private var waitContinuation: CheckedContinuation<Void, any Error>?

    func load(_ attempt: MockWebSocketScript.Attempt) {
        messages = attempt.messages
        receiveError = attempt.receiveError
    }

    func nextMessage() async throws -> WebSocketRawMessage {
        if closed {
            throw CancellationError()
        }
        if !messages.isEmpty {
            return messages.removeFirst()
        }
        if let receiveError {
            throw receiveError
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if closed {
                continuation.resume(throwing: CancellationError())
            } else {
                waitContinuation = continuation
            }
        }
        throw CancellationError()
    }

    func close() {
        closed = true
        let pending = waitContinuation
        waitContinuation = nil
        pending?.resume(throwing: CancellationError())
    }
}

private final class TransportCloseCounter: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var count = 0

    var value: Int { lock.withLock { count } }
    func record() { lock.withLock { count += 1 } }
}

/// Lets tests hold a reconnect in backoff without relying on wall-clock sleeps.
private final class BackoffGate: Sendable {
    let delays: AsyncStream<UInt64>
    private let delayContinuation: AsyncStream<UInt64>.Continuation
    private let resumes: AsyncStream<Void>
    private let resumeContinuation: AsyncStream<Void>.Continuation

    init() {
        (delays, delayContinuation) = AsyncStream.makeStream(of: UInt64.self)
        (resumes, resumeContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    func sleep(_ seconds: UInt64) async {
        delayContinuation.yield(seconds)
        for await _ in resumes { break }
    }

    func resume() { resumeContinuation.yield(()) }
}

private final class ScriptedTransport: WebSocketTransport {
    private let request: URLRequest
    private let script: MockWebSocketScript
    private let state = TransportState()
    private let closeCounter: TransportCloseCounter?

    init(request: URLRequest, script: MockWebSocketScript, closeCounter: TransportCloseCounter? = nil) {
        self.request = request
        self.script = script
        self.closeCounter = closeCounter
    }

    func open() async throws {
        let attempt = await script.nextAttempt(for: request)
        await state.load(attempt)
        if let openError = attempt.openError {
            throw openError
        }
    }

    func receive() async throws -> WebSocketRawMessage {
        try await state.nextMessage()
    }

    func close() {
        closeCounter?.record()
        Task { await state.close() }
    }
}

@Suite("HappyClawWebSocketClient")
struct HappyClawWebSocketTests {
    @Test("Parses new_message, agent_reply, run lifecycle, and agent_error frames")
    func parsesStandardFrames() {
        let newMessageJSON = """
        {
          "type": "new_message",
          "chatJid": "web:w1#agent:s1",
          "message": {
            "id": "m1",
            "chat_jid": "web:w1#agent:s1",
            "sender": "u1",
            "sender_name": "Alice",
            "content": "hello",
            "timestamp": "2026-12-05T08:00:00Z",
            "is_from_me": false
          }
        }
        """
        if case let .newMessage(chatJid, msg) = HappyClawWebSocketClient.parseFrame(newMessageJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(msg.id == "m1")
            #expect(msg.content == "hello")
        } else {
            Issue.record("Expected newMessage")
        }

        let replyJSON = #"{"type":"agent_reply","chatJid":"web:w1#agent:s1","text":"done","runId":"r1"}"#
        if case let .agentReply(chatJid, text, runId) = HappyClawWebSocketClient.parseFrame(replyJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(text == "done")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected agentReply")
        }

        let startedJSON = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1"}"#
        if case let .runStarted(chatJid, runId) = HappyClawWebSocketClient.parseFrame(startedJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected runStarted")
        }

        let finishedJSON = #"{"type":"run_finished","chatJid":"web:w1#agent:s1","runId":"r1"}"#
        if case let .runFinished(chatJid, runId) = HappyClawWebSocketClient.parseFrame(finishedJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected runFinished")
        }

        let errorJSON = #"{"type":"agent_error","chatJid":"web:w1#agent:s1","error":"rate limited"}"#
        if case let .agentError(chatJid, message) = HappyClawWebSocketClient.parseFrame(errorJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(message == "rate limited")
        } else {
            Issue.record("Expected agentError")
        }
    }

    @Test("Ignores unknown or malformed frames safely")
    func ignoresUnknownAndInvalidFrames() {
        #expect(HappyClawWebSocketClient.parseFrame("not-json") == nil)
        #expect(HappyClawWebSocketClient.parseFrame(#"{"type":"pong"}"#) == nil)
        #expect(HappyClawWebSocketClient.parseFrame(#"{"type":"stream_event"}"#) == nil)
    }

    @Test("Failed handshakes never emit connected and escalate backoff exponentially")
    func failedHandshakesEscalateBackoffWithoutConnected() async {
        let script = MockWebSocketScript(attempts: [])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var connectedCount = 0
        var disconnectedCount = 0

        eventLoop: for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
            case .disconnected:
                disconnectedCount += 1
                if disconnectedCount >= 7 {
                    await client.disconnect()
                    break eventLoop
                }
            default:
                break
            }
        }

        let backoffs = await script.recordedBackoffs
        #expect(connectedCount == 0)
        #expect(backoffs.count >= 6)
        #expect(Array(backoffs.prefix(6)) == [1, 2, 4, 8, 16, 16])
    }

    @Test("First received frame resets backoff after failed handshakes")
    func firstFrameResetsBackoff() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: URLError(.timedOut), messages: [], receiveError: nil),
            .init(openError: URLError(.timedOut), messages: [], receiveError: nil),
            .init(
                openError: nil,
                messages: [.text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1"}"#)],
                receiveError: URLError(.networkConnectionLost)
            ),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var kinds: [String] = []
        var connectedCount = 0

        eventLoop: for await event in stream {
            switch event {
            case .connected:
                kinds.append("connected")
                connectedCount += 1
                if connectedCount == 2 {
                    await client.disconnect()
                    break eventLoop
                }
            case .disconnected:
                kinds.append("disconnected")
            case .runStarted:
                kinds.append("runStarted")
            default:
                break
            }
        }

        let backoffs = await script.recordedBackoffs
        let requests = await script.recordedRequests
        #expect(kinds == ["disconnected", "disconnected", "connected", "runStarted", "disconnected", "connected"])
        #expect(backoffs == [1, 2, 1])
        #expect(requests.first?.url?.absoluteString == "wss://claw.example.com/ws")
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok.sig")
    }

    @Test("disconnect() cancels active backoff sleep and finishes event stream")
    func disconnectCancelsBackoffSleep() async {
        let script = MockWebSocketScript(attempts: [])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { _ in
                try await Task.sleep(for: .seconds(60))
            }
        )

        let stream = await client.events()
        var sawDisconnected = false
        for await event in stream {
            if case .disconnected = event {
                sawDisconnected = true
                await client.disconnect()
            }
        }

        #expect(sawDisconnected == true)
    }

    @Test("Resolves new_message runtime JID from message.chat_jid when top-level chatJid lacks #agent:")
    func resolvesNewMessageRuntimeJid() throws {
        let json = """
        {
          "type": "new_message",
          "chatJid": "web:w1",
          "message": {
            "id": "m-runtime",
            "chat_jid": "web:w1#agent:s9",
            "sender": "assistant",
            "sender_name": "HappyClaw",
            "content": "不要丢这条消息",
            "timestamp": "2026-12-06T01:00:00Z",
            "is_from_me": true,
            "has_trace": true,
            "turn_id": "turn-42",
            "source_kind": "sdk_final"
          }
        }
        """
        let parsed = try #require(HappyClawWebSocketClient.parseFrame(json))
        guard case let .newMessage(chatJid, msg) = parsed else {
            Issue.record("Expected newMessage")
            return
        }
        #expect(chatJid == "web:w1#agent:s9")
        #expect(msg.id == "m-runtime")
        #expect(msg.hasTrace == true)
        #expect(msg.turnId == "turn-42")
        #expect(msg.sourceKind == "sdk_final")
    }

    @Test("Parses message_deleted, message_trace, active_run_snapshot, stream_snapshot, and follow_up_update frames")
    func parsesBuild5RealtimeFrames() throws {
        let delJSON = #"{"type":"message_deleted","chatJid":"web:w1","messageChatJid":"web:w1#agent:s2","messageId":"m-del-1"}"#
        if case let .messageDeleted(chatJid, messageId) = HappyClawWebSocketClient.parseFrame(delJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(messageId == "m-del-1")
        } else {
            Issue.record("Expected messageDeleted")
        }

        let traceJSON = #"{"type":"message_trace","chatJid":"web:w1","messageChatJid":"web:w1#agent:s2","messageId":"m-9","turnId":"t-99"}"#
        if case let .messageTrace(chatJid, messageId, turnId) = HappyClawWebSocketClient.parseFrame(traceJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(messageId == "m-9")
            #expect(turnId == "t-99")
        } else {
            Issue.record("Expected messageTrace")
        }

        let activeRunsJSON = """
        {
          "type": "active_run_snapshot",
          "runs": [{"chatJid": "web:w1#agent:s2", "runId": "r-7", "startedAt": "2026-12-06T01:00:00Z", "phase": "running"}],
          "queuedChatJids": ["web:w1#agent:s3"]
        }
        """
        if case let .activeRunSnapshot(runs, queued, _) = HappyClawWebSocketClient.parseFrame(activeRunsJSON) {
            #expect(runs.count == 1)
            #expect(runs[0].chatJid == "web:w1#agent:s2")
            #expect(runs[0].runId == "r-7")
            #expect(queued == ["web:w1#agent:s3"])
        } else {
            Issue.record("Expected activeRunSnapshot")
        }

        let snapJSON = """
        {
          "type": "stream_snapshot",
          "chatJid": "web:w1#agent:s2",
          "runId": "r-7",
          "snapshot": {
            "partialText": "正在输出",
            "thinkingText": "**思考中**\\n先分析日志",
            "thinkingDurationMs": 2300,
            "isThinking": true,
            "awaitingModel": false,
            "activeTools": [
              {"toolUseId": "t1", "toolName": "Bash", "toolInputSummary": "git status", "isNested": false}
            ],
            "progress": [{"text": "执行步骤 1"}]
          }
        }
        """
        if case let .streamSnapshot(chatJid, runId, snap) = HappyClawWebSocketClient.parseFrame(snapJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(runId == "r-7")
            #expect(snap.partialText == "正在输出")
            #expect(snap.thinkingText.contains("思考中"))
            #expect(snap.isThinking == true)
            #expect(snap.activeTools.count == 1)
            #expect(snap.progress == ["执行步骤 1"])
        } else {
            Issue.record("Expected streamSnapshot")
        }

        let followUpJSON = """
        {
          "type": "follow_up_update",
          "chatJid": "web:w1#agent:s2",
          "items": [
            {
              "id": "fu-1",
              "chat_jid": "web:w1#agent:s2",
              "sender_name": "Cosine",
              "content": "接着帮我检查键盘吸附",
              "timestamp": "2026-12-06T01:02:00Z",
              "delivery_status": "queued",
              "delivery_mode": "queue",
              "queue_position": 1
            }
          ],
          "transition": {
            "id": "fu-1",
            "delivery_status": "queued",
            "delivery_run_id": "run-1",
            "delivery_updated_at": "2026-12-06T01:02:00Z"
          }
        }
        """
        if case let .followUpUpdate(chatJid, items, transition) = HappyClawWebSocketClient.parseFrame(followUpJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(items.count == 1)
            #expect(items[0].id == "fu-1")
            #expect(items[0].deliveryStatus == "queued")
            #expect(transition?.deliveryStatus == "queued")
        } else {
            Issue.record("Expected followUpUpdate")
        }
    }

    @Test("Handshakes immediately closed without frames keep exponential backoff")
    func shortLivedConnectionsEscalateBackoff() async {
        let script = MockWebSocketScript(attempts: Array(repeating:
            .init(openError: nil, messages: [], receiveError: URLError(.networkConnectionLost)), count: 8))
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var failures = 0
        for await event in stream {
            if case .disconnected = event {
                failures += 1
                if failures == 7 {
                    await client.disconnect()
                    break
                }
            }
        }
        let backoffs = await script.recordedBackoffs
        #expect(Array(backoffs.prefix(6)) == [1, 2, 4, 8, 16, 16])
    }

    @Test("forceReconnect during backoff cannot skip the next retry delay")
    func forceReconnectDuringBackoffIsIgnored() async throws {
        let script = MockWebSocketScript(attempts: [])
        let gate = BackoffGate()
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await gate.sleep($0) }
        )
        let stream = await client.events()
        var events = stream.makeAsyncIterator()
        var delays = gate.delays.makeAsyncIterator()
        _ = await events.next()
        #expect(await delays.next() == 1)
        for _ in 0..<3 { await client.forceReconnect() }
        gate.resume()
        _ = await events.next()
        #expect(await delays.next() == 2)
        let requests = await script.recordedRequests
        #expect(requests.count == 2)
        await client.disconnect()
        gate.resume()
    }

    @Test("Repeated forceReconnect notifications within two seconds do not close the new transport")
    func forceReconnectIsThrottled() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let closes = TransportCloseCounter()
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script, closeCounter: closes) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var connections = 0
        for await event in stream {
            if case .connected = event {
                connections += 1
                if connections == 1 {
                    await client.forceReconnect()
                } else {
                    let before = closes.value
                    for _ in 0..<3 { await client.forceReconnect() }
                    #expect(closes.value == before)
                    #expect(await script.recordedRequests.count == 2)
                    await client.disconnect()
                    break
                }
            }
        }
    }

    @Test("forceReconnect cycles immediately without waiting for backoff sleep")
    func forceReconnectSkipsBackoff() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var connectedCount = 0
        for await event in stream {
            if case .connected = event {
                connectedCount += 1
                if connectedCount == 1 {
                    await client.forceReconnect()
                } else if connectedCount == 2 {
                    await client.disconnect()
                    break
                }
            }
        }

        let backoffs = await script.recordedBackoffs
        #expect(connectedCount == 2)
        #expect(backoffs.isEmpty)
    }

    @Test("Fault-tolerant ChatMessage and new_message frame decoding never drops replies with sparse or evolving metadata")
    func newMessageDecodesSparseAndUnknownMetadataWithoutDropping() throws {
        // 1. Missing sender / sender_name / timestamp + malformed steps & workflow_runs payload
        let rawFrame = """
        {
          "type": "new_message",
          "chatJid": "web:home",
          "agentId": "sess-1",
          "message": {
            "id": "msg-sparse-1",
            "chat_jid": "web:home#agent:sess-1",
            "content": "服务端已完成处理。",
            "is_from_me": 1,
            "source_kind": "proactive_sdk_fallback",
            "steps": "unexpected-non-array",
            "workflow_runs": [
              { "taskId": "wf-1", "status": "completed", "phases": [{ "index": 0 }], "agents": [{ "index": 0, "state": "done" }] }
            ]
          }
        }
        """
        let event = try #require(HappyClawWebSocketClient.parseFrame(rawFrame))
        guard case let .newMessage(chatJid, msg) = event else {
            Issue.record("Expected .newMessage event, got \(event)")
            return
        }
        #expect(chatJid == "web:home#agent:sess-1")
        #expect(msg.id == "msg-sparse-1")
        #expect(msg.content == "服务端已完成处理。")
        #expect(msg.isFromMe == true)
        #expect(msg.sender == "")
        #expect(msg.senderName == "")
        #expect(msg.sourceKind == "proactive_sdk_fallback")
        #expect(msg.steps == nil)
        #expect(msg.workflowRuns?.count == 1)
        #expect(msg.workflowRuns?.first?.taskId == "wf-1")
        #expect(msg.workflowRuns?.first?.summary == "")
        #expect(msg.workflowRuns?.first?.phases.first?.title == "")
        #expect(msg.workflowRuns?.first?.agents.first?.label == "")

        // 2. Malformed workflow_runs type (object instead of array) degrades to nil without dropping the message
        let rawMalformedWorkflow = """
        {
          "type": "new_message",
          "chatJid": "web:home#agent:sess-1",
          "message": {
            "id": "msg-sparse-2",
            "content": "另一条回复",
            "is_from_me": true,
            "workflow_runs": { "unexpected": true }
          }
        }
        """
        let event2 = try #require(HappyClawWebSocketClient.parseFrame(rawMalformedWorkflow))
        guard case let .newMessage(_, msg2) = event2 else {
            Issue.record("Expected .newMessage event2, got \(event2)")
            return
        }
        #expect(msg2.id == "msg-sparse-2")
        #expect(msg2.content == "另一条回复")
        #expect(msg2.workflowRuns == nil)
    }
}
