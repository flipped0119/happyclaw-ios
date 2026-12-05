import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

// MARK: - Message Row (Bot isFromMe == true -> Assistant Left; User isFromMe == false -> Right Bubble)

struct ChatMessageRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    let message: ChatMessage

    private var isAssistant: Bool { message.isFromMe }
    private var hasText: Bool { !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var hasTraceAvailable: Bool {
        if let steps = message.steps, !steps.isEmpty { return true }
        return (message.hasTrace == true) && !(message.turnId?.isEmpty ?? true)
    }

    var body: some View {
        if isAssistant {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    HCBrandMark(size: 22)
                    Text(message.senderName.isEmpty ? "HappyClaw" : message.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                }

                if hasTraceAvailable {
                    MessageTurnTraceDisclosure(message: message)
                }

                if let attachments = message.attachments, !attachments.isEmpty {
                    MessageAttachmentsView(attachments: attachments, alignTrailing: false)
                }

                if hasText {
                    MarkdownProseText(content: message.content)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.trailing, 12)
        } else {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    if let attachments = message.attachments, !attachments.isEmpty {
                        MessageAttachmentsView(attachments: attachments, alignTrailing: true)
                    }
                    if hasText {
                        Text(message.content)
                            .font(.body)
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(palette.userBubble)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .strokeBorder(palette.border.opacity(0.7), lineWidth: 0.6)
                                    )
                            )
                    }
                }
            }
        }
    }
}

