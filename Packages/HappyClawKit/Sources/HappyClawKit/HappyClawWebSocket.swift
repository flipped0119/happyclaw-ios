import Foundation

public enum HappyClawSocketEvent: Sendable {
    case connected
    case disconnected(reason: String?)
    case resumed(replayed: Int, gap: Bool)
    case newMessage(chatJid: String, message: ChatMessage)
    case messageDeleted(chatJid: String, messageId: String)
    case messageTrace(chatJid: String, messageId: String, turnId: String)
    case agentReply(chatJid: String, text: String, runId: String?)
    case streamEvent(chatJid: String, payload: StreamEventPayload)
    case activeRunSnapshot(runs: [ActiveRunEntry], queuedChatJids: [String], usageLimitWaits: [UsageLimitWait] = [])
    case streamSnapshot(chatJid: String, runId: String?, snapshot: StreamSnapshotPayload)
    case followUpUpdate(chatJid: String, items: [QueuedFollowUp], transition: FollowUpTransition?)
    case runStarted(chatJid: String, runId: String?)
    case runFinished(chatJid: String, runId: String?)
    case usageLimitWait(UsageLimitWait)
    case workItemUpdated(WorkItem)
    case automationChanged(id: String, deleted: Bool)
    case automationRunUpdated(id: String, run: AutomationRunRecord)
    case contextUsage(chatJid: String, usage: ContextUsage)
    case runnerState(chatJid: String, state: String)
    case agentError(chatJid: String, message: String)
}

enum WebSocketRawMessage: Sendable {
    case text(String)
    case data(Data)
}

protocol WebSocketTransport: Sendable {
    func open() async throws
    func receive() async throws -> WebSocketRawMessage
    func sendPing() async throws
    func close()
}

extension WebSocketTransport {
    func sendPing() async throws {}
}

/// Callback completion and timeout share one terminal result. Unlike a task-group race,
/// this never waits for a missing URLSession callback after timeout or cancellation.
private final class PongCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?
    private var continuation: CheckedContinuation<Void, any Error>?

    func install(_ continuation: CheckedContinuation<Void, any Error>) {
        let result: Result<Void, any Error>? = lock.withLock {
            if let result = self.result { return result }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    /// `beforeResume` runs only for the winning result and before the waiter resumes, so a
    /// timed-out or cancelled waiter always observes an already-closed socket.
    @discardableResult
    func finish(_ result: Result<Void, any Error>, beforeResume: (() -> Void)? = nil) -> Bool {
        let (won, pending) = lock.withLock {
            guard self.result == nil else { return (false, Optional<CheckedContinuation<Void, any Error>>.none) }
            self.result = result
            let pending = continuation
            continuation = nil
            return (true, pending)
        }
        if won { beforeResume?() }
        pending?.resume(with: result)
        return won
    }
}

func waitForPong(
    timeout: Duration = .seconds(8),
    send: @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void,
    close: @escaping @Sendable () -> Void
) async throws {
    let completion = PongCompletion()
    let watchdog = Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        completion.finish(.failure(URLError(.timedOut)), beforeResume: close)
    }
    defer { watchdog.cancel() }
    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            completion.install(continuation)
            send { error in
                if let error { completion.finish(.failure(error)) }
                else { completion.finish(.success(())) }
            }
        }
    } onCancel: {
        completion.finish(.failure(CancellationError()), beforeResume: close)
    }
}

