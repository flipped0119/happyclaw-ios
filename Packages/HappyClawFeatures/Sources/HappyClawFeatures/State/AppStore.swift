import Foundation
import CryptoKit
import Observation
import os
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
@Observable
public final class AppStore {
    public enum ConnectionState: Equatable, Sendable {
        case signedOut
        case authenticating
        case connected(demo: Bool)
    }

    private static var didCleanShareFiles = false
    let windowID = UUID()
    var sharedData = HCSharedAppData()
    @ObservationIgnored var windowOwner: AppStore?

    // MARK: - Appearance, iCloud Sync & Navigation

    public var appearance: AppearancePreferences {
        didSet {
            guard !isApplyingCloudSnapshot else { return }
            appearanceUpdatedAt = Date().timeIntervalSince1970
            saveAppearance()
            pushCloudSnapshotIfEnabled()
        }
    }
    public var iCloudSyncEnabled: Bool = true {
        didSet {
            userDefaults.set(iCloudSyncEnabled, forKey: Self.iCloudSyncEnabledKey)
            if iCloudSyncEnabled, cloudSyncEngine.isAvailable {
                syncWithCloudNow(showFeedback: false)
            }
        }
    }
    public var hapticsEnabled: Bool = true {
        didSet {
            userDefaults.set(hapticsEnabled, forKey: Self.hapticsEnabledKey)
            HCHaptics.isEnabled = hapticsEnabled
        }
    }
    public var voicePreferences: HCVoicePreferences = HCVoicePreferences() {
        didSet {
            guard !isInitializing else { return }
            saveVoicePreferences()
        }
    }
    let voiceDictation = ComposerVoiceDictation()
    public var serverAudioTranscribeStatus: AudioTranscribeStatus = AudioTranscribeStatus(configured: false, model: nil)
    public var isCloudSyncAvailable: Bool {
        cloudSyncEngine.isAvailable
    }
    public var iCloudKeychainEnabled: Bool = false {
        didSet {
            userDefaults.set(iCloudKeychainEnabled, forKey: Self.iCloudKeychainEnabledKey)
            guard !isInitializing else { return }
            do {
                try keychain.setSynchronizable(iCloudKeychainEnabled)
            } catch {
                showToast("iCloud 钥匙串同步切换失败：\(error.localizedDescription)")
            }
        }
    }
    public var savedServerBookmarks: [SavedServerBookmark] = []
    public var favoriteModelKeys: [String] = []
    public var lastCloudSyncAt: Date?
    public var pendingSystemRoute: HCSystemRoute?
    public var commandPalettePresented = false
    public var commandPaletteSearchOnly = false
    public var liveActivitiesEnabled: Bool {
        get { sharedData.liveActivitiesEnabled }
        set { sharedData.liveActivitiesEnabled = newValue; userDefaults.set(newValue, forKey: "happyclaw.live_activities.v1") }
    }
    public var selectedTab: AppTab = .chat
    public var platformPath: [PlatformDestination] = []
    public var selectedPlatformDestination: PlatformDestination? = .appearance

    // MARK: - Auth & Connection

    public var connectionState: ConnectionState {
        get { sharedData.connectionState }
        set { sharedData.connectionState = newValue }
    }
    public var serverURLString: String {
        get { sharedData.serverURLString }
        set { sharedData.serverURLString = newValue }
    }
    public var currentUser: UserPublic? {
        get { sharedData.currentUser }
        set { sharedData.currentUser = newValue }
    }
    public var mfaChallenge: String?
    public var pendingPairConfirmation: HCPairConfirmation?
    public var authError: String?
    public var wsConnected: Bool {
        get { sharedData.wsConnected }
        set { sharedData.wsConnected = newValue }
    }

    // MARK: - Workspaces, Sessions & Chat

    public var workspaces: [WorkspaceGroup] {
        get { sharedData.workspaces }
        set { sharedData.workspaces = newValue }
    }
    public var sessionsByWorkspace: [String: [SessionInfo]] {
        get { sharedData.sessionsByWorkspace }
        set { sharedData.sessionsByWorkspace = newValue }
    }
    public var expandedWorkspaces: Set<String> = []
    public var selectedWorkspaceJid: String? {
        didSet { if oldValue != selectedWorkspaceJid { voiceDictation.cancel() } }
    }
    public var selectedSessionId: String? {
        didSet { if oldValue != selectedSessionId { voiceDictation.cancel() } }
    }

    public var pendingOutgoing: [String: PendingOutgoingMessage] {
        get { sharedData.pendingOutgoing }
        set { sharedData.pendingOutgoing = newValue }
    }
    public var interruptedReplyErrors: [String: String] {
        get { sharedData.interruptedReplyErrors }
        set {
            // Error history must not grow for the lifetime of a WebSocket connection.
            var order = sharedData.interruptedReplyErrorOrder.filter { newValue[$0] != nil }
            let known = Set(order)
            order.append(contentsOf: newValue.keys.filter { !known.contains($0) }.sorted())
            order = Array(order.suffix(128))
            sharedData.interruptedReplyErrorOrder = order
            sharedData.interruptedReplyErrors = Dictionary(order.compactMap { key in newValue[key].map { (key, $0) } }, uniquingKeysWith: { _, rhs in rhs })
        }
    }
    public var loadingMessageKeys: Set<String> = []
    public var isUpdatingModelSelection = false
    public var modelUpdateError: String?
    public var contextResetTarget: String?
    public var showCreateWorkspace = false
    public var loginUsername = ""
    public var loginMethod = "password"
    public var isSwitchingServer = false
    var serverSwitchAttempt = UUID()
    var pendingAuthClient: HappyClawAPIClient?
    var pendingAuthURL: URL?
    public var messagesBySessionKey: [String: [ChatMessage]] {
        get { sharedData.messagesBySessionKey }
        set { sharedData.messagesBySessionKey = newValue }
    }
    public var hasMoreMessagesBySessionKey: [String: Bool] {
        get { sharedData.hasMoreMessagesBySessionKey }
        set { sharedData.hasMoreMessagesBySessionKey = newValue }
    }
    var authoritativeMessageReconcileGenBySessionKey: [String: Int] {
        get { sharedData.authoritativeMessageReconcileGenBySessionKey }
        set { sharedData.authoritativeMessageReconcileGenBySessionKey = newValue }
    }
    public var isLoadingOlderMessages: Bool = false
    public var reducerBySessionKey: [String: StreamTurnReducer] {
        get { sharedData.reducerBySessionKey }
        set { sharedData.reducerBySessionKey = newValue }
    }
    public var followUpsBySessionKey: [String: [QueuedFollowUp]] {
        get { sharedData.followUpsBySessionKey }
        set { sharedData.followUpsBySessionKey = newValue }
    }
    public var activeRunIdBySessionKey: [String: String] {
        get { sharedData.activeRunIdBySessionKey }
        set { sharedData.activeRunIdBySessionKey = newValue }
    }
    public var turnTracesByKey: [String: TurnTraceData] {
        get { sharedData.turnTracesByKey }
        set { sharedData.turnTracesByKey = newValue }
    }
    public var turnTraceLoadingKeys: Set<String> = []
    public var turnTraceFailedKeys: Set<String> = []
    public var actingFollowUpIds: Set<String> = []
    public var contextUsageBySessionKey: [String: ContextUsage] {
        get { sharedData.contextUsageBySessionKey }
        set { sharedData.contextUsageBySessionKey = newValue }
    }
    public var filesByWorkspace: [String: [WorkspaceFileEntry]] {
        get { sharedData.filesByWorkspace }
        set { sharedData.filesByWorkspace = newValue }
    }
    public var currentFilesSubpathByWorkspace: [String: String] {
        get { sharedData.currentFilesSubpathByWorkspace }
        set { sharedData.currentFilesSubpathByWorkspace = newValue }
    }
    public var isLoadingFiles: Bool = false
    var fileBrowseRequest = UUID()
    public var modelOptionsByWorkspace: [String: [ModelOptionItem]] {
        get { sharedData.modelOptionsByWorkspace }
        set { sharedData.modelOptionsByWorkspace = newValue }
    }
    public var modelSelectionBySessionKey: [String: SessionModelSelectionState] {
        get { sharedData.modelSelectionBySessionKey }
        set { sharedData.modelSelectionBySessionKey = newValue }
    }
    public var modelSummaryBySessionKey: [String: SessionModelSummary] {
        get { sharedData.modelSummaryBySessionKey }
        set { sharedData.modelSummaryBySessionKey = newValue }
    }

