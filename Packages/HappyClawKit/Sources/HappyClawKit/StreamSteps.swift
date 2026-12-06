import Foundation

/// Swift 1:1 counterpart of HappyClaw's `shared/stream-steps.ts`.
/// Keeps the ordered steps of one streamed reply: reasoning bursts, tool calls,
/// sub-agents, and commentary/progress passages.
public enum StepKind: String, Codable, Sendable {
    case thinking
    case tool
    case task
    case text

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "thinking", "reasoning", "thought":
            self = .thinking
        case "tool", "tool_use", "tool_call", "function_call":
            self = .tool
        case "task", "subagent", "agent":
            self = .task
        case "text", "commentary", "progress", "output":
            self = .text
        default:
            self = .text
        }
    }
}

public enum StepStatus: String, Codable, Sendable {
    case running
    case done
    case error
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch raw {
        case "running", "in_progress", "started", "pending":
            self = .running
        case "done", "completed", "complete", "success", "succeeded", "finished", "ok":
            self = .done
        case "error", "failed", "failure", "cancelled", "canceled", "stopped":
            self = .error
        default:
            self = .unknown
        }
    }
}

public struct StepQuestion: Codable, Sendable, Equatable, Identifiable {
    public var id: String { question }
    public let question: String
    public let multiSelect: Bool
    public let options: [String]
    public let descriptions: [String]

    public init(
        question: String,
        multiSelect: Bool = false,
        options: [String],
        descriptions: [String] = []
    ) {
        self.question = question
        self.multiSelect = multiSelect
        self.options = options
        self.descriptions = descriptions
    }

    enum CodingKeys: String, CodingKey {
        case question, multiSelect, options, descriptions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        question = try container.decode(String.self, forKey: .question)
        multiSelect = try container.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        options = try container.decodeIfPresent([String].self, forKey: .options) ?? []
        descriptions = try container.decodeIfPresent([String].self, forKey: .descriptions) ?? []
    }
}

