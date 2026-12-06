import Foundation
import HappyClawKit

/// Durable, identity-scoped on-disk Outbox for unconfirmed outgoing chat messages.
///
/// Design invariants:
/// - Persisted *before* launching `POST /api/messages` so an app crash/kill mid-flight
///   preserves the original `clientMessageId` for idempotent replay after restart.
/// - Deleted immediately once the server confirms receipt (steady-state footprint = 0 bytes).
/// - Attachment payloads are externalized to sibling files and garbage-collected on every
///   load/save so `outbox.json` stays tiny and disk usage remains bounded.
/// - Entries older than HappyClaw's 24h `web_message_dedup` window are never auto-replayed
///   silently after a restart; entries older than 7 days are pruned automatically.
public enum HCMessageOutboxStore {
    /// Matches HappyClaw server `WEB_MESSAGE_DEDUP_TTL_MS` (24 hours).
    public static let serverDedupWindow: TimeInterval = 24 * 60 * 60
    /// Hard retention ceiling so abandoned failed entries never linger indefinitely.
    public static let retentionTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Per-account cap on persisted pending entries.
    public static let maxEntriesPerIdentity: Int = 50

    private static let ioQueue = DispatchQueue(label: "io.happyclaw.ios.message-outbox", qos: .userInitiated)
    private static let manifestFilename = "outbox.json"
    private static let attachmentsDirName = "attachments"

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .deferredToDate
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            // Version 1 originally stored dates as whole-second ISO 8601 strings.
            let text = try value.decode(String.self)
            guard let date = ISO8601DateFormatter().date(from: text) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid outbox date")
            }
            return date
        }
        return dec
    }()

    private struct Manifest: Codable {
        let version: Int
        let items: [PersistedItem]
    }

    private struct PersistedAttachment: Codable {
        let id: String
        let type: String
        let mimeType: String
        let fileName: String?
        let fileKey: String
    }

    private struct PersistedQuote: Codable {
        let id: String
        let chatJid: String
        let sender: String
        let senderName: String
        let content: String
        let timestamp: String
        let isFromMe: Bool

        init(from message: ChatMessage) {
            self.id = message.id
            self.chatJid = message.chatJid
            self.sender = message.sender
            self.senderName = message.senderName
            self.content = message.content
            self.timestamp = message.timestamp
            self.isFromMe = message.isFromMe
        }

        func asChatMessage() -> ChatMessage {
            ChatMessage(
                id: id,
                chatJid: chatJid,
                sender: sender,
                senderName: senderName,
                content: content,
                timestamp: timestamp,
                isFromMe: isFromMe
            )
        }
    }

    private struct PersistedItem: Codable {
        let id: String
        let sessionKey: String
        let content: String
        let attachments: [PersistedAttachment]
        let mode: FollowUpMode
        let timestamp: String
        let createdAt: Date
        let error: String?
        let wasSending: Bool
        let autoRetryCount: Int
        let canAutoRetry: Bool
        let draftText: String?
        let draftUpdatedAt: TimeInterval?
        let quotedReply: PersistedQuote?
    }

    private static func safeFileComponent(_ raw: String) -> String {
        let filtered = String(raw.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return filtered.isEmpty ? "item" : String(filtered.prefix(96))
    }

    /// Loads persisted pending messages for an account directory, normalizing interrupted
    /// in-flight sends, enforcing the 24h auto-retry window, and pruning expired records
    /// and orphan attachment files.
    public static func load(in directory: URL?, now: Date = Date()) throws -> [PendingOutgoingMessage] {
        guard let directory else { return [] }
        return try ioQueue.sync {
            let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
            let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
            let data: Data
            do {
                data = try Data(contentsOf: manifestURL)
            } catch CocoaError.fileReadNoSuchFile {
                try? FileManager.default.removeItem(at: attachmentsDir)
                return []
            }
            let manifest = try decoder.decode(Manifest.self, from: data)

            var loaded: [PendingOutgoingMessage] = []
            var referencedFiles: Set<String> = []
            var needsRewrite = false

            for entry in manifest.items {
                if now.timeIntervalSince(entry.createdAt) >= retentionTTL {
                    needsRewrite = true
                    continue
                }

                var restoredAttachments: [OutgoingImageAttachment] = []
                for ref in entry.attachments {
                    let fileURL = attachmentsDir.appendingPathComponent(ref.fileKey, isDirectory: false)
                    let b64 = try String(contentsOf: fileURL, encoding: .utf8)
                    guard !b64.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    referencedFiles.insert(ref.fileKey)
                    restoredAttachments.append(
                        OutgoingImageAttachment(
                            id: ref.id,
                            type: ref.type,
                            data: b64,
                            mimeType: ref.mimeType,
                            fileName: ref.fileName
                        )
                    )
                }
                let withinDedupWindow = now.timeIntervalSince(entry.createdAt) < serverDedupWindow
                let canAutoRetry: Bool
                let restoredError: String?
                if !withinDedupWindow {
                    canAutoRetry = false
                    restoredError = "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
                } else if entry.wasSending {
                    canAutoRetry = true
                    restoredError = "上次发送中断，正在确认并重发（已保留原消息编号避免重复）。"
                } else {
                    canAutoRetry = entry.canAutoRetry
                    restoredError = entry.error
                }

                loaded.append(
                    PendingOutgoingMessage(
                        id: entry.id,
                        sessionKey: entry.sessionKey,
                        content: entry.content,
                        attachments: restoredAttachments,
                        mode: entry.mode,
                        timestamp: entry.timestamp,
                        createdAt: entry.createdAt,
                        error: restoredError,
                        isSending: false,
                        autoRetryCount: 0,
                        canAutoRetry: canAutoRetry,
                        isWaitingAutoRetry: false,
                        quotedReply: entry.quotedReply?.asChatMessage(),
                        draftText: entry.draftText,
                        draftUpdatedAt: entry.draftUpdatedAt,
                        originWindow: nil
                    )
                )
            }

            if loaded.count > maxEntriesPerIdentity {
                loaded.sort { ($0.createdAt, $0.timestamp, $0.id) < ($1.createdAt, $1.timestamp, $1.id) }
                loaded = Array(loaded.suffix(maxEntriesPerIdentity))
                needsRewrite = true
            }

            if loaded.isEmpty {
                try? FileManager.default.removeItem(at: manifestURL)
                try? FileManager.default.removeItem(at: attachmentsDir)
            } else if needsRewrite {
                try? writeManifestSync(loaded, in: directory)
            } else {
                pruneOrphanAttachments(in: attachmentsDir, keeping: referencedFiles)
            }
            return loaded
        }
    }

    /// Synchronously persists the current outbox state so an immediate crash or termination
    /// after launching a network request never loses the `clientMessageId`.
    @discardableResult
    public static func saveSync(_ items: [PendingOutgoingMessage], in directory: URL?) -> Bool {
        guard let directory, items.count <= maxEntriesPerIdentity else { return false }
        return ioQueue.sync {
            do {
                try writeManifestSync(items, in: directory)
                return true
            } catch {
                return false
            }
        }
    }

    /// Removes all persisted outbox files for an identity (used on explicit sign-out / unauthorized).
    public static func clear(in directory: URL?) {
        guard let directory else { return }
        ioQueue.sync {
            let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
            let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
            try? FileManager.default.removeItem(at: manifestURL)
            try? FileManager.default.removeItem(at: attachmentsDir)
            if let remaining = try? FileManager.default.contentsOfDirectory(atPath: directory.path), remaining.isEmpty {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    private static func writeManifestSync(_ items: [PendingOutgoingMessage], in directory: URL) throws {
        let fm = FileManager.default
        let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
        let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)

        guard !items.isEmpty else {
            if fm.fileExists(atPath: manifestURL.path) { try fm.removeItem(at: manifestURL) }
            try? fm.removeItem(at: attachmentsDir)
            return
        }

        let ordered = items.sorted { ($0.createdAt, $0.timestamp, $0.id) < ($1.createdAt, $1.timestamp, $1.id) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var persistedItems: [PersistedItem] = []
        persistedItems.reserveCapacity(ordered.count)
        var referencedFiles: Set<String> = []

        for item in ordered {
            var refs: [PersistedAttachment] = []
            if !item.attachments.isEmpty {
                try fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
                for (index, att) in item.attachments.enumerated() {
                    let fileKey = "\(safeFileComponent(item.id))_\(index)_\(safeFileComponent(att.id)).b64"
                    let fileURL = attachmentsDir.appendingPathComponent(fileKey, isDirectory: false)
                    if !fm.fileExists(atPath: fileURL.path) {
                        try Data(att.data.utf8).write(to: fileURL, options: .atomic)
                    }
                    referencedFiles.insert(fileKey)
                    refs.append(
                        PersistedAttachment(
                            id: att.id,
                            type: att.type,
                            mimeType: att.mimeType,
                            fileName: att.fileName,
                            fileKey: fileKey
                        )
                    )
                }
            }

            persistedItems.append(
                PersistedItem(
                    id: item.id,
                    sessionKey: item.sessionKey,
                    content: item.content,
                    attachments: refs,
                    mode: item.mode,
                    timestamp: item.timestamp,
                    createdAt: item.createdAt,
                    error: item.error,
                    wasSending: item.isSending,
                    autoRetryCount: item.autoRetryCount,
                    canAutoRetry: item.canAutoRetry,
                    draftText: item.draftText,
                    draftUpdatedAt: item.draftUpdatedAt,
                    quotedReply: item.quotedReply.map(PersistedQuote.init(from:))
                )
            )
        }

        let manifest = Manifest(version: 1, items: persistedItems)
        let encoded = try encoder.encode(manifest)
        if (try? Data(contentsOf: manifestURL)) != encoded {
            try encoded.write(to: manifestURL, options: .atomic)
        }

        // The previous manifest owns its files until the atomic replacement succeeds.
        if referencedFiles.isEmpty {
            try? fm.removeItem(at: attachmentsDir)
        } else {
            pruneOrphanAttachments(in: attachmentsDir, keeping: referencedFiles)
        }
    }

    private static func pruneOrphanAttachments(in attachmentsDir: URL, keeping referencedFiles: Set<String>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: attachmentsDir.path) else { return }
        for name in entries where !referencedFiles.contains(name) {
            try? fm.removeItem(at: attachmentsDir.appendingPathComponent(name, isDirectory: false))
        }
    }
}