/// Floating RunStatusBar pill matching Web's live phase + elapsed timer badge above the composer.
struct RunStatusBar: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let elapsedSeconds: Int = {
                guard let start = reducer.runStartedAt else { return 0 }
                return max(0, Int(context.date.timeIntervalSince(start)))
            }()
            HStack(spacing: 7) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 7, height: 7)
                Text(reducer.phaseLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Text(formatElapsed(elapsedSeconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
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

struct StreamingTurnRow: View {
    @Environment(\.hcPalette) private var palette
    let reducer: StreamTurnReducer
    @State private var expandFullThinking = false
    @State private var expandTools = true

    private var nonThinkingSteps: [StreamingStep] {
        reducer.steps.filter { $0.kind != .thinking }
    }

    private var activeThinkingStep: StreamingStep? {
        reducer.steps.last(where: { $0.kind == .thinking })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HCBrandMark(size: 22)
                Text("HappyClaw")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HCStatusBadge(reducer.phaseLabel, tone: .accent, showDot: true)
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
                MarkdownProseText(content: reducer.partialText)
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
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let startedMs = activeThinkingStep?.at ?? (reducer.runStartedAt?.timeIntervalSince1970 ?? context.date.timeIntervalSince1970) * 1000
                            let secs = max(0, Int((context.date.timeIntervalSince1970 * 1000 - startedMs) / 1000))
                            Text(secs > 0 ? "思考中 · \(secs)s" : "思考中")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(palette.textPrimary)
                        }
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
                        .font(.system(size: 10, weight: .semibold))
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
                    .textSelection(.enabled)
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
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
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

    private var headerLabel: String {
        let steps = resolvedSteps
        let thinkingSteps = steps.filter { $0.kind == .thinking }
        let otherCount = steps.count - thinkingSteps.count
        let totalThinkingMs = remoteTrace?.thinkingDurationMs
            ?? thinkingSteps.compactMap(\.durationMs).reduce(0, +)

        if !steps.isEmpty {
            var parts: [String] = []
            if !thinkingSteps.isEmpty {
                if totalThinkingMs > 0 {
                    parts.append("思考 \(formatDuration(totalThinkingMs))")
                } else {
                    parts.append("思考过程")
                }
            }
            if otherCount > 0 {
                parts.append("\(otherCount) 步工具执行")
            }
            return parts.joined(separator: " · ")
        }
        return "查看思考与执行过程"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                let willExpand = !isExpanded
                withAnimation(.easeInOut(duration: 0.2)) {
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
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Text(isLoading ? "正在加载思考过程…" : headerLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textMuted)
                }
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
                            stepRow(step)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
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
        case .tool: return step.status == .error ? "exclamationmark.circle" : "wrench.and.screwdriver"
        case .task: return "checklist"
        case .text: return "text.bubble"
        }
    }

    private func iconColor(for step: StreamingStep) -> Color {
        if step.status == .error { return palette.danger }
        if step.status == .running { return palette.accent }
        return step.kind == .thinking ? palette.accent : palette.textMuted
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
    @Environment(\.hcPalette) private var palette
    let steps: [StreamingStep]
    var title: String? = nil
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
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
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.textMuted)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps) { step in
                        let stepTitle = step.skillName.map { "技能 · \($0)" }
                            ?? step.title
                            ?? step.toolName
                            ?? (step.kind == .thinking ? "思考过程" : "工具执行")
                        let stepDetail = step.summary ?? step.text ?? step.resultPreview
                        HStack(alignment: .top, spacing: 8) {
                            if step.status == .running {
                                ProgressView()
                                    .controlSize(.mini)
                                    .padding(.top, 2)
                            } else {
                                Image(systemName: step.kind == .thinking ? "brain" : (step.status == .error ? "exclamationmark.circle" : "checkmark.circle"))
                                    .font(.caption2)
                                    .foregroundStyle(step.status == .error ? palette.danger : palette.textMuted)
                                    .padding(.top, 2)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stepTitle)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                if let detail = stepDetail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(palette.textMuted)
                                        .lineLimit(3)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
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
}

private struct MarkdownProseText: View {
    @Environment(\.hcPalette) private var palette
    let content: String

    private enum MarkdownBlock: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case bullet(id: Int, text: String)
        case numbered(id: Int, index: String, text: String)
        case codeBlock(id: Int, language: String, code: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .bullet(let id, _),
                 .numbered(let id, _, _),
                 .codeBlock(let id, _, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    private var blocks: [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        let lines = content.components(separatedBy: .newlines)
        var i = 0
        var nextId = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                result.append(.codeBlock(id: nextId, language: lang, code: codeLines.joined(separator: "\n")))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                result.append(.heading(id: nextId, level: 3, text: String(trimmed.dropFirst(4))))
                nextId += 1
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                result.append(.heading(id: nextId, level: 2, text: String(trimmed.dropFirst(3))))
                nextId += 1
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                result.append(.heading(id: nextId, level: 1, text: String(trimmed.dropFirst(2))))
                nextId += 1
                i += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                result.append(.bullet(id: nextId, text: String(trimmed.dropFirst(2))))
                nextId += 1
                i += 1
                continue
            }

            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber),
               trimmed.index(after: dotIdx) < trimmed.endIndex,
               trimmed[trimmed.index(after: dotIdx)] == " " {
                let num = String(trimmed[..<dotIdx])
                let rest = String(trimmed[trimmed.index(dotIdx, offsetBy: 2)...])
                result.append(.numbered(id: nextId, index: num, text: rest))
                nextId += 1
                i += 1
                continue
            }

            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let peek = lines[i].trimmingCharacters(in: .whitespaces)
                if peek.isEmpty || peek.hasPrefix("# ") || peek.hasPrefix("## ") || peek.hasPrefix("### ") ||
                    peek.hasPrefix("- ") || peek.hasPrefix("* ") || peek.hasPrefix("• ") || peek.hasPrefix("```") {
                    break
                }
                paraLines.append(lines[i])
                i += 1
            }
            result.append(.paragraph(id: nextId, text: paraLines.joined(separator: "\n")))
            nextId += 1
        }
        return result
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
                case .codeBlock(_, let language, let code):
                    VStack(alignment: .leading, spacing: 6) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.caption2.weight(.semibold).monospaced())
                                .foregroundStyle(palette.textMuted)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                            )
                    )
                case .paragraph(_, let text):
                    inlineText(text)
                        .font(palette.proseFont(size: 16))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4.5)
                }
            }
        }
        .textSelection(.enabled)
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
                    .font(.system(size: 11, weight: .semibold))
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
                            .font(.system(size: 9, weight: .semibold))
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
                VStack(spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        queuedRow(index: index, item: item)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

                Text("所有排队消息将在当前回复结束后合并发送")
                    .font(.system(size: 11))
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
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(palette.accent)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle().fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.14))
                    )
                    .padding(.top, 1)

                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("编辑排队消息…", text: $editingDraft, axis: .vertical)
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
                                editingId = nil
                                editingDraft = ""
                                Task {
                                    _ = await store.actOnFollowUp(
                                        messageId: item.id,
                                        action: .edit,
                                        content: nextText
                                    )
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
                            Text(item.content)
                                .font(.subheadline)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(isExpanded ? nil : 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        if isExpanded {
                                            expandedIds.remove(item.id)
                                        } else {
                                            expandedIds.insert(item.id)
                                        }
                                    }
                                }
                        }

                        if let attachments = item.attachments, !attachments.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "photo")
                                    .font(.system(size: 10))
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
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                Text(isPromoting ? "发送中" : "立即发送")
                                    .font(.system(size: 11, weight: .semibold))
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
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 26, height: 26)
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
    var isComposerFocused: FocusState<Bool>.Binding
    var isKeyboardActive: Bool

    @State private var showModelPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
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

    var body: some View {
        @Bindable var bindableStore = store
        let streaming = store.activeReducer.isStreaming
        let queuedItems = store.activeFollowUps
        let hasText = !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !store.composerAttachments.isEmpty
        let canSend = hasText || hasAttachments

        VStack(spacing: isKeyboardActive ? 0 : 6) {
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
                        streaming ? "输入追问，将加入排队或插队引导…" : "给 HappyClaw 发消息…",
                        text: $bindableStore.composerText,
                        axis: .vertical
                    )
                    .focused(isComposerFocused)
                    .lineLimit(1 ... 5)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.top, hasAttachments ? 4 : (queuedItems.isEmpty ? 13 : 10))

                    HStack(spacing: 7) {
                        // Model Selector Liquid Glass Pill -> Maximizes width for full model display name
                        Button {
                            isComposerFocused.wrappedValue = false
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.accent)
                                Text(activeModelLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if let effort = store.activeModelSelection?.effectiveEffort, !effort.isEmpty {
                                    Text(ModelEffortLabels.display(for: effort))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            Capsule().fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.14))
                                        )
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [
                                                palette.accent.opacity(palette.isDark ? 0.20 : 0.11),
                                                palette.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.65),
                                            ],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            LinearGradient(
                                                colors: [
                                                    Color.white.opacity(palette.isDark ? 0.26 : 0.85),
                                                    palette.accent.opacity(palette.isDark ? 0.42 : 0.30),
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.8
                                        )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(1)
                        .accessibilityLabel("选择模型：\(activeModelLabel)")

                        Spacer(minLength: 4)

                        // Compact Icon-Only Follow-up Mode Menu (Queue vs Steer) to save horizontal space for model name
                        Menu {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    store.composerFollowUpMode = .queue
                                }
                            } label: {
                                Label(
                                    store.composerFollowUpMode == .queue ? "排队发送（当前）" : "排队发送",
                                    systemImage: store.composerFollowUpMode == .queue ? "checkmark" : "text.line.last.and.arrowtriangle.forward"
                                )
                            }

                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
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
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(isSteer ? palette.accent : palette.textSecondary)
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle()
                                        .fill(
                                            isSteer
                                                ? palette.accent.opacity(palette.isDark ? 0.22 : 0.14)
                                                : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                        )
                                        .overlay(
                                            Circle().strokeBorder(
                                                isSteer
                                                    ? palette.accent.opacity(0.45)
                                                    : (palette.isDark ? Color.white.opacity(0.18) : palette.border.opacity(0.85)),
                                                lineWidth: 0.75
                                            )
                                        )
                                )
                        }
                        .accessibilityLabel(store.composerFollowUpMode == .steer ? "发送模式：插队引导" : "发送模式：排队发送")

                        // Attachment & File Upload Menu (+)
                        Menu {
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
                            #endif

                            Divider()

                            Button {
                                showFileImporter = true
                            } label: {
                                Label("上传文件到工作区", systemImage: "doc.badge.plus")
                            }
                        } label: {
                            Group {
                                if store.isUploadingFile {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "plus")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(palette.textPrimary)
                                }
                            }
                            .frame(width: 34, height: 34)
                            .background(
                                Circle()
                                    .fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                                    .overlay(
                                        Circle().strokeBorder(
                                            palette.isDark ? Color.white.opacity(0.18) : palette.border.opacity(0.85),
                                            lineWidth: 0.75
                                        )
                                    )
                            )
                        }
                        .accessibilityLabel("添加图片或上传文件")

                        // Primary Action Buttons:
                        // Always allow sending when user has typed text or attached images, even while streaming.
                        if streaming {
                            Button {
                                Task { await store.stopActiveSession() }
                            } label: {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(Circle().fill(palette.danger))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("停止生成")
                        }

                        if !streaming || canSend {
                            Button {
                                Task { await store.sendCurrentDraft() }
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                                    .frame(width: 34, height: 34)
                                    .background(
                                        Circle()
                                            .fill(canSend ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                                            .overlay(
                                                Circle().strokeBorder(
                                                    canSend ? Color.clear : (palette.isDark ? Color.white.opacity(0.16) : palette.border.opacity(0.8)),
                                                    lineWidth: 0.75
                                                )
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSend || store.isSending)
                            .accessibilityLabel(streaming ? "发送追问消息" : "发送消息")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 11)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            // Keep container non-interactive so typing inside TextField never triggers Liquid Glass press-bounce distortion.
            .hcConcentricLiquidGlass(radius: .composer, interactive: false)

            // Hide disclaimer caption while keyboard is open so composer snaps flush against keyboard with zero gap.
            if !isKeyboardActive {
                Text("回答由 HappyClaw AI 生成，仅供参考")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted.opacity(0.75))
            }
        }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
                .presentationBackground(.ultraThinMaterial)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPhotoItems = []
            Task {
                for item in picked {
                    if let rawData = try? await item.loadTransferable(type: Data.self),
                       let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData) {
                        store.addComposerAttachment(attachment)
                    }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCameraPicker) {
            CameraImagePickerSheet { rawData in
                if let attachment = ChatImageCodec.makeOutgoingAttachment(from: rawData, fileName: "camera.jpg") {
                    store.addComposerAttachment(attachment)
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
                Task { @MainActor in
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
                            mimeType: mimeType
                        )
                    } catch {
                        store.chatError = "读取文件失败：\(error.localizedDescription)"
                    }
                }
            case let .failure(error):
                let message = error.localizedDescription
                Task { @MainActor in
                    store.chatError = "选择文件失败：\(message)"
                }
            }
        }
    }
}

