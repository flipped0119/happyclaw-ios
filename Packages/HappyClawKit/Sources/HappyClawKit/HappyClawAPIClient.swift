import Foundation

public enum HappyClawAPIError: LocalizedError, Sendable {
    case invalidBaseURL
    case unauthorized
    case serverError(status: Int, message: String, code: String?)
    case decodingError(String)
    case missingSessionToken

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "服务器地址无效，请输入完整的 http(s):// 地址。"
        case .unauthorized:
            return "登录已失效，请重新登录。"
        case let .serverError(status, message, _):
            return message.isEmpty ? "服务器返回错误 (\(status))" : message
        case let .decodingError(detail):
            return "数据解析失败：\(detail)"
        case .missingSessionToken:
            return "已收到登录响应，但未获取到会话凭证。请检查反向代理是否透传了 Set-Cookie 头，或升级至支持 Bearer Token 的 HappyClaw 服务端。"
        }
    }
}

public actor HappyClawAPIClient {
    /// Dedicated pooled session tuned for HTTP/2 multiplexing, long-lived keep-alive,
    /// multipath Wi-Fi/Cellular handover, and persistent disk/memory caching.
    /// HTTP/1.1 pipelining is intentionally disabled to avoid head-of-line stalls on reverse proxies.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 12
        // Keep HTTP/1.1 pipelining off to prevent proxy head-of-line stalls; URLSession still negotiates HTTP/2 & HTTP/3 multiplexing.
        config.httpShouldUsePipelining = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .useProtocolCachePolicy
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.networkServiceType = .responsiveData
        config.urlCache = URLCache(
            memoryCapacity: 24 * 1024 * 1024,
            diskCapacity: 120 * 1024 * 1024,
            directory: nil
        )
        #if os(iOS)
        config.multipathServiceType = .handover
        config.shouldUseExtendedBackgroundIdleMode = true
        #endif
        return URLSession(configuration: config)
    }()

    private struct WireResponse: Sendable {
        let data: Data
        let http: HTTPURLResponse
    }

    private struct CachedGETResponse {
        let data: Data
        let http: HTTPURLResponse
        let expiresAt: Date
    }

    private struct ETagCacheEntry {
        let etag: String
        let data: Data
        let http: HTTPURLResponse
    }

    public let baseURL: URL
    private var sessionToken: String?
    private let session: URLSession
    private let decoder: JSONDecoder
    private let enableResponseCache: Bool
    private var inFlightGets: [String: Task<WireResponse, any Error>] = [:]
    private var responseCache: [String: CachedGETResponse] = [:]
    private var responseCacheOrder: [String] = []
    private var etagCache: [String: ETagCacheEntry] = [:]
    private var etagCacheOrder: [String] = []
    private static let maxResponseCacheEntries = 64
    var supportsSessionHydration: Bool?
    var hydrationForbiddenWorkspaces: Set<String> = []

    public init(
        baseURL: URL,
        sessionToken: String? = nil,
        session: URLSession = HappyClawAPIClient.defaultSession,
        enableResponseCache: Bool? = nil
    ) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.session = session
        self.decoder = JSONDecoder()
        // Enable short-TTL read-through memory cache by default on the real pooled session;
        // custom injected test sessions opt in explicitly so mock sequences stay deterministic.
        self.enableResponseCache = enableResponseCache ?? (session === Self.defaultSession)
    }

    public func setSessionToken(_ token: String?) {
        self.sessionToken = token
        hydrationForbiddenWorkspaces.removeAll()
        clearResponseCache()
    }

    public func clearResponseCache() {
        responseCache.removeAll()
        responseCacheOrder.removeAll()
        etagCache.removeAll()
        etagCacheOrder.removeAll()
    }

    public func currentSessionToken() -> String? {
        sessionToken
    }

    // MARK: - Auth

    public func authStatus() async throws -> AuthStatusResponse {
        try await request("GET", path: "/api/auth/status", authenticated: false)
    }

    public func login(username: String, password: String) async throws -> LoginOutcome {
        struct LoginBody: Encodable {
            let username: String
            let password: String
        }
        struct LoginRaw: Decodable {
            let success: Bool?
            let user: UserPublic?
            let session_token: String?
            let mfa_required: Bool?
            let challenge: String?
        }

        let (raw, http): (LoginRaw, HTTPURLResponse) = try await requestWithResponse(
            "POST",
            path: "/api/auth/login",
            body: LoginBody(username: username, password: password),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )

        if raw.mfa_required == true, let challenge = raw.challenge {
            return .mfaRequired(challenge: challenge)
        }
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("缺少用户信息")
        }
        let token: String
        if let bearer = raw.session_token, !bearer.isEmpty {
            token = bearer
        } else if let cookieToken = Self.extractSessionCookieToken(from: http, url: baseURL) {
            token = cookieToken
        } else {
            throw HappyClawAPIError.missingSessionToken
        }
        sessionToken = token
        return .authenticated(user: user, sessionToken: token)
    }

    public func verifyTwoFactor(challenge: String, code: String) async throws -> (user: UserPublic, sessionToken: String) {
        struct VerifyBody: Encodable {
            let challenge: String
            let code: String
        }
        struct VerifyRaw: Decodable {
            let user: UserPublic?
            let session_token: String?
        }

        let (raw, http): (VerifyRaw, HTTPURLResponse) = try await requestWithResponse(
            "POST",
            path: "/api/auth/login/2fa",
            body: VerifyBody(challenge: challenge, code: code),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("缺少用户信息")
        }
        let token: String
        if let bearer = raw.session_token, !bearer.isEmpty {
            token = bearer
        } else if let cookieToken = Self.extractSessionCookieToken(from: http, url: baseURL) {
            token = cookieToken
        } else {
            throw HappyClawAPIError.missingSessionToken
        }
        sessionToken = token
        return (user, token)
    }

    public func me() async throws -> MeResponse {
        try await request("GET", path: "/api/auth/me")
    }

    public func logout() async throws {
        let _: EmptyJSON = try await request("POST", path: "/api/auth/logout")
        sessionToken = nil
    }

    // MARK: - Workspaces & Sessions

    public func fetchWorkspaces() async throws -> [WorkspaceGroup] {
        try await fetchWorkspacesWithSessions(includeSessions: false).workspaces
    }

    /// Fetch workspaces and (when supported by the server) all workspace sessions in a single
    /// `GET /api/groups?include_sessions=1` round trip. Older servers simply ignore the query
    /// parameter and return `sessionsByWorkspace == nil`, allowing callers to fall back seamlessly.
    public func fetchWorkspacesWithSessions(
        includeSessions: Bool = true
    ) async throws -> (workspaces: [WorkspaceGroup], sessionsByWorkspace: [String: [SessionInfo]]?) {
        struct RawGroup: Decodable {
            let name: String
            let folder: String
            let added_at: String?
            let interaction_mode: String?
            let work_mode: String?
            let kind: String?
            let is_home: Bool?
            let is_my_home: Bool?
            let execution_mode: String?
            let agent_profile_name: String?
            let agent_profile_avatar_emoji: String?
            let pinned_at: String?
            let lastMessageTime: String?
            let read_only: Bool?
            let custom_cwd: String?
            let can_modify: Bool?
            let canModify: Bool?
            let is_owner: Bool?
            let isOwner: Bool?
            let owner_id: String?
            let ownerId: String?
        }
        struct GroupsEnvelope: Decodable {
            let groups: [String: RawGroup]
            let sessions_by_group: [String: [SessionInfo]]?
        }

        let queryItems = includeSessions ? [URLQueryItem(name: "include_sessions", value: "1")] : []
        let envelope: GroupsEnvelope = try await request("GET", path: "/api/groups", queryItems: queryItems)
        let sortedWorkspaces = envelope.groups.map { jid, raw in
            WorkspaceGroup(
                jid: jid,
                name: raw.name,
                folder: raw.folder,
                addedAt: raw.added_at,
                interactionMode: raw.interaction_mode,
                workMode: raw.work_mode,
                kind: raw.kind,
                isHome: raw.is_home,
                isMyHome: raw.is_my_home,
                executionMode: raw.execution_mode,
                agentProfileName: raw.agent_profile_name,
                agentProfileAvatarEmoji: raw.agent_profile_avatar_emoji,
                pinnedAt: raw.pinned_at,
                lastMessageTime: raw.lastMessageTime,
                readOnly: raw.read_only,
                customCwd: raw.custom_cwd,
                canModify: raw.can_modify ?? raw.canModify,
                isOwner: raw.is_owner ?? raw.isOwner,
                ownerId: raw.owner_id ?? raw.ownerId
            )
        }
        .sorted { lhs, rhs in
            if (lhs.isMyHome == true) != (rhs.isMyHome == true) {
                return lhs.isMyHome == true
            }
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned
            }
            if lhs.isPinned && rhs.isPinned {
                let lp = lhs.pinnedAt ?? ""
                let rp = rhs.pinnedAt ?? ""
                if lp != rp { return lp > rp }
            }
            return (lhs.lastMessageTime ?? "") > (rhs.lastMessageTime ?? "")
        }

        let bundledSessions = envelope.sessions_by_group?.mapValues { SessionOrdering.sort($0) }
        return (sortedWorkspaces, bundledSessions)
    }

    /// Pin or unpin a workspace for the current user (`PATCH /api/groups/:jid`).
    @discardableResult
    public func setWorkspacePinned(workspaceJid: String, pinned: Bool) async throws -> String? {
        struct PinBody: Encodable {
            let is_pinned: Bool
        }
        struct PinResponse: Decodable {
            let pinned_at: String?
        }
        let encoded = encodePathSegment(workspaceJid)
        let response: PinResponse = try await request(
            "PATCH",
            path: "/api/groups/\(encoded)",
            body: PinBody(is_pinned: pinned)
        )
        return response.pinned_at
    }

    /// Pin or unpin a session for the current user (`PATCH /api/groups/:jid/sessions/:sessionId`).
    @discardableResult
    public func setSessionPinned(workspaceJid: String, sessionId: String, pinned: Bool) async throws -> String? {
        struct PinBody: Encodable {
            let pinned: Bool
        }
        struct PinResponse: Decodable {
            let success: Bool?
            let pinned_at: String?
        }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let response: PinResponse = try await request(
            "PATCH",
            path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)",
            body: PinBody(pinned: pinned)
        )
        return response.pinned_at
    }

    public struct SessionsPage: Sendable, Equatable {
        public let sessions: [SessionInfo]
        public let total: Int
        public let hasMore: Bool

        public init(sessions: [SessionInfo], total: Int, hasMore: Bool) {
            self.sessions = sessions
            self.total = total
            self.hasMore = hasMore
        }
    }

    public func fetchSessions(
        workspaceJid: String,
        limit: Int? = nil,
        offset: Int? = nil
    ) async throws -> [SessionInfo] {
        try await fetchSessionsPage(workspaceJid: workspaceJid, limit: limit, offset: offset).sessions
    }

    public func fetchSessionsPage(
        workspaceJid: String,
        limit: Int? = nil,
        offset: Int? = nil
    ) async throws -> SessionsPage {
        struct SessionsEnvelope: Decodable {
            let agents: [SessionInfo]?
            let sessions: [SessionInfo]?
            let total: Int?
            let hasMore: Bool?
            let has_more: Bool?
        }
        let encoded = encodePathSegment(workspaceJid)
        var queryItems: [URLQueryItem] = []
        if let limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let offset {
            queryItems.append(URLQueryItem(name: "offset", value: String(offset)))
        }
        let envelope: SessionsEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/agents",
            queryItems: queryItems
        )
        let rawItems = envelope.agents ?? envelope.sessions ?? []
        let items = SessionOrdering.sort(rawItems)
        return SessionsPage(
            sessions: items,
            total: envelope.total ?? items.count,
            hasMore: envelope.hasMore ?? envelope.has_more ?? false
        )
    }

    public func createSession(workspaceJid: String, name: String? = nil, model: ModelOptionItem? = nil, worktree: Bool = false) async throws -> SessionInfo {
        struct CreateBody: Encodable {
            let name: String?
            let modelConfigId: String?
            let model: String?
            let worktree: Bool
        }
        struct CreateEnvelope: Decodable {
            let session: SessionInfo?
            let agent: SessionInfo?
        }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = (trimmedName?.isEmpty == false) ? String(trimmedName!.prefix(40)) : nil
        let encoded = encodePathSegment(workspaceJid)
        let envelope: CreateEnvelope = try await request(
            "POST",
            path: "/api/groups/\(encoded)/sessions",
            body: CreateBody(name: normalizedName, modelConfigId: model?.modelConfigId, model: model?.model.isEmpty == false ? model?.model : nil, worktree: worktree)
        )
        guard let session = envelope.session ?? envelope.agent else {
            throw HappyClawAPIError.decodingError("新建会话响应缺少 session 字段")
        }
        return session
    }

    // MARK: - Messages & Control

    public func fetchMessages(
        workspaceJid: String,
        sessionId: String,
        limit: Int = 50,
        before: String? = nil
    ) async throws -> [ChatMessage] {
        try await fetchMessagesPage(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            limit: limit,
            before: before
        ).messages
    }

    public func fetchMessagesPage(
        workspaceJid: String,
        sessionId: String,
        limit: Int = 50,
        before: String? = nil
    ) async throws -> (messages: [ChatMessage], hasMore: Bool) {
        struct MessagesEnvelope: Decodable {
            let messages: [ChatMessage]
            let hasMore: Bool?
        }
        let encoded = encodePathSegment(workspaceJid)
        var query = [
            URLQueryItem(name: "agentId", value: sessionId),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        let envelope: MessagesEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/messages",
            queryItems: query
        )
        // HappyClaw /api/groups/:jid/messages returns newest-first for cursor pagination.
        // Normalize to chronological oldest-first order for chat rendering.
        let ordered: [ChatMessage]
        if envelope.messages.count >= 2,
           let first = envelope.messages.first,
           let last = envelope.messages.last,
           first.timestamp > last.timestamp {
            ordered = Array(envelope.messages.reversed())
        } else {
            ordered = envelope.messages
        }
        return (ordered, envelope.hasMore ?? false)
    }

    public func sendMessage(
        workspaceJid: String,
        sessionId: String,
        content: String,
        attachments: [OutgoingImageAttachment] = [],
        followUpBehavior: FollowUpMode = .queue,
        clientMessageId: String? = nil
    ) async throws -> MessageCreateResponse {
        struct SendBody: Encodable {
            let chatJid: String
            let agentId: String
            let content: String
            let attachments: [OutgoingImageAttachment]?
            let followUpBehavior: String
            let clientMessageId: String
        }
        let idempotencyKey = clientMessageId ?? UUID().uuidString.lowercased()
        let body = SendBody(
            chatJid: workspaceJid,
            agentId: sessionId,
            content: content,
            attachments: attachments.isEmpty ? nil : attachments,
            followUpBehavior: followUpBehavior.rawValue,
            clientMessageId: idempotencyKey
        )
        do {
            return try await request(
                "POST",
                path: "/api/messages",
                body: body
            )
        } catch let err as URLError where Self.isTransientNetworkError(err) {
            // Safe to retry once because HappyClaw deduplicates by `clientMessageId`.
            try? await Task.sleep(nanoseconds: 450_000_000)
            return try await request(
                "POST",
                path: "/api/messages",
                body: body
            )
        }
    }

    /// Download the full-resolution original binary payload of a message image attachment
    /// (`GET /api/groups/:jid/messages/:messageId/attachments/:index/original`).
    /// Server responds with `Cache-Control: private, max-age=31536000, immutable`, so URLCache
    /// retains it across app relaunches without re-fetching over mobile networks.
    public func fetchOriginalAttachment(
        chatJid: String,
        messageId: String,
        index: Int
    ) async throws -> Data {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HappyClawAPIError.invalidBaseURL
        }
        let rawBasePath = components.percentEncodedPath
        let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
        let encodedJid = encodePathSegment(chatJid)
        let encodedMsg = encodePathSegment(messageId)
        components.percentEncodedPath = basePath + "/api/groups/\(encodedJid)/messages/\(encodedMsg)/attachments/\(index)/original"
        guard let url = components.url else {
            throw HappyClawAPIError.invalidBaseURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 45
        urlRequest.httpShouldHandleCookies = false
        urlRequest.cachePolicy = .returnCacheDataElseLoad
        urlRequest.setValue("HappyClaw-iOS/0.4", forHTTPHeaderField: "User-Agent")
        if let sessionToken {
            Self.applyAuthHeader(token: sessionToken, to: &urlRequest)
        }

        let wire = try await Self.executeWireRequest(
            urlRequest,
            method: "GET",
            logTitle: "GET /attachments/\(index)/original",
            session: session
        )
        let data = wire.data
        let http = wire.http
        if http.statusCode == 401 {
            throw HappyClawAPIError.unauthorized
        }
        guard (200 ..< 300).contains(http.statusCode), !data.isEmpty else {
            throw HappyClawAPIError.serverError(
                status: http.statusCode,
                message: HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                code: nil
            )
        }
        return data
    }

    public func uploadWorkspaceFile(
        workspaceJid: String,
        fileName: String,
        data: Data,
        mimeType: String = "application/octet-stream",
        subpath: String = "",
        sessionId: String? = nil
    ) async throws -> [UploadedFileResult] {
        struct UploadEnvelope: Decodable {
            let files: [UploadedFileResult]?
        }
        let boundary = "HappyClawBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var body = Data()
        let safeName = fileName
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")

        if !subpath.isEmpty {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"path\"\r\n\r\n".utf8))
            body.append(Data("\(subpath)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"files\"; filename=\"\(safeName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let encoded = encodePathSegment(workspaceJid)
        var queryItems: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            queryItems.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        let envelope: UploadEnvelope = try await requestRawBody(
            "POST",
            path: "/api/groups/\(encoded)/files",
            queryItems: queryItems,
            bodyData: body,
            extraHeaders: ["Content-Type": "multipart/form-data; boundary=\(boundary)"]
        )
        return envelope.files ?? [UploadedFileResult(name: safeName, path: subpath.isEmpty ? safeName : "\(subpath)/\(safeName)", size: data.count)]
    }

    /// Precisely interrupts the active query of a single runtime session (`POST /api/groups/:runtimeJid/interrupt`)
    /// without killing the warm container or affecting sibling sessions in the same workspace.
    /// Returns `true` if an active query or armed retry was interrupted, `false` if already idle.
    @discardableResult
    public func interruptSession(workspaceJid: String, sessionId: String) async throws -> Bool {
        let runtimeJid = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let encoded = encodePathSegment(runtimeJid)
        let result: SessionInterruptResult = try await request(
            "POST",
            path: "/api/groups/\(encoded)/interrupt"
        )
        return result.interrupted
    }

    public func stopSession(workspaceJid: String, sessionId: String) async throws {
        _ = try await interruptSession(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    // MARK: - Turn Traces (Historical Thinking & Process Timeline)

    public func fetchTurnTrace(chatJid: String, turnId: String) async throws -> TurnTraceData {
        let encodedJid = encodePathSegment(chatJid)
        let encodedTurnId = encodePathSegment(turnId)
        let decoded: TurnTraceData = try await request(
            "GET",
            path: "/api/groups/\(encodedJid)/turn-traces/\(encodedTurnId)"
        )
        return decoded.withTurnId(turnId)
    }

    // MARK: - Follow-Ups Queue (1:1 with HappyClaw Web QueuedFollowUps)

    public func fetchFollowUps(chatJid: String) async throws -> [QueuedFollowUp] {
        struct FollowUpsEnvelope: Decodable {
            let items: [QueuedFollowUp]?
        }
        let envelope: FollowUpsEnvelope = try await request(
            "GET",
            path: "/api/follow-ups",
            queryItems: [URLQueryItem(name: "chatJid", value: chatJid)]
        )
        return envelope.items ?? []
    }

    public func actOnFollowUp(
        chatJid: String,
        messageId: String,
        action: FollowUpQueueAction,
        expectedRunId: String? = nil,
        content: String? = nil
    ) async throws -> FollowUpActionResponse {
        struct ActionBody: Encodable {
            let chatJid: String
            let action: String
            let expectedRunId: String?
            let content: String?
        }
        let encodedId = encodePathSegment(messageId)
        return try await request(
            "POST",
            path: "/api/follow-ups/\(encodedId)/action",
            body: ActionBody(
                chatJid: chatJid,
                action: action.rawValue,
                expectedRunId: expectedRunId,
                content: content
            )
        )
    }

    public func fetchContextUsage(workspaceJid: String, sessionId: String) async throws -> ContextUsage {
        let encoded = encodePathSegment(workspaceJid)
        return try await request(
            "GET",
            path: "/api/groups/\(encoded)/context-usage",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)]
        )
    }

    public func fetchFiles(workspaceJid: String, sessionId: String? = nil, subpath: String = "") async throws -> [WorkspaceFileEntry] {
        struct FilesEnvelope: Decodable {
            let files: [WorkspaceFileEntry]?
            let entries: [WorkspaceFileEntry]?
        }
        let encoded = encodePathSegment(workspaceJid)
        var items: [URLQueryItem] = []
        if let sessionId, !sessionId.isEmpty {
            items.append(URLQueryItem(name: "agentId", value: sessionId))
        }
        if !subpath.isEmpty {
            items.append(URLQueryItem(name: "path", value: subpath))
        }
        let envelope: FilesEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/files",
            queryItems: items
        )
        return envelope.files ?? envelope.entries ?? []
    }

    // MARK: - Core Request Pipeline

    func encodePathSegment(_ raw: String) -> String {
        raw.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#:@%"))
        ) ?? raw
    }

    func request<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        try await request(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: nil,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    func request<Body: Encodable, Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Body,
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        let data = try JSONEncoder().encode(body)
        return try await request(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: data,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    func requestRawBody<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data,
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        try await request(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: bodyData,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    private func request<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem],
        bodyData: Data?,
        authenticated: Bool,
        extraHeaders: [String: String]
    ) async throws -> Response {
        let (decoded, _): (Response, HTTPURLResponse) = try await requestWithResponseData(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: bodyData,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
        return decoded
    }

    func requestWithResponse<Body: Encodable, Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Body,
        authenticated: Bool = true,
        extraHeaders: [String: String] = [:]
    ) async throws -> (Response, HTTPURLResponse) {
        let data = try JSONEncoder().encode(body)
        return try await requestWithResponseData(
            method,
            path: path,
            queryItems: queryItems,
            bodyData: data,
            authenticated: authenticated,
            extraHeaders: extraHeaders
        )
    }

    private func requestWithResponseData<Response: Decodable>(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem],
        bodyData: Data?,
        authenticated: Bool,
        extraHeaders: [String: String]
    ) async throws -> (Response, HTTPURLResponse) {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HappyClawAPIError.invalidBaseURL
        }
        let rawBasePath = components.percentEncodedPath
        let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
        components.percentEncodedPath = basePath + path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw HappyClawAPIError.invalidBaseURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = (method == "GET") ? 20 : 30
        urlRequest.httpShouldHandleCookies = false
        urlRequest.networkServiceType = .responsiveData
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("HappyClaw-iOS/0.4", forHTTPHeaderField: "User-Agent")

        if path.hasPrefix("/api/auth/passkey"), let origin = Self.originHeader(for: baseURL) {
            urlRequest.setValue(origin, forHTTPHeaderField: "Origin")
        }
        if let bodyData {
            urlRequest.httpBody = bodyData
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authenticated, let sessionToken {
            Self.applyAuthHeader(token: sessionToken, to: &urlRequest)
        }
        for (key, value) in extraHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let cacheKey = "\(method):\(url.absoluteString):\(authenticated ? (sessionToken ?? "") : "")"
        let ttl = (method == "GET" && enableResponseCache && extraHeaders["Cache-Control"] != "no-cache") ? Self.cacheTTL(for: path) : 0

        if method != "GET" {
            // Write-through invalidation: any mutation clears affected read-through entries immediately.
            invalidateCache(forMutationPath: path)
        } else if ttl > 0, let cached = readCachedGET(for: cacheKey) {
            return (try decodePayload(Response.self, data: cached.data, http: cached.http, logTitle: "\(method) \(path) [cache]", elapsed: 0), cached.http)
        }

        let (data, http): (Data, HTTPURLResponse)
        if method == "GET" {
            // Attach If-None-Match when we hold a conditional ETag for this endpoint so
            // unchanged snapshots return 304 Not Modified with zero response body bytes.
            let conditionalEntry = etagCache[cacheKey]
            if let conditionalEntry {
                urlRequest.setValue(conditionalEntry.etag, forHTTPHeaderField: "If-None-Match")
            }

            // In-flight GET coalescing: concurrent identical GETs share a single multiplexed transport Task.
            let task: Task<WireResponse, any Error>
            let isCreator: Bool
            if let existing = inFlightGets[cacheKey] {
                task = existing
                isCreator = false
            } else {
                let reqCopy = urlRequest
                let sessionRef = session
                let logTitle = "\(method) \(path)"
                let created = Task<WireResponse, any Error> {
                    try await Self.executeWireRequest(reqCopy, method: method, logTitle: logTitle, session: sessionRef)
                }
                inFlightGets[cacheKey] = created
                task = created
                isCreator = true
            }
            defer {
                if isCreator {
                    inFlightGets.removeValue(forKey: cacheKey)
                }
            }
            let wire = try await task.value
            if wire.http.statusCode == 304, let conditionalEntry {
                data = conditionalEntry.data
                http = conditionalEntry.http
                if ttl > 0 {
                    storeCachedGET(for: cacheKey, data: data, http: http, ttl: ttl)
                }
            } else {
                data = wire.data
                http = wire.http
                if (200 ..< 300).contains(http.statusCode) {
                    if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                        storeETagEntry(for: cacheKey, etag: etag, data: data, http: http)
                    }
                    if ttl > 0 {
                        storeCachedGET(for: cacheKey, data: data, http: http, ttl: ttl)
                    }
                }
            }
        } else {
            let wire = try await Self.executeWireRequest(
                urlRequest,
                method: method,
                logTitle: "\(method) \(path)",
                session: session
            )
            data = wire.data
            http = wire.http
        }

        if http.statusCode == 401 {
            clearResponseCache()
            throw HappyClawAPIError.unauthorized
        }

        guard (200 ..< 300).contains(http.statusCode) else {
            let parsed = try? decoder.decode(APIErrorPayload.self, from: data)
            let msg = parsed?.error ?? parsed?.message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw HappyClawAPIError.serverError(
                status: http.statusCode,
                message: msg,
                code: parsed?.code
            )
        }

        let decoded = try decodePayload(Response.self, data: data, http: http, logTitle: "\(method) \(path)", elapsed: 0)
        return (decoded, http)
    }

    private func decodePayload<Response: Decodable>(
        _ type: Response.Type,
        data: Data,
        http: HTTPURLResponse,
        logTitle: String,
        elapsed: Int
    ) throws -> Response {
        if data.isEmpty, let emptyType = Response.self as? any EmptyResponseDecodable.Type,
           let empty = emptyType.emptyResponseValue() as? Response {
            return empty
        }
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            HCDiagnosticsLog.shared.record(
                category: .http,
                level: .error,
                title: logTitle,
                detail: "解码失败：\(error.localizedDescription)",
                durationMs: elapsed,
                statusCode: http.statusCode
            )
            throw HappyClawAPIError.decodingError(error.localizedDescription)
        }
    }

    @inline(never)
    private static func executeWireRequest(
        _ urlRequest: URLRequest,
        method: String,
        logTitle: String,
        session: URLSession
    ) async throws -> WireResponse {
        let startedAt = Date()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let err as URLError where method == "GET" && Self.isTransientNetworkError(err) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            do {
                (data, response) = try await session.data(for: urlRequest)
            } catch {
                let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
                HCDiagnosticsLog.shared.record(
                    category: .http,
                    level: .error,
                    title: logTitle,
                    detail: "重试后仍失败：\(error.localizedDescription)",
                    durationMs: elapsed
                )
                throw error
            }
        } catch {
            let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
            HCDiagnosticsLog.shared.record(
                category: .http,
                level: .error,
                title: logTitle,
                detail: error.localizedDescription,
                durationMs: elapsed
            )
            throw error
        }
        let elapsed = Int(Date().timeIntervalSince(startedAt) * 1000)
        guard let http = response as? HTTPURLResponse else {
            HCDiagnosticsLog.shared.record(category: .http, level: .error, title: logTitle, detail: "无效响应", durationMs: elapsed)
            throw HappyClawAPIError.serverError(status: -1, message: "无效响应", code: nil)
        }
        let level: HCDiagnosticEvent.Level = http.statusCode >= 400 ? .error : (elapsed >= 3000 ? .warning : .info)
        HCDiagnosticsLog.shared.record(
            category: .http,
            level: level,
            title: logTitle,
            detail: elapsed >= 3000 && http.statusCode < 400 ? "慢请求" : nil,
            durationMs: elapsed,
            statusCode: http.statusCode
        )
        return WireResponse(data: data, http: http)
    }

    private static func cacheTTL(for path: String) -> TimeInterval {
        if path.contains("/model-selection") || path.contains("/model-options") { return 12 }
        if path.contains("/files") { return 8 }
        if path == "/api/groups" { return 3 }
        if path.hasPrefix("/api/skills") || path.hasPrefix("/api/mcp-servers") || path.hasPrefix("/api/plugins") || path.hasPrefix("/api/agent-profiles") {
            return 15
        }
        return 0
    }

    private func readCachedGET(for key: String) -> CachedGETResponse? {
        guard let entry = responseCache[key] else { return nil }
        if entry.expiresAt <= Date() {
            responseCache.removeValue(forKey: key)
            responseCacheOrder.removeAll { $0 == key }
            return nil
        }
        return entry
    }

    private func storeCachedGET(for key: String, data: Data, http: HTTPURLResponse, ttl: TimeInterval) {
        responseCache[key] = CachedGETResponse(data: data, http: http, expiresAt: Date().addingTimeInterval(ttl))
        responseCacheOrder.removeAll { $0 == key }
        responseCacheOrder.append(key)
        while responseCacheOrder.count > Self.maxResponseCacheEntries {
            let oldest = responseCacheOrder.removeFirst()
            responseCache.removeValue(forKey: oldest)
        }
    }

    private func storeETagEntry(for key: String, etag: String, data: Data, http: HTTPURLResponse) {
        etagCache[key] = ETagCacheEntry(etag: etag, data: data, http: http)
        etagCacheOrder.removeAll { $0 == key }
        etagCacheOrder.append(key)
        while etagCacheOrder.count > Self.maxResponseCacheEntries {
            let oldest = etagCacheOrder.removeFirst()
            etagCache.removeValue(forKey: oldest)
        }
    }

    private func invalidateCache(forMutationPath path: String) {
        if path.hasPrefix("/api/auth") {
            clearResponseCache()
            return
        }
        let matchesPath: (String) -> Bool = { key in
            if path.contains("/model-selection") { return key.contains("/model-selection") || key.contains("/model-options") }
            if path.contains("/files") { return key.contains("/files") }
            if path.hasPrefix("/api/groups") {
                return key.contains("/api/groups")
                    || (path.contains("/skills") && key.contains("/api/skills"))
                    || (path.contains("/mcp") && key.contains("/api/mcp-servers"))
            }
            if path.hasPrefix("/api/plugins") { return key.contains("/api/plugins") || key.contains("/api/skills") || key.contains("/api/mcp-servers") }
            if path.hasPrefix("/api/skills") { return key.contains("/api/skills") }
            if path.hasPrefix("/api/mcp-servers") { return key.contains("/api/mcp-servers") }
            if path.hasPrefix("/api/agent-profiles") { return key.contains("/api/agent-profiles") }
            return false
        }
        for key in responseCache.keys.filter(matchesPath) {
            responseCache.removeValue(forKey: key)
            responseCacheOrder.removeAll { $0 == key }
        }
        for key in etagCache.keys.filter(matchesPath) {
            etagCache.removeValue(forKey: key)
            etagCacheOrder.removeAll { $0 == key }
        }
    }

    private static func isTransientNetworkError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    static func originHeader(for baseURL: URL) -> String? {
        guard let comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme,
              let host = comps.host else {
            return nil
        }
        if let port = comps.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    static func applyAuthHeader(token: String, to request: inout URLRequest) {
        if token.hasPrefix("cookie:") {
            let cookieValue = String(token.dropFirst("cookie:".count))
            request.setValue(cookieValue, forHTTPHeaderField: "Cookie")
        } else {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Probe server reachability and optional Apple-enhanced endpoints (Passkey web bridge / QR pairing)
    /// so the login screen can guide users cleanly on both stock HappyClaw and Apple-enhanced forks.
    public struct ServerProbeResult: Sendable, Equatable {
        public let reachable: Bool
        public let initialized: Bool
        public let supportsApplePasskeyBridge: Bool
        public let errorMessage: String?

        public init(
            reachable: Bool,
            initialized: Bool,
            supportsApplePasskeyBridge: Bool,
            errorMessage: String? = nil
        ) {
            self.reachable = reachable
            self.initialized = initialized
            self.supportsApplePasskeyBridge = supportsApplePasskeyBridge
            self.errorMessage = errorMessage
        }
    }

    public func probeServer() async -> ServerProbeResult {
        do {
            let status = try await authStatus()
            let supportsBridge = await checkApplePasskeyBridgeSupport()
            return ServerProbeResult(
                reachable: true,
                initialized: status.initialized,
                supportsApplePasskeyBridge: supportsBridge,
                errorMessage: nil
            )
        } catch {
            return ServerProbeResult(
                reachable: false,
                initialized: false,
                supportsApplePasskeyBridge: false,
                errorMessage: error.localizedDescription
            )
        }
    }

    private func checkApplePasskeyBridgeSupport() async -> Bool {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return false
        }
        let rawBasePath = components.percentEncodedPath
        let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
        components.percentEncodedPath = basePath + "/api/auth/passkey/apple-bridge"
        guard let url = components.url else { return false }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 6
        req.httpShouldHandleCookies = false
        req.setValue("HappyClaw-iOS/0.4", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let body = String(data: data, encoding: .utf8) else {
            return false
        }
        // Distinguish the genuine Apple Passkey Bridge HTML from a stock SPA fallback or 404.
        return body.contains("happyclaw://pair") || body.contains("passkey/apple-bridge") || body.contains("navigator.credentials.get")
    }

    static func extractSessionCookieToken(from response: HTTPURLResponse, url: URL) -> String? {
        var stringHeaders: [String: String] = [:]
        var rawSetCookieValues: [String] = []
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                stringHeaders[k] = v
                if k.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                    rawSetCookieValues.append(v)
                }
            }
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        // Enforce RFC 6265 __Host- Secure prefix semantics: never accept __Host- cookies over plaintext HTTP.
        let preferredNames = isHTTPS
            ? ["__Host-happyclaw_session", "happyclaw_session"]
            : ["happyclaw_session"]

        // 1. Try Foundation's parser first.
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: url)
        for name in preferredNames {
            if let cookie = cookies.first(where: { $0.name == name && !$0.value.isEmpty }) {
                if !isHTTPS && cookie.isSecure { continue }
                return "cookie:\(cookie.name)=\(cookie.value)"
            }
        }

        // 2. Fallback raw Set-Cookie regex extraction for dual Set-Cookie headers where one clears
        //    the alternate cookie with Max-Age=0, or HTTP/2 comma-joined headers with Expires dates.
        for headerValue in rawSetCookieValues {
            for name in preferredNames {
                if let value = extractNonEmptyCookieValue(named: name, from: headerValue) {
                    return "cookie:\(name)=\(value)"
                }
            }
        }

        if let first = cookies.first(where: {
            $0.name.lowercased().contains("session")
                && !$0.value.isEmpty
                && (isHTTPS || (!$0.isSecure && !$0.name.hasPrefix("__Host-")))
        }) {
            return "cookie:\(first.name)=\(first.value)"
        }
        return nil
    }

    private static func extractNonEmptyCookieValue(named name: String, from rawHeader: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = "(?:^|[,\\s])\(escaped)=([^;,\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(rawHeader.startIndex..., in: rawHeader)
        for match in regex.matches(in: rawHeader, range: nsRange) {
            guard match.numberOfRanges >= 2,
                  let valueRange = Range(match.range(at: 1), in: rawHeader) else { continue }
            let value = String(rawHeader[valueRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

private protocol EmptyResponseDecodable: Decodable {
    static func emptyResponseValue() -> Self
}

struct EmptyJSON: EmptyResponseDecodable {
    static func emptyResponseValue() -> EmptyJSON { EmptyJSON() }
}

struct SessionInterruptResult: EmptyResponseDecodable {
    let success: Bool
    let interrupted: Bool

    init(success: Bool = true, interrupted: Bool = true) {
        self.success = success
        self.interrupted = interrupted
    }

    enum CodingKeys: String, CodingKey {
        case success, interrupted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = try container.decodeIfPresent(Bool.self, forKey: .success) ?? true
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
    }

    static func emptyResponseValue() -> SessionInterruptResult {
        SessionInterruptResult(success: true, interrupted: true)
    }
}

private struct APIErrorPayload: Decodable {
    let error: String?
    let message: String?
    let code: String?
}

public extension HappyClawAPIClient {
    /// Fetch authenticated bytes; never expose the bearer token in a share URL.
    func downloadWorkspaceFile(workspaceJid: String, sessionId: String? = nil, path: String) async throws -> Data {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { throw HappyClawAPIError.invalidBaseURL }
        let basePath = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = basePath + "/api/groups/\(encodePathSegment(workspaceJid))/files/download/\(Self.encodedFilePath(path))"
        if let sessionId, !sessionId.isEmpty {
            components.queryItems = [URLQueryItem(name: "agentId", value: sessionId)]
        }
        guard let url = components.url else { throw HappyClawAPIError.invalidBaseURL }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpShouldHandleCookies = false
        if let sessionToken { Self.applyAuthHeader(token: sessionToken, to: &req) }
        let wire = try await Self.executeWireRequest(req, method: "GET", logTitle: "下载工作区文件", session: session)
        let data = wire.data, http = wire.http
        if http.statusCode == 401 { throw HappyClawAPIError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            let payload = try? decoder.decode(APIErrorPayload.self, from: data)
            throw HappyClawAPIError.serverError(status: http.statusCode, message: payload?.error ?? payload?.message ?? "文件下载失败", code: payload?.code)
        }
        return data
    }
}
