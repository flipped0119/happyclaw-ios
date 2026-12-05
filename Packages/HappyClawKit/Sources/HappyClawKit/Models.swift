import Foundation

// MARK: - Auth & User

public struct AuthStatusResponse: Codable, Sendable {
    public let initialized: Bool
    public let deploymentMode: String?
    public let deploymentModeSource: String?
}

public struct UserPublic: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let username: String
    public let displayName: String?
    public let role: String
    public let status: String
    public let avatarEmoji: String?
    public let avatarColor: String?
    public let avatarURL: String?

    enum CodingKeys: String, CodingKey {
        case id, username, role, status
        case displayName = "display_name"
        case avatarEmoji = "avatar_emoji"
        case avatarColor = "avatar_color"
        case avatarURL = "avatar_url"
    }

    public init(
        id: String,
        username: String,
        displayName: String? = nil,
        role: String = "admin",
        status: String = "active",
        avatarEmoji: String? = nil,
        avatarColor: String? = nil,
        avatarURL: String? = nil
    ) {
        self.id = id
        self.username = username
        self.displayName = displayName
        self.role = role
        self.status = status
        self.avatarEmoji = avatarEmoji
        self.avatarColor = avatarColor
        self.avatarURL = avatarURL
    }
}

public enum LoginOutcome: Sendable {
    case authenticated(user: UserPublic, sessionToken: String)
    case mfaRequired(challenge: String)
}

public struct MeResponse: Codable, Sendable {
    public let user: UserPublic
    public let deploymentMode: String?
}

// MARK: - Workspaces & Sessions

public struct WorkspaceGroup: Codable, Sendable, Identifiable, Hashable {
    public var id: String { jid }
    public let jid: String
    public let name: String
    public let folder: String
    public let addedAt: String?
    public let interactionMode: String?
    public let workMode: String?
    public let kind: String?
    public let isHome: Bool?
    public let isMyHome: Bool?
    public let executionMode: String?
    public let agentProfileName: String?
    public let agentProfileAvatarEmoji: String?
    public let pinnedAt: String?
    public let lastMessageTime: String?
    public let readOnly: Bool?

    public init(
        jid: String,
        name: String,
        folder: String,
        addedAt: String? = nil,
        interactionMode: String? = "assistant",
        workMode: String? = "single",
        kind: String? = "web",
        isHome: Bool? = false,
        isMyHome: Bool? = false,
        executionMode: String? = "host",
        agentProfileName: String? = nil,
        agentProfileAvatarEmoji: String? = nil,
        pinnedAt: String? = nil,
        lastMessageTime: String? = nil,
        readOnly: Bool? = false
    ) {
        self.jid = jid
        self.name = name
        self.folder = folder
        self.addedAt = addedAt
        self.interactionMode = interactionMode
        self.workMode = workMode
        self.kind = kind
        self.isHome = isHome
        self.isMyHome = isMyHome
        self.executionMode = executionMode
        self.agentProfileName = agentProfileName
        self.agentProfileAvatarEmoji = agentProfileAvatarEmoji
        self.pinnedAt = pinnedAt
        self.lastMessageTime = lastMessageTime
        self.readOnly = readOnly
    }
}

