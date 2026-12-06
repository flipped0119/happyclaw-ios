import Foundation
import os
import Testing
@testable import HappyClawKit

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("HappyClawAPIClient", .serialized)
struct HappyClawAPIClientTests {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func jsonResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
        let resp = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (resp, Data(body.utf8))
    }

    @Test("Login sends X-HappyClaw-Client: ios and stores Bearer token for subsequent requests")
    func loginAndAuthenticatedMe() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, session: makeSession())

        MockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login":
                #expect(req.value(forHTTPHeaderField: "X-HappyClaw-Client") == "ios")
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok123.sig456",
                      "user": { "id": "u1", "username": "alice", "display_name": "Alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            case "/api/auth/me":
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok123.sig456")
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "user": { "id": "u1", "username": "alice", "display_name": "Alice", "role": "admin", "status": "active" },
                      "deploymentMode": "single_user_host"
                    }
                    """
                )
            case "/api/auth/logout":
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok123.sig456")
                return self.jsonResponse(url: req.url!, body: #"{"success":true}"#)
            default:
                Issue.record("Unexpected path: \(req.url?.path ?? "nil")")
                return self.jsonResponse(url: req.url!, status: 404, body: #"{"error":"not found"}"#)
            }
        }

        let outcome = try await client.login(username: "alice", password: "Password123!")
        guard case let .authenticated(user, token) = outcome else {
            Issue.record("Expected authenticated outcome")
            return
        }
        #expect(user.username == "alice")
        #expect(token == "tok123.sig456")

        let me = try await client.me()
        #expect(me.user.displayName == "Alice")
        #expect(me.deploymentMode == "single_user_host")

        try await client.logout()
        let cleared = await client.currentSessionToken()
        #expect(cleared == nil)
    }

    @Test("Login handles MFA challenge and verifies second factor")
    func loginTwoFactorFlow() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, session: makeSession())

        MockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login":
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"mfa_required":true,"challenge":"chal-xyz"}"#
                )
            case "/api/auth/login/2fa":
                #expect(req.value(forHTTPHeaderField: "X-HappyClaw-Client") == "ios")
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "mfa-tok.sig",
                      "user": { "id": "u2", "username": "bob", "role": "member", "status": "active" }
                    }
                    """
                )
            default:
                return self.jsonResponse(url: req.url!, status: 404, body: "{}")
            }
        }

        let outcome = try await client.login(username: "bob", password: "Password123!")
        guard case let .mfaRequired(challenge) = outcome else {
            Issue.record("Expected mfaRequired")
            return
        }
        #expect(challenge == "chal-xyz")

        let (user, token) = try await client.verifyTwoFactor(challenge: challenge, code: "123456")
        #expect(user.username == "bob")
        #expect(token == "mfa-tok.sig")
    }

    @Test("Login fails clearly when backend omits session_token")
    func loginWithoutBearerSupportThrows() async {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, session: makeSession())

        MockURLProtocol.handler = { req in
            self.jsonResponse(
                url: req.url!,
                body: #"{"success":true,"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
            )
        }

        do {
            _ = try await client.login(username: "alice", password: "Password123!")
            Issue.record("Expected missingSessionToken error")
        } catch let error as HappyClawAPIError {
            guard case .missingSessionToken = error else {
                Issue.record("Expected .missingSessionToken, got \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Workspaces sort home first, and 401 maps to unauthorized")
    func workspacesSortingAndUnauthorized() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())

        MockURLProtocol.handler = { req in
            if req.url?.path == "/api/groups" {
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:proj": { "name": "Project", "folder": "proj", "is_my_home": false, "lastMessageTime": "2026-12-05T10:00:00Z" },
                        "web:home": { "name": "Home", "folder": "main", "is_my_home": true, "lastMessageTime": "2026-12-04T10:00:00Z" }
                      }
                    }
                    """
                )
            }
            return self.jsonResponse(url: req.url!, status: 401, body: #"{"error":"Unauthorized"}"#)
        }

        let workspaces = try await client.fetchWorkspaces()
        #expect(workspaces.map(\.jid) == ["web:home", "web:proj"])

        do {
            _ = try await client.me()
            Issue.record("Expected unauthorized")
        } catch let error as HappyClawAPIError {
            guard case .unauthorized = error else {
                Issue.record("Expected .unauthorized, got \(error)")
                return
            }
        }
    }

    @Test("Workspace JID path segments are percent-encoded once without double-encoding")
    func workspacePathSegmentsAreEncodedOnce() async throws {
        let baseURL = URL(string: "https://claw.example.com/happyclaw/")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())

        MockURLProtocol.handler = { req in
            let absolute = req.url?.absoluteString ?? ""
            #expect(!absolute.contains("%25"))

            if absolute == "https://claw.example.com/happyclaw/api/groups/web%3Aios-app/agents" {
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"Main","created_at":"2026-12-05T08:00:00Z"}]}"#
                )
            }
            if absolute.hasPrefix("https://claw.example.com/happyclaw/api/groups/room%40g.us/messages?") {
                let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(items.contains(URLQueryItem(name: "agentId", value: "s1")))
                #expect(items.contains(URLQueryItem(name: "limit", value: "20")))
                return self.jsonResponse(url: req.url!, body: #"{"messages":[]}"#)
            }

            Issue.record("Unexpected URL: \(absolute)")
            return self.jsonResponse(url: req.url!, status: 404, body: #"{"error":"not found"}"#)
        }

        let sessions = try await client.fetchSessions(workspaceJid: "web:ios-app")
        #expect(sessions.map(\.id) == ["s1"])

        let messages = try await client.fetchMessages(workspaceJid: "room@g.us", sessionId: "s1", limit: 20)
        #expect(messages.isEmpty)
    }

    @Test("Empty 204 responses succeed for stopSession and logout")
    func emptyBodyResponsesSucceedForLogoutAndStop() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())

        MockURLProtocol.handler = { req in
            let absolute = req.url?.absoluteString ?? ""
            switch absolute {
            case "https://claw.example.com/api/groups/web%3Aios-app%23agent%3As1/interrupt",
                 "https://claw.example.com/api/auth/logout":
                return self.jsonResponse(url: req.url!, status: 204, body: "")
            default:
                Issue.record("Unexpected URL: \(absolute)")
                return self.jsonResponse(url: req.url!, status: 404, body: "{}")
            }
        }

        try await client.stopSession(workspaceJid: "web:ios-app", sessionId: "s1")
        try await client.logout()
        let token = await client.currentSessionToken()
        #expect(token == nil)
    }

    @Test("interruptSession targets exact runtime session JID and returns interrupted flag")
    func interruptSessionTargetsExactRuntimeJid() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let captured = OSAllocatedUnfairLock(initialState: (urls: [String](), methods: [String]()))

        MockURLProtocol.handler = { req in
            let absolute = req.url?.absoluteString ?? ""
            let method = req.httpMethod ?? ""
            captured.withLock {
                $0.urls.append(absolute)
                $0.methods.append(method)
            }
            if absolute == "https://claw.example.com/api/groups/web%3Abackend%23agent%3Asess-a/interrupt" {
                return self.jsonResponse(url: req.url!, body: #"{"success":true,"interrupted":true}"#)
            }
            if absolute == "https://claw.example.com/api/groups/web%3Abackend%23agent%3Asess-idle/interrupt" {
                return self.jsonResponse(url: req.url!, body: #"{"success":true,"interrupted":false}"#)
            }
            Issue.record("Unexpected URL: \(absolute)")
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let interruptedActive = try await client.interruptSession(workspaceJid: "web:backend", sessionId: "sess-a")
        let interruptedIdle = try await client.interruptSession(workspaceJid: "web:backend", sessionId: "sess-idle")

        let recorded = captured.withLock { $0 }
        #expect(interruptedActive == true)
        #expect(interruptedIdle == false)
        #expect(recorded.methods == ["POST", "POST"])
        #expect(recorded.urls == [
            "https://claw.example.com/api/groups/web%3Abackend%23agent%3Asess-a/interrupt",
            "https://claw.example.com/api/groups/web%3Abackend%23agent%3Asess-idle/interrupt"
        ])
    }

    @Test("Session CRUD uses canonical /sessions routes and supports image attachments + file upload + Web model-selection")
    func sessionCrudAttachmentsAndModelSelection() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())

        MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let method = req.httpMethod ?? "GET"

            if method == "POST" && path == "/api/groups/web:ios/sessions" {
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"session":{"id":"sess-new","name":"测试会话","status":"idle","created_at":"2026-12-06T09:00:00Z"}}"#
                )
            }
            if method == "PATCH" && path == "/api/groups/web:ios/sessions/sess-new" {
                return self.jsonResponse(url: req.url!, body: #"{"ok":true}"#)
            }
            if method == "DELETE" && path == "/api/groups/web:ios/sessions/sess-new" {
                return self.jsonResponse(url: req.url!, status: 204, body: "")
            }
            if method == "POST" && path == "/api/messages" {
                let bodyData: Data = {
                    if let direct = req.httpBody { return direct }
                    guard let stream = req.httpBodyStream else { return Data() }
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    let bufSize = 4096
                    var buf = [UInt8](repeating: 0, count: bufSize)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buf, maxLength: bufSize)
                        if read <= 0 { break }
                        collected.append(buf, count: read)
                    }
                    return collected
                }()
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                let atts = obj["attachments"] as? [[String: Any]] ?? []
                #expect(atts.count == 1)
                #expect(atts.first?["type"] as? String == "image")
                #expect(atts.first?["mimeType"] as? String == "image/jpeg")
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"messageId":"m-att-1","timestamp":"2026-12-06T09:01:00Z","delivery":"started"}"#
                )
            }
            if method == "POST" && path == "/api/groups/web:ios/files" {
                let contentType = req.value(forHTTPHeaderField: "Content-Type") ?? ""
                #expect(contentType.hasPrefix("multipart/form-data; boundary="))
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"files":[{"name":"spec.txt","path":"spec.txt","size":12}]}"#
                )
            }
            if method == "GET" && path == "/api/groups/web:ios/model-selection" {
                return self.jsonResponse(
                    url: req.url!,
                    body: #"""
                    {
                      "selectedModelConfigId": null,
                      "selectedModel": null,
                      "selectedEffort": null,
                      "default": {
                        "source": "agent",
                        "modelConfigId": "cfg-1",
                        "model": "claude-opus-4-6",
                        "effort": "high",
                        "connectionMissing": false
                      },
                      "options": [
                        {
                          "id": "cfg-1",
                          "name": "Anthropic Official",
                          "kind": "official",
                          "usable": true,
                          "defaultModel": "claude-opus-4-6",
                          "models": [
                            {
                              "id": "claude-opus-4-6",
                              "label": "Claude Opus 4.6",
                              "contextWindow": 200000,
                              "efforts": ["low", "medium", "high", "max"],
                              "defaultEffort": "high"
                            }
                          ]
                        },
                        {
                          "id": "cfg-relay",
                          "name": "公司中转站",
                          "kind": "third_party",
                          "usable": true,
                          "defaultModel": "",
                          "models": []
                        },
                        {
                          "id": "cfg-codex",
                          "name": "Codex",
                          "kind": "codex",
                          "usable": false,
                          "codex": { "needsReauth": true },
                          "models": [{ "id": "gpt-5.4", "label": "GPT-5.4" }]
                        }
                      ]
                    }
                    """#
                )
            }

            Issue.record("Unexpected request: \(method) \(path)")
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let created = try await client.createSession(workspaceJid: "web:ios", name: "测试会话")
        #expect(created.id == "sess-new")
        try await client.renameSession(workspaceJid: "web:ios", sessionId: "sess-new", name: "改名会话")
        try await client.deleteSession(workspaceJid: "web:ios", sessionId: "sess-new")

        let receipt = try await client.sendMessage(
            workspaceJid: "web:ios",
            sessionId: "sess-new",
            content: "",
            attachments: [OutgoingImageAttachment(data: "AQID", mimeType: "image/jpeg")]
        )
        #expect(receipt.messageId == "m-att-1")

        let uploaded = try await client.uploadWorkspaceFile(
            workspaceJid: "web:ios",
            fileName: "spec.txt",
            data: Data("hello world!".utf8),
            mimeType: "text/plain"
        )
        #expect(uploaded.first?.name == "spec.txt")

        let modelState = try await client.fetchModelSelection(workspaceJid: "web:ios", sessionId: "sess-new")
        #expect(modelState.defaultSource == .agent)
        #expect(modelState.connections.count == 3)
        #expect(modelState.connections[1].models.first?.isRelayPassthrough == true)
        #expect(modelState.connections[2].needsReauth == true)
        #expect(modelState.connections[2].usable == false)
        #expect(modelState.triggerLabel == "Claude Opus 4.6")
    }

    @Test("Idempotent GET automatically retries once on transient timeout error")
    func getRetriesOnceOnTransientTimeout() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let lock = NSLock()
        nonisolated(unsafe) var attempts = 0

        MockURLProtocol.handler = { req in
            let current = lock.withLock {
                attempts += 1
                return attempts
            }
            if current == 1 {
                throw URLError(.timedOut)
            }
            return self.jsonResponse(url: req.url!, body: #"{"groups":{}}"#)
        }

        let workspaces = try await client.fetchWorkspaces()
        #expect(workspaces.isEmpty)
        #expect(lock.withLock { attempts } == 2)
    }

    @Test("sendMessage retries once on transient timeout reusing the same idempotent clientMessageId")
    func sendMessageRetriesOnceWithSameIdempotencyKey() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let lock = NSLock()
        nonisolated(unsafe) var seenKeys: [String] = []

        MockURLProtocol.handler = { req in
            let bodyData: Data = {
                if let direct = req.httpBody { return direct }
                guard let stream = req.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: 4096)
                    if read <= 0 { break }
                    collected.append(buf, count: read)
                }
                return collected
            }()
            let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let key = (obj["clientMessageId"] as? String) ?? ""
            let attempt = lock.withLock { () -> Int in
                seenKeys.append(key)
                return seenKeys.count
            }
            if attempt == 1 {
                throw URLError(.timedOut)
            }
            return self.jsonResponse(
                url: req.url!,
                body: #"{"success":true,"messageId":"m-retry-1","timestamp":"2026-12-06T09:05:00Z","disposition":"started"}"#
            )
        }

        let resp = try await client.sendMessage(
            workspaceJid: "web:ios",
            sessionId: "sess-1",
            content: "hello retry"
        )
        #expect(resp.messageId == "m-retry-1")
        let recorded = lock.withLock { seenKeys }
        #expect(recorded.count == 2)
        #expect(!recorded[0].isEmpty)
        #expect(recorded[0] == recorded[1])
    }

    @Test("Workspace and session pin endpoints map to PATCH /groups/:jid and PATCH /sessions/:id and sort pinned first")
    func workspaceAndSessionPinEndpoints() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())

        MockURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "PATCH" && path == "/api/groups/web:proj" {
                return self.jsonResponse(url: req.url!, body: #"{"pinned_at":"2026-12-06T10:00:00Z"}"#)
            }
            if method == "PATCH" && path == "/api/groups/web:proj/sessions/s-1" {
                return self.jsonResponse(url: req.url!, body: #"{"success":true,"pinned_at":"2026-12-06T10:01:00Z"}"#)
            }
            if method == "GET" && path == "/api/groups" {
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:recent": { "name": "Recent", "folder": "r", "is_my_home": false, "lastMessageTime": "2026-12-06T11:00:00Z" },
                        "web:pinned": { "name": "Pinned", "folder": "p", "is_my_home": false, "pinned_at": "2026-12-06T10:00:00Z", "lastMessageTime": "2026-12-01T00:00:00Z" },
                        "web:home": { "name": "Home", "folder": "main", "is_my_home": true, "lastMessageTime": "2026-11-01T00:00:00Z" }
                      }
                    }
                    """
                )
            }
            Issue.record("Unexpected request: \(method) \(path)")
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let wsPinnedAt = try await client.setWorkspacePinned(workspaceJid: "web:proj", pinned: true)
        #expect(wsPinnedAt == "2026-12-06T10:00:00Z")

        let sessPinnedAt = try await client.setSessionPinned(workspaceJid: "web:proj", sessionId: "s-1", pinned: true)
        #expect(sessPinnedAt == "2026-12-06T10:01:00Z")

        let sorted = try await client.fetchWorkspaces()
        #expect(sorted.map(\.jid) == ["web:home", "web:pinned", "web:recent"])
    }

    @Test("fetchWorkspacesWithSessions parses single-RTT sessions_by_group and falls back cleanly when omitted")
    func fetchWorkspacesWithSessionsAndFallback() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let lock = NSLock()
        nonisolated(unsafe) var callIndex = 0

        MockURLProtocol.handler = { req in
            let query = req.url?.query ?? ""
            #expect(query.contains("include_sessions=1"))
            let idx = lock.withLock {
                callIndex += 1
                return callIndex
            }
            if idx == 1 {
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:home": { "name": "Home", "folder": "main", "is_my_home": true }
                      },
                      "sessions_by_group": {
                        "web:home": [
                          { "id": "s-1", "name": "会话 A", "status": "idle", "created_at": "2026-12-06T01:00:00Z" }
                        ]
                      }
                    }
                    """
                )
            }
            return self.jsonResponse(
                url: req.url!,
                body: """
                {
                  "groups": {
                    "web:home": { "name": "Home", "folder": "main", "is_my_home": true }
                  }
                }
                """
            )
        }

        let fast = try await client.fetchWorkspacesWithSessions()
        #expect(fast.workspaces.map(\.jid) == ["web:home"])
        #expect(fast.sessionsByWorkspace?["web:home"]?.map(\.id) == ["s-1"])

        let fallback = try await client.fetchWorkspacesWithSessions()
        #expect(fallback.workspaces.map(\.jid) == ["web:home"])
        #expect(fallback.sessionsByWorkspace == nil)
    }

    @Test("Follow-up queue endpoints and historical turn-trace endpoint map to canonical HappyClaw routes")
    func followUpsAndTurnTraceEndpoints() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let lock = NSLock()
        nonisolated(unsafe) var seenActions: [(id: String, action: String, expectedRunId: String?, content: String?)] = []

        MockURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""

            if method == "GET" && path == "/api/follow-ups" {
                #expect(query.contains("chatJid=web%3Aios%23agent%3As1") || query.contains("chatJid=web:ios%23agent:s1"))
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "items": [
                        {
                          "id": "fu-1",
                          "chat_jid": "web:ios#agent:s1",
                          "sender": "user",
                          "sender_name": "Alice",
                          "content": "排队消息 1",
                          "timestamp": "2026-12-06T02:00:00Z",
                          "delivery_status": "queued",
                          "delivery_mode": "queue"
                        }
                      ]
                    }
                    """
                )
            }

            if method == "POST" && path == "/api/follow-ups/fu-1/action" {
                let bodyData: Data = {
                    if let direct = req.httpBody { return direct }
                    guard let stream = req.httpBodyStream else { return Data() }
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buf, maxLength: 4096)
                        if read <= 0 { break }
                        collected.append(buf, count: read)
                    }
                    return collected
                }()
                let obj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
                lock.withLock {
                    seenActions.append((
                        id: "fu-1",
                        action: obj["action"] as? String ?? "",
                        expectedRunId: obj["expectedRunId"] as? String,
                        content: obj["content"] as? String
                    ))
                }
                return self.jsonResponse(url: req.url!, body: #"{"ok":true,"status":"ok"}"#)
            }

            if method == "GET" && (path == "/api/groups/web:ios#agent:s1/turn-traces/turn-77" || path == "/api/groups/web%3Aios%23agent%3As1/turn-traces/turn-77") {
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "turn_id": "turn-77",
                      "thinking": "**复盘日志**\\n定位到缓冲边界",
                      "thinking_duration_ms": 950,
                      "steps": [
                        {
                          "id": "step-read-1",
                          "kind": "tool",
                          "at": 1000,
                          "endedAt": 1200,
                          "status": "done",
                          "toolUseId": "tu-1",
                          "toolName": "Read",
                          "inputSummary": "AppStore.swift"
                        }
                      ]
                    }
                    """
                )
            }

            Issue.record("Unexpected request: \(method) \(path)?\(query)")
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let items = try await client.fetchFollowUps(chatJid: "web:ios#agent:s1")
        #expect(items.count == 1)
        #expect(items[0].id == "fu-1")
        #expect(items[0].content == "排队消息 1")

        let editResp = try await client.actOnFollowUp(
            chatJid: "web:ios#agent:s1",
            messageId: "fu-1",
            action: .edit,
            content: "已修改内容"
        )
        #expect(editResp.ok == true)

        let steerResp = try await client.actOnFollowUp(
            chatJid: "web:ios#agent:s1",
            messageId: "fu-1",
            action: .steer,
            expectedRunId: "run-42"
        )
        #expect(steerResp.ok == true)

        let recorded = lock.withLock { seenActions }
        #expect(recorded.count == 2)
        #expect(recorded[0].action == "edit")
        #expect(recorded[0].content == "已修改内容")
        #expect(recorded[1].action == "steer")
        #expect(recorded[1].expectedRunId == "run-42")

        let trace = try await client.fetchTurnTrace(chatJid: "web:ios#agent:s1", turnId: "turn-77")
        #expect(trace.turnId == "turn-77")
        #expect(trace.resolvedSteps.contains(where: { $0.kind == .thinking && ($0.text?.contains("复盘日志") ?? false) }))
        #expect(trace.resolvedSteps.contains(where: { $0.kind == .tool && $0.toolName == "Read" }))
    }

    @Test("createAutomation sends canonical AutomationCreateSchema payload with sessionMode and decodes automation envelope")
    func createAutomationPayloadMatchesServerSchema() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok.sig", session: makeSession())
        let lock = NSLock()
        nonisolated(unsafe) var capturedJSON: [String: Any] = [:]

        MockURLProtocol.handler = { req in
            #expect(req.httpMethod == "POST")
            #expect(req.url?.path == "/api/automations")
            let bodyData: Data = {
                if let direct = req.httpBody { return direct }
                guard let stream = req.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: 4096)
                    if read <= 0 { break }
                    collected.append(buf, count: read)
                }
                return collected
            }()
            if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                lock.withLock { capturedJSON = obj }
            }
            return self.jsonResponse(
                url: req.url!,
                status: 201,
                body: """
                {
                  "automation": {
                    "id": "auto-99",
                    "name": "每日晨报",
                    "prompt": "总结昨日进展",
                    "status": "active",
                    "schedule": { "kind": "cron", "cronExpr": "0 9 * * *" },
                    "silentWhenIdle": true,
                    "workspaceJid": "web:home"
                  }
                }
                """
            )
        }

        let created = try await client.createAutomation(
            workspaceJid: "web:home",
            name: "每日晨报",
            prompt: "总结昨日进展",
            scheduleKind: "cron",
            cronExpr: "0 9 * * *",
            silentWhenIdle: true
        )
        #expect(created.id == "auto-99")
        #expect(created.name == "每日晨报")
        let payload = lock.withLock { capturedJSON }
        #expect(payload["workspaceJid"] as? String == "web:home")
        #expect(payload["sessionMode"] as? String == "fresh")
        #expect(payload["session"] == nil)
        let sched = try #require(payload["schedule"] as? [String: Any])
        #expect(sched["kind"] as? String == "cron")
        #expect(sched["cronExpr"] as? String == "0 9 * * *")
    }

    @Test("HCDiagnosticsLog enforces bounded ring capacity and formats sanitized report")
    func diagnosticsLogRingBuffer() {
        let log = HCDiagnosticsLog(capacity: 16)
        for i in 1 ... 20 {
            log.record(category: .http, level: .info, title: "GET /api/item/\(i)", durationMs: i * 10, statusCode: 200)
        }
        let items = log.snapshot()
        #expect(items.count == 16)
        #expect(items.first?.title == "GET /api/item/20")
        let report = log.formattedReport(limit: 2)
        #expect(report.contains("GET /api/item/20"))
        #expect(report.contains("HTTP 200"))
        log.clear()
        #expect(log.snapshot().isEmpty)
    }

    @Test("HappyClawAPIClient coalesces concurrent GETs and serves/invalidates short-TTL response cache")
    func inFlightCoalescingAndReadThroughCache() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok.sig",
            session: makeSession(),
            enableResponseCache: true
        )
        let lock = NSLock()
        nonisolated(unsafe) var networkHits = 0

        MockURLProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            if method == "GET" && path == "/api/groups" {
                lock.withLock { networkHits += 1 }
                return self.jsonResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:home":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if method == "PATCH" && path == "/api/groups/web:home" {
                return self.jsonResponse(url: req.url!, body: #"{"pinned_at":"2026-12-06T09:00:00Z"}"#)
            }
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        // First call populates short-TTL cache; second call hits cache with 0 wire traffic.
        let first = try await client.fetchWorkspaces()
        let second = try await client.fetchWorkspaces()
        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(lock.withLock { networkHits } == 1)

        // Write mutation invalidates /api/groups cache so next GET hits network again.
        _ = try await client.setWorkspacePinned(workspaceJid: "web:home", pinned: true)
        let third = try await client.fetchWorkspaces()
        #expect(third.count == 1)
        #expect(lock.withLock { networkHits } == 2)
    }

    @Test("HappyClawAPIClient revalidates weak ETag via If-None-Match -> 304 and supports 1-RTT session hydrate + WS resume ack")
    func etag304SessionHydrateAndWsResumeAck() async throws {
        let baseURL = URL(string: "https://claw.example.com")!
        let client = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok.sig",
            session: makeSession(),
            enableResponseCache: false
        )
        let lock = NSLock()
        nonisolated(unsafe) var sawIfNoneMatch = false

        MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/groups" {
                if req.value(forHTTPHeaderField: "If-None-Match") == #"W/"etag-v1""# {
                    lock.withLock { sawIfNoneMatch = true }
                    let resp = HTTPURLResponse(
                        url: req.url!,
                        statusCode: 304,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["ETag": #"W/"etag-v1""#]
                    )!
                    return (resp, Data())
                }
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "ETag": #"W/"etag-v1""#,
                    ]
                )!
                return (resp, Data(#"{"groups":{"web:home":{"name":"Home","folder":"main","is_my_home":true}}}"#.utf8))
            }
            if path == "/api/groups/web:home/sessions/s-1/hydrate" {
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [{"id":"m1","chat_jid":"web:home#agent:s-1","sender":"u","sender_name":"User","content":"hi","timestamp":"2026-12-06T00:00:00Z","is_from_me":false}],
                      "hasMore": false,
                      "modelSelection": {
                        "selectedModelConfigId": null,
                        "selectedModel": null,
                        "selectedEffort": null,
                        "default": {"source":"agent","modelConfigId":"c1","model":"claude-opus-5-5","effort":"medium","connectionMissing":false},
                        "options": [{"id":"c1","name":"cg · Opus","kind":"third_party","model":"claude-opus-5-5","usable":true,"models":[{"id":"claude-opus-5-5","efforts":["medium"],"defaultEffort":"medium","effortsSource":"declared"}]}]
                      },
                      "followUps": [],
                      "contextUsage": {"usedTokens": 16000, "contextWindow": 100000, "percentage": 16}
                    }
                    """
                )
            }
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let first = try await client.fetchWorkspaces()
        let second = try await client.fetchWorkspaces()
        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(lock.withLock { sawIfNoneMatch } == true)

        let hydrated = try await client.fetchSessionHydration(workspaceJid: "web:home", sessionId: "s-1")
        #expect(hydrated.messages.count == 1)
        #expect(hydrated.contextUsage?.percentage == 16)
        #expect(hydrated.modelSelection?.connections.count == 1)

        // Verify WS cursor extraction & ws_resume_ack parsing
        let ackFrame = #"{"type":"ws_resume_ack","afterSeq":12,"latestSeq":15,"replayed":3,"gap":false}"#
        #expect(HappyClawWebSocketClient.extractSequence(from: ackFrame) == 15)
        if case let .resumed(replayed, gap) = HappyClawWebSocketClient.parseFrame(ackFrame) {
            #expect(replayed == 3)
            #expect(gap == false)
        } else {
            Issue.record("Expected .resumed frame")
        }
    }

    @Test("HCPairingLink parses happyclaw://pair deep links and redeems one-time code for Bearer session")
    func qrPairingLinkParseAndRedeem() async throws {
        let parsed = try #require(
            HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fclaw.example.com%3A8443&code=abcdefghijklmnop12345678")
        )
        #expect(parsed.serverURL.absoluteString == "https://claw.example.com:8443")
        #expect(parsed.hostDisplay == "claw.example.com:8443")
        #expect(parsed.code == "abcdefghijklmnop12345678")
        #expect(HCPairingLink.parse("happyclaw://pair?server=https://claw.example.com&code=short") == nil)

        let client = HappyClawAPIClient(baseURL: parsed.serverURL, session: makeSession())
        MockURLProtocol.handler = { req in
            if req.httpMethod == "POST" && req.url?.path == "/api/auth/pair-codes/redeem" {
                #expect(req.value(forHTTPHeaderField: "X-HappyClaw-Client") == "ios")
                return self.jsonResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "paired-tok.sig789",
                      "user": { "id": "u-pair", "username": "alice", "display_name": "Alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            }
            return self.jsonResponse(url: req.url!, status: 404, body: "{}")
        }

        let (user, token) = try await client.redeemPairingCode(code: parsed.code, deviceName: "iPhone 18 Pro")
        #expect(user.username == "alice")
        #expect(token == "paired-tok.sig789")
        #expect(await client.currentSessionToken() == "paired-tok.sig789")
    }

    @Test("Stock HappyClaw login parses dual Set-Cookie on HTTPS and refuses __Host- cookies over plaintext HTTP")
    func stockHappyClawDualSetCookieAndNoOrigin() async throws {
        // 1. HTTPS accepts __Host-happyclaw_session from dual Set-Cookie headers
        let httpsClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            session: makeSession()
        )
        defer { MockURLProtocol.handler = nil }

        MockURLProtocol.handler = { req in
            if req.url?.path == "/api/auth/login" {
                #expect(req.value(forHTTPHeaderField: "Origin") == nil)
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "__Host-happyclaw_session=stocktok.hmac123; HttpOnly; SameSite=Strict; Path=/; Max-Age=2592000; Secure, happyclaw_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0",
                    ]
                )!
                let body = """
                { "success": true, "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" } }
                """
                return (resp, Data(body.utf8))
            }
            if req.url?.path == "/api/auth/me" {
                #expect(req.value(forHTTPHeaderField: "Origin") == nil)
                #expect(req.value(forHTTPHeaderField: "Cookie") == "__Host-happyclaw_session=stocktok.hmac123")
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                let body = """
                { "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" } }
                """
                return (resp, Data(body.utf8))
            }
            throw URLError(.badURL)
        }

        let outcome = try await httpsClient.login(username: "alice", password: "secret")
        guard case let .authenticated(user, token) = outcome else {
            Issue.record("Expected authenticated outcome from stock HappyClaw HTTPS cookie login")
            return
        }
        #expect(user.username == "alice")
        #expect(token == "cookie:__Host-happyclaw_session=stocktok.hmac123")
        let me = try await httpsClient.me()
        #expect(me.user.username == "alice")

        // 2. Plaintext HTTP MUST reject __Host- cookies and only accept plain happyclaw_session
        let httpClient = HappyClawAPIClient(
            baseURL: URL(string: "http://localhost:3000")!,
            session: makeSession()
        )
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "__Host-happyclaw_session=must_not_accept; HttpOnly; Path=/; Secure, happyclaw_session=plain.hmac456; HttpOnly; Path=/",
                ]
            )!
            let body = """
            { "success": true, "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" } }
            """
            return (resp, Data(body.utf8))
        }
        let httpOutcome = try await httpClient.login(username: "alice", password: "secret")
        guard case let .authenticated(_, httpToken) = httpOutcome else {
            Issue.record("Expected plain cookie authentication on localhost HTTP")
            return
        }
        #expect(httpToken == "cookie:happyclaw_session=plain.hmac456")
    }

    @Test("PCM16WAVEncoder builds valid 16kHz mono RIFF WAV and OpenAI-compatible transcription decodes cleanly")
    func wavEncoderAndOpenAITranscription() async throws {
        let samples: [Float] = [0.0, 0.5, -0.5, 1.0, -1.0]
        let wav = PCM16WAVEncoder.encodeWAV(samples: samples, sampleRate: 16_000)
        #expect(wav.count == 44 + samples.count * 2)
        #expect(String(data: wav.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: wav[8 ..< 12], encoding: .ascii) == "WAVE")

        defer { MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-asr")
            #expect(req.value(forHTTPHeaderField: "Content-Type")?.contains("multipart/form-data") == true)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"text":"你好 HappyClaw 语音测试","model":"qwen3","duration_ms":310}"#.utf8))
        }

        let result = try await HappyClawAPIClient.transcribeViaOpenAICompatible(
            endpointURL: URL(string: "https://asr.example.com/v1/audio/transcriptions")!,
            apiKey: "sk-test-asr",
            model: "FunAudioLLM/SenseVoiceSmall",
            wavData: wav,
            language: "zh",
            session: makeSession()
        )
        #expect(result.text == "你好 HappyClaw 语音测试")
        #expect(result.durationMs == 310)
    }

    @Test("DoubaoSAUCProtocol encodes v3 request frames and parses binary server responses")
    func doubaoSAUCProtocolCodec() throws {
        let initFrame = try DoubaoSAUCProtocol.buildFullClientRequest(language: "zh-CN")
        #expect(initFrame[0] == 0x11)
        #expect(initFrame[1] == 0x10)
        #expect(initFrame[2] == 0x10)

        let audioFrame = DoubaoSAUCProtocol.buildAudioChunkRequest(pcm16Data: Data([0x01, 0x02, 0x03, 0x04]), isLast: true)
        #expect(audioFrame[1] == 0x22)
        #expect(audioFrame.count == 12)

        // Synthetic server response frame: header 4B + seq 4B + payloadLen 4B + JSON payload
        let payload = Data(#"{"result":{"text":"豆包流式识别成功"}}"#.utf8)
        var serverFrame = Data([0x11, 0x93, 0x10, 0x00]) // fullServerResponse(9), flags=3(seq+final), json, no compression
        var seqBE = Int32(-2).bigEndian
        withUnsafeBytes(of: &seqBE) { serverFrame.append(contentsOf: $0) }
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { serverFrame.append(contentsOf: $0) }
        serverFrame.append(payload)

        let parsed = try #require(try DoubaoSAUCProtocol.parseServerFrame(serverFrame))
        #expect(parsed.text == "豆包流式识别成功")
        #expect(parsed.isFinal == true)
        #expect(parsed.sequence == -2)
    }

    @Test("OnDeviceASRModelStore enforces SHA-256 verification, atomic staging cleanup, and SherpaOnnx runtime linkage")
    func onDeviceASRModelStoreLifecycle() async throws {
        // Confirm SherpaOnnx XCFramework module is genuinely linked (not silently compiled out).
        #expect(OnDeviceASRRecognizer.isRuntimeAvailable == true)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-asr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = OnDeviceASRModelStore(baseDirectory: tempDir, session: makeSession())
        #expect(await store.isInstalled(modelId: "test-model") == false)

        let payload = Data("fake-onnx-model-bytes".utf8)
        let payloadFile = tempDir.appendingPathComponent("src.bin")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try payload.write(to: payloadFile)
        let (expectedSHA, expectedLen) = try OnDeviceASRModelStore.sha256Hex(of: payloadFile)
        try FileManager.default.removeItem(at: payloadFile)

        // 1. Tampered SHA-256 MUST throw checksumMismatch and leave zero installed/staging artifacts
        defer { MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, payload)
        }

        var caughtMismatch = false
        do {
            try await store.downloadModel(
                modelId: "tampered-model",
                files: [
                    OnDeviceASRDownloadFile(
                        name: "model.int8.onnx",
                        url: URL(string: "https://mirror.example.com/model.int8.onnx")!,
                        expectedBytes: expectedLen,
                        expectedSHA256: String(repeating: "0", count: 64)
                    ),
                ],
                onProgress: { _ in }
            )
        } catch OnDeviceASRError.checksumMismatch {
            caughtMismatch = true
        }
        #expect(caughtMismatch == true)
        #expect(await store.isInstalled(modelId: "tampered-model", requiredFiles: ["model.int8.onnx"]) == false)
        let leftoverEntries = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        #expect(leftoverEntries.isEmpty)

        // 2. Valid SHA-256 promotes atomically and deletes cleanly
        try await store.downloadModel(
            modelId: "verified-model",
            files: [
                OnDeviceASRDownloadFile(
                    name: "model.int8.onnx",
                    url: URL(string: "https://mirror.example.com/model.int8.onnx")!,
                    expectedBytes: expectedLen,
                    expectedSHA256: expectedSHA
                ),
            ],
            onProgress: { _ in }
        )
        #expect(await store.isInstalled(modelId: "verified-model", requiredFiles: ["model.int8.onnx"]) == true)
        #expect(await store.installedBytes(for: "verified-model") == expectedLen)

        try await store.deleteModel(modelId: "verified-model")
        #expect(await store.isInstalled(modelId: "verified-model", requiredFiles: ["model.int8.onnx"]) == false)
    }

    @Test("defaultSession raises per-host connection cap and disables HTTP pipelining")
    func defaultSessionConfigurationDisablesPipeliningAndRaisesConnectionCap() {
        let config = HappyClawAPIClient.defaultSession.configuration
        #expect(config.httpMaximumConnectionsPerHost >= 12)
        #expect(config.httpShouldUsePipelining == false)
    }

    @Test("fetchSessionHydration memoizes route-level 404/405/501 but not resource-level 404")
    func fetchSessionHydrationMemoizesRouteUnavailableOnly() async throws {
        defer { MockURLProtocol.handler = nil }
        let lock = NSLock()
        nonisolated(unsafe) var requestCount = 0

        // 1. Resource-level 404 ("Session not found") MUST NOT disable hydration for future calls.
        let resourceClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )
        MockURLProtocol.handler = { req in
            lock.withLock { requestCount += 1 }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"error":"Session not found","code":"SESSION_NOT_FOUND"}"#.utf8))
        }
        do {
            _ = try await resourceClient.fetchSessionHydration(workspaceJid: "web:main", sessionId: "missing")
            Issue.record("Expected HTTP 404")
        } catch let err as HappyClawAPIError {
            if case let .serverError(status, _, _) = err {
                #expect(status == 404)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
        #expect(await resourceClient.isSessionHydrationUnsupported() == false)
        #expect(lock.withLock { requestCount } == 1)

        // 2. Route-level 404 ("Cannot GET /api/groups/.../hydrate") memoizes unsupported and short-circuits.
        let routeClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )
        lock.withLock { requestCount = 0 }
        MockURLProtocol.handler = { req in
            lock.withLock { requestCount += 1 }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"error":"Cannot GET /api/groups/web:main/hydrate"}"#.utf8))
        }
        for _ in 0 ..< 2 {
            do {
                _ = try await routeClient.fetchSessionHydration(workspaceJid: "web:main", sessionId: "s1")
                Issue.record("Expected unsupported error")
            } catch let err as HappyClawAPIError {
                if case let .serverError(status, _, _) = err {
                    #expect(status == 404)
                } else {
                    Issue.record("Unexpected error: \(err)")
                }
            }
        }
        #expect(await routeClient.isSessionHydrationUnsupported() == true)
        #expect(lock.withLock { requestCount } == 1)
    }

    @Test("fetchSessionHydration memoizes 403 per workspace without disabling hydrate for owned workspaces")
    func fetchSessionHydrationMemoizesForbiddenPerWorkspaceOnly() async throws {
        defer { MockURLProtocol.handler = nil }
        let lock = NSLock()
        nonisolated(unsafe) var requestedPaths: [String] = []

        MockURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            lock.withLock { requestedPaths.append(path) }
            if path.contains("web%3Aguest") || path.contains("web:guest") {
                let resp = HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(#"{"error":"Forbidden"}"#.utf8))
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(#"{"messages":[],"hasMore":false,"followUps":[]}"#.utf8))
        }

        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )

        // First call for guest workspace hits server and gets 403 -> memoized for that workspace only.
        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:guest", sessionId: "s1")
            Issue.record("Expected HTTP 403")
        } catch let HappyClawAPIError.serverError(status, _, _) {
            #expect(status == 403)
        }
        #expect(await client.isSessionHydrationUnsupported() == false)
        #expect(await client.isSessionHydrationUnsupported(workspaceJid: "web:guest") == true)
        #expect(await client.isSessionHydrationUnsupported(workspaceJid: "web:owned") == false)

        // Second call for guest workspace short-circuits locally without another network RTT.
        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:guest", sessionId: "s2")
            Issue.record("Expected cached HTTP 403")
        } catch let HappyClawAPIError.serverError(status, _, code) {
            #expect(status == 403)
            #expect(code == "HYDRATE_FORBIDDEN")
        }

        // Owned workspace still succeeds via single-RTT /hydrate.
        let ownedPayload = try await client.fetchSessionHydration(workspaceJid: "web:owned", sessionId: "s1")
        #expect(ownedPayload.messages.isEmpty)
        #expect(lock.withLock { requestedPaths.count } == 2)

        // Changing session token clears per-workspace 403 memoization.
        await client.setSessionToken("tok-new")
        #expect(await client.isSessionHydrationUnsupported(workspaceJid: "web:guest") == false)
    }

    @Test("fetchWorkspaces decodes workspace ownership and modify permissions")
    func fetchGroupsDecodesWorkspaceOwnershipMetadata() async throws {
        defer { MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { req in
            let body = """
            {
              "groups": {
                "web:owned": {
                  "name": "My Workspace",
                  "folder": "owned",
                  "can_modify": true,
                  "is_owner": true,
                  "owner_id": "u-owner"
                },
                "web:shared": {
                  "name": "Shared Workspace",
                  "folder": "shared",
                  "canModify": false,
                  "isOwner": false,
                  "ownerId": "u-other"
                }
              }
            }
            """
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(body.utf8))
        }

        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )
        let groups = try await client.fetchWorkspaces()
        let owned = try #require(groups.first(where: { $0.jid == "web:owned" }))
        let shared = try #require(groups.first(where: { $0.jid == "web:shared" }))
        #expect(owned.canModify == true)
        #expect(owned.isOwner == true)
        #expect(owned.ownerId == "u-owner")
        #expect(shared.canModify == false)
        #expect(shared.isOwner == false)
        #expect(shared.ownerId == "u-other")
    }

    @Test("fetchTurnTrace decodes nested wrapper, snake_case, Double durations, reasoning alias, and skips corrupt steps")
    func fetchTurnTraceResilientDecodingAndNestedWrapper() async throws {
        defer { MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { req in
            let body = """
            {
              "trace": {
                "reasoning": "**先检查日志**\\n定位慢查询",
                "thinking_duration_ms": 1450.7,
                "steps": [
                  {
                    "kind": "reasoning",
                    "at": 100.5,
                    "status": "completed",
                    "text": "分析中",
                    "duration_ms": 420.2
                  },
                  "corrupt-non-object-step",
                  {
                    "kind": "tool_call",
                    "tool_name": "Grep",
                    "tool_input": { "pattern": "hydrate", "limit": 5 },
                    "status": "unknown_future_status"
                  }
                ],
                "trace": [
                  { "kind": "thinking", "text": "trace record" },
                  12345
                ]
              }
            }
            """
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(body.utf8))
        }

        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )
        let trace = try await client.fetchTurnTrace(chatJid: "web:main#agent:s1", turnId: "turn-fallback-9")
        #expect(trace.turnId == "turn-fallback-9")
        #expect(trace.thinking?.contains("先检查日志") == true)
        #expect(trace.thinkingDurationMs == 1450)
        #expect(trace.steps?.count == 2)
        #expect(trace.steps?[0].kind == .thinking)
        #expect(trace.steps?[0].status == .done)
        #expect(trace.steps?[0].durationMs == 420)
        #expect(trace.steps?[1].kind == .tool)
        #expect(trace.steps?[1].toolName == "Grep")
        #expect(trace.steps?[1].toolInput?.contains("hydrate") == true)
        #expect(trace.steps?[1].status == .unknown)
        #expect(trace.trace?.count == 1)
        #expect(trace.trace?.first?.kind == "thinking")
    }

    @Test("createWorkspace decodes ownership and modify permission metadata in snake_case and camelCase")
    func createWorkspaceDecodesOwnershipAndModifyPermissions() async throws {
        defer { MockURLProtocol.handler = nil }
        let lock = NSLock()
        nonisolated(unsafe) var callIndex = 0

        MockURLProtocol.handler = { req in
            let current = lock.withLock { callIndex += 1; return callIndex }
            let body: String
            if current == 1 {
                body = """
                {
                  "success": true,
                  "jid": "web:new-snake",
                  "group": {
                    "name": "Snake WS",
                    "folder": "snake-ws",
                    "can_modify": true,
                    "is_owner": true,
                    "owner_id": "u-creator"
                  }
                }
                """
            } else {
                body = """
                {
                  "success": true,
                  "jid": "web:new-camel",
                  "group": {
                    "name": "Camel WS",
                    "folder": "camel-ws",
                    "canModify": false,
                    "isOwner": false,
                    "ownerId": "u-other"
                  }
                }
                """
            }
            return self.jsonResponse(url: req.url!, status: 201, body: body)
        }

        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            session: makeSession()
        )
        let snake = try await client.createWorkspace(name: "Snake WS")
        #expect(snake.jid == "web:new-snake")
        #expect(snake.canModify == true)
        #expect(snake.isOwner == true)
        #expect(snake.ownerId == "u-creator")

        let camel = try await client.createWorkspace(name: "Camel WS")
        #expect(camel.jid == "web:new-camel")
        #expect(camel.canModify == false)
        #expect(camel.isOwner == false)
        #expect(camel.ownerId == "u-other")
    }

    @Test("TurnTraceData decodes data wrapper and camelCase field aliases")
    func turnTraceDataDecodesDataWrapperAndCamelCaseAliases() throws {
        let json = """
        {
          "data": {
            "turnId": "turn-camel-1",
            "reasoning": "camelCase reasoning text",
            "thinkingDurationMs": 825.9,
            "stepsDropped": 3,
            "createdAt": "2026-12-06T12:00:00Z",
            "steps": [
              {
                "kind": "thought",
                "status": "completed",
                "text": "step text",
                "durationMs": 320.4
              }
            ]
          }
        }
        """
        let decoded = try JSONDecoder().decode(TurnTraceData.self, from: Data(json.utf8))
        #expect(decoded.turnId == "turn-camel-1")
        #expect(decoded.thinking == "camelCase reasoning text")
        #expect(decoded.thinkingDurationMs == 825)
        #expect(decoded.stepsDropped == 3)
        #expect(decoded.createdAt == "2026-12-06T12:00:00Z")
        #expect(decoded.steps?.count == 1)
        #expect(decoded.steps?.first?.kind == .thinking)
        #expect(decoded.steps?.first?.status == .done)
        #expect(decoded.steps?.first?.durationMs == 320)
    }
}
