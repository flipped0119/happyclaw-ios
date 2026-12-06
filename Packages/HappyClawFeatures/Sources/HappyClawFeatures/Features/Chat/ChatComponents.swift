import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Message Row (Bot isFromMe == true -> Assistant Left; User isFromMe == false -> Right Bubble)

struct ChatMessageRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ChatMessage
    @State private var previewTarget: WorkspaceReviewTarget?
    @State private var confirmDelete = false
    @State private var copied = false
    @State private var showSelectableText = false
    @State private var showShareCard = false
    @State private var isUserBubbleExpanded = false

    private var isAssistant: Bool { message.isFromMe }
    private var hasText: Bool { !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var hasTraceAvailable: Bool {
        if let steps = message.steps, !steps.isEmpty { return true }
        return (message.hasTrace == true) && !(message.turnId?.isEmpty ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            messageContent
            if !message.isSystemMessage {
                ForEach(WorkspacePath.references(in: message.content), id: \.self) { path in
                    Button { previewTarget = store.reviewTarget(path: path) } label: {
                        Label(path, systemImage: "doc.text.magnifyingglass").font(.caption).lineLimit(2)
                    }.frame(minHeight: 44).accessibilityLabel("预览文件 \(path)")
                }
            }
        }
            #if os(iOS)
            .hcSwipeLeftToQuote(enabled: hasText) {
                quoteMessageIntoComposer(message.content)
            }
            #endif
            .environment(\.openURL, OpenURLAction { url in
                if let path = WorkspacePath.relative(url.relativeString.removingPercentEncoding ?? url.relativeString) {
                    previewTarget = store.reviewTarget(path: path)
                    return .handled
                }
                return .systemAction
            })
            .sheet(item: $previewTarget) { WorkspaceFilePreview(target: $0) }
            .sheet(isPresented: $showSelectableText) {
                HCSelectableTextSheet(title: "自由选择文本", text: message.content)
            }
            .sheet(isPresented: $showShareCard) {
                HCMessageShareCardSheet(message: message, workspaceName: store.selectedWorkspace?.name ?? "HappyClaw",
                    modelName: store.activeModelSummary.model)
            }
            .confirmationDialog("删除这条消息？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除消息", role: .destructive) { Task { await store.deleteMessage(message) } }
            } message: { Text("将删除聊天记录；已进入运行中的输入不会因此撤回。") }
    }

    private var moreMenu: some View {
        Menu { messageActions } label: {
            Image(systemName: "ellipsis").font(.caption).frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("消息更多操作")
    }
    @ViewBuilder private var messageActions: some View {
        if hasText {
            Button("分享回复", systemImage: "square.and.arrow.up") { showShareCard = true }
            Button("复制全文", systemImage: "doc.on.doc") { copyMessageText(message.content) }
            Button("自由选择文本", systemImage: "selection.pin.in.out") { showSelectableText = true }
            Button("引用并追问", systemImage: "quote.bubble") { quoteMessageIntoComposer(message.content) }
        }
        if store.canDeleteMessage(message) {
            Button("删除消息", systemImage: "trash", role: .destructive) { confirmDelete = true }
                .disabled(store.workflowBusyKeys.contains("deleteMessage"))
        }
    }

    @ViewBuilder private var messageContent: some View {
        if let systemDisplay = message.systemMessagePresentation {
            systemMarkerView(systemDisplay)
        } else if isAssistant {
            // Claude / ChatGPT minimalist prose layout: zero repetitive avatar header bar,
            // generous readable typography, and a quiet subtle micro-action row underneath.
            VStack(alignment: .leading, spacing: 8) {
                if message.isInterruptedPartial && store.interruptedReplyErrors[message.id] == nil {
                    HCStatusBadge("已中断", tone: .warning)
                }
                if let error = store.interruptedReplyErrors[message.id] {
                    VStack(alignment: .leading) {
                        Label("已中断 / 出错：\(error)", systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(palette.danger)
                        Button("重试上一条消息") { Task { await store.retryInterruptedReply(message) } }
                            .frame(minHeight: 44).disabled(store.isSending)
                    }
                }
                if hasTraceAvailable {
                    MessageTurnTraceDisclosure(message: message)
                }

                if let workflows = message.workflowRuns, !workflows.isEmpty {
                    WorkflowSubagentRunsView(runs: workflows)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    MessageAttachmentsView(
                        chatJid: message.chatJid,
                        messageId: message.id,
                        attachments: attachments,
                        alignTrailing: false
                    )
                }

                if hasText {
                    MarkdownProseText(content: message.content, browserURL: store.reviewBrowserURL)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contextMenu { messageActions } preview: {
                            // Opaque, height-capped Telegram-style preview card prevents iOS from lifting
                            // a giant transparent MarkdownProseText over live streaming turns underneath.
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    HCBrandMark(size: 18)
                                    Text(message.senderName.isEmpty ? "HappyClaw" : message.senderName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textSecondary)
                                    Spacer()
                                    Text("\(message.content.count) 字")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.textMuted)
                                }
                                Text(message.content)
                                    .font(palette.proseFont(size: 15))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(10)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(14)
                            .frame(minWidth: 260, idealWidth: 320, maxWidth: 360, alignment: .leading)
                            .background(palette.elevated)
                        }

                    // Subtle Claude/ChatGPT-style quiet action strip under settled assistant replies (36pt tactile hit targets)
                    HStack(spacing: 4) {
                        Button {
                            copyMessageText(message.content)
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                copied = true
                            }
                            let gen = store.loginGeneration
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                guard store.isCurrentGeneration(gen) else { return }
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    copied = false
                                }
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(copied ? palette.success : palette.textMuted)
                                .hcSymbolReplace()
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(copied ? "已复制" : "复制回复")

                        Button {
                            HCHaptics.light()
                            showSelectableText = true
                        } label: {
                            Image(systemName: "text.cursor")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("自由选择文本")

                        Button {
                            HCHaptics.light()
                            showShareCard = true
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("分享为图片卡片")

                        Button {
                            quoteMessageIntoComposer(message.content)
                        } label: {
                            Image(systemName: "arrowshape.turn.up.left")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("引用并追问")

                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.trailing, 8)
        } else {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    moreMenu
                    if let pending = store.pendingOutgoing[message.id] {
                        HStack {
                            if pending.isSending {
                                ProgressView().controlSize(.small)
                                Text("发送中…").font(.caption)
                            } else {
                                Label("发送失败", systemImage: "exclamationmark.circle").foregroundStyle(palette.danger)
                                Button("重试") { Task { await store.retryPendingMessage(message.id) } }
                                    .disabled(store.isSending).frame(minHeight: 44)
                                Button("编辑") { store.editPendingMessage(message.id) }.frame(minHeight: 44)
                            }
                        }
                        if let error = pending.error { Text(error).font(.caption).foregroundStyle(palette.danger) }
                    }
                    if let attachments = message.attachments, !attachments.isEmpty {
                        MessageAttachmentsView(
                            chatJid: message.chatJid,
                            messageId: message.id,
                            attachments: attachments,
                            alignTrailing: true
                        )
                    }
                    if hasText {
                        let foldable = HCUserBubbleFoldPolicy.shouldFold(message.content)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(message.content)
                                .font(.body)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(foldable && !isUserBubbleExpanded ? HCUserBubbleFoldPolicy.foldedLineLimit : nil)

                            if foldable {
                                Button {
                                    HCHaptics.light()
                                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                        isUserBubbleExpanded.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(isUserBubbleExpanded ? "收起" : "展开全部（\(message.content.count) 字）")
                                            .font(.caption.weight(.semibold))
                                        Image(systemName: isUserBubbleExpanded ? "chevron.up" : "chevron.down")
                                            .hcScaledFont(size: 10, weight: .bold)
                                    }
                                    .foregroundStyle(palette.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 15)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(palette.userBubble)
                        )
                        .contextMenu { messageActions }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func systemMarkerView(_ presentation: ChatMessage.SystemMessagePresentation) -> some View {
        switch presentation.style {
        case .divider:
            HStack(spacing: 10) {
                Rectangle()
                    .fill(palette.border.opacity(0.65))
                    .frame(height: 0.7)
                Text(presentation.text)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Rectangle()
                    .fill(palette.border.opacity(0.65))
                    .frame(height: 0.7)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        case .error:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                Text(presentation.text)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.danger.opacity(0.10))
            )
            .accessibilityElement(children: .combine)
        }
    }

    private func copyMessageText(_ text: String) {
        HCClipboard.copy(text)
        HCHaptics.success()
        store.showToast("已复制到剪贴板")
    }

    private func quoteMessageIntoComposer(_ text: String) {
        HCHaptics.selection()
        store.replyingToMessage = message
        store.focusComposerTrigger &+= 1
    }
}

#if os(iOS)
/// Telegram-style horizontal-only swipe-left-to-quote gesture on iOS.
/// Only engages when horizontal leftward motion dominates (`abs(dx) > abs(dy) * 1.5 && dx < 0`)
/// so vertical 120Hz ScrollView panning and iOS edge-back swipes stay completely unaffected.
private struct HCSwipeLeftToQuoteModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let enabled: Bool
    let onQuote: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var isEngaged = false
    @State private var didTriggerHaptic = false

    func body(content: Content) -> some View {
        let progress = HCSwipeToQuotePolicy.progress(for: dragOffset)
        ZStack(alignment: .trailing) {
            if progress > 0.05 {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(didTriggerHaptic ? palette.onAccent : palette.accent)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(didTriggerHaptic ? palette.accent : palette.accentSoft)
                    )
                    .scaleEffect(0.7 + 0.35 * progress)
                    .opacity(min(1.0, progress * 1.3))
                    .padding(.trailing, 8)
            }

            content
                .offset(x: dragOffset)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .local)
                        .onChanged { value in
                            guard enabled else { return }
                            if !isEngaged {
                                guard HCSwipeToQuotePolicy.shouldEngage(translation: value.translation) else {
                                    return
                                }
                                isEngaged = true
                            }
                            let nextOffset = HCSwipeToQuotePolicy.dampedOffset(for: value.translation.width)
                            dragOffset = nextOffset
                            let reached = HCSwipeToQuotePolicy.didReachTrigger(offset: nextOffset)
                            if reached && !didTriggerHaptic {
                                didTriggerHaptic = true
                                HCHaptics.medium()
                            } else if !reached && didTriggerHaptic {
                                didTriggerHaptic = false
                            }
                        }
                        .onEnded { _ in
                            guard isEngaged else { return }
                            let shouldQuote = didTriggerHaptic
                            isEngaged = false
                            didTriggerHaptic = false
                            withAnimation(HCMotion.resolve(.spring(response: 0.28, dampingFraction: 0.78), reduceMotion: reduceMotion)) {
                                dragOffset = 0
                            }
                            if shouldQuote {
                                onQuote()
                            }
                        }
                )
        }
    }
}

private extension View {
    func hcSwipeLeftToQuote(enabled: Bool, onQuote: @escaping () -> Void) -> some View {
        modifier(HCSwipeLeftToQuoteModifier(enabled: enabled, onQuote: onQuote))
    }
}
#endif

/// Compact delegated background tasks strip docked at the bottom of a multi-task session above the composer.
struct DelegatedTasksStripView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = true
    @State private var itemPendingStop: WorkItem?

    var body: some View {
        let items = store.activeSessionDelegations
        let loadError = store.selectedWorkspaceJid.flatMap { store.workItemsErrorByJid[$0] }
        if !items.isEmpty || loadError != nil {
            let openCount = items.filter(\.isOpen).count
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text("后台任务")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        if openCount > 0 {
                            Text("· \(openCount) 个进行中")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(palette.accent)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let loadError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.warning)
                        Text(loadError)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if let wsJid = store.selectedWorkspaceJid {
                            Button("重试") {
                                Task { await store.loadWorkspaceWorkItems(workspaceJid: wsJid, force: true) }
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .buttonStyle(.plain)
                        }
                    }
                }

                if isExpanded && !items.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(items) { item in
                            delegationRow(item)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                    )
            )
            .confirmationDialog(
                "停止后台任务「\(itemPendingStop?.title ?? "")」？",
                isPresented: Binding(
                    get: { itemPendingStop != nil },
                    set: { if !$0 { itemPendingStop = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("停止任务", role: .destructive) {
                    if let target = itemPendingStop {
                        itemPendingStop = nil
                        Task { await store.actOnWorkItem(target, approve: false) }
                    }
                }
                Button("取消", role: .cancel) { itemPendingStop = nil }
            } message: {
                Text("将中止该 Worker 会话的执行并标记任务为已停止。")
            }
        }
    }

    private func delegationRow(_ item: WorkItem) -> some View {
        let tone: HCStatusTone = {
            switch item.stage ?? item.status {
            case "failed": return .danger
            case "blocked", "answer", "approval", "waiting_human": return .warning
            case "ready", "ended", "completed": return .success
            default: return .accent
            }
        }()
        let desc = item.summary ?? item.attention

        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    HCStatusBadge(item.stageLabel, tone: tone)
                }
                if let desc, !desc.isEmpty {
                    Text(desc)
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if let workerSessionId = item.agentId,
               let wsJid = item.workspaceJid ?? store.selectedWorkspaceJid {
                Button("查看") {
                    HCHaptics.light()
                    Task {
                        await store.selectSession(
                            workspaceJid: wsJid,
                            sessionId: workerSessionId,
                            switchToChat: true
                        )
                    }
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.accent)
                .buttonStyle(.plain)
            }

            if item.isOpen {
                Button("停止") {
                    HCHaptics.medium()
                    itemPendingStop = item
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.danger)
                .buttonStyle(.plain)
                .disabled(store.workflowBusyKeys.contains("workItem-" + item.id))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.canvas.opacity(palette.isDark ? 0.65 : 0.85))
        )
    }
}