public struct SessionInfo: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let kind: String?
    public let status: String?
    public let createdAt: String
    public let lastActiveAt: String?
    public let pinnedAt: String?
    public let lastMessagePreview: String?
    public let sourceKind: String?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, status
        case createdAt = "created_at"
        case lastActiveAt = "last_active_at"
        case pinnedAt = "pinned_at"
        case lastMessagePreview = "last_message_preview"
        case latestMessage = "latest_message"
        case sourceKind = "source_kind"
    }

    private struct LatestMessagePayload: Decodable {
        let content: String?
        let timestamp: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        let latest = try c.decodeIfPresent(LatestMessagePayload.self, forKey: .latestMessage)
        lastActiveAt = try c.decodeIfPresent(String.self, forKey: .lastActiveAt) ?? latest?.timestamp
        pinnedAt = try c.decodeIfPresent(String.self, forKey: .pinnedAt)
        lastMessagePreview = try c.decodeIfPresent(String.self, forKey: .lastMessagePreview) ?? latest?.content
        sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastActiveAt, forKey: .lastActiveAt)
        try c.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try c.encodeIfPresent(lastMessagePreview, forKey: .lastMessagePreview)
        try c.encodeIfPresent(sourceKind, forKey: .sourceKind)
    }

    public init(
        id: String,
        name: String,
        kind: String? = "conversation",
        status: String? = "idle",
        createdAt: String,
        lastActiveAt: String? = nil,
        pinnedAt: String? = nil,
        lastMessagePreview: String? = nil,
        sourceKind: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.status = status
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
        self.pinnedAt = pinnedAt
        self.lastMessagePreview = lastMessagePreview
        self.sourceKind = sourceKind
    }

    public var isPinned: Bool {
        guard let pinnedAt else { return false }
        return !pinnedAt.isEmpty
    }

    public var isRunning: Bool {
        status == "running"
    }
}

// MARK: - Messages & Context

public struct MessageAttachment: Codable, Sendable, Equatable, Identifiable {
    public let type: String
    public let data: String
    public let mimeType: String?
    public let name: String?

    public var id: String {
        "\(type):\(mimeType ?? ""):\(data.prefix(24)):\(data.count)"
    }

    public var isImage: Bool {
        type == "image" || (mimeType?.hasPrefix("image/") ?? false)
    }

    public var decodedData: Data? {
        Data(base64Encoded: data, options: .ignoreUnknownCharacters)
    }

    public init(
        type: String = "image",
        data: String,
        mimeType: String? = "image/jpeg",
        name: String? = nil
    ) {
        self.type = type
        self.data = data
        self.mimeType = mimeType
        self.name = name
    }
}

public struct OutgoingImageAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: String
    public let data: String
    public let mimeType: String
    public let fileName: String?

    enum CodingKeys: String, CodingKey {
        case type, data, mimeType
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        type: String = "image",
        data: String,
        mimeType: String = "image/jpeg",
        fileName: String? = nil
    ) {
        self.id = id
        self.type = type
        self.data = data
        self.mimeType = mimeType
        self.fileName = fileName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID().uuidString.lowercased()
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? "image"
        self.data = try container.decode(String.self, forKey: .data)
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "image/jpeg"
        self.fileName = nil
    }

    public func asMessageAttachment() -> MessageAttachment {
        MessageAttachment(type: type, data: data, mimeType: mimeType, name: fileName)
    }
}

public struct UploadedFileResult: Codable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let size: Int?

    public init(name: String, path: String, size: Int? = nil) {
        self.name = name
        self.path = path
        self.size = size
    }
}

