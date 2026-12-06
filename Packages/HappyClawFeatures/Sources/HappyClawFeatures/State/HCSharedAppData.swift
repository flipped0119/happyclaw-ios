import Foundation
import Observation
import HappyClawKit
import HappyClawCore

/// Model and connection data are shared; each scene owns an AppStore with its own selection/composer/inspector.
@MainActor @Observable
final class HCSharedAppData {
    @ObservationIgnored var windows: [HCWeakWindow] = []
    var fileRequestsByWorkspace: [String: UUID] = [:]
    var apnsTokensForCleanup: Set<String> = []
    var apnsRegistrationRequest = UUID()
    var apnsRegistrationToken: String?
    var connectionState: AppStore.ConnectionState = .signedOut
    var serverURLString: String = ""
    var currentUser: UserPublic? = nil
    var wsConnected: Bool = false
    var workspaces: [WorkspaceGroup] = []
    var sessionsByWorkspace: [String: [SessionInfo]] = [:]
    var draftsBySessionKey: [String: SyncedDraft] = [:]
    var draftDeletions: [String: TimeInterval] = [:]
    var pendingOutgoing: [String: PendingOutgoingMessage] = [:]
    var interruptedReplyErrorOrder: [String] = []
    var interruptedReplyErrors: [String: String] = [:]
    var messagesBySessionKey: [String: [ChatMessage]] = [:]
    var hasMoreMessagesBySessionKey: [String: Bool] = [:]
    var reducerBySessionKey: [String: StreamTurnReducer] = [:]
    var followUpsBySessionKey: [String: [QueuedFollowUp]] = [:]
    var activeRunIdBySessionKey: [String: String] = [:]
    var turnTracesByKey: [String: TurnTraceData] = [:]
    var contextUsageBySessionKey: [String: ContextUsage] = [:]
    var filesByWorkspace: [String: [WorkspaceFileEntry]] = [:]
    var currentFilesSubpathByWorkspace: [String: String] = [:]
    var pinnedSessionsByKey: [String: SyncedSessionPin] = [:]
    var modelSelectionRollbackBySessionKey: [String: HCModelSelectionBaseline] = [:]
    var modelSelectionRequestGenBySessionKey: [String: Int] = [:]
    var modelOptionsByWorkspace: [String: [ModelOptionItem]] = [:]
    var modelSelectionBySessionKey: [String: SessionModelSelectionState] = [:]
    var modelSummaryBySessionKey: [String: SessionModelSummary] = [:]
    var usageLimitWaits: [String: UsageLimitWait] = [:]
    var runnerStates: [String: String] = [:]
    var agentProfiles: [AgentProfile] = []
    var automations: [AutomationItem] = []
    var workItems: [WorkItem] = []
    var memoryItems: [WorkspaceMemoryItem] = []
    var skills: [SkillItem] = []
    var mcpServers: [McpServerItem] = []
    var plugins: [PluginItem] = []
    var channelAccounts: [ChannelAccountItem] = []
    var usageSummary: UsageSummary? = nil
    var billingBalance: BillingBalance? = nil
    var monitorStatus: MonitorSystemStatus? = nil
    var automationRunsById: [String: [AutomationRunRecord]] = [:]
    var workItemDetailsById: [String: WorkItem] = [:]
    var handledWatchCommands: Set<UUID> = []
    var consumedWatchItems: Set<String> = []
    var watchCommandBusy = false
    var loginGeneration: UUID = UUID()
    var identityNamespace: String = "signed-out"
    var apiClient: HappyClawAPIClient? = nil
    var wsClient: HappyClawWebSocketClient? = nil
    var startedRunIdsBySessionKey: [String: [String]] = [:]
    var sendingSessionKeys: Set<String> = []
    var stoppingSessionKeys: Set<String> = []
    var interruptFallbackTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var outboxRetryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var outboxDrainTasks: [String: Task<Void, Never>] = [:]
    var outboxReadFailed = false
    var syntheticReplyIdBySessionKey: [String: String] = [:]
    var unmatchedAssistantMessageIdBySessionKey: [String: String] = [:]
    var pendingStreamDeltas: [String: [StreamEventPayload]] = [:]
    var lastStreamFlushAt: TimeInterval = 0
    var identityCleanupTask: Task<Void, Never>? = nil
    var registeredAPNsToken: String? = nil
    var apnsRegistrationTask: Task<APNsRegistrationResult, Never>? = nil
    var automationRunEventVersions: [String: UInt64] = [:]
    var deletedAutomationIds: Set<String> = []
    var systemLastRunIDs: [String: String] = [:]
    var systemRunFailures: [String: Bool] = [:]
    var liveActivitiesEnabled = false
}

@MainActor
final class HCWeakWindow {
    weak var value: AppStore?
    init(_ value: AppStore) { self.value = value }
}

struct HCModelSelectionBaseline {
    let selection: SessionModelSelectionState?
    let summary: SessionModelSummary?
}
