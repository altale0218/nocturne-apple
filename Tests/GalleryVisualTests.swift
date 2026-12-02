import XCTest

final class GalleryVisualTests: XCTestCase {
    @MainActor
    func testGalleryAndAccentPalette() {
        continueAfterFailure = false

        let app = XCUIApplication()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow Full Access"].firstMatch

        app.launch()
        if allow.waitForExistence(timeout: 35) {
            allow.tap()
            XCTAssertTrue(allow.waitForNonExistence(timeout: 25))
        }
        let gallery = app.collectionViews.firstMatch
        XCTAssertTrue(gallery.waitForExistence(timeout: 30))
        let release = app.alerts.buttons["OK"].firstMatch
        if release.waitForExistence(timeout: 12) { release.tap() }
        XCTAssertTrue(app.staticTexts["图库"].firstMatch.waitForExistence(timeout: 20))
        attach("gallery-at-top")
        gallery.swipeUp(velocity: .slow)
        attach("gallery-after-scroll")
        gallery.swipeDown(velocity: .fast)

        openSettings(in: app)
        let accent = app.descendants(matching: .any)["settings-accent"].firstMatch
        XCTAssertTrue(accent.waitForExistence(timeout: 20))
        XCTAssertTrue(accent.isHittable)
        let original = accent.value as? String
        accent.tap()
        let alternative = original == "#7454AA" ? "红色" : "紫色"
        let selected = alternative == "红色" ? "#BD3650" : "#7454AA"
        let swatch = app.buttons[alternative]
        XCTAssertTrue(swatch.waitForExistence(timeout: 10))
        swatch.tap()
        let apply = app.buttons["应用"]
        XCTAssertTrue(apply.isEnabled)
        attach("accent-selected")
        app.buttons["取消"].tap()
        XCTAssertTrue(accent.waitForExistence(timeout: 8))
        XCTAssertEqual(accent.value as? String, original)

        accent.tap()
        swatch.tap()
        apply.tap()
        XCTAssertTrue(accent.waitForExistence(timeout: 8))
        XCTAssertEqual(accent.value as? String, selected)

        app.terminate()
        app.launch()
        openSettings(in: app)
        XCTAssertTrue(accent.waitForExistence(timeout: 20))
        XCTAssertEqual(accent.value as? String, selected)
        app.terminate()
    }

    @MainActor
    func testBrowserWindowAndSyncSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        launchGallery(app)

        app.buttons["导航菜单"].firstMatch.tap()
        app.buttons["浏览器"].firstMatch.tap()
        let address = app.textFields["browser-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText("example.com")
        XCTAssertEqual(address.value as? String, "example.com")
        attach("browser-address-editing")
        let tabs = app.buttons["标签页"]
        XCTAssertTrue(tabs.isHittable)
        tabs.tap()
        XCTAssertTrue(app.navigationBars["browser-tab-sheet"].waitForExistence(timeout: 10), app.debugDescription)
        let addTab = app.buttons["browser-add-tab"]
        XCTAssertTrue(addTab.isHittable)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["browser-no-open-tabs"].firstMatch.waitForExistence(timeout: 5))
        attach("browser-tab-sheet")
        addTab.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))

        app.terminate()
        launchGallery(app)
        app.buttons["导航菜单"].firstMatch.tap()
        app.buttons["手机相册同步"].firstMatch.tap()
        let syncTabs = app.segmentedControls["album-sync-tabs"]
        XCTAssertTrue(syncTabs.waitForExistence(timeout: 10))
        XCTAssertEqual(syncTabs.buttons.count, 3)
        let settings = syncTabs.buttons.element(boundBy: 2)
        XCTAssertTrue(settings.isHittable)
        XCTAssertTrue(syncTabs.buttons.element(boundBy: 0).isHittable)
        XCTAssertTrue(syncTabs.buttons.element(boundBy: 1).isHittable)
        settings.tap()
        XCTAssertTrue(app.buttons["连接帮助与诊断"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["核验 Android 原件备份"].firstMatch.exists)
        XCTAssertTrue(app.switches["自动搜索附近设备"].firstMatch.exists)
        XCTAssertTrue(app.switches["同步时保持屏幕常亮"].firstMatch.exists)
        attach("album-sync-settings")
        app.terminate()
    }

    @MainActor
    func testTabletFrostAndSettingsLanguage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        launchGallery(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 20), .completed)

        let gallery = app.collectionViews.firstMatch
        gallery.swipeUp(velocity: .slow)
        attach("ipad-gallery-status-frost")
        let photo = gallery.cells.firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 15))
        photo.tap()
        let back = app.buttons["返回图库"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 15))
        attach("ipad-viewer-status-frost")
        let mediaCenter = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.47))
        mediaCenter.tap()
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !back.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 10), .completed)
        attach("ipad-viewer-fullscreen")
        mediaCenter.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in back.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
        back.tap()

        openSettings(in: app)
        let motion = app.switches["motion"].firstMatch
        XCTAssertTrue(motion.waitForExistence(timeout: 15))
        let initial = motion.value as? String
        motion.press(forDuration: 0.55)
        if motion.value as? String == initial { motion.tap() }
        XCTAssertNotEqual(motion.value as? String, initial)
        motion.tap()
        let steps = [("语言", "英语", "Language", "Follow system"),
                     ("Language", "Japanese", "言語", "システムに従う"),
                     ("言語", "繁体字中国語", "語言", "跟隨系統"),
                     ("語言", "簡體中文", "语言", "跟随系统")]
        for (label, choice, updated, appearance) in steps {
            let row = app.buttons[label].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
            let option = app.descendants(matching: .any).matching(identifier: choice).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 10))
            option.tap()
            XCTAssertTrue(app.staticTexts[updated].firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts[appearance].firstMatch.exists)
        }
    }

    @MainActor
    func testTabletUpdateRows() {
        continueAfterFailure = false
        let app = XCUIApplication()
        launchGallery(app)
        app.buttons["导航菜单"].firstMatch.tap()
        let update = app.buttons["软件更新"].firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 10))
        update.tap()
        XCTAssertTrue(app.staticTexts["接收测试版更新"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["更新源"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["检查更新"].firstMatch.exists)
        attach("tablet-update-rows")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 20), .completed)
        XCTAssertTrue(app.staticTexts["更新源"].firstMatch.waitForExistence(timeout: 10))
        attach("tablet-update-landscape")
        app.terminate()
    }

    @MainActor
    private func launchGallery(_ app: XCUIApplication) {
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        addUIInterruptionMonitor(withDescription: "Photos access") { alert in
            let button = alert.buttons["Allow Full Access"].firstMatch
            guard button.exists else { return false }
            button.tap()
            return true
        }
        let localPrompt = app.buttons["Allow Full Access"].firstMatch
        let systemPrompt = springboard.buttons["Allow Full Access"].firstMatch
        if localPrompt.waitForExistence(timeout: 5) { localPrompt.tap() }
        else if systemPrompt.waitForExistence(timeout: 5) { systemPrompt.tap() }
        if localPrompt.exists { localPrompt.tap() }
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 30))
        let release = app.alerts.buttons["OK"].firstMatch
        if release.waitForExistence(timeout: 5) { release.tap() }
        XCTAssertTrue(app.buttons["导航菜单"].firstMatch.waitForExistence(timeout: 15))
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        let nav = app.buttons["导航菜单"].firstMatch
        XCTAssertTrue(nav.waitForExistence(timeout: 20))
        nav.tap()
        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
    }

    @MainActor
    private func attach(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