public struct ChatMessage: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let chatJid: String
    public let sender: String
    public let senderName: String
    public let content: String
    public let timestamp: String
    public let isFromMe: Bool
    public let turnId: String?
    public let hasTrace: Bool?
    public let deliveryStatus: String?
    public let deliveryMode: String?
    public let deliveryUpdatedAt: String?
    public let deliveryRunId: String?
    public let sourceKind: String?
    public let steps: [StreamingStep]?
    public let attachments: [MessageAttachment]?

    enum CodingKeys: String, CodingKey {
        case id, sender, content, timestamp, steps, attachments
        case chatJid = "chat_jid"
        case senderName = "sender_name"
        case isFromMe = "is_from_me"
        case turnId = "turn_id"
        case hasTrace = "has_trace"
        case deliveryStatus = "delivery_status"
        case deliveryMode = "delivery_mode"
        case deliveryUpdatedAt = "delivery_updated_at"
        case deliveryRunId = "delivery_run_id"
        case sourceKind = "source_kind"
    }

    public init(
        id: String,
        chatJid: String,
        sender: String,
        senderName: String,
        content: String,
        timestamp: String,
        isFromMe: Bool,
        turnId: String? = nil,
        hasTrace: Bool? = nil,
        deliveryStatus: String? = nil,
        deliveryMode: String? = nil,
        deliveryUpdatedAt: String? = nil,
        deliveryRunId: String? = nil,
        sourceKind: String? = nil,
        steps: [StreamingStep]? = nil,
        attachments: [MessageAttachment]? = nil
    ) {
        self.id = id
        self.chatJid = chatJid
        self.sender = sender
        self.senderName = senderName
        self.content = content
        self.timestamp = timestamp
        self.isFromMe = isFromMe
        self.turnId = turnId
        self.hasTrace = hasTrace
        self.deliveryStatus = deliveryStatus
        self.deliveryMode = deliveryMode
        self.deliveryUpdatedAt = deliveryUpdatedAt
        self.deliveryRunId = deliveryRunId
        self.sourceKind = sourceKind
        self.steps = steps
        self.attachments = attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        chatJid = try container.decode(String.self, forKey: .chatJid)
        sender = try container.decode(String.self, forKey: .sender)
        senderName = try container.decode(String.self, forKey: .senderName)
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        timestamp = try container.decode(String.self, forKey: .timestamp)
        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .isFromMe) {
            isFromMe = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .isFromMe) {
            isFromMe = intVal != 0
        } else {
            isFromMe = false
        }
        turnId = try container.decodeIfPresent(String.self, forKey: .turnId)
        if let boolVal = try? container.decodeIfPresent(Bool.self, forKey: .hasTrace) {
            hasTrace = boolVal
        } else if let intVal = try? container.decodeIfPresent(Int.self, forKey: .hasTrace) {
            hasTrace = intVal != 0
        } else {
            hasTrace = nil
        }
        deliveryStatus = try container.decodeIfPresent(String.self, forKey: .deliveryStatus)
        deliveryMode = try container.decodeIfPresent(String.self, forKey: .deliveryMode)
        deliveryUpdatedAt = try container.decodeIfPresent(String.self, forKey: .deliveryUpdatedAt)
        deliveryRunId = try container.decodeIfPresent(String.self, forKey: .deliveryRunId)
        sourceKind = try container.decodeIfPresent(String.self, forKey: .sourceKind)
        steps = try container.decodeIfPresent([StreamingStep].self, forKey: .steps)

        // HappyClaw server stores `attachments` as a JSON-encoded string in SQLite & REST/WS payloads,
        // while optimistic/local payloads may encode it directly as a JSON array. Support both.
        if let decodedArray = try? container.decodeIfPresent([MessageAttachment].self, forKey: .attachments),
           !decodedArray.isEmpty {
            attachments = decodedArray
        } else if let rawString = try? container.decodeIfPresent(String.self, forKey: .attachments),
                  !rawString.isEmpty,
                  let data = rawString.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([MessageAttachment].self, from: data),
                  !parsed.isEmpty {
            attachments = parsed
        } else {
            attachments = nil
        }
    }

    /// Queued/promoting/cancelled/subsumed user follow-ups stay in the composer queue dock
    /// rather than appearing prematurely in the durable chat transcript (1:1 with Web `message-timeline.ts`).
    public var isHiddenFollowUpInTimeline: Bool {
        guard !isFromMe, let status = deliveryStatus else { return false }
        return status == "queued" || status == "promoting" || status == "cancelled" || status == "subsumed"
    }

    /// Released follow-ups take their execution timestamp so they appear immediately after the prior answer.
    public var displayTimestamp: String {
        if !isFromMe, deliveryStatus == "released", let updated = deliveryUpdatedAt, !updated.isEmpty {
            return updated
        }
        return timestamp
    }
}

public enum FollowUpMode: String, Codable, Sendable {
    case queue
    case steer
}

