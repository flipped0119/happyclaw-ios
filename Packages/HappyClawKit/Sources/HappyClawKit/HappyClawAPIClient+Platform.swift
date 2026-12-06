import Foundation

/// Full-domain REST API extensions mirroring HappyClaw Web backend routes (`/api/*`).
/// Keep each domain grouped to maintain 1:1 parity when new Web routes ship.
public extension HappyClawAPIClient {
    // MARK: - Workspaces & Chat Extended

    func createWorkspace(
        name: String,
        folder: String? = nil,
        executionMode: String = "host",
        agentProfileId: String? = nil,
        customCwd: String? = nil,
        workMode: String? = nil,
        additionalMounts: [HostMount] = []
    ) async throws -> WorkspaceGroup {
        struct CreateWorkspaceBody: Encodable {
            let name: String
            let execution_mode: String
            let agent_profile_id: String?
            let custom_cwd: String?
            let work_mode: String?
            let additional_mounts: [HostMount]?
        }
        struct RawCreatedGroup: Decodable {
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
        struct Envelope: Decodable {
            let success: Bool?
            let jid: String?
            let group: RawCreatedGroup?
        }
        let cleanedCwd = customCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCwd = (executionMode == "host" && cleanedCwd?.isEmpty == false) ? cleanedCwd : nil
        let env: Envelope = try await request(
            "POST",
            path: "/api/groups",
            body: CreateWorkspaceBody(
                name: name,
                execution_mode: executionMode,
                agent_profile_id: agentProfileId,
                custom_cwd: effectiveCwd,
                work_mode: workMode,
                additional_mounts: additionalMounts.isEmpty ? nil : additionalMounts
            )
        )
        let jid = env.jid ?? "web:\(UUID().uuidString.lowercased())"
        if let raw = env.group {
            return WorkspaceGroup(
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
                customCwd: raw.custom_cwd ?? effectiveCwd,
                canModify: raw.can_modify ?? raw.canModify,
                isOwner: raw.is_owner ?? raw.isOwner,
                ownerId: raw.owner_id ?? raw.ownerId
            )
        }
        return WorkspaceGroup(
            jid: jid,
            name: name,
            folder: folder ?? name,
            workMode: workMode ?? "single",
            executionMode: executionMode,
            customCwd: effectiveCwd
        )
    }

    func updateWorkspace(jid: String, name: String? = nil, workMode: String? = nil) async throws {
        struct Body: Encodable {
            let name: String?
            let work_mode: String?
        }
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(jid)
        let _: Ack = try await request(
            "PATCH",
            path: "/api/groups/\(encoded)",
            body: Body(name: name, work_mode: workMode)
        )
    }

    func renameWorkspace(jid: String, name: String) async throws {
        try await updateWorkspace(jid: jid, name: name, workMode: nil)
    }

    func deleteWorkspace(jid: String) async throws {
        let encoded = encodePathSegment(jid)
        let _: EmptyJSON = try await request("DELETE", path: "/api/groups/\(encoded)")
    }

    func renameSession(workspaceJid: String, sessionId: String, name: String) async throws {
        struct Body: Encodable { let name: String }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let _: EmptyJSON = try await request(
            "PATCH",
            path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)",
            body: Body(name: name)
        )
    }

