import Foundation
import Observation
import SwiftUI
import HappyClawCore
import HappyClawKit

@MainActor
@Observable
public final class AppStore {
    public enum ConnectionState: Equatable {
        case signedOut
        case authenticating
        case connected(demo: Bool)
    }

    // MARK: - Appearance & Navigation

    public var appearance: AppearancePreferences {
        didSet { saveAppearance() }
    }
    public var selectedTab: AppTab = .chat
    public var platformPath: [PlatformDestination] = []

    // MARK: - Auth & Connection

    public var connectionState: ConnectionState = .signedOut
    public var serverURLString: String = ""
    public var currentUser: UserPublic?
    public var mfaChallenge: String?
    public var authError: String?
    public var wsConnected: Bool = false

    // MARK: - Workspaces, Sessions & Chat

    public var workspaces: [WorkspaceGroup] = []
    public var sessionsByWorkspace: [String: [SessionInfo]] = [:]
    public var expandedWorkspaces: Set<String> = []
    public var selectedWorkspaceJid: String?
    public var selectedSessionId: String?

    public var messagesBySessionKey: [String: [ChatMessage]] = [:]
    public var hasMoreMessagesBySessionKey: [String: Bool] = [:]
    public var isLoadingOlderMessages: Bool = false
    public var reducerBySessionKey: [String: StreamTurnReducer] = [:]
    public var followUpsBySessionKey: [String: [QueuedFollowUp]] = [:]
    public var activeRunIdBySessionKey: [String: String] = [:]
    public var turnTracesByKey: [String: TurnTraceData] = [:]
    public var turnTraceLoadingKeys: Set<String> = []
    public var turnTraceFailedKeys: Set<String> = []
    public var actingFollowUpIds: Set<String> = []
    public var contextUsageBySessionKey: [String: ContextUsage] = [:]
    public var filesByWorkspace: [String: [WorkspaceFileEntry]] = [:]
    public var modelOptionsByWorkspace: [String: [ModelOptionItem]] = [:]
    public var modelSelectionBySessionKey: [String: SessionModelSelectionState] = [:]
    public var modelSummaryBySessionKey: [String: SessionModelSummary] = [:]

    public var composerText: String = ""
    public var composerAttachments: [OutgoingImageAttachment] = []
    public var composerFollowUpMode: FollowUpMode = .queue
    public var isSending: Bool = false
    public var isCreatingSession: Bool = false
    public var isUploadingFile: Bool = false
    public var chatError: String?
    public var inspectorPresented: Bool = false
    public var isChatKeyboardActive: Bool = false

    // MARK: - Full Platform Domains (1:1 with HappyClaw Web)

    public var agentProfiles: [AgentProfile] = []
    public var automations: [AutomationItem] = []
    public var automationRunsById: [String: [AutomationRunRecord]] = [:]
    public var workItems: [WorkItem] = []
    public var memoryItems: [WorkspaceMemoryItem] = []
    public var skills: [SkillItem] = []
    public var mcpServers: [McpServerItem] = []
    public var plugins: [PluginItem] = []
    public var channelAccounts: [ChannelAccountItem] = []
    public var usageSummary: UsageSummary?
    public var billingBalance: BillingBalance?
    public var monitorStatus: MonitorSystemStatus?

    public var platformToast: String?
    public var isRefreshingDomain: Bool = false

    private let keychain: any CredentialStoring
    private let userDefaults: UserDefaults
    private let urlSession: URLSession
    private let enableWebSocket: Bool
    private var apiClient: HappyClawAPIClient?
    private var wsClient: HappyClawWebSocketClient?
    private var wsListenerTask: Task<Void, Never>?
    private var syntheticReplyIdBySessionKey: [String: String] = [:]
    private var unmatchedAssistantMessageIdBySessionKey: [String: String] = [:]
    private static let appearanceDefaultsKey = "happyclaw.ios.appearance.v1"

    public init(
        keychain: any CredentialStoring = KeychainStore(),
        userDefaults: UserDefaults = .standard,
        urlSession: URLSession = .shared,
        autoRestore: Bool = true,
        enableWebSocket: Bool = true
    ) {
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.urlSession = urlSession
        self.enableWebSocket = enableWebSocket
        self.appearance = Self.loadAppearance(from: userDefaults)
        if autoRestore {
            if ProcessInfo.processInfo.arguments.contains("--demo") {
                enterDemoMode()
            } else {
                restoreSavedSession()
            }
        }
    }

    // MARK: - Derived State

    public var isDemoMode: Bool {
        if case .connected(demo: true) = connectionState { return true }
        return false
    }

    public var selectedWorkspace: WorkspaceGroup? {
        workspaces.first { $0.jid == selectedWorkspaceJid }
    }