/// Floating RunStatusBar pill matching Web's live phase + elapsed timer badge above the composer.
struct RunStatusBar: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer
    var isStopping: Bool = false

    private var statusColor: Color {
        if isStopping { return palette.warning }
        if reducer.isInterrupted { return palette.textMuted }
        return palette.accent
    }

    private var labelText: String {
        if isStopping { return "正在停止…" }
        return reducer.phaseLabel
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let referenceDate = reducer.interruptedAt ?? context.date
            let elapsedSeconds: Int = {
                guard let start = reducer.runStartedAt else { return 0 }
                return max(0, Int(referenceDate.timeIntervalSince(start)))
            }()
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(isStopping ? "正在停止" : (reducer.isInterrupted ? "已停止" : "运行中"))
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(formatElapsed(elapsedSeconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .hcLiquidGlass(in: Capsule(), interactive: false)
        }
    }

    private func formatElapsed(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Isolated 1Hz elapsed-time label so `TimelineView` invalidates ONLY this tiny timer text
/// instead of re-evaluating the entire `StreamingTurnRow` and its tool steps every second.
private struct HCElapsedTimerLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date
    var prefix: String? = nil

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
            let sec = max(0, Int(ctx.date.timeIntervalSince(startedAt)))
            let text = prefix.map { p in
                sec > 0 ? "\(p) · \(sec)s" : p
            } ?? String(format: "%d:%02d", sec / 60, sec % 60)
            Text(text)
                .font(prefix != nil ? .caption.weight(.semibold).monospacedDigit() : .caption2.monospacedDigit())
                .foregroundStyle(prefix != nil ? palette.textPrimary : palette.textMuted)
        }
    }
}

/// Pure helper resolving SwiftUI `TextField(..., axis: .vertical)` Return-key behavior on iOS:
/// SwiftUI vertical TextFields insert `"\n"` instead of firing `.onSubmit` even with `.submitLabel(.send)`.
/// Detects a single trailing newline keystroke on non-empty text (while preserving multi-line pastes and
/// mid-text newline edits) so tapping the keyboard's blue Send key actually sends the message.
enum HCComposerReturnPolicy {
    enum MacReturnAction: Equatable, Sendable {
        case ignore
        case insertNewline
        case send
    }

    static func extractSendPayload(oldText: String, newText: String, hasAttachments: Bool) -> String? {
        guard newText.count == oldText.count + 1,
              newText.hasSuffix("\n"),
              newText.dropLast() == oldText[...] else {
            return nil
        }
        let trimmed = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || hasAttachments else { return nil }
        return oldText
    }

    /// Deterministic macOS Return-key decision table:
    /// - Active IME composition (`hasMarkedText`) always yields to AppKit (`.ignore`).
    /// - Shift+Return, Option+Return, or `returnKeySendsMessage == false` explicitly inserts a newline at the caret.
    /// - Plain Return with `returnKeySendsMessage == true` submits when sendable.
    static func macReturnAction(
        returnKeySendsMessage: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        hasMarkedText: Bool,
        canSend: Bool,
        isSending: Bool
    ) -> MacReturnAction {
        if hasMarkedText { return .ignore }
        if shiftPressed || optionPressed || !returnKeySendsMessage {
            return .insertNewline
        }
        guard canSend && !isSending else { return .ignore }
        return .send
    }
}