// MARK: - Adaptive Session Inspector (Trailing Column on Regular Width / Sheet on Compact Width)

struct SessionInspectorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var showModelPicker = false
    @State private var showResetConfirm = false

    private var showsDismissButton: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Context Usage
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("上下文窗口", trailing: usagePercentText)
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: min(1.0, max(0.0, (store.activeContextUsage?.percentage ?? 0) / 100.0)))
                                .tint(palette.accent)
                            HStack {
                                Text("已使用 \(store.activeContextUsage?.usedTokens ?? 0) tokens")
                                Spacer()
                                Text("上限 \(store.activeContextUsage?.contextWindow ?? 200_000)")
                            }
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                        }
                        .padding(14)
                        .hcPaperCard()
                    }

                    // Model & Reasoning Effort
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader(
                            "模型与推理强度",
                            trailing: store.activeModelSelection?.effectiveEffort.map { ModelEffortLabels.display(for: $0) }
                        )

                        Button {
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(store.activeModelSelection?.triggerLabel ?? store.activeModelSummary.model)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Text(
                                        store.activeModelSelection?.isCustomSelection == true
                                            ? (store.activeModelSelection?.activeConnection?.name ?? store.activeModelSummary.connectionName ?? "自定义连接")
                                            : (store.activeModelSelection?.defaultDescription ?? "跟随工作区默认模型")
                                    )
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .lineLimit(2)
                                }
                                Spacer()
                                Text("切换")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accent)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(13)
                            .hcPaperCard(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)

                        if let selection = store.activeModelSelection, !selection.availableEfforts.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(selection.availableEfforts, id: \.self) { effort in
                                    let isSelected = selection.effectiveEffort == effort
                                    Button {
                                        Task { await store.selectEffort(effort) }
                                    } label: {
                                        Text(ModelEffortLabels.display(for: effort))
                                            .font(.caption.weight(isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 7)
                                            .background(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(isSelected ? palette.accent : palette.elevated)
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                            .strokeBorder(
                                                                isSelected ? Color.clear : palette.border.opacity(0.75),
                                                                lineWidth: 0.7
                                                            )
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Workspace Files
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("工作区文件", trailing: "\(store.activeFiles.count) 项")
                        VStack(spacing: 0) {
                            if store.activeFiles.isEmpty {
                                Text("工作区暂无文件，可在对话输入框点击 + 上传")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                            } else {
                                ForEach(store.activeFiles) { file in
                                    HStack(spacing: 10) {
                                        Image(systemName: file.isDirectory ? "folder.fill" : "doc.text")
                                            .foregroundStyle(file.isDirectory ? palette.accent : palette.textSecondary)
                                        Text(file.name)
                                            .font(.subheadline)
                                            .foregroundStyle(palette.textPrimary)
                                        Spacer()
                                        if let size = file.size {
                                            Text("\(size) B")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(palette.textMuted)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    if file.id != store.activeFiles.last?.id {
                                        Divider().padding(.leading, 40)
                                    }
                                }
                            }
                        }
                        .hcPaperCard()
                    }

                    // Session Maintenance Actions
                    VStack(alignment: .leading, spacing: 10) {
                        HCSectionHeader("会话维护")
                        Button(role: .destructive) {
                            showResetConfirm = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.counterclockwise.circle")
                                    .foregroundStyle(palette.danger)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("重置当前会话上下文")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(palette.danger)
                                    Text("清空当前对话历史与模型上下文，不会删除工作区文件与记忆")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textMuted)
                                }
                                Spacer()
                            }
                            .padding(13)
                            .hcPaperCard(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("会话检查器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if showsDismissButton {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            store.inspectorPresented = false
                            dismiss()
                        }
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .presentationDetents([.fraction(0.82), .large])
                    .presentationDragIndicator(.visible)
                    .presentationCornerRadius(32)
                    .presentationBackground(.ultraThinMaterial)
            }
            .alert("重置当前会话上下文？", isPresented: $showResetConfirm) {
                Button("取消", role: .cancel) {}
                Button("重置上下文", role: .destructive) {
                    Task { await store.clearActiveHistory() }
                }
            } message: {
                Text("将清空当前会话的对话消息与模型上下文。工作区文件和持久记忆会保留。")
            }
        }
    }

    private var usagePercentText: String {
        guard let pct = store.activeContextUsage?.percentage else { return "—" }
        return String(format: "%.1f%%", pct)
    }
}