public struct StreamingStep: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let kind: StepKind
    public let at: TimeInterval
    public var endedAt: TimeInterval?
    public var status: StepStatus
    public var text: String?
    public var title: String?
    public var durationMs: Int?
    public var toolUseId: String?
    public var toolInput: String?
    public var toolName: String?
    public var skillName: String?
    public var summary: String?
    public var resultPreview: String?
    public var taskId: String?
    public var commentary: Bool?
    public var progress: Bool?
    public var questions: [StepQuestion]?

    public init(
        id: String,
        kind: StepKind,
        at: TimeInterval = Date().timeIntervalSince1970 * 1000,
        endedAt: TimeInterval? = nil,
        status: StepStatus = .running,
        text: String? = nil,
        title: String? = nil,
        durationMs: Int? = nil,
        toolUseId: String? = nil,
        toolInput: String? = nil,
        toolName: String? = nil,
        skillName: String? = nil,
        summary: String? = nil,
        resultPreview: String? = nil,
        taskId: String? = nil,
        commentary: Bool? = nil,
        progress: Bool? = nil,
        questions: [StepQuestion]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.at = at
        self.endedAt = endedAt
        self.status = status
        self.text = text
        self.title = title
        self.durationMs = durationMs
        self.toolUseId = toolUseId
        self.toolInput = toolInput
        self.toolName = toolName
        self.skillName = skillName
        self.summary = summary
        self.resultPreview = resultPreview
        self.taskId = taskId
        self.commentary = commentary
        self.progress = progress
        self.questions = questions
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, at, status, text, title, summary, commentary, progress, questions
        case timestamp, detail
        case endedAt, endedAtSnake = "ended_at"
        case durationMs, durationMsSnake = "duration_ms"
        case toolUseId, toolUseIdSnake = "tool_use_id"
        case toolInput, toolInputSnake = "tool_input"
        case toolName, toolNameSnake = "tool_name"
        case skillName, skillNameSnake = "skill_name"
        case resultPreview, resultPreviewSnake = "result_preview"
        case taskId, taskIdSnake = "task_id"
        case isError, isErrorSnake = "is_error"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedToolName = (try? c.decodeIfPresent(String.self, forKey: .toolName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolNameSnake))
        let decodedToolUseId = (try? c.decodeIfPresent(String.self, forKey: .toolUseId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolUseIdSnake))
        let decodedTaskId = (try? c.decodeIfPresent(String.self, forKey: .taskId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .taskIdSnake))
        let decodedText = try? c.decodeIfPresent(String.self, forKey: .text)
        let decodedTitle = try? c.decodeIfPresent(String.self, forKey: .title)
        let decodedSummary = try? c.decodeIfPresent(String.self, forKey: .summary)
        let decodedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .at))
            ?? (try? c.decodeIfPresent(TimeInterval.self, forKey: .timestamp))
            ?? 0

        let decodedKind: StepKind
        if let explicitKind = try? c.decodeIfPresent(StepKind.self, forKey: .kind) {
            decodedKind = explicitKind
        } else if decodedToolName != nil || decodedToolUseId != nil {
            decodedKind = .tool
        } else if decodedTaskId != nil {
            decodedKind = .task
        } else {
            decodedKind = .text
        }
        kind = decodedKind
        at = decodedAt

        endedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .endedAt))
            ?? (try? c.decodeIfPresent(TimeInterval.self, forKey: .endedAtSnake))

        if let explicitStatus = try? c.decodeIfPresent(StepStatus.self, forKey: .status) {
            status = explicitStatus
        } else if ((try? c.decodeIfPresent(Bool.self, forKey: .isError)) ?? (try? c.decodeIfPresent(Bool.self, forKey: .isErrorSnake))) == true {
            status = .error
        } else {
            status = .done
        }

        text = decodedText
        title = decodedTitle
        if let dur = (try? c.decodeIfPresent(Int.self, forKey: .durationMs))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .durationMsSnake)) {
            durationMs = dur
        } else if let durDouble = (try? c.decodeIfPresent(Double.self, forKey: .durationMs))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .durationMsSnake)),
                  durDouble.isFinite {
            durationMs = Int(durDouble)
        } else {
            durationMs = nil
        }

        toolUseId = decodedToolUseId
        if let rawInput = (try? c.decodeIfPresent(String.self, forKey: .toolInput))
            ?? (try? c.decodeIfPresent(String.self, forKey: .toolInputSnake)) {
            toolInput = rawInput
        } else if let anyInput = (try? c.decodeIfPresent(HCJSON.self, forKey: .toolInput))
            ?? (try? c.decodeIfPresent(HCJSON.self, forKey: .toolInputSnake)),
                  let encoded = try? JSONEncoder().encode(anyInput),
                  let str = String(data: encoded, encoding: .utf8) {
            toolInput = str
        } else {
            toolInput = nil
        }
        toolName = decodedToolName
        skillName = (try? c.decodeIfPresent(String.self, forKey: .skillName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .skillNameSnake))
        summary = decodedSummary
        resultPreview = (try? c.decodeIfPresent(String.self, forKey: .resultPreview))
            ?? (try? c.decodeIfPresent(String.self, forKey: .resultPreviewSnake))
            ?? (try? c.decodeIfPresent(String.self, forKey: .detail))
        taskId = decodedTaskId
        commentary = try? c.decodeIfPresent(Bool.self, forKey: .commentary)
        progress = try? c.decodeIfPresent(Bool.self, forKey: .progress)
        questions = try? c.decodeIfPresent([StepQuestion].self, forKey: .questions)

        if let explicitId = try? c.decodeIfPresent(String.self, forKey: .id),
           !explicitId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            id = explicitId
        } else if let toolUseId = decodedToolUseId, !toolUseId.isEmpty {
            id = toolUseId
        } else if let taskId = decodedTaskId, !taskId.isEmpty {
            id = taskId
        } else {
            // Use bitPattern so extreme TimeInterval values never trap on Int(...) conversion.
            let fingerprint = [
                decodedKind.rawValue,
                String(decodedAt.bitPattern),
                decodedToolName ?? "",
                decodedTitle ?? "",
                decodedSummary ?? "",
                String((decodedText ?? "").prefix(96))
            ].joined(separator: "|")
            id = "step-\(Self.stableHashHex(fingerprint))"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(at, forKey: .at)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encodeIfPresent(toolUseId, forKey: .toolUseId)
        try c.encodeIfPresent(toolInput, forKey: .toolInput)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(skillName, forKey: .skillName)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(resultPreview, forKey: .resultPreview)
        try c.encodeIfPresent(taskId, forKey: .taskId)
        try c.encodeIfPresent(commentary, forKey: .commentary)
        try c.encodeIfPresent(progress, forKey: .progress)
        try c.encodeIfPresent(questions, forKey: .questions)
    }

    private static func stableHashHex(_ input: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16, uppercase: false)
    }
}

