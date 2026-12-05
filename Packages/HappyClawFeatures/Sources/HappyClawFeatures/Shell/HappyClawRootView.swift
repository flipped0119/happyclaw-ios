import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Top-level root view of the HappyClaw iOS 26 Liquid Glass app.
public struct HappyClawRootView: View {
    @State private var store: AppStore

    @MainActor
    public init(store: AppStore? = nil) {
        _store = State(initialValue: store ?? AppStore())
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var didMoveAwayFromActive = false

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
                        Text("正在连接 HappyClaw…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .connected:
                    MainShellView()
                }
            }

            if let toast = store.platformToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.accent)
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .hcLiquidGlass(in: Capsule(), interactive: false)
                .padding(.top, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: store.platformToast)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background, .inactive:
                didMoveAwayFromActive = true
            case .active:
                guard didMoveAwayFromActive else { return }
                didMoveAwayFromActive = false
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
            Tab(AppTab.workspaces.title, systemImage: AppTab.workspaces.systemImage, value: AppTab.workspaces) {
                WorkspacesFeatureView()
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
        .tint(palette.accent)
    }
}

/// Native NavigationSplitView + trailing Inspector workbench for the Chat tab.
/// Automatically adapts between single-column compact navigation (folded iPhone Duo 5.4" / iPhone)
/// and side-by-side split view + trailing inspector column (unfolded iPhone Duo 7.6" / iPad).
private struct ChatWorkbenchView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var splitVisibility: NavigationSplitViewVisibility = .automatic
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var didApplyLaunchArgs = false

    private var shouldHideTabBar: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact && store.isChatKeyboardActive
        #else
        return false
        #endif
    }

    var body: some View {
        @Bindable var bindableStore = store

        NavigationSplitView(
            columnVisibility: $splitVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            WorkspaceSessionSidebarView(preferredCompactColumn: $preferredCompactColumn)
        } detail: {
            ChatFeatureView()
        }
        .navigationSplitViewStyle(.balanced)
        #if os(iOS)
        .toolbar(shouldHideTabBar ? .hidden : .automatic, for: .tabBar)
        #endif
        .inspector(isPresented: $bindableStore.inspectorPresented) {
            SessionInspectorView()
                .inspectorColumnWidth(min: 260, ideal: 300, max: 360)
        }
        #if os(iOS)
        .onChange(of: horizontalSizeClass) { _, newSizeClass in
            // Auto-collapse inspector when folding from unfolded regular width to compact outer display.
            if newSizeClass == .compact && store.inspectorPresented {
                store.inspectorPresented = false
            }
        }
        #endif
        .task {
            guard !didApplyLaunchArgs else { return }
            didApplyLaunchArgs = true
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--open-chat") {
                preferredCompactColumn = .detail
            }
            if args.contains("--open-inspector") {
                store.inspectorPresented = true
            }
        }
    }
}

