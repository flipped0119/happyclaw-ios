import Foundation
import HappyClawCore
import HappyClawKit
#if os(iOS)
import WidgetKit
#endif

extension AppStore {
    public func makeWindowStore() -> AppStore {
        AppStore(keychain: keychain, userDefaults: userDefaults, cloudStore: UbiquitousKeyValueStoreAdapter(),
                 urlSession: urlSession, stateCacheDirectory: stateCacheRootDirectory,
                 autoRestore: false, enableWebSocket: false, windowOwner: windowOwner ?? self)
    }

    public func seedWindowSelectionIfNeeded() async {
        guard case .connected = connectionState, selectedWorkspaceJid == nil else { return }
        let jid = windowOwner?.selectedWorkspaceJid ?? workspaces.first?.jid
        guard let jid, workspaces.contains(where: { $0.jid == jid }) else { return }
        let sid = (windowOwner?.selectedWorkspaceJid == jid ? windowOwner?.selectedSessionId : nil)
            ?? sessionsByWorkspace[jid]?.first?.id
        guard let sid else { return }
        await selectSession(
            workspaceJid: jid,
            sessionId: sid,
            switchToChat: windowOwner?.pendingOpenChatDetail == true || isDemoMode
        )
    }

    public func resetWindowForIdentityChange() {
        voiceDictation.cancel()
        draftSaveTask?.cancel(); draftSaveTask = nil
        tracePrefetchTask?.cancel(); tracePrefetchTask = nil
        busyRequests = [:]; refreshCoalescer.resetAll()
        serverSwitchAttempt = UUID(); isSwitchingServer = false; isAuthenticatingPasskey = false
        pendingAuthClient = nil; pendingAuthURL = nil; mfaChallenge = nil; pendingPairConfirmation = nil
        passkeyCoordinator?.cancelActiveRequests(); passkeyCoordinator = nil; authError = nil
        workflowBusyKeys = []; turnTraceLoadingKeys = []; actingFollowUpIds = []
        isUpdatingModelSelection = false; isRefreshingInbox = false
        requestingBadgePermission = false; badgePreferenceRequest = UUID()
        workItemsTaskByJid.values.forEach { $0.cancel() }
        workItemsTrailingTaskByJid.values.forEach { $0.cancel() }
        workItemsTaskByJid = [:]; workItemsTrailingTaskByJid = [:]; workItemsRequestSeqByJid = [:]; workItemsLastLoadedAtByJid = [:]
        expandedWorkspaces = []; visibleSessionLimitByWorkspace = [:]; visibleFeedLimitByFilter = [:]; workspaceWorkItemsByJid = [:]; workItemsErrorByJid = [:]
        isSwitchingSessionDraft = true
        selectedWorkspaceJid = nil; selectedSessionId = nil
        composerText = ""; composerAttachments = []; attachmentsBySessionKey = [:]
        isSwitchingSessionDraft = false
        inspectorPresented = false; platformPath = []; selectedPlatformDestination = .appearance; chatError = nil
        cloudSyncedCrashSummary = nil
        contextResetTarget = nil; showCreateWorkspace = false
        newSessionWorkspaceJid = nil; profileBindingWorkspaceJid = nil
        deferredSessionCreationWorkspaceJid = nil; commandPalettePresented = false
        loadingMessageKeys = []; loadedPlatformCounts = []; loadedMemoryWorkspaceJid = nil; unavailableMemoryWorkspaceJid = nil
        isSending = false; isCreatingSession = false; isLoadingSessions = false
        isLoadingFiles = false; isUploadingFile = false; isLoadingModelSelection = false
        isLoadingOlderMessages = false; isRefreshingDomain = false; domainErrors = [:]
        isLoadingAgents = false; isLoadingAutomations = false
        isLoadingCapabilities = false; isLoadingObservability = false
        modelSelectionError = nil; modelUpdateError = nil; fileBrowseRequest = UUID()
    }

