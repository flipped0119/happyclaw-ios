import Foundation
import Testing
@testable import HappyClawCore

@Suite("HCStateCache & HCCoalescedRefresh")
struct StateCacheTests {
    @Test("HCStateCache round-trips snapshots and clears cleanly on sign-out")
    func stateCacheRoundTripAndClear() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let initial = Sample(names: ["Home", "HappyClaw"])
        HCStateCache.saveSync("workspaces", value: initial, in: dir)
        let loaded = HCStateCache.load("workspaces", as: Sample.self, in: dir)
        #expect(loaded == initial)

        HCStateCache.clearAll(in: dir)
        #expect(HCStateCache.load("workspaces", as: Sample.self, in: dir) == nil)
    }

    @Test("HCStateCache saveIfChanged encodes asynchronously and remove evicts a single key")
    func stateCacheAsyncSaveAndRemove() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-async-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let first = Sample(names: ["Alpha"])
        let second = Sample(names: ["Beta"])
        HCStateCache.saveIfChanged("session_a", value: first, in: dir)
        HCStateCache.saveIfChanged("session_b", value: second, in: dir)
        HCStateCache.flush()

        #expect(HCStateCache.load("session_a", as: Sample.self, in: dir) == first)
        #expect(HCStateCache.load("session_b", as: Sample.self, in: dir) == second)

        HCStateCache.remove("session_a", in: dir)
        HCStateCache.flush()

        #expect(HCStateCache.load("session_a", as: Sample.self, in: dir) == nil)
        #expect(HCStateCache.load("session_b", as: Sample.self, in: dir) == second)
    }

    @Test("HCStateCache loadAsync reads saved snapshots and clearAll prevents queued write resurrection")
    func stateCacheLoadAsyncAndClearAllGenerationGuard() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-clear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let payload = Sample(names: Array(repeating: "secret-chat-history", count: 200))
        HCStateCache.saveIfChanged("messages", value: payload, in: dir)
        let loaded = await HCStateCache.loadAsync("messages", as: Sample.self, in: dir)
        #expect(loaded == payload)

        // Enqueue multiple async writes and removes and immediately clearAll (sign-out):
        // queued operations from before clearAll MUST NOT resurrect or erase post-clearAll data.
        for index in 0 ..< 16 {
            HCStateCache.saveIfChanged("queued_\(index)", value: Sample(names: ["leaked-\(index)"]), in: dir)
        }
        HCStateCache.remove("messages", in: dir)
        HCStateCache.clearAll(in: dir)
        HCStateCache.flush()

        for index in 0 ..< 16 {
            #expect(await HCStateCache.loadAsync("queued_\(index)", as: Sample.self, in: dir) == nil)
        }
        #expect(await HCStateCache.loadAsync("messages", as: Sample.self, in: dir) == nil)

        // Subsequent writes after clearAll belong to the new generation and persist normally.
        let fresh = Sample(names: ["new-account"])
        HCStateCache.saveIfChanged("messages", value: fresh, in: dir)
        #expect(await HCStateCache.loadAsync("messages", as: Sample.self, in: dir) == fresh)
    }

    @Test("HCCoalescedRefresh deduplicates concurrent refreshes and respects TTL")
    @MainActor
    func coalescedRefreshDeduplicatesAndRespectsTTL() async {
        final class Box { var count = 0 }
        let coalescer = HCCoalescedRefresh()
        let box = Box()

        let t1 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                try? await Task.sleep(for: .milliseconds(30))
                return true
            }
        }
        let t2 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                return true
            }
        }
        await t1.value
        await t2.value
        #expect(box.count == 1)

        // Fresh within TTL -> skipped
        await coalescer.run(key: "agents", ttl: 60) {
            box.count += 1
            return true
        }
        #expect(box.count == 1)

        // Forced refresh bypasses TTL
        await coalescer.run(key: "agents", ttl: 60, force: true) {
            box.count += 1
            return true
        }
        #expect(box.count == 2)
    }

    @Test("HCChatScrollPolicy releases follow on user swipe-up and re-arms at bottom")
    func scrollPolicyFollowLatch() {
        var latch = HCChatScrollPolicy.FollowLatch()
        #expect(latch.isFollowing == true)

        latch = HCChatScrollPolicy.resolveFollow(
            current: latch,
            event: .geometryChanged(distanceFromBottom: 180, isStreaming: true, isUserInteracting: true)
        )
        #expect(latch.isFollowing == false)
        #expect(HCChatScrollPolicy.showsJumpToBottom(distanceFromBottom: 180, isStreaming: true, isFollowing: latch.isFollowing, hasContent: true) == true)

        latch = HCChatScrollPolicy.resolveFollow(
            current: latch,
            event: .geometryChanged(distanceFromBottom: 8, isStreaming: true, isUserInteracting: false)
        )
        #expect(latch.isFollowing == true)
        #expect(HCChatScrollPolicy.showsJumpToBottom(distanceFromBottom: 8, isStreaming: true, isFollowing: latch.isFollowing, hasContent: true) == false)
    }

    @Test("AppearancePreferences decodes legacy payloads without fontFamily cleanly")
    func appearanceLegacyFontFamilyFallback() throws {
        let json = #"{"colorScheme":"teal","appearanceMode":"dark","useAnthropicSerif":true}"#
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: Data(json.utf8))
        #expect(decoded.fontFamily == .serif)
        #expect(decoded.useAnthropicSerif == true)
    }
}

@Suite("Cancelled refresh cleanup")
@MainActor
struct CancelledRefreshTests {
    @Test func cancelledOperationReleasesKeyWithoutMarkingFresh() async {
        let coalescer = HCCoalescedRefresh()
        await coalescer.run(key: "cancelled") {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        #expect(!coalescer.isFresh("cancelled", ttl: 30))
        var reran = false
        await coalescer.run(key: "cancelled") { reran = true; return true }
        #expect(reran)
        #expect(coalescer.isFresh("cancelled", ttl: 30))
    }
}

@Suite("Chat scroll session switch policy")
struct ChatScrollSessionSwitchTests {
    @Test func initialEmptyToPopulatedSnapsWithoutAnimation() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: false,
                hasSettledInitialScroll: false,
                previousTailId: nil,
                newTailId: nil
            ) == .ignore
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: false,
                previousTailId: nil,
                newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: false,
                previousTailId: "m-49",
                newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: true,
                previousTailId: nil,
                newTailId: "m-1"
            ) == .settleWithoutAnimation
        )
    }

    @Test func subsequentMessageInSettledSessionAnimates() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true,
                hasSettledInitialScroll: true,
                previousTailId: "m-49",
                newTailId: "m-50"
            ) == .animateToBottom
        )
    }
}