/// Pure, testable reducer for one active streaming turn.
public struct StreamTurnReducer: Sendable, Equatable {
    public private(set) var todos: [TodoItem] = []
    public private(set) var partialText: String = ""
    public private(set) var steps: [StreamingStep] = []
    public private(set) var statusText: String?
    public private(set) var isStreaming: Bool = false
    public private(set) var isInterrupted: Bool = false
    public private(set) var interruptedAt: Date?
    public private(set) var runStartedAt: Date?
    public private(set) var awaitingModel: Bool = false

    private var counter: Int = 0

    public init() {}

    /// True only while the turn is actively generating (not frozen by an interrupt).
    public var isActivelyRunning: Bool {
        isStreaming && !isInterrupted
    }

    /// True while streaming, or while holding frozen interrupted partial output/steps
    /// until the persisted `interrupt_partial` message or fallback cleanup settles.
    public var shouldDisplayLiveTurn: Bool {
        isStreaming || (isInterrupted && (!partialText.isEmpty || !steps.isEmpty))
    }

    public mutating func reset() {
        todos = []
        partialText = ""
        steps = []
        statusText = nil
        isStreaming = false
        isInterrupted = false
        interruptedAt = nil
        runStartedAt = nil
        awaitingModel = false
        counter = 0
    }

    public mutating func start(startedAt: Date = Date()) {
        isStreaming = true
        isInterrupted = false
        interruptedAt = nil
        if runStartedAt == nil {
            runStartedAt = startedAt
        }
    }

    /// Freeze the live turn upon explicit interruption (matching Web `freezeStreamingState`):
    /// preserves partial text and reasoning/tool trace while stopping active indicators and
    /// blocking late-arriving deltas until the terminal `interrupt_partial` message arrives.
    public mutating func freezeForInterrupt(at nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        for idx in steps.indices where steps[idx].status == .running {
            steps[idx].status = .done
            steps[idx].endedAt = nowMs
            if steps[idx].kind == .thinking && steps[idx].durationMs == nil {
                steps[idx].durationMs = max(0, Int(nowMs - steps[idx].at))
            }
        }
        statusText = "interrupted"
        awaitingModel = false
        isStreaming = false
        isInterrupted = true
        if interruptedAt == nil {
            interruptedAt = Date(timeIntervalSince1970: nowMs / 1000)
        }
    }

    /// Whether a reasoning burst is currently open and streaming.
    public var isThinkingActive: Bool {
        steps.contains { $0.kind == .thinking && $0.status == .running }
    }

    /// Running non-nested tool steps.
    public var activeToolSteps: [StreamingStep] {
        steps.filter { $0.kind == .tool && $0.status == .running }
    }

    /// Concatenated reasoning text across all thinking steps in this turn.
    public var combinedThinkingText: String {
        steps
            .filter { $0.kind == .thinking }
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// Latest non-empty reasoning title across thinking steps.
    public var latestThinkingTitle: String? {
        steps
            .last(where: { $0.kind == .thinking && !($0.title?.isEmpty ?? true) })?
            .title
    }

    /// Total measured thinking duration (ms) accumulated across thinking steps.
    public var totalThinkingDurationMs: Int? {
        let total = steps
            .filter { $0.kind == .thinking }
            .compactMap(\.durationMs)
            .reduce(0, +)
        return total > 0 ? total : nil
    }

    /// Human-readable phase label for the floating RunStatusBar pill (1:1 with Web `describeRunStatus`).
    public var phaseLabel: String {
        if isInterrupted || statusText == "interrupted" {
            return "已停止"
        }
        if let status = statusText, !status.isEmpty {
            if status == "compacting" { return "压缩上下文中" }
            if status != "idle" { return status }
        }
        if isThinkingActive {
            return "思考中"
        }
        if let activeTool = activeToolSteps.last {
            if let skill = activeTool.skillName, !skill.isEmpty {
                return "使用技能 \(skill)"
            }
            if let name = activeTool.toolName, !name.isEmpty {
                return "调用 \(name)"
            }
            return "调用工具中"
        }
        if !partialText.isEmpty {
            return "回复中"
        }
        if awaitingModel {
            return "等待模型响应"
        }
        return "思考中"
    }

    public mutating func apply(_ event: StreamEventPayload, nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        // Guard: sub-agent nested stream events must not corrupt main-agent thinking bursts
        // or leak sub-agent output into the main reply's `partialText`.
        let isNestedEvent = (event.isNested == true) || !(event.parentToolUseId?.isEmpty ?? true)
        if isNestedEvent {
            switch event.eventType {
            case "text_delta", "thinking_start", "thinking_delta", "thinking_end", "commentary",
                 "tool_use_start", "tool_progress", "tool_use_end", "tool_result":
                return
            default:
                break
            }
        }

        // Nested TodoWrite/todo_update belong to the child, including unknown nested event types.
        if !isNestedEvent {
            if let items = event.todos { todos = items }
            else if event.toolName == "TodoWrite", let items = TodoItem.fromToolInput(event.toolInput) { todos = items }
        }

        if event.eventType == "status", event.statusText == "interrupted" {
            freezeForInterrupt(at: nowMs)
            return
        }

        // A stopped turn stays frozen until its terminal message arrives or a new run starts.
        if isInterrupted {
            return
        }

        if event.eventType == "status", event.statusText == "idle" {
            statusText = nil
            awaitingModel = false
            return
        }

        isStreaming = true
        if runStartedAt == nil {
            runStartedAt = Date(timeIntervalSince1970: nowMs / 1000)
        }

        switch event.eventType {
        case "text_delta":
            if let delta = event.text, !delta.isEmpty {
                awaitingModel = false
                closeOpenThinking(at: nowMs)
                partialText += delta
            }

        case "commentary":
            if let text = event.text, !text.isEmpty {
                awaitingModel = false
                closeOpenThinking(at: nowMs)
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "commentary"),
                        kind: .text,
                        at: nowMs,
                        endedAt: nowMs,
                        status: .done,
                        text: text,
                        commentary: true,
                        progress: event.progress
                    )
                )
            }