public enum FollowUpQueueAction: String, Codable, Sendable {
    case steer
    case cancel
    case edit
    case moveUp = "move_up"
    case moveDown = "move_down"
    case interruptAndRun = "interrupt_and_run"
}

public struct QueuedFollowUp: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let chatJid: String
    public let sender: String
    public let senderName: String
    public let content: String
    public let timestamp: String
    public let deliveryStatus: String
    public let deliveryMode: String?
    public let deliveryUpdatedAt: String?
    public let attachments: [MessageAttachment]?

    enum CodingKeys: String, CodingKey {
        case id, sender, content, timestamp, attachments
        case chatJid = "chat_jid"
        case senderName = "sender_name"
        case deliveryStatus = "delivery_status"
        case deliveryMode = "delivery_mode"
        case deliveryUpdatedAt = "delivery_updated_at"
    }

    public init(
        id: String,
        chatJid: String,
        sender: String,
        senderName: String,
        content: String,
        timestamp: String,
        deliveryStatus: String = "queued",
        deliveryMode: String? = "queue",
        deliveryUpdatedAt: String? = nil,
        attachments: [MessageAttachment]? = nil
    ) {
        self.id = id
        self.chatJid = chatJid
        self.sender = sender
        self.senderName = senderName
        self.content = content
        self.timestamp = timestamp
        self.deliveryStatus = deliveryStatus
        self.deliveryMode = deliveryMode
        self.deliveryUpdatedAt = deliveryUpdatedAt
        self.attachments = attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        chatJid = try container.decodeIfPresent(String.self, forKey: .chatJid) ?? ""
        sender = try container.decodeIfPresent(String.self, forKey: .sender) ?? ""
        senderName = try container.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp) ?? ""
        deliveryStatus = try container.decodeIfPresent(String.self, forKey: .deliveryStatus) ?? "queued"
        deliveryMode = try container.decodeIfPresent(String.self, forKey: .deliveryMode)
        deliveryUpdatedAt = try container.decodeIfPresent(String.self, forKey: .deliveryUpdatedAt)

        if let decodedArray = try? container.decodeIfPresent([MessageAttachment].self, forKey: .attachments),
           !decodedArray.isEmpty {
            attachments = decodedArray
        } else if let rawString = try? container.decodeIfPresent(String.self, forKey: .attachments),
                  !rawString.isEmpty,
                  let data = rawString.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([MessageAttachment].self, from: data),
                  !parsed.isEmpty {
            attachments = parsed
        } else {
            attachments = nil
        }
    }

    public var isPromoting: Bool {
        deliveryStatus == "promoting"
    }
}

public struct FollowUpTransition: Codable, Sendable, Equatable {
    public let id: String
    public let deliveryStatus: String
    public let deliveryRunId: String?
    public let deliveryUpdatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case deliveryStatus = "delivery_status"
        case deliveryRunId = "delivery_run_id"
        case deliveryUpdatedAt = "delivery_updated_at"
    }

    public init(
        id: String,
        deliveryStatus: String,
        deliveryRunId: String? = nil,
        deliveryUpdatedAt: String
    ) {
        self.id = id
        self.deliveryStatus = deliveryStatus
        self.deliveryRunId = deliveryRunId
        self.deliveryUpdatedAt = deliveryUpdatedAt
    }
}

public struct FollowUpActionResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let message: String?
    public let error: String?

    public init(ok: Bool, message: String? = nil, error: String? = nil) {
        self.ok = ok
        self.message = message
        self.error = error
    }
}

public struct ActiveRunEntry: Codable, Sendable, Equatable {
    public let chatJid: String
    public let runId: String
    public let startedAt: String?
    public let phase: String?

    public init(chatJid: String, runId: String, startedAt: String? = nil, phase: String? = nil) {
        self.chatJid = chatJid
        self.runId = runId
        self.startedAt = startedAt
        self.phase = phase
    }
}

