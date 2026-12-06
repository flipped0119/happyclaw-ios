import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Top-level root view of the HappyClaw iOS 26 Liquid Glass app.
public struct HappyClawRootView: View {
    private let store: AppStore

    @MainActor
    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        HappyClawThemeContainer(preferences: store.appearance) {
            RootContentContainer()
                .environment(store)
        }
    }
}

private struct RootContentContainer: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var didMoveAwayFromActive = false
    @State private var toolbarVerticalEdge: HorizontalEdge? = nil
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    var body: some View {
        ZStack(alignment: .top) {
            palette.canvas.ignoresSafeArea()

            Group {
                switch store.connectionState {
                case .signedOut:
                    ServerLoginView()
                case .authenticating:
                    VStack(spacing: 14) {
                        HCBrandMark(size: 56)
                        ProgressView()
                            .tint(palette.accent)
                        Button("取消") { store.cancelAuthentication() }.frame(minHeight: 44)
                        Text("正在连接 HappyClaw…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .connected:
                    #if os(macOS)
                    MacTelegramShellView()
                    #else
                    MainShellView()
                    #endif
                }
            }

            if let toast = store.platformToast {
                HCToastCapsule(
                    message: toast,
                    style: toast.contains("失败") || toast.contains("错误") ? .error : .success,
                    onDismiss: { store.platformToast = nil }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .hcAppLockGate(coordinator: appLock)
        .onChange(of: appLock.isLocked, initial: true) { _, locked in
            if locked {
                store.dismissTransientOverlaysForAppLock()
            }
        }
        .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.platformToast)
        .confirmationDialog("清空当前会话上下文？", isPresented: Binding(
            get: { store.contextResetTarget != nil },
            set: { if !$0 { store.contextResetTarget = nil } }
        ), titleVisibility: .visible) {
            Button("删除当前会话消息并清空上下文", role: .destructive) {
                let target = store.contextResetTarget
                store.contextResetTarget = nil
                if let target { Task { await store.clearActiveHistory(sessionKey: target) } }
            }
            Button("取消", role: .cancel) { store.contextResetTarget = nil }
        } message: {
            Text("会删除当前会话消息并清空模型上下文。工作区文件和持久记忆会保留。")
        }
        .sheet(isPresented: Binding(get: { store.commandPalettePresented }, set: { store.commandPalettePresented = $0 })) {
            CommandPaletteView()
        }
        .sheet(isPresented: Binding(get: { store.showCreateWorkspace }, set: { store.showCreateWorkspace = $0 })) { WorkspaceCreationSheet() }
        .sheet(isPresented: Binding(get: { store.newSessionWorkspaceJid != nil }, set: { if !$0 { store.newSessionWorkspaceJid = nil } })) {
            if let jid = store.newSessionWorkspaceJid { SessionCreationSheet(workspaceJid: jid).id(jid) }
        }
        .sheet(isPresented: Binding(get: { store.profileBindingWorkspaceJid != nil }, set: { if !$0 { store.profileBindingWorkspaceJid = nil } })) {
            if let jid = store.profileBindingWorkspaceJid { WorkspaceAgentBindingSheet(workspaceJid: jid).id(jid) }
        }
        .task(id: store.systemSnapshot) {
            let generation = store.systemIdentityGeneration
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard store.isCurrentGeneration(generation) else { return }
            await store.seedWindowSelectionIfNeeded()
            guard store.isCurrentGeneration(generation) else { return }
            store.publishSystemSnapshot()
        }
        #if os(iOS)
        .task(id: store.watchContent) {
            guard store.windowOwner == nil else { return }
            WatchPhoneCoordinator.shared.publish(store.watchContent)
        }
        #endif
        .task(id: store.connectionState) {
            await store.seedWindowSelectionIfNeeded()
            await store.consumePendingSystemRoute()
        }
        .hcReadsVerticalToolbarEdge($toolbarVerticalEdge)
        .environment(\.hcToolbarVerticalEdge, toolbarVerticalEdge)
        .onOpenURL { url in
            store.handleIncomingURL(url)
        }
        .alert(
            store.pendingPairConfirmation?.title ?? "确认配对？",
            isPresented: Binding(
                get: { store.pendingPairConfirmation != nil },
                set: { if !$0 { store.pendingPairConfirmation = nil } }
            ),
            presenting: store.pendingPairConfirmation
        ) { confirmation in
            Button("连接") {
                HCHaptics.medium()
                Task { await store.redeemPairingLink(confirmation.link) }
            }
            Button("取消", role: .cancel) {
                store.pendingPairConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .onChange(of: store.pendingInboxCount) { _, count in store.updateLocalBadge(count: count) }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                store.voiceDictation.cancel()
                store.handleAppDidEnterBackground()
                didMoveAwayFromActive = true
                appLock.lockIfEnabled()
            case .inactive:
                didMoveAwayFromActive = true
            case .active:
                guard didMoveAwayFromActive else { return }
                didMoveAwayFromActive = false
                if appLock.isLocked {
                    Task { await appLock.unlock() }
                }
                Task { await store.handleAppDidBecomeActive() }
            @unknown default:
                break
            }
        }
    }
}

/// Native adaptive TabView shell.
/// Lets iOS 26 / iOS 27.1 natively render Liquid Glass bottom tabs on compact iPhone,
/// relocate to a vertical side bar on outer landscape displays (e.g. iPhone Duo 5.4"),
/// and adapt to top/sidebar navigation on unfolded regular-width displays (e.g. iPhone Duo 7.6" / iPad).
private struct MainShellView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        @Bindable var bindableStore = store

        TabView(selection: $bindableStore.selectedTab) {
            Tab(AppTab.chat.title, systemImage: AppTab.chat.systemImage, value: AppTab.chat) {
                ChatWorkbenchView()
            }
            Tab(AppTab.agents.title, systemImage: AppTab.agents.systemImage, value: AppTab.agents) {
                AgentsFeatureView()
            }
            Tab(AppTab.automations.title, systemImage: AppTab.automations.systemImage, value: AppTab.automations) {
                AutomationsFeatureView()
            }
            Tab(AppTab.platform.title, systemImage: AppTab.platform.systemImage, value: AppTab.platform) {
                PlatformHubView()
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewSidebarHeader {
            HStack(spacing: 10) {
                HCBrandMark(size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("HappyClaw")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                        Text(store.isDemoMode ? "Demo 模式" : (store.wsConnected ? "实时在线" : "重连中"))
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.vertical, 4)
        }
        .tabViewSidebarFooter {
            Button {
                HCHaptics.light()
                if let wsJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                    store.newSessionWorkspaceJid = wsJid
                }
            } label: {
                Label("新建对话", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .tint(palette.accent)
            .disabled(store.isCreatingSession || store.workspaces.isEmpty)
        }
        .tint(palette.accent)
        .onChange(of: store.selectedTab) { _, newTab in
            if newTab == .workspaces {
                store.selectedTab = .chat
            }
            HCHaptics.light()
        }
    }
}

private struct CompactChatRoute: Hashable {
    let workspaceJid: String
    let sessionId: String
}

/// Adaptive Chat workbench:
/// - Compact width (iPhone / folded Duo 5.4"): uses native `NavigationStack` + `.navigationDestination`
///   with `.toolbar(.hidden, for: .tabBar)` so pushing a conversation hides the bottom tab bar cleanly
///   and popping back restores it reliably with zero `UISplitViewController` compact-mode instability.
/// - Regular width (iPad / unfolded Duo 7.6" / macOS): uses native `NavigationSplitView` + trailing Inspector.
private struct ChatWorkbenchView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var compactPath: [CompactChatRoute] = []
    @State private var didSeedInitialCompactRoute = false
    @State private var didApplyLaunchArgs = false

    private var isCompactPhone: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    var body: some View {
        @Bindable var bindableStore = store

        Group {
            if isCompactPhone {
                NavigationStack(path: $compactPath) {
                    WorkspaceSessionSidebarView(
                        preferredCompactColumn: $preferredCompactColumn,
                        onOpenCompactSession: { wsJid, sid in
                            let target = CompactChatRoute(workspaceJid: wsJid, sessionId: sid)
                            if compactPath.last != target {
                                compactPath = [target]
                            }
                        }
                    )
                    .navigationDestination(for: CompactChatRoute.self) { route in
                        ChatFeatureView()
                            #if os(iOS)
                            .toolbar(.hidden, for: .tabBar)
                            #endif
                            .task(id: "\(route.workspaceJid)#\(route.sessionId)") {
                                if store.selectedWorkspaceJid != route.workspaceJid || store.selectedSessionId != route.sessionId {
                                    await store.selectSession(
                                        workspaceJid: route.workspaceJid,
                                        sessionId: route.sessionId,
                                        switchToChat: false
                                    )
                                }
                            }
                    }
                }
            } else {
                NavigationSplitView(
                    columnVisibility: $splitVisibility,
                    preferredCompactColumn: $preferredCompactColumn
                ) {
                    WorkspaceSessionSidebarView(
                        preferredCompactColumn: $preferredCompactColumn,
                        onOpenCompactSession: nil
                    )
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
                } detail: {
                    ChatFeatureView()
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .inspector(isPresented: $bindableStore.inspectorPresented) {
            SessionInspectorView()
                .inspectorColumnWidth(min: 260, ideal: 300, max: 360)
        }
        .onAppear {
            seedInitialCompactRouteIfNeeded()
            consumePendingOpenChatDetail()
        }
        .onChange(of: store.selectedSessionId) { _, _ in
            seedInitialCompactRouteIfNeeded()
        }
        .onChange(of: store.openChatDetailTrigger) { _, _ in
            consumePendingOpenChatDetail()
        }
        .onChange(of: store.selectedTab) { _, newTab in
            if newTab == .chat {
                consumePendingOpenChatDetail()
            }
        }
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { oldSizeClass, newSizeClass in
            // iPhone Duo fold/unfold continuity via unit-tested pure policy.
            if newSizeClass == .compact && store.inspectorPresented {
                store.inspectorPresented = false
            }
            let activeRoute: HCAdaptiveNavigationPolicy.ChatRouteKey? = {
                guard let ws = store.selectedWorkspaceJid, let sid = store.selectedSessionId else { return nil }
                return .init(workspaceJid: ws, sessionId: sid)
            }()
            let currentKeys = compactPath.map { HCAdaptiveNavigationPolicy.ChatRouteKey(workspaceJid: $0.workspaceJid, sessionId: $0.sessionId) }
            let nextKeys = HCAdaptiveNavigationPolicy.transitionCompactChatPath(
                fromRegular: oldSizeClass == .regular,
                toRegular: newSizeClass == .regular,
                currentPath: currentKeys,
                activeRoute: activeRoute
            )
            compactPath = nextKeys.map { CompactChatRoute(workspaceJid: $0.workspaceJid, sessionId: $0.sessionId) }
            if !compactPath.isEmpty {
                didSeedInitialCompactRoute = true
            }
        }
        #endif
        .task {
            guard !didApplyLaunchArgs else { return }
            didApplyLaunchArgs = true
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--open-chat") {
                preferredCompactColumn = .detail
                pushActiveSessionInCompact()
            }
            if args.contains("--open-inspector") {
                store.inspectorPresented = true
            }
        }
    }

    private func seedInitialCompactRouteIfNeeded() {
        guard isCompactPhone, !didSeedInitialCompactRoute else { return }
        guard let wsJid = store.selectedWorkspaceJid, let sid = store.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        if compactPath.isEmpty {
            compactPath = [CompactChatRoute(workspaceJid: wsJid, sessionId: sid)]
        }
    }

    private func pushActiveSessionInCompact() {
        guard isCompactPhone,
              let wsJid = store.selectedWorkspaceJid,
              let sid = store.selectedSessionId else { return }
        didSeedInitialCompactRoute = true
        let route = CompactChatRoute(workspaceJid: wsJid, sessionId: sid)
        if compactPath.last != route {
            compactPath = [route]
        }
    }

    private func consumePendingOpenChatDetail() {
        guard store.pendingOpenChatDetail else { return }
        store.pendingOpenChatDetail = false
        preferredCompactColumn = .detail
        pushActiveSessionInCompact()
    }
}

enum HCWorkspaceDirectorySwipeScope: Equatable, Sendable {
    case workspace(workspace: WorkspaceGroup, canDeleteAndPin: Bool)
    case session(workspace: WorkspaceGroup, session: SessionInfo)
    case disabled
}

enum HCWorkspaceDirectoryRowKind: Equatable, Sendable {
    case workspaceHeader(
        workspace: WorkspaceGroup,
        isProtectedHome: Bool,
        totalSessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool,
        isSearching: Bool
    )
    case loading(workspaceJid: String)
    case emptyPrompt(workspace: WorkspaceGroup)
    case session(workspace: WorkspaceGroup, session: SessionInfo)
    case showMore(workspaceJid: String, remaining: Int)
    case collapse(workspaceJid: String, initialLimit: Int)
}

struct HCWorkspaceDirectoryRow: Identifiable, Equatable, Sendable {
    let id: String
    let kind: HCWorkspaceDirectoryRowKind

    var swipeScope: HCWorkspaceDirectorySwipeScope {
        switch kind {
        case let .workspaceHeader(workspace, isProtectedHome, _, _, _, _):
            return .workspace(workspace: workspace, canDeleteAndPin: !isProtectedHome)
        case let .session(workspace, session):
            return .session(workspace: workspace, session: session)
        case .loading, .emptyPrompt, .showMore, .collapse:
            return .disabled
        }
    }
}

/// Action callbacks for `HCDirectoryRowActionsModifier`, keeping call sites concise and
/// preserving per-session interrupt actions across both sidebar and Workspaces directory views.
struct HCDirectoryRowActionHandlers {
    let accentColor: Color
    var newSessionSymbol: String = "square.and.pencil"
    var onWorkspaceSettings: ((WorkspaceGroup) -> Void)? = nil
    let onTogglePinWorkspace: (WorkspaceGroup) -> Void
    let onNewSession: (WorkspaceGroup) -> Void
    let onRenameWorkspace: (WorkspaceGroup) -> Void
    let onBindProfile: (WorkspaceGroup) -> Void
    let onDeleteWorkspace: (WorkspaceGroup) -> Void
    let isSessionRunning: (String, SessionInfo) -> Bool
    let isSessionStopping: (String, SessionInfo) -> Bool
    let onInterruptSession: (String, SessionInfo) -> Void
    let onTogglePinSession: (String, SessionInfo) -> Void
    var onRenameSession: ((String, SessionInfo) -> Void)? = nil
    let onDeleteSession: (String, SessionInfo) -> Void
}

/// Shared row-level swipe & context-menu modifier driven strictly by `HCWorkspaceDirectorySwipeScope`.
/// Used by both `WorkspaceSessionSidebarView` and `WorkspacesFeatureView` so production action
/// isolation is enforced by the exact same `swipeScope` mapping covered in unit tests.
struct HCDirectoryRowActionsModifier: ViewModifier {
    let scope: HCWorkspaceDirectorySwipeScope
    let handlers: HCDirectoryRowActionHandlers

    @ViewBuilder
    func body(content: Content) -> some View {
        switch scope {
        case let .workspace(workspace, canDeleteAndPin):
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if canDeleteAndPin {
                        Button {
                            handlers.onTogglePinWorkspace(workspace)
                        } label: {
                            Label(
                                workspace.isPinned ? "取消置顶" : "置顶",
                                systemImage: workspace.isPinned ? "pin.slash.fill" : "pin.fill"
                            )
                        }
                        .tint(.orange)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if canDeleteAndPin {
                        Button(role: .destructive) {
                            handlers.onDeleteWorkspace(workspace)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    Button {
                        handlers.onRenameWorkspace(workspace)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    .tint(.orange)
                    Button {
                        handlers.onNewSession(workspace)
                    } label: {
                        Label("新会话", systemImage: handlers.newSessionSymbol)
                    }
                    .tint(handlers.accentColor)
                }
                .contextMenu {
                    if let onWorkspaceSettings = handlers.onWorkspaceSettings {
                        Button("工作区设置", systemImage: "gearshape") {
                            onWorkspaceSettings(workspace)
                        }
                    }
                    if canDeleteAndPin {
                        Button {
                            handlers.onTogglePinWorkspace(workspace)
                        } label: {
                            Label(
                                workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                                systemImage: workspace.isPinned ? "pin.slash" : "pin"
                            )
                        }
                    }
                    Button {
                        handlers.onNewSession(workspace)
                    } label: {
                        Label("新建会话", systemImage: handlers.newSessionSymbol)
                    }
                    Button {
                        handlers.onRenameWorkspace(workspace)
                    } label: {
                        Label("重命名工作区", systemImage: "pencil")
                    }
                    if workspace.readOnly != true {
                        Button("绑定智能体档案", systemImage: "person.crop.square") {
                            handlers.onBindProfile(workspace)
                        }
                    }
                    if canDeleteAndPin {
                        Divider()
                        Button(role: .destructive) {
                            handlers.onDeleteWorkspace(workspace)
                        } label: {
                            Label("删除工作区", systemImage: "trash")
                        }
                    }
                }

        case let .session(workspace, session):
            let sessionRunning = handlers.isSessionRunning(workspace.jid, session)
            let sessionStopping = handlers.isSessionStopping(workspace.jid, session)
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        handlers.onTogglePinSession(workspace.jid, session)
                    } label: {
                        Label(
                            session.isPinned ? "取消置顶" : "置顶",
                            systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill"
                        )
                    }
                    .tint(.orange)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if sessionRunning || sessionStopping {
                        Button {
                            handlers.onInterruptSession(workspace.jid, session)
                        } label: {
                            Label(sessionStopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                        }
                        .tint(.red)
                        .disabled(sessionStopping)
                    }
                    Button(role: .destructive) {
                        handlers.onDeleteSession(workspace.jid, session)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    if let onRenameSession = handlers.onRenameSession {
                        Button {
                            onRenameSession(workspace.jid, session)
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(handlers.accentColor)
                    }
                }
                .contextMenu {
                    if sessionRunning || sessionStopping {
                        Button {
                            handlers.onInterruptSession(workspace.jid, session)
                        } label: {
                            Label(sessionStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                        }
                        .disabled(sessionStopping)
                        Divider()
                    }
                    Button {
                        handlers.onTogglePinSession(workspace.jid, session)
                    } label: {
                        Label(
                            session.isPinned ? "取消置顶会话" : "置顶会话",
                            systemImage: session.isPinned ? "pin.slash" : "pin"
                        )
                    }
                    if let onRenameSession = handlers.onRenameSession {
                        Button {
                            onRenameSession(workspace.jid, session)
                        } label: {
                            Label("重命名会话", systemImage: "pencil")
                        }
                    }
                    Button(role: .destructive) {
                        handlers.onDeleteSession(workspace.jid, session)
                    } label: {
                        Label("删除会话", systemImage: "trash")
                    }
                }

        case .disabled:
            content
        }
    }
}

extension View {
    func hcDirectoryRowActions(
        for scope: HCWorkspaceDirectorySwipeScope,
        handlers: HCDirectoryRowActionHandlers
    ) -> some View {
        modifier(HCDirectoryRowActionsModifier(scope: scope, handlers: handlers))
    }
}

/// Pure sibling-row builder for the workspace directory `List`.
/// Emitting workspace headers and child sessions as flat sibling rows guarantees that SwiftUI
/// never propagates or merges workspace `.swipeActions` / `.contextMenu` onto child session rows.
enum HCWorkspaceDirectoryLayout {
    static func matchedSessions(
        in workspace: WorkspaceGroup,
        sessionsByWorkspace: [String: [SessionInfo]],
        trimmedQuery: String
    ) -> [SessionInfo] {
        let sessions = sessionsByWorkspace[workspace.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if workspace.name.lowercased().contains(trimmedQuery)
            || workspace.folder.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    static func rows(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        trimmedQuery: String,
        isLoadingSessions: Bool,
        isWorkspaceExpanded: (String) -> Bool,
        visibleSessionLimit: (String) -> Int,
        initialSessionsPerWorkspace: Int
    ) -> [HCWorkspaceDirectoryRow] {
        let isSearching = !trimmedQuery.isEmpty
        var result: [HCWorkspaceDirectoryRow] = []

        for workspace in workspaces {
            let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
            let allSessions = matchedSessions(
                in: workspace,
                sessionsByWorkspace: sessionsByWorkspace,
                trimmedQuery: trimmedQuery
            )
            let isExpanded = isSearching || isWorkspaceExpanded(workspace.jid)
            let limit = isSearching ? allSessions.count : visibleSessionLimit(workspace.jid)
            let visibleSessions = Array(allSessions.prefix(limit))
            let remaining = max(0, allSessions.count - visibleSessions.count)

            result.append(
                HCWorkspaceDirectoryRow(
                    id: "ws-header#\(workspace.jid)",
                    kind: .workspaceHeader(
                        workspace: workspace,
                        isProtectedHome: isProtectedHome,
                        totalSessionCount: allSessions.count,
                        hasRunning: allSessions.contains(where: \.isRunning),
                        isExpanded: isExpanded,
                        isSearching: isSearching
                    )
                )
            )

            guard isExpanded else { continue }

            if isLoadingSessions && visibleSessions.isEmpty {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-loading#\(workspace.jid)",
                        kind: .loading(workspaceJid: workspace.jid)
                    )
                )
            } else if visibleSessions.isEmpty {
                result.append(
                    HCWorkspaceDirectoryRow(
                        id: "ws-empty#\(workspace.jid)",
                        kind: .emptyPrompt(workspace: workspace)
                    )
                )
            } else {
                for session in visibleSessions {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "\(workspace.jid)#\(session.id)",
                            kind: .session(workspace: workspace, session: session)
                        )
                    )
                }

                if remaining > 0 {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "ws-more#\(workspace.jid)",
                            kind: .showMore(workspaceJid: workspace.jid, remaining: remaining)
                        )
                    )
                } else if !isSearching && allSessions.count > initialSessionsPerWorkspace {
                    result.append(
                        HCWorkspaceDirectoryRow(
                            id: "ws-collapse#\(workspace.jid)",
                            kind: .collapse(workspaceJid: workspace.jid, initialLimit: initialSessionsPerWorkspace)
                        )
                    )
                }
            }
        }

        return result
    }
}

/// Native sidebar listing Workspaces and Sessions inside `ChatWorkbenchView`'s `NavigationStack` / `NavigationSplitView`.
/// Uses a single persistent `.plain` List, `.searchable` cross-workspace search, collapsible sibling directory rows,
/// per-workspace session pagination (default 6 visible + "Show more"), draft indicators, and native dialogs.
private struct WorkspaceSessionSidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    var onOpenCompactSession: ((String, String) -> Void)?

    @State private var searchText = ""
    @State private var selectedFolderFilter: String = "__all__" // "__all__", "__pinned__", or workspace.jid
    @State private var showWorkspaceDirectoryMode = false
    @State private var pinFeedbackTrigger = 0
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var workspaceRenameDraft = ""

    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionRenameDraft = ""

    private struct StreamFeedItem: Identifiable {
        var id: String { "\(workspace.jid)#agent:\(session.id)" }
        let workspace: WorkspaceGroup
        let session: SessionInfo
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredWorkspaces: [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return store.workspaces }
        return store.workspaces.filter { ws in
            if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
                return true
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            return sessions.contains {
                $0.name.lowercased().contains(trimmedQuery)
                    || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
            }
        }
    }

    /// Unified Telegram / Mew style flat conversation feed ordered by:
    /// 1) Pinned sessions first (newest `pinnedAt` first),
    /// 2) Then most recently active sessions across workspaces (or filtered to one workspace folder).
    private var effectiveFolderFilter: String {
        if selectedFolderFilter == "__all__" || selectedFolderFilter == "__pinned__" {
            return selectedFolderFilter
        }
        return store.workspaces.contains(where: { $0.jid == selectedFolderFilter })
            ? selectedFolderFilter
            : "__all__"
    }

    private var unifiedFeedItems: [StreamFeedItem] {
        let q = trimmedQuery
        let activeFilter = effectiveFolderFilter
        var items: [StreamFeedItem] = []
        for ws in store.workspaces {
            if activeFilter != "__all__" && activeFilter != "__pinned__" && ws.jid != activeFilter {
                continue
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            for session in sessions {
                if activeFilter == "__pinned__" && !session.isPinned {
                    continue
                }
                if !q.isEmpty {
                    let hit = session.name.lowercased().contains(q)
                        || (session.lastMessagePreview?.lowercased().contains(q) ?? false)
                        || ws.name.lowercased().contains(q)
                    if !hit { continue }
                }
                items.append(StreamFeedItem(workspace: ws, session: session))
            }
        }
        return items.sorted { lhs, rhs in
            if lhs.session.isPinned != rhs.session.isPinned {
                return lhs.session.isPinned
            }
            if lhs.session.isPinned && rhs.session.isPinned {
                let lp = lhs.session.pinnedAt ?? ""
                let rp = rhs.session.pinnedAt ?? ""
                if lp != rp { return lp > rp }
            }
            let lt = lhs.session.lastActiveAt ?? lhs.session.createdAt
            let rt = rhs.session.lastActiveAt ?? rhs.session.createdAt
            if lt != rt { return lt > rt }
            return lhs.id < rhs.id
        }
    }

    private var activeTargetWorkspaceForNewSession: WorkspaceGroup? {
        if selectedFolderFilter != "__all__" && selectedFolderFilter != "__pinned__",
           let ws = store.workspaces.first(where: { $0.jid == selectedFolderFilter }) {
            return ws
        }
        return store.selectedWorkspace ?? store.workspaces.first
    }

    var body: some View {
        // Keep a single persistent `.plain` List across both feed and directory modes so UIKit's
        // `UINavigationController` / `UISearchController` / `UIRefreshControl` stay bound to one
        // `contentScrollView` without altering the default Telegram flat conversation feed styling.
        List {
            if showWorkspaceDirectoryMode {
                workspaceDirectorySections
            } else {
                telegramConversationSections
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(palette.canvas)
        .tint(palette.accent)
        .hcListDensity()
        .sensoryFeedback(.impact(weight: .medium), trigger: pinFeedbackTrigger)
        .searchable(text: $searchText, prompt: "搜索对话、消息或工作区")
        .navigationTitle("对话")
        .refreshable {
            await store.refreshWorkspaces()
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { store.openPlatformDestination(.inbox) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "tray")
                        if store.pendingInboxCount > 0 {
                            Text("\(store.pendingInboxCount)").font(.caption2.bold()).monospacedDigit()
                                .foregroundStyle(palette.onAccent).padding(4)
                                .background(Capsule().fill(palette.accent))
                        }
                    }.frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("收件箱，\(store.pendingInboxCount) 项待处理")
                Button { store.commandPaletteSearchOnly = false; store.commandPalettePresented = true } label: {
                    Image(systemName: "command").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("打开命令面板")
                Button {
                    HCHaptics.selection()
                    showWorkspaceDirectoryMode.toggle()
                } label: {
                    Label(
                        showWorkspaceDirectoryMode ? "切换到对话流" : "按工作区目录查看",
                        systemImage: showWorkspaceDirectoryMode ? "list.bullet.below.rectangle" : "folder"
                    )
                }
                .accessibilityLabel(showWorkspaceDirectoryMode ? "切换到对话流" : "按工作区目录查看")

                Button {
                    HCHaptics.light()
                    store.showCreateWorkspace = true
                } label: {
                    Label("新建工作区", systemImage: "folder.badge.plus")
                }
                .accessibilityLabel("新建工作区")

                Button {
                    if let wsJid = activeTargetWorkspaceForNewSession?.jid {
                        HCHaptics.light()
                        store.newSessionWorkspaceJid = wsJid
                    }
                } label: {
                    if store.isCreatingSession {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("新建会话", systemImage: "square.and.pencil")
                    }
                }
                .disabled(store.isCreatingSession || activeTargetWorkspaceForNewSession == nil)
                .accessibilityLabel("新建会话")
            }
        }
        .confirmationDialog(
            "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
            isPresented: Binding(
                get: { workspacePendingDelete != nil },
                set: { if !$0 { workspacePendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除工作区", role: .destructive) {
                if let target = workspacePendingDelete {
                    workspacePendingDelete = nil
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
            }
            Button("取消", role: .cancel) { workspacePendingDelete = nil }
        } message: {
            Text("将永久删除该工作区及其下的全部会话记录，此操作不可撤销。")
        }
        .alert(
            "重命名工作区",
            isPresented: Binding(
                get: { workspacePendingRename != nil },
                set: { if !$0 { workspacePendingRename = nil } }
            )
        ) {
            TextField("工作区名称", text: $workspaceRenameDraft)
            Button("取消", role: .cancel) { workspacePendingRename = nil }
            Button("保存") {
                if let target = workspacePendingRename {
                    let nextName = workspaceRenameDraft
                    workspacePendingRename = nil
                    Task { await store.renameWorkspace(jid: target.jid, name: nextName) }
                }
            }
        }
        .confirmationDialog(
            "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除会话", role: .destructive) {
                if let target = sessionPendingDelete {
                    sessionPendingDelete = nil
                    Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                }
            }
            Button("取消", role: .cancel) { sessionPendingDelete = nil }
        } message: {
            Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
        }
        .alert(
            "重命名会话",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: { if !$0 { sessionPendingRename = nil } }
            )
        ) {
            TextField("会话名称（最多 40 字）", text: $sessionRenameDraft)
            Button("取消", role: .cancel) { sessionPendingRename = nil }
            Button("保存") {
                if let target = sessionPendingRename {
                    let nextName = sessionRenameDraft
                    sessionPendingRename = nil
                    Task {
                        await store.renameSession(
                            workspaceJid: target.workspaceJid,
                            sessionId: target.session.id,
                            name: nextName
                        )
                    }
                }
            }
        }
    }

    // MARK: - Modern Telegram / Mew Style Flat Conversation Feed + Folder Chips

    @ViewBuilder
    private var telegramConversationSections: some View {
        let feed = unifiedFeedItems
        let pinnedCount = store.pinnedSessionEntries.count

        // 1. Horizontal Telegram-style Workspace Folder Bar
        if !store.workspaces.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            folderFilterChip(
                                id: "__all__",
                                title: "全部",
                                emoji: nil,
                                systemImage: "tray.full.fill",
                                badgeCount: nil,
                                isRunning: false,
                                workspace: nil
                            )
                            if pinnedCount > 0 {
                                folderFilterChip(
                                    id: "__pinned__",
                                    title: "已置顶",
                                    emoji: nil,
                                    systemImage: "pin.fill",
                                    badgeCount: pinnedCount,
                                    isRunning: false,
                                    workspace: nil
                                )
                            }
                            ForEach(store.workspaces) { ws in
                                let sessions = store.sessionsByWorkspace[ws.jid] ?? []
                                let wsRunning = sessions.contains(where: \.isRunning)
                                folderFilterChip(
                                    id: ws.jid,
                                    title: ws.name,
                                    emoji: ws.agentProfileAvatarEmoji,
                                    systemImage: nil,
                                    badgeCount: sessions.isEmpty ? nil : sessions.count,
                                    isRunning: wsRunning,
                                    workspace: ws
                                )
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            // 2. Clean Full-Width Conversation Rows
            if feed.isEmpty {
                Section {
                    if !trimmedQuery.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else if store.workspaces.isEmpty {
                        ContentUnavailableView {
                            Label("暂无工作区", systemImage: "bubble.left.and.text.bubble.right")
                        } description: {
                            Text("创建一个工作区，立即开始与 HappyClaw 对话。")
                        } actions: {
                            Button("新建工作区") {
                                HCHaptics.light()
                                store.showCreateWorkspace = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label(selectedFolderFilter == "__pinned__" ? "暂无置顶会话" : "暂无对话", systemImage: "bubble.left.and.bubble.right")
                        } description: {
                            Text(selectedFolderFilter == "__pinned__"
                                ? "左滑任意会话或点击对话页右上角图钉即可置顶并跨端同步。"
                                : "在当前工作区发起一个全新对话。")
                        } actions: {
                            if let targetWs = activeTargetWorkspaceForNewSession, selectedFolderFilter != "__pinned__" {
                                Button("在「\(targetWs.name)」新建对话") {
                                    HCHaptics.light()
                                    store.newSessionWorkspaceJid = targetWs.jid
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(palette.accent)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            } else {
                Section {
                    ForEach(feed) { item in
                        telegramConversationRow(item)
                    }
                }
            }
    }

    @ViewBuilder
    private func folderFilterChip(
        id: String,
        title: String,
        emoji: String?,
        systemImage: String?,
        badgeCount: Int?,
        isRunning: Bool,
        workspace: WorkspaceGroup?
    ) -> some View {
        let selected = effectiveFolderFilter == id
        let isProtectedHome = (workspace?.isHome == true) || (workspace?.isMyHome == true)

        Button {
            HCHaptics.selection()
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                selectedFolderFilter = id
            }
        } label: {
            HStack(spacing: 5) {
                if let emoji, !emoji.isEmpty {
                    Text(emoji).font(.caption)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? palette.onAccent : (id == "__pinned__" ? .orange : palette.accent))
                }
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? palette.onAccent : palette.textPrimary)
                    .lineLimit(1)
                if isRunning {
                    Circle()
                        .fill(selected ? palette.onAccent : palette.success)
                        .frame(width: 6, height: 6)
                } else if let badgeCount, badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? palette.onAccent.opacity(0.85) : palette.textMuted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(selected ? palette.accent : palette.surface)
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? Color.clear : palette.border.opacity(0.75),
                            lineWidth: 0.7
                        )
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let workspace {
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                if !isProtectedHome {
                    Button {
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(workspace.isPinned ? "取消置顶工作区" : "置顶工作区", systemImage: workspace.isPinned ? "pin.slash" : "pin")
                    }
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func telegramConversationRow(_ item: StreamFeedItem) -> some View {
        let workspace = item.workspace
        let session = item.session
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let showWorkspaceTag = selectedFolderFilter == "__all__" || selectedFolderFilter == "__pinned__"
        let relativeTime = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt)
        let previewText: String = {
            if isStopping { return "正在停止当前生成…" }
            if isRunning { return "正在思考与生成回复…" }
            if let p = session.lastMessagePreview?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                return p
            }
            return "点击进入对话"
        }()

        Button {
            HCHaptics.light()
            openSession(workspaceJid: workspace.jid, sessionId: session.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                workspaceAvatarBadge(workspace: workspace, isRunning: isRunning)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(session.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)

                        if showWorkspaceTag {
                            Text(workspace.name)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(palette.surface.opacity(0.9))
                                        .overlay(Capsule().strokeBorder(palette.border.opacity(0.65), lineWidth: 0.6))
                                )
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            if session.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange)
                            }
                            if let relativeTime {
                                Text(relativeTime)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(palette.textMuted)
                            }
                        }
                    }

                    Text(previewText)
                        .font(.system(size: 14))
                        .foregroundStyle(isStopping ? palette.warning : (isRunning ? palette.accent : palette.textSecondary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .listRowBackground(
            isSelected
                ? palette.accentSoft.opacity(0.55)
                : (session.isPinned ? palette.accent.opacity(palette.isDark ? 0.07 : 0.045) : palette.canvas)
        )
        .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                pinFeedbackTrigger += 1
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(
                    session.isPinned ? "取消置顶" : "置顶",
                    systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isRunning || isStopping {
                Button {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                }
                .tint(.red)
                .disabled(isStopping)
            }
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.indigo)
        }
        .contextMenu {
            if isRunning || isStopping {
                Button {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                }
                .disabled(isStopping)
                Divider()
            }
            Button {
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(session.isPinned ? "取消置顶会话" : "置顶会话", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名会话", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    /// Distinct, soft Telegram/Mew-inspired 46×46 avatar for each workspace:
    /// - Home keeps the official HappyClaw emblem
    /// - Workspaces with an emoji render it centered on a soft tinted squircle
    /// - All other workspaces derive a deterministic soft gradient + clean monogram (eliminating repeated identical icons)
    private func workspaceAvatarBadge(workspace: WorkspaceGroup, isRunning: Bool) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let tint = Self.workspaceAvatarTint(for: workspace.name)
        let monogram = String(workspace.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()

        return ZStack(alignment: .bottomTrailing) {
            if isProtectedHome {
                HCBrandMark(size: 46)
            } else if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(tint.opacity(palette.isDark ? 0.26 : 0.14))
                    Text(emoji)
                        .font(.system(size: 24))
                }
                .frame(width: 46, height: 46)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.88), tint.opacity(0.62)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(monogram.isEmpty ? "H" : monogram)
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 46, height: 46)
            }

            if isRunning {
                Circle()
                    .fill(palette.success)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(palette.canvas, lineWidth: 2))
                    .offset(x: 2, y: 2)
            }
        }
    }

    private static func workspaceAvatarTint(for name: String) -> Color {
        let swatches: [Color] = [
            Color(red: 0.24, green: 0.56, blue: 0.96), // Sky Blue
            Color(red: 0.16, green: 0.70, blue: 0.52), // Emerald
            Color(red: 0.56, green: 0.40, blue: 0.92), // Violet
            Color(red: 0.92, green: 0.44, blue: 0.30), // Coral
            Color(red: 0.88, green: 0.60, blue: 0.16), // Amber
            Color(red: 0.14, green: 0.64, blue: 0.72), // Teal
            Color(red: 0.86, green: 0.34, blue: 0.56), // Rose
        ]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return swatches[Int(hash.magnitude % UInt(swatches.count))]
    }

    private var workspaceDirectoryFlatRows: [HCWorkspaceDirectoryRow] {
        HCWorkspaceDirectoryLayout.rows(
            workspaces: filteredWorkspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            trimmedQuery: trimmedQuery,
            isLoadingSessions: store.isLoadingSessions,
            isWorkspaceExpanded: { store.isWorkspaceExpanded($0) },
            visibleSessionLimit: { store.visibleSessionLimit(for: $0) },
            initialSessionsPerWorkspace: AppStore.initialSessionsPerWorkspace
        )
    }

    /// Classic collapsible workspace-tree directory mode (1-tap toggleable from the top toolbar).
    /// Renders workspace headers and expanded sessions as sibling `List` rows (rather than nesting
    /// child rows inside a `DisclosureGroup` with `.swipeActions`), so SwiftUI never merges workspace
    /// swipe actions onto child session rows.
    @ViewBuilder
    private var workspaceDirectorySections: some View {
        if filteredWorkspaces.isEmpty {
            Section {
                if !trimmedQuery.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ContentUnavailableView(
                        "暂无工作区",
                        systemImage: "bubble.left.and.text.bubble.right",
                        description: Text("点击右上角新建工作区，立即开始与 HappyClaw 对话。")
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        } else {
            Section {
                ForEach(workspaceDirectoryFlatRows) { row in
                    workspaceDirectoryRowView(row)
                }
            } header: {
                HStack(spacing: 6) {
                    Text("工作区与会话")
                    Spacer()
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                        Text(store.wsConnected ? "实时在线" : "重连中")
                            .font(.caption2)
                            .foregroundStyle(store.wsConnected ? palette.success : palette.textMuted)
                    }
                }
                .listRowBackground(palette.canvas)
            }
        }
    }

    private var directoryActionHandlers: HCDirectoryRowActionHandlers {
        HCDirectoryRowActionHandlers(
            accentColor: palette.accent,
            newSessionSymbol: "square.and.pencil",
            onTogglePinWorkspace: { workspace in
                pinFeedbackTrigger += 1
                Task { await store.togglePinWorkspace(workspace) }
            },
            onNewSession: { workspace in
                store.newSessionWorkspaceJid = workspace.jid
            },
            onRenameWorkspace: { workspace in
                workspaceRenameDraft = workspace.name
                workspacePendingRename = workspace
            },
            onBindProfile: { workspace in
                store.profileBindingWorkspaceJid = workspace.jid
            },
            onDeleteWorkspace: { workspace in
                workspacePendingDelete = workspace
            },
            isSessionRunning: { workspaceJid, session in
                store.isSessionRunning(workspaceJid: workspaceJid, sessionId: session.id)
            },
            isSessionStopping: { workspaceJid, session in
                store.isSessionStopping(workspaceJid: workspaceJid, sessionId: session.id)
            },
            onInterruptSession: { workspaceJid, session in
                HCHaptics.medium()
                Task { _ = await store.interruptSession(workspaceJid: workspaceJid, sessionId: session.id) }
            },
            onTogglePinSession: { workspaceJid, session in
                pinFeedbackTrigger += 1
                Task { await store.togglePinSession(workspaceJid: workspaceJid, session: session) }
            },
            onRenameSession: { workspaceJid, session in
                sessionRenameDraft = session.name
                sessionPendingRename = (workspaceJid, session)
            },
            onDeleteSession: { workspaceJid, session in
                sessionPendingDelete = (workspaceJid, session)
            }
        )
    }

    private func workspaceDirectoryRowView(_ row: HCWorkspaceDirectoryRow) -> some View {
        workspaceDirectoryRowContent(row)
            .hcDirectoryRowActions(for: row.swipeScope, handlers: directoryActionHandlers)
    }

    @ViewBuilder
    private func workspaceDirectoryRowContent(_ row: HCWorkspaceDirectoryRow) -> some View {
        switch row.kind {
        case let .workspaceHeader(workspace, isProtectedHome, totalSessionCount, hasRunning, isExpanded, isSearching):
            workspaceDirectoryHeaderRow(
                workspace: workspace,
                isProtectedHome: isProtectedHome,
                totalSessionCount: totalSessionCount,
                hasRunning: hasRunning,
                isExpanded: isExpanded,
                isSearching: isSearching
            )
            .listRowBackground(palette.canvas)
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载会话…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            .listRowBackground(palette.canvas)
        case let .emptyPrompt(workspace):
            emptyWorkspaceSessionPrompt(workspace: workspace)
                .padding(.leading, 12)
                .listRowBackground(palette.canvas)
        case let .session(workspace, session):
            let isSelected = store.selectedWorkspaceJid == workspace.jid
                && store.selectedSessionId == session.id
            sessionRow(workspace: workspace, session: session, isSelected: isSelected)
                .padding(.leading, 12)
        case let .showMore(workspaceJid, remaining):
            Button {
                withAnimation(.snappy) {
                    store.showMoreSessions(in: workspaceJid)
                }
            } label: {
                Label("展开更多会话（剩余 \(remaining) 条）", systemImage: "chevron.down.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
            }
            .padding(.leading, 12)
            .listRowBackground(palette.canvas)
        case let .collapse(workspaceJid, initialLimit):
            Button {
                withAnimation(.snappy) {
                    store.collapseSessionsPage(in: workspaceJid)
                }
            } label: {
                Label("收起至前 \(initialLimit) 条", systemImage: "chevron.up.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            .listRowBackground(palette.canvas)
        }
    }

    private func workspaceDirectoryHeaderRow(
        workspace: WorkspaceGroup,
        isProtectedHome: Bool,
        totalSessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool,
        isSearching: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                guard !isSearching else { return }
                HCHaptics.light()
                withAnimation(.snappy(duration: 0.22)) {
                    store.toggleWorkspaceExpanded(workspace.jid)
                }
            } label: {
                HStack(spacing: 8) {
                    if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.subheadline)
                    } else {
                        HCBrandMark(size: 18)
                    }
                    Text(workspace.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if isProtectedHome {
                        Text("主空间")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.accentSoft))
                    } else if workspace.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(.orange)
                            .hcSymbolBounce(value: workspace.isPinned)
                    }
                    Spacer(minLength: 4)
                    if hasRunning {
                        Circle()
                            .fill(palette.success)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("运行中")
                    }
                    if store.isLoadingSessions && totalSessionCount == 0 {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("\(totalSessionCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(workspace.name)，\(totalSessionCount) 个会话")
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")
            .accessibilityHint(isSearching ? "搜索结果已自动展开" : (isExpanded ? "轻点折叠工作区" : "轻点展开工作区"))

            Menu {
                if !isProtectedHome {
                    Button {
                        pinFeedbackTrigger += 1
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(
                            workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                            systemImage: workspace.isPinned ? "pin.slash" : "pin"
                        )
                    }
                }
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if workspace.readOnly != true {
                    Button("绑定智能体档案", systemImage: "person.crop.square") { store.profileBindingWorkspaceJid = workspace.jid }
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("工作区 \(workspace.name) 更多操作")
        }
    }

    private func emptyWorkspaceSessionPrompt(workspace: WorkspaceGroup) -> some View {
        Button {
            store.newSessionWorkspaceJid = workspace.jid
        } label: {
            Label("点击发起新对话", systemImage: "plus.bubble")
                .font(.subheadline)
                .foregroundStyle(palette.accent)
        }
        .disabled(store.isCreatingSession)
    }

    private func workspaceSectionHeader(
        workspace: WorkspaceGroup,
        isProtectedHome: Bool,
        sessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    store.toggleWorkspaceExpanded(workspace.jid)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.subheadline)
                    } else {
                        HCBrandMark(size: 16)
                    }

                    Text(workspace.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    Text("\(sessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if hasRunning {
                        Circle()
                            .fill(palette.success)
                            .frame(width: 6, height: 6)
                        .accessibilityLabel("运行中")
                    }

                    if isProtectedHome {
                        Text("主空间")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                store.newSessionWorkspaceJid = workspace.jid
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)
            .disabled(store.isCreatingSession)
            .accessibilityLabel("在 \(workspace.name) 新建会话")

            Menu {
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }

                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }

                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("工作区 \(workspace.name) 更多操作")
        }
        .textCase(nil)
    }

    private func openSession(workspaceJid: String, sessionId: String) {
        if let onOpenCompactSession {
            onOpenCompactSession(workspaceJid, sessionId)
        } else {
            preferredCompactColumn = .detail
        }
    }

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo, isSelected: Bool) -> some View {
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return HStack(spacing: 0) {
            Button {
            HCHaptics.light()
            openSession(workspaceJid: workspace.jid, sessionId: session.id)
            Task {
                await store.selectSession(
                    workspaceJid: workspace.jid,
                    sessionId: session.id,
                    switchToChat: false
                )
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: session.isPinned ? "pin.fill" : (isSelected ? "bubble.left.fill" : "bubble.left"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
                    .frame(width: 18)
                    .hcSymbolReplace()
                    .hcSymbolBounce(value: session.isPinned)

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = session.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                    Text(rel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                let sessionRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
                let sessionStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
                if sessionStopping {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("正在停止")
                } else if sessionRunning {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("运行中")
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
            Menu {
                if store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id) || store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id) {
                    Button(store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id) ? "正在停止…" : "中断当前生成") {
                        HCHaptics.medium()
                        Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                    }
                    .disabled(store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id))
                    Divider()
                }
                Button(session.isPinned ? "取消置顶" : "置顶") {
                    Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
                }
                Button("重命名") { sessionRenameDraft = session.name; sessionPendingRename = (workspace.jid, session) }
                Button("删除", role: .destructive) { sessionPendingDelete = (workspace.jid, session) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("会话 \(session.name) 更多操作")
        }
        .listRowBackground(isSelected ? palette.accentSoft.opacity(0.45) : palette.canvas)
    }
}
