import SwiftUI
#if os(iOS)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct ChatFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var showWorkspacePicker = false
    @State private var isHardwareOrSoftwareKeyboardShown = false
    @FocusState private var isComposerFocused: Bool

    private var isKeyboardActive: Bool {
        isComposerFocused || isHardwareOrSoftwareKeyboardShown
    }

    private var horizontalPadding: CGFloat {
        #if os(iOS)
        return horizontalSizeClass == .regular ? 24 : 14
        #else
        return 24
        #endif
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        if store.activeMessages.isEmpty && !store.activeReducer.isStreaming {
                            emptyConversationHero
                        } else {
                            if store.activeHasMoreMessages {
                                Button {
                                    Task { await store.loadOlderMessages() }
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.isLoadingOlderMessages {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .font(.caption)
                                        }
                                        Text(store.isLoadingOlderMessages ? "正在加载更早消息…" : "加载更早消息")
                                            .font(.caption.weight(.medium))
                                    }
                                    .foregroundStyle(palette.textSecondary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .hcPaperCard(cornerRadius: 16)
                                }
                                .buttonStyle(.plain)
                                .disabled(store.isLoadingOlderMessages)
                            }
                            ForEach(store.activeMessages) { message in
                                ChatMessageRow(message: message)
                                    .id(message.id)
                            }
                            if store.activeReducer.isStreaming {
                                StreamingTurnRow(reducer: store.activeReducer)
                                    .id("streaming-turn")
                            }
                        }

                        if let error = store.chatError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                Text(error)
                                    .font(.caption)
                            }
                            .foregroundStyle(palette.danger)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 12).fill(palette.danger.opacity(0.10)))
                        }
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 12)
                    .padding(.bottom, (!store.activeMessages.isEmpty || store.activeReducer.isStreaming) ? 52 : 16)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .hcSoftScrollEdge()
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .bottom) {
                    if !store.activeMessages.isEmpty || store.activeReducer.isStreaming {
                        HCGlassEffectGroup(spacing: 8) {
                            HStack(alignment: .center, spacing: 8) {
                                if store.activeReducer.isStreaming {
                                    RunStatusBar(reducer: store.activeReducer)
                                        .transition(.move(edge: .bottom).combined(with: .opacity))
                                }

                                Spacer(minLength: 4)

                                Button {
                                    withAnimation(.easeOut(duration: 0.25)) {
                                        if store.activeReducer.isStreaming {
                                            proxy.scrollTo("streaming-turn", anchor: .bottom)
                                        } else if let lastId = store.activeMessages.last?.id {
                                            proxy.scrollTo(lastId, anchor: .bottom)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .frame(width: 34, height: 34)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .hcLiquidGlass(in: Circle(), interactive: true)
                                .accessibilityLabel("滚动到最新消息")
                            }
                            .frame(maxWidth: 860)
                            .padding(.horizontal, horizontalPadding)
                            .padding(.bottom, 8)
                            .frame(maxWidth: .infinity)
                        }
                        .animation(.easeOut(duration: 0.2), value: store.activeReducer.isStreaming)
                    }
                }

                // Composer docked directly in VStack so it tracks UIKit's keyboard safe area
                // frame-by-frame with zero gap or ScrollView safeAreaInset lag on iOS 26.
                HCGlassEffectGroup(spacing: 8) {
                    GlassChatComposer(
                        isComposerFocused: $isComposerFocused,
                        isKeyboardActive: isKeyboardActive
                    )
                    .frame(maxWidth: 860)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 4)
                    .padding(.bottom, isKeyboardActive ? 4 : 6)
                    .frame(maxWidth: .infinity)
                }
                .background(
                    LinearGradient(
                        colors: [
                            palette.canvas.opacity(0.0),
                            palette.canvas.opacity(0.92),
                            palette.canvas,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .bottom)
                )
                .animation(.easeOut(duration: 0.2), value: store.activeFollowUps.count)
            }
            .background(palette.canvas.ignoresSafeArea())
            .onChange(of: store.activeMessages.last?.id) { _, lastId in
                if let lastId {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
            .onChange(of: store.activeReducer.partialText) { _, _ in
                if store.activeReducer.isStreaming {
                    proxy.scrollTo("streaming-turn", anchor: .bottom)
                }
            }
            .onChange(of: store.activeReducer.steps.count) { _, _ in
                if store.activeReducer.isStreaming {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("streaming-turn", anchor: .bottom)
                    }
                }
            }
            .onChange(of: store.activeReducer.combinedThinkingText.count) { _, _ in
                if store.activeReducer.isStreaming {
                    proxy.scrollTo("streaming-turn", anchor: .bottom)
                }
            }
            .onChange(of: isKeyboardActive) { _, active in
                store.isChatKeyboardActive = active
                guard active else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    withAnimation(.easeOut(duration: 0.22)) {
                        if store.activeReducer.isStreaming {
                            proxy.scrollTo("streaming-turn", anchor: .bottom)
                        } else if let lastId = store.activeMessages.last?.id {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }
            .onDisappear {
                store.isChatKeyboardActive = false
            }
        }
        .navigationTitle(store.selectedSession?.name ?? "HappyClaw")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isHardwareOrSoftwareKeyboardShown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isHardwareOrSoftwareKeyboardShown = false
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    showWorkspacePicker = true
                } label: {
                    HStack(spacing: 7) {
                        if let emoji = store.selectedWorkspace?.agentProfileAvatarEmoji, !emoji.isEmpty {
                            Text(emoji)
                                .font(.caption)
                        } else {
                            HCBrandMark(size: 20)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 4) {
                                Text(store.selectedWorkspace?.name ?? "HappyClaw")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textMuted)
                            }
                            Text(store.selectedSession?.name ?? "主对话")
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                        }
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换工作区与会话")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if let pct = store.activeContextUsage?.percentage {
                    Button {
                        store.inspectorPresented.toggle()
                    } label: {
                        Text("\(Int(pct.rounded()))%")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                    .accessibilityLabel("上下文用量 \(Int(pct.rounded()))%")
                }

                Button {
                    if let wsJid = store.selectedWorkspaceJid {
                        Task { await store.createSession(in: wsJid) }
                    }
                } label: {
                    if store.isCreatingSession {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "square.and.pencil")
                    }
                }
                .disabled(store.isCreatingSession || store.selectedWorkspaceJid == nil)
                .accessibilityLabel("新建会话")

                Button {
                    store.inspectorPresented.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .accessibilityLabel("会话检查器")
            }
        }
        .sheet(isPresented: $showWorkspacePicker) {
            QuickWorkspaceSwitcherSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var emptyConversationHero: some View {
        VStack(spacing: 16) {
            HCBrandMark(size: 56)
                .padding(.top, 24)
            Text("你好，我是 HappyClaw")
                .font(.title3.weight(.bold))
                .foregroundStyle(palette.textPrimary)
            Text("在当前工作区发起对话、调用工具、读写记忆或编排定时任务。")
                .font(.subheadline)
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

            VStack(spacing: 8) {
                ForEach(quickPrompts, id: \.self) { prompt in
                    Button {
                        Task { await store.sendCurrentDraft(overrideText: prompt) }
                    } label: {
                        HStack {
                            Text(prompt)
                                .font(.subheadline)
                                .foregroundStyle(palette.textPrimary)
                                .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                        .padding(13)
                        .hcPaperCard(cornerRadius: 14)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 6)
        }
    }

    private var quickPrompts: [String] {
        [
            "总结这个工作区的当前进展和待办事项",
            "检查所有定时自动化任务和 IM 渠道健康状态",
            "帮我检索工作区记忆里的关键架构决策",
        ]
    }
}

private struct QuickWorkspaceSwitcherSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var workspacePendingDelete: WorkspaceGroup?

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.workspaces) { ws in
                    workspaceSection(ws)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("切换工作区与会话")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
                Text("将永久删除该工作区及其下的会话记录，此操作不可撤销。")
            }
        }
    }

    private func workspaceSection(_ ws: WorkspaceGroup) -> some View {
        let isProtectedHome = (ws.isHome == true) || (ws.isMyHome == true)
        let sessions = store.sessionsByWorkspace[ws.jid] ?? []
        return Section {
            ForEach(sessions) { sess in
                switcherSessionRow(workspace: ws, session: sess)
            }
        } header: {
            switcherSectionHeader(workspace: ws, isProtectedHome: isProtectedHome)
        }
    }

    private func switcherSectionHeader(workspace ws: WorkspaceGroup, isProtectedHome: Bool) -> some View {
        HStack(spacing: 6) {
            if let emoji = ws.agentProfileAvatarEmoji, !emoji.isEmpty {
                Text(emoji)
            } else {
                HCBrandMark(size: 16)
            }
            Text(ws.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
            if isProtectedHome {
                HCStatusBadge("主工作区", tone: .neutral)
            }
            Spacer()
            Button {
                Task {
                    let created = await store.createSession(in: ws.jid)
                    if created != nil {
                        dismiss()
                    }
                }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)
            .disabled(store.isCreatingSession)
            .accessibilityLabel("在 \(ws.name) 新建会话")

            if !isProtectedHome {
                Button(role: .destructive) {
                    workspacePendingDelete = ws
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(palette.danger.opacity(0.85))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除工作区 \(ws.name)")
            }
        }
        .textCase(nil)
    }

    private func switcherSessionRow(workspace ws: WorkspaceGroup, session sess: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == ws.jid && store.selectedSessionId == sess.id
        return Button {
            Task {
                await store.selectSession(workspaceJid: ws.jid, sessionId: sess.id)
                dismiss()
            }
        } label: {
            HStack(spacing: 10) {
                Capsule()
                    .fill(isSelected ? palette.accent : Color.clear)
                    .frame(width: 3, height: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(sess.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let preview = sess.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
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
                                isSelected ? palette.accent.opacity(0.45) : palette.border.opacity(0.75),
                                lineWidth: isSelected ? 1.0 : 0.7
                            )
                    )
            )
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14))
    }
}
