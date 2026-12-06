import Foundation
import HappyClawKit

/// Kept separately from server messages and persisted in the local Outbox so reconnect
/// hydration or app restarts cannot discard an unconfirmed send or mint a duplicate ID.
public struct PendingOutgoingMessage: Identifiable, Sendable {
    public let id: String
    public let sessionKey: String
    public let content: String
    public let attachments: [OutgoingImageAttachment]
    public let mode: FollowUpMode
    public let timestamp: String
    public let createdAt: Date
    public var error: String?
    public var isSending: Bool
    public var autoRetryCount: Int
    public var canAutoRetry: Bool
    public var isWaitingAutoRetry: Bool
    var quotedReply: ChatMessage? = nil
    var draftText: String? = nil
    var draftUpdatedAt: TimeInterval? = nil
    var originWindow: UUID? = nil

    public init(
        id: String,
        sessionKey: String,
        content: String,
        attachments: [OutgoingImageAttachment],
        mode: FollowUpMode,
        timestamp: String,
        createdAt: Date = Date(),
        error: String? = nil,
        isSending: Bool,
        autoRetryCount: Int = 0,
        canAutoRetry: Bool = true,
        isWaitingAutoRetry: Bool = false,
        quotedReply: ChatMessage? = nil,
        draftText: String? = nil,
        draftUpdatedAt: TimeInterval? = nil,
        originWindow: UUID? = nil
    ) {
        self.id = id
        self.sessionKey = sessionKey
        self.content = content
        self.attachments = attachments
        self.mode = mode
        self.timestamp = timestamp
        self.createdAt = createdAt
        self.error = error
        self.isSending = isSending
        self.autoRetryCount = autoRetryCount
        self.canAutoRetry = canAutoRetry
        self.isWaitingAutoRetry = isWaitingAutoRetry
        self.quotedReply = quotedReply
        self.draftText = draftText
        self.draftUpdatedAt = draftUpdatedAt
        self.originWindow = originWindow
    }

    func message(sender: String, senderName: String) -> ChatMessage {
        ChatMessage(id: id, chatJid: sessionKey, sender: sender, senderName: senderName,
                    content: content, timestamp: timestamp, isFromMe: false,
                    deliveryStatus: (isSending || isWaitingAutoRetry) ? "sending" : "failed",
                    attachments: attachments.isEmpty ? nil : attachments.map { $0.asMessageAttachment() })
    }
}
