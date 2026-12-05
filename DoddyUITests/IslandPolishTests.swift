import XCTest

/// ADR-617: the real Dynamic Island in Polish, the app's default language. The offline fixture
/// (no microphone, no provider) runs with the app in Polish; the island's words and buttons
/// come from the app's Polish table, sent with each update ("Stop" stays "Stop"). Screenshots are attached to the
/// result, as `MemoryBaselineTests` does in English.
final class IslandPolishTests: XCTestCase {
    @MainActor
    func testTheNativeIslandSpeaksPolish() throws {
        let app = XCUIApplication()
        app.launchArguments = UITestLaunch.arguments(store: .inMemory, language: .polish) + ["-islandBaseline"]
        app.launch()
        XCTAssertTrue(app.buttons["island.fixture.start"].appears(timeout: 8))
        let enabled = app.staticTexts["island.fixture.activitiesEnabled"]
        XCTAssertTrue(enabled.appears(timeout: 5))
        if enabled.label != "Live Activities on" {
            throw XCTSkip("Live Activities are off on this simulator; no Dynamic Island proof claimed.")
        }
        app.buttons["island.fixture.start"].tap()
        // Wait until iOS reports the activity, as `MemoryBaselineTests` does, before going Home. Going Home
        // straight after the tap sometimes backgrounded the app before the activity started, and the island
        // stayed empty (nightly runs 46135651824, 46412056861 and 47511395010; the screenshot shows no island).
        let count = app.staticTexts["island.fixture.nativeCount"]
        XCTAssertTrue(count.appears(timeout: 5))
        XCTAssertTrue(
            pollUntil(timeout: 5) { count.exists && count.label == "1 native activities" },
            "The activity starts before the app goes Home.")
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // The compact island says what Doddy is doing in Polish ("Test activity" is "Test wyspy").
        let compact = springboard.descendants(matching: .any).matching(NSPredicate(format: "label == 'Test wyspy'")).firstMatch
        XCTAssertTrue(compact.appears(timeout: 30), "The island's words follow the app's Polish.")
        attach(springboard, name: "Native compact Island in Polish - offline labelled fixture")
        compact.press(forDuration: 1.2)
        // The owner kept "Stop" on the island in Polish too: "Zatrzymaj" didn't fit.
        let stop = springboard.buttons["Stop"]
        XCTAssertTrue(stop.appears(timeout: 15), "Stop stays Stop")
        XCTAssertTrue(springboard.buttons["Wycisz"].exists, "Mute is Wycisz")
        attach(springboard, name: "Native expanded Island in Polish - offline labelled fixture")
        stop.tap()
        app.activate()
        XCTAssertTrue(app.buttons["island.fixture.start"].appears(timeout: 10))
        // The island's Stop reaches the app's handler a few seconds after the tap (as in
        // `MemoryBaselineTests`, 20 s). This test used to end before it did, and the next test then closed the
        // app while the Stop was still on its way: iOS opened the app again by itself, without that test's launch
        // arguments, to run it, and `LaunchSmokeTests.testBackTapCard…` (the first test after this one, in
        // alphabetical order) found the Polish first-run welcome instead of Home and failed its first check
        // (run 45630608674, and the same check in runs 1741 and 1748; the screen recording shows it).
        let status = app.staticTexts["island.fixture.status"]
        XCTAssertTrue(
            pollUntil(timeout: 20) { status.exists && status.label == "Fixture ended" },
            "System Stop must reach the app handler before the test ends.")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
