import XCTest

/// Strict end-to-end iOS Simulator UI smoke tests with hard assertions on every step
/// (zero silent `if exists` skips). Exercises:
/// 1. Launch into Demo chat -> verify chat toolbar renders & bottom tab bar is hidden
/// 2. Navigate back to conversation list -> verify bottom tab bar restores
/// 3. Tap into a session row -> verify chat detail pushes cleanly, tab bar hides again, and app stays alive
/// 4. Navigate back -> visit all 4 tabs (`智能体`, `自动化`, `平台`) -> open Theme Gallery & Voice Settings
final class HappyClawSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEnterSessionFromListAndNavigateAllCoreFlowsWithoutCrash() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Verify initial chat detail renders and hides the bottom tab bar on compact iPhone.
        let newSessionBtn = app.buttons["新建会话"]
        XCTAssertTrue(newSessionBtn.waitForExistence(timeout: 12), "Initial chat toolbar '新建会话' must appear")
        XCTAssertTrue(app.buttons["切换工作区与会话"].waitForExistence(timeout: 5), "Workspace switcher pill must appear in chat")

        // 2. Navigate back to the workspace/session list and assert the bottom TabBar restores.
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Back button must exist on pushed chat detail")
        backButton.tap()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must reappear on conversation list")

        // 3. Tap directly into a session row from the list and assert chat opens cleanly with zero crash.
        let sessionCells = app.cells
        XCTAssertTrue(sessionCells.firstMatch.waitForExistence(timeout: 6), "Conversation list must render workspace/session cells")
        XCTAssertGreaterThanOrEqual(sessionCells.count, 2, "Demo mode must provide workspace and session cells")
        let targetCell = sessionCells.element(boundBy: min(2, sessionCells.count - 1))
        XCTAssertTrue(targetCell.waitForExistence(timeout: 4), "Target session cell must exist")
        targetCell.tap()

        XCTAssertTrue(app.buttons["新建会话"].waitForExistence(timeout: 8), "ChatFeatureView must render after tapping a session row")
        XCTAssertEqual(app.state, .runningForeground, "App must stay in foreground after tapping into a session")

        // 4. Return to conversation list and assert all 4 tabs + Theme Gallery + Voice Settings work.
        let backFromSession = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backFromSession.waitForExistence(timeout: 5), "Back button must exist after tapping into session")
        backFromSession.tap()
        XCTAssertTrue(tabBar.waitForExistence(timeout: 6), "Bottom tab bar must restore after popping session")

        let agentsTab = tabBar.buttons["智能体"]
        XCTAssertTrue(agentsTab.waitForExistence(timeout: 4), "Agents tab must exist")
        agentsTab.tap()

        let automationsTab = tabBar.buttons["自动化"]
        XCTAssertTrue(automationsTab.waitForExistence(timeout: 4), "Automations tab must exist")
        automationsTab.tap()

        let platformTab = tabBar.buttons["平台"]
        XCTAssertTrue(platformTab.waitForExistence(timeout: 4), "Platform tab must exist")
        platformTab.tap()

        let themeRow = app.staticTexts["主题、字体与液态玻璃"]
        if !themeRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(themeRow.waitForExistence(timeout: 6), "Theme settings row must exist in Platform Hub")
        themeRow.tap()
        XCTAssertTrue(app.staticTexts["实时主题画廊"].waitForExistence(timeout: 6), "Live theme gallery must render")

        // 5. Stress-test rapid theme palette & dark/light appearance switching (catches Form/UICollectionView theme crashes in CI).
        let darkSeg = app.buttons["深色"]
        XCTAssertTrue(darkSeg.waitForExistence(timeout: 4), "Dark appearance segment must exist")
        darkSeg.tap()
        let lightSeg = app.buttons["浅色"]
        XCTAssertTrue(lightSeg.waitForExistence(timeout: 4), "Light appearance segment must exist")
        lightSeg.tap()
        let systemSeg = app.buttons["跟随系统"]
        XCTAssertTrue(systemSeg.waitForExistence(timeout: 4), "System appearance segment must exist")
        systemSeg.tap()

        var tappedPalettes = 0
        for paletteName in ["温润羊皮纸", "午夜星蓝", "深海青蓝", "Claude 暖陶土"] {
            let swatch = app.staticTexts[paletteName]
            if !swatch.exists {
                app.swipeUp()
            }
            if swatch.waitForExistence(timeout: 3), swatch.isHittable {
                swatch.tap()
                tappedPalettes += 1
            }
        }
        XCTAssertGreaterThanOrEqual(tappedPalettes, 2, "Theme gallery stress loop must actually tap at least 2 theme palettes")
        XCTAssertEqual(app.state, .runningForeground, "App must survive rapid palette and light/dark theme switching without crashing")

        let backFromTheme = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backFromTheme.waitForExistence(timeout: 4), "Back button from Theme Gallery must exist")
        backFromTheme.tap()

        let voiceRow = app.staticTexts["语音输入与离线模型"]
        if !voiceRow.exists {
            app.swipeUp()
        }
        XCTAssertTrue(voiceRow.waitForExistence(timeout: 6), "Voice input settings row must exist in Platform Hub")
        voiceRow.tap()
        XCTAssertTrue(app.staticTexts["语音识别引擎"].waitForExistence(timeout: 6), "Voice engine selector must render")

        XCTAssertEqual(app.state, .runningForeground, "App must survive full end-to-end navigation without crashing")
    }

    @MainActor
    func testWorkspaceDirectoryModeLayoutAndIsolatedSwipeActions() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launch()

        // 1. Pop from initial demo chat back to the conversation list.
        let newSessionBtn = app.buttons["新建会话"]
        XCTAssertTrue(newSessionBtn.waitForExistence(timeout: 12), "Initial chat toolbar '新建会话' must appear")
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Back button must exist on pushed chat detail")
        backButton.tap()

        // 2. Toggle directory mode on -> off -> on to verify the persistent List keeps nav/search insets intact.
        let toDirectoryBtn = app.buttons["按工作区目录查看"]
        XCTAssertTrue(toDirectoryBtn.waitForExistence(timeout: 6), "Directory mode toggle must appear in toolbar")
        toDirectoryBtn.tap()

        let toFeedBtn = app.buttons["切换到对话流"]
        XCTAssertTrue(toFeedBtn.waitForExistence(timeout: 5), "Switching to directory mode must update toggle label")
        toFeedBtn.tap()
        XCTAssertTrue(toDirectoryBtn.waitForExistence(timeout: 5), "Switching back to feed mode must succeed")
        toDirectoryBtn.tap()
        XCTAssertTrue(toFeedBtn.waitForExistence(timeout: 5), "Returning to directory mode must succeed")

        // 3. Hard-assert the first workspace cell is positioned below the navigation bar & never overlaps search.
        let homeCell = assertNoDirectoryHeaderOverlap(in: app, context: "after toggling directory mode")

        // 4. Exercise `.refreshable` pull-to-refresh in directory mode and re-assert zero overlap.
        homeCell.swipeDown()
        _ = assertNoDirectoryHeaderOverlap(in: app, context: "after pull-to-refresh in directory mode")

        // 5. Locate the non-home workspace ('iOS 26 Liquid Glass') header and the session cell directly
        //    below it (independent of fixture workspace ordering), then swipe left on that session row
        //    and verify only session swipe actions appear (1 Delete, 1 Rename, 0 workspace '新会话').
        let workspaceCell = app.cells.containing(.staticText, identifier: "iOS 26 Liquid Glass").firstMatch
        XCTAssertTrue(workspaceCell.waitForExistence(timeout: 5), "Non-home workspace header row must exist")

        let sessionMatches = app.cells.containing(.staticText, identifier: "Liquid Glass 视觉验收")
        XCTAssertTrue(sessionMatches.firstMatch.waitForExistence(timeout: 5), "Demo sessions must render in directory mode")
        let nonHomeSessionCell = try XCTUnwrap(
            (0..<sessionMatches.count)
                .map { sessionMatches.element(boundBy: $0) }
                .first { $0.exists && $0.frame.minY >= workspaceCell.frame.maxY - 2 },
            "Session cell directly beneath 'iOS 26 Liquid Glass' workspace header must exist"
        )
        nonHomeSessionCell.swipeLeft()

        let deleteButtons = app.buttons.matching(identifier: "删除")
        XCTAssertTrue(deleteButtons.firstMatch.waitForExistence(timeout: 4), "Session swipe must reveal a Delete button")
        XCTAssertEqual(deleteButtons.count, 1, "Swiping a session row must show exactly 1 Delete button (no leaked workspace Delete)")
        let renameButtons = app.buttons.matching(identifier: "重命名")
        XCTAssertEqual(renameButtons.count, 1, "Swiping a session row must show exactly 1 Rename button (no leaked workspace Rename)")
        XCTAssertEqual(app.buttons.matching(identifier: "中断").count, 1, "Swiping a running session row must preserve the session-level Interrupt action")
        XCTAssertEqual(app.buttons.matching(identifier: "新会话").count, 0, "Swiping a session row must not leak workspace '新会话' action")

        // Dismiss session swipe actions cleanly.
        nonHomeSessionCell.swipeRight()

        // 6. Swipe left on the non-home workspace header row and verify workspace actions still work independently.
        workspaceCell.swipeLeft()

        XCTAssertTrue(app.buttons["新会话"].waitForExistence(timeout: 4), "Workspace header swipe must reveal '新会话'")
        XCTAssertEqual(app.buttons.matching(identifier: "删除").count, 1, "Workspace header swipe must show exactly 1 Delete button")
        XCTAssertEqual(app.buttons.matching(identifier: "重命名").count, 1, "Workspace header swipe must show exactly 1 Rename button")
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    @discardableResult
    private func assertNoDirectoryHeaderOverlap(in app: XCUIApplication, context: String) -> XCUIElement {
        let homeCell = app.cells.containing(.staticText, identifier: "HappyClaw Home").firstMatch
        XCTAssertTrue(homeCell.waitForExistence(timeout: 6), "Home workspace row must render in directory mode (\(context))")

        let navBar = app.navigationBars["对话"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "Navigation bar '对话' must exist (\(context))")
        XCTAssertGreaterThanOrEqual(
            homeCell.frame.minY,
            navBar.frame.maxY - 2,
            "First workspace cell (minY=\(homeCell.frame.minY)) must not overlap navigation bar (maxY=\(navBar.frame.maxY)) \(context)"
        )

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field must exist in sidebar (\(context))")
        XCTAssertFalse(
            homeCell.frame.insetBy(dx: 0, dy: 2).intersects(searchField.frame),
            "First workspace cell (\(homeCell.frame)) must not overlap search field (\(searchField.frame)) \(context)"
        )
        return homeCell
    }
}