    public var selectedSession: SessionInfo? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return sessionsByWorkspace[wsJid]?.first { $0.id == sid }
    }

    public var activeSessionKey: String? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
    }

    public var activeMessages: [ChatMessage] {
        guard let key = activeSessionKey else { return [] }
        let raw = messagesBySessionKey[key] ?? []
        let queuedIds = Set((followUpsBySessionKey[key] ?? []).map(\.id))
        let visible = raw.filter { message in
            if message.isHiddenFollowUpInTimeline { return false }
            if !message.isFromMe && queuedIds.contains(message.id) { return false }
            return true
        }
        return visible.sorted { lhs, rhs in
            let lTs = lhs.displayTimestamp
            let rTs = rhs.displayTimestamp
            if lTs == rTs {
                return lhs.id < rhs.id
            }
            return lTs < rTs
        }
    }

    public var activeFollowUps: [QueuedFollowUp] {
        guard let key = activeSessionKey else { return [] }
        return followUpsBySessionKey[key] ?? []
    }

    public var activeRunId: String? {
        guard let key = activeSessionKey else { return nil }
        return activeRunIdBySessionKey[key]
    }

    public func turnTraceCacheKey(chatJid: String, turnId: String) -> String {
        "\(chatJid)::\(turnId)"
    }

    public func turnTrace(for message: ChatMessage) -> TurnTraceData? {
        guard let turnId = message.turnId, !turnId.isEmpty else { return nil }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTracesByKey[turnTraceCacheKey(chatJid: chatJid, turnId: turnId)]
            ?? turnTracesByKey[turnTraceCacheKey(chatJid: message.chatJid, turnId: turnId)]
    }

    public func isLoadingTurnTrace(for message: ChatMessage) -> Bool {
        guard let turnId = message.turnId, !turnId.isEmpty else { return false }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTraceLoadingKeys.contains(turnTraceCacheKey(chatJid: chatJid, turnId: turnId))
    }

    public func didFailTurnTrace(for message: ChatMessage) -> Bool {
        guard let turnId = message.turnId, !turnId.isEmpty else { return false }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTraceFailedKeys.contains(turnTraceCacheKey(chatJid: chatJid, turnId: turnId))
    }

    public var activeHasMoreMessages: Bool {
        guard let key = activeSessionKey else { return false }
        return hasMoreMessagesBySessionKey[key] ?? false
    }

    public var activeReducer: StreamTurnReducer {
        guard let key = activeSessionKey else { return StreamTurnReducer() }
        return reducerBySessionKey[key] ?? StreamTurnReducer()
    }

    public var activeContextUsage: ContextUsage? {
        guard let key = activeSessionKey else { return nil }
        return contextUsageBySessionKey[key]
    }

    public var activeModelSelection: SessionModelSelectionState? {
        if let key = activeSessionKey, let selection = modelSelectionBySessionKey[key] {
            return selection
        }
        return isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil
    }

    public var activeModelSummary: SessionModelSummary {
        let fallback = isDemoMode
            ? SessionModelSummary(connectionName: "Anthropic Official", model: "claude-opus-4-6", effort: "high")
            : SessionModelSummary(connectionName: "默认连接", model: "默认模型", effort: nil)
        guard let key = activeSessionKey else {
            return fallback
        }
        return modelSummaryBySessionKey[key] ?? fallback
    }

    public var activeModelOptions: [ModelOptionItem] {
        guard let wsJid = selectedWorkspaceJid else {
            return isDemoMode ? HappyClawFixtures.modelOptions : []
        }
        let list = modelOptionsByWorkspace[wsJid] ?? []
        if list.isEmpty, isDemoMode {
            return HappyClawFixtures.modelOptions
        }
        return list
    }

    public var activeFiles: [WorkspaceFileEntry] {
        guard let wsJid = selectedWorkspaceJid else { return [] }
        return filesByWorkspace[wsJid] ?? []
    }

    // MARK: - Persistence

    private static func loadAppearance(from defaults: UserDefaults) -> AppearancePreferences {
        guard let data = defaults.data(forKey: appearanceDefaultsKey),
              let decoded = try? JSONDecoder().decode(AppearancePreferences.self, from: data)
        else {
            return AppearancePreferences()
        }
        return decoded
    }

    private func saveAppearance() {
        if let data = try? JSONEncoder().encode(appearance) {
            userDefaults.set(data, forKey: Self.appearanceDefaultsKey)
        }
    }

    public func openPlatformDestination(_ destination: PlatformDestination) {
        selectedTab = .platform
        if platformPath.last != destination {
            platformPath.append(destination)
        }
    }

    // MARK: - Auth Lifecycle

    public func restoreSavedSession() {
        Task {
            await restoreSavedSessionNow()
        }
    }

    public func restoreSavedSessionNow() async {
        guard let creds = keychain.load(), let url = URL(string: creds.serverURL) else { return }
        serverURLString = creds.serverURL
        authError = nil
        let client = HappyClawAPIClient(baseURL: url, sessionToken: creds.sessionToken, session: urlSession)
        apiClient = client
        connectionState = .authenticating

        do {
            let me = try await client.me()
            currentUser = me.user
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: creds.sessionToken)
        } catch HappyClawAPIError.unauthorized {
            keychain.clear()
            apiClient = nil
            connectionState = .signedOut
            authError = "上次登录会话已过期，请重新登录。"
        } catch {
            apiClient = nil
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    public func signIn(serverURL rawURL: String, username: String, password: String) async {
        authError = nil
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            authError = HappyClawAPIError.invalidBaseURL.errorDescription
            return
        }

        serverURLString = normalized
        connectionState = .authenticating
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        apiClient = client

        do {
            let outcome = try await client.login(username: username.trimmingCharacters(in: .whitespaces), password: password)
            switch outcome {
            case let .mfaRequired(challenge):
                mfaChallenge = challenge
                connectionState = .signedOut
            case let .authenticated(user, token):
                try? keychain.save(ServerCredentials(serverURL: normalized, username: user.username, sessionToken: token))
                currentUser = user
                mfaChallenge = nil
                connectionState = .connected(demo: false)
                await bootstrapConnectedState(baseURL: url, token: token)
            }
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    public func submitTwoFactor(code: String) async {
        guard let challenge = mfaChallenge, let client = apiClient, let url = URL(string: serverURLString) else { return }
        authError = nil
        connectionState = .authenticating
        do {
            let (user, token) = try await client.verifyTwoFactor(challenge: challenge, code: code.trimmingCharacters(in: .whitespaces))
            try? keychain.save(ServerCredentials(serverURL: serverURLString, username: user.username, sessionToken: token))
            currentUser = user
            mfaChallenge = nil
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: token)
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    public func signOut() async {
        let wasDemo = isDemoMode
        wsListenerTask?.cancel()
        wsListenerTask = nil
        if let ws = wsClient {
            await ws.disconnect()
        }
        wsClient = nil

        if !wasDemo, let client = apiClient {
            try? await client.logout()
        }
        if !wasDemo {
            keychain.clear()
        }
        apiClient = nil
        currentUser = nil
        mfaChallenge = nil
        authError = nil
        chatError = nil
        workspaces = []
        sessionsByWorkspace = [:]
        expandedWorkspaces = []
        messagesBySessionKey = [:]
        hasMoreMessagesBySessionKey = [:]
        isLoadingOlderMessages = false
        reducerBySessionKey = [:]
        contextUsageBySessionKey = [:]
        filesByWorkspace = [:]
        modelOptionsByWorkspace = [:]
        modelSelectionBySessionKey = [:]
        modelSummaryBySessionKey = [:]
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        composerText = ""
        composerAttachments = []
        isCreatingSession = false
        isUploadingFile = false
        inspectorPresented = false
        agentProfiles = []
        automations = []
        automationRunsById = [:]
        workItems = []
        memoryItems = []
        skills = []
        mcpServers = []
        plugins = []
        channelAccounts = []
        usageSummary = nil
        billingBalance = nil
        monitorStatus = nil
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        platformPath = []
        wsConnected = false
        connectionState = .signedOut
    }

    private func bootstrapConnectedState(baseURL: URL, token: String) async {
        await refreshWorkspaces()
        if enableWebSocket {
            startWebSocket(baseURL: baseURL, token: token)
        }
        await refreshPlatformOverview()
    }

    // MARK: - Workspaces & Chat

    public func refreshWorkspaces() async {
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let list = try await client.fetchWorkspaces()
            workspaces = list
            if expandedWorkspaces.isEmpty, let first = list.first {
                expandedWorkspaces.insert(first.jid)
            }
            let jids = list.map(\.jid)
            let fetchedSessions = await withTaskGroup(of: (String, [SessionInfo]?).self) { group in
                for jid in jids {
                    group.addTask {
                        let sessions = try? await client.fetchSessions(workspaceJid: jid)
                        return (jid, sessions)
                    }
                }
                var result: [String: [SessionInfo]] = [:]
                for await (jid, sessions) in group {
                    if let sessions {
                        result[jid] = sessions
                    }
                }
                return result
            }
            for (jid, sessions) in fetchedSessions {
                sessionsByWorkspace[jid] = sessions
            }
            if selectedWorkspaceJid == nil, let first = list.first {
                selectedWorkspaceJid = first.jid
                if let firstSession = sessionsByWorkspace[first.jid]?.first {
                    await selectSession(workspaceJid: first.jid, sessionId: firstSession.id)
                }
            }
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func createWorkspace(name: String, folder: String = "", executionMode: String = "host") async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFolder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        if isDemoMode {
            let effectiveFolder = trimmedFolder.isEmpty
                ? trimmedName.lowercased().replacingOccurrences(of: " ", with: "-")
                : trimmedFolder
            let ws = WorkspaceGroup(
                jid: "web:\(UUID().uuidString.prefix(8).lowercased())",
                name: trimmedName,
                folder: effectiveFolder,
                interactionMode: "assistant",
                workMode: executionMode,
                kind: "workspace",
                isHome: false,
                isMyHome: false,
                executionMode: executionMode,
                agentProfileName: "HappyClaw",
                agentProfileAvatarEmoji: "✦",
                lastMessageTime: ISO8601DateFormatter().string(from: Date())
            )
            workspaces.append(ws)
            expandedWorkspaces.insert(ws.jid)
            await createSession(in: ws.jid)
            showToast("已创建工作区「\(trimmedName)」")
            return
        }

        guard let client = apiClient else { return }
        do {
            let created = try await client.createWorkspace(
                name: trimmedName,
                folder: trimmedFolder.isEmpty ? nil : trimmedFolder,
                executionMode: executionMode
            )
            await refreshWorkspaces()
            expandedWorkspaces.insert(created.jid)
            showToast("已创建工作区「\(created.name)」")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func renameWorkspace(jid: String, name: String) async {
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
            await refreshWorkspaces()
            showToast("已重命名工作区")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func deleteWorkspace(jid: String) async {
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
            if selectedWorkspaceJid == jid {
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            await refreshWorkspaces()
            showToast("已删除工作区")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func renameSession(workspaceJid: String, sessionId: String, name: String) async {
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
            await refreshSessions(workspaceJid: workspaceJid)
            showToast("已重命名会话")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func refreshSessions(workspaceJid: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            sessionsByWorkspace[workspaceJid] = sessions
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func selectSession(workspaceJid: String, sessionId: String, switchToChat: Bool = false) async {
        let workspaceChanged = selectedWorkspaceJid != workspaceJid
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        chatError = nil
        if switchToChat {
            selectedTab = .chat
        }

        guard !isDemoMode, let client = apiClient else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        async let pageTask = client.fetchMessagesPage(workspaceJid: workspaceJid, sessionId: sessionId)
        async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
        async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)
        async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: sessionId)
        async let selectionTask = try? client.fetchModelSelection(workspaceJid: workspaceJid, sessionId: sessionId)
        async let memoryTask: [WorkspaceMemoryItem]? = workspaceChanged
            ? (try? await client.fetchMemoryItems(workspaceJid: workspaceJid))
            : nil

        do {
            let page = try await pageTask
            let existing = messagesBySessionKey[key] ?? []
            messagesBySessionKey[key] = mergeMessageLists(fresh: page.messages, existing: existing)
            hasMoreMessagesBySessionKey[key] = page.hasMore
        } catch {
            chatError = error.localizedDescription
        }
        if let followUps = await followUpsTask {
            followUpsBySessionKey[key] = followUps
            syncFollowUpContentIntoMessages(chatJid: key, items: followUps)
        }
        if let usage = await ctxTask {
            contextUsageBySessionKey[key] = usage
        }
        if let files = await filesTask {
            filesByWorkspace[workspaceJid] = files
        }
        if let selection = await selectionTask {
            applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
        }
        if workspaceChanged, let memories = await memoryTask {
            memoryItems = memories
        }
    }

    public func loadOlderMessages() async {
        guard !isDemoMode,
              !isLoadingOlderMessages,
              let client = apiClient,
              let wsJid = selectedWorkspaceJid,
              let sid = selectedSessionId,
              let key = activeSessionKey,
              hasMoreMessagesBySessionKey[key] == true,
              let oldest = messagesBySessionKey[key]?.first
        else { return }

        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }

        do {
            let page = try await client.fetchMessagesPage(
                workspaceJid: wsJid,
                sessionId: sid,
                limit: 50,
                before: oldest.timestamp
            )
            let existing = messagesBySessionKey[key] ?? []
            let existingIds = Set(existing.map(\.id))
            let older = page.messages.filter { !existingIds.contains($0.id) }
            messagesBySessionKey[key] = older + existing
            hasMoreMessagesBySessionKey[key] = page.hasMore && !older.isEmpty
        } catch {
            chatError = error.localizedDescription
        }
    }

    @discardableResult
    public func createSession(in workspaceJid: String, name: String? = nil) async -> SessionInfo? {
        guard !isCreatingSession else { return nil }
        isCreatingSession = true
        chatError = nil
        defer { isCreatingSession = false }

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
            composerText = ""
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = id
            selectedTab = .chat
            showToast("已新建会话")
            return newSession
        }

        guard let client = apiClient else { return nil }
        do {
            let session = try await client.createSession(workspaceJid: workspaceJid, name: name)
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.removeAll { $0.id == session.id }
            list.insert(session, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)

            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
            messagesBySessionKey[key] = []
            hasMoreMessagesBySessionKey[key] = false
            reducerBySessionKey[key] = StreamTurnReducer()
            composerText = ""
            composerAttachments = []
            expandedWorkspaces.insert(workspaceJid)
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = session.id
            selectedTab = .chat

            // Hydrate session metadata & model selection in parallel without flashing stale messages.
            async let sessionsTask: Void = refreshSessions(workspaceJid: workspaceJid)
            async let selectionTask = try? client.fetchModelSelection(workspaceJid: workspaceJid, sessionId: session.id)
            async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: session.id)
            _ = await sessionsTask
            if let selection = await selectionTask {
                applyModelSelectionState(selection, workspaceJid: workspaceJid, sessionKey: key)
            }
            if let files = await filesTask {
                filesByWorkspace[workspaceJid] = files
            }
            showToast("已新建会话")
            return session
        } catch {
            chatError = error.localizedDescription
            return nil
        }
    }

    public func deleteSession(workspaceJid: String, sessionId: String) async {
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
            await refreshSessions(workspaceJid: workspaceJid)
            if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                if let next = sessionsByWorkspace[workspaceJid]?.first {
                    await selectSession(workspaceJid: workspaceJid, sessionId: next.id)
                } else {
                    selectedSessionId = nil
                }
            }
            showToast("已删除会话")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func selectModel(_ option: ModelOptionItem, effort: String? = nil) async {
        guard option.usable else {
            chatError = option.needsReauth ? "该 Codex 连接需要重新授权" : "当前连接暂不可用"
            return
        }
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let chosenEffort = effort ?? option.defaultEffort
        let effectiveName = option.isRelayPassthrough ? (option.provider ?? "中转站默认") : option.displayName
        modelSummaryBySessionKey[key] = SessionModelSummary(
            modelConfigId: option.modelConfigId,
            connectionName: option.provider,
            model: option.model.isEmpty ? effectiveName : option.model,
            effort: chosenEffort,
            isCustomSelection: true
        )
        if isDemoMode {
            let base = modelSelectionBySessionKey[key] ?? HappyClawFixtures.demoModelSelectionState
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
            showToast("已切换至 \(effectiveName)")
            return
        }
        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: option.modelConfigId,
                model: option.model,
                effort: chosenEffort
            )
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已切换至 \(effectiveName)")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func selectEffort(_ effort: String) async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        let current = activeModelSelection
        let targetConfigId = current?.isCustomSelection == true
            ? current?.selectedModelConfigId
            : current?.defaultModelConfigId
        let targetModel = current?.isCustomSelection == true
            ? current?.selectedModel
            : current?.defaultModel

        if isDemoMode {
            let base = current ?? HappyClawFixtures.demoModelSelectionState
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
            if let existing = modelSummaryBySessionKey[key] {
                modelSummaryBySessionKey[key] = SessionModelSummary(
                    modelConfigId: existing.modelConfigId,
                    connectionName: existing.connectionName,
                    model: existing.model,
                    effort: effort,
                    isCustomSelection: targetConfigId != nil
                )
            }
            showToast("推理强度已切换为 \(effort)")
            return
        }

        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: targetConfigId,
                model: targetModel,
                effort: effort
            )
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("推理强度已切换为 \(effort)")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func resetModelToDefault() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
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
            showToast("已恢复默认模型")
            return
        }
        guard let client = apiClient else { return }
        do {
            let updated = try await client.updateModelSelection(
                workspaceJid: wsJid,
                sessionId: sid,
                modelConfigId: nil,
                model: nil,
                effort: nil
            )
            applyModelSelectionState(updated, workspaceJid: wsJid, sessionKey: key)
            showToast("已恢复默认模型")
        } catch {
            chatError = error.localizedDescription
        }
    }

    private func applyModelSelectionState(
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

    public func removeComposerAttachment(id: String) {
        composerAttachments.removeAll { $0.id == id }
    }

    public func clearComposerAttachments() {
        composerAttachments = []
    }

    public func uploadFileToActiveWorkspace(fileName: String, data: Data, mimeType: String = "application/octet-stream") async {
        guard let wsJid = selectedWorkspaceJid else { return }
        if isDemoMode {
            var current = filesByWorkspace[wsJid] ?? []
            current.removeAll { $0.name == fileName }
            current.append(WorkspaceFileEntry(name: fileName, path: fileName, type: "file", size: data.count))
            filesByWorkspace[wsJid] = current
            showToast("已上传 \(fileName) 到工作区")
            return
        }
        guard let client = apiClient else { return }
        isUploadingFile = true
        chatError = nil
        defer { isUploadingFile = false }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: wsJid,
                fileName: fileName,
                data: data,
                mimeType: mimeType
            )
            if let sid = selectedSessionId,
               let files = try? await client.fetchFiles(workspaceJid: wsJid, sessionId: sid) {
                filesByWorkspace[wsJid] = files
            }
            let uploadedName = uploaded.first?.name ?? fileName
            showToast("已上传 \(uploadedName) 到工作区")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func clearActiveHistory() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        if isDemoMode {
            messagesBySessionKey[key] = []
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.resetSession(workspaceJid: wsJid, sessionId: sid)
            messagesBySessionKey[key] = []
            reducerBySessionKey[key]?.reset()
            showToast("已重置当前会话上下文")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async {
        let text = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = overrideText == nil ? composerAttachments : []
        guard (!text.isEmpty || !pendingAttachments.isEmpty),
              let wsJid = selectedWorkspaceJid,
              let sid = selectedSessionId else { return }

        if overrideText == nil {
            composerText = ""
            composerAttachments = []
        }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)

        if isDemoMode {
            await simulateDemoReply(sessionKey: key, prompt: text, attachments: pendingAttachments)
            return
        }

        guard let client = apiClient else { return }
        isSending = true
        chatError = nil
        defer { isSending = false }

        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                attachments: pendingAttachments,
                followUpBehavior: mode ?? composerFollowUpMode
            )
            if response.cleared == true {
                messagesBySessionKey[key] = []
                followUpsBySessionKey[key] = []
                reducerBySessionKey[key]?.reset()
                return
            }
            let messageId = response.messageId ?? UUID().uuidString
            let timestamp = response.timestamp ?? ISO8601DateFormatter().string(from: Date())
            let optimisticAttachments = pendingAttachments.isEmpty
                ? nil
                : pendingAttachments.map { $0.asMessageAttachment() }
            let isQueued = response.disposition == "queued"
            let optimistic = ChatMessage(
                id: messageId,
                chatJid: key,
                sender: currentUser?.id ?? "me",
                senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                content: text,
                timestamp: timestamp,
                isFromMe: false,
                deliveryStatus: isQueued ? "queued" : nil,
                deliveryMode: (mode ?? composerFollowUpMode).rawValue,
                attachments: optimisticAttachments
            )
            appendMessageIfNeeded(optimistic, to: key)
            if response.disposition == "started" {
                if let runId = response.runId, !runId.isEmpty {
                    activeRunIdBySessionKey[key] = runId
                }
                var reducer = reducerBySessionKey[key] ?? StreamTurnReducer()
                reducer.reset()
                reducer.start()
                reducerBySessionKey[key] = reducer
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
                            deliveryMode: (mode ?? composerFollowUpMode).rawValue,
                            attachments: optimisticAttachments
                        )
                    )
                    followUpsBySessionKey[key] = queue
                }
                Task { await loadFollowUps(for: key) }
            } else if response.disposition == "steered" {
                showToast("已插队引导当前对话")
                Task { await loadFollowUps(for: key) }
            }
        } catch {
            if overrideText == nil {
                if composerText.isEmpty {
                    composerText = text
                }
                if composerAttachments.isEmpty && !pendingAttachments.isEmpty {
                    composerAttachments = pendingAttachments
                }
            }
            chatError = error.localizedDescription
        }
    }

    public func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        if isDemoMode {
            reducerBySessionKey[key]?.finish()
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.stopSession(workspaceJid: wsJid, sessionId: sid)
            reducerBySessionKey[key]?.finish()
        } catch {
            chatError = error.localizedDescription
        }
    }

    // MARK: - Historical Turn Traces & Queued Follow-Ups

    public func loadTurnTrace(for message: ChatMessage, force: Bool = false) async {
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
        turnTraceFailedKeys.remove(cacheKey)
        defer { turnTraceLoadingKeys.remove(cacheKey) }

        do {
            let trace = try await client.fetchTurnTrace(chatJid: chatJid, turnId: turnId)
            turnTracesByKey[cacheKey] = trace
        } catch {
            turnTraceFailedKeys.insert(cacheKey)
        }
    }

    public func loadFollowUps(for chatJid: String? = nil) async {
        guard !isDemoMode,
              let client = apiClient,
              let targetJid = chatJid ?? activeSessionKey else { return }
        if let items = try? await client.fetchFollowUps(chatJid: targetJid) {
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
        guard let key = activeSessionKey else { return false }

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
        actingFollowUpIds.insert(messageId)
        defer { actingFollowUpIds.remove(messageId) }

        do {
            let expectedRunId = (action == .steer || action == .interruptAndRun)
                ? activeRunIdBySessionKey[key]
                : nil
            let response = try await client.actOnFollowUp(
                chatJid: key,
                messageId: messageId,
                action: action,
                expectedRunId: expectedRunId,
                content: content
            )
            await loadFollowUps(for: key)
            if !response.ok {
                showToast(response.message ?? response.error ?? "排队消息操作失败")
                return false
            }
            return true
        } catch {
            showToast(error.localizedDescription)
            await loadFollowUps(for: key)
            return false
        }
    }

    // MARK: - Platform Domains Sync

    public func refreshPlatformOverview() async {
        guard !isDemoMode, let client = apiClient else { return }
        isRefreshingDomain = true
        defer { isRefreshingDomain = false }

        async let agentsTask = try? client.fetchAgentProfiles()
        async let autoTask = try? client.fetchAutomations()
        async let workTask = try? client.fetchWorkItems()
        async let skillsTask = try? client.fetchSkills()
        async let mcpTask = try? client.fetchMcpServers()
        async let pluginsTask = try? client.fetchPlugins()
        async let channelsTask = try? client.fetchChannelAccounts()
        async let usageTask = try? client.fetchUsageSummary()
        async let monitorTask = try? client.fetchMonitorStatus()

        if let v = await agentsTask { agentProfiles = v }
        if let v = await autoTask { automations = v }
        if let v = await workTask { workItems = v }
        if let v = await skillsTask { skills = v }
        if let v = await mcpTask { mcpServers = v }
        if let v = await pluginsTask { plugins = v }
        if let v = await channelsTask { channelAccounts = v }
        if let v = await usageTask { usageSummary = v }
        if let v = await monitorTask { monitorStatus = v }
        if let wsJid = selectedWorkspaceJid {
            await refreshMemory(workspaceJid: wsJid)
        }
    }

    public func refreshMemory(workspaceJid: String, query: String? = nil) async {
        if isDemoMode {
            if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                memoryItems = HappyClawFixtures.memories.filter {
                    $0.title.localizedCaseInsensitiveContains(q) || $0.content.localizedCaseInsensitiveContains(q)
                }
            } else {
                memoryItems = HappyClawFixtures.memories
            }
            return
        }
        guard let client = apiClient else { return }
        if let items = try? await client.fetchMemoryItems(workspaceJid: workspaceJid, query: query) {
            memoryItems = items
        }
    }

    public func addMemory(kind: MemoryKind, title: String, content: String) async {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedContent.isEmpty else { return }

        if isDemoMode {
            let item = WorkspaceMemoryItem(
                id: "mem-\(UUID().uuidString.prefix(6))",
                kind: kind,
                title: trimmedTitle,
                content: trimmedContent,
                revision: 1,
                updatedAt: "2026-12-05"
            )
            memoryItems.insert(item, at: 0)
            showToast("已保存工作区记忆")
            return
        }

        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { return }
        do {
            let item = try await client.createMemoryItem(workspaceJid: wsJid, kind: kind, title: trimmedTitle, content: trimmedContent)
            memoryItems.insert(item, at: 0)
            showToast("已保存工作区记忆")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func forgetMemory(_ item: WorkspaceMemoryItem) async {
        if isDemoMode {
            memoryItems.removeAll { $0.id == item.id }
            showToast("已遗忘该条记忆")
            return
        }
        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { return }
        do {
            try await client.forgetMemoryItem(
                workspaceJid: wsJid,
                itemId: item.id,
                expectedRevision: item.revision,
                reason: "User deleted from iOS app"
            )
            memoryItems.removeAll { $0.id == item.id }
            showToast("已遗忘该条记忆")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func toggleAutomation(_ item: AutomationItem) async {
        let nextStatus = item.isActive ? "paused" : "active"
        let previousSnapshot = automations
        if let idx = automations.firstIndex(where: { $0.id == item.id }) {
            let old = automations[idx]
            automations[idx] = AutomationItem(
                id: old.id,
                name: old.name,
                prompt: old.prompt,
                status: nextStatus,
                schedule: old.schedule,
                silentWhenIdle: old.silentWhenIdle,
                nextRunAt: nextStatus == "active" ? "即将重新计算" : "已暂停",
                lastRunAt: old.lastRunAt,
                lastRunStatus: old.lastRunStatus,
                workspaceJid: old.workspaceJid,
                revision: old.revision
            )
        }
        guard !isDemoMode, let client = apiClient else {
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
            return
        }
        do {
            if item.isActive {
                try await client.pauseAutomation(id: item.id)
            } else {
                try await client.resumeAutomation(id: item.id)
            }
            if let fresh = try? await client.fetchAutomations() {
                automations = fresh
            }
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
        } catch {
            automations = previousSnapshot
            chatError = error.localizedDescription
        }
    }

    public func runAutomationNow(_ item: AutomationItem) async {
        if isDemoMode {
            let record = AutomationRunRecord(
                id: "run-\(UUID().uuidString.prefix(6))",
                status: "succeeded",
                startedAt: "刚刚",
                finishedAt: "刚刚",
                summary: "手动触发完成，所有检查项均通过。",
                silenced: false
            )
            var list = automationRunsById[item.id] ?? []
            list.insert(record, at: 0)
            automationRunsById[item.id] = list
            showToast("已立即触发「\(item.name)」")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.runAutomationNow(id: item.id)
            showToast("已立即触发「\(item.name)」")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func toggleSkill(_ skill: SkillItem) async {
        let target = !skill.enabled
        let previous = skills
        if let idx = skills.firstIndex(where: { $0.id == skill.id }) {
            skills[idx] = SkillItem(id: skill.id, name: skill.name, description: skill.description, source: skill.source, enabled: target)
        }
        guard !isDemoMode, let client = apiClient else { return }
        do {
            try await client.toggleSkill(id: skill.id, enabled: target)
        } catch {
            skills = previous
            showToast("无法更改技能状态：\(error.localizedDescription)")
        }
    }

    public func toggleMcpServer(_ server: McpServerItem) async {
        let target = !server.enabled
        let previous = mcpServers
        if let idx = mcpServers.firstIndex(where: { $0.id == server.id }) {
            mcpServers[idx] = McpServerItem(
                id: server.id,
                name: server.name,
                transport: server.transport,
                status: target ? "connected" : "disabled",
                enabled: target,
                toolCount: server.toolCount
            )
        }
        guard !isDemoMode, let client = apiClient else { return }
        do {
            try await client.toggleMcpServer(id: server.id, enabled: target)
        } catch {
            mcpServers = previous
            showToast("无法更改 MCP 状态：\(error.localizedDescription)")
        }
    }

    public func showToast(_ text: String) {
        platformToast = text
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if platformToast == text {
                platformToast = nil
            }
        }
    }

    // MARK: - Foreground / Lifecycle Resync

    /// Called when the iOS app returns to foreground (`.active`).
    /// Re-establishes any suspended TCP WebSocket cleanly and refreshes active session state
    /// so messages delivered while backgrounded or locked are never missed.
    public func handleAppDidBecomeActive() async {
        guard case .connected = connectionState, !isDemoMode else { return }

        if let ws = wsClient {
            await ws.forceReconnect()
        }

        guard let client = apiClient else { return }
        if let key = activeSessionKey {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid {
                async let messagesTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
                async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

                if let page = await messagesTask {
                    let existing = messagesBySessionKey[key] ?? []
                    messagesBySessionKey[key] = mergeMessageLists(fresh: page.messages, existing: existing)
                    hasMoreMessagesBySessionKey[key] = page.hasMore || (hasMoreMessagesBySessionKey[key] ?? false)
                }
                if let items = await followUpsTask {
                    followUpsBySessionKey[key] = items
                    syncFollowUpContentIntoMessages(chatJid: key, items: items)
                }
                if let ctx = await contextTask {
                    contextUsageBySessionKey[key] = ctx
                }
            }
        }
    }

    // MARK: - WebSocket Stream

    private func startWebSocket(baseURL: URL, token: String) {
        wsListenerTask?.cancel()
        let ws = HappyClawWebSocketClient(baseURL: baseURL, sessionToken: token)
        wsClient = ws

        wsListenerTask = Task {
            let stream = await ws.events()
            for await event in stream {
                handleSocketEvent(event)
            }
        }
    }

    public func handleSocketEvent(_ event: HappyClawSocketEvent) {
        switch event {
        case .connected:
            wsConnected = true
            if !isDemoMode, let key = activeSessionKey {
                let (wsJid, sid) = SessionAddress.split(key)
                Task {
                    await loadFollowUps(for: key)
                    if let sid, let client = apiClient,
                       let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid) {
                        let existing = messagesBySessionKey[key] ?? []
                        messagesBySessionKey[key] = mergeMessageLists(fresh: page.messages, existing: existing)
                        hasMoreMessagesBySessionKey[key] = page.hasMore || (hasMoreMessagesBySessionKey[key] ?? false)
                    }
                }
            }
        case .disconnected:
            wsConnected = false
        case let .newMessage(chatJid, message):
            if message.isFromMe {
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
                        steps: reducer.steps,
                        attachments: message.attachments
                    )
                } else {
                    enriched = message
                }
                reconcileIncomingMessage(enriched, in: chatJid)
                if finishesReply {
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
            }
            if var queued = followUpsBySessionKey[chatJid] {
                queued.removeAll { $0.id == messageId }
                followUpsBySessionKey[chatJid] = queued
            }
        case let .messageTrace(chatJid, messageId, turnId):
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
                    attachments: old.attachments
                )
                messagesBySessionKey[chatJid] = list
            }
        case let .streamEvent(chatJid, payload):
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.apply(payload)
            reducerBySessionKey[chatJid] = reducer
        case let .activeRunSnapshot(runs, queuedChatJids):
            let activeMap = Dictionary(uniqueKeysWithValues: runs.map { ($0.chatJid, $0) })
            let activeOrQueued = Set(runs.map(\.chatJid)).union(queuedChatJids)
            activeRunIdBySessionKey = Dictionary(uniqueKeysWithValues: runs.map { ($0.chatJid, $0.runId) })

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoFallback = ISO8601DateFormatter()

            for run in runs {
                let parsedStart = run.startedAt.flatMap { iso.date(from: $0) ?? isoFallback.date(from: $0) } ?? Date()
                var reducer = reducerBySessionKey[run.chatJid] ?? StreamTurnReducer()
                reducer.start(startedAt: parsedStart)
                reducerBySessionKey[run.chatJid] = reducer
            }
            for key in Array(reducerBySessionKey.keys) {
                if reducerBySessionKey[key]?.isStreaming == true && !activeOrQueued.contains(key) && activeMap[key] == nil {
                    reducerBySessionKey[key]?.finish()
                }
            }
        case let .streamSnapshot(chatJid, runId, snapshot):
            if let runId, !runId.isEmpty {
                activeRunIdBySessionKey[chatJid] = runId
            }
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
                                let existing = messagesBySessionKey[chatJid] ?? []
                                messagesBySessionKey[chatJid] = mergeMessageLists(fresh: page.messages, existing: existing)
                                hasMoreMessagesBySessionKey[chatJid] = page.hasMore || (hasMoreMessagesBySessionKey[chatJid] ?? false)
                            }
                        }
                    }
                }
            }
        case let .runStarted(chatJid, runId):
            let previousRunId = activeRunIdBySessionKey[chatJid]
            if let runId, !runId.isEmpty {
                activeRunIdBySessionKey[chatJid] = runId
            }
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            // Avoid wiping an already-hydrated stream_snapshot for the exact same runId.
            if !reducer.isStreaming || (runId != nil && previousRunId != nil && runId != previousRunId) {
                reducer.reset()
                reducer.start()
            } else {
                reducer.start()
            }
            reducerBySessionKey[chatJid] = reducer
        case let .agentReply(chatJid, text, runId):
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
            activeRunIdBySessionKey[chatJid] = nil
            // Server often emits `run_finished` slightly before `new_message` / `agent_reply`.
            // Promote any un-committed streamed text/steps into a synthetic reply instead of
            // blanking the screen, then reconcile with the persisted DB record on fetch.
            if var reducer = reducerBySessionKey[chatJid] {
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
                }
                reducerBySessionKey[chatJid] = reducer
            }
            if !isDemoMode, let client = apiClient {
                let (wsJid, sid) = SessionAddress.split(chatJid)
                if let sid {
                    Task {
                        if let freshMessages = try? await client.fetchMessages(workspaceJid: wsJid, sessionId: sid) {
                            let existing = messagesBySessionKey[chatJid] ?? []
                            messagesBySessionKey[chatJid] = mergeMessageLists(fresh: freshMessages, existing: existing)
                        }
                        if let followUps = try? await client.fetchFollowUps(chatJid: chatJid) {
                            followUpsBySessionKey[chatJid] = followUps
                            syncFollowUpContentIntoMessages(chatJid: chatJid, items: followUps)
                        }
                        if let ctx = try? await client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid) {
                            contextUsageBySessionKey[chatJid] = ctx
                        }
                        // Safety second pass: if a synthetic reply is still waiting for the persisted DB row
                        // (e.g. run_finished raced ahead of SQLite write), do one short follow-up sync.
                        if syntheticReplyIdBySessionKey[chatJid] != nil {
                            try? await Task.sleep(for: .milliseconds(700))
                            if let settled = try? await client.fetchMessages(workspaceJid: wsJid, sessionId: sid) {
                                let existing = messagesBySessionKey[chatJid] ?? []
                                messagesBySessionKey[chatJid] = mergeMessageLists(fresh: settled, existing: existing)
                            }
                        }
                    }
                }
            }
        case let .agentError(chatJid, message):
            activeRunIdBySessionKey[chatJid] = nil
            reducerBySessionKey[chatJid]?.finish()
            if chatJid == activeSessionKey {
                chatError = message
            }
        }
    }

    private func reconcileIncomingMessage(_ message: ChatMessage, in key: String) {
        var list = messagesBySessionKey[key] ?? []
        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = mergeMessage(incoming: message, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            return
        }

        if message.isFromMe {
            if let syntheticId = syntheticReplyIdBySessionKey[key],
               let syntheticIndex = list.lastIndex(where: { $0.id == syntheticId }),
               messagesRepresentSameAssistantReply(list[syntheticIndex], message) {
                list[syntheticIndex] = mergeMessage(incoming: message, existing: list[syntheticIndex])
                messagesBySessionKey[key] = list
                syntheticReplyIdBySessionKey[key] = nil
                return
            }

            list.append(message)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = message.id
            return
        }

        syntheticReplyIdBySessionKey[key] = nil
        unmatchedAssistantMessageIdBySessionKey[key] = nil
        list.append(message)
        messagesBySessionKey[key] = list
    }

    private func reconcileAgentReply(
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

    private func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lhsTurn = lhs.turnId, !lhsTurn.isEmpty, lhsTurn == rhs.turnId {
            return true
        }
        let lhsText = lhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsText.isEmpty && lhsText == rhsText
    }

    private func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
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
            sourceKind: incoming.sourceKind ?? existing.sourceKind,
            steps: resolvedSteps,
            attachments: resolvedAttachments
        )
    }

    /// Merge server-fetched tail messages with existing local state so:
    /// 1) in-memory streamed `steps` and `attachments` are preserved across `run_finished` / reconnect refreshes,
    /// 2) previously paginated older messages remain intact instead of being wiped by a 50-message tail fetch,
    /// 3) brand-new WebSocket messages that arrived after the REST request started are NEVER dropped.
    private func mergeMessageLists(fresh: [ChatMessage], existing: [ChatMessage]) -> [ChatMessage] {
        guard !existing.isEmpty else { return fresh }
        guard !fresh.isEmpty else { return existing }

        let byId = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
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
        let activeSyntheticIds = Set(syntheticReplyIdBySessionKey.values)

        var merged: [ChatMessage] = []
        merged.reserveCapacity(max(fresh.count, existing.count))
        var seenIds = Set<String>()
        var seenAssistantTurnIds = Set<String>()
        var seenAssistantContents = Set<String>()

        for msg in fresh {
            let resolved: ChatMessage
            if let old = byId[msg.id] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else if msg.isFromMe, let turnId = msg.turnId, !turnId.isEmpty, let old = byTurnId[turnId] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else if msg.isFromMe,
                      let old = bySyntheticContent[msg.content.trimmingCharacters(in: .whitespacesAndNewlines)] {
                resolved = mergeMessage(incoming: msg, existing: old)
            } else {
                resolved = msg
            }
            if seenIds.insert(resolved.id).inserted {
                merged.append(resolved)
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

        for old in existing {
            guard !seenIds.contains(old.id) else { continue }
            let isSynthetic = old.id.hasPrefix("reply-")

            if isSynthetic {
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

            // Preserve older paginated history AND newer WS messages that arrived during an in-flight fetch.
            if old.displayTimestamp < oldestFreshTs || old.displayTimestamp > newestFreshTs {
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
    private static func monotonicTimestamp(after latestExisting: String?) -> String {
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

    private func applyFollowUpTransitionToMessages(chatJid: String, transition: FollowUpTransition) {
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
            attachments: old.attachments
        )
        messagesBySessionKey[chatJid] = list
    }

    private func syncFollowUpContentIntoMessages(chatJid: String, items: [QueuedFollowUp]) {
        guard !items.isEmpty, var list = messagesBySessionKey[chatJid], !list.isEmpty else { return }
        let byId = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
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
                    attachments: item.attachments ?? old.attachments
                )
                changed = true
            }
        }
        if changed {
            messagesBySessionKey[chatJid] = list
        }
    }

    private func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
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

    private func normalizeServerURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    // MARK: - Interactive Full-Platform Demo Mode

    public func enterDemoMode() {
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

    private func simulateDemoReply(
        sessionKey: String,
        prompt: String,
        attachments: [OutgoingImageAttachment] = []
    ) async {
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
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "demo-tool-1", toolName: "workspace_memory_search"))
        reducerBySessionKey[sessionKey] = reducer

        try? await Task.sleep(for: .milliseconds(420))
        reducer.apply(StreamEventPayload(eventType: "tool_use_end", toolUseId: "demo-tool-1"))

        let replyChunks = [
            "已收到你的请求：**「\(prompt)」**。\n\n",
            "在当前 Demo 模式下，你可以继续体验：\n",
            "- 切换底部液态玻璃导航栏查看 **工作区 / 智能体 / 自动化 / 平台全景**\n",
            "- 进入「平台 → 外观与液态玻璃」实时切换 **Claude 暖陶土 / HappyClaw 翡翠青 / 极简石墨** 色板与衬线字体\n",
            "- 点击右上角信息按钮打开 **半屏玻璃检查器** 查看上下文用量与模型切换。",
        ]
        for chunk in replyChunks {
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: chunk))
            reducerBySessionKey[sessionKey] = reducer
            try? await Task.sleep(for: .milliseconds(220))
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
