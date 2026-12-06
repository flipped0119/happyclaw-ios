import Foundation
import HappyClawCore
import HappyClawKit
#if os(iOS)
import UserNotifications
#elseif os(macOS)
import AppKit
#endif

@MainActor
extension AppStore {
    /// All workflow responses belong to the login that issued them.
    @discardableResult
    func workflowRequest<Value: Sendable>(key: String, fetch: () async throws -> Value,
                                          apply: (Value) -> Void) async -> Bool {
        let generation = loginGeneration
        guard !workflowBusyKeys.contains(key) else { return false }
        workflowBusyKeys.insert(key)
        domainErrors[key] = nil
        defer { if loginGeneration == generation { workflowBusyKeys.remove(key) } }
        do {
            let value = try await fetch()
            guard isCurrentGeneration(generation), !Task.isCancelled else { return false }
            apply(value)
            return true
        } catch {
            guard isCurrentGeneration(generation) else { return false }
            if case HappyClawAPIError.serverError(409, _, _) = error {
                domainErrors[key] = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                domainErrors[key] = error.localizedDescription
            }
            return false
        }
    }

    @discardableResult
    public func saveAutomation(_ draft: AutomationDraft, editing item: AutomationItem? = nil) async -> Bool {
        if let error = draft.validationError() { domainErrors["automationAction"] = error; return false }
        if isDemoMode {
            var value = AutomationItem(id: item?.id ?? UUID().uuidString, name: draft.name, prompt: draft.prompt,
                schedule: draft.schedule, silentWhenIdle: draft.silentWhenIdle, workspaceJid: draft.workspaceJid, revision: (item?.revision ?? 0) + 1)
            value.sessionMode = draft.sessionMode; value.targetSessionJid = draft.targetSessionJid
            value.stopWhen = draft.stopWhen; value.endAt = draft.endAt
            automations.removeAll { $0.id == value.id }; automations.insert(value, at: 0)
            domainErrors["automationAction"] = nil
            return true
        }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return false }
        return await workflowRequest(key: "automationAction", fetch: {
            try await client.saveAutomation(draft, id: item?.id, expectedRevision: item?.revision)
        }, apply: { value in
            automations.removeAll { $0.id == value.id }; automations.insert(value, at: 0)
        })
    }
    @discardableResult
    public func deleteAutomation(_ item: AutomationItem) async -> Bool {
        if isDemoMode { automations.removeAll { $0.id == item.id }; automationRunsById[item.id] = nil; deletedAutomationIds.insert(item.id); return true }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return false }
        return await workflowRequest(key: "automationAction", fetch: { try await client.deleteAutomation(id: item.id) }, apply: { _ in
            deletedAutomationIds.insert(item.id)
            automations.removeAll { $0.id == item.id }; automationRunsById[item.id] = nil
        })
    }
    public func loadAutomationRuns(id: String) async {
        if isDemoMode {
            if automationRunsById[id] == nil { automationRunsById[id] = HappyClawFixtures.automationRuns }
            return
        }
        guard let client = apiClient else { domainErrors["runs-" + id] = "尚未连接服务器"; return }
        let version = automationRunEventVersions[id, default: 0]
        await workflowRequest(key: "runs-" + id, fetch: { try await client.fetchAutomationRuns(id: id) }, apply: { fetched in
            guard automations.contains(where: { $0.id == id }) else { return }
            if automationRunEventVersions[id, default: 0] == version {
                automationRunsById[id] = fetched
            } else {
                // A live update that arrived during this fetch is newer than its REST snapshot.
                let current = automationRunsById[id] ?? []
                let known = Set(current.map(\.id))
                automationRunsById[id] = Array((current + fetched.filter { !known.contains($0.id) }).prefix(50))
            }
        })
    }
    public func cancelAutomationRun(id: String, run: AutomationRunRecord) async {
        if isDemoMode {
            var list = automationRunsById[id] ?? []
            list.removeAll { $0.id == run.id }
            list.insert(AutomationRunRecord(id: run.id, status: "cancelled", summary: "用户取消"), at: 0)
            automationRunsById[id] = list
            return
        }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return }
        let generation = loginGeneration
        if await workflowRequest(key: "automationAction", fetch: { try await client.cancelAutomationRun(id: id, runId: run.id) }, apply: { _ in }), isCurrentGeneration(generation) {
            await loadAutomationRuns(id: id)
        }
    }
    public func loadWorkItem(id: String) async {
        guard !isDemoMode else { return }
        guard let client = apiClient else { domainErrors["workItem-" + id] = "尚未连接服务器"; return }
        await workflowRequest(key: "workItem-" + id, fetch: { try await client.fetchWorkItem(id: id) }, apply: { mergeWorkItem($0) })
    }
    public func actOnWorkItem(_ item: WorkItem, approve: Bool) async {
        if isDemoMode {
            var value = WorkItem(id: item.id, title: item.title, status: approve ? "open" : "ended", workspaceName: item.workspaceName, summary: approve ? "已批准，继续执行" : "已停止")
            value.stage = approve ? "working" : "ended"
            value.workspaceJid = item.workspaceJid; value.agentId = item.agentId
            mergeWorkItem(value)
            return
        }
        guard let client = apiClient else { domainErrors["workItem-" + item.id] = "尚未连接服务器"; return }
        await workflowRequest(key: "workItem-" + item.id, fetch: { try await client.actOnWorkItem(id: item.id, approve: approve) }, apply: { mergeWorkItem($0) })
    }
    func mergeWorkItem(_ item: WorkItem) {
        workItems.removeAll { $0.id == item.id }; workItems.insert(item, at: 0)
        workItemDetailsById[item.id] = item
    }
    public func canDeleteMessage(_ message: ChatMessage) -> Bool {
        guard pendingOutgoing[message.id] == nil, let user = currentUser else { return false }
        return user.role == "admin" || (!message.isFromMe && message.sender == user.id)
    }
    public func deleteMessage(_ message: ChatMessage) async {
        guard canDeleteMessage(message) else { chatError = "你没有权限删除这条消息"; return }
        let key = message.chatJid
        let generation = loginGeneration
        if isDemoMode { handleSocketEvent(.messageDeleted(chatJid: key, messageId: message.id)); return }
        guard let client = apiClient else { chatError = "尚未连接服务器"; return }
        let success = await workflowRequest(key: "deleteMessage", fetch: { try await client.deleteMessage(chatJid: key, messageId: message.id) }, apply: { _ in
            handleSocketEvent(.messageDeleted(chatJid: key, messageId: message.id))
        })
        guard isCurrentGeneration(generation) else { return }
        if !success, let error = domainErrors["deleteMessage"] { chatError = error }
    }
    public func loadMemoryItem(_ item: WorkspaceMemoryItem, workspaceJid: String) async -> WorkspaceMemoryItem? {
        if isDemoMode { return memoryItems.first { $0.id == item.id } ?? item }
        guard let client = apiClient else { domainErrors["memoryAction"] = "尚未连接服务器"; return nil }
        var value: WorkspaceMemoryItem?
        await workflowRequest(key: "memoryAction", fetch: { try await client.fetchMemoryItem(workspaceJid: workspaceJid, itemId: item.id) }, apply: { value = $0 })
        return value
    }
    public func saveMemory(_ item: WorkspaceMemoryItem, workspaceJid: String, title: String, content: String) async -> WorkspaceMemoryItem? {
        guard Self.isValidMemory(title: title, content: content) else { domainErrors["memoryAction"] = "请填写标题和正文"; return nil }
        if isDemoMode {
            let updated = WorkspaceMemoryItem(id: item.id, kind: item.kind, title: title, content: content, revision: item.revision + 1)
            if selectedWorkspaceJid == workspaceJid, let idx = memoryItems.firstIndex(where: { $0.id == item.id }) { memoryItems[idx] = updated }
            return updated
        }
        guard let client = apiClient else { domainErrors["memoryAction"] = "尚未连接服务器"; return nil }
        var value: WorkspaceMemoryItem?
        await workflowRequest(key: "memoryAction", fetch: {
            try await client.updateMemoryItem(workspaceJid: workspaceJid, itemId: item.id, expectedRevision: item.revision, title: title, content: content)
        }, apply: { updated in
            value = updated
            if selectedWorkspaceJid == workspaceJid, let idx = memoryItems.firstIndex(where: { $0.id == item.id }) { memoryItems[idx] = updated }
        })
        return value
    }
    public func loadMemoryVersions(_ item: WorkspaceMemoryItem, workspaceJid: String, cursor: String? = nil) async -> MemoryVersionPage? {
        if isDemoMode { return HappyClawFixtures.memoryVersionPage(item) }
        guard let client = apiClient else { domainErrors["memoryVersions"] = "尚未连接服务器"; return nil }
        var page: MemoryVersionPage?
        await workflowRequest(key: "memoryVersions", fetch: { try await client.fetchMemoryVersions(workspaceJid: workspaceJid, itemId: item.id, cursor: cursor) }, apply: { page = $0 })
        return page
    }
    public func bindAgentProfile(workspaceJid: String, profileId: String) async -> Bool {
        if isDemoMode {
            if let idx = workspaces.firstIndex(where: { $0.jid == workspaceJid }), let profile = agentProfiles.first(where: { $0.id == profileId }) {
                let old = workspaces[idx]
                workspaces[idx] = WorkspaceGroup(jid: old.jid, name: old.name, folder: old.folder, addedAt: old.addedAt,
                    interactionMode: old.interactionMode, workMode: old.workMode, kind: old.kind, isHome: old.isHome,
                    isMyHome: old.isMyHome, executionMode: old.executionMode, agentProfileName: profile.name,
                    agentProfileAvatarEmoji: profile.avatarEmoji, pinnedAt: old.pinnedAt, lastMessageTime: old.lastMessageTime,
                    readOnly: old.readOnly)
            }
            showToast("已绑定智能体档案")
            return true
        }
        guard let client = apiClient else { domainErrors["workspaceAction"] = "尚未连接服务器"; return false }
        let generation = loginGeneration
        let success = await workflowRequest(key: "workspaceAction", fetch: { try await client.bindAgentProfile(workspaceJid: workspaceJid, profileId: profileId) }, apply: { _ in })
        if success, isCurrentGeneration(generation) { await refreshWorkspaces() }
        return success
    }
    public var canBrowseHostMounts: Bool { !isDemoMode && currentUser?.role == "admin" && currentUser?.status == "active" }
    public func browseHostMounts(path: String? = nil) async -> HostDirectoryListing? {
        guard canBrowseHostMounts, let client = apiClient else { return nil }
        var result: HostDirectoryListing?
        await workflowRequest(key: "hostMounts", fetch: { try await client.browseHostDirectories(path: path) }, apply: { result = $0 })
        return result
    }

    public var inboxItems: [PendingInboxItem] {
        var settledQuestions: [String: String] = [:]
        for (key, messages) in messagesBySessionKey {
            var stepsByTurn: [String: [StreamingStep]] = [:]
            for message in messages {
                if let turn = message.turnId { stepsByTurn[turn] = turnTracesByKey[turnTraceCacheKey(chatJid: key, turnId: turn)]?.resolvedSteps }
            }
            settledQuestions[key] = PendingInbox.unansweredQuestion(messages: messages, stepsByTurn: stepsByTurn)
        }
        return PendingInbox.build(workspaces: workspaces, sessions: sessionsByWorkspace, reducers: reducerBySessionKey,
            runnerStates: runnerStates, workItems: workItems, automations: automations, runs: automationRunsById, settledQuestions: settledQuestions)
    }
    public var pendingInboxCount: Int { inboxItems.filter { $0.kind != .running }.count }
    public var activeTodos: [TodoItem] {
        if !activeReducer.todos.isEmpty { return activeReducer.todos }
        for message in activeMessages.reversed() {
            if !message.isFromMe { break }
            for step in (message.steps ?? []).reversed() where step.toolName == "TodoWrite" {
                if let todos = TodoItem.fromToolInput(step.toolInput) { return todos }
            }
        }
        return []
    }
    public func openInboxSession(_ key: String) async {
        let (jid, sid) = SessionAddress.split(key)
        guard let sid else { showToast("该记录尚未关联会话"); return }
        await selectSession(workspaceJid: jid, sessionId: sid, switchToChat: true)
    }
    public func refreshInbox() async {
        let generation = loginGeneration
        guard !isDemoMode, apiClient != nil, !isRefreshingInbox else { return }
        isRefreshingInbox = true
        defer { if loginGeneration == generation { isRefreshingInbox = false } }
        await refreshWorkspaces()
        guard isCurrentGeneration(generation) else { return }
        await loadAutomationsAndWorkItemsIfNeeded(force: true)
        guard isCurrentGeneration(generation) else { return }
        for automation in automations {
            await loadAutomationRuns(id: automation.id)
            guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        }
        await refreshInboxQuestions()
        guard isCurrentGeneration(generation) else { return }
        updateLocalBadge(count: pendingInboxCount)
    }
    func updateLocalBadge(count: Int) {
        let count = pendingBadgeEnabled ? count : 0
        #if os(iOS)
        let generation = loginGeneration
        guard badgeRequestedCount != count || badgeRequestedGeneration != generation else { return }
        badgeRequestedCount = count
        badgeRequestedGeneration = generation
        let previous = badgeUpdateTask
        badgeUpdateTask = Task { [weak self] in
            await previous?.value
            guard let self, self.isCurrentGeneration(generation) else { return }
            do { try await badgeAuthorization.setCount(count) }
            catch {
                guard isCurrentGeneration(generation) else { return }
                badgeRequestedCount = nil
                domainErrors["badge"] = "更新本地角标失败：\(error.localizedDescription)"
            }
        }
        #elseif os(macOS)
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
        #endif
    }
}