        case "thinking_start":
            awaitingModel = false
            if lastOpenThinkingIndex() == nil {
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: nowMs,
                        status: .running,
                        text: ""
                    )
                )
            }

        case "thinking_delta":
            guard let delta = event.text, !delta.isEmpty else { return }
            awaitingModel = false
            if let idx = lastOpenThinkingIndex() {
                let updated = (steps[idx].text ?? "") + delta
                steps[idx].text = updated
                steps[idx].title = Self.extractThinkingTitle(from: updated)
            } else {
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: nowMs,
                        status: .running,
                        text: delta,
                        title: Self.extractThinkingTitle(from: delta)
                    )
                )
            }

        case "thinking_end":
            closeOpenThinking(at: nowMs, durationMs: event.thinkingDurationMs)

        case "tool_use_start":
            awaitingModel = false
            closeOpenThinking(at: nowMs)
            let toolId = event.toolUseId ?? nextId(prefix: "tool")
            let name = event.toolName ?? "Tool"
            if let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == toolId }) {
                steps[idx].toolInput = event.toolInput ?? steps[idx].toolInput
                steps[idx].summary = event.toolInputSummary ?? steps[idx].summary
                steps[idx].skillName = event.skillName ?? steps[idx].skillName
                if let q = event.questions, !q.isEmpty {
                    steps[idx].questions = q
                }
            } else {
                steps.append(
                    StreamingStep(
                        id: toolId,
                        kind: .tool,
                        at: nowMs,
                        status: .running,
                        toolUseId: toolId,
                        toolInput: event.toolInput,
                        toolName: name,
                        skillName: event.skillName,
                        summary: event.toolInputSummary,
                        questions: event.questions
                    )
                )
            }

        case "tool_progress":
            guard let toolId = event.toolUseId,
                  let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == toolId }) else {
                return
            }
            if let summary = event.toolInputSummary, !summary.isEmpty {
                steps[idx].summary = summary
            }

        case "tool_use_end", "tool_result":
            let toolId = event.toolUseId
            let idx = toolId.flatMap { id in
                steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == id })
            } ?? steps.lastIndex(where: { $0.kind == .tool && $0.status == .running })
            if let idx {
                steps[idx].endedAt = nowMs
                steps[idx].status = (event.isError == true) ? .error : .done
                if let preview = event.toolResultPreview, !preview.isEmpty {
                    steps[idx].resultPreview = preview
                }
            }

        case "task_start":
            closeOpenThinking(at: nowMs)
            let taskId = event.taskId ?? nextId(prefix: "task")
            steps.append(
                StreamingStep(
                    id: taskId,
                    kind: .task,
                    at: nowMs,
                    status: .running,
                    title: event.taskDescription ?? event.summary ?? "子任务",
                    summary: event.summary,
                    taskId: taskId
                )
            )

        case "task_progress", "task_updated":
            guard let taskId = event.taskId,
                  let idx = steps.lastIndex(where: { $0.kind == .task && $0.taskId == taskId }) else {
                return
            }
            if let summary = event.summary, !summary.isEmpty {
                steps[idx].summary = summary
            }

        case "task_notification":
            guard let taskId = event.taskId,
                  let idx = steps.lastIndex(where: { $0.kind == .task && $0.taskId == taskId }) else {
                return
            }
            steps[idx].endedAt = nowMs
            steps[idx].status = (event.taskStatus == "failed" || event.taskStatus == "stopped") ? .error : .done
            if let summary = event.summary, !summary.isEmpty {
                steps[idx].summary = summary
            }

        case "status":
            statusText = event.statusText ?? event.text

        default:
            break
        }
    }

    /// Rehydrate in-progress turn state from server `stream_snapshot` (pushed on WS connect/reconnect).
    public mutating func applySnapshot(
        _ snapshot: StreamSnapshotPayload,
        startedAt: Date? = nil,
        nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000
    ) {
        let snapshotInterrupted = snapshot.systemStatus == "interrupted"
        isStreaming = !snapshotInterrupted
        isInterrupted = snapshotInterrupted
        if !snapshotInterrupted {
            interruptedAt = nil
        }
        todos = snapshot.todos
        awaitingModel = snapshotInterrupted ? false : snapshot.awaitingModel
        statusText = snapshot.systemStatus

        if let startedAt {
            if let existing = runStartedAt {
                runStartedAt = min(existing, startedAt)
            } else {
                runStartedAt = startedAt
            }
        } else if runStartedAt == nil {
            if let ts = snapshot.thinkingStartedAt, ts > 0 {
                runStartedAt = Date(timeIntervalSince1970: ts / 1000)
            } else {
                runStartedAt = Date(timeIntervalSince1970: nowMs / 1000)
            }
        }

        if snapshot.partialText.count >= partialText.count && !snapshot.partialText.isEmpty {
            partialText = snapshot.partialText
        }

        let trimmedThinking = snapshot.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedThinking.isEmpty || snapshot.isThinking {
            let thinkingStatus: StepStatus = snapshot.isThinking ? .running : .done
            let thinkingAt = snapshot.thinkingStartedAt ?? nowMs
            if let idx = steps.lastIndex(where: { $0.kind == .thinking }) {
                let existingLen = steps[idx].text?.count ?? 0
                if snapshot.thinkingText.count >= existingLen {
                    steps[idx].text = snapshot.thinkingText
                    steps[idx].title = Self.extractThinkingTitle(from: snapshot.thinkingText)
                }
                steps[idx].status = thinkingStatus
                if let dur = snapshot.thinkingDurationMs {
                    steps[idx].durationMs = dur
                }
                if thinkingStatus == .done && steps[idx].endedAt == nil {
                    steps[idx].endedAt = nowMs
                }
            } else {
                steps.insert(
                    StreamingStep(
                        id: nextId(prefix: "thinking"),
                        kind: .thinking,
                        at: thinkingAt,
                        endedAt: thinkingStatus == .done ? nowMs : nil,
                        status: thinkingStatus,
                        text: snapshot.thinkingText,
                        title: Self.extractThinkingTitle(from: snapshot.thinkingText),
                        durationMs: snapshot.thinkingDurationMs
                    ),
                    at: 0
                )
            }
        }

        let activeToolIds = Set(snapshot.activeTools.filter { !$0.isNested }.map(\.toolUseId))
        for idx in steps.indices where steps[idx].kind == .tool && steps[idx].status == .running {
            if !activeToolIds.contains(steps[idx].toolUseId ?? steps[idx].id) {
                steps[idx].status = .done
                steps[idx].endedAt = nowMs
            }
        }
        for tool in snapshot.activeTools where !tool.isNested {
            if let idx = steps.lastIndex(where: { $0.kind == .tool && $0.toolUseId == tool.toolUseId }) {
                steps[idx].status = .running
                steps[idx].toolInput = tool.toolInput ?? steps[idx].toolInput
                if let input = tool.toolInput?.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: input) {
                    steps[idx].questions = HappyClawWebSocketClient.parseQuestions(from: object)
                }
                if let summary = tool.toolInputSummary, !summary.isEmpty {
                    steps[idx].summary = summary
                }
            } else {
                steps.append(
                    StreamingStep(
                        id: tool.toolUseId,
                        kind: .tool,
                        at: nowMs,
                        status: .running,
                        toolUseId: tool.toolUseId,
                        toolInput: tool.toolInput,
                        toolName: tool.toolName,
                        skillName: tool.skillName,
                        summary: tool.toolInputSummary,
                        questions: tool.toolInput.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) }.flatMap { HappyClawWebSocketClient.parseQuestions(from: $0) }
                    )
                )
            }
        }

        for entry in snapshot.progress {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let alreadyExists = steps.contains { $0.kind == .text && $0.text == trimmed }
            if !alreadyExists {
                steps.append(
                    StreamingStep(
                        id: nextId(prefix: "progress"),
                        kind: .text,
                        at: nowMs,
                        endedAt: nowMs,
                        status: .done,
                        text: trimmed,
                        commentary: true,
                        progress: true
                    )
                )
            }
        }
        if snapshotInterrupted {
            freezeForInterrupt(at: nowMs)
        }
    }

    public mutating func finish(at nowMs: TimeInterval = Date().timeIntervalSince1970 * 1000) {
        for idx in steps.indices where steps[idx].status == .running {
            steps[idx].status = .done
            steps[idx].endedAt = nowMs
            if steps[idx].kind == .thinking && steps[idx].durationMs == nil {
                steps[idx].durationMs = max(0, Int(nowMs - steps[idx].at))
            }
        }
        statusText = nil
        awaitingModel = false
        isStreaming = false
        isInterrupted = false
        interruptedAt = nil
    }

    private mutating func nextId(prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)"
    }

    private func lastOpenThinkingIndex() -> Int? {
        steps.lastIndex(where: { $0.kind == .thinking && $0.status == .running })
    }

    private mutating func closeOpenThinking(at nowMs: TimeInterval, durationMs: Int? = nil) {
        guard let idx = lastOpenThinkingIndex() else { return }
        steps[idx].status = .done
        steps[idx].endedAt = nowMs
        steps[idx].durationMs = durationMs ?? max(0, Int(nowMs - steps[idx].at))
    }

    public static func extractThinkingTitle(from text: String) -> String? {
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let cleaned = line
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "#", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return cleaned.count > 60 ? String(cleaned.prefix(59)) + "…" : cleaned
            }
        }
        return nil
    }
}

