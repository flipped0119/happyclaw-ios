import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Historical Turn Traces & Queued Follow-Ups

    public func loadTurnTrace(for message: ChatMessage, force: Bool = false, isPrefetch: Bool = false) async {
        let generation = loginGeneration
        guard let turnId = message.turnId, !turnId.isEmpty else { return }
        let chatJid = activeSessionKey ?? message.chatJid
        let cacheKey = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)

        if !force, turnTracesByKey[cacheKey] != nil { return }
        if turnTraceLoadingKeys.contains(cacheKey) { return }

        if isDemoMode {
            let demoSteps = message.steps ?? [
                StreamingStep(
                    id: "demo-trace-thinking-\(turnId)",
                    kind: .thinking,
                    at: 0,
                    endedAt: 1800,
                    status: .done,
                    text: "分析当前上下文与历史记忆，整理可执行方案。",
                    title: "分析当前上下文与历史记忆",
                    durationMs: 1800
                )
            ]
            turnTracesByKey[cacheKey] = TurnTraceData(
                turnId: turnId,
                thinking: demoSteps.first(where: { $0.kind == .thinking })?.text,
                thinkingDurationMs: demoSteps.first(where: { $0.kind == .thinking })?.durationMs,
                steps: demoSteps
            )
            turnTraceFailedKeys.remove(cacheKey)
            return
        }

        guard let client = apiClient else { return }
        turnTraceLoadingKeys.insert(cacheKey)
        if !isPrefetch {
            turnTraceFailedKeys.remove(cacheKey)
        }
        defer { if self.loginGeneration == generation { turnTraceLoadingKeys.remove(cacheKey) } }

        do {
            let trace = try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId)
            guard self.isCurrentGeneration(generation) else { return }
            turnTracesByKey[cacheKey] = trace
            turnTraceFailedKeys.remove(cacheKey)
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            if !isPrefetch {
                turnTraceFailedKeys.insert(cacheKey)
            }
        }
    }

    /// Quietly pre-warms turn traces for the latest few assistant messages after session hydration so
    /// expanding historical thinking steps feels instant. Failures stay silent so explicit taps retry.
    func scheduleTurnTracePrefetch(for sessionKey: String, generation: UUID, limit: Int = 3) {
        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil
        guard !isDemoMode, apiClient != nil else { return }
        let candidates = (messagesBySessionKey[sessionKey] ?? [])
            .filter { message in
                guard message.isFromMe, message.hasTrace == true, let turnId = message.turnId, !turnId.isEmpty else {
                    return false
                }
                let cacheKey = turnTraceCacheKey(chatJid: sessionKey, turnId: turnId)
                return turnTracesByKey[cacheKey] == nil && !turnTraceLoadingKeys.contains(cacheKey)
            }
            .suffix(limit)
            .reversed()
        let targets = Array(candidates)
        guard !targets.isEmpty else { return }

        tracePrefetchTask = Task { [weak self] in
            for message in targets {
                guard let self, !Task.isCancelled, self.isCurrentGeneration(generation), self.activeSessionKey == sessionKey else {
                    return
                }
                await self.loadTurnTrace(for: message, force: false, isPrefetch: true)
            }
        }
    }

    public func loadFollowUps(for chatJid: String? = nil) async {
        let generation = loginGeneration
        guard !isDemoMode,
              let client = apiClient,
              let targetJid = chatJid ?? activeSessionKey else { return }
        if let items = try? await client.fetchFollowUps(chatJid: targetJid) {
            guard self.isCurrentGeneration(generation) else { return }
            followUpsBySessionKey[targetJid] = items
            syncFollowUpContentIntoMessages(chatJid: targetJid, items: items)
        }
    }

    @discardableResult
    public func actOnFollowUp(
        messageId: String,
        action: FollowUpQueueAction,
        content: String? = nil
    ) async -> Bool {
        let generation = loginGeneration
        guard let key = activeSessionKey, !actingFollowUpIds.contains(messageId) else { return false }

        if isDemoMode {
            var list = followUpsBySessionKey[key] ?? []
            guard let idx = list.firstIndex(where: { $0.id == messageId }) else { return false }
            switch action {
            case .cancel:
                list.remove(at: idx)
            case .edit:
                if let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    let old = list[idx]
                    list[idx] = QueuedFollowUp(
                        id: old.id,
                        chatJid: old.chatJid,
                        sender: old.sender,
                        senderName: old.senderName,
                        content: trimmed,
                        timestamp: old.timestamp,
                        deliveryStatus: old.deliveryStatus,
                        deliveryMode: old.deliveryMode,
                        deliveryUpdatedAt: old.deliveryUpdatedAt,
                        attachments: old.attachments
                    )
                }
            case .moveUp where idx > 0:
                list.swapAt(idx, idx - 1)
            case .moveDown where idx < list.count - 1:
                list.swapAt(idx, idx + 1)
            case .steer, .interruptAndRun:
                let item = list.remove(at: idx)
                let released = ChatMessage(
                    id: item.id,
                    chatJid: key,
                    sender: item.sender,
                    senderName: item.senderName,
                    content: item.content,
                    timestamp: item.timestamp,
                    isFromMe: false,
                    deliveryStatus: "released",
                    deliveryUpdatedAt: ISO8601DateFormatter().string(from: Date()),
                    attachments: item.attachments
                )
                appendMessageIfNeeded(released, to: key)
            default:
                break
            }
            followUpsBySessionKey[key] = list
            return true
        }

        guard let client = apiClient else { return false }
        let previousList = followUpsBySessionKey[key] ?? []
        if previousList.first(where: { $0.id == messageId })?.deliveryStatus == "promoting" {
            return false
        }
        let downgradedFromInterrupt = (action == .interruptAndRun && !canInterruptActiveWorkspaceRun)
        let effectiveAction: FollowUpQueueAction = downgradedFromInterrupt ? .steer : action
        if downgradedFromInterrupt {
            showToast("当前工作区无权中断运行，已改为引导运行")
        }

        let previousIndex = previousList.firstIndex(where: { $0.id == messageId })
        let previousItem = previousIndex.map { previousList[$0] }

        // Optimistically update the queued follow-up list for instant visual feedback, and roll back
        // only this item on failure so concurrent updates to other follow-ups are preserved.
        if let idx = previousIndex {
            var optimistic = previousList
            switch effectiveAction {
            case .steer, .interruptAndRun:
                let old = optimistic[idx]
                optimistic[idx] = QueuedFollowUp(
                    id: old.id,
                    chatJid: old.chatJid,
                    sender: old.sender,
                    senderName: old.senderName,
                    content: old.content,
                    timestamp: old.timestamp,
                    deliveryStatus: "promoting",
                    deliveryMode: effectiveAction.rawValue,
                    deliveryUpdatedAt: old.deliveryUpdatedAt,
                    attachments: old.attachments
                )
            case .cancel:
                optimistic.remove(at: idx)
            case .moveUp where idx > 0:
                optimistic.swapAt(idx, idx - 1)
            case .moveDown where idx < optimistic.count - 1:
                optimistic.swapAt(idx, idx + 1)
            case .edit:
                if let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    let old = optimistic[idx]
                    optimistic[idx] = QueuedFollowUp(
                        id: old.id,
                        chatJid: old.chatJid,
                        sender: old.sender,
                        senderName: old.senderName,
                        content: trimmed,
                        timestamp: old.timestamp,
                        deliveryStatus: old.deliveryStatus,
                        deliveryMode: old.deliveryMode,
                        deliveryUpdatedAt: old.deliveryUpdatedAt,
                        attachments: old.attachments
                    )
                }
            default:
                break
            }
            followUpsBySessionKey[key] = optimistic
        }

        actingFollowUpIds.insert(messageId)
        defer { if self.loginGeneration == generation { actingFollowUpIds.remove(messageId) } }

        do {
            let expectedRunId = (effectiveAction == .steer || effectiveAction == .interruptAndRun)
                ? activeRunIdBySessionKey[key]
                : nil
            let response = try await client.actOnFollowUp(
                chatJid: key,
                messageId: messageId,
                action: effectiveAction,
                expectedRunId: expectedRunId,
                content: content
            )
            guard self.isCurrentGeneration(generation) else { return false }
            if !response.ok {
                rollbackOptimisticFollowUp(
                    messageId: messageId,
                    previousItem: previousItem,
                    previousIndex: previousIndex,
                    action: effectiveAction,
                    for: key
                )
                await loadFollowUps(for: key)
                guard self.isCurrentGeneration(generation) else { return false }
                showToast(response.message ?? response.error ?? "排队消息操作失败")
                return false
            }
            await loadFollowUps(for: key)
            guard self.isCurrentGeneration(generation) else { return false }
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            rollbackOptimisticFollowUp(
                messageId: messageId,
                previousItem: previousItem,
                previousIndex: previousIndex,
                action: effectiveAction,
                for: key
            )
            showToast(error.localizedDescription)
            await loadFollowUps(for: key)
            guard self.isCurrentGeneration(generation) else { return false }
            return false
        }
    }

    private func rollbackOptimisticFollowUp(
        messageId: String,
        previousItem: QueuedFollowUp?,
        previousIndex: Int?,
        action: FollowUpQueueAction,
        for key: String
    ) {
        guard let previousItem else { return }
        var current = followUpsBySessionKey[key] ?? []
        switch action {
        case .cancel:
            if !current.contains(where: { $0.id == messageId }) {
                let insertAt = min(previousIndex ?? current.count, current.count)
                current.insert(previousItem, at: insertAt)
            }
        case .steer, .interruptAndRun, .edit:
            if let idx = current.firstIndex(where: { $0.id == messageId }) {
                current[idx] = previousItem
            }
        case .moveUp, .moveDown:
            if let currentIdx = current.firstIndex(where: { $0.id == messageId }),
               let originalIdx = previousIndex {
                let item = current.remove(at: currentIdx)
                current.insert(item, at: min(originalIdx, current.count))
            }
        }
        followUpsBySessionKey[key] = current
    }

}
