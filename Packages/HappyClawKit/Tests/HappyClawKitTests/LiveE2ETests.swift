import Foundation
import Testing
@testable import HappyClawKit

@Suite("Auth & Live E2E")
struct LiveE2ETests {
    @Test("applyAuthHeader supports both Bearer and Cookie session tokens")
    func authHeaderDualMode() {
        var bearerReq = URLRequest(url: URL(string: "http://127.0.0.1:3000/api/auth/me")!)
        HappyClawAPIClient.applyAuthHeader(token: "hc_tok_123", to: &bearerReq)
        #expect(bearerReq.value(forHTTPHeaderField: "Authorization") == "Bearer hc_tok_123")
        #expect(bearerReq.value(forHTTPHeaderField: "Cookie") == nil)

        var cookieReq = URLRequest(url: URL(string: "http://127.0.0.1:3000/api/auth/me")!)
        HappyClawAPIClient.applyAuthHeader(token: "cookie:happyclaw_session=sig.val", to: &cookieReq)
        #expect(cookieReq.value(forHTTPHeaderField: "Cookie") == "happyclaw_session=sig.val")
        #expect(cookieReq.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("extractSessionCookieToken parses Set-Cookie header for standard HappyClaw servers")
    func extractCookieFromHTTPResponse() throws {
        let url = try #require(URL(string: "http://127.0.0.1:3000/api/auth/login"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Set-Cookie": "happyclaw_session=abc123.sig456; Path=/; HttpOnly; SameSite=Strict"
            ]
        ))
        let token = HappyClawAPIClient.extractSessionCookieToken(from: response, url: url)
        #expect(token == "cookie:happyclaw_session=abc123.sig456")
    }

    @Test("WebSocket parseFrame combines workspace chatJid and agentId into runtime JID")
    func parseFrameCombinesAgentId() throws {
        let streamJSON = """
        {"type":"stream_event","chatJid":"web:ws-1","agentId":"sess-9","event":{"eventType":"text_delta","text":"Hi"}}
        """
        let parsed = try #require(HappyClawWebSocketClient.parseFrame(streamJSON))
        if case let .streamEvent(chatJid, payload) = parsed {
            #expect(chatJid == "web:ws-1#agent:sess-9")
            #expect(payload.eventType == "text_delta")
            #expect(payload.text == "Hi")
        } else {
            Issue.record("Expected .streamEvent")
        }
    }

    @Test("Live server full end-to-end regression (enabled when HAPPYCLAW_E2E_URL is set)")
    func liveServerEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlStr = env["HAPPYCLAW_E2E_URL"],
              !urlStr.isEmpty,
              let baseURL = URL(string: urlStr) else {
            return
        }

        let client = HappyClawAPIClient(baseURL: baseURL)

        // 1. Auth status + Login + /api/auth/me
        let status = try await client.authStatus()
        #expect(status.initialized == true)

        let sessionToken: String
        if let presetToken = env["HAPPYCLAW_E2E_TOKEN"], !presetToken.isEmpty {
            await client.setSessionToken(presetToken)
            sessionToken = presetToken
        } else {
            let username = try #require(env["HAPPYCLAW_E2E_USERNAME"])
            let password = try #require(env["HAPPYCLAW_E2E_PASSWORD"])
            let outcome = try await client.login(username: username, password: password)
            switch outcome {
            case let .authenticated(_, token):
                sessionToken = token
            case let .mfaRequired(challenge):
                let totp = try #require(env["HAPPYCLAW_E2E_2FA"], "Account has 2FA enabled; provide HAPPYCLAW_E2E_2FA")
                let verified = try await client.verifyTwoFactor(challenge: challenge, code: totp)
                sessionToken = verified.sessionToken
            }
        }

        let me = try await client.me()
        #expect(!me.user.username.isEmpty)
        print("[E2E] 1/10 auth/me OK: user=\(me.user.username) role=\(me.user.role)")

        // Track temp resources for guaranteed cleanup
        var tempWorkspaceJid: String?
        var tempSessionId: String?
        let ws = HappyClawWebSocketClient(baseURL: baseURL, sessionToken: sessionToken)

        func cleanup() async {
            await ws.disconnect()
            if let wsJid = tempWorkspaceJid, let sid = tempSessionId {
                try? await client.stopSession(workspaceJid: wsJid, sessionId: sid)
                try? await client.deleteSession(workspaceJid: wsJid, sessionId: sid)
            }
            if let wsJid = tempWorkspaceJid {
                try? await client.deleteWorkspace(jid: wsJid)
            }
        }

        do {
            // 1b. Negative auth test: invalid password must be rejected cleanly
            if let username = env["HAPPYCLAW_E2E_USERNAME"], !username.isEmpty {
                let badClient = HappyClawAPIClient(baseURL: baseURL)
                var rejected = false
                do {
                    _ = try await badClient.login(username: username, password: "definitely-wrong-password-\(UUID().uuidString)")
                } catch {
                    rejected = true
                }
                #expect(rejected == true, "Server must reject invalid credentials")
            }

            // 2. Workspaces CRUD: list -> create -> verify -> rename -> verify
            let existingWorkspaces = try await client.fetchWorkspaces()
            #expect(!existingWorkspaces.isEmpty)
            let suffix = String(UUID().uuidString.prefix(6)).lowercased()
            let createdWs = try await client.createWorkspace(
                name: "iOS E2E 回归 \(suffix)",
                executionMode: "host"
            )
            tempWorkspaceJid = createdWs.jid
            #expect(createdWs.jid.hasPrefix("web:"))

            let renamedWsName = "iOS E2E 已重命名 \(suffix)"
            try await client.renameWorkspace(jid: createdWs.jid, name: renamedWsName)
            let afterRenameList = try await client.fetchWorkspaces()
            let foundWs = try #require(afterRenameList.first(where: { $0.jid == createdWs.jid }))
            #expect(foundWs.name == renamedWsName)
            print("[E2E] 2/10 workspace CRUD OK: jid=\(createdWs.jid) folder=\(createdWs.folder)")

            // 3. Sessions CRUD: create -> rename -> verify in list
            let createdSession = try await client.createSession(
                workspaceJid: createdWs.jid,
                name: "E2E 会话 \(suffix)"
            )
            tempSessionId = createdSession.id
            let renamedSessionName = "E2E 会话-改名 \(suffix)"
            try await client.renameSession(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                name: renamedSessionName
            )
            let sessions = try await client.fetchSessions(workspaceJid: createdWs.jid)
            let foundSession = try #require(sessions.first(where: { $0.id == createdSession.id }))
            #expect(foundSession.name == renamedSessionName)
            print("[E2E] 3/10 session CRUD OK: id=\(createdSession.id) totalSessions=\(sessions.count)")

            // 4. Model Options & Model Selection: list -> read -> switch -> verify persistence -> reset default
            let modelOptions = try await client.fetchModelOptions(workspaceJid: createdWs.jid)
            #expect(!modelOptions.isEmpty, "Expected at least one usable model option on server")
            let initialSelection = try await client.fetchModelSelection(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id
            )
            let targetOption = try #require(
                modelOptions.first(where: { $0.modelConfigId != nil }) ?? modelOptions.first
            )
            let chosenEffort = targetOption.defaultEffort ?? targetOption.efforts.first
            let updatedSelection = try await client.updateModelSelection(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                modelConfigId: targetOption.modelConfigId,
                model: targetOption.model,
                effort: chosenEffort
            )
            #expect(updatedSelection.selectedModelConfigId == targetOption.modelConfigId)
            #expect(updatedSelection.selectedModel == targetOption.model)

            // Re-fetch to verify DB persistence
            let persistedSelection = try await client.fetchModelSelection(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id
            )
            #expect(persistedSelection.selectedModelConfigId == targetOption.modelConfigId)
            #expect(persistedSelection.selectedModel == targetOption.model)

            // Reset back to workspace default
            let resetSelection = try await client.updateModelSelection(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                modelConfigId: nil,
                model: nil,
                effort: nil
            )
            #expect(resetSelection.selectedModelConfigId == nil)
            print("[E2E] 4/10 model selection OK: options=\(modelOptions.count) default=\(initialSelection.effectiveModel ?? "n/a") switched=\(targetOption.provider ?? "?")/\(targetOption.model) -> reset OK")

            // 5. WebSocket connect + Send real message + Streaming/Reply verification
            let runtimeJid = SessionAddress.runtimeJid(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            let wsStream = await ws.events()

            let wsCollector = Task { () -> (connected: Bool, receivedReply: Bool, streamEvents: Int, thinkingEvents: Int, finalText: String, wsError: String?) in
                var connected = false
                var receivedReply = false
                var streamEvents = 0
                var thinkingEvents = 0
                var reducer = StreamTurnReducer()
                var finalText = ""
                var wsError: String?

                for await event in wsStream {
                    switch event {
                    case .connected:
                        connected = true
                        print("[E2E][WS] connected")
                    case .activeRunSnapshot, .streamSnapshot, .followUpUpdate, .messageDeleted, .messageTrace:
                        break
                    case let .runStarted(jid, runId):
                        print("[E2E][WS] runStarted jid=\(jid) runId=\(runId ?? "-") (expect \(runtimeJid))")
                        if jid == runtimeJid || jid == createdWs.jid {
                            reducer.start()
                        }
                    case let .streamEvent(jid, payload):
                        if jid == runtimeJid || jid == createdWs.jid {
                            streamEvents += 1
                            if payload.eventType.hasPrefix("thinking") {
                                thinkingEvents += 1
                            }
                            reducer.apply(payload)
                        }
                    case let .agentReply(jid, text, _):
                        print("[E2E][WS] agentReply jid=\(jid) len=\(text.count)")
                        if jid == runtimeJid || jid == createdWs.jid {
                            finalText = text.isEmpty ? reducer.partialText : text
                            receivedReply = true
                            return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
                        }
                    case let .newMessage(jid, msg):
                        print("[E2E][WS] newMessage jid=\(jid) fromMe=\(msg.isFromMe) len=\(msg.content.count)")
                        if (jid == runtimeJid || jid == createdWs.jid) && msg.isFromMe && !msg.content.isEmpty {
                            finalText = msg.content
                            receivedReply = true
                            return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
                        }
                    case let .runFinished(jid, _):
                        print("[E2E][WS] runFinished jid=\(jid) partialLen=\(reducer.partialText.count)")
                        if jid == runtimeJid || jid == createdWs.jid {
                            if !reducer.partialText.isEmpty {
                                finalText = reducer.partialText
                                receivedReply = true
                            }
                            return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
                        }
                    case let .agentError(jid, err):
                        print("[E2E][WS] agentError jid=\(jid) err=\(err)")
                        if jid == runtimeJid || jid == createdWs.jid {
                            wsError = err
                            return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
                        }
                    case let .disconnected(reason):
                        print("[E2E][WS] disconnected reason=\(reason ?? "nil")")
                        wsError = "disconnected:\(reason ?? "nil")"
                        return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
                    }
                }
                return (connected, receivedReply, streamEvents, thinkingEvents, finalText, wsError)
            }

            // Wait briefly for WS handshake before posting message
            try await Task.sleep(for: .milliseconds(800))

            let sendResp = try await client.sendMessage(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                content: "请只回复四个大写字母：PONG",
                followUpBehavior: .queue
            )
            #expect(sendResp.success == true)
            #expect(sendResp.messageId != nil)
            print("[E2E] 5/10 sendMessage accepted: msgId=\(sendResp.messageId ?? "-") disposition=\(sendResp.disposition ?? "-")")

            // Wait up to 40s for real agent reply via WebSocket (or timeout cleanly)
            let wsOutcome: (connected: Bool, receivedReply: Bool, streamEvents: Int, thinkingEvents: Int, finalText: String, wsError: String?) = await withTaskGroup(
                of: (Bool, Bool, Int, Int, String, String?).self
            ) { group in
                group.addTask {
                    await wsCollector.value
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(40))
                    wsCollector.cancel()
                    return (false, false, 0, 0, "", "timeout-40s")
                }
                let first = await group.next() ?? (false, false, 0, 0, "", "cancelled")
                group.cancelAll()
                return first
            }

            // Verify persisted messages via HTTP as well (and verify chronological oldest-first order)
            let fetchedMessages = try await client.fetchMessages(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                limit: 20
            )
            if fetchedMessages.count >= 2 {
                #expect(fetchedMessages.first!.timestamp <= fetchedMessages.last!.timestamp, "fetchMessages must return oldest-first chronological order")
            }
            // Verify historical turn-trace API if server recorded a trace for this assistant reply (or on home workspace)
            var verifiedTurnTrace = false
            if let tracedMsg = fetchedMessages.last(where: { $0.isFromMe && ($0.turnId != nil || $0.hasTrace == true) }),
               let turnId = tracedMsg.turnId {
                let trace = try await client.fetchTurnTrace(chatJid: runtimeJid, turnId: turnId)
                #expect(trace.turnId == turnId)
                verifiedTurnTrace = true
                print("[E2E] 6b/10 turn-trace API OK (temp session): turnId=\(turnId) thinkingLen=\(trace.thinking?.count ?? 0) steps=\(trace.steps?.count ?? 0) trace=\(trace.trace?.count ?? 0)")
            }
            // Also test real queued follow-ups + second-WS active_run_snapshot/stream_snapshot + follow-up actions mid-run!
            let followUpProbeResp = try await client.sendMessage(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                content: "请用 8 个编号要点详细说明 Swift 6 并发与 Actor 隔离，每个要点至少写 2 句话。",
                followUpBehavior: .queue
            )
            #expect(followUpProbeResp.success == true)
            // Immediately queue 2 follow-up messages while the turn is running
            try await Task.sleep(for: .milliseconds(500))
            let q1 = try await client.sendMessage(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                content: "追问1：请再补充 Sendable 协议要点",
                followUpBehavior: .queue
            )
            let q2 = try await client.sendMessage(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                content: "追问2：请再补充 MainActor 隔离要点",
                followUpBehavior: .queue
            )
            #expect(q1.success == true)
            #expect(q2.success == true)

            // Connect a second WebSocket mid-run to verify server pushes active_run_snapshot / stream_snapshot
            let ws2 = HappyClawWebSocketClient(baseURL: baseURL, sessionToken: sessionToken)
            let ws2Stream = await ws2.events()
            let snapProbe = Task { () -> (sawActiveRunSnapshot: Bool, sawStreamSnapshot: Bool) in
                var sawActive = false
                var sawStream = false
                for await ev in ws2Stream {
                    switch ev {
                    case let .activeRunSnapshot(runs, _):
                        if runs.contains(where: { $0.chatJid == runtimeJid || $0.chatJid == createdWs.jid }) {
                            sawActive = true
                        }
                    case let .streamSnapshot(jid, _, snap):
                        if jid == runtimeJid || jid == createdWs.jid {
                            sawStream = true
                            var snapReducer = StreamTurnReducer()
                            snapReducer.applySnapshot(snap)
                            #expect(snapReducer.isStreaming == true)
                        }
                    default:
                        break
                    }
                    if sawActive && sawStream { break }
                }
                return (sawActive, sawStream)
            }
            try await Task.sleep(for: .milliseconds(900))
            let liveFollowUps = try await client.fetchFollowUps(chatJid: runtimeJid)
            print("[E2E] 6c/10 mid-run follow-ups probe: q1.disposition=\(q1.disposition ?? "-") q2.disposition=\(q2.disposition ?? "-") queuedCount=\(liveFollowUps.count)")
            if let firstQueued = liveFollowUps.first {
                let editResp = try await client.actOnFollowUp(
                    chatJid: runtimeJid,
                    messageId: firstQueued.id,
                    action: .edit,
                    content: "追问1（已编辑）：补充 Sendable"
                )
                #expect(editResp.ok == true)
                if liveFollowUps.count >= 2 {
                    let moveResp = try await client.actOnFollowUp(
                        chatJid: runtimeJid,
                        messageId: liveFollowUps[1].id,
                        action: .moveUp
                    )
                    #expect(moveResp.ok == true)
                }
                let cancelResp = try await client.actOnFollowUp(
                    chatJid: runtimeJid,
                    messageId: firstQueued.id,
                    action: .cancel
                )
                #expect(cancelResp.ok == true)
                print("[E2E] 6d/10 follow-up edit/move/cancel actions OK on live server!")
            }
            // Stop the long probe run cleanly and inspect snapProbe
            try await client.stopSession(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            snapProbe.cancel()
            await ws2.disconnect()
            let snapResult = await snapProbe.value
            print("[E2E] 6e/10 second-WS snapshot sync: activeRunSnapshot=\(snapResult.sawActiveRunSnapshot) streamSnapshot=\(snapResult.sawStreamSnapshot)")

            // Also verify forceReconnect() works cleanly against live WS and no messages were dropped
            await ws.forceReconnect()
            try await Task.sleep(for: .milliseconds(400))
            let postReconnectMessages = try await client.fetchMessages(
                workspaceJid: createdWs.jid,
                sessionId: createdSession.id,
                limit: 30
            )
            #expect(postReconnectMessages.count >= fetchedMessages.count, "No previously received messages may be dropped after reconnect")

            // Also verify cursor pagination & real historical turn-trace on home workspace if available
            if let homeWs = existingWorkspaces.first(where: { $0.isMyHome == true || $0.jid == "web:main" }),
               let homeSessions = try? await client.fetchSessions(workspaceJid: homeWs.jid),
               let activeHomeSess = homeSessions.first(where: { $0.lastMessagePreview != nil }) {
                #expect(!(activeHomeSess.lastMessagePreview ?? "").isEmpty)
                let page1 = try await client.fetchMessagesPage(workspaceJid: homeWs.jid, sessionId: activeHomeSess.id, limit: 10)
                if page1.messages.count >= 2 {
                    #expect(page1.messages.first!.timestamp <= page1.messages.last!.timestamp)
                }
                if !verifiedTurnTrace,
                   let tracedHomeMsg = page1.messages.last(where: { $0.isFromMe && ($0.hasTrace == true || $0.turnId != nil) }),
                   let turnId = tracedHomeMsg.turnId {
                    let homeRuntime = SessionAddress.runtimeJid(workspaceJid: homeWs.jid, sessionId: activeHomeSess.id)
                    let trace = try await client.fetchTurnTrace(chatJid: homeRuntime, turnId: turnId)
                    #expect(trace.turnId == turnId)
                    verifiedTurnTrace = true
                    print("[E2E] 6b/10 turn-trace API OK (home session): turnId=\(turnId) thinkingLen=\(trace.thinking?.count ?? 0) steps=\(trace.steps?.count ?? 0)")
                }
                if page1.hasMore, let oldest = page1.messages.first {
                    let page2 = try await client.fetchMessagesPage(
                        workspaceJid: homeWs.jid,
                        sessionId: activeHomeSess.id,
                        limit: 3,
                        before: oldest.timestamp
                    )
                    if let p2Last = page2.messages.last {
                        #expect(p2Last.timestamp <= oldest.timestamp, "Older page must precede cursor timestamp")
                    }
                }
            }
            let hasUserMessage = fetchedMessages.contains { $0.content.contains("PONG") && !$0.isFromMe }
            let assistantMessage = fetchedMessages.last(where: { $0.isFromMe })
            #expect(hasUserMessage == true)
            #expect(wsOutcome.connected == true, "WebSocket /ws must connect (wsError=\(wsOutcome.wsError ?? "none"))")
            #expect(wsOutcome.receivedReply == true, "Expected real agent reply via WebSocket (streamEvents=\(wsOutcome.streamEvents) wsError=\(wsOutcome.wsError ?? "none"))")
            let replyPreview = (assistantMessage?.content ?? wsOutcome.finalText)
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(80)
            print("[E2E] 6/10 WS streaming & reply OK: streamEvents=\(wsOutcome.streamEvents) msgs=\(fetchedMessages.count) reply=\"\(replyPreview)\"")

            // 7. Context usage, Workspace Files, Stop & Reset Session
            let ctx = try? await client.fetchContextUsage(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            let files = try await client.fetchFiles(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            try await client.stopSession(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            try await client.resetSession(workspaceJid: createdWs.jid, sessionId: createdSession.id)
            print("[E2E] 7/10 files/context/stop/reset-session OK: files=\(files.count) ctx=\(ctx?.usedTokens ?? -1)")

            // 8. Workspace Memory v2 Full CRUD: create -> list -> search -> update -> forget
            let memToken = "e2e_mem_\(suffix)"
            let createdMem = try await client.createMemoryItem(
                workspaceJid: createdWs.jid,
                kind: .fact,
                title: "E2E 临时记忆 \(memToken)",
                content: "端到端回归测试写入的临时事实 \(memToken)"
            )
            let memList = try await client.fetchMemoryItems(workspaceJid: createdWs.jid)
            #expect(memList.contains(where: { $0.id == createdMem.id }))
            let searchHits = try await client.fetchMemoryItems(workspaceJid: createdWs.jid, query: memToken)
            #expect(searchHits.contains(where: { $0.id == createdMem.id }))
            let updatedMem = try await client.updateMemoryItem(
                workspaceJid: createdWs.jid,
                itemId: createdMem.id,
                expectedRevision: createdMem.revision,
                title: "E2E 已更新记忆 \(memToken)",
                content: "更新后的记忆内容 \(memToken)"
            )
            #expect(updatedMem.revision > createdMem.revision)
            // Verify optimistic concurrency rejects stale revision
            var conflictRejected = false
            do {
                _ = try await client.updateMemoryItem(
                    workspaceJid: createdWs.jid,
                    itemId: createdMem.id,
                    expectedRevision: createdMem.revision,
                    title: "Stale write should fail",
                    content: "conflict"
                )
            } catch {
                conflictRejected = true
            }
            #expect(conflictRejected == true, "Stale expectedRevision must be rejected by server")
            try await client.forgetMemoryItem(
                workspaceJid: createdWs.jid,
                itemId: updatedMem.id,
                expectedRevision: updatedMem.revision,
                reason: "E2E cleanup"
            )
            let afterForgetList = try await client.fetchMemoryItems(workspaceJid: createdWs.jid)
            #expect(!afterForgetList.contains(where: { $0.id == updatedMem.id }))
            print("[E2E] 8/10 workspace-memory CRUD OK: create -> search -> update(rev \(updatedMem.revision)) -> forget")

            // 9. All Platform Domains (1:1 Web parity + real schema field assertions)
            let profiles = try await client.fetchAgentProfiles()
            #expect(!profiles.isEmpty)
            #expect(profiles.contains(where: { $0.isBuiltIn }))
            let automations = try await client.fetchAutomations()
            var sampleRunsCount = 0
            if let firstAuto = automations.first {
                let runs = (try? await client.fetchAutomationRuns(id: firstAuto.id)) ?? []
                sampleRunsCount = runs.count
                if let firstRun = runs.first {
                    #expect(firstRun.startedAt != nil)
                }
            }
            let workItems = try await client.fetchWorkItems()
            let skills = try await client.fetchSkills()
            let mcps = try await client.fetchMcpServers()
            if let firstMcp = mcps.first {
                #expect(firstMcp.transport != nil)
            }
            let plugins = try await client.fetchPlugins()
            let channels = try await client.fetchChannelAccounts()
            let usage = try await client.fetchUsageSummary()
            let monitor = try await client.fetchMonitorStatus()
            #expect(monitor.healthy == true)
            #expect(!monitor.uptimeDisplay.isEmpty)
            print("[E2E] 9/10 platform domains OK: profiles=\(profiles.count) auto=\(automations.count)(runs=\(sampleRunsCount)) workItems=\(workItems.count) skills=\(skills.count) mcp=\(mcps.count) plugins=\(plugins.count) channels=\(channels.count) usageTokens=\(usage.totalTokens)(models=\(usage.byModel.count)) healthy=\(monitor.healthy) uptime=\(monitor.uptimeDisplay)")

            // 10. Cleanup & verify temp workspace removed
            await cleanup()
            tempSessionId = nil
            tempWorkspaceJid = nil
            let finalWorkspaces = try await client.fetchWorkspaces()
            #expect(!finalWorkspaces.contains(where: { $0.jid == createdWs.jid }))
            print("[E2E] 10/10 cleanup verified: temp workspace & session deleted cleanly")
        } catch {
            await cleanup()
            throw error
        }
    }
}
