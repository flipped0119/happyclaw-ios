import Foundation

// MARK: - Base64URL Codec (RFC 4648 §5, used by WebAuthn / Passkeys)

public enum Base64URLCodec {
    public static func decode(_ raw: String) -> Data? {
        var normalized = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }

    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Passkey (WebAuthn) Models

public struct PasskeyAllowCredential: Codable, Sendable, Equatable {
    public let id: String
    public let type: String?

    public init(id: String, type: String? = "public-key") {
        self.id = id
        self.type = type
    }
}

public struct PasskeyLoginOptions: Codable, Sendable, Equatable {
    public let challenge: String
    public let rpId: String?
    public let timeout: Int?
    public let userVerification: String?
    public let allowCredentials: [PasskeyAllowCredential]?

    public init(
        challenge: String,
        rpId: String? = nil,
        timeout: Int? = nil,
        userVerification: String? = nil,
        allowCredentials: [PasskeyAllowCredential]? = nil
    ) {
        self.challenge = challenge
        self.rpId = rpId
        self.timeout = timeout
        self.userVerification = userVerification
        self.allowCredentials = allowCredentials
    }
}

public struct PasskeyAssertionPayload: Codable, Sendable, Equatable {
    public struct AuthenticatorResponse: Codable, Sendable, Equatable {
        public let clientDataJSON: String
        public let authenticatorData: String
        public let signature: String
        public let userHandle: String?

        public init(
            clientDataJSON: String,
            authenticatorData: String,
            signature: String,
            userHandle: String?
        ) {
            self.clientDataJSON = clientDataJSON
            self.authenticatorData = authenticatorData
            self.signature = signature
            self.userHandle = userHandle
        }
    }

    public let id: String
    public let rawId: String
    public let type: String
    public let response: AuthenticatorResponse

    public init(
        id: String,
        rawId: String,
        type: String = "public-key",
        response: AuthenticatorResponse
    ) {
        self.id = id
        self.rawId = rawId
        self.type = type
        self.response = response
    }
}

// MARK: - Workflow / Subagent Snapshots (Mirrors shared/stream-event.ts)

public struct WorkflowPhaseSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let title: String
    public let detail: String?

    public init(index: Int, title: String, detail: String? = nil) {
        self.index = index
        self.title = title
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? container.decodeIfPresent(Int.self, forKey: .index)) ?? 0
        title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        detail = try? container.decodeIfPresent(String.self, forKey: .detail)
    }
}

public struct WorkflowAgentSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { agentId ?? "\(index)-\(label)" }
    public let index: Int
    public let label: String
    public let phaseIndex: Int?
    public let phaseTitle: String?
    public let agentId: String?
    public let model: String?
    public let state: String
    public let lastToolName: String?
    public let lastToolSummary: String?
    public let resultPreview: String?
    public let tokens: Int?
    public let toolCalls: Int?
    public let durationMs: Int?

    public init(
        index: Int,
        label: String,
        phaseIndex: Int? = nil,
        phaseTitle: String? = nil,
        agentId: String? = nil,
        model: String? = nil,
        state: String = "running",
        lastToolName: String? = nil,
        lastToolSummary: String? = nil,
        resultPreview: String? = nil,
        tokens: Int? = nil,
        toolCalls: Int? = nil,
        durationMs: Int? = nil
    ) {
        self.index = index
        self.label = label
        self.phaseIndex = phaseIndex
        self.phaseTitle = phaseTitle
        self.agentId = agentId
        self.model = model
        self.state = state
        self.lastToolName = lastToolName
        self.lastToolSummary = lastToolSummary
        self.resultPreview = resultPreview
        self.tokens = tokens
        self.toolCalls = toolCalls
        self.durationMs = durationMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? container.decodeIfPresent(Int.self, forKey: .index)) ?? 0
        label = (try? container.decodeIfPresent(String.self, forKey: .label)) ?? ""
        phaseIndex = try? container.decodeIfPresent(Int.self, forKey: .phaseIndex)
        phaseTitle = try? container.decodeIfPresent(String.self, forKey: .phaseTitle)
        agentId = try? container.decodeIfPresent(String.self, forKey: .agentId)
        model = try? container.decodeIfPresent(String.self, forKey: .model)
        state = (try? container.decodeIfPresent(String.self, forKey: .state)) ?? "unknown"
        lastToolName = try? container.decodeIfPresent(String.self, forKey: .lastToolName)
        lastToolSummary = try? container.decodeIfPresent(String.self, forKey: .lastToolSummary)
        resultPreview = try? container.decodeIfPresent(String.self, forKey: .resultPreview)
        tokens = try? container.decodeIfPresent(Int.self, forKey: .tokens)
        toolCalls = try? container.decodeIfPresent(Int.self, forKey: .toolCalls)
        durationMs = try? container.decodeIfPresent(Int.self, forKey: .durationMs)
    }
}