internal final class URLSessionWebSocketTransport: NSObject, URLSessionWebSocketDelegate, WebSocketTransport, @unchecked Sendable {
    /// Shared long-lived URLSession for WebSocket connections so TCP/TLS session tickets,
    /// DNS cache, and multipath handover state stay warm across reconnects.
    private static let sharedWebSocketSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.networkServiceType = .responsiveData
        #if os(iOS)
        config.multipathServiceType = .handover
        config.shouldUseExtendedBackgroundIdleMode = true
        #endif
        return URLSession(configuration: config)
    }()

    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var openContinuation: CheckedContinuation<Void, any Error>?
    private var openResult: Result<Void, any Error>?

    init(request: URLRequest, customSession: URLSession? = nil) {
        let session = customSession ?? Self.sharedWebSocketSession
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        self.task = task
        super.init()
        task.delegate = self
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if let immediate = registerOpenContinuation(continuation) {
                    continuation.resume(with: immediate)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            close()
        }
    }

    func receive() async throws -> WebSocketRawMessage {
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: { [task] in
            task.cancel(with: .goingAway, reason: nil)
        }
        switch message {
        case let .string(text):
            return .text(text)
        case let .data(data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    internal static func awaitPing(
        timeoutNanoseconds: UInt64,
        trigger: @Sendable @escaping (@Sendable @escaping ((any Error)?) -> Void) -> Void
    ) async throws {
        try await waitForPong(timeout: .nanoseconds(Int64(clamping: timeoutNanoseconds)), send: trigger, close: {})
    }

    func sendPing() async throws {
        try await waitForPong(send: { [task] callback in
            task.sendPing(pongReceiveHandler: callback)
        }, close: { [weak self] in self?.close() })
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        finishOpen(with: .failure(CancellationError()))
    }

    private func registerOpenContinuation(
        _ continuation: CheckedContinuation<Void, any Error>
    ) -> Result<Void, any Error>? {
        lock.withLock {
            if let existing = openResult {
                return existing
            }
            openContinuation = continuation
            return nil
        }
    }

    private func finishOpen(with outcome: Result<Void, any Error>) {
        let continuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard openResult == nil else {
                return nil
            }
            openResult = outcome
            let pending = openContinuation
            openContinuation = nil
            return pending
        }
        continuation?.resume(with: outcome)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        finishOpen(with: .success(()))
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        finishOpen(with: .failure(URLError(.networkConnectionLost)))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        finishOpen(with: .failure(error ?? URLError(.networkConnectionLost)))
    }
}

public actor HappyClawWebSocketClient {
    typealias TransportFactory = @Sendable (URLRequest) -> any WebSocketTransport
    typealias SleepHandler = @Sendable (UInt64) async throws -> Void

    private let baseURL: URL
    private let sessionToken: String
    private let transportFactory: TransportFactory
    private let sleepHandler: SleepHandler
    private var activeTransport: (any WebSocketTransport)?
    private var receiveTask: Task<Void, Never>?
    private var isStopped = false
    private var immediateReconnectRequested = false
    private var isTransportConnected = false
    private var lastForceReconnectAt: ContinuousClock.Instant?
    private var connectionGeneration: UInt64 = 0
    private var lastReceivedSeq: Int = 0

    public init(baseURL: URL, sessionToken: String, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.transportFactory = { request in
            URLSessionWebSocketTransport(request: request, customSession: session)
        }
        self.sleepHandler = { seconds in
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }

    init(
        baseURL: URL,
        sessionToken: String,
        transportFactory: @escaping TransportFactory,
        sleepHandler: @escaping SleepHandler
    ) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.transportFactory = transportFactory
        self.sleepHandler = sleepHandler
    }

    public func events() -> AsyncStream<HappyClawSocketEvent> {
        stopActiveConnection()
        connectionGeneration &+= 1
        let generation = connectionGeneration
        isStopped = false

        let (stream, continuation) = AsyncStream.makeStream(of: HappyClawSocketEvent.self)
        let runner = Task {
            await self.connectLoop(generation: generation, continuation: continuation)
        }
        receiveTask = runner
        continuation.onTermination = { _ in
            runner.cancel()
            Task { await self.disconnectIfCurrent(generation: generation) }
        }
        return stream
    }

    public func disconnect() {
        connectionGeneration &+= 1
        isStopped = true
        immediateReconnectRequested = false
        stopActiveConnection()
    }

    /// Forces the active transport to cycle immediately without backoff sleep.
    /// Ideal when returning from iOS background where a suspended TCP socket may be half-open.
    public func forceReconnect() {
        // Foreground/network notifications must not bypass a handshake or a backoff.
        guard !isStopped, isTransportConnected, let transport = activeTransport else { return }
        let now = ContinuousClock.now
        if let last = lastForceReconnectAt, now - last < .seconds(2) { return }
        lastForceReconnectAt = now
        immediateReconnectRequested = true
        isTransportConnected = false
        transport.close()
    }

    private func disconnectIfCurrent(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        disconnect()
    }

    private func stopActiveConnection() {
        isTransportConnected = false
        immediateReconnectRequested = false
        receiveTask?.cancel()
        receiveTask = nil
        activeTransport?.close()
        activeTransport = nil
    }

    static func nextBackoffSeconds(after current: UInt64, max: UInt64 = 16) -> UInt64 {
        min(current * 2, max)
    }

    private func connectLoop(
        generation: UInt64,
        continuation: AsyncStream<HappyClawSocketEvent>.Continuation
    ) async {
        var backoffSeconds: UInt64 = 1

        while !Task.isCancelled && !isStopped && generation == connectionGeneration {
            guard let wsURL = makeWebSocketURL() else {
                continuation.yield(.disconnected(reason: "无效的 WebSocket 地址"))
                break
            }

            var request = URLRequest(url: wsURL)
            request.httpShouldHandleCookies = false
            request.networkServiceType = .responsiveData
            request.timeoutInterval = 20
            HappyClawAPIClient.applyAuthHeader(token: sessionToken, to: &request)
            request.setValue("HappyClaw-iOS/0.4", forHTTPHeaderField: "User-Agent")

            let transport = transportFactory(request)
            activeTransport = transport

            var openedAt: ContinuousClock.Instant?
            do {
                try await transport.open()
                openedAt = .now
                guard !Task.isCancelled && !isStopped && generation == connectionGeneration else {
                    transport.close()
                    break
                }
                isTransportConnected = true
                immediateReconnectRequested = false
                continuation.yield(.connected)

                let pingTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        if Task.isCancelled { break }
                        do {
                            try await transport.sendPing()
                        } catch {
                            transport.close()
                            break
                        }
                    }
                }
                defer { pingTask.cancel() }

                while !Task.isCancelled && !isStopped && generation == connectionGeneration {
                    let message = try await transport.receive()
                    // A handshake alone is not evidence of a healthy connection.
                    backoffSeconds = 1
                    let rawText: String?
                    switch message {
                    case let .text(text):
                        rawText = text
                    case let .data(data):
                        rawText = String(data: data, encoding: .utf8)
                    }
                    if let rawText {
                        if let seq = Self.extractSequence(from: rawText), seq > lastReceivedSeq {
                            lastReceivedSeq = seq
                        }
                        if let parsed = Self.parseFrame(rawText) {
                            continuation.yield(parsed)
                        }
                    }
                }
            } catch {
                if !isStopped && !Task.isCancelled && generation == connectionGeneration {
                    continuation.yield(.disconnected(reason: error.localizedDescription))
                }
            }

            transport.close()
            if generation == connectionGeneration {
                activeTransport = nil
                isTransportConnected = false
            }

            guard !isStopped && !Task.isCancelled && generation == connectionGeneration else { break }
            if immediateReconnectRequested {
                immediateReconnectRequested = false
                continue
            }
            // A first frame proves liveness immediately. An otherwise idle transport
            // that survives a ping interval is healthy too; rapid handshake failures
            // retain exponential backoff (1, 2, 4, 8, 16 seconds).
            if let openedAt, openedAt.duration(to: .now) >= .seconds(30) { backoffSeconds = 1 }
            let delay = backoffSeconds
            backoffSeconds = Self.nextBackoffSeconds(after: backoffSeconds)
            try? await sleepHandler(delay)
        }

        continuation.finish()
    }

    private func makeWebSocketURL() -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + "/ws"
        if lastReceivedSeq > 0 {
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: "afterSeq", value: String(lastReceivedSeq)))
            components.queryItems = items
        }
        return components.url
    }

    static func extractSequence(from raw: String) -> Int? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let seq = json["seq"] as? Int, seq > 0 {
            return seq
        }
        if (json["type"] as? String) == "ws_resume_ack",
           let latest = json["latestSeq"] as? Int, latest > 0 {
            return latest
        }
        return nil
    }

    public static func parseFrame(_ raw: String) -> HappyClawSocketEvent? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }

        let rawChatJid = (json["chatJid"] as? String)
            ?? (json["chat_jid"] as? String)
            ?? ""
        let agentId = json["agentId"] as? String
        let chatJid: String
        if let agentId, !agentId.isEmpty, !rawChatJid.isEmpty, !rawChatJid.contains("#agent:") {
            chatJid = SessionAddress.runtimeJid(workspaceJid: rawChatJid, sessionId: agentId)
        } else {
            chatJid = rawChatJid
        }

        func decode<T: Decodable>(_ object: Any?, as: T.Type) -> T? {
            guard let object, JSONSerialization.isValidJSONObject(object),
                  let bytes = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return try? JSONDecoder().decode(T.self, from: bytes)
        }
        switch type {
        case "usage_limit_wait":
            guard !rawChatJid.isEmpty else { return nil }
            return .usageLimitWait(UsageLimitWait(chatJid: rawChatJid, agentId: agentId, resumeAt: json["resumeAt"] as? String, waitCount: json["waitCount"] as? Int))
        case "work_item_updated":
            guard let item = decode(json["item"], as: WorkItem.self) else { return nil }
            return .workItemUpdated(item)
        case "automation_changed":
            guard let id = json["automationId"] as? String, !id.isEmpty else { return nil }
            return .automationChanged(id: id, deleted: json["deleted"] as? Bool ?? false)
        case "automation_run_updated":
            guard let id = json["automationId"] as? String, let run = decode(json["run"], as: AutomationRunRecord.self) else { return nil }
            return .automationRunUpdated(id: id, run: run)
        case "context_usage":
            guard !chatJid.isEmpty, let usage = decode(json, as: ContextUsage.self) else { return nil }
            return .contextUsage(chatJid: chatJid, usage: usage)
        case "runner_state":
            guard !chatJid.isEmpty, let state = json["state"] as? String, ["idle", "running"].contains(state) else { return nil }
            return .runnerState(chatJid: chatJid, state: state)
        case "ws_resume_ack":
            let replayed = (json["replayed"] as? Int) ?? 0
            let gap = (json["gap"] as? Bool) ?? false
            return .resumed(replayed: replayed, gap: gap)

        case "new_message":
            guard let msgObj = json["message"],
                  let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
                  let msg = try? JSONDecoder().decode(ChatMessage.self, from: msgData) else {
                return nil
            }
            let effectiveJid: String
            if chatJid.contains("#agent:") {
                effectiveJid = chatJid
            } else if msg.chatJid.contains("#agent:") {
                effectiveJid = msg.chatJid
            } else if !chatJid.isEmpty {
                effectiveJid = chatJid
            } else if let agentId, !agentId.isEmpty {
                effectiveJid = SessionAddress.runtimeJid(workspaceJid: msg.chatJid, sessionId: agentId)
            } else {
                effectiveJid = msg.chatJid
            }
            guard !effectiveJid.isEmpty else { return nil }
            let resolvedMsg: ChatMessage
            if msg.chatJid.isEmpty {
                resolvedMsg = ChatMessage(
                    id: msg.id,
                    chatJid: effectiveJid,
                    sender: msg.sender,
                    senderName: msg.senderName,
                    content: msg.content,
                    timestamp: msg.timestamp,
                    isFromMe: msg.isFromMe,
                    turnId: msg.turnId,
                    hasTrace: msg.hasTrace,
                    deliveryStatus: msg.deliveryStatus,
                    deliveryMode: msg.deliveryMode,
                    deliveryUpdatedAt: msg.deliveryUpdatedAt,
                    deliveryRunId: msg.deliveryRunId,
                    clientMessageId: msg.clientMessageId,
                    sourceKind: msg.sourceKind,
                    finalizationReason: msg.finalizationReason,
                    steps: msg.steps,
                    attachments: msg.attachments,
                    workflowRuns: msg.workflowRuns
                )
            } else {
                resolvedMsg = msg
            }
            return .newMessage(chatJid: effectiveJid, message: resolvedMsg)

        case "message_deleted":
            guard let messageId = json["messageId"] as? String, !messageId.isEmpty else {
                return nil
            }
            let msgChatJid = (json["messageChatJid"] as? String) ?? ""
            let effectiveJid = msgChatJid.contains("#agent:") ? msgChatJid : (chatJid.isEmpty ? msgChatJid : chatJid)
            guard !effectiveJid.isEmpty else { return nil }
            return .messageDeleted(chatJid: effectiveJid, messageId: messageId)

        case "message_trace":
            guard let messageId = json["messageId"] as? String,
                  !messageId.isEmpty,
                  let turnId = json["turnId"] as? String,
                  !turnId.isEmpty else {
                return nil
            }
            let msgChatJid = (json["messageChatJid"] as? String) ?? ""
            let effectiveJid = msgChatJid.contains("#agent:") ? msgChatJid : (chatJid.isEmpty ? msgChatJid : chatJid)
            guard !effectiveJid.isEmpty else { return nil }
            return .messageTrace(chatJid: effectiveJid, messageId: messageId, turnId: turnId)

        case "agent_reply":
            let text = (json["text"] as? String) ?? ""
            let runId = json["runId"] as? String
            return .agentReply(chatJid: chatJid, text: text, runId: runId)

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["eventType"] as? String else {
                return nil
            }
            let questions = parseQuestions(from: event["toolInput"])
            let payload = StreamEventPayload(
                eventType: eventType,
                text: event["text"] as? String,
                thinkingDurationMs: event["thinkingDurationMs"] as? Int,
                toolUseId: event["toolUseId"] as? String,
                toolInput: Self.formatToolInput(event["toolInput"]),
                toolName: event["toolName"] as? String,
                skillName: event["skillName"] as? String,
                toolInputSummary: event["toolInputSummary"] as? String,
                toolResultPreview: event["toolResultPreview"] as? String,
                isError: event["isError"] as? Bool,
                taskId: event["taskId"] as? String,
                taskDescription: event["taskDescription"] as? String,
                taskStatus: event["taskStatus"] as? String,
                summary: event["summary"] as? String,
                statusText: event["statusText"] as? String,
                progress: event["progress"] as? Bool,
                questions: questions,
                todos: decode(event["todos"], as: [TodoItem].self),
                parentToolUseId: event["parentToolUseId"] as? String,
                isNested: event["isNested"] as? Bool,
                runId: json["runId"] as? String
            )
            return .streamEvent(chatJid: chatJid, payload: payload)

        case "active_run_snapshot":
            var runs: [ActiveRunEntry] = []
            if let rawRuns = json["runs"] as? [[String: Any]] {
                for entry in rawRuns {
                    guard let jid = entry["chatJid"] as? String,
                          let runId = entry["runId"] as? String else { continue }
                    runs.append(
                        ActiveRunEntry(
                            chatJid: jid,
                            runId: runId,
                            startedAt: entry["startedAt"] as? String,
                            phase: entry["phase"] as? String
                        )
                    )
                }
            }
            let queued = json["queuedChatJids"] as? [String] ?? []
            return .activeRunSnapshot(runs: runs, queuedChatJids: queued, usageLimitWaits: decode(json["usageLimitWaits"], as: [UsageLimitWait].self) ?? [])

        case "stream_snapshot":
            guard !chatJid.isEmpty,
                  let snap = json["snapshot"] as? [String: Any] else {
                return nil
            }
            let runId = json["runId"] as? String
            var tools: [StreamSnapshotActiveTool] = []
            if let rawTools = snap["activeTools"] as? [[String: Any]] {
                for item in rawTools {
                    guard let toolName = item["toolName"] as? String else { continue }
                    let toolUseId = (item["toolUseId"] as? String) ?? toolName
                    tools.append(
                        StreamSnapshotActiveTool(
                            toolUseId: toolUseId,
                            toolName: toolName,
                            toolInput: Self.formatToolInput(item["toolInput"]),
                            skillName: item["skillName"] as? String,
                            toolInputSummary: item["toolInputSummary"] as? String,
                            isNested: (item["isNested"] as? Bool) ?? false
                        )
                    )
                }
            }
            var progressEntries: [String] = []
            if let rawProgress = snap["progress"] as? [[String: Any]] {
                for item in rawProgress {
                    if let text = item["text"] as? String, !text.isEmpty {
                        progressEntries.append(text)
                    }
                }
            }
            let thinkingStartedAt: TimeInterval?
            if let num = snap["thinkingStartedAt"] as? Double {
                thinkingStartedAt = num
            } else if let num = snap["thinkingStartedAt"] as? Int {
                thinkingStartedAt = Double(num)
            } else {
                thinkingStartedAt = nil
            }
            let payload = StreamSnapshotPayload(
                partialText: (snap["partialText"] as? String) ?? "",
                thinkingText: (snap["thinkingText"] as? String) ?? "",
                thinkingDurationMs: snap["thinkingDurationMs"] as? Int,
                thinkingStartedAt: thinkingStartedAt,
                isThinking: (snap["isThinking"] as? Bool) ?? false,
                awaitingModel: (snap["awaitingModel"] as? Bool) ?? false,
                activeTools: tools,
                systemStatus: snap["systemStatus"] as? String,
                turnId: snap["turnId"] as? String,
                todos: decode(snap["todos"], as: [TodoItem].self) ?? [],
                progress: progressEntries
            )
            return .streamSnapshot(chatJid: chatJid, runId: runId, snapshot: payload)

        case "follow_up_update":
            guard !chatJid.isEmpty else { return nil }
            let items: [QueuedFollowUp]
            if let rawItems = json["items"],
               let itemsData = try? JSONSerialization.data(withJSONObject: rawItems),
               let decoded = try? JSONDecoder().decode([QueuedFollowUp].self, from: itemsData) {
                items = decoded
            } else {
                items = []
            }
            let transition: FollowUpTransition?
            if let rawTransition = json["transition"],
               !(rawTransition is NSNull),
               let tData = try? JSONSerialization.data(withJSONObject: rawTransition),
               let decoded = try? JSONDecoder().decode(FollowUpTransition.self, from: tData) {
                transition = decoded
            } else {
                transition = nil
            }
            return .followUpUpdate(chatJid: chatJid, items: items, transition: transition)

        case "run_started":
            return .runStarted(chatJid: chatJid, runId: json["runId"] as? String)

        case "run_finished":
            return .runFinished(chatJid: chatJid, runId: json["runId"] as? String)

        case "agent_error":
            let message = (json["error"] as? String) ?? (json["message"] as? String) ?? "运行失败"
            return .agentError(chatJid: chatJid, message: message)

        default:
            return nil
        }
    }

    private static func formatToolInput(_ value: Any?) -> String? {
        guard let object = value as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func parseQuestions(from raw: Any?) -> [StepQuestion]? {
        guard let dict = raw as? [String: Any] else { return nil }
        let items: [[String: Any]]
        if let list = dict["questions"] as? [[String: Any]] {
            items = list
        } else if dict["question"] is String {
            items = [dict]
        } else {
            return nil
        }

        let parsed: [StepQuestion] = items.prefix(4).compactMap { entry in
            guard let question = (entry["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !question.isEmpty else {
                return nil
            }
            let multi = (entry["multiSelect"] as? Bool) ?? false
            var options: [String] = []
            var descriptions: [String] = []
            if let rawOptions = entry["options"] as? [Any] {
                for item in rawOptions.prefix(10) {
                    if let optDict = item as? [String: Any],
                       let label = (optDict["label"] as? String) ?? (optDict["value"] as? String) {
                        options.append(label)
                        descriptions.append((optDict["description"] as? String) ?? "")
                    } else if let str = item as? String {
                        options.append(str)
                        descriptions.append("")
                    }
                }
            }
            guard !options.isEmpty else { return nil }
            return StepQuestion(
                question: question,
                multiSelect: multi,
                options: options,
                descriptions: descriptions
            )
        }
        return parsed.isEmpty ? nil : parsed
    }
}