struct StreamingTurnRow: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer
    var isStopping: Bool = false
    @State private var expandFullThinking = false
    @State private var expandTools = true

    private var isActivelyGenerating: Bool {
        reducer.isActivelyRunning && !isStopping
    }

    private var statusBadgeText: String {
        if isStopping { return "正在停止…" }
        return reducer.phaseLabel
    }

    private var statusBadgeTone: HCStatusTone {
        if isStopping { return .warning }
        if reducer.isInterrupted { return .neutral }
        return .accent
    }

    private var nonThinkingSteps: [StreamingStep] {
        reducer.steps.filter { $0.kind != .thinking }
    }

    private var activeThinkingStep: StreamingStep? {
        reducer.steps.last(where: { $0.kind == .thinking })
    }

    @ViewBuilder
    private var streamingIdentityHeader: some View {
        HStack(spacing: 8) {
            HCLiveAgentOrb(size: 22, isActive: isActivelyGenerating)
            Text("HappyClaw")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var streamingSparkleIcon: some View {
        Image(systemName: reducer.isInterrupted ? "stop.circle" : "sparkles")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isStopping ? palette.warning : (reducer.isInterrupted ? palette.textMuted : palette.accent))
            .hcSymbolPulse(isActive: isActivelyGenerating)
    }

    @ViewBuilder
    private var streamingElapsedTimer: some View {
        if let start = reducer.runStartedAt {
            if let frozenAt = reducer.interruptedAt {
                let sec = max(0, Int(frozenAt.timeIntervalSince(start)))
                Text(String(format: "%d:%02d", sec / 60, sec % 60))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                HCElapsedTimerLabel(startedAt: start)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Adaptively stay on one row for short phase labels ("思考中" / "回复中" / "已停止") and
            // flow the status pill onto a clean second line when a long status message
            // (e.g. background-task progress) would otherwise crush the "HappyClaw" label.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    streamingIdentityHeader
                    HStack(spacing: 5) {
                        streamingSparkleIcon
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted)
                        streamingElapsedTimer
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        streamingIdentityHeader
                        Spacer(minLength: 8)
                        streamingElapsedTimer
                    }
                    HStack(alignment: .top, spacing: 6) {
                        streamingSparkleIcon
                            .padding(.top, 5)
                        HCStatusBadge(statusBadgeText, tone: statusBadgeTone, showDot: !reducer.isInterrupted, maxLines: 2)
                    }
                }
            }

            // Live Thinking Card (stable across deltas and tool calls; never flickers away)
            if reducer.isThinkingActive || !reducer.combinedThinkingText.isEmpty {
                liveThinkingCard
            }

            // Live Tool / Task / Commentary Steps
            if !nonThinkingSteps.isEmpty {
                StepsTraceDisclosure(
                    steps: nonThinkingSteps,
                    title: "执行过程 · \(nonThinkingSteps.count) 步",
                    isExpanded: $expandTools
                )
            }

            if !reducer.partialText.isEmpty {
                MarkdownProseText(content: reducer.partialText, allowSelection: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 12)
    }

    private var liveThinkingCard: some View {
        let thinkingText = reducer.combinedThinkingText
        let isRunning = reducer.isThinkingActive
        let summaryTitle = reducer.latestThinkingTitle

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandFullThinking.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "brain.head.profile")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    if isRunning {
                        let startDate: Date = {
                            if let atMs = activeThinkingStep?.at {
                                return Date(timeIntervalSince1970: atMs / 1000.0)
                            }
                            return reducer.runStartedAt ?? Date()
                        }()
                        HCElapsedTimerLabel(startedAt: startDate, prefix: "思考中")
                    } else if let ms = reducer.totalThinkingDurationMs, ms > 0 {
                        Text("已思考 \(formatDuration(ms))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("思考过程")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                    }

                    if let title = summaryTitle, !expandFullThinking {
                        Text("· \(title)")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if !thinkingText.isEmpty {
                        Text(expandFullThinking ? "收起" : "查看全部")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                    }
                    Image(systemName: expandFullThinking ? "chevron.up" : "chevron.down")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                }
            }
            .buttonStyle(.plain)

            if !thinkingText.isEmpty {
                Text(thinkingText)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineSpacing(3.5)
                    .lineLimit(expandFullThinking ? nil : 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface.opacity(palette.isDark ? 0.9 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isRunning ? palette.accent.opacity(0.45) : palette.border.opacity(0.75),
                            lineWidth: isRunning ? 1.0 : 0.7
                        )
                )
        )
    }

    private func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        }
        let mins = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return "\(mins)m \(rem)s"
    }
}

/// Historical & inline turn trace disclosure on assistant messages.
/// Lazily fetches `GET /api/groups/:jid/turn-traces/:turnId` on first expand when `has_trace == true`.
private struct MessageTurnTraceDisclosure: View {
    @State private var detailStep: StreamingStep?
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ChatMessage
    @State private var isExpanded = false

    private var remoteTrace: TurnTraceData? {
        store.turnTrace(for: message)
    }

    private var isLoading: Bool {
        store.isLoadingTurnTrace(for: message)
    }

    private var didFail: Bool {
        store.didFailTurnTrace(for: message)
    }

    private var resolvedSteps: [StreamingStep] {
        if let trace = remoteTrace {
            let traceSteps = trace.resolvedSteps
            if !traceSteps.isEmpty { return traceSteps }
        }
        return message.steps ?? []
    }

    private var traceSummary: HCToolTraceSummaryPolicy.Summary {
        HCToolTraceSummaryPolicy.summarize(
            steps: resolvedSteps,
            thinkingDurationMs: remoteTrace?.thinkingDurationMs,
            isStreaming: false
        )
    }

    var body: some View {
        let summary = traceSummary
        let isCompactCollapsed = summary.isCompactPill && !isExpanded

        VStack(alignment: .leading, spacing: 8) {
            Button {
                let willExpand = !isExpanded
                withAnimation(HCMotion.resolve(.easeInOut(duration: 0.2), reduceMotion: reduceMotion)) {
                    isExpanded = willExpand
                }
                if willExpand, message.hasTrace == true, remoteTrace == nil {
                    Task { await store.loadTurnTrace(for: message) }
                }
            } label: {
                HStack(spacing: 6) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: summary.isCompactPill ? "wrench.and.screwdriver" : "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .frame(width: 14, height: 14)
                    }
                    Text(isLoading ? "正在加载思考过程…" : summary.label)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    if !isCompactCollapsed {
                        Spacer(minLength: 4)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if isLoading && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取历史推理与工具轨迹…")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                    }
                    .padding(.top, 2)
                } else if didFail && resolvedSteps.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.caption2)
                            .foregroundStyle(palette.warning)
                        Text("思考记录加载失败")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                        Spacer()
                        Button("重试") {
                            Task { await store.loadTurnTrace(for: message, force: true) }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                } else if resolvedSteps.isEmpty {
                    Text("该轮对话未记录可展示的推理步骤")
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 2)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(resolvedSteps) { step in
                            Button { detailStep = step } label: { stepRow(step) }
                                .buttonStyle(HCTactileButtonStyle(.capsule))
                                .accessibilityLabel("查看步骤完整详情")
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .sheet(item: $detailStep) { ToolStepDetail(step: $0) }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                )
        )
    }

    @ViewBuilder
    private func stepRow(_ step: StreamingStep) -> some View {
        let isThinking = step.kind == .thinking
        let stepTitle: String = {
            if isThinking {
                if let ms = step.durationMs, ms > 0 {
                    return "思考过程 · \(formatDuration(ms))"
                }
                return step.title ?? "思考过程"
            }
            if let skill = step.skillName, !skill.isEmpty { return "技能 · \(skill)" }
            return step.title ?? step.toolName ?? (step.kind == .text ? "进展说明" : "工具执行")
        }()
        let stepDetail: String? = isThinking
            ? step.text
            : (step.summary ?? step.text ?? step.resultPreview)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName(for: step))
                .font(.caption2)
                .foregroundStyle(iconColor(for: step))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(stepTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                if let detail = stepDetail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(isThinking ? palette.textSecondary : palette.textMuted)
                        .lineSpacing(isThinking ? 3.0 : 1.5)
                        .lineLimit(isThinking ? nil : 4)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func iconName(for step: StreamingStep) -> String {
        switch step.kind {
        case .thinking: return "brain.head.profile"
        case .tool:
            if step.status == .error { return "exclamationmark.circle.fill" }
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
            if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") || raw.contains("exec") {
                return "terminal.fill"
            }
            if raw.contains("read") || raw.contains("grep") || raw.contains("glob") || raw.contains("search") {
                return "doc.text.magnifyingglass"
            }
            if raw.contains("edit") || raw.contains("write") || raw.contains("patch") {
                return "pencil.and.outline"
            }
            if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") {
                return "globe"
            }
            if raw.contains("agent") || raw.contains("workflow") || raw.contains("task") {
                return "sparkles.rectangle.stack"
            }
            if raw.contains("mcp") {
                return "puzzlepiece.extension.fill"
            }
            return "wrench.and.screwdriver"
        case .task: return "checklist"
        case .text: return "text.bubble"
        }
    }

    private func iconColor(for step: StreamingStep) -> Color {
        if step.status == .error { return palette.danger }
        if step.status == .running { return palette.accent }
        switch step.kind {
        case .thinking: return palette.accent
        case .task: return .purple
        case .text: return palette.textSecondary
        case .tool:
            let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
            if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") { return .orange }
            if raw.contains("edit") || raw.contains("write") { return palette.accent }
            if raw.contains("read") || raw.contains("grep") || raw.contains("glob") { return .blue }
            if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") { return .teal }
            if raw.contains("agent") || raw.contains("workflow") { return .purple }
            if raw.contains("mcp") { return palette.success }
            return palette.textMuted
        }
    }

    private func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let mins = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return "\(mins)m \(rem)s"
    }
}

private struct StepsTraceDisclosure: View {
    @State private var detailStep: StreamingStep?
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let steps: [StreamingStep]
    var title: String? = nil
    @Binding var isExpanded: Bool
    @State private var showAllSteps = false

    private let defaultVisibleTailCount = 5

    private var nonTaskSteps: [StreamingStep] {
        steps.filter { $0.kind != .task }
    }

    private var taskSteps: [StreamingStep] {
        steps.filter { $0.kind == .task }
    }

    private var questionSteps: [StepQuestion] {
        steps.compactMap(\.questions).flatMap { $0 }
    }

