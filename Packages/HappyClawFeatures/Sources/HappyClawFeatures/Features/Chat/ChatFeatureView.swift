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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private struct ScrollBottomBucket: Equatable {
        let isWithinReArm: Bool
        let isFarFromBottom: Bool
    }

    @Namespace private var floatingGlassNS
    @State private var todosExpanded = false
    @State private var isNearBottom = true
    @State private var isUserScrolling = false
    @State private var scrollFollowLatch = HCChatScrollPolicy.FollowLatch()
    @State private var isFarFromBottom = false
    @State private var hasUnseenBottomContent = false
    @State private var unseenBottomMessageCount = 0
    @State private var lastSeenTailMessageId: String?
    @State private var scrollActionCount = 0
    @State private var isSearchBarVisible = false
    @State private var inChatSearchQuery = ""
    @State private var cachedSearchMatchIds: [String] = []
    @State private var activeSearchMatchIndex = 0
    @State private var isHardwareOrSoftwareKeyboardShown = false
    @State private var pendingFollowScrollTask: Task<Void, Never>?
    @State private var pendingFollowScrollId: UUID?
    @FocusState private var isComposerFocused: Bool
    @FocusState private var isSearchFieldFocused: Bool

    private func recomputeSearchMatches() -> [String] {
        let q = inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            cachedSearchMatchIds = []
            return []
        }
        let ids = store.activeMessages.compactMap { msg in
            msg.content.lowercased().contains(q) ? msg.id : nil
        }
        cachedSearchMatchIds = ids
        return ids
    }

    private let bottomAnchorID = "chat-bottom-anchor"

    private var isKeyboardActive: Bool {
        isComposerFocused || isHardwareOrSoftwareKeyboardShown
    }

    private var composerHorizontalPadding: CGFloat {
        #if os(iOS)
        return HCComposerLayoutPolicy.composerHorizontalPadding(
            isRegularWidth: horizontalSizeClass == .regular,
            hasVerticalSideToolbar: toolbarVerticalEdge != nil
        )
        #else
        return HCComposerLayoutPolicy.composerHorizontalPadding(
            isRegularWidth: true,
            hasVerticalSideToolbar: false
        )
        #endif
    }

    private var horizontalPadding: CGFloat {
        #if os(iOS)
        if horizontalSizeClass == .regular { return 24 }
        // On iPhone Duo's 5.4" outer display with a vertical side toolbar, tighten side margins slightly.
        return toolbarVerticalEdge != nil ? 10 : 14
        #else
        return 24
        #endif
    }

    private var shouldShowJumpToBottomButton: Bool {
        let hasContent = !store.activeMessages.isEmpty || store.activeReducer.shouldDisplayLiveTurn
        guard hasContent else { return false }
        return isFarFromBottom || !scrollFollowLatch.isFollowing
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if !store.wsConnected && !store.isDemoMode {
                    Button { Task { await store.reconnectChat() } } label: {
                        Label("正在重新连接… 点此立即重连", systemImage: "wifi.exclamationmark")
                            .font(.caption).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.warning)
                }
                if let key = store.activeSessionKey, let wait = store.usageLimitWaits[key], let at = wait.resumeAt {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Label(HCUsageWaitText.message(resumeAt: at, now: context.date), systemImage: "hourglass")
                            .font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.warning.opacity(0.12))
                    }
                }
                if let key = store.activeSessionKey, store.runnerStates[key] == "running", !store.activeReducer.shouldDisplayLiveTurn {
                    HStack(spacing: 10) {
                        Label(store.isActiveSessionStopping ? "正在停止当前会话…" : "智能体正在执行…", systemImage: store.isActiveSessionStopping ? "stop.circle" : "play.circle")
                            .font(.caption)
                            .foregroundStyle(store.isActiveSessionStopping ? palette.warning : palette.textSecondary)
                        Spacer(minLength: 4)
                        Button {
                            HCHaptics.medium()
                            Task { await store.stopActiveSession() }
                        } label: {
                            Label(store.isActiveSessionStopping ? "停止中…" : "中断", systemImage: "stop.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(palette.danger)
                        .controlSize(.small)
                        .disabled(store.isActiveSessionStopping)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                if !store.activeTodos.isEmpty {
                    DisclosureGroup(isExpanded: $todosExpanded) {
                        ForEach(store.activeTodos) { todo in
                            Label(todo.content, systemImage: todo.status == "completed" ? "checkmark.circle.fill" : (todo.status == "in_progress" ? "clock" : "circle"))
                                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } label: {
                        HStack {
                            Text("任务进度 \(store.activeTodos.filter { $0.status == "completed" }.count)/\(store.activeTodos.count)")
                            ProgressView(value: Double(store.activeTodos.filter { $0.status == "completed" }.count), total: Double(store.activeTodos.count)).frame(width: 80)
                        }.font(.caption)
                    }.padding(12)
                }
                if isSearchBarVisible {
                    inChatSearchBar(proxy: proxy)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                ScrollView {
                    LazyVStack(spacing: 16) {
                        if let key = store.activeSessionKey, store.loadingMessageKeys.contains(key), store.activeMessages.isEmpty {
                            ProgressView("正在加载会话消息…").frame(minHeight: 120)
                        } else if store.activeMessages.isEmpty && !store.activeReducer.shouldDisplayLiveTurn {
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
                            if store.activeReducer.shouldDisplayLiveTurn {
                                if !store.wsConnected && !store.isDemoMode && store.activeReducer.isActivelyRunning {
                                    Label("实时输出已中断，重连后将同步", systemImage: "wifi.slash")
                                        .font(.caption).foregroundStyle(palette.warning)
                                }
                                StreamingTurnRow(reducer: store.activeReducer, isStopping: store.isActiveSessionStopping)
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

                        // Stable anchor at the true bottom of the conversation for reliable scrolling & keyboard lift.
                        Color.clear
                            .frame(height: 12)
                            .id(bottomAnchorID)
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 12)
                    // Constant clearance keeps the last message above the floating Jump-to-Bottom overlay
                    // without oscillating ScrollView height on geometry updates.
                    .padding(.bottom, 56)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .hcSoftScrollEdge()
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .onScrollPhaseChange { _, newPhase in
                    switch newPhase {
                    case .interacting, .decelerating:
                        isUserScrolling = true
                    case .idle, .tracking, .animating:
                        isUserScrolling = (newPhase == .tracking)
                    }
                }
                .onScrollGeometryChange(for: ScrollBottomBucket.self) { geo in
                    let maxY = geo.contentSize.height + geo.contentInsets.bottom
                    let visibleBottom = geo.contentOffset.y + geo.containerSize.height
                    let dist = max(0, maxY - visibleBottom)
                    return ScrollBottomBucket(
                        isWithinReArm: dist <= HCChatScrollPolicy.followReArmThreshold,
                        isFarFromBottom: dist > HCChatScrollPolicy.bottomDetectionThreshold
                    )
                } action: { _, bucket in
                    handleScrollBucketChange(bucket)
                }
                .overlay(alignment: .bottom) {
                    // Only float RunStatusBar when the user scrolled away from the live turn at the bottom,
                    // preventing overlap with `StreamingTurnRow`'s own inline status indicator.
                    let showFloatingStatus = store.activeReducer.shouldDisplayLiveTurn && !isNearBottom
                    if showFloatingStatus || shouldShowJumpToBottomButton {
                        HCGlassEffectGroup(spacing: 8) {
                            HStack(alignment: .center, spacing: 8) {
                                if showFloatingStatus {
                                    Button {
                                        HCHaptics.soft()
                                        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
                                        isNearBottom = true
                                        hasUnseenBottomContent = false
                                        scrollActionCount += 1
                                        scrollToBottom(proxy: proxy, animated: true)
                                    } label: {
                                        RunStatusBar(reducer: store.activeReducer, isStopping: store.isActiveSessionStopping)
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.capsule))
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                                }

                                Spacer(minLength: 4)

                                if shouldShowJumpToBottomButton {
                                    Button {
                                        HCHaptics.soft()
                                        scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
                                        isNearBottom = true
                                        hasUnseenBottomContent = false
                                        unseenBottomMessageCount = 0
                                        scrollActionCount += 1
                                        scrollToBottom(proxy: proxy, animated: true)
                                    } label: {
                                        ZStack(alignment: .topTrailing) {
                                            Image(systemName: "arrow.down")
                                                .hcScaledFont(size: 14, weight: .bold)
                                                .foregroundStyle(palette.textPrimary)
                                                .frame(width: 40, height: 40)
                                                .contentShape(Circle())

                                            if unseenBottomMessageCount > 0 {
                                                Text(unseenBottomMessageCount > 99 ? "99+" : "\(unseenBottomMessageCount)")
                                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                                    .foregroundStyle(palette.onAccent)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(palette.accent))
                                                    .offset(x: 4, y: -4)
                                            } else if hasUnseenBottomContent {
                                                Circle()
                                                    .fill(palette.accent)
                                                    .frame(width: 9, height: 9)
                                                    .offset(x: -4, y: 4)
                                            }
                                        }
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .hcLiquidGlass(in: Circle(), interactive: true, tinted: hasUnseenBottomContent || unseenBottomMessageCount > 0)
                                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                                    .accessibilityLabel(unseenBottomMessageCount > 0 ? "有 \(unseenBottomMessageCount) 条新消息，点击回到底部" : "快速回到底部最新消息")
                                }
                            }
                            .frame(maxWidth: 860)
                            .padding(.horizontal, horizontalPadding)
                            .padding(.bottom, 8)
                            .frame(maxWidth: .infinity)
                        }
                        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: showFloatingStatus)
                    }
                }

                // Composer docked directly in VStack so it tracks UIKit's keyboard safe area
                // frame-by-frame with zero nested GlassEffectContainer offscreen pass overhead.
                GlassChatComposer(
                    isComposerFocused: $isComposerFocused,
                    isKeyboardActive: isKeyboardActive
                )
                .frame(maxWidth: HCComposerLayoutPolicy.composerMaxWidth)
                .padding(.horizontal, composerHorizontalPadding)
                .padding(.top, 4)
                .padding(.bottom, isKeyboardActive ? 4 : 6)
                .frame(maxWidth: .infinity)
                .background(palette.canvas.ignoresSafeArea(edges: .bottom))
                .animation(.easeOut(duration: 0.2), value: store.activeFollowUps.count)
            }
            .background(palette.canvas.ignoresSafeArea())
            .sensoryFeedback(.impact(weight: .light), trigger: scrollActionCount)
            .onAppear {
                scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
                isNearBottom = true
                lastSeenTailMessageId = store.activeMessages.last?.id
                if !store.activeMessages.isEmpty {
                    scrollToBottomWithSettle(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.scrollToBottomTrigger) { _, _ in
                scrollFollowLatch = HCChatScrollPolicy.resolveFollow(current: scrollFollowLatch, event: .reset)
                isNearBottom = true
                hasUnseenBottomContent = false
                unseenBottomMessageCount = 0
                lastSeenTailMessageId = store.activeMessages.last?.id
                scrollToBottomWithSettle(proxy: proxy, animated: true)
            }
            .onChange(of: store.activeMessages.last?.id) { _, newTailId in
                guard let newTailId else {
                    lastSeenTailMessageId = nil
                    return
                }
                let appended = HCUnseenMessageCounter.appendedCount(
                    previousTailId: lastSeenTailMessageId,
                    messages: store.activeMessages
                )
                lastSeenTailMessageId = newTailId
                if scrollFollowLatch.isFollowing {
                    scrollToBottomWithSettle(proxy: proxy, animated: true)
                } else if appended > 0 {
                    hasUnseenBottomContent = true
                    unseenBottomMessageCount += appended
                }
            }
            .onChange(of: store.activeSessionKey) { _, _ in
                unseenBottomMessageCount = 0
                hasUnseenBottomContent = false
                lastSeenTailMessageId = store.activeMessages.last?.id
                isSearchBarVisible = false
                inChatSearchQuery = ""
                cachedSearchMatchIds = []
            }
            .onChange(of: store.activeReducer.isStreaming) { _, streaming in
                if streaming && scrollFollowLatch.isFollowing {
                    scrollToBottomWithSettle(proxy: proxy, animated: true)
                }
            }
            .onChange(of: store.activeReducer.partialText) { _, _ in
                guard store.activeReducer.isStreaming else { return }
                if scrollFollowLatch.isFollowing && !isUserScrolling {
                    scheduleAsyncScrollToBottom(proxy: proxy, animated: false)
                } else {
                    hasUnseenBottomContent = true
                }
            }
            .onChange(of: store.activeReducer.steps.count) { _, _ in
                guard store.activeReducer.isStreaming else { return }
                if scrollFollowLatch.isFollowing && !isUserScrolling {
                    scheduleAsyncScrollToBottom(proxy: proxy, animated: false)
                } else {
                    hasUnseenBottomContent = true
                }
            }
            .onChange(of: store.activeReducer.combinedThinkingText.count) { _, _ in
                guard store.activeReducer.isStreaming else { return }
                if scrollFollowLatch.isFollowing && !isUserScrolling {
                    scheduleAsyncScrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: isKeyboardActive) { _, active in
                store.isChatKeyboardActive = active
                guard active && isNearBottom else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    scrollToBottom(proxy: proxy, animated: true)
                }
            }
            .onDisappear {
                pendingFollowScrollTask?.cancel()
                pendingFollowScrollTask = nil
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
                    store.showQuickSwitcher = true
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
                                    .hcScaledFont(size: 9, weight: .semibold)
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
                            .accessibilityLabel(store.wsConnected ? "已连接" : "重连中")
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换工作区与会话")
                .accessibilityValue(store.wsConnected ? "已连接" : "重连中")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if let wsJid = store.selectedWorkspaceJid, let session = store.selectedSession {
                    Button {
                        HCHaptics.selection()
                        Task { await store.togglePinSession(workspaceJid: wsJid, session: session) }
                    } label: {
                        Label(
                            session.isPinned ? "取消置顶当前会话" : "置顶当前会话",
                            systemImage: session.isPinned ? "pin.fill" : "pin"
                        )
                        .foregroundStyle(session.isPinned ? .orange : palette.textPrimary)
                    }
                    .accessibilityLabel(session.isPinned ? "取消置顶当前会话" : "置顶当前会话")
                }

                Button {
                    HCHaptics.light()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        isSearchBarVisible.toggle()
                        if isSearchBarVisible {
                            isSearchFieldFocused = true
                        } else {
                            inChatSearchQuery = ""
                        }
                    }
                } label: {
                    Label("搜索会话消息", systemImage: "magnifyingglass")
                }
                .accessibilityLabel("搜索会话消息")

                Button {
                    if let wsJid = store.selectedWorkspaceJid {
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
                .disabled(store.isCreatingSession || store.selectedWorkspaceJid == nil)
                .accessibilityLabel("新建会话")

                if let usage = store.activeContextUsage, let pct = usage.percentage {
                    HCContextWindowRingView(
                        percentage: pct,
                        usedTokens: usage.usedTokens,
                        contextWindow: usage.contextWindow,
                        onOpenInspector: {
                            HCHaptics.light()
                            store.inspectorPresented.toggle()
                        },
                        onResetContext: {
                            store.contextResetTarget = store.activeSessionKey
                        }
                    )
                } else {
                    Button {
                        HCHaptics.light()
                        store.inspectorPresented.toggle()
                    } label: {
                        Label("会话检查器", systemImage: "sidebar.right")
                    }
                    .accessibilityLabel("会话检查器")
                }
            }
        }
        .task { await store.loadChatSkillsIfNeeded() }
        .sheet(isPresented: Binding(
            get: { store.showQuickSwitcher },
            set: { store.showQuickSwitcher = $0 }
        ), onDismiss: {
            if let jid = store.deferredSessionCreationWorkspaceJid {
                store.deferredSessionCreationWorkspaceJid = nil
                store.newSessionWorkspaceJid = jid
            }
        }) {
            QuickWorkspaceSwitcherSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 440, idealHeight: 560)
        }
    }

    private func inChatSearchBar(proxy: ScrollViewProxy) -> some View {
        let matches = cachedSearchMatchIds
        let total = matches.count
        let clampedIndex = total > 0 ? min(max(activeSearchMatchIndex, 0), total - 1) : 0

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField("在当前会话中搜索消息…", text: $inChatSearchQuery)
                    .font(.subheadline)
                    .textFieldStyle(.plain)
                    .focused($isSearchFieldFocused)
                    .onChange(of: inChatSearchQuery) { _, _ in
                        let updated = recomputeSearchMatches()
                        activeSearchMatchIndex = max(0, updated.count - 1)
                        if let targetId = updated.last {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(targetId, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: store.activeMessages.count) { _, _ in
                        if isSearchBarVisible && !inChatSearchQuery.isEmpty {
                            _ = recomputeSearchMatches()
                        }
                    }
                if !inChatSearchQuery.isEmpty {
                    Button {
                        inChatSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )

            if !inChatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(total > 0 ? "\(clampedIndex + 1)/\(total)" : "0/0")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex - 1 + total) % total
                    activeSearchMatchIndex = next
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(matches[next], anchor: .center)
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("上一条匹配消息")

                Button {
                    guard total > 0 else { return }
                    HCHaptics.selection()
                    let next = (clampedIndex + 1) % total
                    activeSearchMatchIndex = next
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(matches[next], anchor: .center)
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .disabled(total == 0)
                .accessibilityLabel("下一条匹配消息")
            }

            Button("完成") {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                    isSearchBarVisible = false
                    inChatSearchQuery = ""
                    isSearchFieldFocused = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 8)
        .background(palette.canvas)
        .overlay(alignment: .bottom) {
            Divider().overlay(palette.border.opacity(0.5))
        }
    }

    private func handleScrollBucketChange(_ bucket: ScrollBottomBucket) {
        if isFarFromBottom != bucket.isFarFromBottom {
            isFarFromBottom = bucket.isFarFromBottom
        }
        let streaming = store.activeReducer.isStreaming
        let representativeDistance: CGFloat = bucket.isWithinReArm
            ? 0
            : (bucket.isFarFromBottom ? HCChatScrollPolicy.streamingBottomDetectionThreshold + 1 : HCChatScrollPolicy.followReArmThreshold + 1)

        if isUserScrolling {
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .geometryChanged(
                    distanceFromBottom: representativeDistance,
                    isStreaming: streaming,
                    isUserInteracting: true
                )
            )
        } else if bucket.isWithinReArm {
            scrollFollowLatch = HCChatScrollPolicy.resolveFollow(
                current: scrollFollowLatch,
                event: .reset
            )
        }

        let near = scrollFollowLatch.isFollowing
        if isNearBottom != near {
            isNearBottom = near
            if near {
                hasUnseenBottomContent = false
            }
        }
    }

    /// Leading-edge throttled async bottom-pin for live streaming updates: keeps one in-flight
    /// scroll scheduled and avoids animated `scrollTo` fights against `.defaultScrollAnchor(.bottom)`
    /// so the chat viewport never jitters or bounces vertically while streaming.
    private func scheduleAsyncScrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        guard pendingFollowScrollTask == nil else { return }
        let runId = UUID()
        pendingFollowScrollId = runId
        pendingFollowScrollTask = Task { @MainActor in
            defer {
                if pendingFollowScrollId == runId {
                    pendingFollowScrollTask = nil
                    pendingFollowScrollId = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, scrollFollowLatch.isFollowing, !isUserScrolling else { return }
            scrollToBottom(proxy: proxy, animated: animated)
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.20)) {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        }
    }

    /// Single clean scroll without a 70ms hard second yank (eliminates double-jump viewport jitter).
    private func scrollToBottomWithSettle(proxy: ScrollViewProxy, animated: Bool) {
        scrollToBottom(proxy: proxy, animated: animated)
    }

    private var isWideCanvas: Bool {
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    private var emptyConversationHero: some View {
        VStack(spacing: 18) {
            HCBrandMark(size: isWideCanvas ? 64 : 56)
                .padding(.top, isWideCanvas ? 36 : 24)
            Text("你好，我是 HappyClaw")
                .font((isWideCanvas ? Font.title2 : Font.title3).weight(.bold))
                .foregroundStyle(palette.textPrimary)
            Text("在当前工作区发起对话、调用工具、读写记忆或编排定时任务。")
                .font(.subheadline)
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            if store.workspaces.isEmpty {
                HStack {
                    Button("创建工作区") { store.showCreateWorkspace = true }.buttonStyle(.borderedProminent)
                    Button("刷新") { Task { await store.refreshWorkspaces() } }.buttonStyle(.bordered)
                }.frame(minHeight: 44)
            }
            if isWideCanvas {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .frame(maxWidth: 680)
                .padding(.top, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(quickPrompts, id: \.self) { prompt in
                        quickPromptCard(prompt)
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private func quickPromptCard(_ prompt: String) -> some View {
        Button {
            HCHaptics.light()
            Task { await store.sendCurrentDraft(overrideText: prompt) }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Text(prompt)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            .padding(13)
            .frame(maxWidth: .infinity, minHeight: isWideCanvas ? 64 : nil, alignment: .topLeading)
            .hcPaperCard(cornerRadius: palette.cardCornerRadius)
        }
        .buttonStyle(HCTactileButtonStyle(.card))
    }

    private var quickPrompts: [String] {
        [
            "总结这个工作区的当前进展和待办事项",
            "检查所有定时自动化任务和 IM 渠道健康状态",
            "帮我检索工作区记忆里的关键架构决策",
            "审查最近的变更并给出架构与测试改进建议",
        ]
    }
}

private struct QuickWorkspaceSwitcherSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var workspacePendingDelete: WorkspaceGroup?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filteredWorkspaces) { ws in
                    workspaceSection(ws)
                }
            }
            .hcGroupedListStyle()
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            .navigationTitle("切换工作区与会话")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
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
                Text("将永久删除该工作区及其下的会话记录，此操作不可撤销。")
            }
        }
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

    private func workspaceSection(_ ws: WorkspaceGroup) -> some View {
        let isProtectedHome = (ws.isHome == true) || (ws.isMyHome == true)
        let allSessions = matchedSessions(in: ws)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || store.isWorkspaceExpanded(ws.jid)
        let limit = isSearching ? allSessions.count : store.visibleSessionLimit(for: ws.jid)
        let visibleSessions = Array(allSessions.prefix(limit))
        let remaining = max(0, allSessions.count - visibleSessions.count)

        return Section {
            if isExpanded {
                if visibleSessions.isEmpty {
                    Button {
                        store.deferredSessionCreationWorkspaceJid = ws.jid
                        dismiss()
                    } label: {
                        Label("新建首个会话", systemImage: "plus.bubble")
                            .font(.subheadline)
                            .foregroundStyle(palette.accent)
                    }
                } else {
                    ForEach(visibleSessions) { sess in
                        switcherSessionRow(workspace: ws, session: sess)
                    }
                    if remaining > 0 {
                        Button {
                            withAnimation(.snappy) {
                                store.showMoreSessions(in: ws.jid)
                            }
                        } label: {
                            Label("展开更多会话（剩余 \(remaining) 条）", systemImage: "chevron.down.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accent)
                        }
                    } else if !isSearching && allSessions.count > AppStore.initialSessionsPerWorkspace {
                        Button {
                            withAnimation(.snappy) {
                                store.collapseSessionsPage(in: ws.jid)
                            }
                        } label: {
                            Label("收起至前 \(AppStore.initialSessionsPerWorkspace) 条", systemImage: "chevron.up.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            switcherSectionHeader(workspace: ws, isProtectedHome: isProtectedHome, sessionCount: allSessions.count, isExpanded: isExpanded)
        }
    }

    private func matchedSessions(in ws: WorkspaceGroup) -> [SessionInfo] {
        let sessions = store.sessionsByWorkspace[ws.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if ws.name.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private func switcherSectionHeader(workspace ws: WorkspaceGroup, isProtectedHome: Bool, sessionCount: Int, isExpanded: Bool) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    store.toggleWorkspaceExpanded(ws.jid)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let emoji = ws.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                    } else {
                        HCBrandMark(size: 16)
                    }
                    Text(ws.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if ws.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 9, weight: .semibold)
                            .foregroundStyle(.orange)
                    }
                    Text("\(sessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .hcNumericTransition()
                }
            }
            .buttonStyle(.plain)

            Spacer()

            if !isProtectedHome {
                Button {
                    Task { await store.togglePinWorkspace(ws) }
                } label: {
                    Image(systemName: ws.isPinned ? "pin.slash" : "pin")
                        .font(.caption)
                        .foregroundStyle(ws.isPinned ? .orange : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ws.isPinned ? "取消置顶工作区" : "置顶工作区")
            }

            Button {
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)

            if !isProtectedHome {
                Button(role: .destructive) {
                    workspacePendingDelete = ws
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
                .buttonStyle(.plain)
            }
        }
        .textCase(nil)
    }

    private func switcherSessionRow(workspace ws: WorkspaceGroup, session sess: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == ws.jid && store.selectedSessionId == sess.id
        let draft = store.draftText(for: ws.jid, sessionId: sess.id)
        return Button {
            Task {
                await store.selectSession(workspaceJid: ws.jid, sessionId: sess.id, switchToChat: true)
                dismiss()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: sess.isPinned ? "pin.fill" : "bubble.left")
                    .font(.caption)
                    .foregroundStyle(sess.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
                    .hcSymbolReplace()
                    .hcSymbolBounce(value: sess.isPinned)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = sess.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if sess.isRunning {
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
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await store.togglePinSession(workspaceJid: ws.jid, session: sess) }
            } label: {
                Label(
                    sess.isPinned ? "取消置顶" : "置顶",
                    systemImage: sess.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
    }
}