/// Native sidebar listing Workspaces and Sessions inside `ChatWorkbenchView`'s `NavigationSplitView`.
/// Uses uniform continuous-rounded card rows (avoiding `.insetGrouped` top/middle/bottom corner mismatch),
/// workspace management (new session, rename, delete non-Home with confirmation), and session swipe/context actions.
private struct WorkspaceSessionSidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Binding var preferredCompactColumn: NavigationSplitViewColumn

    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var workspaceRenameDraft = ""

    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionRenameDraft = ""

    var body: some View {
        List {
            ForEach(store.workspaces) { workspace in
                workspaceSection(workspace)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle("对话")
        .refreshable {
            await store.refreshWorkspaces()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if let wsJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                        Task {
                            let created = await store.createSession(in: wsJid)
                            if created != nil {
                                preferredCompactColumn = .detail
                            }
                        }
                    }
                } label: {
                    if store.isCreatingSession {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "square.and.pencil")
                    }
                }
                .disabled(store.isCreatingSession || (store.selectedWorkspaceJid == nil && store.workspaces.isEmpty))
                .accessibilityLabel("新建会话")
            }
        }
        .alert(
            "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
            isPresented: Binding(
                get: { workspacePendingDelete != nil },
                set: { if !$0 { workspacePendingDelete = nil } }
            )
        ) {
            Button("取消", role: .cancel) { workspacePendingDelete = nil }
            Button("删除工作区", role: .destructive) {
                if let target = workspacePendingDelete {
                    workspacePendingDelete = nil
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
            }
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
        .alert(
            "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            )
        ) {
            Button("取消", role: .cancel) { sessionPendingDelete = nil }
            Button("删除会话", role: .destructive) {
                if let target = sessionPendingDelete {
                    sessionPendingDelete = nil
                    Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                }
            }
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

    private func workspaceSection(_ workspace: WorkspaceGroup) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let sessions = store.sessionsByWorkspace[workspace.jid] ?? []
        return Section {
            if sessions.isEmpty {
                emptyWorkspaceSessionPrompt(workspace: workspace)
            } else {
                ForEach(sessions) { session in
                    let isSelected = store.selectedWorkspaceJid == workspace.jid
                        && store.selectedSessionId == session.id
                    sessionCardRow(workspace: workspace, session: session, isSelected: isSelected)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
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
                            .tint(palette.accent)
                        }
                        .contextMenu {
                            Button {
                                sessionRenameDraft = session.name
                                sessionPendingRename = (workspace.jid, session)
                            } label: {
                                Label("重命名会话", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                sessionPendingDelete = (workspace.jid, session)
                            } label: {
                                Label("删除会话", systemImage: "trash")
                            }
                        }
                }
            }
        } header: {
            workspaceSectionHeader(workspace: workspace, isProtectedHome: isProtectedHome)
        }
    }

    private func emptyWorkspaceSessionPrompt(workspace: WorkspaceGroup) -> some View {
        Button {
            Task {
                let created = await store.createSession(in: workspace.jid)
                if created != nil {
                    preferredCompactColumn = .detail
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus.bubble")
                    .font(.caption)
                    .foregroundStyle(palette.accent)
                Text("点击发起新对话")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(palette.elevated.opacity(0.75))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), style: StrokeStyle(lineWidth: 0.75, dash: [4, 3]))
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(store.isCreatingSession)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 3, leading: 14, bottom: 5, trailing: 14))
    }

    private func workspaceSectionHeader(workspace: WorkspaceGroup, isProtectedHome: Bool) -> some View {
        HStack(spacing: 8) {
            if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                Text(emoji)
                    .font(.subheadline)
            } else {
                HCBrandMark(size: 17)
            }

            Text(workspace.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)

            if isProtectedHome {
                Text("主空间")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.surface))
            }

            Spacer(minLength: 4)

            Button {
                Task {
                    let created = await store.createSession(in: workspace.jid)
                    if created != nil {
                        preferredCompactColumn = .detail
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(palette.accentSoft.opacity(0.75)))
            }
            .buttonStyle(.plain)
            .disabled(store.isCreatingSession)
            .accessibilityLabel("在 \(workspace.name) 新建会话")

            Menu {
                Button {
                    Task {
                        let created = await store.createSession(in: workspace.jid)
                        if created != nil {
                            preferredCompactColumn = .detail
                        }
                    }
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
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(palette.surface.opacity(0.9)))
            }
            .accessibilityLabel("工作区 \(workspace.name) 更多操作")
        }
        .padding(.top, 6)
        .padding(.bottom, 2)
        .textCase(nil)
    }

    private func sessionCardRow(workspace: WorkspaceGroup, session: SessionInfo, isSelected: Bool) -> some View {
        Button {
            preferredCompactColumn = .detail
            Task {
                await store.selectSession(
                    workspaceJid: workspace.jid,
                    sessionId: session.id,
                    switchToChat: false
                )
            }
        } label: {
            HStack(spacing: 10) {
                // Consistent leading accent indicator for active row
                Capsule()
                    .fill(isSelected ? palette.accent : Color.clear)
                    .frame(width: 3, height: 24)

                Image(systemName: session.isPinned ? "pin.fill" : (isSelected ? "bubble.left.fill" : "bubble.left"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isSelected ? palette.accent : palette.textMuted)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let preview = session.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if session.isRunning {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.accent)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isSelected ? palette.accentSoft : palette.elevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isSelected ? palette.accent.opacity(0.48) : palette.border.opacity(0.75),
                                lineWidth: isSelected ? 1.0 : 0.7
                            )
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