    var body: some View {
        let allVisibleCandidates = nonTaskSteps
        let hiddenOlderCount = (!showAllSteps && allVisibleCandidates.count > defaultVisibleTailCount)
            ? (allVisibleCandidates.count - defaultVisibleTailCount)
            : 0
        let displayedSteps = hiddenOlderCount > 0
            ? Array(allVisibleCandidates.suffix(defaultVisibleTailCount))
            : allVisibleCandidates

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    HCHaptics.selection()
                    withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(title ?? "已执行 \(steps.count) 步推理与工具调用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                }
                .buttonStyle(.plain)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        if hiddenOlderCount > 0 {
                            Button {
                                HCHaptics.selection()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllSteps = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.caption2)
                                    Text("展开较早的 \(hiddenOlderCount) 步执行记录")
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundStyle(palette.accent)
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                        } else if showAllSteps && allVisibleCandidates.count > defaultVisibleTailCount {
                            Button {
                                HCHaptics.selection()
                                withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                    showAllSteps = false
                                }
                            } label: {
                                Text("只显示最新 \(defaultVisibleTailCount) 步")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(palette.textMuted)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(displayedSteps) { step in
                            let stepTitle = step.skillName.map { "技能 · \($0)" }
                                ?? step.title
                                ?? step.toolName
                                ?? (step.kind == .thinking ? "思考过程" : "工具执行")
                            let stepDetail = step.summary ?? step.text ?? step.resultPreview
                            HStack(alignment: .top, spacing: 8) {
                                Group {
                                    if step.status == .running {
                                        Image(systemName: "circle.dotted")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.accent)
                                            .symbolEffect(.rotate, isActive: !reduceMotion)
                                    } else {
                                        Image(systemName: step.kind == .thinking ? "brain" : (step.status == .error ? "exclamationmark.circle" : "checkmark.circle"))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(step.status == .error ? palette.danger : palette.textMuted)
                                    }
                                }
                                .frame(width: 14, height: 14, alignment: .center)
                                .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Button { detailStep = step } label: {
                                        Label(stepTitle, systemImage: "arrow.up.right.square")
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.capsule))
                                    .accessibilityLabel("查看步骤完整详情")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    if let detail = stepDetail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(palette.textMuted)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .sheet(item: $detailStep) { ToolStepDetail(step: $0) }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                    )
            )

            // Persona-adapted Subagent / Task progress capsules
            if !taskSteps.isEmpty {
                HCTaskRows(
                    taskSteps.enumerated().map { idx, step in
                        let status: HCTaskItem.Status
                        switch step.status {
                        case .running: status = .running(step: idx + 1)
                        case .done: status = .completed
                        case .error: status = .failed
                        case .unknown: status = .pending(step: idx + 1)
                        }
                        var details: [HCTaskItem.Detail] = []
                        if let preview = step.resultPreview, !preview.isEmpty {
                            details.append(.init(preview, meta: "结果"))
                        }
                        // Never expose opaque internal tool call IDs (e.g. `call_1675908...` / `toolu_...`) in user UI.
                        let visibleFootnote: String? = {
                            guard let raw = step.taskId?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !raw.isEmpty,
                                  !raw.hasPrefix("call_"),
                                  !raw.hasPrefix("toolu_"),
                                  !raw.hasPrefix("srvtoolu_"),
                                  raw.count <= 24 else {
                                return nil
                            }
                            return raw
                        }()
                        return HCTaskItem(
                            id: step.id,
                            title: step.title ?? "子代理任务 #\(idx + 1)",
                            subtitle: step.summary,
                            footnote: visibleFootnote,
                            status: status,
                            details: details
                        )
                    }
                )
            }

            // Persona-adapted Approval / Question card (single/multi-choice + free-text fallback)
            if !questionSteps.isEmpty {
                HCApprovalCard(
                    questions: questionSteps.map { q in
                        HCApprovalQuestion(
                            id: q.id,
                            prompt: q.question,
                            kind: q.multiSelect ? .multiple : .single,
                            choices: q.options.enumerated().map { idx, label in
                                let desc = idx < q.descriptions.count ? q.descriptions[idx] : nil
                                return HCApprovalQuestion.Choice(label, detail: desc?.isEmpty == true ? nil : desc)
                            },
                            eyebrow: "Agent 提问"
                        )
                    }
                ) { answer in
                    await store.sendCurrentDraft(overrideText: answer, mode: .queue)
                }
            }
        }
    }
}

private struct WorkflowSubagentRunsView: View {
    let runs: [WorkflowRunSnapshot]

    var body: some View {
        HCTaskRows(
            runs.enumerated().map { idx, run in
                let status: HCTaskItem.Status
                switch run.status {
                case "running": status = .running(step: idx + 1)
                case "completed": status = .completed
                case "failed", "stopped": status = .failed
                default: status = .pending(step: idx + 1)
                }
                let phases = run.phases.map { phase -> HCTaskItem.Phase in
                    let phaseAgents = run.agents.filter { $0.phaseIndex == phase.index || $0.phaseTitle == phase.title }
                    let derivedState: String
                    if run.status == "completed" {
                        derivedState = "completed"
                    } else if phaseAgents.contains(where: { $0.state == "failed" || $0.state == "error" }) {
                        derivedState = "failed"
                    } else if phaseAgents.contains(where: { $0.state == "running" }) {
                        derivedState = "running"
                    } else if !phaseAgents.isEmpty && phaseAgents.allSatisfy({ $0.state == "completed" || $0.state == "done" }) {
                        derivedState = "completed"
                    } else {
                        derivedState = "pending"
                    }
                    return HCTaskItem.Phase(title: phase.title, detail: phase.detail, state: derivedState)
                }
                let details = run.agents.map { agent -> HCTaskItem.Detail in
                    var metaParts: [String] = [agent.state]
                    if let tools = agent.toolCalls, tools > 0 {
                        metaParts.append("\(tools) 工具")
                    }
                    if let tokens = agent.tokens, tokens > 0 {
                        metaParts.append("\(tokens) tok")
                    }
                    return HCTaskItem.Detail(agent.label, meta: metaParts.joined(separator: " · "))
                }
                let progress: Double? = {
                    if run.status == "completed" { return 1.0 }
                    if !phases.isEmpty {
                        let done = phases.filter { $0.state == "completed" }.count
                        return Double(done) / Double(phases.count)
                    }
                    if !run.agents.isEmpty {
                        let done = run.agents.filter { $0.state == "completed" || $0.state == "done" }.count
                        return Double(done) / Double(run.agents.count)
                    }
                    return nil
                }()
                let badge: String? = run.agentCount.map { "\($0) 子代理" }
                return HCTaskItem(
                    id: run.id,
                    title: run.workflowName ?? "Subagent Workflow",
                    subtitle: run.summary,
                    badge: badge,
                    status: status,
                    progress: progress,
                    phases: phases,
                    details: details
                )
            }
        )
    }
}

struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    let content: String
    var allowSelection: Bool = true

    var browserURL: URL? = nil
    var exportMode = false
    private var blocks: [MarkdownBlock] { MarkdownReader.parse(content) }

    static func parseBlocks(_ content: String) -> [MarkdownBlock] {
        MarkdownReader.parse(content)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineText(text)
                        .font(level == 1 ? .title3.weight(.bold) : (level == 2 ? .headline.weight(.bold) : .subheadline.weight(.semibold)))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.top, level == 1 ? 6 : 4)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        inlineText(text)
                            .font(palette.proseFont(size: 16))
                            .foregroundStyle(palette.textPrimary)
                            .lineSpacing(4.5)
                    }
                    .padding(.leading, 2)
                case .numbered(_, let index, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index).")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                        inlineText(text)
                            .font(palette.proseFont(size: 16))
                            .foregroundStyle(palette.textPrimary)
                            .lineSpacing(4.5)
                    }
                    .padding(.leading, 2)
                case .blockquote(_, let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(palette.accent.opacity(0.75))
                            .frame(width: 3)
                        inlineText(text)
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textSecondary)
                            .lineSpacing(4)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous)
                            .fill(palette.surface.opacity(0.6))
                    )
                case .table(_, let headers, let rows):
                    NativeMarkdownTable(headers: headers, rows: rows, exportMode: exportMode)
                case .codeBlock(_, let language, let code):
                    if exportMode {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(language).font(.caption).foregroundStyle(palette.textMuted)
                            HighlightedCodeText(code: code, language: language).font(palette.codeFont)
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(palette.codeBackground)
                    } else if language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid" {
                        HCMermaidDiagramCard(source: code)
                    } else {
                        MarkdownCodeBlockView(language: language, code: code, deferHighlighting: !allowSelection, browserURL: browserURL)
                    }
                case .task(_, let checked, let text):
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: checked ? "checkmark.square" : "square")
                            .accessibilityLabel(checked ? "已完成" : "未完成")
                        inlineText(text)
                    }
                case .divider:
                    Divider().padding(.vertical, 6)
                case .math(_, let source):
                    if exportMode {
                        Text(HCLaTeXMathFormatter.format(source)).font(.system(size: 16, design: .serif))
                    } else {
                        HCLaTeXBlockView(latex: source)
                    }
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(palette.proseFont(size: 16))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4.5)
                    if !exportMode, MarkdownReader.containsInlineMath(text) {
                        MarkdownBrowserLink(url: browserURL)
                    }
                }
            }
        }
        .modifier(HCConditionalTextSelection(enabled: allowSelection))
    }

    @ViewBuilder
    private func inlineText(_ raw: String) -> some View {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
        } else {
            Text(raw)
        }
    }
}