extension AppStore {
    public func loadSessionCreationModels(workspaceJid: String) async {
        if isDemoMode { modelOptionsByWorkspace[workspaceJid] = HappyClawFixtures.modelOptions; return }
        guard let client = apiClient else { domainErrors["sessionModels"] = "尚未连接服务器"; return }
        await workflowRequest(key: "sessionModels", fetch: { try await client.fetchModelOptions(workspaceJid: workspaceJid) }, apply: { modelOptionsByWorkspace[workspaceJid] = $0 })
    }
}

extension AppStore {
    public func markAutomationFailuresRead(id: String) async {
        let unread = (automationRunsById[id] ?? []).filter { $0.isFailure && $0.readAt == nil }.map(\.id)
        guard !unread.isEmpty else { return }
        func apply() {
            automationRunEventVersions[id, default: 0] &+= 1
            automationRunsById[id] = (automationRunsById[id] ?? []).map { run in
                var value = run
                if unread.contains(run.id) { value.readAt = ISO8601DateFormatter().string(from: Date()) }
                return value
            }
            updateLocalBadge(count: pendingInboxCount)
        }
        if isDemoMode { apply(); return }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return }
        await workflowRequest(key: "automationAction", fetch: { try await client.markAutomationRunsRead(id: id, runIds: unread) }, apply: { _ in apply() })
    }
}