    public var systemSnapshot: HCSystemSnapshot {
        guard case .connected = connectionState else { return HCSystemSnapshot(updatedAt: .distantPast) }
        let running = systemActivityStates.filter(\.running).count
        let recent = workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? []).map { session in
                (session.lastActiveAt ?? session.createdAt, HCSystemSnapshot.RecentSession(
                    workspace: ws.jid, workspaceName: ws.name, session: session.id, name: session.name))
            }
        }.sorted { $0.0 > $1.0 }.prefix(5).map(\.1)
        return HCSystemSnapshot(updatedAt: .distantPast, running: running, pending: pendingInboxCount, recent: recent)
    }

    /// Debounced publication is driven by model changes, not a foreground polling timer.
    public func publishSystemSnapshot() {
        guard let snapshotStore = HCSystemSnapshotStore.configured() else { return }
        let snapshot = systemSnapshot
        do {
            try snapshotStore.write(HCSystemSnapshot(running: snapshot.running, pending: snapshot.pending, recent: snapshot.recent))
            #if os(iOS)
            WidgetCenter.shared.reloadTimelines(ofKind: "HappyClawStatus")
            #endif
        } catch { showToast("小组件更新失败：\(error.localizedDescription)") }
    }

    func publishEmptySystemSnapshot() {
        guard let snapshotStore = HCSystemSnapshotStore.configured() else { return }
        do {
            try snapshotStore.write(HCSystemSnapshot())
            #if os(iOS)
            WidgetCenter.shared.reloadTimelines(ofKind: "HappyClawStatus")
            #endif
        } catch { showToast("小组件清理失败：\(error.localizedDescription)") }
    }

    func mirrorExtensionCredentials() {
        guard let shared = KeychainStore.extensionStore() else { return }
        guard !isDemoMode, case .connected = connectionState, let credentials = keychain.load() else {
            shared.clear(); return
        }
        do { try shared.save(credentials) }
        catch { showToast("分享扩展凭据同步失败：\(error.localizedDescription)") }
    }

    /// A shortcut is an explicit send action; external deep links only prepare a draft.
    @discardableResult
    public func performSystemRoute(_ route: HCSystemRoute, send: Bool = false) async -> Bool {
        guard case .connected = connectionState else {
            pendingSystemRoute = route
            showToast("请先登录，再继续快捷操作")
            return false
        }
        let generation = loginGeneration
        switch route {
        case .pending:
            openPlatformDestination(.inbox)
            return true
        case let .tab(target):
            switch target {
            case .chat: selectedTab = .chat
            case .agents: selectedTab = .agents
            case .automations: selectedTab = .automations
            case .platform: selectedTab = .platform
            case .inbox: openPlatformDestination(.inbox)
            case .settings: openPlatformDestination(.appearance)
            }
            return true
        case let .newTask(_, prompt, _), let .ask(prompt, _, _):
            if prompt.count > 32_000 || (send && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                showToast("提示词不能为空且不能超过 32000 字符"); return false
            }
        case .session, .files:
            break
        }

        if workspaces.isEmpty { await refreshWorkspaces() }
        guard isCurrentGeneration(generation) else { return false }

        let targetWorkspaceQuery: String?
        switch route {
        case let .newTask(value, _, _), let .session(value, _):
            targetWorkspaceQuery = value
        case let .ask(_, optionalWs, _), let .files(optionalWs, _):
            targetWorkspaceQuery = optionalWs
        case .pending, .tab:
            return true
        }

        let ws: WorkspaceGroup
        if let query = targetWorkspaceQuery, !query.isEmpty {
            // Exact IDs are preferred; ambiguous workspace names must never route to the wrong server task.
            let exactIDs = workspaces.filter { $0.jid == query }
            let matches = exactIDs.isEmpty ? workspaces.filter { $0.name == query } : exactIDs
            guard matches.count == 1, let matched = matches.first else {
                showToast("找不到唯一工作区「\(query)」，请检查当前服务器与工作区名称")
                return false
            }
            ws = matched
        } else if let fallback = selectedWorkspace ?? workspaces.first(where: { $0.isMyHome == true || $0.isHome == true }) ?? workspaces.first {
            ws = fallback
        } else {
            showToast("当前没有可用的工作区")
            return false
        }

        switch route {
        case let .session(_, id):
            await refreshSessions(workspaceJid: ws.jid)
            guard isCurrentGeneration(generation) else { return false }
            guard sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == id }) == true else {
                showToast("会话不存在或已删除"); return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: id, switchToChat: true)
        case let .files(_, subpath):
            selectedWorkspaceJid = ws.jid
            selectedTab = .chat
            if !subpath.isEmpty {
                pendingFilesBrowserSubpath = subpath
            }
            showWorkspaceFilesSheet = true
            return true
        case let .newTask(_, prompt, newSession), let .ask(prompt, _, newSession):
            if !composerText.isEmpty || !composerAttachments.isEmpty {
                showToast("请先发送或清空当前草稿，再发起快捷任务"); return false
            }
            let session: SessionInfo?
            if newSession && !send {
                selectedWorkspaceJid = ws.jid
                selectedSessionId = nil
                composerText = prompt
                newSessionWorkspaceJid = ws.jid
                showToast("请确认创建新会话；提示词已填入草稿")
                return true
            }
            if newSession { session = await createSession(in: ws.jid) }
            else {
                await refreshSessions(workspaceJid: ws.jid)
                guard isCurrentGeneration(generation) else { return false }
                let list = sessionsByWorkspace[ws.jid] ?? []
                session = (selectedWorkspaceJid == ws.jid ? list.first { $0.id == selectedSessionId } : nil) ?? list.first
            }
            guard isCurrentGeneration(generation), let session else {
                if isCurrentGeneration(generation) { showToast("无法打开会话，请先创建会话") }
                return false
            }
            await selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true)
            guard isCurrentGeneration(generation) else { return false }
            // Keep an existing per-session draft intact.
            guard composerText.isEmpty, composerAttachments.isEmpty else {
                showToast("目标会话已有草稿，请处理后重试"); return false
            }
            composerText = prompt
            if send { return await sendCurrentDraft() }
        case .pending, .tab:
            break
        }
        return isCurrentGeneration(generation)
    }

    public func consumePendingSystemRoute() async {
        guard let route = pendingSystemRoute, case .connected = connectionState else { return }
        pendingSystemRoute = nil
        await performSystemRoute(route)
    }
}