private struct HCConditionalTextSelection: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// Code block with language header bar, theme code font size, line-wrap toggle support,
/// Diff red/green syntax highlighting (Hermex `MarkdownDiffCodeBlock` parity), and one-tap copy.
private struct MarkdownCodeBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let language: String
    let code: String
    var deferHighlighting: Bool = false
    var browserURL: URL? = nil
    @State private var copied = false
    @State private var cachedHighlighted: AttributedString?
    @State private var cachedHighlightKey: String = ""

    private var isDiffBlock: Bool {
        let lower = language.lowercased()
        return lower == "diff" || lower == "patch"
    }

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Button {
                    HCClipboard.copy(code)
                    HCHaptics.success()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        copied = true
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            copied = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .hcSymbolReplace()
                        Text(copied ? "已复制" : "复制")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(copied ? palette.success : palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HCTactileButtonStyle(.capsule))
                .accessibilityLabel(copied ? "代码已复制" : "复制代码块")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.surface.opacity(0.65))

            Divider()
                .overlay(palette.border.opacity(0.6))

            if language.lowercased() == "mermaid" {
                MarkdownSourceFallback(source: code, title: "Mermaid 源码", browserURL: browserURL).padding(12)
            } else if palette.wrapsCodeLines {
                codeBodyView
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    codeBodyView
                        .padding(12)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    @ViewBuilder
    private var codeBodyView: some View {
        if isDiffBlock {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(code.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                    diffLineRow(line)
                }
            }
            .textSelection(.enabled)
        } else {
            let highlightKey = "\(language)|\(palette.isDark)|\(code.hashValue)|\(code.utf8.count)"
            let displayText: AttributedString = {
                if deferHighlighting { return AttributedString(code) }
                if let cachedHighlighted, cachedHighlightKey == highlightKey {
                    return cachedHighlighted
                }
                return AttributedString(code)
            }()
            Text(displayText)
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .task(id: deferHighlighting ? "streaming" : highlightKey) {
                    guard !deferHighlighting else { return }
                    let rawCode = code
                    let rawLang = language
                    let dark = palette.isDark
                    let spans = await Task.detached(priority: .utility) {
                        HCSyntaxHighlighter.tokenize(rawCode, language: rawLang)
                    }.value
                    guard !Task.isCancelled else { return }
                    cachedHighlightKey = highlightKey
                    cachedHighlighted = HCSyntaxHighlighter.render(code: rawCode, spans: spans, isDark: dark)
                }
        }
    }

    @ViewBuilder
    private func diffLineRow(_ line: String) -> some View {
        let isAdd = line.hasPrefix("+") && !line.hasPrefix("+++")
        let isRemove = line.hasPrefix("-") && !line.hasPrefix("---")
        let isHunk = line.hasPrefix("@@")
        let fg: Color = isAdd
            ? palette.success
            : (isRemove ? palette.danger : (isHunk ? palette.accent : palette.textPrimary))
        let bg: Color = isAdd
            ? palette.success.opacity(palette.isDark ? 0.16 : 0.12)
            : (isRemove ? palette.danger.opacity(palette.isDark ? 0.16 : 0.12) : (isHunk ? palette.accentSoft : .clear))

        Text(line.isEmpty ? " " : line)
            .font(palette.codeFont)
            .foregroundStyle(fg)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(bg))
    }
}

// MARK: - Fused Queued Follow-Ups Panel (1:1 Web `QueuedFollowUpsPanel` Inside Top of Composer)

private struct QueuedFollowUpsPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let items: [QueuedFollowUp]

    @State private var isCollapsed = false
    @State private var expandedIds: Set<String> = []
    @State private var editingId: String?
    @State private var editingDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row: "N 条消息已排队，将合并为下一轮" · "收起/展开"
            HStack(spacing: 8) {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
                    .hcScaledFont(size: 11, weight: .semibold)
                    .foregroundStyle(palette.accent)

                Text("\(items.count) 条消息已排队，将合并为下一轮")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(isCollapsed ? "展开" : "收起")
                            .font(.caption2.weight(.medium))
                        Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                            .hcScaledFont(size: 9, weight: .semibold)
                    }
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, isCollapsed ? 9 : 7)

            if !isCollapsed {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            queuedRow(index: index, item: item)
                        }
                    }
                }
                .frame(maxHeight: 220)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

                Text("所有排队消息将在当前回复结束后合并发送")
                    .hcScaledFont(size: 11)
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 9)
            }
        }
        .background(palette.isDark ? Color.white.opacity(0.035) : palette.surface.opacity(0.55))
        .onChange(of: items.map(\.id)) { _, ids in
            if let editingId, !ids.contains(editingId) {
                self.editingId = nil
                editingDraft = ""
            }
        }
    }

    @ViewBuilder
    private func queuedRow(index: Int, item: QueuedFollowUp) -> some View {
        let isActing = store.actingFollowUpIds.contains(item.id)
        let isPromoting = item.deliveryStatus == "promoting"
        let isEditing = editingId == item.id
        let isExpanded = expandedIds.contains(item.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                // Numbered index badge
                Text("\(index + 1)")
                    .hcScaledFont(size: 11, weight: .bold, design: .monospaced)
                    .foregroundStyle(palette.accent)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle().fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.14))
                    )
                    .padding(.top, 1)

                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("编辑排队消息…", text: $editingDraft, axis: .vertical)
                            .disabled(isActing)
                            .font(.subheadline)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1 ... 5)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.elevated)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(palette.accent.opacity(0.55), lineWidth: 1)
                                    )
                            )

                        HStack(spacing: 8) {
                            Spacer()
                            Button("取消") {
                                editingId = nil
                                editingDraft = ""
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .buttonStyle(.plain)

                            Button {
                                let nextText = editingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !nextText.isEmpty else { return }
                                Task {
                                    let saved = await store.actOnFollowUp(
                                        messageId: item.id,
                                        action: .edit,
                                        content: nextText
                                    )
                                    if saved { editingId = nil; editingDraft = "" }
                                }
                            } label: {
                                Text("保存")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.onAccent)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(palette.accent))
                            }
                            .buttonStyle(.plain)
                            .disabled(editingDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isActing)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        if !item.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    if isExpanded { expandedIds.remove(item.id) } else { expandedIds.insert(item.id) }
                                }
                            } label: {
                                Text(item.content)
                                .font(.subheadline)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(isExpanded ? nil : 2)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.content)
                            .accessibilityHint(isExpanded ? "点按收起排队消息" : "点按展开排队消息")

                        }

                        if let attachments = item.attachments, !attachments.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "photo")
                                    .hcScaledFont(size: 10)
                                Text("\(attachments.count) 张图片")
                                    .font(.caption2)
                            }
                            .foregroundStyle(palette.textMuted)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        // Immediate Steer pill: "↩ 立即发送"
                        Button {
                            Task {
                                _ = await store.actOnFollowUp(messageId: item.id, action: .steer)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                if isActing || isPromoting {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.uturn.left")
                                        .hcScaledFont(size: 10, weight: .semibold)
                                }
                                Text(isPromoting ? "发送中" : "引导运行")
                                    .hcScaledFont(size: 11, weight: .semibold)
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(palette.accent.opacity(palette.isDark ? 0.18 : 0.12))
                                    .overlay(
                                        Capsule().strokeBorder(palette.accent.opacity(0.35), lineWidth: 0.7)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isActing || isPromoting)
                        .fixedSize(horizontal: true, vertical: false)

                        // Overflow actions menu ("···"): 上移 / 下移 / 编辑 / 删除
                        Menu {
                            Button("引导当前运行（steer）：把追问交给当前任务") {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .steer) }
                            }
                            .disabled(isActing || isPromoting)
                            if store.canInterruptActiveWorkspaceRun {
                                Button("中断后执行：停止当前任务再执行追问") {
                                    Task { _ = await store.actOnFollowUp(messageId: item.id, action: .interruptAndRun) }
                                }
                                .disabled(isActing || isPromoting)
                            }
                            Divider()
                            Button {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .moveUp) }
                            } label: {
                                Label("上移", systemImage: "arrow.up")
                            }
                            .disabled(index == 0 || isActing || isPromoting)

                            Button {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .moveDown) }
                            } label: {
                                Label("下移", systemImage: "arrow.down")
                            }
                            .disabled(index >= items.count - 1 || isActing || isPromoting)

                            Button {
                                editingDraft = item.content
                                editingId = item.id
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .disabled(isActing || isPromoting)

                            Divider()

                            Button(role: .destructive) {
                                Task { _ = await store.actOnFollowUp(messageId: item.id, action: .cancel) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .disabled(isActing || isPromoting)
                        } label: {
                            Image(systemName: "ellipsis")
                                .hcScaledFont(size: 12, weight: .semibold)
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 44, height: 44)
                                .background(
                                    Circle().fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                )
                        }
                        .disabled(isActing || isPromoting)
                        .accessibilityLabel("排队消息操作")
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.06) : palette.elevated.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.65)
                )
        )
    }
}

// MARK: - Floating Liquid Glass Composer Dock