    func deleteSession(workspaceJid: String, sessionId: String) async throws {
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let _: EmptyJSON = try await request(
            "DELETE",
            path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)"
        )
    }

    func resetSession(workspaceJid: String, sessionId: String) async throws {
        struct Body: Encodable { let agentId: String }
        let encoded = encodePathSegment(workspaceJid)
        let _: EmptyJSON = try await request(
            "POST",
            path: "/api/groups/\(encoded)/reset-session",
            body: Body(agentId: sessionId)
        )
    }

    func fetchModelOptions(workspaceJid: String) async throws -> [ModelOptionItem] {
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request("GET", path: "/api/groups/\(encoded)/model-options")
        return Self.buildModelConnections(env.options ?? []).flatMap(\.models)
    }

    func fetchModelSelection(workspaceJid: String, sessionId: String) async throws -> SessionModelSelectionState {
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request(
            "GET",
            path: "/api/groups/\(encoded)/model-selection",
            queryItems: [URLQueryItem(name: "agentId", value: sessionId)]
        )
        return Self.decodeModelSelectionState(env)
    }

    /// Returns `true` after this client has observed that the server does not implement `/hydrate`,
    /// or that `/hydrate` is forbidden (`403`) for the given workspace.
    func isSessionHydrationUnsupported(workspaceJid: String? = nil) -> Bool {
        if supportsSessionHydration == false {
            return true
        }
        if let workspaceJid, hydrationForbiddenWorkspaces.contains(workspaceJid) {
            return true
        }
        return false
    }

    /// Distinguishes a missing `/hydrate` route (405/501 or route-level 404) from a resource-level 404
    /// (such as "Session not found" or "Group not found") so a deleted session never disables `/hydrate`
    /// for the rest of the server connection.
    static func isHydrationEndpointUnavailable(status: Int, message: String, code: String?) -> Bool {
        if status == 405 || status == 501 {
            return true
        }
        guard status == 404 else { return false }
        let normalizedCode = (code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !normalizedCode.isEmpty {
            if normalizedCode == "HYDRATE_UNSUPPORTED"
                || normalizedCode == "ROUTE_NOT_FOUND"
                || normalizedCode == "ENDPOINT_NOT_FOUND"
                || normalizedCode == "NOT_FOUND_ROUTE" {
                return true
            }
            // Any other structured application error code indicates the route exists and a domain
            // handler rejected the resource lookup (e.g. SESSION_NOT_FOUND, GROUP_NOT_FOUND).
            return false
        }
        let normalizedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Check explicit route-missing signatures first (e.g. Express "Cannot GET /api/groups/.../hydrate"
        // contains "groups" in the URL path, so route patterns must win over resource word checks).
        return normalizedMessage.isEmpty
            || normalizedMessage == "not found"
            || normalizedMessage == "404 not found"
            || normalizedMessage.contains("cannot get")
            || normalizedMessage.contains("route not found")
            || normalizedMessage.contains("endpoint not found")
            || normalizedMessage.contains("no route")
            || normalizedMessage.contains("not implemented")
    }

    /// Single-RTT session hydration endpoint (`GET /api/groups/:jid/sessions/:id/hydrate`)
    /// returning messages, model selection, queued follow-ups, and context usage together.
    func fetchSessionHydration(
        workspaceJid: String,
        sessionId: String,
        limit: Int = 50
    ) async throws -> SessionHydrationPayload {
        if supportsSessionHydration == false {
            throw HappyClawAPIError.serverError(
                status: 404,
                message: "Session hydration endpoint unsupported",
                code: "HYDRATE_UNSUPPORTED"
            )
        }
        if hydrationForbiddenWorkspaces.contains(workspaceJid) {
            throw HappyClawAPIError.serverError(
                status: 403,
                message: "Session hydration forbidden for workspace",
                code: "HYDRATE_FORBIDDEN"
            )
        }
        struct RawHydrateEnvelope: Decodable {
            // Require `messages` to be explicitly present so legacy servers/stubs returning `{}`
            // fail decoding and cleanly fall back to the individual endpoints.
            let messages: [ChatMessage]
            let hasMore: Bool?
            let modelSelection: RawModelSelectionEnvelope?
            let followUps: [QueuedFollowUp]?
            let contextUsage: ContextUsage?
        }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedSid = encodePathSegment(sessionId)
        let env: RawHydrateEnvelope
        do {
            env = try await request(
                "GET",
                path: "/api/groups/\(encodedWs)/sessions/\(encodedSid)/hydrate",
                queryItems: [URLQueryItem(name: "limit", value: String(limit))]
            )
        } catch let HappyClawAPIError.serverError(status, message, code) {
            if status == 403 {
                hydrationForbiddenWorkspaces.insert(workspaceJid)
            } else if Self.isHydrationEndpointUnavailable(status: status, message: message, code: code) {
                supportsSessionHydration = false
            }
            throw HappyClawAPIError.serverError(status: status, message: message, code: code)
        }
        supportsSessionHydration = true
        hydrationForbiddenWorkspaces.remove(workspaceJid)
        let rawMessages = env.messages
        let ordered: [ChatMessage]
        if rawMessages.count >= 2,
           let first = rawMessages.first,
           let last = rawMessages.last,
           first.timestamp > last.timestamp {
            ordered = Array(rawMessages.reversed())
        } else {
            ordered = rawMessages
        }
        return SessionHydrationPayload(
            messages: ordered,
            hasMore: env.hasMore ?? false,
            modelSelection: env.modelSelection.map { Self.decodeModelSelectionState($0) },
            followUps: env.followUps ?? [],
            contextUsage: env.contextUsage
        )
    }

    func updateModelSelection(
        workspaceJid: String,
        sessionId: String,
        modelConfigId: String?,
        model: String?,
        effort: String? = nil
    ) async throws -> SessionModelSelectionState {
        struct Body: Encodable {
            let agentId: String
            let modelConfigId: String?
            let model: String?
            let effort: String?

            enum CodingKeys: String, CodingKey {
                case agentId, modelConfigId, model, effort
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(agentId, forKey: .agentId)
                // Always encode explicit null when resetting to default so Zod nullable() accepts it.
                if let modelConfigId {
                    try container.encode(modelConfigId, forKey: .modelConfigId)
                } else {
                    try container.encodeNil(forKey: .modelConfigId)
                }
                if let model {
                    try container.encode(model, forKey: .model)
                } else {
                    try container.encodeNil(forKey: .model)
                }
                if let effort {
                    try container.encode(effort, forKey: .effort)
                } else {
                    try container.encodeNil(forKey: .effort)
                }
            }
        }
        let encoded = encodePathSegment(workspaceJid)
        let env: RawModelSelectionEnvelope = try await request(
            "PUT",
            path: "/api/groups/\(encoded)/model-selection",
            body: Body(agentId: sessionId, modelConfigId: modelConfigId, model: model, effort: effort)
        )
        return Self.decodeModelSelectionState(env)
    }

    func clearHistory(workspaceJid: String, sessionId: String) async throws {
        struct Body: Encodable { let agentId: String }
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(workspaceJid)
        let _: Ack = try await request(
            "POST",
            path: "/api/groups/\(encoded)/clear-history",
            body: Body(agentId: sessionId)
        )
    }

    // MARK: - Agent Profiles (/api/agent-profiles)

    func fetchAgentProfiles() async throws -> [AgentProfile] {
        struct Envelope: Decodable {
            let profiles: [AgentProfile]?
            let items: [AgentProfile]?
        }
        let env: Envelope = try await request("GET", path: "/api/agent-profiles")
        return env.profiles ?? env.items ?? []
    }

    // MARK: - Automations & Work Items (/api/automations, /api/work-items)

    func fetchAutomations() async throws -> [AutomationItem] {
        struct Envelope: Decodable {
            let automations: [AutomationItem]?
            let items: [AutomationItem]?
        }
        let env: Envelope = try await request("GET", path: "/api/automations")
        return env.automations ?? env.items ?? []
    }

    func pauseAutomation(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/pause")
    }

    func resumeAutomation(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/resume")
    }

    func runAutomationNow(id: String) async throws {
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("POST", path: "/api/automations/\(encoded)/run")
    }

    func createAutomation(
        workspaceJid: String,
        name: String,
        prompt: String,
        scheduleKind: String,
        cronExpr: String? = nil,
        intervalMs: Int? = nil,
        sessionMode: String = "fresh",
        silentWhenIdle: Bool = true
    ) async throws -> AutomationItem {
        struct ScheduleBody: Encodable {
            let kind: String
            let cronExpr: String?
            let intervalMs: Int?
        }
        struct CreateBody: Encodable {
            let workspaceJid: String
            let name: String
            let prompt: String
            let schedule: ScheduleBody
            let sessionMode: String
            let silentWhenIdle: Bool
        }
        struct Envelope: Decodable {
            let automation: AutomationItem
        }
        let body = CreateBody(
            workspaceJid: workspaceJid,
            name: name,
            prompt: prompt,
            schedule: ScheduleBody(kind: scheduleKind, cronExpr: cronExpr, intervalMs: intervalMs),
            sessionMode: sessionMode,
            silentWhenIdle: silentWhenIdle
        )
        let env: Envelope = try await request("POST", path: "/api/automations", body: body)
        return env.automation
    }

    func fetchAutomationRuns(id: String) async throws -> [AutomationRunRecord] {
        struct Envelope: Decodable {
            let runs: [AutomationRunRecord]?
        }
        let encoded = encodePathSegment(id)
        let env: Envelope = try await request("GET", path: "/api/automations/\(encoded)/runs")
        return env.runs ?? []
    }

    func fetchWorkItems() async throws -> [WorkItem] {
        struct Envelope: Decodable { let items: [WorkItem] }
        let env: Envelope = try await request("GET", path: "/api/work-items", queryItems: [URLQueryItem(name: "needs", value: "me")])
        return env.items
    }

    // MARK: - Workspace Memory (/api/memory)

    func fetchMemoryItems(workspaceJid: String, query: String? = nil) async throws -> [WorkspaceMemoryItem] {
        struct SearchHit: Decodable {
            let item: WorkspaceMemoryItem
        }
        struct Envelope: Decodable {
            let items: [WorkspaceMemoryItem]?
            let hits: [SearchHit]?
        }
        let encoded = encodePathSegment(workspaceJid)
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let env: Envelope = try await request(
                "GET",
                path: "/api/memory/workspaces/\(encoded)/items/search",
                queryItems: [URLQueryItem(name: "q", value: query)]
            )
            if let hits = env.hits {
                return hits.map(\.item)
            }
            return env.items ?? []
        }
        let env: Envelope = try await request("GET", path: "/api/memory/workspaces/\(encoded)/items")
        return env.items ?? []
    }

    func createMemoryItem(workspaceJid: String, kind: MemoryKind, title: String, content: String) async throws -> WorkspaceMemoryItem {
        struct Body: Encodable {
            let kind: String
            let title: String
            let content: String
        }
        struct Envelope: Decodable {
            let item: WorkspaceMemoryItem?
        }
        let encoded = encodePathSegment(workspaceJid)
        let env: Envelope = try await request(
            "POST",
            path: "/api/memory/workspaces/\(encoded)/items",
            body: Body(kind: kind.rawValue, title: title, content: content)
        )
        return env.item ?? WorkspaceMemoryItem(
            id: UUID().uuidString,
            kind: kind,
            title: title,
            content: content
        )
    }

    func updateMemoryItem(
        workspaceJid: String,
        itemId: String,
        expectedRevision: Int,
        title: String? = nil,
        content: String? = nil
    ) async throws -> WorkspaceMemoryItem {
        struct Body: Encodable {
            let expectedRevision: Int
            let title: String?
            let content: String?
        }
        struct Envelope: Decodable {
            let item: WorkspaceMemoryItem
        }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedId = encodePathSegment(itemId)
        let env: Envelope = try await request(
            "PATCH",
            path: "/api/memory/workspaces/\(encodedWs)/items/\(encodedId)",
            body: Body(expectedRevision: expectedRevision, title: title, content: content)
        )
        return env.item
    }

    func forgetMemoryItem(workspaceJid: String, itemId: String, expectedRevision: Int, reason: String? = nil) async throws {
        struct Body: Encodable {
            let expectedRevision: Int
            let reason: String?
        }
        struct Ack: Decodable {
            let storeRevision: Int?
        }
        let encodedWs = encodePathSegment(workspaceJid)
        let encodedId = encodePathSegment(itemId)
        let _: Ack = try await request(
            "DELETE",
            path: "/api/memory/workspaces/\(encodedWs)/items/\(encodedId)",
            body: Body(expectedRevision: expectedRevision, reason: reason)
        )
    }

    // MARK: - Capabilities (Skills, MCP, Plugins, Channels)

    func fetchSkills() async throws -> [SkillItem] {
        struct RawSkill: Decodable {
            let id: String
            let name: String?
            let description: String?
            let source: String?
            let enabled: Bool?
        }
        struct Envelope: Decodable {
            let skills: [RawSkill]?
            let items: [RawSkill]?
        }
        let env: Envelope = try await request("GET", path: "/api/skills")
        return (env.skills ?? env.items ?? []).map {
            SkillItem(
                id: $0.id,
                name: $0.name ?? $0.id,
                description: $0.description,
                source: $0.source,
                enabled: $0.enabled ?? true
            )
        }
    }

    func toggleSkill(id: String, enabled: Bool) async throws {
        struct Body: Encodable { let enabled: Bool }
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("PATCH", path: "/api/skills/\(encoded)", body: Body(enabled: enabled))
    }

    func fetchMcpServers() async throws -> [McpServerItem] {
        struct RawMcp: Decodable {
            let id: String
            let name: String?
            let transport: String?
            let type: String?
            let status: String?
            let enabled: Bool?
            let runtimeAvailable: Bool?
            let toolCount: Int?
        }
        struct Envelope: Decodable {
            let servers: [RawMcp]?
            let items: [RawMcp]?
        }
        let env: Envelope = try await request("GET", path: "/api/mcp-servers")
        return (env.servers ?? env.items ?? []).map { raw in
            let isEnabled = raw.enabled ?? true
            let resolvedStatus: String?
            if let explicit = raw.status {
                resolvedStatus = explicit
            } else if !isEnabled {
                resolvedStatus = "disabled"
            } else if let available = raw.runtimeAvailable {
                resolvedStatus = available ? "connected" : "unavailable"
            } else {
                resolvedStatus = "connected"
            }
            return McpServerItem(
                id: raw.id,
                name: raw.name ?? raw.id,
                transport: raw.transport ?? raw.type,
                status: resolvedStatus,
                enabled: isEnabled,
                toolCount: raw.toolCount
            )
        }
    }

    func toggleMcpServer(id: String, enabled: Bool) async throws {
        struct Body: Encodable { let enabled: Bool }
        struct Ack: Decodable { let success: Bool? }
        let encoded = encodePathSegment(id)
        let _: Ack = try await request("PATCH", path: "/api/mcp-servers/\(encoded)", body: Body(enabled: enabled))
    }

    func fetchPlugins() async throws -> [PluginItem] {
        struct RawPlugin: Decodable {
            let id: String?
            let fullId: String?
            let name: String?
            let marketplace: String?
            let description: String?
            let enabled: Bool?
        }
        struct Envelope: Decodable {
            let plugins: [RawPlugin]?
        }
        let env: Envelope = try await request("GET", path: "/api/plugins")
        return (env.plugins ?? []).compactMap { item in
            guard let id = item.fullId ?? item.id else { return nil }
            return PluginItem(
                id: id,
                name: item.name ?? id,
                marketplace: item.marketplace,
                description: item.description,
                enabled: item.enabled ?? true
            )
        }
    }

    func fetchChannelAccounts() async throws -> [ChannelAccountItem] {
        struct RawChannel: Decodable {
            let id: String
            let provider: String?
            let channelType: String?
            let name: String?
            let status: String?
            let enabled: Bool?
            let pairedCount: Int?
        }
        struct Envelope: Decodable {
            let accounts: [RawChannel]?
            let items: [RawChannel]?
        }
        let env: Envelope = try await request("GET", path: "/api/channel-accounts")
        return (env.accounts ?? env.items ?? []).map {
            ChannelAccountItem(
                id: $0.id,
                provider: $0.provider ?? $0.channelType ?? "im",
                name: $0.name ?? $0.id,
                status: $0.status ?? "connected",
                enabled: $0.enabled ?? true,
                pairedCount: $0.pairedCount ?? 0
            )
        }
    }

    // MARK: - Observability (Usage, Billing, Monitor)

    func fetchUsageSummary() async throws -> UsageSummary {
        struct NestedSummary: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?
            let totalTokens: Int?
            let totalInputTokens: Int?
            let totalOutputTokens: Int?
            let cacheReadTokens: Int?
            let cacheCreationTokens: Int?
            let runCount: Int?
            let totalMessages: Int?
            let totalCostUSD: Double?
            let providerEstimatedCostUSD: Double?
        }
        struct RawBreakdownRow: Decodable {
            let model: String?
            let input_tokens: Int?
            let output_tokens: Int?
            let cost_usd: Double?
            let provider_estimated_cost_usd: Double?
        }
        struct RawUsage: Decodable {
            let totalTokens: Int?
            let totalRequests: Int?
            let cacheHitRate: Double?
            let estimatedCostUSD: Double?
            let byModel: [UsageModelStat]?
            let summary: NestedSummary?
            let breakdown: [RawBreakdownRow]?
        }
        let raw: RawUsage = try await request("GET", path: "/api/usage/stats")
        if let s = raw.summary {
            let inTok = s.totalInputTokens ?? s.inputTokens ?? 0
            let outTok = s.totalOutputTokens ?? s.outputTokens ?? 0
            let cacheRead = s.cacheReadTokens ?? 0
            let cacheCreate = s.cacheCreationTokens ?? 0
            let denom = inTok + cacheRead + cacheCreate
            let hitRate = denom > 0 ? Double(cacheRead) / Double(denom) : raw.cacheHitRate

            var byModelMap: [String: (input: Int, output: Int, cost: Double)] = [:]
            for row in raw.breakdown ?? [] {
                guard let name = row.model, !name.isEmpty else { continue }
                let prev = byModelMap[name] ?? (0, 0, 0)
                byModelMap[name] = (
                    prev.input + (row.input_tokens ?? 0),
                    prev.output + (row.output_tokens ?? 0),
                    prev.cost + (row.cost_usd ?? row.provider_estimated_cost_usd ?? 0)
                )
            }
            let aggregatedModels = byModelMap.map { name, stats in
                UsageModelStat(
                    model: name,
                    inputTokens: stats.input,
                    outputTokens: stats.output,
                    costUSD: stats.cost > 0 ? stats.cost : nil
                )
            }
            .sorted { $0.totalTokens > $1.totalTokens }

            return UsageSummary(
                totalTokens: s.totalTokens ?? (inTok + outTok),
                totalRequests: s.runCount ?? s.totalMessages ?? 0,
                cacheHitRate: hitRate,
                estimatedCostUSD: s.totalCostUSD ?? s.providerEstimatedCostUSD,
                byModel: aggregatedModels.isEmpty ? (raw.byModel ?? []) : aggregatedModels
            )
        }
        return UsageSummary(
            totalTokens: raw.totalTokens ?? 0,
            totalRequests: raw.totalRequests ?? 0,
            cacheHitRate: raw.cacheHitRate,
            estimatedCostUSD: raw.estimatedCostUSD,
            byModel: raw.byModel ?? []
        )
    }

    func fetchMonitorStatus() async throws -> MonitorSystemStatus {
        struct RawGroupLane: Decodable {
            let active: Bool?
        }
        struct RawVersions: Decodable {
            let host: String?
            let container: String?
            let latest: String?
        }
        struct RawStatus: Decodable {
            let ok: Bool?
            let healthy: Bool?
            let version: String?
            let activeSessions: Int?
            let activeTotal: Int?
            let activeHostProcesses: Int?
            let activeContainers: Int?
            let queueLength: Int?
            let uptime: Int?
            let uptimeDisplay: String?
            let groups: [RawGroupLane]?
            let claudeCodeVersions: RawVersions?
        }
        let raw: RawStatus = try await request("GET", path: "/api/status")
        let inferredActiveSessions = raw.activeSessions
            ?? raw.activeTotal
            ?? (raw.groups?.filter { $0.active == true }.count ?? 0)
        let formattedUptime: String
        if let display = raw.uptimeDisplay, !display.isEmpty {
            formattedUptime = display
        } else if let seconds = raw.uptime, seconds >= 0 {
            let days = seconds / 86_400
            let hours = (seconds % 86_400) / 3_600
            let mins = (seconds % 3_600) / 60
            if days > 0 {
                formattedUptime = "\(days)天 \(hours)小时 \(mins)分"
            } else if hours > 0 {
                formattedUptime = "\(hours)小时 \(mins)分"
            } else {
                formattedUptime = "\(mins)分钟"
            }
        } else if let q = raw.queueLength {
            formattedUptime = "队列等待 \(q)"
        } else {
            formattedUptime = "运行正常"
        }
        let resolvedVersion = raw.version
            ?? raw.claudeCodeVersions?.host
            ?? raw.claudeCodeVersions?.latest
            ?? "HappyClaw"
        return MonitorSystemStatus(
            healthy: raw.healthy ?? raw.ok ?? true,
            version: resolvedVersion,
            activeSessions: inferredActiveSessions,
            activeContainers: raw.activeContainers ?? 0,
            uptimeDisplay: formattedUptime
        )
    }

    // MARK: - Model Options Decoding Helpers (1:1 parity with HappyClaw Web ModelSelector)

    private static func decodeModelSelectionState(_ env: RawModelSelectionEnvelope) -> SessionModelSelectionState {
        let connections = buildModelConnections(
            env.options ?? [],
            pinnedConfigId: env.selectedModelConfigId,
            pinnedModel: env.selectedModel
        )
        let flattened = connections.flatMap(\.models)
        let defaultSource = ModelDefaultSource(rawValue: env.default?.source ?? "") ?? .none
        return SessionModelSelectionState(
            selectedModelConfigId: env.selectedModelConfigId,
            selectedModel: env.selectedModel,
            selectedEffort: env.selectedEffort,
            defaultSource: defaultSource,
            defaultModelConfigId: env.default?.modelConfigId,
            defaultModel: env.default?.model,
            defaultEffort: env.default?.effort,
            defaultConnectionMissing: env.default?.connectionMissing ?? false,
            connections: connections,
            options: flattened
        )
    }

    private static let fallbackStandardEfforts = ["low", "medium", "high", "max"]

    private static func buildModelConnections(
        _ rawOptions: [RawModelProviderOption],
        pinnedConfigId: String? = nil,
        pinnedModel: String? = nil
    ) -> [ModelConnectionOption] {
        var connections: [ModelConnectionOption] = []
        for provider in rawOptions {
            let configId = provider.id ?? UUID().uuidString.lowercased()
            let providerName = provider.name ?? provider.id ?? "默认连接"
            let kind = ModelConnectionKind(rawValue: provider.kind ?? "") ?? .official
            let needsReauth = provider.codex?.needsReauth ?? false
            let usable = (provider.usable ?? true) && !needsReauth
            let trimmedOwnModel = provider.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pinnedForConnection: String? = (pinnedConfigId == configId)
                ? pinnedModel?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            var items: [ModelOptionItem] = []

            if kind == .codex, let codex = provider.codex {
                let codexModels = codex.models ?? []
                if let pinned = pinnedForConnection,
                   !pinned.isEmpty,
                   !codexModels.contains(where: { $0.value == pinned }) {
                    items.append(ModelOptionItem(
                        model: pinned,
                        displayName: pinned,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: .codex,
                        efforts: [],
                        defaultEffort: codex.defaultEffort,
                        effortsSource: codex.source,
                        usable: usable,
                        needsReauth: needsReauth
                    ))
                }
                if !codexModels.isEmpty {
                    for entry in codexModels {
                        items.append(ModelOptionItem(
                            model: entry.value,
                            displayName: entry.label ?? entry.value,
                            provider: providerName,
                            modelConfigId: configId,
                            connectionKind: .codex,
                            contextWindow: nil,
                            efforts: entry.efforts ?? [],
                            defaultEffort: entry.defaultEffort ?? codex.defaultEffort,
                            effortsSource: codex.source,
                            usable: usable,
                            needsReauth: needsReauth
                        ))
                    }
                } else if let fallback = codex.defaultModel ?? provider.model, !fallback.isEmpty {
                    items.append(ModelOptionItem(
                        model: fallback,
                        displayName: fallback,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: .codex,
                        efforts: [],
                        defaultEffort: codex.defaultEffort,
                        effortsSource: codex.source,
                        usable: usable,
                        needsReauth: needsReauth
                    ))
                }
            } else if let models = provider.models, !models.isEmpty {
                // Mirror Web ModelSelector.tsx optionRows():
                // 1) Preserve pinned model if missing from connection list.
                if let pinned = pinnedForConnection,
                   !pinned.isEmpty,
                   pinned != trimmedOwnModel,
                   !models.contains(where: { $0.id == pinned }) {
                    items.append(ModelOptionItem(
                        model: pinned,
                        displayName: pinned,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                }
                // 2) A relay without a model of its own still exposes the pass-through row.
                if trimmedOwnModel.isEmpty {
                    items.append(ModelOptionItem(
                        model: "",
                        displayName: "由中转站决定",
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                } else if !models.contains(where: { $0.id == trimmedOwnModel }) {
                    // 3) Ensure the connection's own default model is never hidden if absent from models[].
                    items.append(ModelOptionItem(
                        model: trimmedOwnModel,
                        displayName: trimmedOwnModel,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: nil,
                        efforts: [],
                        defaultEffort: nil,
                        effortsSource: nil,
                        usable: usable,
                        needsReauth: false
                    ))
                }
                for entry in models {
                    let resolvedEfforts: [String]
                    if let explicit = entry.efforts, !explicit.isEmpty {
                        resolvedEfforts = explicit
                    } else if entry.effortsSource == "none" {
                        resolvedEfforts = fallbackStandardEfforts
                    } else {
                        resolvedEfforts = []
                    }
                    items.append(ModelOptionItem(
                        model: entry.id,
                        displayName: entry.displayName ?? entry.label ?? entry.name ?? entry.id,
                        provider: providerName,
                        modelConfigId: configId,
                        connectionKind: kind,
                        contextWindow: entry.contextWindow,
                        efforts: resolvedEfforts,
                        defaultEffort: entry.defaultEffort,
                        effortsSource: entry.effortsSource,
                        usable: usable,
                        needsReauth: false
                    ))
                }
            } else {
                // Mirror Web ModelSelector: third_party relays without explicit model list expose
                // a pass-through row (`model = ""` -> "由中转站决定") or their configured default model.
                items.append(ModelOptionItem(
                    model: trimmedOwnModel,
                    displayName: trimmedOwnModel.isEmpty ? "由中转站决定" : trimmedOwnModel,
                    provider: providerName,
                    modelConfigId: configId,
                    connectionKind: kind,
                    contextWindow: nil,
                    efforts: [],
                    defaultEffort: nil,
                    effortsSource: nil,
                    usable: usable,
                    needsReauth: false
                ))
            }

            connections.append(ModelConnectionOption(
                id: configId,
                name: providerName,
                kind: kind,
                defaultModel: provider.codex?.defaultModel ?? provider.model,
                usable: usable,
                needsReauth: needsReauth,
                models: items
            ))
        }
        return connections
    }
}

private struct RawModelSelectionDefault: Decodable {
    let source: String?
    let modelConfigId: String?
    let model: String?
    let effort: String?
    let connectionMissing: Bool?
}

private struct RawConnectionModelChoice: Decodable {
    let id: String
    let displayName: String?
    let label: String?
    let name: String?
    let contextWindow: Int?
    let efforts: [String]?
    let defaultEffort: String?
    let effortsSource: String?
}

private struct RawCodexModelChoice: Decodable {
    let value: String
    let label: String?
    let efforts: [String]?
    let defaultEffort: String?
}

private struct RawCodexSelectionView: Decodable {
    let defaultModel: String?
    let defaultEffort: String?
    let source: String?
    let needsReauth: Bool?
    let models: [RawCodexModelChoice]?
}

private struct RawModelProviderOption: Decodable {
    let id: String?
    let name: String?
    let kind: String?
    let model: String?
    let usable: Bool?
    let models: [RawConnectionModelChoice]?
    let codex: RawCodexSelectionView?
}

public struct SessionHydrationPayload: Sendable {
    public let messages: [ChatMessage]
    public let hasMore: Bool
    public let modelSelection: SessionModelSelectionState?
    public let followUps: [QueuedFollowUp]
    public let contextUsage: ContextUsage?

    public init(
        messages: [ChatMessage],
        hasMore: Bool,
        modelSelection: SessionModelSelectionState?,
        followUps: [QueuedFollowUp],
        contextUsage: ContextUsage?
    ) {
        self.messages = messages
        self.hasMore = hasMore
        self.modelSelection = modelSelection
        self.followUps = followUps
        self.contextUsage = contextUsage
    }
}

private struct RawModelSelectionEnvelope: Decodable {
    let selectedModelConfigId: String?
    let selectedModel: String?
    let selectedEffort: String?
    let `default`: RawModelSelectionDefault?
    let options: [RawModelProviderOption]?
}