    public var composerText: String = "" {
        didSet {
            guard !isApplyingCloudSnapshot, !isSwitchingSessionDraft, let key = activeSessionKey else { return }
            let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                deleteDraft(for: key)
            } else {
                draftsBySessionKey[draftKey(key)] = SyncedDraft(text: composerText, updatedAt: Date().timeIntervalSince1970)
            }
            scheduleDebouncedDraftPersistence()
        }
    }
    public var composerAttachments: [OutgoingImageAttachment] = [] {
        didSet {
            if !isSwitchingSessionDraft, let key = activeSessionKey { attachmentsBySessionKey[key] = composerAttachments }
        }
    }
    public var composerFollowUpMode: FollowUpMode = .queue
    public var scrollToBottomTrigger: Int = 0
    public var openChatDetailTrigger: Int = 0
    public var showQuickSwitcher: Bool = false
    public var pendingOpenChatDetail: Bool = false
    public var isSending: Bool = false
    public var isLoadingSessions: Bool = false
    public var isLoadingModelSelection: Bool = false
    public var modelSelectionError: String?
    public var isCreatingSession: Bool = false
    public var isUploadingFile: Bool = false
    public var isAuthenticatingPasskey: Bool = false
    public var chatError: String?
    public var inspectorPresented: Bool = false
    public var showWorkspaceFilesSheet: Bool = false
    public var pendingFilesBrowserSubpath: String = ""
    public var visibleSessionLimitByWorkspace: [String: Int] = [:]
    public static let initialSessionsPerWorkspace = 6
    public static let sessionsPageStep = 10
    public var visibleFeedLimitByFilter: [String: Int] = [:]
    public static let initialFeedPageSize = 25
    public static let feedPageStep = 25
    public var isChatKeyboardActive: Bool = false
    public var focusComposerTrigger: Int = 0
    public var workspaceWorkItemsByJid: [String: [WorkItem]] = [:]
    public var workItemsErrorByJid: [String: String] = [:]
    var workItemsTaskByJid: [String: Task<Void, Never>] = [:]
    var workItemsTrailingTaskByJid: [String: Task<Void, Never>] = [:]
    var workItemsRequestSeqByJid: [String: UInt64] = [:]
    var workItemsLastLoadedAtByJid: [String: Date] = [:]
    private static let workItemsLogger = Logger(subsystem: "io.happyclaw", category: "work-items")
    public var workItemsThrottleInterval: TimeInterval = 1.5

    // MARK: - Full Platform Domains (1:1 with HappyClaw Web)

    public var agentProfiles: [AgentProfile] {
        get { sharedData.agentProfiles }
        set { sharedData.agentProfiles = newValue }
    }
    public var automations: [AutomationItem] {
        get { sharedData.automations }
        set { sharedData.automations = newValue }
    }
    public var usageLimitWaits: [String: UsageLimitWait] {
        get { sharedData.usageLimitWaits }
        set { sharedData.usageLimitWaits = newValue }
    }
    public var runnerStates: [String: String] {
        get { sharedData.runnerStates }
        set { sharedData.runnerStates = newValue }
    }
    public var stoppingSessionKeys: Set<String> {
        get { sharedData.stoppingSessionKeys }
        set { sharedData.stoppingSessionKeys = newValue }
    }
    var interruptFallbackTasks: [String: Task<Void, Never>] {
        get { sharedData.interruptFallbackTasks }
        set { sharedData.interruptFallbackTasks = newValue }
    }
    public var workflowBusyKeys: Set<String> = []
    public var profileBindingWorkspaceJid: String?
    public var deferredSessionCreationWorkspaceJid: String?
    public var newSessionWorkspaceJid: String?
    public var isRefreshingInbox = false
    public var workItemDetailsById: [String: WorkItem] {
        get { sharedData.workItemDetailsById }
        set { sharedData.workItemDetailsById = newValue }
    }
    var deletedAutomationIds: Set<String> {
        get { sharedData.deletedAutomationIds }
        set { sharedData.deletedAutomationIds = newValue }
    }
    var automationRunEventVersions: [String: UInt64] {
        get { sharedData.automationRunEventVersions }
        set { sharedData.automationRunEventVersions = newValue }
    }
    public internal(set) var pendingBadgeEnabled = false
    public internal(set) var requestingBadgePermission = false
    @ObservationIgnored var badgePreferenceRequest = UUID()
    @ObservationIgnored var badgeAuthorization: any PendingBadgeAuthorizing = SystemPendingBadgeAuthorization()
    @ObservationIgnored var pendingBadgeScanTask: Task<Void, Never>?
    @ObservationIgnored var badgeUpdateTask: Task<Void, Never>?
    @ObservationIgnored var badgeRequestedCount: Int?
    @ObservationIgnored var badgeRequestedGeneration: UUID?
    public var automationRunsById: [String: [AutomationRunRecord]] {
        get { sharedData.automationRunsById }
        set { sharedData.automationRunsById = newValue }
    }
    public var workItems: [WorkItem] {
        get { sharedData.workItems }
        set { sharedData.workItems = newValue }
    }
    public var memoryItems: [WorkspaceMemoryItem] {
        get { sharedData.memoryItems }
        set { sharedData.memoryItems = newValue }
    }
    public var skills: [SkillItem] {
        get { sharedData.skills }
        set { sharedData.skills = newValue }
    }
    public var mcpServers: [McpServerItem] {
        get { sharedData.mcpServers }
        set { sharedData.mcpServers = newValue }
    }
    public var plugins: [PluginItem] {
        get { sharedData.plugins }
        set { sharedData.plugins = newValue }
    }
    public var channelAccounts: [ChannelAccountItem] {
        get { sharedData.channelAccounts }
        set { sharedData.channelAccounts = newValue }
    }
    public var usageSummary: UsageSummary? {
        get { sharedData.usageSummary }
        set { sharedData.usageSummary = newValue }
    }
    public var billingBalance: BillingBalance? {
        get { sharedData.billingBalance }
        set { sharedData.billingBalance = newValue }
    }
    public var monitorStatus: MonitorSystemStatus? {
        get { sharedData.monitorStatus }
        set { sharedData.monitorStatus = newValue }
    }

    public var domainErrors: [String: String] = [:]
    /// Per-session quoted reply state so switching sessions (even across compact NavigationStack pushes)
    /// can never leak a quoted message from session A into session B.
    var replyingToMessageBySessionKey: [String: ChatMessage] = [:]

    public var replyingToMessage: ChatMessage? {
        get {
            guard let key = activeSessionKey else { return nil }
            return replyingToMessageBySessionKey[key]
        }
        set {
            guard let key = activeSessionKey else { return }
            if let newValue {
                replyingToMessageBySessionKey[key] = newValue
            } else {
                replyingToMessageBySessionKey.removeValue(forKey: key)
            }
        }
    }

    public var platformToast: String?
    public var isRefreshingDomain: Bool = false
    public var isLoadingAgents: Bool = false
    public var isLoadingAutomations: Bool = false
    public var isLoadingCapabilities: Bool = false
    public var isLoadingObservability: Bool = false
    var loadedPlatformCounts: Set<PlatformDestination> = []
    var loadedMemoryWorkspaceJid: String?
    var unavailableMemoryWorkspaceJid: String?

    let keychain: any CredentialStoring
    let userDefaults: UserDefaults
    let cloudSyncEngine: CloudSyncEngine
    let urlSession: URLSession
    let enableWebSocket: Bool
    let enableMessageDiskCache: Bool
    let stateCacheRootDirectory: URL?
    // Wire session addresses remain unchanged; every in-memory map belongs to this
    // one identity and is retired synchronously before a new generation can start.
    var loginGeneration: UUID {
        get { sharedData.loginGeneration }
        set { sharedData.loginGeneration = newValue }
    }
    var identityNamespace: String {
        get { sharedData.identityNamespace }
        set { sharedData.identityNamespace = newValue }
    }
    var identityCleanupTask: Task<Void, Never>? {
        get { sharedData.identityCleanupTask }
        set { sharedData.identityCleanupTask = newValue }
    }
    var registeredAPNsToken: String? {
        get { sharedData.registeredAPNsToken }
        set { sharedData.registeredAPNsToken = newValue }
    }
    var apnsRegistrationTask: Task<APNsRegistrationResult, Never>? {
        get { sharedData.apnsRegistrationTask }
        set { sharedData.apnsRegistrationTask = newValue }
    }
    var attachmentsBySessionKey: [String: [OutgoingImageAttachment]] = [:]
    var startedRunIdsBySessionKey: [String: [String]] {
        get { sharedData.startedRunIdsBySessionKey }
        set { sharedData.startedRunIdsBySessionKey = newValue }
    }
    var sendingSessionKeys: Set<String> {
        get { sharedData.sendingSessionKeys }
        set { sharedData.sendingSessionKeys = newValue }
    }
    var draftDeletions: [String: TimeInterval] = [:]
    var bookmarkDeletions: [String: TimeInterval] = [:]
    var stateCacheDirectory: URL? {
        let root = stateCacheRootDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("happyclaw-state", isDirectory: true)
        return root?.appendingPathComponent(identityNamespace, isDirectory: true)
    }

    static func namespace(serverURL: String, username: String) -> String {
        var components = URLComponents(string: serverURL)
        let host = components?.host?.lowercased()
        let scheme = components?.scheme?.lowercased()
        components?.host = host
        components?.scheme = scheme
        let server = (components?.url?.absoluteString ?? serverURL).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let bytes = (try? JSONEncoder().encode([server, username])) ?? Data()
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // A request owns one lease. Cancellation releases it; identity retirement discards all leases.
    @ObservationIgnored var busyRequests: [ReferenceWritableKeyPath<AppStore, Bool>: Set<UUID>] = [:]

    func beginBusy(_ flag: ReferenceWritableKeyPath<AppStore, Bool>) -> UUID {
        let request = UUID()
        busyRequests[flag, default: []].insert(request)
        self[keyPath: flag] = true
        return request
    }

    func endBusy(_ flag: ReferenceWritableKeyPath<AppStore, Bool>, request: UUID, generation: UUID) {
        guard generation == loginGeneration, busyRequests[flag]?.remove(request) != nil else { return }
        self[keyPath: flag] = !(busyRequests[flag]?.isEmpty ?? true)
        if busyRequests[flag]?.isEmpty == true { busyRequests[flag] = nil }
    }

    func isCurrentGeneration(_ generation: UUID) -> Bool {
        generation == loginGeneration && !Task.isCancelled
    }

    func draftKey(_ sessionKey: String) -> String { "\(identityNamespace)::\(sessionKey)" }
    func scopedDefaultsKey(_ key: String) -> String { "\(key).\(identityNamespace)" }

    func activateIdentity(serverURL: String, username: String) {
        identityNamespace = Self.namespace(serverURL: serverURL, username: username)
        pinnedSessionsByKey = Self.loadLocalPinnedSessions(from: userDefaults, key: scopedDefaultsKey(Self.localPinnedSessionsDefaultsKey))
        if URL(string: serverURL)?.scheme != "demo" {
            draftsBySessionKey = migratingLegacyDrafts(draftsBySessionKey)
            saveLocalDrafts()
            pushCloudSnapshotIfEnabled()
        }
        expandedWorkspaces = Set(userDefaults.stringArray(forKey: scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey)) ?? [])
        favoriteModelKeys = userDefaults.stringArray(forKey: scopedDefaultsKey(Self.favoriteModelsDefaultsKey)) ?? []
    }
    let refreshCoalescer = HCCoalescedRefresh()
    var backgroundWarmupTask: Task<Void, Never>?
    @ObservationIgnored var tracePrefetchTask: Task<Void, Never>?
    /// Cross-workspace inbox sweep started on foreground resume; at most one runs at a time.
    var foregroundInboxTask: Task<Void, Never>?
    var socketSyncTasks: [UUID: Task<Void, Never>] = [:]
    var pendingStreamDeltas: [String: [StreamEventPayload]] {
        get { sharedData.pendingStreamDeltas }
        set { sharedData.pendingStreamDeltas = newValue }
    }
    var streamFlushTask: Task<Void, Never>?
    var lastStreamFlushAt: TimeInterval {
        get { sharedData.lastStreamFlushAt }
        set { sharedData.lastStreamFlushAt = newValue }
    }
    var apiClient: HappyClawAPIClient? {
        get { sharedData.apiClient }
        set { sharedData.apiClient = newValue }
    }
    var wsClient: HappyClawWebSocketClient? {
        get { sharedData.wsClient }
        set { sharedData.wsClient = newValue }
    }
    @ObservationIgnored var wsListenerTask: Task<Void, Never>?
    @ObservationIgnored var messageCacheHydrateTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var messageCachePersistTasks: [String: Task<Void, Never>] = [:]
    var lastAppActiveRefreshAt: ContinuousClock.Instant?
    var draftSaveTask: Task<Void, Never>?
    var cloudObserver: (any NSObjectProtocol)?
    var passkeyCoordinator: PasskeyAuthCoordinator?
    var isInitializing = true
    var isApplyingCloudSnapshot = false
    public var cloudSyncedCrashSummary: String?
    let cloudStore: any KeyValueCloudStoring
    var isSwitchingSessionDraft = false
    var appearanceUpdatedAt: TimeInterval = 0
    var selectionUpdatedAt: TimeInterval = 0
    var draftsBySessionKey: [String: SyncedDraft] = [:]
    var syntheticReplyIdBySessionKey: [String: String] {
        get { sharedData.syntheticReplyIdBySessionKey }
        set { sharedData.syntheticReplyIdBySessionKey = newValue }
    }
    var unmatchedAssistantMessageIdBySessionKey: [String: String] {
        get { sharedData.unmatchedAssistantMessageIdBySessionKey }
        set { sharedData.unmatchedAssistantMessageIdBySessionKey = newValue }
    }
    var pinnedSessionsByKey: [String: SyncedSessionPin] {
        get { sharedData.pinnedSessionsByKey }
        set { sharedData.pinnedSessionsByKey = newValue }
    }
    var modelSelectionRequestGenBySessionKey: [String: Int] {
        get { sharedData.modelSelectionRequestGenBySessionKey }
        set { sharedData.modelSelectionRequestGenBySessionKey = newValue }
    }
    /// Sessions whose message list has been authoritatively confirmed by server REST/reset/delete.
    /// Prevents late background disk-cache reads from overwriting an authoritative empty or updated session.
    var serverConfirmedSessions: Set<String> = []
    /// Per-session message IDs populated from unconfirmed disk-cache SWR placeholders.
    /// On first authoritative REST response, only stale placeholder IDs absent from the server page
    /// are pruned while in-flight WebSocket messages that arrived during hydration stay intact.
    var cachePlaceholderIdsBySessionKey: [String: Set<String>] = [:]
    static let appearanceDefaultsKey = "happyclaw.ios.appearance.v1"
    static let appearanceUpdatedAtDefaultsKey = "happyclaw.ios.appearance_updated_at.v1"
    static let hapticsEnabledKey = "happyclaw.ios.haptics_enabled.v1"
    static let iCloudSyncEnabledKey = "happyclaw.ios.icloud_sync_enabled.v1"
    static let iCloudKeychainEnabledKey = "happyclaw.ios.icloud_keychain_enabled.v1"
    static let bookmarksDefaultsKey = "happyclaw.ios.server_bookmarks.v1"
    static let favoriteModelsDefaultsKey = "happyclaw.ios.favorite_models.v1"
    static let localDraftsDefaultsKey = "happyclaw.ios.local_drafts.v1"
    static let localPinnedSessionsDefaultsKey = "happyclaw.ios.local_pinned_sessions.v1"
    static let expandedWorkspacesDefaultsKey = "happyclaw.ios.expanded_workspaces.v1"
    static let lastWorkspaceDefaultsKey = "happyclaw.ios.last_workspace.v1"
    static let lastSessionDefaultsKey = "happyclaw.ios.last_session.v1"

    public init(
        keychain: any CredentialStoring = KeychainStore(),
        userDefaults: UserDefaults = .standard,
        cloudStore: any KeyValueCloudStoring = UbiquitousKeyValueStoreAdapter(),
        urlSession: URLSession = HappyClawAPIClient.defaultSession,
        stateCacheDirectory: URL? = nil,
        autoRestore: Bool = true,
        enableWebSocket: Bool = true,
        enableMessageDiskCache: Bool? = nil,
        windowOwner: AppStore? = nil
    ) {
        self.windowOwner = windowOwner
        if let windowOwner { self.sharedData = windowOwner.sharedData }
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.cloudStore = cloudStore
        self.cloudSyncEngine = CloudSyncEngine(store: cloudStore)
        self.urlSession = urlSession
        self.stateCacheRootDirectory = stateCacheDirectory
        self.enableWebSocket = enableWebSocket
        self.enableMessageDiskCache = enableMessageDiskCache ?? (stateCacheDirectory != nil || autoRestore)
        self.appearance = Self.loadAppearance(from: userDefaults)
        self.appearanceUpdatedAt = userDefaults.double(forKey: Self.appearanceUpdatedAtDefaultsKey)
        if userDefaults.object(forKey: Self.hapticsEnabledKey) != nil {
            self.hapticsEnabled = userDefaults.bool(forKey: Self.hapticsEnabledKey)
        } else {
            self.hapticsEnabled = true
        }
        self.pendingBadgeEnabled = userDefaults.bool(forKey: "happyclaw.pending_badge_enabled.v1")
        HCHaptics.isEnabled = self.hapticsEnabled
        if !cloudStore.isAvailable {
            self.iCloudSyncEnabled = false
        } else if userDefaults.object(forKey: Self.iCloudSyncEnabledKey) != nil {
            self.iCloudSyncEnabled = userDefaults.bool(forKey: Self.iCloudSyncEnabledKey)
        }
        if userDefaults.object(forKey: Self.iCloudKeychainEnabledKey) != nil {
            self.iCloudKeychainEnabled = userDefaults.bool(forKey: Self.iCloudKeychainEnabledKey)
        } else {
            self.iCloudKeychainEnabled = keychain.isSynchronizableStored
        }
        self.savedServerBookmarks = Self.loadBookmarks(from: userDefaults)
        self.favoriteModelKeys = userDefaults.stringArray(forKey: scopedDefaultsKey(Self.favoriteModelsDefaultsKey)) ?? []
        self.voicePreferences = Self.loadVoicePreferences(from: userDefaults)
        self.draftsBySessionKey = Self.loadLocalDrafts(from: userDefaults)
        self.draftDeletions = (userDefaults.dictionary(forKey: "happyclaw.draft_deletions.v1") as? [String: TimeInterval]) ?? [:]
        self.bookmarkDeletions = (userDefaults.dictionary(forKey: "happyclaw.bookmark_deletions.v1") as? [String: TimeInterval]) ?? [:]
        self.liveActivitiesEnabled = userDefaults.bool(forKey: "happyclaw.live_activities.v1")
        self.isInitializing = false

        sharedData.windows.removeAll { $0.value == nil }
        sharedData.windows.append(HCWeakWindow(self))
        guard windowOwner == nil else { return }
        if !Self.didCleanShareFiles {
            Self.didCleanShareFiles = true
            let generation = loginGeneration
            Task {
                do { try await Task.detached(priority: .utility) { try ShareFiles.cleanExpired() }.value }
                catch {
                    guard isCurrentGeneration(generation) else { return }
                    showToast("清理过期分享文件失败：\(error.localizedDescription)")
                }
            }
        }
        if self.iCloudSyncEnabled && cloudStore.isAvailable {
            syncWithCloudNow(showFeedback: false)
        }
        installCloudSyncObserver()
        wireAPNsCallbacks()
        if enableWebSocket {
            HCNetworkPathMonitor.shared.start { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.handleAppDidBecomeActive()
                }
            }
        }

        if autoRestore {
            if ProcessInfo.processInfo.arguments.contains("--demo") {
                enterDemoMode()
            } else {
                restoreSavedSession()
            }
        }
    }

    deinit {
        wsListenerTask?.cancel()
        tracePrefetchTask?.cancel()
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
        let raw = (messagesBySessionKey[key] ?? []) + pendingOutgoing.values
            .filter { $0.sessionKey == key }
            .map { $0.message(sender: currentUser?.id ?? "me", senderName: currentUser?.displayName ?? "我") }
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
        "\(identityNamespace)::\(chatJid)::\(turnId)"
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

    public func isSessionStopping(workspaceJid: String, sessionId: String) -> Bool {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        return stoppingSessionKeys.contains(key)
    }

    public func isSessionRunning(workspaceJid: String, sessionId: String) -> Bool {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        if let reducer = reducerBySessionKey[key] {
            if reducer.isInterrupted { return false }
            if reducer.isStreaming { return true }
        }
        if runnerStates[key] == "running" { return true }
        if runnerStates[key] == "idle" { return false }
        if let session = sessionsByWorkspace[workspaceJid]?.first(where: { $0.id == sessionId }) {
            return session.isRunning
        }
        return false
    }

    public var isActiveSessionRunning: Bool {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return false }
        return isSessionRunning(workspaceJid: wsJid, sessionId: sid)
    }

    public var isActiveSessionStopping: Bool {
        guard let key = activeSessionKey else { return false }
        return stoppingSessionKeys.contains(key)
    }

    public var runningSessions: [(workspace: WorkspaceGroup, session: SessionInfo)] {
        workspaces.flatMap { ws in
            (sessionsByWorkspace[ws.jid] ?? [])
                .filter { isSessionRunning(workspaceJid: ws.jid, sessionId: $0.id) }
                .map { (workspace: ws, session: $0) }
        }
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
            return isDemoMode ? HappyClawFixtures.modelOptions : (modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? [])
        }
        let list = modelOptionsByWorkspace[wsJid] ?? []
        if !list.isEmpty {
            return list
        }
        if isDemoMode {
            return HappyClawFixtures.modelOptions
        }
        return modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? []
    }

    public var activeFiles: [WorkspaceFileEntry] {
        guard let wsJid = selectedWorkspaceJid else { return [] }
        return filesByWorkspace[wsJid] ?? []
    }

    /// Root-level file list scoped strictly to the active `(workspaceJid, sessionId)` for `@`
    /// composer autocomplete, isolated from the Inspector file browser's `currentFilesSubpath`.
    public var activeAutocompleteFiles: [WorkspaceFileEntry] {
        if isDemoMode { return HappyClawFixtures.files }
        guard let key = activeSessionKey else { return [] }
        return sharedData.autocompleteRootFilesBySessionKey[key] ?? []
    }

    public var isLoadingActiveAutocompleteFiles: Bool {
        guard let key = activeSessionKey else { return false }
        return sharedData.loadingAutocompleteFileKeys.contains(key)
    }

    public func loadAutocompleteRootFilesForActiveSession() async {
        let generation = loginGeneration
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId, let key = activeSessionKey else { return }
        if isDemoMode {
            sharedData.autocompleteRootFilesBySessionKey[key] = HappyClawFixtures.files
            return
        }
        guard let client = apiClient else { return }
        guard !sharedData.loadingAutocompleteFileKeys.contains(key) else { return }
        let request = UUID()
        sharedData.autocompleteFileRequestsBySessionKey[key] = request
        sharedData.loadingAutocompleteFileKeys.insert(key)
        defer {
            if self.loginGeneration == generation, sharedData.autocompleteFileRequestsBySessionKey[key] == request {
                sharedData.loadingAutocompleteFileKeys.remove(key)
            }
        }
        do {
            let entries = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: "")
            guard self.isCurrentGeneration(generation),
                  sharedData.autocompleteFileRequestsBySessionKey[key] == request
            else { return }
            sharedData.autocompleteRootFilesBySessionKey[key] = entries
        } catch {
            // Autocomplete file loading is opportunistic; never clobber chatError or Inspector state.
        }
    }

    /// Conservative permission check for destructive `interrupt_and_run` follow-up actions.
    /// Shared/read-only workspaces default to non-interruptible (`steer` only) unless ownership or
    /// explicit modification permission is confirmed. On older servers that omit `canModify`/`isOwner`/`ownerId`,
    /// non-home non-admin workspaces safely degrade to `steer` only.
    public var canInterruptActiveWorkspaceRun: Bool {
        if isDemoMode { return true }
        guard let workspace = selectedWorkspace else { return false }
        if workspace.readOnly == true { return false }
        if let canModify = workspace.canModify { return canModify }
        let isAdmin = currentUser?.role == "admin"
        if let isOwner = workspace.isOwner { return isOwner || isAdmin }
        if let ownerId = workspace.ownerId, let userId = currentUser?.id {
            return ownerId == userId || isAdmin
        }
        return workspace.isMyHome == true || isAdmin
    }

    /// Ephemeral local-only messages (`reply-*` streaming syntheses, `local-*` fallback sends, or
    /// `pending-*` optimistic bubbles) must never be written to the on-disk SWR cache so they cannot
    /// survive across launches or duplicate persisted server rows.
    static func isEphemeralMessage(_ message: ChatMessage) -> Bool {
        message.id.hasPrefix("reply-") || message.id.hasPrefix("local-") || message.id.hasPrefix("pending-")
    }

    func sessionMessagesCacheKey(for sessionKey: String) -> String {
        let host = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let userId = currentUser?.id ?? currentUser?.username ?? ""
        let scoped = "\(identityNamespace)|\(host)|\(userId)|\(sessionKey)"
        let digest = SHA256.hash(data: Data(scoped.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "session_messages_\(digest)"
    }

    func messageCacheKey(for sessionKey: String) -> String? {
        sessionMessagesCacheKey(for: sessionKey)
    }

    /// Reconciles an authoritative server message page against current in-memory state.
    /// - Prunes ONLY stale IDs that came from an unconfirmed disk-cache SWR placeholder and are
    ///   absent from the server page (so cleared histories and deleted messages never resurrect).
    /// - Preserves any in-flight WebSocket messages or optimistic `pending-*` bubbles that arrived
    ///   while the REST hydration request was in flight, then merges cleanly via `mergeMessageLists`.
    func reconcileServerMessages(
        fresh: [ChatMessage],
        existing: [ChatMessage],
        for sessionKey: String
    ) -> [ChatMessage] {
        let placeholderIds = cachePlaceholderIdsBySessionKey.removeValue(forKey: sessionKey) ?? []
        serverConfirmedSessions.insert(sessionKey)

        let freshIds = Set(fresh.map(\.id))
        let prunedExisting = existing.filter { msg in
            if placeholderIds.contains(msg.id) && !freshIds.contains(msg.id) {
                return false
            }
            return true
        }
        if fresh.isEmpty {
            return prunedExisting
        }
        return mergeMessageLists(fresh: fresh, existing: prunedExisting)
    }

    func markAuthoritativeMessageReconcile(for sessionKey: String) {
        authoritativeMessageReconcileGenBySessionKey[sessionKey, default: 0] &+= 1
        messageCacheHydrateTasks.removeValue(forKey: sessionKey)?.cancel()
    }

    func hydrateCachedMessagesAsync(
        for sessionKey: String,
        loader: (@Sendable (String, URL?) async -> [ChatMessage]?)? = nil
    ) async {
        guard !isDemoMode else { return }
        guard loader != nil || enableMessageDiskCache else { return }
        // Only hydrate sessions not yet populated in memory (`nil`).
        // Authoritatively reconciled empty sessions hold `[]` (non-nil) and must never resurrect disk snapshots.
        guard messagesBySessionKey[sessionKey] == nil else { return }
        let generation = loginGeneration
        let reconcileGen = authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0
        let cacheKey = sessionMessagesCacheKey(for: sessionKey)
        let directory = stateCacheDirectory
        let cached: [ChatMessage]?
        if let loader {
            cached = await loader(cacheKey, directory)
        } else {
            cached = await HCStateCache.loadAsync(
                cacheKey,
                as: [ChatMessage].self,
                in: directory
            )
        }
        guard let cached else { return }
        guard isCurrentGeneration(generation), !Task.isCancelled else { return }
        guard (authoritativeMessageReconcileGenBySessionKey[sessionKey] ?? 0) == reconcileGen else { return }
        guard messagesBySessionKey[sessionKey] == nil else { return }
        let persistedOnly = cached.filter { !Self.isEphemeralMessage($0) }
        guard !persistedOnly.isEmpty else { return }
        cachePlaceholderIdsBySessionKey[sessionKey] = Set(persistedOnly.map(\.id))
        messagesBySessionKey[sessionKey] = persistedOnly
        if activeSessionKey == sessionKey {
            requestScrollToBottom()
        }
    }

    @discardableResult
    func scheduleHydrateCachedMessages(for sessionKey: String) -> Task<Void, Never>? {
        guard !isDemoMode, enableMessageDiskCache else { return nil }
        guard messagesBySessionKey[sessionKey] == nil else { return nil }
        messageCacheHydrateTasks[sessionKey]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.hydrateCachedMessagesAsync(for: sessionKey)
            guard !Task.isCancelled else { return }
            self.messageCacheHydrateTasks[sessionKey] = nil
        }
        messageCacheHydrateTasks[sessionKey] = task
        return task
    }

    @discardableResult
    func hydrateCachedMessagesIfNeeded(for sessionKey: String) -> Task<Void, Never>? {
        guard !isDemoMode,
              enableMessageDiskCache,
              !serverConfirmedSessions.contains(sessionKey),
              (messagesBySessionKey[sessionKey] ?? []).isEmpty else { return nil }
        return scheduleHydrateCachedMessages(for: sessionKey)
    }

    func persistCachedMessages(for sessionKey: String) {
        guard !isDemoMode, enableMessageDiskCache else { return }
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        let messages = (messagesBySessionKey[sessionKey] ?? []).filter { !Self.isEphemeralMessage($0) }
        let snapshot = Array(messages.suffix(100))
        if snapshot.isEmpty {
            evictCachedMessages(for: sessionKey)
            return
        }
        HCStateCache.saveIfChanged(
            sessionMessagesCacheKey(for: sessionKey),
            value: snapshot,
            in: stateCacheDirectory
        )
    }

    func schedulePersistCachedMessages(for sessionKey: String, delay: Duration = .milliseconds(450)) {
        guard !isDemoMode, enableMessageDiskCache else { return }
        let generation = loginGeneration
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.isCurrentGeneration(generation) else { return }
            self.messageCachePersistTasks[sessionKey] = nil
            self.persistCachedMessages(for: sessionKey)
        }
    }

    func evictCachedMessages(for sessionKey: String) {
        messageCachePersistTasks[sessionKey]?.cancel()
        messageCachePersistTasks[sessionKey] = nil
        guard enableMessageDiskCache else { return }
        HCStateCache.remove(sessionMessagesCacheKey(for: sessionKey), in: stateCacheDirectory)
    }

    // MARK: - Persistence

    static func loadAppearance(from defaults: UserDefaults) -> AppearancePreferences {
        guard let data = defaults.data(forKey: appearanceDefaultsKey),
              let decoded = try? JSONDecoder().decode(AppearancePreferences.self, from: data)
        else {
            return AppearancePreferences()
        }
        return decoded
    }

    func saveAppearance() {
        if let data = try? JSONEncoder().encode(appearance) {
            userDefaults.set(data, forKey: Self.appearanceDefaultsKey)
        }
        if appearanceUpdatedAt > 0 {
            userDefaults.set(appearanceUpdatedAt, forKey: Self.appearanceUpdatedAtDefaultsKey)
        }
    }

    static func loadBookmarks(from defaults: UserDefaults) -> [SavedServerBookmark] {
        guard let data = defaults.data(forKey: bookmarksDefaultsKey),
              let decoded = try? JSONDecoder().decode([SavedServerBookmark].self, from: data)
        else {
            return []
        }
        return decoded
    }

    func saveBookmarksLocally() {
        bookmarkDeletions = CloudSyncEngine.normalize(CloudSyncSnapshot(bookmarkDeletions: bookmarkDeletions)).bookmarkDeletions ?? [:]
        userDefaults.set(bookmarkDeletions, forKey: "happyclaw.bookmark_deletions.v1")
        if let data = try? JSONEncoder().encode(savedServerBookmarks) {
            userDefaults.set(data, forKey: Self.bookmarksDefaultsKey)
        }
    }

    func recordServerBookmark(serverURL: String, username: String) {
        let entry = SavedServerBookmark(
            serverURL: serverURL,
            username: username,
            lastUsedAt: Date().timeIntervalSince1970
        )
        savedServerBookmarks.removeAll { $0.serverURL.lowercased() == serverURL.lowercased() }
        savedServerBookmarks.insert(entry, at: 0)
        if savedServerBookmarks.count > CloudSyncEngine.maxBookmarks {
            savedServerBookmarks = Array(savedServerBookmarks.prefix(CloudSyncEngine.maxBookmarks))
        }
        saveBookmarksLocally()
        pushCloudSnapshotIfEnabled()
    }

    public func removeServerBookmark(_ bookmark: SavedServerBookmark) {
        bookmarkDeletions[bookmark.id] = Date().timeIntervalSince1970
        savedServerBookmarks.removeAll { $0.id == bookmark.id }
        saveBookmarksLocally()
        pushCloudSnapshotIfEnabled()
    }

    public struct PinnedSessionEntry: Identifiable, Sendable {
        public var id: String { "\(workspace.jid)#agent:\(session.id)" }
        public let workspace: WorkspaceGroup
        public let session: SessionInfo
    }

    /// Cross-workspace pinned sessions ordered by newest `pinnedAt` first so pinned chats
    /// stay immediately reachable even when their parent workspace section is collapsed.
    public var pinnedSessionEntries: [PinnedSessionEntry] {
        var entries: [PinnedSessionEntry] = []
        for ws in workspaces {
            for session in (sessionsByWorkspace[ws.jid] ?? []) where session.isPinned {
                entries.append(PinnedSessionEntry(workspace: ws, session: session))
            }
        }
        return entries.sorted { lhs, rhs in
            let lp = lhs.session.pinnedAt ?? ""
            let rp = rhs.session.pinnedAt ?? ""
            if lp != rp { return lp > rp }
            let lt = lhs.session.lastActiveAt ?? lhs.session.createdAt
            let rt = rhs.session.lastActiveAt ?? rhs.session.createdAt
            if lt != rt { return lt > rt }
            return lhs.id < rhs.id
        }
    }

    func currentLocalSnapshot() -> CloudSyncSnapshot {
        CloudSyncSnapshot(
            appearance: appearance,
            appearanceUpdatedAt: appearanceUpdatedAt,
            bookmarks: savedServerBookmarks,
            drafts: draftsBySessionKey,
            draftDeletions: draftDeletions,
            bookmarkDeletions: bookmarkDeletions,
            pinnedSessions: Dictionary(pinnedSessionsByKey.map { (draftKey($0.key), $0.value) }, uniquingKeysWith: { _, latest in latest }),
            lastWorkspaceJid: nil,
            lastSessionId: nil,
            selectionUpdatedAt: selectionUpdatedAt
        )
    }

    func scheduleDebouncedDraftPersistence() {
        saveLocalDrafts()
        guard !isDemoMode, iCloudSyncEnabled, cloudSyncEngine.isAvailable else { return }
        draftSaveTask?.cancel()
        let generation = loginGeneration
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.pushCloudSnapshotIfEnabled()
        }
    }

    func pushCloudSnapshotIfEnabled() {
        guard iCloudSyncEnabled, cloudSyncEngine.isAvailable, !isInitializing, !isApplyingCloudSnapshot else { return }
        let local = currentLocalSnapshot()
        var merged = cloudSyncEngine.loadRemoteSnapshot().map { CloudSyncEngine.merge(local: local, remote: $0) } ?? local
        merged.drafts = migratingLegacyDrafts(merged.drafts)
        let normalized = cloudSyncEngine.saveSnapshot(merged)
        draftDeletions = normalized.draftDeletions ?? [:]
        bookmarkDeletions = normalized.bookmarkDeletions ?? [:]
        savedServerBookmarks = normalized.bookmarks
        draftsBySessionKey = normalized.drafts
        saveLocalDrafts()
        saveBookmarksLocally()
        lastCloudSyncAt = Date()
    }

    public func syncWithCloudNow(showFeedback: Bool = true) {
        guard iCloudSyncEnabled, cloudSyncEngine.isAvailable else {
            if showFeedback && !cloudSyncEngine.isAvailable {
                showToast("当前构建未启用 iCloud 同步权限")
            }
            return
        }
        let local = currentLocalSnapshot()
        var merged: CloudSyncSnapshot
        if let remote = cloudSyncEngine.loadRemoteSnapshot() {
            merged = CloudSyncEngine.merge(local: local, remote: remote)
        } else {
            merged = CloudSyncEngine.normalize(local)
        }

        merged.drafts = migratingLegacyDrafts(merged.drafts)
        isApplyingCloudSnapshot = true
        if let mergedAppearance = merged.appearance {
            appearance = mergedAppearance
            appearanceUpdatedAt = merged.appearanceUpdatedAt
            saveAppearance()
        }
        draftDeletions = merged.draftDeletions ?? [:]
        bookmarkDeletions = merged.bookmarkDeletions ?? [:]
        savedServerBookmarks = merged.bookmarks
        saveBookmarksLocally()
        draftsBySessionKey = merged.drafts
        let previousPins = pinnedSessionsByKey
        pinnedSessionsByKey = pinsForCurrentIdentity(merged.pinnedSessions)
        saveLocalPinnedSessions()
        applySyncedSessionPinsToLoadedSessions(previousPins: previousPins, mergedPins: pinnedSessionsByKey)
        selectionUpdatedAt = merged.selectionUpdatedAt
        if !isDemoMode, let key = activeSessionKey {
            composerText = draftsBySessionKey[draftKey(key)]?.text ?? ""
        }
        isApplyingCloudSnapshot = false
        saveLocalDrafts()

        _ = cloudSyncEngine.saveSnapshot(merged)
        lastCloudSyncAt = Date()
        if showFeedback {
            showToast("已完成 iCloud 同步")
        }
    }

    static func loadLocalDrafts(from defaults: UserDefaults) -> [String: SyncedDraft] {
        guard let data = defaults.data(forKey: localDraftsDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: SyncedDraft].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Claim legacy drafts once an identity is known; preserve newer scoped edits.
    func migratingLegacyDrafts(_ drafts: [String: SyncedDraft]) -> [String: SyncedDraft] {
        guard identityNamespace != "signed-out", !isDemoMode else { return drafts }
        var migrated = drafts
        for (key, draft) in drafts {
            let prefix = key.components(separatedBy: "::").first ?? ""
            let isScoped = key.contains("::") && prefix.utf8.count == 64
                && prefix.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
            guard !isScoped else { continue }
            let scopedKey = draftKey(key)
            if draft.updatedAt > (migrated[scopedKey]?.updatedAt ?? -.infinity) {
                migrated[scopedKey] = draft
            }
            migrated.removeValue(forKey: key)
        }
        return migrated
    }

    func deleteDraft(for sessionKey: String) {
        let key = draftKey(sessionKey)
        draftDeletions[key] = Date().timeIntervalSince1970
        draftsBySessionKey.removeValue(forKey: key)
    }

    func saveLocalDrafts() {
        let normalized = CloudSyncEngine.normalize(CloudSyncSnapshot(drafts: draftsBySessionKey, draftDeletions: draftDeletions))
        draftDeletions = normalized.draftDeletions ?? [:]
        userDefaults.set(draftDeletions, forKey: "happyclaw.draft_deletions.v1")
        draftsBySessionKey = normalized.drafts
        if let data = try? JSONEncoder().encode(normalized.drafts) {
            userDefaults.set(data, forKey: Self.localDraftsDefaultsKey)
        }
    }

    static func loadLocalPinnedSessions(from defaults: UserDefaults, key: String) -> [String: SyncedSessionPin] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: SyncedSessionPin].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Unscoped #20 pin records have no server/account ownership. Keep them in KVS for
    /// old clients, but rebuild this identity's pins from the authoritative server.
    func pinsForCurrentIdentity(_ pins: [String: SyncedSessionPin]) -> [String: SyncedSessionPin] {
        let prefix = identityNamespace + "::"
        return Dictionary(pins.compactMap { key, value in
            key.hasPrefix(prefix) ? (String(key.dropFirst(prefix.count)), value) : nil
        }, uniquingKeysWith: { _, latest in latest })
    }

    func saveLocalPinnedSessions() {
        let normalized = CloudSyncEngine.normalize(CloudSyncSnapshot(pinnedSessions: pinnedSessionsByKey)).pinnedSessions
        pinnedSessionsByKey = normalized
        if let data = try? JSONEncoder().encode(normalized) {
            userDefaults.set(data, forKey: scopedDefaultsKey(Self.localPinnedSessionsDefaultsKey))
        }
    }

    /// Updates local & iCloud pin cache from authoritative HappyClaw server session payloads
    /// so changes made on Web or IM never get clobbered by stale iCloud KVS entries.
    /// Only persists meaningful entries: active pins (`session.isPinned == true`) or unpin tombstones
    /// for sessions already tracked locally, preventing >100-session KVS eviction churn.
    @discardableResult
    func reconcileServerSessionPins(
        workspaceJid: String,
        sessions: [SessionInfo],
        pushCloud: Bool = true
    ) -> Bool {
        guard !isDemoMode else { return false }
        let now = Date().timeIntervalSince1970
        var didMutate = false
        for session in sessions {
            let key = "\(workspaceJid)#agent:\(session.id)"
            let existing = pinnedSessionsByKey[key]
            // Never record brand-new unpinned sessions (avoids polluting KVS cap & eviction loops).
            if existing == nil && !session.isPinned {
                continue
            }
            if existing == nil || existing?.pinned != session.isPinned || existing?.pinnedAt != session.pinnedAt {
                let nextUpdatedAt = max(now, (existing?.updatedAt ?? 0) + 0.001)
                pinnedSessionsByKey[key] = SyncedSessionPin(
                    pinned: session.isPinned,
                    pinnedAt: session.pinnedAt,
                    updatedAt: nextUpdatedAt
                )
                didMutate = true
            }
        }
        if didMutate {
            saveLocalPinnedSessions()
            if pushCloud {
                pushCloudSnapshotIfEnabled()
            }
        }
        return didMutate
    }

    /// Reconciles cloud-synced session pins into loaded workspace sessions for local display ONLY.
    /// The HappyClaw server is the single authoritative source of truth for session pins:
    /// KVS merge NEVER writes back to the server via `setSessionPinned` (so stale KVS snapshots on a
    /// freshly installed or cache-hydrated device can never overwrite changes made on Web or IM).
    /// Only explicit user taps in `togglePinSession` mutate server state.
    func applySyncedSessionPinsToLoadedSessions(
        previousPins: [String: SyncedSessionPin],
        mergedPins: [String: SyncedSessionPin]
    ) {
        for (wsJid, sessions) in sessionsByWorkspace {
            var changed = false
            let nextSessions = sessions.map { session -> SessionInfo in
                let key = "\(wsJid)#agent:\(session.id)"
                guard let pin = mergedPins[key] else { return session }
                let prevUpdatedAt = previousPins[key]?.updatedAt ?? 0
                guard pin.updatedAt > prevUpdatedAt else { return session }
                if session.isPinned != pin.pinned {
                    changed = true
                    return session.withPinnedAt(pin.pinned ? (pin.pinnedAt ?? ISO8601DateFormatter().string(from: Date())) : nil)
                }
                return session
            }
            if changed {
                sessionsByWorkspace[wsJid] = SessionOrdering.sort(nextSessions)
            }
        }
    }

    public func toggleWorkspaceExpanded(_ workspaceJid: String) {
        if expandedWorkspaces.contains(workspaceJid) {
            expandedWorkspaces.remove(workspaceJid)
        } else {
            expandedWorkspaces.insert(workspaceJid)
            if !isDemoMode, (sessionsByWorkspace[workspaceJid]?.isEmpty ?? true) {
                let generation = loginGeneration
                Task {
                    guard isCurrentGeneration(generation) else { return }
                    await refreshSessions(workspaceJid: workspaceJid)
                }
            }
        }
        userDefaults.set(Array(expandedWorkspaces), forKey: scopedDefaultsKey(Self.expandedWorkspacesDefaultsKey))
    }

    public func isWorkspaceExpanded(_ workspaceJid: String) -> Bool {
        expandedWorkspaces.contains(workspaceJid)
    }

    public func visibleSessionLimit(for workspaceJid: String) -> Int {
        visibleSessionLimitByWorkspace[workspaceJid] ?? Self.initialSessionsPerWorkspace
    }

    public func showMoreSessions(in workspaceJid: String) {
        let current = visibleSessionLimit(for: workspaceJid)
        visibleSessionLimitByWorkspace[workspaceJid] = current + Self.sessionsPageStep
    }

    public func collapseSessionsPage(in workspaceJid: String) {
        visibleSessionLimitByWorkspace[workspaceJid] = Self.initialSessionsPerWorkspace
    }

    public func visibleFeedLimit(for filterKey: String) -> Int {
        visibleFeedLimitByFilter[filterKey] ?? Self.initialFeedPageSize
    }

    public func loadMoreFeedSessions(for filterKey: String, totalCount: Int? = nil) {
        let current = visibleFeedLimit(for: filterKey)
        let next = current + Self.feedPageStep
        if let totalCount {
            visibleFeedLimitByFilter[filterKey] = min(max(totalCount, Self.initialFeedPageSize), next)
        } else {
            visibleFeedLimitByFilter[filterKey] = next
        }
    }

    public func resetFeedPagination(for filterKey: String? = nil) {
        if let filterKey {
            visibleFeedLimitByFilter.removeValue(forKey: filterKey)
        } else {
            visibleFeedLimitByFilter = [:]
        }
    }

    /// Computes the visible page slice for a conversation feed.
    /// Searches always return every matching item so pagination never hides search hits.
    public func paginatedFeedItems<T>(_ items: [T], filterKey: String, isSearching: Bool) -> (visible: [T], remaining: Int) {
        guard !isSearching else { return (items, 0) }
        let limit = visibleFeedLimit(for: filterKey)
        let visible = Array(items.prefix(limit))
        return (visible, max(0, items.count - visible.count))
    }

    /// Delegated background work items belonging to the currently selected multi-task session.
    public var activeSessionDelegations: [WorkItem] {
        guard let ws = selectedWorkspace,
              ws.workMode == "multi",
              currentUser?.role != "guest",
              let sessionId = selectedSessionId else {
            return []
        }
        let items = workspaceWorkItemsByJid[ws.jid] ?? []
        let personWroteAt = HCMultiTaskDelegationPolicy.lastPersonMessageAt(in: activeMessages)
        return HCMultiTaskDelegationPolicy.sessionDelegations(
            items: items,
            sessionId: sessionId,
            personWroteAt: personWroteAt
        )
    }

    /// Fetches delegated/team work items for a multi-task workspace with leading + trailing-edge
    /// throttling, in-flight cancellation, sequence-guarded out-of-order rejection, and explicit error handling.
    public func loadWorkspaceWorkItems(workspaceJid: String, force: Bool = false) async {
        guard currentUser?.role != "guest",
              let ws = workspaces.first(where: { $0.jid == workspaceJid }),
              ws.workMode == "multi" else {
            workItemsTaskByJid[workspaceJid]?.cancel()
            workItemsTaskByJid[workspaceJid] = nil
            workItemsTrailingTaskByJid[workspaceJid]?.cancel()
            workItemsTrailingTaskByJid[workspaceJid] = nil
            workItemsErrorByJid[workspaceJid] = nil
            return
        }
        if isDemoMode {
            let demoItems = workItems.filter { $0.workspaceJid == workspaceJid }
            if !demoItems.isEmpty {
                workspaceWorkItemsByJid[workspaceJid] = demoItems
            }
            workItemsErrorByJid[workspaceJid] = nil
            return
        }
        guard let client = apiClient else { return }
        let now = Date()
        if !force,
           let lastLoaded = workItemsLastLoadedAtByJid[workspaceJid] {
            let elapsed = now.timeIntervalSince(lastLoaded)
            if elapsed < workItemsThrottleInterval {
                if workItemsTrailingTaskByJid[workspaceJid] == nil {
                    let remaining = max(0.01, workItemsThrottleInterval - elapsed)
                    let generation = loginGeneration
                    workItemsTrailingTaskByJid[workspaceJid] = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled, let self, self.isCurrentGeneration(generation) else { return }
                        self.workItemsTrailingTaskByJid[workspaceJid] = nil
                        await self.loadWorkspaceWorkItems(workspaceJid: workspaceJid, force: true)
                    }
                }
                return
            }
        }

        workItemsTrailingTaskByJid[workspaceJid]?.cancel()
        workItemsTrailingTaskByJid[workspaceJid] = nil
        workItemsTaskByJid[workspaceJid]?.cancel()
        let seq = (workItemsRequestSeqByJid[workspaceJid] ?? 0) &+ 1
        workItemsRequestSeqByJid[workspaceJid] = seq
        let generation = loginGeneration

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await client.fetchWorkspaceWorkItems(
                    workspaceJid: workspaceJid,
                    limit: 50
                )
                guard !Task.isCancelled,
                      self.isCurrentGeneration(generation),
                      self.workItemsRequestSeqByJid[workspaceJid] == seq else {
                    return
                }
                self.workspaceWorkItemsByJid[workspaceJid] = fetched
                self.workItemsErrorByJid[workspaceJid] = nil
                self.workItemsLastLoadedAtByJid[workspaceJid] = Date()
                for item in fetched {
                    self.workItemDetailsById[item.id] = item
                }
            } catch is CancellationError {
                return
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                return
            } catch HappyClawAPIError.unauthorized {
                guard self.isCurrentGeneration(generation),
                      self.workItemsRequestSeqByJid[workspaceJid] == seq else {
                    return
                }
                self.retireIdentity(clearCredentials: true)
                self.authError = "登录已失效，请重新登录。"
            } catch {
                guard self.isCurrentGeneration(generation),
                      self.workItemsRequestSeqByJid[workspaceJid] == seq else {
                    return
                }
                Self.workItemsLogger.error("loadWorkspaceWorkItems failed for \(workspaceJid, privacy: .public): \(error.localizedDescription, privacy: .public)")
                self.workItemsErrorByJid[workspaceJid] = "后台任务状态加载失败：\(error.localizedDescription)"
            }
        }
        workItemsTaskByJid[workspaceJid] = task
        await task.value
        if workItemsRequestSeqByJid[workspaceJid] == seq {
            workItemsTaskByJid[workspaceJid] = nil
        }
    }

    public func draftText(for workspaceJid: String, sessionId: String) -> String? {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let text = draftsBySessionKey[draftKey(key)]?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    public func requestScrollToBottom() {
        scrollToBottomTrigger &+= 1
    }

    /// Switch to the Chat tab and force compact NavigationSplitView into the `.detail` column.
    public func openChatDetail() {
        selectedTab = .chat
        pendingOpenChatDetail = true
        openChatDetailTrigger &+= 1
    }

    /// Guarded entry point for ⌘K quick switcher so locked app states can never present sheets over App Lock.
    public func requestOpenQuickSwitcher(isAppLocked: Bool = AppLockCoordinator.shared.isLocked) {
        guard !isAppLocked else {
            showQuickSwitcher = false
            return
        }
        selectedTab = .chat
        showQuickSwitcher = true
    }

    /// Immediately dismisses sensitive overlays (sheets/inspector) when App Lock engages.
    public func dismissTransientOverlaysForAppLock() {
        showQuickSwitcher = false
        commandPalettePresented = false
        showCreateWorkspace = false
        newSessionWorkspaceJid = nil
        profileBindingWorkspaceJid = nil
        contextResetTarget = nil
        voiceDictation.cancel()
        inspectorPresented = false
        showWorkspaceFilesSheet = false
    }

    public func currentFilesSubpath(for workspaceJid: String) -> String {
        currentFilesSubpathByWorkspace[workspaceJid] ?? ""
    }

    public func browseWorkspaceFiles(subpath: String) async {
        let generation = loginGeneration
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let normalized = subpath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        currentFilesSubpathByWorkspace[wsJid] = normalized
        filesByWorkspace[wsJid] = []
        if isDemoMode { filesByWorkspace[wsJid] = normalized.isEmpty ? HappyClawFixtures.files : []; return }
        guard let client = apiClient else { chatError = "尚未连接服务器"; return }
        let request = UUID(); fileBrowseRequest = request
        sharedData.fileRequestsByWorkspace[wsJid] = request
        isLoadingFiles = true
        defer { if self.loginGeneration == generation, fileBrowseRequest == request { isLoadingFiles = false } }
        do {
            let entries = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: normalized)
            guard self.isCurrentGeneration(generation) else { return }
            guard sharedData.fileRequestsByWorkspace[wsJid] == request, fileBrowseRequest == request, selectedWorkspaceJid == wsJid, selectedSessionId == sid else { return }
            filesByWorkspace[wsJid] = entries
            chatError = nil
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            guard sharedData.fileRequestsByWorkspace[wsJid] == request, fileBrowseRequest == request, selectedWorkspaceJid == wsJid, selectedSessionId == sid else { return }
            chatError = "加载文件列表失败：\(error.localizedDescription)"
        }
    }

    public func insertFileReferenceToComposer(_ path: String) {
        let token = "@\"\(path)\""
        if composerText.isEmpty {
            composerText = "\(token) "
        } else if composerText.hasSuffix(" ") || composerText.hasSuffix("\n") {
            composerText += "\(token) "
        } else {
            composerText += " \(token) "
        }
        showToast("已插入文件引用 \(token)")
    }

    // MARK: - Passkey & APNs

    public func probeServerConnection(serverURL rawURL: String) async -> HappyClawAPIClient.ServerProbeResult {
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            return .init(
                reachable: false,
                initialized: false,
                supportsApplePasskeyBridge: false,
                errorMessage: HappyClawAPIError.invalidBaseURL.errorDescription
            )
        }
        let client = HappyClawAPIClient(baseURL: url, session: urlSession, enableResponseCache: false)
        return await client.probeServer()
    }

    public func signInWithPasskey(serverURL rawURL: String) async {
        authError = nil
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "https", let host = url.host, !host.isEmpty else {
            authError = PasskeyAuthError.invalidRelyingParty.errorDescription
            return
        }

        guard !isSwitchingServer else { return }
        let generation = loginGeneration
        let attempt = UUID()
        serverSwitchAttempt = attempt
        let previousState = connectionState
        isSwitchingServer = true
        isAuthenticatingPasskey = true
        if case .signedOut = previousState { serverURLString = normalized; connectionState = .authenticating }
        defer {
            if serverSwitchAttempt == attempt {
                isAuthenticatingPasskey = false
                isSwitchingServer = false
            }
        }
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        let coordinator = PasskeyAuthCoordinator()
        passkeyCoordinator = coordinator
        defer { if self.loginGeneration == generation, serverSwitchAttempt == attempt { passkeyCoordinator = nil } }

        do {
            let options = try await client.passkeyLoginOptions()
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            do {
                let assertion = try await coordinator.assertPasskey(options: options, serverURL: url)
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
                let (user, token) = try await client.verifyPasskeyLogin(assertion: assertion)
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
                try await completeAuthentication(client: client, url: url, user: user, token: token)
            } catch PasskeyAuthError.domainNotAssociated, PasskeyAuthError.unsupportedPlatform {
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
                // Before opening ASWebAuthenticationSession, verify the server actually exposes
                // `/api/auth/passkey/apple-bridge` so stock servers don't get stuck on a 404 page.
                let probe = await client.probeServer()
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
                guard probe.supportsApplePasskeyBridge else {
                    connectionState = previousState
                    authError = "当前服务器尚未启用免配置通行密钥桥接（标准版 HappyClaw 请先切换「账号密码」登录，或升级至 Apple 增强版服务端）。"
                    return
                }
                let pairLink = try await coordinator.authenticateViaWebSession(serverURL: url)
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
                passkeyCoordinator = nil
                isSwitchingServer = false
                await redeemPairingLink(pairLink)
                guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            }
        } catch PasskeyAuthError.cancelled {
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            connectionState = previousState
        } catch {
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            connectionState = previousState
            authError = error.localizedDescription
            showToast("通行密钥登录失败：\(error.localizedDescription)")
        }
    }

    public func enableAPNsPushNotifications() async {
        let generation = loginGeneration
        let granted = await APNsPushCenter.shared.requestAuthorizationAndRegister()
        guard isCurrentGeneration(generation), granted else { return }
        if let hex = APNsPushCenter.shared.deviceTokenHex {
            await syncAPNsTokenToServer(hex)
        }
    }

    public func syncAPNsTokenToServer(_ deviceTokenHex: String) async {
        let generation = loginGeneration
        await identityCleanupTask?.value
        guard isCurrentGeneration(generation), !isDemoMode, currentUser != nil, let client = apiClient else { return }
        let bundleId = Bundle.main.bundleIdentifier ?? "io.happyclaw.ios"
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        sharedData.apnsTokensForCleanup.insert(deviceTokenHex)
        let registration: Task<APNsRegistrationResult, Never>
        let request: UUID
        if sharedData.apnsRegistrationToken == deviceTokenHex, let existing = apnsRegistrationTask {
            registration = existing
            request = sharedData.apnsRegistrationRequest
        } else {
            let previous = apnsRegistrationTask
            request = UUID(); sharedData.apnsRegistrationRequest = request
            registration = Task {
                _ = await previous?.value
                let result = await client.registerAPNsDeviceToken(deviceTokenHex, bundleId: bundleId, environment: env)
                if loginGeneration == generation, result.serverAccepted { registeredAPNsToken = deviceTokenHex }
                return result
            }
            sharedData.apnsRegistrationToken = deviceTokenHex
            apnsRegistrationTask = registration
        }
        let result = await registration.value
        guard isCurrentGeneration(generation), sharedData.apnsRegistrationRequest == request else { return }
        apnsRegistrationTask = nil
        sharedData.apnsRegistrationToken = nil
        if result.serverAccepted { registeredAPNsToken = deviceTokenHex }
        APNsPushCenter.shared.updateServerRegistrationMessage(result.message)
        if result.serverAccepted {
            showToast("APNs 推送已激活")
        }
    }

    func wireAPNsCallbacks() {
        APNsPushCenter.shared.onTokenReceived = { [weak self] tokenHex in
            Task { @MainActor [weak self] in
                await self?.syncAPNsTokenToServer(tokenHex)
            }
        }
        APNsPushCenter.shared.onDeepLinkTapped = { [weak self] target in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let sid = target.sessionId, !sid.isEmpty {
                    await self.selectSession(workspaceJid: target.workspaceJid, sessionId: sid, switchToChat: true)
                } else if let first = self.sessionsByWorkspace[target.workspaceJid]?.first {
                    await self.selectSession(workspaceJid: target.workspaceJid, sessionId: first.id, switchToChat: true)
                }
            }
        }
    }

    func installCloudSyncObserver() {
        guard cloudSyncEngine.isAvailable else { return }
        cloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncWithCloudNow(showFeedback: false)
            }
        }
    }

    public static func favoriteModelKey(configId: String?, model: String) -> String {
        "\(configId ?? "default")::\(model)"
    }

    public func isFavoriteModel(_ option: ModelOptionItem) -> Bool {
        favoriteModelKeys.contains(Self.favoriteModelKey(configId: option.modelConfigId, model: option.model))
    }

    public func toggleFavoriteModel(_ option: ModelOptionItem) {
        let key = Self.favoriteModelKey(configId: option.modelConfigId, model: option.model)
        if let idx = favoriteModelKeys.firstIndex(of: key) {
            favoriteModelKeys.remove(at: idx)
            HCHaptics.light()
        } else {
            favoriteModelKeys.insert(key, at: 0)
            HCHaptics.medium()
        }
        userDefaults.set(favoriteModelKeys, forKey: scopedDefaultsKey(Self.favoriteModelsDefaultsKey))
    }

    /// Handle incoming `happyclaw://pair?server=...&code=...` URLs from Camera, Safari, or Messages.
    /// Never connects silently: always raises a Persona-style `HCPairConfirmation` prompt first.
    public func handleIncomingURL(_ url: URL) {
        if let route = HCSystemRoute.parse(url) {
            let generation = loginGeneration
            Task { guard isCurrentGeneration(generation) else { return }; await performSystemRoute(route) }
            return
        }
        guard let link = HCPairingLink.parse(url) else { return }
        presentPairingLink(link)
    }

    public func presentPairingLink(_ link: HCPairingLink) {
        var knownURLs = savedServerBookmarks.map(\.serverURL)
        if !serverURLString.isEmpty {
            knownURLs.append(serverURLString)
        }
        pendingPairConfirmation = HCPairConfirmation(link: link, existingServerURLs: knownURLs)
    }

    /// Redeem a user-confirmed one-time QR pairing code for a signed Bearer session.
    public func redeemPairingLink(_ link: HCPairingLink) async {
        pendingPairConfirmation = nil
        authError = nil
        let normalized = normalizeServerURL(link.serverURL.absoluteString)
        guard let url = URL(string: normalized) else {
            authError = HappyClawAPIError.invalidBaseURL.errorDescription
            showToast("配对失败：服务器地址无效")
            return
        }

        guard !isSwitchingServer else { return }
        let generation = loginGeneration
        let attempt = UUID()
        serverSwitchAttempt = attempt
        isSwitchingServer = true
        let previousState = connectionState
        if case .signedOut = connectionState { connectionState = .authenticating }
        defer { if serverSwitchAttempt == attempt { isSwitchingServer = false } }
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)

        let deviceName: String = {
            #if os(iOS)
            return "HappyClaw iOS"
            #elseif os(macOS)
            return "HappyClaw macOS"
            #else
            return "HappyClaw Apple"
            #endif
        }()

        do {
            let (user, token) = try await client.redeemPairingCode(code: link.code, deviceName: deviceName)
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            // Redeem validates the replacement session before retiring the current identity.
            guard try await completeAuthentication(client: client, url: url, user: user, token: token) else { return }
            showToast("已配对 \(link.hostDisplay)")
        } catch {
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            connectionState = previousState
            authError = error.localizedDescription
            showToast("配对失败：\(error.localizedDescription)")
        }
    }

    public func openPlatformDestination(_ destination: PlatformDestination) {
        selectedTab = .platform
        selectedPlatformDestination = destination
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
        guard apiClient == nil else { return }
        guard let creds = keychain.load(), let url = URL(string: creds.serverURL) else { return }
        let cleanup = retireIdentity(clearCredentials: false)
        connectionState = .authenticating
        let generation = loginGeneration
        await cleanup.value
        guard isCurrentGeneration(generation) else { return }
        activateIdentity(serverURL: creds.serverURL, username: creds.username)
        serverURLString = creds.serverURL
        authError = nil
        let client = HappyClawAPIClient(baseURL: url, sessionToken: creds.sessionToken, session: urlSession)
        apiClient = client

        workspaces = []; sessionsByWorkspace = [:]; messagesBySessionKey = [:]
        // Stale-While-Revalidate cold-start hydration (modeled after Persona StateCache):
        // paint last known workspaces, sessions, agents, and automations immediately with zero blank screen.
        hydrateFromDiskCache()
        if !workspaces.isEmpty {
            connectionState = .connected(demo: false)
            mirrorExtensionCredentials()
        } else {
            connectionState = .authenticating
        }

        do {
            let me = try await client.me()
            guard self.isCurrentGeneration(generation) else { return }
            if me.user.username != creds.username {
                HCStateCache.clearAll(in: stateCacheDirectory)
                workspaces = []
                sessionsByWorkspace = [:]
                selectedWorkspaceJid = nil
                selectedSessionId = nil
            }
            activateIdentity(serverURL: creds.serverURL, username: me.user.username)
            currentUser = me.user
            connectionState = .connected(demo: false)
            mirrorExtensionCredentials()
            await bootstrapConnectedState(baseURL: url, token: creds.sessionToken)
            guard self.isCurrentGeneration(generation) else { return }
        } catch HappyClawAPIError.unauthorized {
            guard self.isCurrentGeneration(generation) else { return }
            retireIdentity(clearCredentials: true)
            authError = "上次登录会话已过期，请重新登录。"
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            if workspaces.isEmpty {
                apiClient = nil
                connectionState = .signedOut
                authError = error.localizedDescription
            } else {
                // Keep cached UI browsable offline and surface a non-destructive reconnect banner.
                chatError = "暂时无法连接服务器（\(error.localizedDescription)），当前显示本地缓存。"
            }
        }
    }

    public func cancelAuthentication() {
        serverSwitchAttempt = UUID()
        pendingAuthClient = nil
        pendingAuthURL = nil
        mfaChallenge = nil
        isSwitchingServer = false
        isAuthenticatingPasskey = false
        passkeyCoordinator?.cancelActiveRequests()
        passkeyCoordinator = nil
        if case .authenticating = connectionState {
            retireIdentity(clearCredentials: false, revokeSession: false)
        }
    }

    /// Commits only an authenticated replacement. Failed validation never clears old credentials.
    @discardableResult
    func completeAuthentication(client: HappyClawAPIClient, url: URL, user: UserPublic, token: String) async throws -> Bool {
        try keychain.save(ServerCredentials(serverURL: url.absoluteString, username: user.username, sessionToken: token),
                          synchronizable: iCloudKeychainEnabled)
        let cleanup = retireIdentity(clearCredentials: false)
        let generation = loginGeneration
        apiClient = client
        serverURLString = url.absoluteString
        recordServerBookmark(serverURL: serverURLString, username: user.username)
        activateIdentity(serverURL: serverURLString, username: user.username)
        currentUser = user
        mfaChallenge = nil
        pendingAuthClient = nil
        pendingAuthURL = nil
        connectionState = .connected(demo: false)
        mirrorExtensionCredentials()
        await cleanup.value
        guard isCurrentGeneration(generation) else { return false }
        await bootstrapConnectedState(baseURL: url, token: token)
        return isCurrentGeneration(generation)
    }

    public func signIn(serverURL rawURL: String, username: String, password: String) async {
        guard !isSwitchingServer else { return }
        authError = nil
        loginUsername = username
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            authError = HappyClawAPIError.invalidBaseURL.errorDescription
            return
        }
        let generation = loginGeneration
        let attempt = UUID()
        serverSwitchAttempt = attempt
        let previousState = connectionState
        isSwitchingServer = true
        if case .signedOut = connectionState { serverURLString = normalized; connectionState = .authenticating }
        defer { if serverSwitchAttempt == attempt { isSwitchingServer = false } }
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        do {
            let outcome = try await client.login(username: username.trimmingCharacters(in: .whitespaces), password: password)
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            switch outcome {
            case let .mfaRequired(challenge):
                pendingAuthClient = client
                pendingAuthURL = url
                mfaChallenge = challenge
                connectionState = previousState
            case let .authenticated(user, token):
                try await completeAuthentication(client: client, url: url, user: user, token: token)
            }
        } catch {
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            connectionState = previousState
            authError = error.localizedDescription
        }
    }

    public func submitTwoFactor(code: String) async {
        guard !isSwitchingServer, let challenge = mfaChallenge,
              let client = pendingAuthClient ?? apiClient,
              let url = pendingAuthURL ?? URL(string: serverURLString) else { return }
        let generation = loginGeneration
        let attempt = serverSwitchAttempt
        let previousState = connectionState
        authError = nil
        isSwitchingServer = true
        if case .signedOut = previousState { connectionState = .authenticating }
        defer { if serverSwitchAttempt == attempt { isSwitchingServer = false } }
        do {
            let (user, token) = try await client.verifyTwoFactor(challenge: challenge, code: code.trimmingCharacters(in: .whitespaces))
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            try await completeAuthentication(client: client, url: url, user: user, token: token)
        } catch {
            guard isCurrentGeneration(generation), serverSwitchAttempt == attempt else { return }
            connectionState = previousState
            authError = error.localizedDescription
        }
    }

    public func signOut() async {
        await retireIdentity(clearCredentials: !isDemoMode).value
    }

    /// Invalidates writers before the first suspension. Cleanup uses the captured old
    /// client, so it can never unregister a token or log out the next account.
    @discardableResult
    func retireIdentity(clearCredentials: Bool, revokeSession: Bool = true) -> Task<Void, Never> {
        voiceDictation.cancel()
        passkeyCoordinator?.cancelActiveRequests()
        passkeyCoordinator = nil
        loginGeneration = UUID()
        // Retire every scene synchronously, including the owner when a secondary scene signs out.
        for window in sharedData.windows.compactMap(\.value) { window.resetWindowForIdentityChange() }
        KeychainStore.extensionStore()?.clear()
        let oldClient: HappyClawAPIClient?
        if isDemoMode {
            oldClient = nil
        } else if let apiClient {
            oldClient = apiClient
        } else if clearCredentials, let credentials = keychain.load(), let url = URL(string: credentials.serverURL) {
            // A failed offline restore may have released its client while retaining
            // credentials and an APNs binding from the previous process.
            oldClient = HappyClawAPIClient(baseURL: url, sessionToken: credentials.sessionToken, session: urlSession)
        } else {
            oldClient = nil
        }
        let oldSocket = wsClient
        let oldRegistration = apnsRegistrationTask
        apnsRegistrationTask = nil
        var deviceTokens = sharedData.apnsTokensForCleanup
        if let token = sharedData.apnsRegistrationToken ?? registeredAPNsToken ?? APNsPushCenter.shared.deviceTokenHex { deviceTokens.insert(token) }
        sharedData.apnsTokensForCleanup = []
        sharedData.apnsRegistrationToken = nil
        sharedData.apnsRegistrationRequest = UUID()
        registeredAPNsToken = nil
        let previousCleanup = identityCleanupTask
        for (_, task) in messageCacheHydrateTasks { task.cancel() }
        messageCacheHydrateTasks.removeAll()
        for (_, task) in messageCachePersistTasks { task.cancel() }
        messageCachePersistTasks.removeAll()
        HCStateCache.clearAll(in: stateCacheDirectory)
        if clearCredentials { keychain.clear() }
        // Drafts are identity-scoped durable data. Logout only retires the composer
        // and attachments below; it must never publish draft deletions.
        for key in [Self.lastWorkspaceDefaultsKey, Self.lastSessionDefaultsKey, Self.expandedWorkspacesDefaultsKey] {
            userDefaults.removeObject(forKey: scopedDefaultsKey(key))
            userDefaults.removeObject(forKey: key) // Discard unsafe legacy, unscoped selection.
        }
        backgroundWarmupTask?.cancel()
        backgroundWarmupTask = nil
        tracePrefetchTask?.cancel()
        tracePrefetchTask = nil
        foregroundInboxTask?.cancel()
        foregroundInboxTask = nil
        for (_, task) in socketSyncTasks {
            task.cancel()
        }
        socketSyncTasks.removeAll()
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamDeltas = [:]
        refreshCoalescer.resetAll()
        loadedPlatformCounts = []
        loadedMemoryWorkspaceJid = nil
        unavailableMemoryWorkspaceJid = nil
        lastAppActiveRefreshAt = nil
        apiClient = nil
        wsClient = nil
        wsListenerTask?.cancel()
        wsListenerTask = nil
        draftSaveTask?.cancel()
        draftSaveTask = nil
        passkeyCoordinator?.cancelActiveRequests()
        passkeyCoordinator = nil
        pendingAuthClient = nil
        pendingAuthURL = nil
        pendingPairConfirmation = nil
        followUpsBySessionKey = [:]
        activeRunIdBySessionKey = [:]
        startedRunIdsBySessionKey = [:]
        turnTracesByKey = [:]
        turnTraceLoadingKeys = []
        turnTraceFailedKeys = []
        actingFollowUpIds = []
        attachmentsBySessionKey = [:]
        sendingSessionKeys = []
        stoppingSessionKeys = []
        for task in interruptFallbackTasks.values { task.cancel() }
        interruptFallbackTasks = [:]
        currentFilesSubpathByWorkspace = [:]
        visibleSessionLimitByWorkspace = [:]
        visibleFeedLimitByFilter = [:]
        workItemsTaskByJid.values.forEach { $0.cancel() }
        workItemsTaskByJid = [:]
        workItemsTrailingTaskByJid.values.forEach { $0.cancel() }
        workItemsTrailingTaskByJid = [:]
        workItemsRequestSeqByJid = [:]
        workItemsLastLoadedAtByJid = [:]
        workspaceWorkItemsByJid = [:]
        workItemsErrorByJid = [:]
        isSending = false
        isLoadingSessions = false
        isLoadingFiles = false
        isRefreshingDomain = false
        isLoadingAgents = false
        isLoadingAutomations = false
        isLoadingCapabilities = false
        isLoadingObservability = false
        isAuthenticatingPasskey = false
        platformToast = nil
        domainErrors = [:]
        composerFollowUpMode = .queue
        selectedTab = .chat
        pendingOpenChatDetail = false
        lastStreamFlushAt = 0
        ChatImageMemoryCache.shared.removeAll()
        urlSession.configuration.urlCache?.removeAllCachedResponses()
        currentUser = nil
        mfaChallenge = nil
        authError = nil
        chatError = nil
        workspaces = []
        sessionsByWorkspace = [:]
        expandedWorkspaces = []
        pendingOutgoing = [:]
        interruptedReplyErrors = [:]
        loadingMessageKeys = []
        isUpdatingModelSelection = false
        modelUpdateError = nil
        contextResetTarget = nil
        showCreateWorkspace = false
        serverSwitchAttempt = UUID()
        isSwitchingServer = false
        messagesBySessionKey = [:]
        serverConfirmedSessions.removeAll()
        cachePlaceholderIdsBySessionKey.removeAll()
        hasMoreMessagesBySessionKey = [:]
        authoritativeMessageReconcileGenBySessionKey = [:]
        isLoadingOlderMessages = false
        reducerBySessionKey = [:]
        contextUsageBySessionKey = [:]
        usageLimitWaits = [:]
        runnerStates = [:]
        sharedData.systemLastRunIDs = [:]
        sharedData.systemRunFailures = [:]
        workflowBusyKeys = []
        sharedData.handledWatchCommands = []; sharedData.consumedWatchItems = []; sharedData.watchCommandBusy = false
        profileBindingWorkspaceJid = nil
        deferredSessionCreationWorkspaceJid = nil
        newSessionWorkspaceJid = nil
        isRefreshingInbox = false
        workItemDetailsById = [:]
        automationRunEventVersions = [:]
        deletedAutomationIds = []
        pendingBadgeScanTask?.cancel(); pendingBadgeScanTask = nil
        updateLocalBadge(count: 0)
        filesByWorkspace = [:]
        sharedData.fileRequestsByWorkspace = [:]
        currentFilesSubpathByWorkspace = [:]
        sharedData.autocompleteRootFilesBySessionKey = [:]
        sharedData.autocompleteFileRequestsBySessionKey = [:]
        sharedData.loadingAutocompleteFileKeys = []
        isLoadingFiles = false
        badgePreferenceRequest = UUID()
        requestingBadgePermission = false
        modelOptionsByWorkspace = [:]
        modelSelectionBySessionKey = [:]
        modelSummaryBySessionKey = [:]
        modelSelectionRequestGenBySessionKey = [:]
        sharedData.modelSelectionRollbackBySessionKey = [:]
        pinnedSessionsByKey = [:]
        replyingToMessageBySessionKey = [:]
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        isSwitchingSessionDraft = true
        composerText = ""
        isSwitchingSessionDraft = false
        composerAttachments = []
        isCreatingSession = false
        isUploadingFile = false
        isLoadingModelSelection = false
        modelSelectionError = nil
        inspectorPresented = false
        showWorkspaceFilesSheet = false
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
        serverAudioTranscribeStatus = AudioTranscribeStatus(configured: false, model: nil)
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        platformPath = []
        selectedPlatformDestination = .appearance
        cloudSyncedCrashSummary = nil
        favoriteModelKeys = []
        isChatKeyboardActive = false
        wsConnected = false
        identityNamespace = "signed-out"
        connectionState = .signedOut
        publishEmptySystemSnapshot()
        let cleanup = Task {
            await previousCleanup?.value
            if let oldSocket { await oldSocket.disconnect() }
            if let oldClient {
                _ = await oldRegistration?.value
                if revokeSession {
                    for token in deviceTokens { await oldClient.unregisterAPNsDeviceToken(token) }
                    try? await oldClient.logout()
                }
            }
        }
        identityCleanupTask = cleanup
        return cleanup
    }

    func hydrateFromDiskCache() {
        if let cachedWorkspaces = HCStateCache.load("workspaces", as: [WorkspaceGroup].self, in: stateCacheDirectory),
           !cachedWorkspaces.isEmpty {
            workspaces = cachedWorkspaces
        }
        if let cachedSessions = HCStateCache.load("sessions_by_workspace", as: [String: [SessionInfo]].self, in: stateCacheDirectory) {
            sessionsByWorkspace = cachedSessions
        }
        if let cachedAgents = HCStateCache.load("agent_profiles", as: [AgentProfile].self, in: stateCacheDirectory) {
            agentProfiles = cachedAgents
        }
        if let cachedAutomations = HCStateCache.load("automations", as: [AutomationItem].self, in: stateCacheDirectory) {
            automations = cachedAutomations
        }
        if let cachedWorkItems = HCStateCache.load("work_items", as: [WorkItem].self, in: stateCacheDirectory) {
            workItems = cachedWorkItems
        }
        if selectedWorkspaceJid == nil {
            let savedWs = userDefaults.string(forKey: scopedDefaultsKey(Self.lastWorkspaceDefaultsKey))
            let savedSid = userDefaults.string(forKey: scopedDefaultsKey(Self.lastSessionDefaultsKey))
            if let savedWs, workspaces.contains(where: { $0.jid == savedWs }) {
                selectedWorkspaceJid = savedWs
                expandedWorkspaces.insert(savedWs)
                if let savedSid, sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSid }) == true {
                    selectedSessionId = savedSid
                    let key = SessionAddress.runtimeJid(workspaceJid: savedWs, sessionId: savedSid)
                    scheduleHydrateCachedMessages(for: key)
                }
            }
        }
    }

    func bootstrapConnectedState(baseURL: URL, token: String) async {
        let generation = loginGeneration
        // 1. Open WebSocket immediately — never wait behind REST fan-out.
        let connectionOwner = windowOwner ?? self
        if connectionOwner.enableWebSocket {
            connectionOwner.startWebSocket(baseURL: baseURL, token: token)
        }
        // 2. Load ONLY the critical first-paint path (workspaces + priority workspace + active chat).
        // Secondary tabs (Agents, Automations, Capabilities, Observability) lazy-load on demand
        // with SWR disk cache + coalesced refresh to eliminate the 29-request startup storm.
        await refreshWorkspaces()
        guard self.isCurrentGeneration(generation) else { return }
        // Probe optional server ASR support without blocking first paint.
        Task { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            await self.refreshServerAudioTranscribeStatus()
        }
    }

}