public struct HCActivitySession: Equatable, Sendable {
    public let key: String
    public let runID: String
    public let workspace: String
    public let session: String
    public let tool: String
    public let needsAnswer: Bool
    public let running: Bool
    public let failed: Bool
    public let url: URL
    public let startedAt: Date?
}

extension AppStore {
    public var systemIdentityGeneration: UUID { loginGeneration }
    public var systemActivityStates: [HCActivitySession] {
        guard case .connected = connectionState else { return [] }
        var sessions: [HCActivitySession] = workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? []).map { session in
                let key = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
                let reducer = reducerBySessionKey[key]
                let running = isSessionRunning(workspaceJid: ws.jid, sessionId: session.id)
                let tool = reducer?.steps.last { $0.kind == .tool && $0.status == .running }
                return HCActivitySession(key: key, runID: loginGeneration.uuidString + ":" + (activeRunIdBySessionKey[key] ?? sharedData.systemLastRunIDs[key] ?? "observed"),
                    workspace: ws.name, session: session.name, tool: tool?.toolName ?? "正在执行",
                    needsAnswer: tool?.toolName == "AskUserQuestion", running: running,
                    failed: sharedData.systemRunFailures[key] == true || reducer?.steps.contains { $0.status == .error } == true,
                    url: HCSystemRoute.session(workspace: ws.jid, id: session.id).url, startedAt: reducer?.runStartedAt)
            }
        }
        // Sync active or recently failed delegated multi-task work items into Dynamic Island / Live Activity (bounded).
        let workspaceNameByJid = Dictionary(workspaces.map { ($0.jid, $0.name) }, uniquingKeysWith: { _, latest in latest })
        let eligibleDelegations: [(wsJid: String, item: WorkItem)] = workspaceWorkItemsByJid
            .flatMap { wsJid, items in
                items
                    .filter { $0.isDelegated && ($0.isOpen || $0.stage == "failed") }
                    .map { (wsJid: wsJid, item: $0) }
            }
            .sorted { lhs, rhs in
                if lhs.item.isOpen != rhs.item.isOpen { return lhs.item.isOpen }
                return (lhs.item.updatedAt ?? "") > (rhs.item.updatedAt ?? "")
            }
            .prefix(6)
            .map { $0 }

        for entry in eligibleDelegations {
            let wsJid = entry.wsJid
            let item = entry.item
            let wsName = workspaceNameByJid[wsJid] ?? wsJid
            let targetSessionId = item.agentId ?? item.originAgentId ?? item.id
            let activityKey = "workitem:\(item.id)"
            let needsAnswer = item.stage == "answer" || item.stage == "approval" || item.stage == "blocked"
            let failed = item.stage == "failed"
            sessions.append(
                HCActivitySession(
                    key: activityKey,
                    runID: loginGeneration.uuidString + ":wi:" + item.id,
                    workspace: wsName,
                    session: item.title,
                    tool: item.stageLabel,
                    needsAnswer: needsAnswer,
                    running: item.isOpen,
                    failed: failed,
                    url: HCSystemRoute.session(workspace: wsJid, id: targetSessionId).url,
                    startedAt: HCMultiTaskDelegationPolicy.parseISO8601(item.updatedAt)
                )
            )
        }
        return sessions.sorted { $0.key < $1.key }
    }
}