public struct StreamSnapshotActiveTool: Sendable, Equatable {
    public let toolUseId: String
    public let toolName: String
    public let skillName: String?
    public let toolInputSummary: String?
    public let isNested: Bool

    public init(
        toolUseId: String,
        toolName: String,
        skillName: String? = nil,
        toolInputSummary: String? = nil,
        isNested: Bool = false
    ) {
        self.toolUseId = toolUseId
        self.toolName = toolName
        self.skillName = skillName
        self.toolInputSummary = toolInputSummary
        self.isNested = isNested
    }
}

public struct StreamSnapshotPayload: Sendable, Equatable {
    public let partialText: String
    public let thinkingText: String
    public let thinkingDurationMs: Int?
    public let thinkingStartedAt: TimeInterval?
    public let isThinking: Bool
    public let awaitingModel: Bool
    public let activeTools: [StreamSnapshotActiveTool]
    public let systemStatus: String?
    public let turnId: String?
    public let progress: [String]

    public init(
        partialText: String = "",
        thinkingText: String = "",
        thinkingDurationMs: Int? = nil,
        thinkingStartedAt: TimeInterval? = nil,
        isThinking: Bool = false,
        awaitingModel: Bool = false,
        activeTools: [StreamSnapshotActiveTool] = [],
        systemStatus: String? = nil,
        turnId: String? = nil,
        progress: [String] = []
    ) {
        self.partialText = partialText
        self.thinkingText = thinkingText
        self.thinkingDurationMs = thinkingDurationMs
        self.thinkingStartedAt = thinkingStartedAt
        self.isThinking = isThinking
        self.awaitingModel = awaitingModel
        self.activeTools = activeTools
        self.systemStatus = systemStatus
        self.turnId = turnId
        self.progress = progress
    }
}

public struct TurnTraceEventRecord: Codable, Sendable, Equatable {
    public let id: String?
    public let kind: String?
    public let at: TimeInterval?
    public let timestamp: TimeInterval?
    public let text: String?
    public let title: String?
    public let toolName: String?
    public let skillName: String?
    public let summary: String?
    public let detail: String?
    public let resultPreview: String?
    public let taskId: String?
    public let toolUseId: String?
    public let isError: Bool?
    public let status: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, at, timestamp, text, title, summary, detail, status
        case taskId, toolUseId
        case toolName = "tool_name"
        case skillName = "skill_name"
        case resultPreview = "result_preview"
        case isError = "is_error"
    }
}

