import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// Named result struct for bounded-concurrency workspace session warm-up.
/// Avoids returning a `(String, Result<...>)` tuple across `do`/`catch` inside `TaskGroup.addTask`,
/// which triggers the Swift 6.3–6.4 `-O` LLVM DSE coroutine miscompile (`swiftlang/swift#93208`).
private struct WorkspaceSessionsFetchResult: Sendable {
    let workspaceJid: String
    let sessions: [SessionInfo]?
    let errorMessage: String?
}

@MainActor
extension AppStore {
    // MARK: - Workspaces & Chat

    @inline(never)
    nonisolated private static func fetchWorkspaceSessionsResult(
        client: HappyClawAPIClient,
        workspaceJid: String
    ) async -> WorkspaceSessionsFetchResult {
        let sessions: [SessionInfo]?
        let errorMessage: String?
        do {
            sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            errorMessage = nil
        } catch {
            sessions = nil
            errorMessage = error.localizedDescription
        }
        return WorkspaceSessionsFetchResult(
            workspaceJid: workspaceJid,
            sessions: sessions,
            errorMessage: errorMessage
        )
    }

    public func refreshWorkspaces() async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "workspaces", ttl: 5, force: true) {
            let busyRequest = self.beginBusy(\.isLoadingSessions)
            defer { self.endBusy(\.isLoadingSessions, request: busyRequest, generation: generation) }

            do {
                let (list, bundledSessions) = try await client.fetchWorkspacesWithSessions(includeSessions: true)
                guard self.isCurrentGeneration(generation) else { return false }
                self.workspaces = list
                HCStateCache.saveIfChanged("workspaces", value: list, in: self.stateCacheDirectory)

                let savedWs = self.userDefaults.string(forKey: self.scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
                let priorityJid = self.selectedWorkspaceJid
                    ?? (savedWs.flatMap { id in list.contains(where: { $0.jid == id }) ? id : nil })
                    ?? list.first?.jid
                if let priorityJid, self.expandedWorkspaces.isEmpty {
                    self.expandedWorkspaces.insert(priorityJid)
                    self.userDefaults.set(Array(self.expandedWorkspaces), forKey: self.scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
                }

                // Fast path: server returned `sessions_by_group` in the same round trip (1 RTT total).
                var firstError: String?
                if let bundledSessions {
                    var pinsMutated = false
                    for (jid, sessions) in bundledSessions {
                        self.sessionsByWorkspace[jid] = sessions
                        if self.reconcileServerSessionPins(workspaceJid: jid, sessions: sessions, pushCloud: false) {
                            pinsMutated = true
                        }
                    }
                    if pinsMutated {
                        self.pushCloudSnapshotIfEnabled()
                    }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                } else if let priorityJid {
                    // Fallback for older servers: fetch priority workspace first so chat paints immediately.
                    do {
                        let prioritySessions = try await client.fetchSessions(workspaceJid: priorityJid)
                        guard self.isCurrentGeneration(generation) else { return false }
                        self.sessionsByWorkspace[priorityJid] = prioritySessions
                        self.reconcileServerSessionPins(workspaceJid: priorityJid, sessions: prioritySessions)
                        HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                    } catch {
                        guard self.isCurrentGeneration(generation) else { return false }
                        firstError = error.localizedDescription
                    }
                }

                // Select & hydrate the active conversation immediately without waiting for other workspaces.
                // Important: even when `selectedWorkspaceJid` was restored from SWR disk cache, we MUST
                // refresh the active session so its messages, model selection, and follow-ups stay live.
                if self.selectedWorkspaceJid == nil {
                    let savedSession = self.userDefaults.string(forKey: self.scopedDefaultsKey(Self.lastSessionDefaultsKey))
                    if let savedWs,
                       list.contains(where: { $0.jid == savedWs }),
                       let savedSession,
                       self.sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSession }) == true {
                        await self.selectSession(workspaceJid: savedWs, sessionId: savedSession)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else if let targetWs = priorityJid ?? list.first?.jid {
                        self.selectedWorkspaceJid = targetWs
                        if let firstSession = self.sessionsByWorkspace[targetWs]?.first {
                            await self.selectSession(workspaceJid: targetWs, sessionId: firstSession.id)
                            guard self.isCurrentGeneration(generation) else { return false }
                        }
                    }
                } else if let activeWs = self.selectedWorkspaceJid {
                    let resolvedWs = list.contains(where: { $0.jid == activeWs }) ? activeWs : (list.first?.jid ?? activeWs)
                    self.selectedWorkspaceJid = resolvedWs
                    if let activeSid = self.selectedSessionId,
                       self.sessionsByWorkspace[resolvedWs]?.contains(where: { $0.id == activeSid }) == true {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: activeSid)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else if let firstSession = self.sessionsByWorkspace[resolvedWs]?.first {
                        await self.selectSession(workspaceJid: resolvedWs, sessionId: firstSession.id)
                        guard self.isCurrentGeneration(generation) else { return false }
                    } else {
                        self.selectedSessionId = nil
                        await self.loadActiveModelSelection(force: false)
                        guard self.isCurrentGeneration(generation) else { return false }
                    }
                }

                // Step B (only when server did not bundle sessions): warm up remaining workspaces with bounded concurrency.
                let remainingJids = bundledSessions == nil ? list.map(\.jid).filter { $0 != priorityJid } : []
                if !remainingJids.isEmpty {
                    let maxConcurrent = 3
                    var nextIndex = 0
                    await withTaskGroup(of: WorkspaceSessionsFetchResult.self) { group in
                        guard self.isCurrentGeneration(generation) else { return }
                        while nextIndex < min(maxConcurrent, remainingJids.count) {
                            let jid = remainingJids[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                await Self.fetchWorkspaceSessionsResult(client: client, workspaceJid: jid)
                            }
                        }
                        for await result in group {
                            guard self.isCurrentGeneration(generation) else { group.cancelAll(); break }
                            if let sessions = result.sessions {
                                self.sessionsByWorkspace[result.workspaceJid] = sessions
                                self.reconcileServerSessionPins(workspaceJid: result.workspaceJid, sessions: sessions, pushCloud: false)
                            } else if let errorMessage = result.errorMessage, firstError == nil {
                                firstError = errorMessage
                            }
                            if nextIndex < remainingJids.count {
                                let nextJid = remainingJids[nextIndex]
                                nextIndex += 1
                                group.addTask {
                                    await Self.fetchWorkspaceSessionsResult(client: client, workspaceJid: nextJid)
                                }
                            }
                        }
                    }
                    guard self.isCurrentGeneration(generation) else { return false }
                    HCStateCache.saveIfChanged("sessions_by_workspace", value: self.sessionsByWorkspace, in: self.stateCacheDirectory)
                }

                if self.sessionsByWorkspace.values.allSatisfy(\.isEmpty), let firstError {
                    self.chatError = "加载会话列表失败：\(firstError)"
                }

                if let apnsHex = APNsPushCenter.shared.deviceTokenHex {
                    await self.syncAPNsTokenToServer(apnsHex)
                    guard self.isCurrentGeneration(generation) else { return false }
                }
                return true
            } catch {
                guard self.isCurrentGeneration(generation) else { return false }
                self.chatError = error.localizedDescription
                return false
            }
        }
    }

    @discardableResult
    public func createWorkspace(
        name: String,
        folder: String = "",
        executionMode: String = "container",
        agentProfileId: String? = nil,
        customCwd: String? = nil,
        workMode: String = "single",
        additionalMounts: [HostMount] = []
    ) async -> Bool {
        let generation = loginGeneration
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCwd = customCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = (executionMode == "host" && trimmedCwd?.isEmpty == false) ? trimmedCwd : nil
        let effectiveWorkMode = (workMode == "multi") ? "multi" : "single"
        guard !trimmedName.isEmpty else { return false }

        if isDemoMode {
            let effectiveFolder = trimmedFolder.isEmpty
                ? trimmedName.lowercased().replacingOccurrences(of: " ", with: "-")
                : trimmedFolder
            let ws = WorkspaceGroup(
                jid: "web:\(UUID().uuidString.prefix(8).lowercased())",
                name: trimmedName,
                folder: effectiveFolder,
                interactionMode: "assistant",
                workMode: effectiveWorkMode,
                kind: "workspace",
                isHome: false,
                isMyHome: false,
                executionMode: executionMode,
                agentProfileName: agentProfiles.first { $0.id == agentProfileId }?.name ?? "HappyClaw",
                agentProfileAvatarEmoji: "✦",
                lastMessageTime: ISO8601DateFormatter().string(from: Date()),
                customCwd: effectiveCwd
            )
            workspaces.append(ws)
            expandedWorkspaces.insert(ws.jid)
            await createSession(in: ws.jid)
            guard self.isCurrentGeneration(generation) else { return false }
            showToast("已创建工作区「\(trimmedName)」")
            return true
        }

        guard let client = apiClient else { chatError = "尚未连接服务器"; return false }
        do {
            let created = try await client.createWorkspace(
                name: trimmedName,
                folder: trimmedFolder.isEmpty ? nil : trimmedFolder,
                executionMode: executionMode,
                agentProfileId: agentProfileId,
                customCwd: effectiveCwd,
                workMode: effectiveWorkMode,
                additionalMounts: additionalMounts
            )
            guard self.isCurrentGeneration(generation) else { return false }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return false }
            expandedWorkspaces.insert(created.jid)
            showToast("已创建工作区「\(created.name)」")
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            chatError = error.localizedDescription
            return false
        }
    }

    public func updateWorkspaceWorkMode(jid: String, workMode: String) async {
        let normalized = (workMode == "multi") ? "multi" : "single"
        if isDemoMode {
            workspaces = workspaces.map { ws in
                guard ws.jid == jid else { return ws }
                return WorkspaceGroup(
                    jid: ws.jid,
                    name: ws.name,
                    folder: ws.folder,
                    addedAt: ws.addedAt,
                    interactionMode: ws.interactionMode,
                    workMode: normalized,
                    kind: ws.kind,
                    isHome: ws.isHome,
                    isMyHome: ws.isMyHome,
                    executionMode: ws.executionMode,
                    agentProfileName: ws.agentProfileName,
                    agentProfileAvatarEmoji: ws.agentProfileAvatarEmoji,
                    pinnedAt: ws.pinnedAt,
                    lastMessageTime: ws.lastMessageTime,
                    readOnly: ws.readOnly,
                    customCwd: ws.customCwd,
                    canModify: ws.canModify,
                    isOwner: ws.isOwner,
                    ownerId: ws.ownerId
                )
            }
            showToast(normalized == "multi" ? "已切换为多任务模式" : "已切换为单任务模式")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.updateWorkspace(jid: jid, name: nil, workMode: normalized)
            await refreshWorkspaces()
            showToast(normalized == "multi" ? "已切换为多任务模式" : "已切换为单任务模式")
        } catch {
            chatError = error.localizedDescription
        }
    }

    /// Inserts a canonical HappyClaw `@"relative/path"` file mention into the active composer draft.
    public func insertFilePathMention(_ relativePath: String) {
        let cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let token = "@\"\(cleaned)\" "
        if composerText.isEmpty || composerText.hasSuffix(" ") || composerText.hasSuffix("\n") {
            composerText.append(token)
        } else {
            composerText.append(" \(token)")
        }
    }

    public func renameWorkspace(jid: String, name: String) async {
        let generation = loginGeneration
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            if let idx = workspaces.firstIndex(where: { $0.jid == jid }) {
                let old = workspaces[idx]
                workspaces[idx] = WorkspaceGroup(
                    jid: old.jid,
                    name: trimmed,
                    folder: old.folder,
                    addedAt: old.addedAt,
                    interactionMode: old.interactionMode,
                    workMode: old.workMode,
                    kind: old.kind,
                    isHome: old.isHome,
                    isMyHome: old.isMyHome,
                    executionMode: old.executionMode,
                    agentProfileName: old.agentProfileName,
                    agentProfileAvatarEmoji: old.agentProfileAvatarEmoji,
                    pinnedAt: old.pinnedAt,
                    lastMessageTime: old.lastMessageTime,
                    readOnly: old.readOnly
                )
            }
            showToast("已重命名工作区")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.renameWorkspace(jid: jid, name: trimmed)
            guard self.isCurrentGeneration(generation) else { return }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已重命名工作区")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    public func togglePinWorkspace(_ workspace: WorkspaceGroup) async {
        let generation = loginGeneration
        guard workspace.isHome != true && workspace.isMyHome != true else {
            showToast("主工作区默认固定在顶部")
            return
        }
        HCHaptics.medium()
        let targetPinned = !workspace.isPinned
        let previous = workspaces
        let optimisticTimestamp = targetPinned ? ISO8601DateFormatter().string(from: Date()) : nil
        workspaces = Self.sortWorkspaces(
            workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(optimisticTimestamp) : $0 }
        )
        if !isDemoMode {
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
        }
        if isDemoMode {
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
            return
        }
        guard let client = apiClient else { return }
        do {
            let serverPinnedAt = try await client.setWorkspacePinned(workspaceJid: workspace.jid, pinned: targetPinned)
            guard self.isCurrentGeneration(generation) else { return }
            workspaces = Self.sortWorkspaces(
                workspaces.map { $0.jid == workspace.jid ? $0.withPinnedAt(serverPinnedAt) : $0 }
            )
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶工作区「\(workspace.name)」" : "已取消置顶「\(workspace.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            workspaces = previous
            HCStateCache.saveIfChanged("workspaces", value: workspaces, in: stateCacheDirectory)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public func togglePinSession(workspaceJid: String, session: SessionInfo) async {
        let generation = loginGeneration
        HCHaptics.medium()
        let targetPinned = !session.isPinned
        let previous = sessionsByWorkspace[workspaceJid] ?? []
        let pinKey = "\(workspaceJid)#agent:\(session.id)"
        let optimisticUpdatedAt = max(
            Date().timeIntervalSince1970,
            (pinnedSessionsByKey[pinKey]?.updatedAt ?? 0) + 0.001
        )
        let optimisticTimestamp = targetPinned ? ISO8601DateFormatter().string(from: Date()) : nil
        let updated = previous.map { $0.id == session.id ? $0.withPinnedAt(optimisticTimestamp) : $0 }
        sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(updated)
        pinnedSessionsByKey[pinKey] = SyncedSessionPin(
            pinned: targetPinned,
            pinnedAt: optimisticTimestamp,
            updatedAt: optimisticUpdatedAt
        )
        saveLocalPinnedSessions()
        if !isDemoMode {
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
        }
        if isDemoMode {
            pushCloudSnapshotIfEnabled()
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
            return
        }
        do {
            guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
            let serverPinnedAt = try await client.setSessionPinned(
                workspaceJid: workspaceJid,
                sessionId: session.id,
                pinned: targetPinned
            )
            guard isCurrentGeneration(generation), pinnedSessionsByKey[pinKey]?.updatedAt == optimisticUpdatedAt else { return }
            let synced = (sessionsByWorkspace[workspaceJid] ?? []).map {
                $0.id == session.id ? $0.withPinnedAt(serverPinnedAt) : $0
            }
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(synced)
            let confirmedTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                pinned: targetPinned,
                pinnedAt: serverPinnedAt,
                updatedAt: confirmedTs
            )
            saveLocalPinnedSessions()
            pushCloudSnapshotIfEnabled()
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
            showToast(targetPinned ? "已置顶会话「\(session.name)」" : "已取消置顶「\(session.name)」")
        } catch {
            guard isCurrentGeneration(generation), pinnedSessionsByKey[pinKey]?.updatedAt == optimisticUpdatedAt else { return }
            sessionsByWorkspace[workspaceJid] = previous
            // Stamp a strictly newer rollback record (never an older timestamp) and push to KVS
            // so LWW merge cannot resurrect the failed optimistic pin.
            let rollbackTs = max(Date().timeIntervalSince1970, optimisticUpdatedAt + 0.001)
            pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                pinned: session.isPinned,
                pinnedAt: session.pinnedAt,
                updatedAt: rollbackTs
            )
            saveLocalPinnedSessions()
            pushCloudSnapshotIfEnabled()
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
            chatError = error.localizedDescription
            showToast("置顶失败：\(error.localizedDescription)")
        }
    }

    public static func sortWorkspaces(_ items: [WorkspaceGroup]) -> [WorkspaceGroup] {
        items.sorted { lhs, rhs in
            if (lhs.isMyHome == true) != (rhs.isMyHome == true) {
                return lhs.isMyHome == true
            }
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned
            }
            if lhs.isPinned && rhs.isPinned {
                let lp = lhs.pinnedAt ?? ""
                let rp = rhs.pinnedAt ?? ""
                if lp != rp { return lp > rp }
            }
            return (lhs.lastMessageTime ?? "") > (rhs.lastMessageTime ?? "")
        }
    }

    public func deleteWorkspace(jid: String) async {
        let generation = loginGeneration
        if let target = workspaces.first(where: { $0.jid == jid }),
           target.isMyHome == true || target.isHome == true {
            chatError = "主工作区不可删除"
            return
        }
        if isDemoMode {
            workspaces.removeAll { $0.jid == jid }
            sessionsByWorkspace.removeValue(forKey: jid)
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = workspaces.first?.jid
                selectedSessionId = selectedWorkspaceJid.flatMap { sessionsByWorkspace[$0]?.first?.id }
            }
            showToast("已删除工作区")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.deleteWorkspace(jid: jid)
            guard self.isCurrentGeneration(generation) else { return }
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            await refreshWorkspaces()
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已删除工作区")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func renameSession(workspaceJid: String, sessionId: String, name: String) async {
        let generation = loginGeneration
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            if var list = sessionsByWorkspace[workspaceJid],
               let idx = list.firstIndex(where: { $0.id == sessionId }) {
                let old = list[idx]
                list[idx] = SessionInfo(
                    id: old.id,
                    name: trimmed,
                    kind: old.kind,
                    status: old.status,
                    createdAt: old.createdAt,
                    lastActiveAt: old.lastActiveAt,
                    pinnedAt: old.pinnedAt,
                    lastMessagePreview: old.lastMessagePreview,
                    sourceKind: old.sourceKind
                )
                sessionsByWorkspace[workspaceJid] = list
            }
            showToast("已重命名会话")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.renameSession(workspaceJid: workspaceJid, sessionId: sessionId, name: trimmed)
            guard self.isCurrentGeneration(generation) else { return }
            await refreshSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已重命名会话")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func refreshSessions(workspaceJid: String) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            sessionsByWorkspace[workspaceJid] = sessions
            reconcileServerSessionPins(workspaceJid: workspaceJid, sessions: sessions)
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    public func selectSession(workspaceJid: String, sessionId: String, switchToChat: Bool = false) async {
        voiceDictation.cancel()
        let generation = loginGeneration
        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        userDefaults.set(Array(expandedWorkspaces), forKey: scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
        if !isDemoMode {
            userDefaults.set(workspaceJid, forKey: scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
            userDefaults.set(sessionId, forKey: scopedDefaultsKey(Self.lastSessionDefaultsKey))
        }
        chatError = nil
        composerFollowUpMode = .queue
        if switchToChat {
            openChatDetail()
        }

        // Restore per-session saved composer draft (local UserDefaults + iCloud KVS merged)
        // and launch non-blocking off-MainActor SWR disk hydration concurrently with network I/O
        // so switching sessions never serializes the network request behind disk queue backlog.
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        isSwitchingSessionDraft = true
        composerText = draftsBySessionKey[draftKey(key)]?.text ?? ""
        composerAttachments = attachmentsBySessionKey[key] ?? []
        isSending = sendingSessionKeys.contains(key)
        isSwitchingSessionDraft = false
        scheduleHydrateCachedMessages(for: key)
        if activeSessionKey == key {
            requestScrollToBottom()
        }

        guard !isDemoMode, let client = apiClient else { return }
        guard !loadingMessageKeys.contains(key) else { return }
        loadingMessageKeys.insert(key)
        defer { if loginGeneration == generation { loadingMessageKeys.remove(key) } }

        // Fast path: 1-RTT session hydration endpoint (`GET /api/groups/:jid/sessions/:id/hydrate`)
        // collapses messages + modelSelection + followUps + contextUsage into a single round trip.
        // Files and workspace memory are intentionally lazy-loaded when their views open (Inspector,
        // `@` autocomplete, Memory tab) so switching sessions stays strictly on the chat critical path.
        let modelRequestGen = modelSelectionRequestGenBySessionKey[key] ?? 0
        var hydratedViaSingleRTT = false
        let skipHydrate = await client.isSessionHydrationUnsupported(workspaceJid: workspaceJid)
        guard self.isCurrentGeneration(generation) else { return }
        if !skipHydrate {
            do {
                let hydrated = try await client.fetchSessionHydration(
                    workspaceJid: workspaceJid,
                    sessionId: sessionId
                )
                guard self.isCurrentGeneration(generation) else { return }
                hydratedViaSingleRTT = true
                let existing = messagesBySessionKey[key] ?? []
                let merged = reconcileLatestMessagesPage(
                    fresh: hydrated.messages,
                    hasMore: hydrated.hasMore,
                    for: key
                )
                if followUpsBySessionKey[key] != hydrated.followUps {
                    followUpsBySessionKey[key] = hydrated.followUps
                }
                syncFollowUpContentIntoMessages(chatJid: key, items: hydrated.followUps)
                if let usage = hydrated.contextUsage {
                    contextUsageBySessionKey[key] = usage
                }
                if let selection = hydrated.modelSelection,
                   (modelSelectionRequestGenBySessionKey[key] ?? 0) == modelRequestGen,
                   sharedData.modelSelectionRollbackBySessionKey[key] == nil {
                    applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
                    modelSelectionError = nil
                }
                if activeSessionKey == key && (existing.isEmpty || merged.last?.id != existing.last?.id) {
                    requestScrollToBottom()
                }
            } catch HappyClawAPIError.serverError(status: 404, _, _) {
                guard self.isCurrentGeneration(generation) else { return }
                // Older server without `/hydrate`: remembered by APIClient, fall back cleanly below.
            } catch {
                guard self.isCurrentGeneration(generation) else { return }
                // Non-404 transient failure: still attempt fallback endpoints before surfacing chatError.
            }
        }

        if !hydratedViaSingleRTT {
            let selectionFetchTask = Task { [weak self] in
                guard let self, self.isCurrentGeneration(generation), self.activeSessionKey == key else { return }
                await self.loadActiveModelSelection(force: true)
                guard self.isCurrentGeneration(generation) else { return }
            }
            async let pageTask = client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
            async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
            async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)

            do {
                let page = try await pageTask
                guard self.isCurrentGeneration(generation) else { return }
                let existing = messagesBySessionKey[key] ?? []
                let merged = reconcileLatestMessagesPage(
                    fresh: page.messages,
                    hasMore: page.hasMore,
                    for: key
                )
                if activeSessionKey == key && (existing.isEmpty || merged.last?.id != existing.last?.id) {
                    requestScrollToBottom()
                }
            } catch {
                guard self.isCurrentGeneration(generation) else { return }
                if activeSessionKey == key { chatError = error.localizedDescription }
            }
            if let followUps = await followUpsTask {
                guard self.isCurrentGeneration(generation) else { return }
                followUpsBySessionKey[key] = followUps
                syncFollowUpContentIntoMessages(chatJid: key, items: followUps)
            }
            if let usage = await ctxTask {
                guard self.isCurrentGeneration(generation) else { return }
                contextUsageBySessionKey[key] = usage
            }
            await selectionFetchTask.value
            guard self.isCurrentGeneration(generation) else { return }
        }

        if activeSessionKey == key {
            scheduleTurnTracePrefetch(for: key, generation: generation)
        }
    }

    /// Explicitly load or retry model connections & selection for the active session/workspace.
    /// Surfaces real errors instead of silently showing "暂无可用模型连接".
    public func loadActiveModelSelection(force: Bool = false) async {
        let generation = loginGeneration
        guard !isDemoMode else { return }
        guard let client = apiClient else {
            modelSelectionError = "尚未连接到服务器"
            return
        }
        guard let wsJid = selectedWorkspaceJid ?? workspaces.first?.jid else {
            modelSelectionError = "请先选择工作区"
            return
        }
        let sid = selectedSessionId
        let key = sid.map { SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: $0) }
        if !force,
           let key,
           let existing = modelSelectionBySessionKey[key],
           !existing.connections.isEmpty {
            return
        }
        let busyRequest = beginBusy(\.isLoadingModelSelection)
        modelSelectionError = nil
        defer { endBusy(\.isLoadingModelSelection, request: busyRequest, generation: generation) }
        do {
            if let sid, let key {
                let reqGen = modelSelectionRequestGenBySessionKey[key] ?? 0
                let selection = try await client.fetchModelSelection(workspaceJid: wsJid, sessionId: sid)
                guard isCurrentGeneration(generation), (modelSelectionRequestGenBySessionKey[key] ?? 0) == reqGen,
                      sharedData.modelSelectionRollbackBySessionKey[key] == nil else { return }
                applyModelSelectionState(selection, workspaceJid: wsJid, sessionKey: key)
            } else {
                let options = try await client.fetchModelOptions(workspaceJid: wsJid)
                guard self.isCurrentGeneration(generation) else { return }
                modelOptionsByWorkspace[wsJid] = options
            }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            // Fall back to workspace-level model-options if session-level query failed (e.g. session not ready yet).
            if let fallbackOptions = try? await client.fetchModelOptions(workspaceJid: wsJid),
               !fallbackOptions.isEmpty {
                guard self.isCurrentGeneration(generation) else { return }
                modelOptionsByWorkspace[wsJid] = fallbackOptions
                modelSelectionError = nil
            } else {
                guard isCurrentGeneration(generation) else { return }
                modelSelectionError = error.localizedDescription
            }
        }
    }

    public func loadOlderMessages() async {
        let generation = loginGeneration
        guard !isDemoMode,
              !isLoadingOlderMessages,
              let client = apiClient,
              let wsJid = selectedWorkspaceJid,
              let sid = selectedSessionId,
              let key = activeSessionKey,
              hasMoreMessagesBySessionKey[key] == true,
              let oldest = messagesBySessionKey[key]?.first
        else { return }

        let busyRequest = beginBusy(\.isLoadingOlderMessages)
        defer { endBusy(\.isLoadingOlderMessages, request: busyRequest, generation: generation) }

        do {
            let page = try await client.fetchMessagesPage(
                workspaceJid: wsJid,
                sessionId: sid,
                limit: 50,
                before: oldest.timestamp
            )
            guard self.isCurrentGeneration(generation) else { return }
            let existing = messagesBySessionKey[key] ?? []
            let existingIds = Set(existing.map(\.id))
            let older = page.messages.filter { !existingIds.contains($0.id) }
            messagesBySessionKey[key] = older + existing
            hasMoreMessagesBySessionKey[key] = page.hasMore && !older.isEmpty
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func createSession(in workspaceJid: String, name: String? = nil, model: ModelOptionItem? = nil, worktree: Bool = false) async -> SessionInfo? {
        let generation = loginGeneration
        guard !isCreatingSession else { return nil }
        let busyRequest = beginBusy(\.isCreatingSession)
        chatError = nil
        defer { endBusy(\.isCreatingSession, request: busyRequest, generation: generation) }

        if isDemoMode {
            let id = "demo-\(UUID().uuidString.prefix(6).lowercased())"
            let now = ISO8601DateFormatter().string(from: Date())
            let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newSession = SessionInfo(
                id: id,
                name: (trimmedName?.isEmpty == false) ? trimmedName! : "新会话",
                status: "idle",
                createdAt: now,
                lastActiveAt: now,
                lastMessagePreview: nil
            )
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.insert(newSession, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: id)
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            reducerBySessionKey[key] = StreamTurnReducer()
            modelSelectionBySessionKey[key] = HappyClawFixtures.demoModelSelectionState
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = id
            isSwitchingSessionDraft = true
            composerText = ""
            isSwitchingSessionDraft = false
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedTab = .chat
            openChatDetail()
            requestScrollToBottom()
            showToast("已新建会话")
            return newSession
        }

        guard let client = apiClient else { chatError = "尚未连接服务器"; return nil }
        do {
            let session = try await client.createSession(workspaceJid: workspaceJid, name: name, model: model, worktree: worktree)
            guard self.isCurrentGeneration(generation) else { return nil }
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.removeAll { $0.id == session.id }
            list.insert(session, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)

            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
            markAuthoritativeMessageReconcile(for: key)
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            reducerBySessionKey[key] = StreamTurnReducer()
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = session.id
            isSwitchingSessionDraft = true
            composerText = ""
            isSwitchingSessionDraft = false
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedTab = .chat
            openChatDetail()
            requestScrollToBottom()

            // Hydrate session metadata & model selection in parallel without flashing stale messages.
            async let sessionsTask: Void = refreshSessions(workspaceJid: workspaceJid)
            let modelRequestGen = modelSelectionRequestGenBySessionKey[key] ?? 0
            async let selectionTask = try? client.fetchModelSelection(workspaceJid: workspaceJid, sessionId: session.id)
            let filesRequest = UUID()
            sharedData.fileRequestsByWorkspace[workspaceJid] = filesRequest
            async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: session.id)
            _ = await sessionsTask
            guard self.isCurrentGeneration(generation) else { return nil }
            if let selection = await selectionTask, (modelSelectionRequestGenBySessionKey[key] ?? 0) == modelRequestGen,
               sharedData.modelSelectionRollbackBySessionKey[key] == nil {
                guard self.isCurrentGeneration(generation) else { return nil }
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
            }
            if let files = await filesTask {
                guard self.isCurrentGeneration(generation) else { return nil }
                if sharedData.fileRequestsByWorkspace[workspaceJid] == filesRequest {
                    filesByWorkspace[workspaceJid] = files
                }
            }
            showToast("已新建会话")
            return session
        } catch {
            guard self.isCurrentGeneration(generation) else { return nil }
            chatError = error.localizedDescription
            return nil
        }
    }

    public func deleteSession(workspaceJid: String, sessionId: String) async {
        let generation = loginGeneration
        if isDemoMode {
            sessionsByWorkspace[workspaceJid]?.removeAll { $0.id == sessionId }
            if selectedSessionId == sessionId {
                selectedSessionId = sessionsByWorkspace[workspaceJid]?.first?.id
            }
            showToast("已删除会话")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.deleteSession(workspaceJid: workspaceJid, sessionId: sessionId)
            guard self.isCurrentGeneration(generation) else { return }
            let deletedKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
            markAuthoritativeMessageReconcile(for: deletedKey)
            messagesBySessionKey.removeValue(forKey: deletedKey)
            cachePlaceholderIdsBySessionKey.removeValue(forKey: deletedKey)
            serverConfirmedSessions.insert(deletedKey)
            evictCachedMessages(for: deletedKey)
            await refreshSessions(workspaceJid: workspaceJid)
            guard self.isCurrentGeneration(generation) else { return }
            if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                if let next = sessionsByWorkspace[workspaceJid]?.first {
                    await selectSession(workspaceJid: workspaceJid, sessionId: next.id)
                    guard self.isCurrentGeneration(generation) else { return }
                } else {
                    selectedSessionId = nil
                }
            }
            showToast("已删除会话")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func selectModel(_ option: ModelOptionItem, effort: String? = nil) async -> Bool {
        let wasUpdating = isUpdatingModelSelection
        let busyRequest = beginBusy(\.isUpdatingModelSelection)
        modelUpdateError = nil
        let generation = loginGeneration
        defer { endBusy(\.isUpdatingModelSelection, request: busyRequest, generation: generation) }
        guard option.usable else {
            modelUpdateError = option.needsReauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            return false
        }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return false }
        let previousEffort = effort ?? activeModelSelection?.effectiveEffort ?? activeModelSummary.effort
        let chosenEffort = previousEffort.flatMap { option.efforts.contains($0) ? $0 : nil }
            ?? (option.efforts.contains(option.defaultEffort ?? "") ? option.defaultEffort : option.efforts.first)
        let effectiveName = option.isRelayPassthrough ? (option.provider ?? "中转站默认") : option.displayName
        if wasUpdating, activeModelSummary.model == option.model,
           activeModelSummary.modelConfigId == option.modelConfigId, activeModelSummary.effort == chosenEffort {
            return false
        }
        let displayedSelection = modelSelectionBySessionKey[key]
        let baseline = modelSelectionBaseline(for: key)
        let previousSelection = baseline.selection
        let previousSummary = baseline.summary

        // Monotonic per-session generation token prevents out-of-order responses or stale failures
        // from rolling back or overwriting a newer user selection during rapid switching (A -> B -> C).
        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, generation: generation) }

        // Immediate optimistic update (0ms UI latency, eliminates frame drops while waiting for HTTP round-trip).
        modelSummaryBySessionKey[key] = SessionModelSummary(
            modelConfigId: option.modelConfigId,
            connectionName: option.provider,
            model: option.model.isEmpty ? effectiveName : option.model,
            effort: chosenEffort,
            isCustomSelection: true
        )
        if let base = displayedSelection ?? (isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil) {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: option.modelConfigId,
                selectedModel: option.model,
                selectedEffort: chosenEffort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        if isDemoMode {
            showToast("已切换至 \(effectiveName)")
            return true
        }
        guard let client = apiClient else {
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = "尚未连接服务器"
            return false
        }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: option.modelConfigId,
                model: option.model,
                effort: chosenEffort
            )
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已切换至 \(effectiveName)")
            return true
        } catch {
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = error.localizedDescription
            chatError = error.localizedDescription
            showToast("模型设置失败：\(error.localizedDescription)")
            return false
        }
    }

    public func applyEffortTarget(
        _ target: SessionModelSelectionState.EffortSwitchTarget,
        in selection: SessionModelSelectionState
    ) async {
        if let siblingModel = target.targetModel,
           let option = selection.options.first(where: {
               $0.model == siblingModel && $0.modelConfigId == target.modelConfigId
           }) {
            await selectModel(option, effort: target.passEffort ? target.effort : nil)
        } else {
            await selectEffort(target.effort)
        }
    }

    @discardableResult
    public func selectEffort(_ effort: String) async -> Bool {
        let busyRequest = beginBusy(\.isUpdatingModelSelection)
        modelUpdateError = nil
        let generation = loginGeneration
        defer { endBusy(\.isUpdatingModelSelection, request: busyRequest, generation: generation) }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return false }
        let current = activeModelSelection
        if current?.effectiveEffort == effort { return true }

        let targetConfigId = current?.isCustomSelection == true
            ? current?.selectedModelConfigId
            : current?.defaultModelConfigId
        let targetModel = current?.isCustomSelection == true
            ? current?.selectedModel
            : current?.defaultModel

        let displayedSummary = modelSummaryBySessionKey[key]
        let baseline = modelSelectionBaseline(for: key)
        let previousSelection = baseline.selection
        let previousSummary = baseline.summary

        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, generation: generation) }

        // Immediate optimistic update so switching reasoning effort responds on the very next frame (120fps)
        // without blocking on server round-trip or triggering unnecessary layout passes.
        if let base = current ?? (isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil) {
            modelSelectionBySessionKey[key] = SessionModelSelectionState(
                selectedModelConfigId: targetConfigId,
                selectedModel: targetModel,
                selectedEffort: effort,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
        }
        if let existing = displayedSummary {
            modelSummaryBySessionKey[key] = SessionModelSummary(
                modelConfigId: existing.modelConfigId,
                connectionName: existing.connectionName,
                model: existing.model,
                effort: effort,
                isCustomSelection: targetConfigId != nil
            )
        }

        if isDemoMode {
            showToast("推理强度已切换为 \(effort)")
            return true
        }

        guard let client = apiClient else {
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = "尚未连接服务器"
            return false
        }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: targetConfigId,
                model: targetModel,
                effort: effort
            )
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("推理强度已切换为 \(effort)")
            return true
        } catch {
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = previousSelection
            modelSummaryBySessionKey[key] = previousSummary
            modelUpdateError = error.localizedDescription
            chatError = error.localizedDescription
            showToast("切换推理强度失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func resetModelToDefault() async -> Bool {
        let busyRequest = beginBusy(\.isUpdatingModelSelection)
        modelUpdateError = nil
        let generation = loginGeneration
        defer { endBusy(\.isUpdatingModelSelection, request: busyRequest, generation: generation) }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return false }
        let baseline = modelSelectionBaseline(for: key)
        let reqGen = (modelSelectionRequestGenBySessionKey[key] ?? 0) + 1
        modelSelectionRequestGenBySessionKey[key] = reqGen
        defer { finishModelSelectionMutation(sessionKey: key, request: reqGen, generation: generation) }
        if isDemoMode {
            let base = modelSelectionBySessionKey[key] ?? HappyClawFixtures.demoModelSelectionState
            let reset = SessionModelSelectionState(
                selectedModelConfigId: nil,
                selectedModel: nil,
                selectedEffort: nil,
                defaultSource: base.defaultSource,
                defaultModelConfigId: base.defaultModelConfigId,
                defaultModel: base.defaultModel,
                defaultEffort: base.defaultEffort,
                defaultConnectionMissing: base.defaultConnectionMissing,
                connections: base.connections,
                options: base.options
            )
            applyModelSelectionState(reset, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型，下一轮生效")
            return true
        }
        guard let client = apiClient else { modelUpdateError = "尚未连接服务器"; return false }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: nil,
                model: nil,
                effort: nil
            )
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型")
            return true
        } catch {
            guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[key] == reqGen else { return false }
            modelSelectionBySessionKey[key] = baseline.selection
            modelSummaryBySessionKey[key] = baseline.summary
            modelUpdateError = error.localizedDescription
            showToast("模型设置失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Concurrent optimistic writes share the last confirmed rollback point, rather
    /// than treating an earlier unconfirmed choice as confirmed server state.
    private func modelSelectionBaseline(for key: String) -> HCModelSelectionBaseline {
        if let baseline = sharedData.modelSelectionRollbackBySessionKey[key] { return baseline }
        let baseline = HCModelSelectionBaseline(selection: modelSelectionBySessionKey[key], summary: modelSummaryBySessionKey[key])
        sharedData.modelSelectionRollbackBySessionKey[key] = baseline
        return baseline
    }

    private func finishModelSelectionMutation(sessionKey: String, request: Int, generation: UUID) {
        guard isCurrentGeneration(generation), modelSelectionRequestGenBySessionKey[sessionKey] == request else { return }
        sharedData.modelSelectionRollbackBySessionKey[sessionKey] = nil
    }

    func applyModelSelectionState(
        _ state: SessionModelSelectionState,
        workspaceJid: String,
        sessionKey: String
    ) {
        modelSelectionBySessionKey[sessionKey] = state
        if !state.options.isEmpty {
            modelOptionsByWorkspace[workspaceJid] = state.options
        }
        let effConfigId = state.effectiveModelConfigId
        let matchedOption = state.activeOption
        let modelDisplay: String = {
            if let matchedOption, !matchedOption.isRelayPassthrough {
                return matchedOption.model
            }
            if let effModel = state.effectiveModel, !effModel.isEmpty {
                return effModel
            }
            if !state.isCustomSelection && state.defaultSource == .none && state.options.isEmpty {
                return "默认模型"
            }
            return state.triggerLabel
        }()
        modelSummaryBySessionKey[sessionKey] = SessionModelSummary(
            modelConfigId: effConfigId ?? matchedOption?.modelConfigId,
            connectionName: state.activeConnection?.name ?? matchedOption?.provider ?? state.defaultSource.displayLabel,
            model: modelDisplay,
            effort: state.effectiveEffort,
            isCustomSelection: state.isCustomSelection
        )
    }

    public func addComposerAttachment(_ attachment: OutgoingImageAttachment) {
        guard composerAttachments.count < 10 else {
            showToast("单条消息最多附加 10 张图片")
            return
        }
        composerAttachments.append(attachment)
    }

    /// Photo loading can finish after navigation or an identity change.
    func addComposerAttachment(_ attachment: OutgoingImageAttachment, to sessionKey: String?, generation: UUID) {
        guard isCurrentGeneration(generation) else { return }
        if activeSessionKey == sessionKey {
            addComposerAttachment(attachment)
        } else if let sessionKey, (attachmentsBySessionKey[sessionKey]?.count ?? 0) < 10 {
            attachmentsBySessionKey[sessionKey, default: []].append(attachment)
        }
    }

    public func removeComposerAttachment(id: String) {
        composerAttachments.removeAll { $0.id == id }
    }

    public func clearComposerAttachments() {
        composerAttachments = []
    }

    /// Fetch the full-resolution original binary image for a message attachment that was
    /// delivered as a 480px thumbnail in `GET /messages` (`hasOriginal == true`).
    public func loadOriginalAttachment(chatJid: String, messageId: String, index: Int) async -> Data? {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return nil }
        let result = try? await client.fetchOriginalAttachment(
            chatJid: chatJid,
            messageId: messageId,
            index: index
        )
        guard isCurrentGeneration(generation) else { return nil }
        return result
    }

    public func uploadFileToActiveWorkspace(
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        insertReference: Bool = false
    ) async {
        let generation = loginGeneration
        let targetSessionKey = activeSessionKey
        guard let wsJid = selectedWorkspaceJid ?? workspaces.first?.jid else {
            showToast("上传失败：请先选择工作区")
            return
        }
        if isDemoMode {
            var current = filesByWorkspace[wsJid] ?? []
            current.removeAll { $0.name == fileName }
            current.append(WorkspaceFileEntry(name: fileName, path: fileName, type: "file", size: data.count))
            filesByWorkspace[wsJid] = current
            if insertReference {
                insertFileReferenceToComposer(fileName)
            } else {
                showToast("已上传 \(fileName) 到工作区")
            }
            return
        }
        guard let client = apiClient else {
            showToast("上传失败：尚未连接到服务器")
            return
        }
        let busyRequest = beginBusy(\.isUploadingFile)
        chatError = nil
        defer { endBusy(\.isUploadingFile, request: busyRequest, generation: generation) }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: wsJid,
                fileName: fileName,
                data: data,
                mimeType: mimeType
            )
            guard self.isCurrentGeneration(generation) else { return }
            if let targetSessionKey, let sid = SessionAddress.split(targetSessionKey).1 {
                let request = UUID()
                sharedData.fileRequestsByWorkspace[wsJid] = request
                let subpath = currentFilesSubpath(for: wsJid)
                do {
                    let files = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: subpath)
                    guard isCurrentGeneration(generation) else { return }
                    if sharedData.fileRequestsByWorkspace[wsJid] == request { filesByWorkspace[wsJid] = files }
                } catch {
                    guard isCurrentGeneration(generation) else { return }
                    showToast("文件已上传，刷新列表失败：\(error.localizedDescription)")
                }
            }
            guard isCurrentGeneration(generation) else { return }
            let uploadedPath = uploaded.first?.path ?? uploaded.first?.name ?? fileName
            let uploadedName = uploaded.first?.name ?? fileName
            if insertReference, activeSessionKey == targetSessionKey {
                insertFileReferenceToComposer(uploadedPath)
            } else {
                showToast("已上传 \(uploadedName) 到工作区")
            }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
            showToast("上传失败：\(error.localizedDescription)")
        }
    }

    public func clearActiveHistory(sessionKey: String? = nil) async {
        let generation = loginGeneration
        guard let key = sessionKey ?? activeSessionKey else { return }
        let (wsJid, sessionId) = SessionAddress.split(key)
        guard let sid = sessionId else { return }
        guard !sendingSessionKeys.contains(key) else {
            showToast("请等待消息发送完成后再清空上下文")
            return
        }
        if activeSessionKey == key, composerText.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear" { composerText = "" }
        if isDemoMode {
            markAuthoritativeMessageReconcile(for: key)
            pendingOutgoing = pendingOutgoing.filter { $0.value.sessionKey != key }
            messagesBySessionKey[key] = []
            followUpsBySessionKey[key] = []
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.resetSession(workspaceJid: wsJid, sessionId: sid)
            guard self.isCurrentGeneration(generation) else { return }
            markAuthoritativeMessageReconcile(for: key)
            pendingOutgoing = pendingOutgoing.filter { $0.value.sessionKey != key }
            messagesBySessionKey[key] = []
            followUpsBySessionKey[key] = []
            cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
            serverConfirmedSessions.insert(key)
            evictCachedMessages(for: key)
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async -> Bool {
        voiceDictation.cancel()
        let generation = loginGeneration
        let rawText = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard !rawText.isEmpty || !pendingAttachments.isEmpty else { return false }
        guard !isSending else { return false }

        let quoteKey = activeSessionKey
        let quotedReply = overrideText == nil ? quoteKey.flatMap { replyingToMessageBySessionKey[$0] } : nil
        let text: String = {
            guard let quotedReply else { return rawText }
            let excerpt = quotedReply.content
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = excerpt.count > 160 ? String(excerpt.prefix(160)) + "…" : excerpt
            let author = quotedReply.isFromMe ? "助手" : "我"
            return rawText.isEmpty
                ? "> **\(author)**：\(clipped)"
                : "> **\(author)**：\(clipped)\n\n\(rawText)"
        }()

        // Resolve target workspace (fall back to the first workspace if none is explicitly selected).
        let resolvedWorkspaceJid: String
        if let currentWs = selectedWorkspaceJid {
            resolvedWorkspaceJid = currentWs
        } else if let firstWs = workspaces.first?.jid {
            selectedWorkspaceJid = firstWs
            resolvedWorkspaceJid = firstWs
        } else {
            let msg = "尚无可用工作区，请创建工作区或点击刷新"
            chatError = msg
            showToast("发送失败：\(msg)")
            return false
        }

        // Resolve target session: reuse selected session, pick existing first session,
        // or transparently create a fresh session so tapping Send never fails silently.
        let resolvedSessionId: String
        if let currentSid = selectedSessionId {
            resolvedSessionId = currentSid
        } else if let existingSid = sessionsByWorkspace[resolvedWorkspaceJid]?.first?.id {
            selectedSessionId = existingSid
            resolvedSessionId = existingSid
        } else {
            let preservedText = overrideText == nil ? composerText : nil
            let preservedAttachments = overrideText == nil ? composerAttachments : []
            guard let created = await createSession(in: resolvedWorkspaceJid) else {
                guard isCurrentGeneration(generation) else { return false }
                let reason = chatError ?? "无法自动创建新会话，请稍后重试"
                showToast("发送失败：\(reason)")
                return false
            }
            guard isCurrentGeneration(generation) else { return false }
            if let preservedText {
                isSwitchingSessionDraft = true
                composerText = preservedText
                composerAttachments = preservedAttachments
                isSwitchingSessionDraft = false
            }
            resolvedSessionId = created.id
        }

        let wsJid = resolvedWorkspaceJid
        let sid = resolvedSessionId
        let effectiveFollowUpMode: FollowUpMode = mode ?? (activeReducer.isStreaming ? composerFollowUpMode : .queue)
        if text == "/clear", pendingAttachments.isEmpty {
            contextResetTarget = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
            return false
        }
        let targetKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        guard !sendingSessionKeys.contains(targetKey) else {
            showToast("此会话正在发送消息，请稍后重试")
            return false
        }
        // Never stay sticky on `.steer` after one send — default always resets to `.queue`.
        composerFollowUpMode = .queue
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        // Question-card retries reuse the failed send's idempotency key.
        if let failed = pendingOutgoing.values.first(where: {
            $0.sessionKey == key && $0.content == text && $0.mode == effectiveFollowUpMode &&
            $0.attachments == pendingAttachments && !$0.isSending
        }) {
            return await deliverPendingMessage(failed.id)
        }
        saveLocalDrafts()
        if !isDemoMode {
            pushCloudSnapshotIfEnabled()
        }

        if isDemoMode {
            if let quoteKey, quotedReply != nil { replyingToMessageBySessionKey[quoteKey] = nil }
            if overrideText == nil { composerText = ""; composerAttachments = [] }
            requestScrollToBottom()
            await simulateDemoReply(sessionKey: key, prompt: text, attachments: pendingAttachments)
            guard self.isCurrentGeneration(generation) else { return false }
            return true
        }

        var pending = PendingOutgoingMessage(id: UUID().uuidString.lowercased(), sessionKey: key,
            content: text, attachments: pendingAttachments, mode: effectiveFollowUpMode,
            timestamp: ISO8601DateFormatter().string(from: Date()), isSending: true)
        pending.draftText = overrideText == nil ? composerText : nil
        pending.originWindow = windowID
        pending.quotedReply = quotedReply
        if let quoteKey, quotedReply != nil { replyingToMessageBySessionKey[quoteKey] = nil }
        pendingOutgoing[pending.id] = pending
        requestScrollToBottom()
        return await deliverPendingMessage(pending.id)
    }

    @discardableResult
    func deliverPendingMessage(_ id: String) async -> Bool {
        voiceDictation.cancel()
        let generation = loginGeneration
        guard var pending = pendingOutgoing[id], !sendingSessionKeys.contains(pending.sessionKey) else { return false }
        let key = pending.sessionKey
        let (wsJid, sessionId) = SessionAddress.split(key)
        guard let sid = sessionId else { return false }
        let text = pending.content
        let pendingAttachments = pending.attachments
        let effectiveFollowUpMode = pending.mode
        pending.isSending = true
        pending.error = nil
        pendingOutgoing[id] = pending
        // The pending record owns quote recovery, including retries and session/window switches.
        defer {
            if isCurrentGeneration(generation), pendingOutgoing[id] != nil, let quote = pending.quotedReply,
               let scene = sharedData.windows.compactMap(\.value).first(where: { $0.windowID == pending.originWindow }),
               scene.replyingToMessageBySessionKey[key] == nil {
                scene.replyingToMessageBySessionKey[key] = quote
            }
        }
        guard let client = apiClient else {
            let msg = "尚未连接到 HappyClaw 服务器"
            pendingOutgoing[id]?.isSending = false
            pendingOutgoing[id]?.error = msg
            if activeSessionKey == key { chatError = msg }
            showToast("发送失败：\(msg)")
            return false
        }
        sendingSessionKeys.insert(key)
        isSending = activeSessionKey.map { sendingSessionKeys.contains($0) } ?? false
        if activeSessionKey == key { chatError = nil }
        defer {
            if loginGeneration == generation {
                sendingSessionKeys.remove(key)
                isSending = activeSessionKey.map { sendingSessionKeys.contains($0) } ?? false
                if pendingOutgoing[id]?.isSending == true {
                    pendingOutgoing[id]?.isSending = false
                    pendingOutgoing[id]?.error = "发送已中断，请重试；将复用原消息编号避免重复发送。"
                }
            }
        }

        let pendingTimestamp = pending.timestamp
        let optimisticAttachments = pendingAttachments.isEmpty
            ? nil
            : pendingAttachments.map { $0.asMessageAttachment() }

        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                attachments: pendingAttachments,
                followUpBehavior: effectiveFollowUpMode,
                clientMessageId: id
            )
            guard self.isCurrentGeneration(generation) else { return false }
            acknowledgePendingMessage(id)
            if response.cleared == true {
                markAuthoritativeMessageReconcile(for: key)
                messagesBySessionKey[key] = []
                followUpsBySessionKey[key] = []
                cachePlaceholderIdsBySessionKey.removeValue(forKey: key)
                serverConfirmedSessions.insert(key)
                evictCachedMessages(for: key)
                reducerBySessionKey[key]?.reset()
                showToast("已清空当前会话上下文")
                return true
            }
            let hasAuthoritativeId = response.messageId.map { !$0.isEmpty } ?? false
            let messageId = hasAuthoritativeId ? (response.messageId ?? "local-\(UUID().uuidString)") : "local-\(UUID().uuidString)"
            let timestamp = response.timestamp ?? pendingTimestamp
            let isQueued = response.disposition == "queued"
            let confirmed = ChatMessage(
                id: messageId,
                chatJid: key,
                sender: currentUser?.id ?? "me",
                senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                content: text,
                timestamp: timestamp,
                isFromMe: false,
                deliveryStatus: isQueued ? "queued" : nil,
                deliveryMode: effectiveFollowUpMode.rawValue,
                clientMessageId: id,
                attachments: optimisticAttachments
            )
            appendMessageIfNeeded(confirmed, to: key)
            if hasAuthoritativeId {
                persistCachedMessages(for: key)
            }
            if activeSessionKey == key { requestScrollToBottom() }
            if response.disposition == "started" {
                startRun(chatJid: key, runId: response.runId)
            } else if isQueued {
                var queue = followUpsBySessionKey[key] ?? []
                if !queue.contains(where: { $0.id == messageId }) {
                    queue.append(
                        QueuedFollowUp(
                            id: messageId,
                            chatJid: key,
                            sender: currentUser?.id ?? "me",
                            senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                            content: text,
                            timestamp: timestamp,
                            deliveryStatus: "queued",
                            deliveryMode: effectiveFollowUpMode.rawValue,
                            attachments: optimisticAttachments
                        )
                    )
                    followUpsBySessionKey[key] = queue
                }
                Task {
                    guard isCurrentGeneration(generation) else { return }
                    await loadFollowUps(for: key)
                }
            } else if response.disposition == "steered" {
                showToast("已插队引导当前对话")
                Task {
                    guard isCurrentGeneration(generation) else { return }
                    await loadFollowUps(for: key)
                }
            }
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            if pendingOutgoing[id] == nil { return true }
            pendingOutgoing[id]?.isSending = false
            pendingOutgoing[id]?.error = error.localizedDescription
            if activeSessionKey == key { chatError = error.localizedDescription }
            showToast("发送失败：\(error.localizedDescription)")
            return false
        }
    }

    func acknowledgePendingMessage(_ id: String) {
        guard let pending = pendingOutgoing.removeValue(forKey: id), let submitted = pending.draftText else { return }
        guard let scene = sharedData.windows.compactMap(\.value).first(where: { $0.windowID == pending.originWindow }) else { return }
        if let quote = pending.quotedReply, scene.replyingToMessageBySessionKey[pending.sessionKey]?.id == quote.id {
            scene.replyingToMessageBySessionKey[pending.sessionKey] = nil
        }
        if scene.activeSessionKey == pending.sessionKey {
            if scene.composerText == submitted { scene.composerText = "" }
            if scene.composerAttachments == pending.attachments { scene.composerAttachments = [] }
        } else {
            if scene.draftsBySessionKey[scene.draftKey(pending.sessionKey)]?.text == submitted { scene.deleteDraft(for: pending.sessionKey) }
            if scene.attachmentsBySessionKey[pending.sessionKey] == pending.attachments { scene.attachmentsBySessionKey[pending.sessionKey] = [] }
        }
        scene.saveLocalDrafts()
        scene.pushCloudSnapshotIfEnabled()
    }

    func reconcilePendingEcho(_ message: ChatMessage) {
        guard !message.isFromMe, let id = message.clientMessageId,
              pendingOutgoing[id]?.sessionKey == message.chatJid else { return }
        acknowledgePendingMessage(id)
    }

    public func retryPendingMessage(_ id: String) async {
        guard pendingOutgoing[id]?.isSending == false else { return }
        await deliverPendingMessage(id)
    }

    public func editPendingMessage(_ id: String) {
        guard let pending = pendingOutgoing[id], !pending.isSending,
              pending.sessionKey == activeSessionKey else { return }
        // Preserve any newer draft instead of replacing it.
        if composerText == pending.draftText { pendingOutgoing[id] = nil; return }
        if let quote = pending.quotedReply, replyingToMessage == nil { replyingToMessage = quote }
        composerText = [composerText, pending.draftText ?? pending.content].filter { !$0.isEmpty }.joined(separator: "\n\n")
        composerAttachments += pending.attachments
        pendingOutgoing[id] = nil
    }

    public func retryInterruptedReply(_ message: ChatMessage) async {
        voiceDictation.cancel()
        let generation = loginGeneration
        let key = message.chatJid
        guard !sendingSessionKeys.contains(key), activeSessionKey == key,
              let userMessage = (messagesBySessionKey[key] ?? []).last(where: {
                  !$0.isFromMe && !$0.isHiddenFollowUpInTimeline && $0.displayTimestamp <= message.displayTimestamp
              }) else { return }
        sendingSessionKeys.insert(key)
        isSending = true
        defer {
            if loginGeneration == generation {
                sendingSessionKeys.remove(key)
                isSending = activeSessionKey.map { sendingSessionKeys.contains($0) } ?? false
            }
        }
        do {
            var attachments: [OutgoingImageAttachment] = []
            for (index, attachment) in (userMessage.attachments ?? []).enumerated() where attachment.isImage {
                let data: String
                if attachment.hasOriginal == true {
                    guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
                    let original = try await client.fetchOriginalAttachment(chatJid: key, messageId: userMessage.id, index: index)
                    guard isCurrentGeneration(generation) else { return }
                    data = original.base64EncodedString()
                } else {
                    data = attachment.data
                }
                attachments.append(OutgoingImageAttachment(data: data, mimeType: attachment.mimeType ?? "image/jpeg", fileName: attachment.name))
            }
            let pending = PendingOutgoingMessage(id: UUID().uuidString.lowercased(), sessionKey: key,
                content: userMessage.content, attachments: attachments, mode: .queue,
                timestamp: ISO8601DateFormatter().string(from: Date()), isSending: false)
            pendingOutgoing[pending.id] = pending
            sendingSessionKeys.remove(key)
            await deliverPendingMessage(pending.id)
        } catch {
            guard isCurrentGeneration(generation) else { return }
            if activeSessionKey == key { chatError = error.localizedDescription }
            showToast("重试失败：\(error.localizedDescription)")
        }
    }

    /// Precisely interrupts a specific session (`POST /api/groups/:runtimeJid/interrupt`)
    /// without killing the warm container or affecting sibling sessions in the same workspace.
    @discardableResult
    public func interruptSession(workspaceJid: String, sessionId: String) async -> Bool {
        let generation = loginGeneration
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        guard !stoppingSessionKeys.contains(key) else { return false }

        if isDemoMode {
            cancelInterruptFallback(for: key)
            flushPendingStreamDeltas(for: key)
            if var reducer = reducerBySessionKey[key], reducer.isStreaming || reducer.isInterrupted {
                reducer.freezeForInterrupt()
                reducerBySessionKey[key] = reducer
            }
            activeRunIdBySessionKey[key] = nil
            runnerStates[key] = "idle"
            markSessionIdleLocally(workspaceJid: workspaceJid, sessionId: sessionId)
            return true
        }

        guard let client = apiClient else { return false }
        stoppingSessionKeys.insert(key)
        do {
            let interrupted = try await client.interruptSession(workspaceJid: workspaceJid, sessionId: sessionId)
            guard self.isCurrentGeneration(generation) else { return false }
            if !interrupted {
                stoppingSessionKeys.remove(key)
                cancelInterruptFallback(for: key)
                flushPendingStreamDeltas(for: key)
                activeRunIdBySessionKey[key] = nil
                runnerStates[key] = "idle"
                markSessionIdleLocally(workspaceJid: workspaceJid, sessionId: sessionId)
                if var reducer = reducerBySessionKey[key], reducer.isStreaming || reducer.isInterrupted {
                    reducer.reset()
                    reducerBySessionKey[key] = reducer
                }
                return false
            }
            // Interrupt signal delivered; backend `status:interrupted` + `interrupt_partial`
            // will freeze and settle the UI. Schedule a 10s fallback in case WS events are missed.
            scheduleInterruptFallback(for: key, generation: generation)
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            stoppingSessionKeys.remove(key)
            let message = error.localizedDescription
            if activeSessionKey == key {
                chatError = message
            }
            showToast("停止失败：\(message)")
            return false
        }
    }

    public func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        _ = await interruptSession(workspaceJid: wsJid, sessionId: sid)
    }

    func cancelInterruptFallback(for key: String) {
        interruptFallbackTasks.removeValue(forKey: key)?.cancel()
    }

    func scheduleInterruptFallback(
        for key: String,
        generation: UUID,
        delay: Duration = .seconds(10)
    ) {
        cancelInterruptFallback(for: key)
        interruptFallbackTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.isCurrentGeneration(generation) else { return }
            self.interruptFallbackTasks.removeValue(forKey: key)
            let wasStopping = self.stoppingSessionKeys.remove(key) != nil
            let isFrozen = self.reducerBySessionKey[key]?.isInterrupted == true
            if isFrozen {
                var reducer = self.reducerBySessionKey[key] ?? StreamTurnReducer()
                let pendingText = reducer.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pendingText.isEmpty {
                    self.reconcileAgentReply(
                        chatJid: key,
                        text: reducer.partialText,
                        runId: self.activeRunIdBySessionKey[key],
                        steps: reducer.steps.isEmpty ? nil : reducer.steps
                    )
                }
                reducer.reset()
                self.reducerBySessionKey[key] = reducer
            }
            if wasStopping || isFrozen {
                let (wsJid, sid) = SessionAddress.split(key)
                if let sid, !self.isDemoMode, let client = self.apiClient {
                    if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                       !Task.isCancelled, self.isCurrentGeneration(generation) {
                        _ = self.reconcileLatestMessagesPage(
                            fresh: page.messages,
                            hasMore: page.hasMore,
                            for: key
                        )
                    }
                }
            }
        }
    }

    func markSessionIdleLocally(workspaceJid: String, sessionId: String) {
        guard var list = sessionsByWorkspace[workspaceJid],
              let idx = list.firstIndex(where: { $0.id == sessionId }),
              list[idx].isRunning else { return }
        list[idx] = list[idx].withStatus("idle")
        sessionsByWorkspace[workspaceJid] = list
    }

}
