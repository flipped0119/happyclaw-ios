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
}
