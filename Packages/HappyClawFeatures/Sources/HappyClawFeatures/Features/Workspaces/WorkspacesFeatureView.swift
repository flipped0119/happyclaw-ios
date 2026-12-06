import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

private struct WorkspaceSessionRoute: Hashable {
    let workspaceJid: String
    let sessionId: String
}

/// Native iOS `.insetGrouped` workspace manager rendering collapsible workspace headers and
/// child sessions as flat sibling rows via `HCWorkspaceDirectoryLayout` + `hcDirectoryRowActions`,
/// preventing SwiftUI `DisclosureGroup` swipe-action leakage onto child session rows.
/// Session taps push `ChatFeatureView` directly inside this tab's own `NavigationStack` (matching Scarf/Hermex
/// per-tab stack isolation) so swiping back or tapping `< 工作区` always returns cleanly to the workspace list.
struct WorkspacesFeatureView: View {
    @Environment(AppStore.self) private var store
    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigationPath: [WorkspaceSessionRoute] = []
    @State private var searchText = ""
    @State private var pinFeedbackTrigger = 0
    @State private var showCreateWorkspace = false
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var renameDraft = ""
    @State private var settingsWorkspace: WorkspaceGroup?

    private var directoryRows: [HCWorkspaceDirectoryRow] {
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

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var totalSessionCount: Int {
        store.sessionsByWorkspace.values.reduce(0) { $0 + $1.count }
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

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                if trimmedQuery.isEmpty {
                    Section("概览") {
                        LabeledContent("工作区总数", value: "\(store.workspaces.count)")
                            .selectionDisabled(true)
                        LabeledContent("会话总数") {
                            if store.isLoadingSessions && totalSessionCount == 0 {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("\(totalSessionCount)")
                                    .monospacedDigit()
                            }
                        }
                        .selectionDisabled(true)
                        LabeledContent("实时通道") {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(store.wsConnected ? palette.success : palette.warning)
                                    .frame(width: 7, height: 7)
                                Text(store.wsConnected ? "已连接" : "重连中")
                                    .foregroundStyle(store.wsConnected ? palette.success : .secondary)
                            }
                        }
                        .selectionDisabled(true)
                    }
                }

                if let error = store.chatError, totalSessionCount == 0 {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(palette.danger)
                            Button("重新加载工作区与会话") {
                                Task { await store.refreshWorkspaces() }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                if filteredWorkspaces.isEmpty {
                    if !trimmedQuery.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView(
                            "暂无工作区",
                            systemImage: "square.stack.3d.up",
                            description: Text("点击右上角 + 新建工作区。")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section("全部工作区（\(filteredWorkspaces.count)）") {
                        ForEach(directoryRows) { row in
                            workspaceDirectoryRowView(row)
                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .hcListDensity()
            .sensoryFeedback(.impact(weight: .medium), trigger: pinFeedbackTrigger)
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            .navigationTitle("工作区")
            .sheet(item: $settingsWorkspace) { workspace in
                NavigationStack { WorkspaceSettingsView(workspace: workspace).toolbar { Button("关闭") { settingsWorkspace = nil }.frame(minHeight: 44) } }.id(store.systemIdentityGeneration)
            }
            .navigationDestination(for: WorkspaceSessionRoute.self) { route in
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
            .toolbar {
                ToolbarItem {
                    Menu("工作区设置", systemImage: "gearshape") {
                        ForEach(store.workspaces) { workspace in Button(workspace.name) { settingsWorkspace = workspace } }
                    }.frame(minWidth: 44, minHeight: 44).accessibilityLabel("选择工作区设置")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showCreateWorkspace = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("新建工作区")
                }
            }
            .refreshable {
                await store.refreshWorkspaces()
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
                TextField("工作区名称", text: $renameDraft)
                Button("取消", role: .cancel) { workspacePendingRename = nil }
                Button("保存") {
                    if let target = workspacePendingRename {
                        let nextName = renameDraft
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
                Text("将删除此会话及其聊天记录，此操作不可撤销。")
            }
            .sheet(isPresented: $showCreateWorkspace) { WorkspaceCreationSheet() }
        }
    }

    private var directoryActionHandlers: HCDirectoryRowActionHandlers {
        HCDirectoryRowActionHandlers(
            accentColor: palette.accent,
            newSessionSymbol: "plus.bubble",
            onWorkspaceSettings: { workspace in
                settingsWorkspace = workspace
            },
            onTogglePinWorkspace: { workspace in
                pinFeedbackTrigger += 1
                Task { await store.togglePinWorkspace(workspace) }
            },
            onNewSession: { workspace in
                store.newSessionWorkspaceJid = workspace.jid
            },
            onRenameWorkspace: { workspace in
                renameDraft = workspace.name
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
            Button {
                guard !isSearching else { return }
                HCHaptics.light()
                withAnimation(.snappy(duration: 0.22)) {
                    store.toggleWorkspaceExpanded(workspace.jid)
                }
            } label: {
                HStack(spacing: 10) {
                    if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.title3)
                            .frame(width: 28, height: 28)
                    } else {
                        HCBrandMark(size: 24)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(workspace.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            if isProtectedHome {
                                Text("主空间")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(palette.accentSoft))
                            } else if workspace.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .hcSymbolBounce(value: workspace.isPinned)
                            }
                        }
                        Text("\(workspace.agentProfileName ?? "HappyClaw") · \(workspace.executionMode == "container" ? "Container" : "Host")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if hasRunning {
                        Circle()
                            .fill(palette.success)
                            .frame(width: 7, height: 7)
                    }

                    if store.isLoadingSessions && totalSessionCount == 0 {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("\(totalSessionCount)")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(workspace.name)，\(totalSessionCount) 个会话")
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")
            .accessibilityHint(isSearching ? "搜索结果已自动展开" : (isExpanded ? "轻点折叠工作区" : "轻点展开工作区"))
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载会话…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
        case let .emptyPrompt(workspace):
            Button {
                store.newSessionWorkspaceJid = workspace.jid
            } label: {
                Label("新建首个会话", systemImage: "plus.bubble")
                    .foregroundStyle(palette.accent)
            }
            .padding(.leading, 12)
        case let .session(workspace, session):
            sessionRow(workspace: workspace, session: session)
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
        }
    }

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return Button {
            HCHaptics.light()
            navigationPath.append(WorkspaceSessionRoute(workspaceJid: workspace.jid, sessionId: session.id))
            Task {
                await store.selectSession(workspaceJid: workspace.jid, sessionId: session.id, switchToChat: false)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: session.isPinned ? "pin.fill" : "bubble.left")
                    .font(.caption)
                    .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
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
                Spacer()
                if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                    Text(rel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if isStopping {
                    HCStatusBadge("停止中", tone: .warning, showDot: true)
                } else if isRunning {
                    HCStatusBadge("运行中", tone: .success, showDot: true)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
        }
    }
}