struct GlassChatComposer: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    var isComposerFocused: FocusState<Bool>.Binding
    var isKeyboardActive: Bool

    @Namespace private var composerActionNS
    @State private var autocompleteSelection = 0
    @State private var showModelPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    @State private var sendTapCount = 0
    private var voiceDictation: ComposerVoiceDictation { store.voiceDictation }
    #if os(iOS)
    @State private var showCameraPicker = false
    #endif

    private var activeModelLabel: String {
        if let selection = store.activeModelSelection {
            return selection.triggerLabel
        }
        let raw = store.activeModelSummary.model
        if raw.isEmpty { return "自动模型" }
        if let match = store.activeModelOptions.first(where: { $0.model == raw }) {
            return match.displayName
        }
        return raw.components(separatedBy: "/").last ?? raw
    }

    private var remainingImageSlots: Int {
        max(1, 10 - store.composerAttachments.count)
    }

    private func moveCompletion(_ offset: Int) -> KeyPress.Result {
        let options = ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store)
        guard !options.isEmpty else { return .ignored }
        autocompleteSelection = HCKeyboardSelection.move(autocompleteSelection, by: offset, count: options.count)
        HCHaptics.selection()
        return .handled
    }
    private func applyCompletion() -> Bool {
        guard let trigger = ComposerAutocompleteTrigger.detect(in: store.composerText) else { return false }
        let options = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store)
        guard options.indices.contains(autocompleteSelection) else { return false }
        let range: Range<String.Index>
        switch trigger { case let .slash(_, r), let .file(_, r): range = r }
        HCHaptics.light()
        store.composerText.replaceSubrange(range, with: options[autocompleteSelection].replacement)
        return true
    }

    var body: some View {
        @Bindable var bindableStore = store
        let streaming = store.isActiveSessionRunning
        let stopping = store.isActiveSessionStopping
        let queuedItems = store.activeFollowUps
        let hasText = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !store.composerAttachments.isEmpty
        let canSend = hasText || hasAttachments

        let autocompleteTrigger = ComposerAutocompleteTrigger.detect(in: store.composerText)

        VStack(spacing: isKeyboardActive ? 0 : 6) {
            if let error = voiceDictation.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(palette.danger)
            }
            if let replying = store.replyingToMessage {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette.accent)
                        .frame(width: 3, height: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(replying.isFromMe ? "引用助手回复" : "引用我的消息")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                        Text(replying.content.replacingOccurrences(of: "\n", with: " "))
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        HCHaptics.light()
                        store.replyingToMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消引用")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                        )
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if voiceDictation.state != .idle {
                HStack(spacing: 10) {
                    if voiceDictation.isRecording {
                        HCLiveAudioWaveform(level: voiceDictation.audioLevel, color: palette.danger)
                        Text("正在录音 · \(voiceDictation.elapsedSeconds)s")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.danger)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                        Text(voiceDictation.state == .requestingPermission ? "正在准备录音…" : "正在转写…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }

                    if !voiceDictation.activeEngineBadge.isEmpty {
                        Text(voiceDictation.activeEngineBadge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.surface))
                    }

                    Spacer()

                    Button("取消") {
                        HCHaptics.light()
                        voiceDictation.cancel()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(palette.elevated)
                        .overlay(
                            Capsule().strokeBorder(
                                (voiceDictation.isRecording ? palette.danger : palette.accent).opacity(0.35),
                                lineWidth: 0.8
                            )
                        )
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let autocompleteTrigger {
                ComposerAutocompleteOverlay(trigger: autocompleteTrigger, selection: autocompleteSelection) { replacement, range in
                    var updated = store.composerText
                    if range.lowerBound >= updated.startIndex && range.upperBound <= updated.endIndex {
                        updated.replaceSubrange(range, with: replacement)
                        store.composerText = updated
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 0) {
                if !queuedItems.isEmpty {
                    QueuedFollowUpsPanel(items: queuedItems)
                    Divider()
                        .overlay(palette.border.opacity(0.45))
                }

                VStack(alignment: .leading, spacing: 8) {
                    ComposerAttachmentPreviewStrip(
                        attachments: store.composerAttachments,
                        onRemove: { id in
                            withAnimation(.easeInOut(duration: 0.18)) {
                                store.removeComposerAttachment(id: id)
                            }
                        }
                    )

                    TextField(
                        streaming ? "输入追问，将加入排队或插队引导…" : "发消息，/ 命令，@ 引用文件",
                        text: $bindableStore.composerText,
                        axis: .vertical
                    )
                    .focused(isComposerFocused)
                    .lineLimit(1 ... 5)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .submitLabel(store.appearance.returnKeySendsMessage ? .send : .return)
                    .onKeyPress(.downArrow) { moveCompletion(1) }
                    .onKeyPress(.upArrow) { moveCompletion(-1) }
                    .onChange(of: store.composerText) { _, _ in autocompleteSelection = 0 }
                    .onSubmit {
                        if applyCompletion() { return }
                        guard store.appearance.returnKeySendsMessage, canSend && !store.isSending else { return }
                        sendTapCount += 1
                        Task { await store.sendCurrentDraft() }
                    }
                    #if os(iOS)
                    .onChange(of: store.composerText) { oldVal, newVal in
                        // Respect the user's configurable "Return / Send key sends message" preference.
                        // On iOS, vertical TextField turns the keyboard Send button into a trailing "\n"
                        // instead of invoking `.onSubmit`. Intercept a single trailing newline keystroke
                        // (without disturbing multi-line pastes or mid-text edits) when enabled.
                        guard store.appearance.returnKeySendsMessage,
                              !store.isSending,
                              let payload = HCComposerReturnPolicy.extractSendPayload(
                                oldText: oldVal,
                                newText: newVal,
                                hasAttachments: hasAttachments
                              ) else {
                            return
                        }
                        store.composerText = payload
                        sendTapCount += 1
                        Task { await store.sendCurrentDraft() }
                    }
                    #elseif os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.command) {
                            Task { await store.sendCurrentDraft(mode: press.modifiers.contains(.shift) ? .steer : nil) }
                            return .handled
                        }
                        if applyCompletion() { return .handled }
                        let hasMarkedText = (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
                        let action = HCComposerReturnPolicy.macReturnAction(
                            returnKeySendsMessage: store.appearance.returnKeySendsMessage,
                            shiftPressed: press.modifiers.contains(.shift),
                            optionPressed: press.modifiers.contains(.option),
                            hasMarkedText: hasMarkedText,
                            canSend: canSend,
                            isSending: store.isSending
                        )
                        switch action {
                        case .ignore:
                            return .ignored
                        case .insertNewline:
                            if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                                textView.insertNewlineIgnoringFieldEditor(nil)
                            } else {
                                store.composerText.append("\n")
                            }
                            return .handled
                        case .send:
                            sendTapCount += 1
                            Task { await store.sendCurrentDraft() }
                            return .handled
                        }
                    }
                    #endif
                    .padding(.horizontal, 16)
                    .padding(.top, hasAttachments ? 4 : (queuedItems.isEmpty ? 13 : 10))

                    HStack(spacing: 8) {
                        // Claude / ChatGPT minimalist `+` attachment & workspace files menu on the leading edge
                        Menu {
                            if store.selectedWorkspace != nil {
                                Button {
                                    HCHaptics.light()
                                    isComposerFocused.wrappedValue = false
                                    store.showWorkspaceFilesSheet = true
                                } label: {
                                    Label("浏览工作区文件与目录", systemImage: "folder")
                                }
                            }

                            Button {
                                showFileImporter = true
                            } label: {
                                Label("上传文件到工作区并引用", systemImage: "doc.badge.plus")
                            }

                            Divider()

                            Button {
                                showPhotoPicker = true
                            } label: {
                                Label("从相册选择图片", systemImage: "photo.on.rectangle.angled")
                            }
                            .disabled(store.composerAttachments.count >= 10)

                            #if os(iOS)
                            if CameraImagePickerSheet.isCameraAvailable {
                                Button {
                                    showCameraPicker = true
                                } label: {
                                    Label("拍照添加图片", systemImage: "camera")
                                }
                                .disabled(store.composerAttachments.count >= 10)
                            }

                            if UIPasteboard.general.hasImages {
                                Button {
                                    if let img = UIPasteboard.general.image,
                                       let data = img.jpegData(compressionQuality: 0.85),
                                       let attachment = ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "clipboard.jpg") {
                                        withAnimation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion)) {
                                            store.addComposerAttachment(attachment)
                                        }
                                        store.showToast("已粘贴剪贴板图片")
                                    }
                                } label: {
                                    Label("粘贴剪贴板图片", systemImage: "doc.on.clipboard")
                                }
                                .disabled(store.composerAttachments.count >= 10)
                            }
                            #endif

                            #if os(macOS)
                            Button {
                                pasteImageFromMacPasteboard()
                            } label: {
                                Label("粘贴剪贴板截图/图片", systemImage: "doc.on.clipboard")
                            }
                            .disabled(store.composerAttachments.count >= 10)
                            #endif
                        } label: {
                            Group {
                                if store.isUploadingFile {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "plus")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                            .background(
                                Circle()
                                    .fill(palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                            )
                        }
                        .hcGlassMorphID("composer-plus", in: composerActionNS)
                        .accessibilityLabel("添加文件、图片或浏览工作目录")

                        // Quiet Claude/ChatGPT borderless model selector
                        Button {
                            HCHaptics.light()
                            isComposerFocused.wrappedValue = false
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(activeModelLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.down")
                                    .hcScaledFont(size: 9, weight: .semibold)
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(1)
                        .accessibilityLabel("选择模型：\(activeModelLabel)")

                        if let selection = store.activeModelSelection, !selection.effortSwitchTargets.isEmpty {
                            effortSelectorControl(selection: selection)
                        }

                        Spacer(minLength: 4)

                        HCGlassEffectGroup(spacing: 6) {
                            HStack(spacing: 6) {
                                // Show follow-up mode toggle only while streaming or when steer mode is active
                                if streaming || store.composerFollowUpMode == .steer {
                                    Menu {
                                        Button {
                                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                                store.composerFollowUpMode = .queue
                                            }
                                        } label: {
                                            Label(
                                                store.composerFollowUpMode == .queue ? "排队发送（当前）" : "排队发送",
                                                systemImage: store.composerFollowUpMode == .queue ? "checkmark" : "text.line.last.and.arrowtriangle.forward"
                                            )
                                        }

                                        Button {
                                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                                store.composerFollowUpMode = .steer
                                            }
                                        } label: {
                                            Label(
                                                store.composerFollowUpMode == .steer ? "插队引导（当前）" : "插队引导",
                                                systemImage: store.composerFollowUpMode == .steer ? "checkmark" : "bolt.fill"
                                            )
                                        }
                                    } label: {
                                        let isSteer = store.composerFollowUpMode == .steer
                                        Image(systemName: isSteer ? "bolt.fill" : "text.line.last.and.arrowtriangle.forward")
                                            .font(.system(size: 12, weight: .semibold))
                                            .hcSymbolReplace()
                                            .foregroundStyle(isSteer ? palette.accent : palette.textSecondary)
                                            .frame(width: 30, height: 30)
                                            .contentShape(Circle())
                                            .background(
                                                Circle().fill(isSteer ? palette.accentSoft : Color.clear)
                                            )
                                    }
                                    .sensoryFeedback(.selection, trigger: store.composerFollowUpMode)
                                    .accessibilityLabel(store.composerFollowUpMode == .steer ? "发送模式：插队引导" : "发送模式：排队发送")
                                }

                                if !canSend && !streaming || voiceDictation.state != .idle {
                                    Button {
                                        HCHaptics.medium()
                                        voiceDictation.toggle(store: store, currentText: store.composerText) { nextText in
                                            store.composerText = nextText
                                        }
                                    } label: {
                                        Group {
                                            if voiceDictation.isTranscribing {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.accent)
                                            } else {
                                                Image(systemName: voiceDictation.isRecording ? "stop.fill" : "mic")
                                                    .font(.system(size: voiceDictation.isRecording ? 11 : 15, weight: .medium))
                                                    .foregroundStyle(voiceDictation.isRecording ? .white : palette.textSecondary)
                                                    .hcSymbolPulse(isActive: voiceDictation.isRecording)
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(voiceDictation.isRecording ? palette.danger : Color.clear)
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .contextMenu {
                                        Section("切换语音识别引擎") {
                                            ForEach(HCVoiceEngine.allCases) { engine in
                                                Button {
                                                    HCHaptics.selection()
                                                    store.voicePreferences.engine = engine
                                                    store.showToast("已切换语音引擎：\(engine.displayName)")
                                                } label: {
                                                    if store.voicePreferences.engine == engine {
                                                        Label(engine.displayName, systemImage: "checkmark")
                                                    } else {
                                                        Label(engine.displayName, systemImage: engine.systemImage)
                                                    }
                                                }
                                            }
                                        }
                                        Divider()
                                        Button {
                                            store.openPlatformDestination(.voiceInput)
                                        } label: {
                                            Label("语音设置与离线模型下载…", systemImage: "slider.horizontal.3")
                                        }
                                    }
                                    .hcGlassMorphID("composer-mic", in: composerActionNS)
                                    .accessibilityLabel(voiceDictation.isRecording ? "停止并转写语音" : (voiceDictation.state != .idle ? "取消语音输入" : "语音输入（长按切换引擎）"))
                                }

                                // Primary Action Buttons:
                                // Always allow sending when user has typed text or attached images, even while streaming.
                                if streaming || stopping {
                                    Button {
                                        HCHaptics.medium()
                                        Task { await store.stopActiveSession() }
                                    } label: {
                                        Group {
                                            if stopping {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .tint(.white)
                                            } else {
                                                Image(systemName: "stop.fill")
                                                    .hcScaledFont(size: 11, weight: .bold)
                                                    .foregroundStyle(palette.isDark ? Color.black : Color.white)
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(Circle().fill(stopping ? palette.warning : palette.textPrimary))
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .disabled(stopping)
                                    .hcGlassMorphID("composer-stop", in: composerActionNS)
                                    .transition(.scale(scale: 0.78).combined(with: .opacity))
                                    .accessibilityLabel(stopping ? "正在停止生成" : "停止生成")
                                }

                                if !(streaming || stopping) || canSend {
                                    Button {
                                        HCHaptics.medium()
                                        sendTapCount += 1
                                        Task { await store.sendCurrentDraft() }
                                    } label: {
                                        Group {
                                            if store.isSending {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.onAccent)
                                            } else {
                                                Image(systemName: "arrow.up")
                                                    .hcScaledFont(size: 14, weight: .bold)
                                                    .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                                                    .hcSymbolReplace()
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(canSend ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .disabled(!canSend || store.isSending)
                                    #if os(macOS)
                                    .keyboardShortcut(.return, modifiers: .command)
                                    .help("发送消息（⌘↩）")
                                    #endif
                                    .hcGlassMorphID("composer-send", in: composerActionNS)
                                    .transition(.scale(scale: 0.82).combined(with: .opacity))
                                    .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.75), trigger: sendTapCount)
                                    .accessibilityLabel(streaming ? "发送追问消息" : "发送消息")
                                }
                            }
                            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: streaming)
                            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: canSend)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 11)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            // Keep container non-interactive so typing inside TextField never triggers Liquid Glass press-bounce distortion.
            .hcConcentricLiquidGlass(radius: .composer, interactive: false)
            #if os(macOS)
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                handleMacImageDrop(providers)
            }
            #endif
            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.composerAttachments.count)
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
                .presentationBackground(.ultraThinMaterial)
                .hcAdaptiveSheetFrame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 620)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
        .onChange(of: voiceDictation.errorMessage) { _, err in
            if let err, !err.isEmpty {
                store.showToast(err)
            }
        }
        .onDisappear {
            voiceDictation.cancel()
        }
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            let generation = store.loginGeneration
            let targetSessionKey = store.activeSessionKey
            selectedPhotoItems = []
            Task {
                for item in picked {
                    if let rawData = try? await item.loadTransferable(type: Data.self),
                       let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData) {
                        store.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                    }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCameraPicker) {
            let generation = store.loginGeneration
            let targetSessionKey = store.activeSessionKey
            CameraImagePickerSheet { rawData in
                if let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData, fileName: "camera.jpg") {
                    store.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                let generation = store.loginGeneration
                let targetSessionKey = store.activeSessionKey
                Task { @MainActor in
                    guard store.isCurrentGeneration(generation), store.activeSessionKey == targetSessionKey else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        await store.uploadFileToActiveWorkspace(
                            fileName: url.lastPathComponent,
                            data: data,
                            mimeType: mimeType,
                            insertReference: true
                        )
                    } catch {
                        store.chatError = "读取文件失败：\(error.localizedDescription)"
                    }
                }
            case let .failure(error):
                let message = error.localizedDescription
                let generation = store.loginGeneration
                Task { @MainActor in
                    guard store.isCurrentGeneration(generation) else { return }
                    store.chatError = "选择文件失败：\(message)"
                }
            }
        }
    }

    @ViewBuilder
    private func effortSelectorControl(selection: SessionModelSelectionState) -> some View {
        let targets = selection.effortSwitchTargets
        let currentEffort = targets.first(where: \.isCurrent)?.effort
            ?? selection.effectiveEffort
            ?? targets.first?.effort
            ?? "medium"

        if targets.count > 1 {
            Menu {
                Section("推理思考强度") {
                    ForEach(targets) { target in
                        Button {
                            HCHaptics.selection()
                            Task {
                                await store.applyEffortTarget(target, in: selection)
                            }
                        } label: {
                            if target.isCurrent {
                                Label(ModelEffortLabels.display(for: target.effort), systemImage: "checkmark")
                            } else {
                                Text(ModelEffortLabels.display(for: target.effort))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Text(ModelEffortLabels.display(for: currentEffort))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.accent.opacity(0.75))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.13))
                        .overlay(
                            Capsule().strokeBorder(palette.accent.opacity(0.32), lineWidth: 0.75)
                        )
                )
                .contentShape(Capsule())
            }
            .accessibilityLabel("切换思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        } else {
            HStack(spacing: 3) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                Text(ModelEffortLabels.display(for: currentEffort))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(palette.surface.opacity(0.85))
                    .overlay(
                        Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.65)
                    )
            )
            .accessibilityLabel("当前模型固定思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        }
    }

    #if os(macOS)
    private func pasteImageFromMacPasteboard() {
        let pb = NSPasteboard.general
        let rawData: Data? = pb.data(forType: .png)
            ?? pb.data(forType: .tiff)
            ?? (pb.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage)?.tiffRepresentation
        guard let rawData,
              let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData, fileName: "clipboard.png") else {
            store.showToast("剪贴板中没有可用图片")
            return
        }
        withAnimation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion)) {
            store.addComposerAttachment(attachment)
        }
        store.showToast("已粘贴剪贴板图片")
    }

    private func handleMacImageDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    let fileData = try? Data(contentsOf: url)
                    let fileName = url.lastPathComponent
                    Task { @MainActor in
                        guard let fileData,
                              let attachment = ChatImageCodec.makeOutgoingAttachment(from: fileData, fileName: fileName) else { return }
                        store.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片 \(fileName)")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard let attachment = ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "dropped.png") else { return }
                        store.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片")
                    }
                }
            }
        }
        return accepted
    }
    #endif
}

