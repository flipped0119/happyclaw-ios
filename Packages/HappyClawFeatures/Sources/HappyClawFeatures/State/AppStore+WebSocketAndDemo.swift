import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Foreground / Lifecycle Resync

    /// Called when the iOS app returns to foreground (`.active`).
    /// Re-establishes any suspended TCP WebSocket cleanly and refreshes active session state
    /// so messages delivered while backgrounded or locked are never missed.
    /// Background time is limited; stop the cross-workspace sweep instead of letting it be suspended mid-flight.
    public func handleAppDidEnterBackground() {
        foregroundInboxTask?.cancel()
        foregroundInboxTask = nil
    }

    public func handleAppDidBecomeActive() async {
        let generation = loginGeneration
        guard case .connected = connectionState, !isDemoMode else { return }

        let now = ContinuousClock.now
        if let last = lastAppActiveRefreshAt, now - last < .seconds(2) { return }
        lastAppActiveRefreshAt = now

        if let ws = wsClient {
            await ws.forceReconnect()
            guard self.isCurrentGeneration(generation) else { return }
        }

        // The inbox sweeps every workspace; never make the visible session wait for it.
        // Keep a handle so a newer resume or an identity change cancels the previous sweep.
        foregroundInboxTask?.cancel()
        foregroundInboxTask = Task { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            await self.refreshInbox()
        }
        guard isCurrentGeneration(generation), let client = apiClient else { return }
        if let key = activeSessionKey {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid {
                async let messagesTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
                async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

                if let page = await messagesTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    _ = reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: key)
                }
                if let items = await followUpsTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    followUpsBySessionKey[key] = items
                    syncFollowUpContentIntoMessages(chatJid: key, items: items)
                }
                if let ctx = await contextTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    contextUsageBySessionKey[key] = ctx
                }
            }
        }
    }

    public func reconnectChat() async {
        guard !isDemoMode, case .connected = connectionState else { return }
        await wsClient?.forceReconnect()
    }

    // MARK: - WebSocket Stream

    func startWebSocket(baseURL: URL, token: String) {
        let generation = loginGeneration
        wsListenerTask?.cancel()
        let ws = HappyClawWebSocketClient(baseURL: baseURL, sessionToken: token)
        wsClient = ws

        wsListenerTask = Task { [weak self] in
            let stream = await ws.events()
            guard self?.isCurrentGeneration(generation) == true, self?.wsClient === ws else { return }
            for await event in stream {
                guard let self, !Task.isCancelled, self.isCurrentGeneration(generation), self.wsClient === ws else { break }
                self.handleSocketEvent(event)
            }
        }
    }

    public func handleSocketEvent(_ event: HappyClawSocketEvent) {
        let generation = loginGeneration
        defer { schedulePendingBadgeRefresh() }
        switch event {
        case let .usageLimitWait(wait):
            usageLimitWaits[wait.sessionKey] = wait.resumeAt == nil ? nil : wait
        case let .contextUsage(chatJid, usage):
            contextUsageBySessionKey[chatJid] = usage
        case let .runnerState(chatJid, state):
            runnerStates[chatJid] = state
        case let .workItemUpdated(item):
            mergeWorkItem(item)
        case let .automationChanged(id, deleted):
            if deleted {
                deletedAutomationIds.insert(id)
                automations.removeAll { $0.id == id }; automationRunsById[id] = nil
            } else {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    await self.loadAutomationsAndWorkItemsIfNeeded(force: true)
                }
            }
        case let .automationRunUpdated(id, run):
            automationRunEventVersions[id, default: 0] &+= 1
            var list = automationRunsById[id] ?? []
            list.removeAll { $0.id == run.id }; list.insert(run, at: 0)
            automationRunsById[id] = Array(list.prefix(50))

        case .connected:
            scheduleSocketSyncTask { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else { return }
                await self.refreshInbox()
            }
            wsConnected = true
            HCDiagnosticsLog.shared.record(category: .websocket, level: .info, title: "WebSocket 已连接")
            if !isDemoMode, let key = activeSessionKey, let client = apiClient {
                let (wsJid, sid) = SessionAddress.split(key)
                scheduleSocketSyncTask { [weak self] in
                    guard let self, !Task.isCancelled, self.apiClient === client else { return }
                    await self.loadFollowUps(for: key)
                    guard self.isCurrentGeneration(generation) else { return }
                    guard !Task.isCancelled, self.apiClient === client, let sid else { return }
                    if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                       !Task.isCancelled, self.apiClient === client {
                        guard self.isCurrentGeneration(generation) else { return }
                        _ = self.reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: key)
                    }
                }
            }
        case .disconnected:
            wsConnected = false
            HCDiagnosticsLog.shared.record(category: .websocket, level: .warning, title: "WebSocket 断开，准备重连")
        case let .resumed(replayed, gap):
            HCDiagnosticsLog.shared.record(
                category: .websocket,
                level: gap ? .warning : .info,
                title: gap ? "WS 断点续传存在缺口（已补发 \(replayed) 帧）" : "WS 无损断点续传（补发 \(replayed) 帧）"
            )
            if gap, !isDemoMode, let key = activeSessionKey, let client = apiClient {
                let (wsJid, sid) = SessionAddress.split(key)
                if let sid {
                    scheduleSocketSyncTask { [weak self] in
                        guard let self, !Task.isCancelled, self.apiClient === client else { return }
                        if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                           !Task.isCancelled, self.apiClient === client {
                            guard self.isCurrentGeneration(generation) else { return }
                            _ = self.reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: key)
                        }
                    }
                }
            }
        case let .newMessage(chatJid, message):
            if message.hasTrace == true, let turn = message.turnId {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    await self.loadInboxTrace(chatJid: chatJid, turnId: turn)
                }
            }
            if message.isSystemMessage {
                reconcileIncomingMessage(message, in: chatJid)
                if message.content == "query_interrupted" {
                    stoppingSessionKeys.remove(chatJid)
                    runnerStates[chatJid] = "idle"
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid { markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                }
            } else if message.isFromMe {
                flushPendingStreamDeltas(for: chatJid)
                var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                let finishesReply = message.sourceKind == nil
                    || message.sourceKind == "sdk_final"
                    || message.sourceKind == "interrupt_partial"
                    || message.sourceKind == "legacy"
                let enriched: ChatMessage
                if message.steps == nil, !reducer.steps.isEmpty, finishesReply {
                    enriched = ChatMessage(
                        id: message.id,
                        chatJid: message.chatJid,
                        sender: message.sender,
                        senderName: message.senderName,
                        content: message.content,
                        timestamp: message.timestamp,
                        isFromMe: message.isFromMe,
                        turnId: message.turnId,
                        hasTrace: message.hasTrace,
                        deliveryStatus: message.deliveryStatus,
                        deliveryMode: message.deliveryMode,
                        deliveryUpdatedAt: message.deliveryUpdatedAt,
                        deliveryRunId: message.deliveryRunId,
                        sourceKind: message.sourceKind,
                        finalizationReason: message.finalizationReason,
                        steps: reducer.steps,
                        attachments: message.attachments,
                        workflowRuns: message.workflowRuns
                    )
                } else {
                    enriched = message
                }
                reconcileIncomingMessage(enriched, in: chatJid)
                if finishesReply {
                    stoppingSessionKeys.remove(chatJid)
                    cancelInterruptFallback(for: chatJid)
                    if chatJid == activeSessionKey && !message.isInterruptedPartial {
                        HCHaptics.success()
                    }
                    reducer.reset()
                    reducerBySessionKey[chatJid] = reducer
                }
            } else {
                reconcileIncomingMessage(message, in: chatJid)
            }
        case let .messageDeleted(chatJid, messageId):
            if var list = messagesBySessionKey[chatJid] {
                list.removeAll { $0.id == messageId }
                messagesBySessionKey[chatJid] = list
                markAuthoritativeMessageReconcile(for: chatJid)
                serverConfirmedSessions.insert(chatJid)
                persistCachedMessages(for: chatJid)
            }
            if var queued = followUpsBySessionKey[chatJid] {
                queued.removeAll { $0.id == messageId }
                followUpsBySessionKey[chatJid] = queued
            }
        case let .messageTrace(chatJid, messageId, turnId):
            scheduleSocketSyncTask { [weak self] in
                guard let self, self.isCurrentGeneration(generation) else { return }
                await self.loadInboxTrace(chatJid: chatJid, turnId: turnId)
            }
            if var list = messagesBySessionKey[chatJid],
               let idx = list.firstIndex(where: { $0.id == messageId }) {
                let old = list[idx]
                list[idx] = ChatMessage(
                    id: old.id,
                    chatJid: old.chatJid,
                    sender: old.sender,
                    senderName: old.senderName,
                    content: old.content,
                    timestamp: old.timestamp,
                    isFromMe: old.isFromMe,
                    turnId: old.turnId ?? turnId,
                    hasTrace: true,
                    deliveryStatus: old.deliveryStatus,
                    deliveryMode: old.deliveryMode,
                    deliveryUpdatedAt: old.deliveryUpdatedAt,
                    deliveryRunId: old.deliveryRunId,
                    sourceKind: old.sourceKind,
                    steps: old.steps,
                    attachments: old.attachments,
                    workflowRuns: old.workflowRuns
                )
                messagesBySessionKey[chatJid] = list
            }
        case let .streamEvent(chatJid, payload):
            if payload.eventType == "status", payload.statusText == "interrupted" {
                flushPendingStreamDeltas(for: chatJid)
                stoppingSessionKeys.remove(chatJid)
                runnerStates[chatJid] = "idle"
                let (wsJid, sid) = SessionAddress.split(chatJid)
                if let sid { markSessionIdleLocally(workspaceJid: wsJid, sessionId: sid) }
                var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                if reducer.isStreaming || !reducer.partialText.isEmpty || !reducer.steps.isEmpty {
                    reducer.freezeForInterrupt()
                    reducerBySessionKey[chatJid] = reducer
                    scheduleInterruptFallback(for: chatJid, generation: generation)
                } else {
                    cancelInterruptFallback(for: chatJid)
                }
                return
            }
            if let runId = payload.runId, !runId.isEmpty {
                // The standard server labels deltas with the exact run ID. Adopt a
                // new run before applying its first delta, even if run_started is late.
                if activeRunIdBySessionKey[chatJid] != runId,
                   startedRunIdsBySessionKey[chatJid]?.contains(runId) == true { return }
                startRun(chatJid: chatJid, runId: runId)
            }
            // Keep a stopped card frozen until its terminal message arrives or a new run starts.
            if reducerBySessionKey[chatJid]?.isInterrupted == true {
                return
            }
            let isHighFreqDelta = payload.eventType == "text_delta" || payload.eventType == "thinking_delta"
            let now = Date().timeIntervalSince1970
            if isHighFreqDelta && (now - lastStreamFlushAt) < 0.05 {
                pendingStreamDeltas[chatJid, default: []].append(payload)
                scheduleStreamFlush()
            } else {
                flushPendingStreamDeltas(for: chatJid)
                var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
                reducer.apply(payload)
                reducerBySessionKey[chatJid] = reducer
                lastStreamFlushAt = now
            }
        case let .activeRunSnapshot(runs, queuedChatJids, waits):
            usageLimitWaits = Dictionary(waits.filter { $0.resumeAt != nil }.map { ($0.sessionKey, $0) }, uniquingKeysWith: { _, new in new })
            var known = Set(runnerStates.keys).union(reducerBySessionKey.keys)
            for (jid, sessions) in sessionsByWorkspace {
                known.formUnion(sessions.map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0.id) })
            }
            runnerStates = Dictionary(known.map { ($0, "idle") }, uniquingKeysWith: { _, latest in latest })
            for run in runs { runnerStates[run.chatJid] = "running" }
            let activeMap = Dictionary(runs.map { ($0.chatJid, $0) }, uniquingKeysWith: { _, latest in latest })
            let activeOrQueued = Set(runs.map(\.chatJid)).union(queuedChatJids)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoFallback = ISO8601DateFormatter()

            for run in runs {
                let parsedStart = run.startedAt.flatMap { iso.date(from: $0) ?? isoFallback.date(from: $0) } ?? Date()
                startRun(chatJid: run.chatJid, runId: run.runId)
                var reducer = reducerBySessionKey[run.chatJid] ?? StreamTurnReducer()
                reducer.start(startedAt: parsedStart)
                reducerBySessionKey[run.chatJid] = reducer
            }
            activeRunIdBySessionKey = Dictionary(runs.map { ($0.chatJid, $0.runId) }, uniquingKeysWith: { _, latest in latest })
            for key in Array(reducerBySessionKey.keys) {
                if reducerBySessionKey[key]?.isStreaming == true && !activeOrQueued.contains(key) && activeMap[key] == nil {
                    flushPendingStreamDeltas(for: key)
                    reducerBySessionKey[key]?.finish()
                }
            }
        case let .streamSnapshot(chatJid, runId, snapshot):
            flushPendingStreamDeltas(for: chatJid)
            startRun(chatJid: chatJid, runId: runId)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.applySnapshot(snapshot)
            reducerBySessionKey[chatJid] = reducer
        case let .followUpUpdate(chatJid, items, transition):
            followUpsBySessionKey[chatJid] = items
            if let transition {
                applyFollowUpTransitionToMessages(chatJid: chatJid, transition: transition)
            }
            syncFollowUpContentIntoMessages(chatJid: chatJid, items: items)
            if let transition, transition.deliveryStatus == "released" {
                let list = messagesBySessionKey[chatJid] ?? []
                if !list.contains(where: { $0.id == transition.id }), !isDemoMode, let client = apiClient {
                    let (wsJid, sid) = SessionAddress.split(chatJid)
                    if let sid {
                        Task {
                            if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid) {
                                guard self.isCurrentGeneration(generation) else { return }
                                _ = reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: chatJid)
                            }
                        }
                    }
                }
            }
        case let .runStarted(chatJid, runId):
            usageLimitWaits[chatJid] = nil
            runnerStates[chatJid] = "running"
            startRun(chatJid: chatJid, runId: runId)
        case let .agentReply(chatJid, text, runId):
            if let runId, let active = activeRunIdBySessionKey[chatJid], !runId.isEmpty, runId != active {
                // Persist the older reply without finishing or consuming the active run's steps.
                if !text.isEmpty { reconcileAgentReply(chatJid: chatJid, text: text, runId: runId, steps: nil) }
                return
            }
            flushPendingStreamDeltas(for: chatJid)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish()
            let finalText = text.isEmpty ? reducer.partialText : text
            if !finalText.isEmpty || !reducer.steps.isEmpty {
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: finalText,
                    runId: runId,
                    steps: reducer.steps.isEmpty ? nil : reducer.steps
                )
            }
            reducer.reset()
            reducerBySessionKey[chatJid] = reducer
        case let .runFinished(chatJid, runId):
            if let runId,
               let activeId = activeRunIdBySessionKey[chatJid],
               !runId.isEmpty && !activeId.isEmpty && runId != activeId {
                return
            }
            flushPendingStreamDeltas(for: chatJid)
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            activeRunIdBySessionKey[chatJid] = nil
            runnerStates[chatJid] = "idle"
            let (finishedWsJid, finishedSid) = SessionAddress.split(chatJid)
            if let finishedSid { markSessionIdleLocally(workspaceJid: finishedWsJid, sessionId: finishedSid) }
            // Server often emits `run_finished` slightly before `new_message` / `agent_reply`.
            // Promote any un-committed streamed text/steps into a synthetic reply instead of
            // blanking the screen, then reconcile with the persisted DB record on fetch.
            if var reducer = reducerBySessionKey[chatJid] {
                let wasInterrupted = reducer.isInterrupted
                reducer.finish()
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty {
                    reconcileAgentReply(
                        chatJid: chatJid,
                        text: reducer.partialText,
                        runId: runId,
                        steps: reducer.steps.isEmpty ? nil : reducer.steps
                    )
                    reducer.reset()
                } else if wasInterrupted {
                    reducer.reset()
                }
                reducerBySessionKey[chatJid] = reducer
            }
            if !isDemoMode, let client = apiClient {
                let (wsJid, sid) = SessionAddress.split(chatJid)
                if let sid {
                    scheduleSocketSyncTask { [weak self] in
                        guard let self, !Task.isCancelled, self.apiClient === client else { return }
                        if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                           !Task.isCancelled, self.apiClient === client {
                            guard self.isCurrentGeneration(generation) else { return }
                            _ = self.reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: chatJid)
                        }
                        guard !Task.isCancelled, self.apiClient === client else { return }
                        if let followUps = try? await client.fetchFollowUps(chatJid: chatJid),
                           !Task.isCancelled, self.apiClient === client {
                            guard self.isCurrentGeneration(generation) else { return }
                            self.followUpsBySessionKey[chatJid] = followUps
                            self.syncFollowUpContentIntoMessages(chatJid: chatJid, items: followUps)
                        }
                        guard !Task.isCancelled, self.apiClient === client else { return }
                        if let ctx = try? await client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid),
                           !Task.isCancelled, self.apiClient === client {
                            guard self.isCurrentGeneration(generation) else { return }
                            self.contextUsageBySessionKey[chatJid] = ctx
                        }
                        // Safety second pass: if a synthetic reply is still waiting for the persisted DB row
                        // (e.g. run_finished raced ahead of SQLite write), do one short follow-up sync.
                        if self.syntheticReplyIdBySessionKey[chatJid] != nil {
                            try? await Task.sleep(for: .milliseconds(700))
                            guard self.isCurrentGeneration(generation) else { return }
                            guard !Task.isCancelled, self.apiClient === client else { return }
                            if let settled = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                               !Task.isCancelled, self.apiClient === client {
                                guard self.isCurrentGeneration(generation) else { return }
                                _ = self.reconcileLatestMessagesPage(fresh: settled.messages, hasMore: settled.hasMore, for: chatJid)
                            }
                        }
                    }
                }
            }
        case let .agentError(chatJid, message):
            sharedData.systemRunFailures[chatJid] = true
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            runnerStates[chatJid] = "idle"
            flushPendingStreamDeltas(for: chatJid)
            let runId = activeRunIdBySessionKey.removeValue(forKey: chatJid)
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish()
            let id = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
            let failed = ChatMessage(id: id, chatJid: chatJid, sender: "assistant", senderName: "HappyClaw",
                content: reducer.partialText, timestamp: Self.monotonicTimestamp(after: messagesBySessionKey[chatJid]?.map(\.displayTimestamp).max()),
                isFromMe: true, turnId: runId, steps: reducer.steps)
            appendMessageIfNeeded(failed, to: chatJid)
            interruptedReplyErrors[id] = message
            reducer.reset()
            reducerBySessionKey[chatJid] = reducer
            if chatJid == activeSessionKey {
                chatError = message
            }
        }
    }

    func scheduleSocketSyncTask(_ operation: @escaping @MainActor () async -> Void) {
        let generation = loginGeneration
        let taskId = UUID()
        socketSyncTasks[taskId] = Task { @MainActor [weak self] in
            defer { self?.socketSyncTasks.removeValue(forKey: taskId) }
            guard let self, self.isCurrentGeneration(generation) else { return }
            await operation()
        }
    }

    func scheduleStreamFlush() {
        let generation = loginGeneration
        guard streamFlushTask == nil else { return }
        streamFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.streamFlushTask = nil
            self.flushAllPendingStreamDeltas()
        }
    }

    func flushPendingStreamDeltas(for chatJid: String) {
        guard let events = pendingStreamDeltas.removeValue(forKey: chatJid), !events.isEmpty else { return }
        var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        for event in events {
            reducer.apply(event)
        }
        reducerBySessionKey[chatJid] = reducer
        lastStreamFlushAt = Date().timeIntervalSince1970
    }

    func flushAllPendingStreamDeltas() {
        let all = pendingStreamDeltas
        pendingStreamDeltas.removeAll()
        for (chatJid, events) in all where !events.isEmpty {
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            for event in events {
                reducer.apply(event)
            }
            reducerBySessionKey[chatJid] = reducer
        }
        lastStreamFlushAt = Date().timeIntervalSince1970
    }

    func reconcileIncomingMessage(_ message: ChatMessage, in key: String) {
        reconcilePendingEcho(message)
        var list = messagesBySessionKey[key] ?? []
        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = mergeMessage(incoming: message, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            schedulePersistCachedMessages(for: key)
            return
        }

        if message.isFromMe {
            if let syntheticId = syntheticReplyIdBySessionKey[key],
               let syntheticIndex = list.lastIndex(where: { $0.id == syntheticId }),
               messagesRepresentSameAssistantReply(list[syntheticIndex], message) {
                list[syntheticIndex] = mergeMessage(incoming: message, existing: list[syntheticIndex])
                messagesBySessionKey[key] = list
                syntheticReplyIdBySessionKey[key] = nil
                schedulePersistCachedMessages(for: key)
                return
            }

            list.append(message)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = message.id
            schedulePersistCachedMessages(for: key)
            return
        }

        if let clientMessageId = message.clientMessageId, !clientMessageId.isEmpty,
           let localIndex = list.firstIndex(where: { $0.id.hasPrefix("local-") && $0.clientMessageId == clientMessageId }) {
            list[localIndex] = mergeMessage(incoming: message, existing: list[localIndex])
            messagesBySessionKey[key] = list
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            schedulePersistCachedMessages(for: key)
            return
        }

        syntheticReplyIdBySessionKey[key] = nil
        unmatchedAssistantMessageIdBySessionKey[key] = nil
        // If WebSocket echoes a user message before the REST POST resolves, acknowledge the matching
        // in-flight `pendingOutgoing` entry (preferring exact clientMessageId, falling back to oldest
        // in-flight same-session same-content item) so duplicate bubbles never flash.
        if let cid = message.clientMessageId, !cid.isEmpty, pendingOutgoing[cid] != nil {
            acknowledgePendingMessage(cid)
        } else if let matched = pendingOutgoing.values
            .filter({ $0.sessionKey == key && $0.isSending && $0.content == message.content })
            .min(by: { $0.timestamp < $1.timestamp }) {
            acknowledgePendingMessage(matched.id)
        }
        list.append(message)
        messagesBySessionKey[key] = list
        schedulePersistCachedMessages(for: key)
    }

    func reconcileAgentReply(
        chatJid key: String,
        text: String,
        runId: String?,
        steps: [StreamingStep]?
    ) {
        var list = messagesBySessionKey[key] ?? []
        let syntheticId = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
        let syntheticTimestamp = Self.monotonicTimestamp(after: list.map(\.displayTimestamp).max())
        let synthetic = ChatMessage(
            id: syntheticId,
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: text,
            timestamp: syntheticTimestamp,
            isFromMe: true,
            turnId: runId,
            steps: steps
        )

        if let unmatchedId = unmatchedAssistantMessageIdBySessionKey[key],
           let existingIndex = list.lastIndex(where: { $0.id == unmatchedId }),
           messagesRepresentSameAssistantReply(list[existingIndex], synthetic) {
            list[existingIndex] = mergeMessage(incoming: list[existingIndex], existing: synthetic)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            schedulePersistCachedMessages(for: key)
            return
        }

        if let existingIndex = list.firstIndex(where: { $0.id == synthetic.id }) {
            list[existingIndex] = mergeMessage(incoming: synthetic, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            syntheticReplyIdBySessionKey[key] = synthetic.id
            return
        }

        list.append(synthetic)
        messagesBySessionKey[key] = list
        syntheticReplyIdBySessionKey[key] = synthetic.id
    }

    func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lhsTurn = lhs.turnId, !lhsTurn.isEmpty, lhsTurn == rhs.turnId {
            return true
        }
        let lhsText = lhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsText.isEmpty && lhsText == rhsText
    }

    func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        if let error = interruptedReplyErrors.removeValue(forKey: existing.id) { interruptedReplyErrors[incoming.id] = error }
        let resolvedSteps: [StreamingStep]?
        if let incomingSteps = incoming.steps, !incomingSteps.isEmpty {
            resolvedSteps = incomingSteps
        } else {
            resolvedSteps = existing.steps
        }
        let resolvedAttachments: [MessageAttachment]?
        if let incomingAttachments = incoming.attachments, !incomingAttachments.isEmpty {
            resolvedAttachments = incomingAttachments
        } else {
            resolvedAttachments = existing.attachments
        }
        return ChatMessage(
            id: incoming.id,
            chatJid: incoming.chatJid,
            sender: incoming.sender,
            senderName: incoming.senderName,
            content: incoming.content.isEmpty ? existing.content : incoming.content,
            timestamp: incoming.timestamp,
            isFromMe: incoming.isFromMe,
            turnId: incoming.turnId ?? existing.turnId,
            hasTrace: incoming.hasTrace ?? existing.hasTrace,
            deliveryStatus: incoming.deliveryStatus ?? existing.deliveryStatus,
            deliveryMode: incoming.deliveryMode ?? existing.deliveryMode,
            deliveryUpdatedAt: incoming.deliveryUpdatedAt ?? existing.deliveryUpdatedAt,
            deliveryRunId: incoming.deliveryRunId ?? existing.deliveryRunId,
            clientMessageId: incoming.clientMessageId ?? existing.clientMessageId,
            sourceKind: incoming.sourceKind ?? existing.sourceKind,
            steps: resolvedSteps,
            attachments: resolvedAttachments,
            workflowRuns: incoming.workflowRuns ?? existing.workflowRuns
        )
    }

    /// Merge server-fetched tail messages with existing local state so:
    /// 1) in-memory streamed `steps` and `attachments` are preserved across `run_finished` / reconnect refreshes,
    /// 2) previously paginated older messages remain intact instead of being wiped by a 50-message tail fetch,
    /// Reconciles an authoritative latest message page from the server (`/hydrate` or `/messages`)
    /// into `messagesBySessionKey[key]`, updating pagination state and the on-disk SWR cache:
    /// - Empty `fresh` clears stale cached/in-memory messages and evicts the disk cache (e.g. remote `/clear`).
    /// - `hasMore == false` drops any stale messages older than `fresh`.
    /// - `hasMore == true` preserves already-paginated older messages ONLY when `existing` continuously
    ///   overlaps `fresh`; disjoint stale cache snapshots are replaced cleanly so pagination has no gap.
    @discardableResult
    func reconcileLatestMessagesPage(
        fresh: [ChatMessage],
        hasMore: Bool,
        for key: String
    ) -> [ChatMessage] {
        markAuthoritativeMessageReconcile(for: key)
        let placeholderIds = cachePlaceholderIdsBySessionKey.removeValue(forKey: key) ?? []
        serverConfirmedSessions.insert(key)
        let rawExisting = messagesBySessionKey[key] ?? []
        if fresh.isEmpty {
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            evictCachedMessages(for: key)
            return []
        }

        let oldestFreshTs = fresh.map(\.displayTimestamp).min() ?? ""
        let newestFreshTs = fresh.map(\.displayTimestamp).max() ?? ""
        let freshIds = Set(fresh.map(\.id))
        let existing = rawExisting.filter { msg in
            !(placeholderIds.contains(msg.id) && !freshIds.contains(msg.id))
        }
        let existingHasOverlap = existing.contains { old in
            guard !Self.isEphemeralMessage(old) else { return false }
            return freshIds.contains(old.id)
                || (old.displayTimestamp >= oldestFreshTs && old.displayTimestamp <= newestFreshTs)
        }
        let existingHadOlderHistory = existing.contains { old in
            !Self.isEphemeralMessage(old) && old.displayTimestamp < oldestFreshTs
        }
        let preservedOlderHistory = hasMore && existingHasOverlap && existingHadOlderHistory

        let merged = mergeMessageLists(fresh: fresh, existing: existing, hasMore: hasMore)
        messagesBySessionKey[key] = merged
        if !hasMore {
            hasMoreMessagesBySessionKey[key] = false
        } else if preservedOlderHistory {
            hasMoreMessagesBySessionKey[key] = hasMoreMessagesBySessionKey[key] ?? true
        } else {
            hasMoreMessagesBySessionKey[key] = true
        }
        persistCachedMessages(for: key)
        return merged
    }

    /// 3) brand-new WebSocket messages that arrived after the REST request started are NEVER dropped.
    func mergeMessageLists(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        hasMore: Bool? = nil
    ) -> [ChatMessage] {
        for message in fresh { reconcilePendingEcho(message) }
        guard !existing.isEmpty else {
            var deduped: [ChatMessage] = []
            deduped.reserveCapacity(fresh.count)
            var indexById: [String: Int] = [:]
            for msg in fresh {
                if let idx = indexById[msg.id] {
                    deduped[idx] = msg
                } else {
                    indexById[msg.id] = deduped.count
                    deduped.append(msg)
                }
            }
            return deduped
        }
        guard !fresh.isEmpty else {
            return hasMore != nil ? [] : existing
        }

        let byId = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let byTurnId: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isFromMe, let turnId = msg.turnId, !turnId.isEmpty else { return nil }
                return (turnId, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let bySyntheticContent: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.isFromMe, msg.id.hasPrefix("reply-") else { return nil }
                let trimmed = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return (trimmed, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let byLocalClientId: [String: ChatMessage] = Dictionary(
            existing.compactMap { msg in
                guard msg.id.hasPrefix("local-"),
                      let clientId = msg.clientMessageId, !clientId.isEmpty
                else { return nil }
                return (clientId, msg)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let activeSyntheticIds = Set(syntheticReplyIdBySessionKey.values)

        var merged: [ChatMessage] = []
        merged.reserveCapacity(max(fresh.count, existing.count))
        var seenIds = Set<String>()
        var seenAssistantTurnIds = Set<String>()
        var seenAssistantContents = Set<String>()
        var seenClientMessageIds = Set<String>()

        for msg in fresh {
            let resolved: ChatMessage
            if let old = byId[msg.id] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else if msg.isFromMe, let turnId = msg.turnId, !turnId.isEmpty, let old = byTurnId[turnId] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else if msg.isFromMe,
                      let old = bySyntheticContent[msg.content.trimmingCharacters(in: .whitespacesAndNewlines)] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else if let clientId = msg.clientMessageId, !clientId.isEmpty, let old = byLocalClientId[clientId] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else {
                resolved = msg
            }
            if seenIds.insert(resolved.id).inserted {
                merged.append(resolved)
                if let clientId = resolved.clientMessageId, !clientId.isEmpty {
                    seenClientMessageIds.insert(clientId)
                }
                if resolved.isFromMe {
                    if let turnId = resolved.turnId, !turnId.isEmpty {
                        seenAssistantTurnIds.insert(turnId)
                    }
                    let trimmed = resolved.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        seenAssistantContents.insert(trimmed)
                    }
                }
            }
        }

        let oldestFreshTs = fresh.map(\.displayTimestamp).min() ?? ""
        let newestFreshTs = fresh.map(\.displayTimestamp).max() ?? ""

        // Preserve older in-memory paginated history ONLY when the server reports older pages exist
        // AND `existing` continuously overlaps `fresh`. Otherwise (complete history `hasMore == false`,
        // or a disjoint stale disk cache snapshot), drop older `existing` entries so pagination never
        // introduces a permanent history gap or resurrects remotely cleared messages.
        let existingOverlapsFresh = existing.contains { old in
            guard !Self.isEphemeralMessage(old) else { return false }
            return seenIds.contains(old.id)
                || (old.displayTimestamp >= oldestFreshTs && old.displayTimestamp <= newestFreshTs)
        }
        let canPreserveOlderHistory: Bool
        switch hasMore {
        case false:
            canPreserveOlderHistory = false
        case true, nil:
            canPreserveOlderHistory = existingOverlapsFresh
        }

        for old in existing {
            guard !seenIds.contains(old.id) else { continue }
            if old.id.hasPrefix("reply-") {
                // Keep a synthetic reply ONLY if the real persisted assistant reply hasn't landed in `fresh` yet.
                if let turnId = old.turnId, !turnId.isEmpty, seenAssistantTurnIds.contains(turnId) {
                    continue
                }
                let trimmed = old.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && seenAssistantContents.contains(trimmed) {
                    continue
                }
                if activeSyntheticIds.contains(old.id) || old.displayTimestamp >= newestFreshTs {
                    seenIds.insert(old.id)
                    merged.append(old)
                }
                continue
            }

            if old.id.hasPrefix("local-") {
                if let clientId = old.clientMessageId, !clientId.isEmpty, seenClientMessageIds.contains(clientId) {
                    continue
                }
                if old.displayTimestamp > newestFreshTs {
                    seenIds.insert(old.id)
                    merged.append(old)
                }
                continue
            }

            // Preserve newer WS messages that arrived during an in-flight fetch, and older paginated
            // history when `existing` continuously overlaps `fresh` and `hasMore != false`.
            if old.displayTimestamp > newestFreshTs || (canPreserveOlderHistory && old.displayTimestamp < oldestFreshTs) {
                seenIds.insert(old.id)
                merged.append(old)
            }
        }

        // Clear synthetic reply pointer if it was replaced by a real persisted message.
        for key in Array(syntheticReplyIdBySessionKey.keys) {
            if let sid = syntheticReplyIdBySessionKey[key], !seenIds.contains(sid) {
                syntheticReplyIdBySessionKey[key] = nil
            }
        }

        return merged.sorted { lhs, rhs in
            if lhs.displayTimestamp == rhs.displayTimestamp {
                return lhs.id < rhs.id
            }
            return lhs.displayTimestamp < rhs.displayTimestamp
        }
    }

    /// Generates an ISO-8601 UTC timestamp guaranteed to sort strictly after `latestExisting`
    /// even when the device clock lags behind the server clock.
    static func monotonicTimestamp(after latestExisting: String?) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        var target = Date()
        if let latestExisting, !latestExisting.isEmpty {
            if let parsed = fractional.date(from: latestExisting) ?? standard.date(from: latestExisting) {
                let minNext = parsed.addingTimeInterval(0.001)
                if minNext > target {
                    target = minNext
                }
            }
        }
        return fractional.string(from: target)
    }

    func applyFollowUpTransitionToMessages(chatJid: String, transition: FollowUpTransition) {
        guard var list = messagesBySessionKey[chatJid],
              let idx = list.firstIndex(where: { $0.id == transition.id }) else { return }
        let old = list[idx]
        list[idx] = ChatMessage(
            id: old.id,
            chatJid: old.chatJid,
            sender: old.sender,
            senderName: old.senderName,
            content: old.content,
            timestamp: old.timestamp,
            isFromMe: old.isFromMe,
            turnId: old.turnId,
            hasTrace: old.hasTrace,
            deliveryStatus: transition.deliveryStatus,
            deliveryMode: old.deliveryMode,
            deliveryUpdatedAt: transition.deliveryUpdatedAt,
            deliveryRunId: transition.deliveryRunId ?? old.deliveryRunId,
            sourceKind: old.sourceKind,
            steps: old.steps,
            attachments: old.attachments,
            workflowRuns: old.workflowRuns
        )
        messagesBySessionKey[chatJid] = list
    }

    func syncFollowUpContentIntoMessages(chatJid: String, items: [QueuedFollowUp]) {
        guard !items.isEmpty, var list = messagesBySessionKey[chatJid], !list.isEmpty else { return }
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var changed = false
        for idx in list.indices {
            let old = list[idx]
            guard let item = byId[old.id] else { continue }
            if old.content != item.content || old.deliveryStatus != item.deliveryStatus || old.attachments != item.attachments {
                list[idx] = ChatMessage(
                    id: old.id,
                    chatJid: old.chatJid,
                    sender: old.sender,
                    senderName: old.senderName,
                    content: item.content,
                    timestamp: old.timestamp,
                    isFromMe: old.isFromMe,
                    turnId: old.turnId,
                    hasTrace: old.hasTrace,
                    deliveryStatus: item.deliveryStatus,
                    deliveryMode: item.deliveryMode ?? old.deliveryMode,
                    deliveryUpdatedAt: item.deliveryUpdatedAt ?? old.deliveryUpdatedAt,
                    deliveryRunId: old.deliveryRunId,
                    sourceKind: old.sourceKind,
                    steps: old.steps,
                    attachments: item.attachments ?? old.attachments,
                    workflowRuns: old.workflowRuns
                )
                changed = true
            }
        }
        if changed {
            messagesBySessionKey[chatJid] = list
        }
    }

    func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        if !message.isFromMe {
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
        var list = messagesBySessionKey[key] ?? []
        if !list.contains(where: { $0.id == message.id }) {
            list.append(message)
            messagesBySessionKey[key] = list
        }
    }

    /// REST acknowledgements and WebSocket starts can arrive in either order.
    func startRun(chatJid: String, runId: String?) {
        let previous = activeRunIdBySessionKey[chatJid]
        if let runId, !runId.isEmpty, startedRunIdsBySessionKey[chatJid]?.contains(runId) == true { return }
        flushPendingStreamDeltas(for: chatJid)
        var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
        if let runId, !runId.isEmpty {
            activeRunIdBySessionKey[chatJid] = runId
            var recent = startedRunIdsBySessionKey[chatJid, default: []]
            recent.append(runId)
            startedRunIdsBySessionKey[chatJid] = Array(recent.suffix(8))
            if let previous, !previous.isEmpty, previous != runId { reducer.reset() }
        }
        if !reducer.isStreaming {
            stoppingSessionKeys.remove(chatJid)
            cancelInterruptFallback(for: chatJid)
            sharedData.systemLastRunIDs[chatJid] = runId ?? UUID().uuidString
            sharedData.systemRunFailures[chatJid] = false
            reducer.reset()
            reducer.start()
        } else if let runId { sharedData.systemLastRunIDs[chatJid] = runId }
        reducerBySessionKey[chatJid] = reducer
    }

    public func normalizeServerURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        // Public hostnames ALWAYS default to https:// (even with custom ports like :8443)
        // to protect credentials in transit. Only localhost, .local/.lan, and raw IPs default to http://.
        let hostPart = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        let scheme = HCHostClassifier.isLocalOrPrivateTunnelHost(hostPart) ? "http" : "https"
        return "\(scheme)://\(trimmed)"
    }

    // MARK: - Interactive Full-Platform Demo Mode

    public func enterDemoMode() {
        retireIdentity(clearCredentials: !isDemoMode && currentUser != nil)
        activateIdentity(serverURL: "demo://happyclaw", username: "demo")
        apiClient = nil
        authError = nil
        chatError = nil
        mfaChallenge = nil
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        currentUser = HappyClawFixtures.demoUser
        serverURLString = "https://happyclaw.example.com"
        wsConnected = true
        connectionState = .connected(demo: true)

        workspaces = HappyClawFixtures.workspaces
        expandedWorkspaces = Set(workspaces.map(\.jid))
        for ws in workspaces {
            sessionsByWorkspace[ws.jid] = HappyClawFixtures.sessions
            filesByWorkspace[ws.jid] = HappyClawFixtures.files
            modelOptionsByWorkspace[ws.jid] = HappyClawFixtures.modelOptions
        }

        selectedWorkspaceJid = workspaces.first?.jid
        selectedSessionId = HappyClawFixtures.sessions.first?.id

        if let key = activeSessionKey {
            messagesBySessionKey[key] = HappyClawFixtures.initialMessages
            contextUsageBySessionKey[key] = ContextUsage(usedTokens: 48_200, contextWindow: 200_000, percentage: 24.1)
            modelSelectionBySessionKey[key] = HappyClawFixtures.demoModelSelectionState
            modelSummaryBySessionKey[key] = SessionModelSummary(connectionName: "Anthropic Official", model: "claude-opus-4-6", effort: "high")
        }

        agentProfiles = HappyClawFixtures.agentProfiles
        automations = HappyClawFixtures.automations
        for automation in automations { automationRunsById[automation.id] = HappyClawFixtures.automationRuns }
        updateLocalBadge(count: pendingInboxCount)
        workItems = HappyClawFixtures.workItems
        memoryItems = HappyClawFixtures.memories
        skills = HappyClawFixtures.skills
        mcpServers = HappyClawFixtures.mcpServers
        plugins = HappyClawFixtures.plugins
        channelAccounts = HappyClawFixtures.channels
        usageSummary = HappyClawFixtures.usageSummary
        billingBalance = HappyClawFixtures.billingBalance
        monitorStatus = HappyClawFixtures.monitorStatus
    }

    func simulateDemoReply(
        sessionKey: String,
        prompt: String,
        attachments: [OutgoingImageAttachment] = []
    ) async {
        let generation = loginGeneration
        let userMsg = ChatMessage(
            id: "demo-u-\(UUID().uuidString)",
            chatJid: sessionKey,
            sender: currentUser?.id ?? "demo",
            senderName: "我",
            content: prompt,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            isFromMe: false,
            attachments: attachments.isEmpty ? nil : attachments.map { $0.asMessageAttachment() }
        )
        appendMessageIfNeeded(userMsg, to: sessionKey)

        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "正在理解你的意图并检索工作区上下文与持久记忆…"))
        reducerBySessionKey[sessionKey] = reducer

        try? await Task.sleep(for: .milliseconds(380))
        guard self.isCurrentGeneration(generation) else { return }
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "demo-tool-1", toolName: "workspace_memory_search"))
        reducerBySessionKey[sessionKey] = reducer

        try? await Task.sleep(for: .milliseconds(420))
        guard self.isCurrentGeneration(generation) else { return }
        reducer.apply(StreamEventPayload(eventType: "tool_use_end", toolUseId: "demo-tool-1"))

        let replyChunks = [
            "已收到你的请求：**「\(prompt)」**。\n\n",
            "在当前 Demo 模式下，你可以继续体验：\n",
            "- 切换底部液态玻璃导航栏查看 **对话 / 智能体 / 自动化 / 平台**\n",
            "- 进入「平台 → 外观与液态玻璃」实时切换 **Claude 暖陶土 / HappyClaw 翡翠青 / 极简石墨** 色板与衬线字体\n",
            "- 点击右上角信息按钮打开 **半屏玻璃检查器** 查看上下文用量与模型切换。",
        ]
        for chunk in replyChunks {
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: chunk))
            reducerBySessionKey[sessionKey] = reducer
            try? await Task.sleep(for: .milliseconds(220))
            guard self.isCurrentGeneration(generation) else { return }
        }

        reducer.finish()
        let assistantMsg = ChatMessage(
            id: "demo-a-\(UUID().uuidString)",
            chatJid: sessionKey,
            sender: "happyclaw",
            senderName: "HappyClaw",
            content: reducer.partialText,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            isFromMe: true,
            steps: reducer.steps
        )
        appendMessageIfNeeded(assistantMsg, to: sessionKey)
        reducer.reset()
        reducerBySessionKey[sessionKey] = reducer
    }
}