private struct InboxSessionRead: Sendable {
    let key: String
    let page: (messages: [ChatMessage], hasMore: Bool)?
    let traces: [TurnTraceData]
    let error: String?
}

extension AppStore {
    /// Fetch each session's recent turn, with four sessions in flight at most.
    /// Persisted AskUserQuestion steps remain pending after the runner has settled.
    func refreshInboxQuestions() async {
        let generation = loginGeneration
        guard let client = apiClient else { return }
        let addresses = workspaces.flatMap { workspace in
            (sessionsByWorkspace[workspace.jid] ?? []).map { (workspace.jid, $0.id) }
        }
        var errors: [String] = []
        await withTaskGroup(of: InboxSessionRead.self) { group in
            var index = 0
            func enqueue(_ address: (String, String)) {
                group.addTask {
                    let (jid, sid) = address
                    let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
                    do {
                        let page = try await client.fetchMessagesPage(workspaceJid: jid, sessionId: sid, limit: 50)
                        var traces: [TurnTraceData] = []
                        var seen: Set<String> = []
                        var traceError: String?
                        for message in page.messages.reversed() where !message.isHiddenFollowUpInTimeline {
                            if !message.isFromMe { break }
                            if message.hasTrace == true, let turn = message.turnId, seen.insert(turn).inserted {
                                do { traces.append(try await client.fetchTurnTrace(chatJid: key, turnId: turn)) }
                                catch { traceError = error.localizedDescription }
                            }
                        }
                        return InboxSessionRead(key: key, page: page, traces: traces, error: traceError)
                    } catch {
                        return InboxSessionRead(key: key, page: nil, traces: [], error: error.localizedDescription)
                    }
                }
            }
            while index < min(4, addresses.count) { enqueue(addresses[index]); index += 1 }
            for await result in group {
                guard isCurrentGeneration(generation), !Task.isCancelled else { group.cancelAll(); return }
                if let page = result.page {
                    messagesBySessionKey[result.key] = mergeMessageLists(
                        fresh: page.messages,
                        existing: messagesBySessionKey[result.key] ?? [],
                        sessionKey: result.key
                    )
                    hasMoreMessagesBySessionKey[result.key] = page.hasMore || (hasMoreMessagesBySessionKey[result.key] ?? false)
                    for trace in result.traces { turnTracesByKey[turnTraceCacheKey(chatJid: result.key, turnId: trace.turnId)] = trace }
                }
                if let error = result.error { errors.append(error) }
                if index < addresses.count { enqueue(addresses[index]); index += 1 }
            }
        }
        guard isCurrentGeneration(generation) else { return }
        domainErrors["inboxQuestions"] = errors.isEmpty ? nil : "部分会话提问同步失败（\(errors.count)）：\(errors.first ?? "")"
    }
    func loadInboxTrace(chatJid: String, turnId: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        let key = turnTraceCacheKey(chatJid: chatJid, turnId: turnId)
        await workflowRequest(key: "inboxTrace-" + key, fetch: { try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId) }, apply: { turnTracesByKey[key] = $0 })
    }
}