// MARK: - Native Adaptive Session Inspector (Trailing Column on iPhone Duo Unfolded / Sheet on Compact)

struct SessionInspectorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var previewTarget: WorkspaceReviewTarget?
    @State private var deleteTarget: WorkspaceReviewTarget?
    @State private var showDeleteFile = false
    @State private var showNewDirectory = false
    @State private var newDirectoryName = ""
    @State private var directoryTarget: WorkspaceReviewTarget?
    @State private var showModelPicker = false
    @State private var showFileImporter = false
    @State private var fileSearchText = ""

    private var showsDismissButton: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var currentSubpath: String {
        guard let wsJid = store.selectedWorkspaceJid else { return "" }
        return store.currentFilesSubpath(for: wsJid)
    }

    private var filteredFiles: [WorkspaceFileEntry] {
        let q = fileSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.activeFiles }
        return store.activeFiles.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                        TextField("筛选当前目录文件", text: $fileSearchText)
                            .font(.subheadline)
                            .textFieldStyle(.plain)
                        if !fileSearchText.isEmpty {
                            Button {
                                fileSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section("上下文窗口") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("当前占用")
                                .font(.subheadline)
                            Spacer()
                            Text(usagePercentText)
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.accent)
                        }
                        ProgressView(value: min(1.0, max(0.0, (store.activeContextUsage?.percentage ?? 0) / 100.0)))
                            .tint(palette.accent)
                        HStack {
                            Text("已用 \((store.activeContextUsage?.usedTokens ?? 0).formatted())")
                            Spacer()
                            Text("上限 \((store.activeContextUsage?.contextWindow ?? 200_000).formatted())")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("模型与推理强度") {
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.activeModelSelection?.triggerLabel ?? store.activeModelSummary.model)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text(
                                    store.activeModelSelection?.isCustomSelection == true
                                        ? (store.activeModelSelection?.activeConnection?.name ?? store.activeModelSummary.connectionName ?? "自定义连接")
                                        : (store.activeModelSelection?.defaultDescription ?? "跟随工作区默认模型")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            }
                            Spacer()
                            Text("切换")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if let selection = store.activeModelSelection, !selection.availableEfforts.isEmpty {
                        Picker("推理强度", selection: inspectorEffortBinding(for: selection)) {
                            ForEach(selection.availableEfforts, id: \.self) { effort in
                                Text(ModelEffortLabels.display(for: effort)).tag(effort)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    if !currentSubpath.isEmpty {
                        Button {
                            let parent = (currentSubpath as NSString).deletingLastPathComponent
                            let target = (parent == "." || parent == "/") ? "" : parent
                            Task { await store.browseWorkspaceFiles(subpath: target) }
                        } label: {
                            Label("返回上级（/\(currentSubpath)）", systemImage: "arrow.turn.up.left")
                                .font(.subheadline)
                                .foregroundStyle(palette.accent)
                        }
                    }

                    if store.isLoadingFiles {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取工作区文件…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if filteredFiles.isEmpty {
                        Text(fileSearchText.isEmpty ? "当前目录暂无文件" : "没有匹配「\(fileSearchText)」的文件")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredFiles) { file in
                            fileRow(file)
                        }
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label(
                            store.isUploadingFile ? "正在上传文件…" : "上传文件到当前目录",
                            systemImage: "doc.badge.plus"
                        )
                    }
                    .disabled(store.isUploadingFile)
                } header: {
                    HStack {
                        Text("工作区文件（\(filteredFiles.count)）")
                        Spacer()
                        Button {
                            Task { await store.browseWorkspaceFiles(subpath: currentSubpath) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("刷新文件列表")
                    }
                    .textCase(nil)
                }

                Section("阅读与审阅") {
                    if let target = store.reviewTarget() {
                        NavigationLink { GitChangesView(target: target) } label: {
                            Label("变更", systemImage: "point.3.connected.trianglepath.dotted").frame(minHeight: 44)
                        }
                    }
                    Button("新建目录", systemImage: "folder.badge.plus") {
                        directoryTarget = store.reviewTarget(path: currentSubpath)
                        newDirectoryName = ""; showNewDirectory = true
                    }.frame(minHeight: 44).disabled(store.isDemoMode)
                    if store.isDemoMode { Text("演示文件只读，支持预览与文本下载分享").font(.caption).foregroundStyle(.secondary) }
                    if let directoryTarget, let error = store.domainErrors[directoryTarget.id] { Text(error).foregroundStyle(.red) }
                    if let deleteTarget, let error = store.domainErrors[deleteTarget.id] { Text(error).foregroundStyle(.red) }
                    if let error = store.chatError { Text(error).foregroundStyle(.red) }
                }

                Section("会话维护与导出") {
                    if !store.activeMessages.isEmpty {
                        ShareLink(
                            item: HCConversationMarkdownExport(
                                title: store.selectedSession?.name ?? "HappyClaw 对话",
                                workspaceName: store.selectedWorkspace?.name ?? "HappyClaw",
                                messages: store.activeMessages
                            ),
                            preview: SharePreview("\(store.selectedSession?.name ?? "HappyClaw 对话").txt")
                        ) {
                            Label("导出完整会话为文本", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) {
                        store.contextResetTarget = store.activeSessionKey
                    } label: {
                        Label("重置当前会话上下文", systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .hcGroupedListStyle()
            .navigationTitle("会话检查器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if showsDismissButton {
                    HCSheetClose {
                        store.inspectorPresented = false
                        dismiss()
                    }
                }
            }
            .task(id: store.activeSessionKey) { await store.browseWorkspaceFiles(subpath: currentSubpath) }
            .sheet(item: $previewTarget) { WorkspaceFilePreview(target: $0) }
            .alert("新建目录", isPresented: $showNewDirectory) {
                TextField("目录名", text: $newDirectoryName)
                Button("创建") {
                    guard let directoryTarget else { return }
                    let name = newDirectoryName
                    Task { _ = await store.createReviewDirectory(directoryTarget, name: name) }
                }
                Button("取消", role: .cancel) { }
            }
            .confirmationDialog("删除此文件或目录？", isPresented: $showDeleteFile, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard let target = deleteTarget else { return }
                    Task { _ = await store.deleteReviewFile(target) }
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: { Text("将删除 \(deleteTarget?.path ?? "") 及目录中的内容，此操作不可撤销。") }
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .presentationDetents([.fraction(0.82), .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(32)
                    .presentationBackground(.ultraThinMaterial)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case let .success(urls) = result, let fileURL = urls.first else { return }
                let refreshDir = currentSubpath
                Task {
                    let granted = fileURL.startAccessingSecurityScopedResource()
                    defer { if granted { fileURL.stopAccessingSecurityScopedResource() } }
                    let generation = store.loginGeneration
                    do {
                        let data = try Data(contentsOf: fileURL)
                        await store.uploadFileToActiveWorkspace(fileName: fileURL.lastPathComponent, data: data)
                        guard store.isCurrentGeneration(generation) else { return }
                        await store.browseWorkspaceFiles(subpath: refreshDir)
                    } catch {
                        guard store.isCurrentGeneration(generation) else { return }
                        store.chatError = "读取上传文件失败：\(error.localizedDescription)"
                    }
                }
            }

        }
    }

    private func fileRow(_ file: WorkspaceFileEntry) -> some View {
        Button {
            if file.isDirectory {
                Task { await store.browseWorkspaceFiles(subpath: file.path) }
            } else {
                previewTarget = store.reviewTarget(path: file.path)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: file.isDirectory ? "folder.fill" : "doc.text")
                    .foregroundStyle(file.isDirectory ? palette.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let size = file.size, !file.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if file.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "eye")
                        .font(.caption2)
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !file.isDirectory {
                Button {
                    store.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("引用到对话", systemImage: "at")
                }
                .tint(palette.accent)
            }
        }
        .frame(minHeight: 44)
        .accessibilityLabel(file.isDirectory ? "打开目录 \(file.name)" : "预览文件 \(file.name)")
        .contextMenu {
            Button("删除", systemImage: "trash", role: .destructive) {
                deleteTarget = store.reviewTarget(path: file.path); showDeleteFile = true
            }.disabled(store.isDemoMode)
            if !file.isDirectory {
                Button {
                    store.insertFileReferenceToComposer(file.path)
                } label: {
                    Label("插入 @\"\(file.path)\" 到输入框", systemImage: "at")
                }
            }
            Button {
                HCClipboard.copy(file.path)
                store.showToast("已复制路径 \(file.path)")
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
        }
    }

    private func inspectorEffortBinding(for selection: SessionModelSelectionState) -> Binding<String> {
        let fallback = selection.availableEfforts.first ?? "medium"
        return Binding<String>(
            get: { selection.effectiveEffort ?? fallback },
            set: { next in Task { await store.selectEffort(next) } }
        )
    }

    private var usagePercentText: String {
        guard let pct = store.activeContextUsage?.percentage else { return "—" }
        return String(format: "%.1f%%", pct)
    }
}