public struct StreamEventPayload: Sendable, Equatable {
    public let eventType: String
    public let text: String?
    public let thinkingDurationMs: Int?
    public let toolUseId: String?
    public let toolInput: String?
    public let toolName: String?
    public let skillName: String?
    public let toolInputSummary: String?
    public let toolResultPreview: String?
    public let isError: Bool?
    public let taskId: String?
    public let taskDescription: String?
    public let taskStatus: String?
    public let summary: String?
    public let statusText: String?
    public let progress: Bool?
    public let questions: [StepQuestion]?
    public let todos: [TodoItem]?
    public let parentToolUseId: String?
    public let isNested: Bool?
    public let runId: String?

    public init(
        eventType: String,
        text: String? = nil,
        thinkingDurationMs: Int? = nil,
        toolUseId: String? = nil,
        toolInput: String? = nil,
        toolName: String? = nil,
        skillName: String? = nil,
        toolInputSummary: String? = nil,
        toolResultPreview: String? = nil,
        isError: Bool? = nil,
        taskId: String? = nil,
        taskDescription: String? = nil,
        taskStatus: String? = nil,
        summary: String? = nil,
        statusText: String? = nil,
        progress: Bool? = nil,
        questions: [StepQuestion]? = nil,
        todos: [TodoItem]? = nil,
        parentToolUseId: String? = nil,
        isNested: Bool? = nil,
        runId: String? = nil
    ) {
        self.eventType = eventType
        self.text = text
        self.thinkingDurationMs = thinkingDurationMs
        self.toolUseId = toolUseId
        self.toolInput = toolInput
        self.toolName = toolName
        self.skillName = skillName
        self.toolInputSummary = toolInputSummary
        self.toolResultPreview = toolResultPreview
        self.isError = isError
        self.taskId = taskId
        self.taskDescription = taskDescription
        self.taskStatus = taskStatus
        self.summary = summary
        self.statusText = statusText
        self.progress = progress
        self.questions = questions
        self.todos = todos
        self.parentToolUseId = parentToolUseId
        self.isNested = isNested
        self.runId = runId
    }
}