public struct TurnTraceData: Codable, Sendable, Equatable {
    public let turnId: String
    public let thinking: String?
    public let thinkingDurationMs: Int?
    public let steps: [StreamingStep]?
    public let trace: [TurnTraceEventRecord]?
    public let stepsDropped: Int?
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case thinking, steps, trace
        case turnId = "turn_id"
        case thinkingDurationMs = "thinking_duration_ms"
        case stepsDropped = "steps_dropped"
        case createdAt = "created_at"
    }

    public init(
        turnId: String,
        thinking: String? = nil,
        thinkingDurationMs: Int? = nil,
        steps: [StreamingStep]? = nil,
        trace: [TurnTraceEventRecord]? = nil,
        stepsDropped: Int? = nil,
        createdAt: String? = nil
    ) {
        self.turnId = turnId
        self.thinking = thinking
        self.thinkingDurationMs = thinkingDurationMs
        self.steps = steps
        self.trace = trace
        self.stepsDropped = stepsDropped
        self.createdAt = createdAt
    }

    /// Unified steps representation combining persisted `steps`, `thinking`, and fallback `trace` records.
    public var resolvedSteps: [StreamingStep] {
        var result = steps ?? []
        let trimmedThinking = thinking?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasThinkingStepWithText = result.contains {
            $0.kind == .thinking && !($0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if !trimmedThinking.isEmpty && !hasThinkingStepWithText {
            let synthetic = StreamingStep(
                id: "trace-thinking-\(turnId)",
                kind: .thinking,
                at: 0,
                endedAt: nil,
                status: .done,
                text: trimmedThinking,
                title: StreamTurnReducer.extractThinkingTitle(from: trimmedThinking),
                durationMs: thinkingDurationMs
            )
            result.insert(synthetic, at: 0)
        } else if result.isEmpty, let duration = thinkingDurationMs, duration > 0 {
            result.append(
                StreamingStep(
                    id: "trace-thinking-summary-\(turnId)",
                    kind: .thinking,
                    at: 0,
                    endedAt: nil,
                    status: .done,
                    text: nil,
                    title: nil,
                    durationMs: duration
                )
            )
        }

        if result.isEmpty, let traceRecords = trace, !traceRecords.isEmpty {
            for (idx, record) in traceRecords.enumerated() {
                let kind: StepKind
                switch record.kind {
                case "thinking": kind = .thinking
                case "task", "subagent": kind = .task
                case "text", "commentary", "progress": kind = .text
                default: kind = .tool
                }
                let effectiveAt = record.at ?? record.timestamp ?? Double(idx)
                result.append(
                    StreamingStep(
                        id: record.id ?? "trace-\(idx)",
                        kind: kind,
                        at: effectiveAt,
                        endedAt: effectiveAt,
                        status: record.isError == true ? .error : .done,
                        text: record.text,
                        title: record.title,
                        toolUseId: record.toolUseId,
                        toolName: record.toolName,
                        skillName: record.skillName,
                        summary: record.summary,
                        resultPreview: record.resultPreview ?? record.detail,
                        taskId: record.taskId
                    )
                )
            }
        }
        return result
    }
}

public struct MessageCreateResponse: Codable, Sendable {
    public let success: Bool?
    public let messageId: String?
    public let timestamp: String?
    public let disposition: String?
    public let runId: String?
    public let deduplicated: Bool?
    public let cleared: Bool?
}

public struct ContextUsage: Codable, Sendable, Equatable {
    public let usedTokens: Int?
    public let contextWindow: Int?
    public let percentage: Double?

    public init(usedTokens: Int? = nil, contextWindow: Int? = nil, percentage: Double? = nil) {
        self.usedTokens = usedTokens
        self.contextWindow = contextWindow
        self.percentage = percentage
    }
}

public struct WorkspaceFileEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let type: String
    public let size: Int?
    public let modifiedAt: String?

    public var isDirectory: Bool { type == "directory" }

    public init(
        name: String,
        path: String,
        type: String,
        size: Int? = nil,
        modifiedAt: String? = nil
    ) {
        self.name = name
        self.path = path
        self.type = type
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct SessionModelSummary: Sendable, Equatable {
    public let modelConfigId: String?
    public let connectionName: String?
    public let model: String
    public let effort: String?
    public let isCustomSelection: Bool

    public init(
        modelConfigId: String? = nil,
        connectionName: String?,
        model: String,
        effort: String? = nil,
        isCustomSelection: Bool = false
    ) {
        self.modelConfigId = modelConfigId
        self.connectionName = connectionName
        self.model = model
        self.effort = effort
        self.isCustomSelection = isCustomSelection
    }
}

// MARK: - Helpers

public enum SessionAddress {
    public static func runtimeJid(workspaceJid: String, sessionId: String) -> String {
        "\(workspaceJid)#agent:\(sessionId)"
    }

    public static func split(_ runtimeJid: String) -> (workspaceJid: String, sessionId: String?) {
        guard let range = runtimeJid.range(of: "#agent:") else {
            return (runtimeJid, nil)
        }
        let workspace = String(runtimeJid[..<range.lowerBound])
        let session = String(runtimeJid[range.upperBound...])
        return (workspace, session.isEmpty ? nil : session)
    }
}
