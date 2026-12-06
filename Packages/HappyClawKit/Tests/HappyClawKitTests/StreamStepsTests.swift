import Foundation
import Testing
@testable import HappyClawKit

@Suite("StreamTurnReducer")
struct StreamStepsTests {
    @Test("Reduces thinking, tool calls, and text deltas in chronological order")
    func reducesFullTurn() {
        var reducer = StreamTurnReducer()
        reducer.start()

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "**检查鉴权中间件**\n先读取 auth.ts"), nowMs: 1100)
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 420), nowMs: 1420)

        reducer.apply(
            StreamEventPayload(
                eventType: "tool_use_start",
                toolUseId: "call_1",
                toolName: "Read",
                toolInputSummary: "src/middleware/auth.ts"
            ),
            nowMs: 1500
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "tool_result",
                toolUseId: "call_1",
                toolResultPreview: "170 lines read",
                isError: false
            ),
            nowMs: 1700
        )

        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "已完成 "), nowMs: 1800)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "Bearer 认证改造。"), nowMs: 1900)
        reducer.finish(at: 2000)

        #expect(reducer.partialText == "已完成 Bearer 认证改造。")
        #expect(reducer.isStreaming == false)
        #expect(reducer.steps.count == 2)
        #expect(reducer.steps[0].kind == .thinking)
        #expect(reducer.steps[0].title == "检查鉴权中间件")
        #expect(reducer.steps[0].durationMs == 420)
        #expect(reducer.steps[1].kind == .tool)
        #expect(reducer.steps[1].toolName == "Read")
        #expect(reducer.steps[1].status == .done)
        #expect(reducer.steps[1].resultPreview == "170 lines read")
    }

    @Test("Handles subagent tasks, commentary progress, tool errors, and reset")
    func handlesTasksErrorsAndReset() {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(eventType: "commentary", text: "正在扫描仓库", progress: true),
            nowMs: 100
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_start", taskId: "t1", taskDescription: "运行测试"),
            nowMs: 200
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "t1", summary: "执行中 50%"),
            nowMs: 300
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "t1", taskStatus: "failed", summary: "退出码 1"),
            nowMs: 400
        )
        reducer.apply(
            StreamEventPayload(eventType: "tool_use_start", toolUseId: "b1", toolName: "Bash"),
            nowMs: 500
        )
        reducer.apply(
            StreamEventPayload(eventType: "tool_result", toolUseId: "b1", toolResultPreview: "Permission denied", isError: true),
            nowMs: 600
        )

        #expect(reducer.steps.count == 3)
        #expect(reducer.steps[0].kind == .text)
        #expect(reducer.steps[0].progress == true)
        #expect(reducer.steps[1].kind == .task)
        #expect(reducer.steps[1].status == .error)
        #expect(reducer.steps[1].summary == "退出码 1")
        #expect(reducer.steps[2].kind == .tool)
        #expect(reducer.steps[2].status == .error)

        reducer.reset()
        #expect(reducer.steps.isEmpty)
        #expect(reducer.partialText.isEmpty)
        #expect(reducer.isStreaming == false)
    }

    @Test("Parses AskUserQuestion frames from WebSocket JSON")
    func parsesAskUserQuestionFrame() {
        let json = """
        {
          "type": "stream_event",
          "chatJid": "web:main#agent:s1",
          "event": {
            "eventType": "tool_use_start",
            "toolUseId": "q_1",
            "toolName": "AskUserQuestion",
            "toolInput": {
              "questions": [
                {
                  "question": "选择部署策略？",
                  "options": [
                    { "label": "独立仓库", "description": "推荐，与主仓解耦" },
                    { "label": "放进 fork", "description": "同仓维护" }
                  ]
                }
              ]
            }
          }
        }
        """

        let parsed = HappyClawWebSocketClient.parseFrame(json)
        guard case let .streamEvent(chatJid, payload) = parsed else {
            Issue.record("Expected streamEvent")
            return
        }
        #expect(chatJid == "web:main#agent:s1")
        #expect(payload.questions?.count == 1)
        #expect(payload.questions?.first?.question == "选择部署策略？")
        #expect(payload.questions?.first?.options == ["独立仓库", "放进 fork"])
    }

    @Test("Isolates nested subagent events so main thinking never flickers or gets cleared")
    func isolatesNestedSubagentThinking() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "**主任务分析**\n检查根因"), nowMs: 1100)
        // Nested subagent starts/ends thinking or emits text — must NOT corrupt top-level thinking or partialText
        reducer.apply(StreamEventPayload(eventType: "thinking_start", parentToolUseId: "sub_1", isNested: true), nowMs: 1200)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "子任务内部思考", parentToolUseId: "sub_1", isNested: true), nowMs: 1250)
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 50, parentToolUseId: "sub_1", isNested: true), nowMs: 1260)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "子任务输出不应混入主回复", parentToolUseId: "sub_1", isNested: true), nowMs: 1300)

        #expect(reducer.isThinkingActive == true)
        #expect(reducer.partialText.isEmpty)
        #expect(reducer.combinedThinkingText.contains("主任务分析"))
        #expect(!reducer.combinedThinkingText.contains("子任务内部思考"))
        #expect(reducer.latestThinkingTitle == "主任务分析")
        #expect(reducer.phaseLabel == "思考中")

        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 500), nowMs: 1500)
        #expect(reducer.isThinkingActive == false)
        #expect(reducer.totalThinkingDurationMs == 500)
    }

    @Test("applySnapshot hydrates active thinking, partial text, and active tools idempotently")
    func hydratesFromStreamSnapshot() {
        var reducer = StreamTurnReducer()
        let snapshot = StreamSnapshotPayload(
            partialText: "已定位到问题：",
            thinkingText: "**排查丢消息**\n核对 WS 路由",
            thinkingDurationMs: 1800,
            thinkingStartedAt: nil,
            isThinking: true,
            awaitingModel: false,
            activeTools: [
                StreamSnapshotActiveTool(toolUseId: "tool-1", toolName: "Grep", skillName: nil, toolInputSummary: "new_message", isNested: false)
            ],
            systemStatus: nil,
            turnId: "turn-snap-1",
            progress: ["检索关键代码"]
        )
        reducer.applySnapshot(snapshot, nowMs: 2000)

        #expect(reducer.isStreaming == true)
        #expect(reducer.partialText == "已定位到问题：")
        #expect(reducer.combinedThinkingText.contains("排查丢消息"))
        #expect(reducer.steps.contains(where: { $0.kind == .tool && $0.toolName == "Grep" }))
        #expect(reducer.steps.contains(where: { $0.kind == .text && $0.text == "检索关键代码" }))

        // Applying a second snapshot with empty partialText must not wipe already accumulated text
        let sparseSnapshot = StreamSnapshotPayload(partialText: "", thinkingText: "", isThinking: false)
        reducer.applySnapshot(sparseSnapshot, nowMs: 2500)
        #expect(reducer.partialText == "已定位到问题：")
    }

    @Test("status:interrupted freezes partial output and blocks late deltas until next run")
    func interruptedStatusFreezesTurnAndIgnoresLateDeltas() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 100))
        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 100_000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "分析代码"), nowMs: 100_500)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "部分输出"), nowMs: 101_000)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Bash"), nowMs: 101_500)

        reducer.apply(StreamEventPayload(eventType: "status", statusText: "interrupted"), nowMs: 102_000)

        #expect(reducer.isStreaming == false)
        #expect(reducer.isInterrupted == true)
        #expect(reducer.isActivelyRunning == false)
        #expect(reducer.shouldDisplayLiveTurn == true)
        #expect(reducer.phaseLabel == "已停止")
        #expect(reducer.partialText == "部分输出")
        #expect(reducer.interruptedAt == Date(timeIntervalSince1970: 102))
        #expect(reducer.steps.allSatisfy { $0.status != .running })

        // Late-arriving deltas must not mutate a frozen interrupted turn
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "迟到文本"), nowMs: 103_000)
        #expect(reducer.partialText == "部分输出")
        #expect(reducer.isStreaming == false)
        #expect(reducer.isInterrupted == true)

        // Starting a fresh turn clears interrupted state
        reducer.reset()
        reducer.start(startedAt: Date(timeIntervalSince1970: 110))
        #expect(reducer.isInterrupted == false)
        #expect(reducer.isActivelyRunning == true)
    }

    @Test("applySnapshot with interrupted systemStatus hydrates as frozen")
    func snapshotInterruptedHydratesFrozen() {
        var reducer = StreamTurnReducer()
        let snapshot = StreamSnapshotPayload(
            partialText: "已被中断的内容",
            thinkingText: "",
            isThinking: false,
            systemStatus: "interrupted"
        )
        reducer.applySnapshot(snapshot, nowMs: 5000)
        #expect(reducer.isInterrupted == true)
        #expect(reducer.isStreaming == false)
        #expect(reducer.shouldDisplayLiveTurn == true)
        #expect(reducer.phaseLabel == "已停止")
        #expect(reducer.partialText == "已被中断的内容")
    }

    @Test("ChatMessage decodes finalization_reason and maps __system__ markers")
    func systemMessageAndFinalizationReasonDecoding() throws {
        let interruptMarker = ChatMessage(
            id: "sys-1",
            chatJid: "web:main#agent:s1",
            sender: "__system__",
            senderName: "system",
            content: "query_interrupted",
            timestamp: "2026-12-06T00:00:00Z",
            isFromMe: true
        )
        #expect(interruptMarker.isSystemMessage == true)
        #expect(interruptMarker.systemMessagePresentation == .init(style: .divider, text: "已停止"))

        let errorMarker = ChatMessage(
            id: "sys-2",
            chatJid: "web:main#agent:s1",
            sender: "__system__",
            senderName: "system",
            content: "agent_error:模型配额不足",
            timestamp: "2026-12-06T00:00:01Z",
            isFromMe: true
        )
        #expect(errorMarker.systemMessagePresentation == .init(style: .error, text: "模型配额不足"))

        let partialJSON = Data(#"""
        {
          "id": "msg-p1",
          "chat_jid": "web:main#agent:s1",
          "sender": "assistant",
          "sender_name": "HappyClaw",
          "content": "说到一半",
          "timestamp": "2026-12-06T00:00:02Z",
          "is_from_me": true,
          "source_kind": "interrupt_partial",
          "finalization_reason": "interrupted"
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: partialJSON)
        #expect(decoded.isSystemMessage == false)
        #expect(decoded.finalizationReason == "interrupted")
        #expect(decoded.isInterruptedPartial == true)
    }

    @Test("StreamingStep decodes snake_case fields, kind/status aliases, object tool_input, and deterministic fallback IDs")
    func resilientStepKindStatusAndSnakeCaseDecoding() throws {
        let json = """
        [
          { "kind": "thought", "status": "in_progress", "text": "思考中" },
          { "kind": "function_call", "status": "failed", "tool_name": "Bash", "tool_input": { "cmd": "ls" }, "tool_use_id": "tu-1", "is_error": true },
          { "kind": "subagent", "status": "completed", "task_id": "t-1", "task_description": "调研", "duration_ms": 950.4 },
          { "kind": "commentary", "status": "future_state", "text": "阶段进展" }
        ]
        """
        let decoded1 = try JSONDecoder().decode([StreamingStep].self, from: Data(json.utf8))
        let decoded2 = try JSONDecoder().decode([StreamingStep].self, from: Data(json.utf8))
        #expect(decoded1.count == 4)
        #expect(decoded1[0].kind == .thinking)
        #expect(decoded1[0].status == .running)
        #expect(decoded1[0].id == decoded2[0].id)
        #expect(decoded1[1].kind == .tool)
        #expect(decoded1[1].status == .error)
        #expect(decoded1[1].toolName == "Bash")
        #expect(decoded1[1].toolInput?.contains("ls") == true)
        #expect(decoded1[1].toolUseId == "tu-1")
        #expect(decoded1[2].kind == .task)
        #expect(decoded1[2].status == .done)
        #expect(decoded1[2].taskId == "t-1")
        #expect(decoded1[2].durationMs == 950)
        #expect(decoded1[3].kind == .text)
        #expect(decoded1[3].status == .unknown)
    }
}