public struct WorkflowRunSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: String { taskId }
    public let taskId: String
    public let runId: String?
    public let workflowName: String?
    public let summary: String
    public let status: String
    public let durationMs: Int?
    public let agentCount: Int?
    public let totalTokens: Int?
    public let totalToolCalls: Int?
    public let phases: [WorkflowPhaseSnapshot]
    public let agents: [WorkflowAgentSnapshot]

    public init(
        taskId: String,
        runId: String? = nil,
        workflowName: String? = nil,
        summary: String,
        status: String = "running",
        durationMs: Int? = nil,
        agentCount: Int? = nil,
        totalTokens: Int? = nil,
        totalToolCalls: Int? = nil,
        phases: [WorkflowPhaseSnapshot] = [],
        agents: [WorkflowAgentSnapshot] = []
    ) {
        self.taskId = taskId
        self.runId = runId
        self.workflowName = workflowName
        self.summary = summary
        self.status = status
        self.durationMs = durationMs
        self.agentCount = agentCount
        self.totalTokens = totalTokens
        self.totalToolCalls = totalToolCalls
        self.phases = phases
        self.agents = agents
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try container.decode(String.self, forKey: .taskId)
        runId = try? container.decodeIfPresent(String.self, forKey: .runId)
        workflowName = try? container.decodeIfPresent(String.self, forKey: .workflowName)
        summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        status = (try? container.decodeIfPresent(String.self, forKey: .status)) ?? "unknown"
        durationMs = try? container.decodeIfPresent(Int.self, forKey: .durationMs)
        agentCount = try? container.decodeIfPresent(Int.self, forKey: .agentCount)
        totalTokens = try? container.decodeIfPresent(Int.self, forKey: .totalTokens)
        totalToolCalls = try? container.decodeIfPresent(Int.self, forKey: .totalToolCalls)
        phases = (try? container.decodeIfPresent([WorkflowPhaseSnapshot].self, forKey: .phases)) ?? []
        agents = (try? container.decodeIfPresent([WorkflowAgentSnapshot].self, forKey: .agents)) ?? []
    }
}

// MARK: - APNs Push Registration Models

public struct APNsRegistrationResult: Sendable, Equatable {
    public let serverAccepted: Bool
    public let message: String

    public init(serverAccepted: Bool, message: String) {
        self.serverAccepted = serverAccepted
        self.message = message
    }
}

// MARK: - HappyClawAPIClient Passkey & APNs Endpoints

extension HappyClawAPIClient {
    public func passkeyLoginOptions() async throws -> PasskeyLoginOptions {
        try await request(
            "POST",
            path: "/api/auth/passkey/login/options",
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
    }

    public func verifyPasskeyLogin(assertion: PasskeyAssertionPayload) async throws -> (user: UserPublic, sessionToken: String) {
        struct VerifyBody: Encodable {
            let response: PasskeyAssertionPayload
        }
        struct VerifyRaw: Decodable {
            let user: UserPublic?
            let session_token: String?
        }

        let (raw, http): (VerifyRaw, HTTPURLResponse) = try await requestWithResponse(
            "POST",
            path: "/api/auth/passkey/login",
            body: VerifyBody(response: assertion),
            authenticated: false,
            extraHeaders: ["X-HappyClaw-Client": "ios"]
        )
        guard let user = raw.user else {
            throw HappyClawAPIError.decodingError("通行密钥登录响应缺少用户信息")
        }
        let token: String
        if let bearer = raw.session_token, !bearer.isEmpty {
            token = bearer
        } else if let cookieToken = Self.extractSessionCookieToken(from: http, url: baseURL) {
            token = cookieToken
        } else {
            throw HappyClawAPIError.missingSessionToken
        }
        setSessionToken(token)
        return (user, token)
    }

    public func registerAPNsDeviceToken(
        _ deviceTokenHex: String,
        bundleId: String = "io.happyclaw.ios",
        environment: String = "production"
    ) async -> APNsRegistrationResult {
        struct RegisterBody: Encodable {
            let device_token: String
            let bundle_id: String
            let platform: String
            let environment: String
        }
        struct RegisterResponse: Decodable {
            let success: Bool?
        }
        do {
            let _: RegisterResponse = try await request(
                "POST",
                path: "/api/push/apns/register",
                body: RegisterBody(
                    device_token: deviceTokenHex,
                    bundle_id: bundleId,
                    platform: "ios",
                    environment: environment
                )
            )
            return APNsRegistrationResult(serverAccepted: true, message: "APNs 设备令牌已注册到服务端")
        } catch let HappyClawAPIError.serverError(status, _, _) where status == 404 || status == 405 {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "iOS 已获取 APNs 令牌；当前服务端尚未启用 /api/push/apns/register 路由"
            )
        } catch {
            return APNsRegistrationResult(
                serverAccepted: false,
                message: "APNs 服务端同步暂未成功：\(error.localizedDescription)"
            )
        }
    }

    public func unregisterAPNsDeviceToken(_ deviceTokenHex: String) async {
        struct UnregisterBody: Encodable {
            let device_token: String
        }
        struct UnregisterResponse: Decodable {
            let success: Bool?
        }
        let _: UnregisterResponse? = try? await request(
            "POST",
            path: "/api/push/apns/unregister",
            body: UnregisterBody(device_token: deviceTokenHex)
        )
    }
}
