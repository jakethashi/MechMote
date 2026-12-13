import XCTest

/// Uses the library written by `tools/check_lab.py --fixture-dir`, copied into the app's
/// Application Support/MechMoteLab folder on the test simulator.
#if targetEnvironment(simulator)
final class LibraryUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func openLibrary() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.open(WorkspaceUITests.base)
        app.tabBars.buttons["Measurements"].tap()
        // An earlier failed run may have left a machine filter on.
        let filter = app.buttons["machine-filter"]
        if filter.waitForExistence(timeout: 5), filter.value as? String != "All measurements" {
            filter.tap(); app.buttons["All measurements"].tap()
        }
        let reference = app.labelled("Offline reference")
        for _ in 0..<6 where !reference.exists || !reference.isHittable { app.swipeUp() }
        try XCTSkipUnless(reference.exists && reference.isHittable,
                          "Install the local LabCheck fixture into this test simulator first.")
        return app
    }

    func testStoredMeasurementDetailAndComparison() throws {
        let app = try openLibrary()
        shot(app, "20-library")
        app.labelled("Offline reference").tap()
        let vibration = app.element("summary-vibration")
        XCTAssertTrue(wait(vibration, "exists == true AND value != 'Unavailable'", 20), "No summary for a stored measurement")
        XCTAssertFalse(app.buttons["Replay"].exists)
        XCTAssertTrue(app.sliders["Replay position"].exists)
        shot(app, "21-stored-detail")
        app.buttons["measurement-menu"].tap()
        app.buttons["Edit details"].tap()
        XCTAssertTrue(app.textFields["Measurement name"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.textFields["Speed, load or other conditions"].exists)
        app.buttons["Cancel"].tap()
        app.buttons["measurement-menu"].tap()
        let technical = app.buttons["Measurement details"]
        for _ in 0..<3 where !technical.isHittable { app.swipeUp() }
        technical.tap()
        XCTAssertTrue(app.labelled("samples ·").waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        let compare = app.buttons["compare-with"]
        for _ in 0..<3 where !compare.isHittable { app.swipeDown() }
        compare.tap()
        app.labelled("Third fixture").tap()
        XCTAssertTrue(app.element("compare-A").waitForExistence(timeout: 5))
        let result = NSPredicate(format: "identifier BEGINSWITH 'compare-difference-' OR identifier BEGINSWITH 'compare-warning-'")
        XCTAssertTrue(app.descendants(matching: .any).matching(result).firstMatch.waitForExistence(timeout: 20))
        shot(app, "22-stored-compare")
    }

    func testWholeCustomSwapAndCancel() throws {
        let app = try openLibrary()
        app.labelled("Offline reference").tap()
        app.buttons["compare-with"].tap()
        let b = app.labelled("Short reference")
        try XCTSkipUnless(b.waitForExistence(timeout: 3), "Requires the two-duration comparison fixture")
        b.tap()
        let left = app.element("compare-A"), right = app.element("compare-B")
        let wholeA = left.value as? String, wholeB = right.value as? String
        XCTAssertNotNil(wholeA); XCTAssertNotNil(wholeB); XCTAssertNotEqual(wholeA,wholeB)
        app.buttons["compare-range"].tap()
        let handle = app.element("A selection end")
        XCTAssertTrue(handle.waitForExistence(timeout: 4))
        let before = handle.value as? String
        let from = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.15, thenDragTo: from.withOffset(CGVector(dx: -50, dy: 0)))
        XCTAssertNotEqual(handle.value as? String, before)
        app.buttons["Cancel"].tap()
        XCTAssertEqual(left.value as? String,wholeA)
        app.buttons["compare-range"].tap()
        setCompareTimes(app, side: 0, start: "1", end: "3")
        app.buttons["Apply"].tap()
        let partA = left.value as? String
        XCTAssertNotEqual(partA,wholeA)
        swapComparison(app)
        XCTAssertEqual(right.value as? String,partA)
        XCTAssertEqual(left.value as? String,wholeB)
        app.buttons["compare-range"].tap()
        let whole = app.buttons["compare-whole"]
        if !whole.isHittable { app.swipeUp() }; whole.tap()
        app.buttons["Apply"].tap()
        XCTAssertEqual(right.value as? String,wholeA)
        app.buttons["compare-range"].tap()
        app.buttons["Apply"].tap()
        XCTAssertEqual(left.value as? String,wholeB)
        XCTAssertEqual(right.value as? String,wholeA)
    }

    func testDifferentGainHidesOnlyTheSoundOverlay() throws {
        let app = try openLibrary()
        app.labelled("Offline reference").tap()
        app.buttons["compare-with"].tap()
        let other = app.labelled("Different gain fixture")
        try XCTSkipUnless(other.waitForExistence(timeout: 3), "Requires the comparison gain fixture.")
        other.tap()
        let reason = "Microphone gain differs."
        XCTAssertTrue(app.element("compare-warning-Sound").waitForExistence(timeout: 10))
        XCTAssertTrue(app.element("compare-difference-Vibration").exists)
        let explore = app.buttons["compare-frequencies"]
        if !explore.isHittable { app.swipeUp() }; explore.tap()
        XCTAssertTrue(app.element("compare-spectrum").waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Sound"].tap()
        XCTAssertTrue(app.staticTexts[reason].waitForExistence(timeout: 5))
        XCTAssertFalse(app.element("compare-spectrum").exists)
        app.segmentedControls.buttons["Vibration"].tap()
        XCTAssertTrue(app.element("compare-spectrum").exists)
        XCTAssertFalse(app.staticTexts[reason].exists)
    }

    /// Optional 16 kHz fixtures from check_player.py --prepare-bench in the simulator library.
    func testEditRangeWhileCalculatingLongRecordings() throws {
        let app = XCUIApplication()
        app.open(WorkspaceUITests.base)
        app.tabBars.buttons["Measurements"].tap()
        let shorter = app.labelled("Bench 600s")
        for _ in 0..<6 where !shorter.exists || !shorter.isHittable { app.swipeUp() }
        try XCTSkipUnless(shorter.exists && shorter.isHittable, "Install the 600 s and 3600 s test recordings.")
        shorter.tap()
        app.buttons["compare-with"].tap()
        let hour = app.labelled("Bench 3600s")
        for _ in 0..<6 where !hour.exists || !hour.isHittable { app.swipeUp() }
        XCTAssertTrue(hour.exists && hour.isHittable); hour.tap()
        app.buttons["compare-range"].tap()
        setCompareTimes(app,side: 0,start: "1",end: "3")
        setCompareTimes(app,side: 1,start: "1",end: "3")
        app.buttons["Apply"].tap()
        let vibration = app.element("compare-difference-Vibration")
        XCTAssertTrue(wait(vibration, "label CONTAINS 'No difference'", 15))
        XCTAssertTrue(app.buttons["compare-range"].label.contains("Both"))
        let explore = app.buttons["compare-frequencies"]
        for _ in 0..<4 where !explore.exists || !explore.isHittable { app.swipeUp() }
        explore.tap()
        XCTAssertTrue(app.element("compare-spectrum").waitForExistence(timeout: 4))
        app.navigationBars.buttons.firstMatch.tap()
        let range = app.buttons["compare-range"]
        for _ in 0..<4 where !range.exists || !range.isHittable { app.swipeDown() }
        XCTAssertTrue(range.label.contains("Both"))
    }

    func testReadComparisonWithLargeText() throws {
        let app = try openLibrary()
        app.labelled("Offline reference").tap()
        let compare = app.buttons["compare-with"]
        for _ in 0..<4 where !compare.isHittable { app.swipeUp() }
        compare.tap()
        let other = app.labelled("Different gain fixture")
        for _ in 0..<5 where !other.exists || !other.isHittable { app.swipeUp() }
        XCTAssertTrue(other.exists && other.isHittable); other.tap()
        let a = app.element("compare-A")
        XCTAssertTrue(a.waitForExistence(timeout: 5))
        XCTAssertTrue(a.label.contains("Reference") && a.label.contains("Offline reference"))
        let range = app.buttons["compare-range"]
        XCTAssertTrue(range.label.contains("Whole recordings"))
        shot(app,"compare-large-type-identity")
        let warning = app.element("compare-warning-Sound")
        for _ in 0..<5 where !warning.exists || !warning.isHittable { app.swipeUp() }
        XCTAssertTrue(warning.label.contains("Microphone gain differs"))
        shot(app,"compare-large-type-results")
        for _ in 0..<5 where !range.isHittable { app.swipeDown() }
        range.tap()
        let handle = app.element("A selection start")
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        XCTAssertTrue((handle.value as? String)?.contains("duration") == true)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(range.exists)
    }

    func testSeekInspectAndReturnToLevels() throws {
        let app = try openLibrary()
        app.labelled("Offline reference").tap()
        let modes = app.segmentedControls["replay-view"], time = app.buttons["Go to time"]
        time.tap()
        let alert = app.alerts["Go to time"]
        alert.textFields.firstMatch.typeText("3.000001")
        XCTAssertTrue(alert.buttons["Go"].isEnabled)
        alert.buttons["Go"].tap()
        XCTAssertTrue(wait(time,"value CONTAINS '03' OR value CONTAINS ':3'",3))
        let atStart = time.value as? String
        modes.buttons["Spectrum"].tap()
        let sound = app.element("spectrogram-sound"), vibration = app.element("spectrogram-vibration")
        XCTAssertTrue(wait(sound,"value CONTAINS 'Whole recording' AND NOT (value CONTAINS 'Measured steps 0.')",10))
        let axis = try XCTUnwrap((sound.value as? String)?.components(separatedBy: ", axis ").last)
        sound.coordinate(withNormalizedOffset: CGVector(dx: 0.35,dy: 0.5)).tap()
        let inspected = time.value as? String
        XCTAssertNotEqual(inspected, atStart)
        XCTAssertTrue((sound.value as? String)?.hasSuffix(axis) == true)
        XCTAssertTrue((vibration.value as? String)?.contains("Whole recording") == true)
        modes.buttons["Levels"].tap()
        XCTAssertEqual(time.value as? String,inspected)
        XCTAssertTrue(app.element("lab-course-vibration").exists)
        modes.buttons["Spectrum"].tap()
        XCTAssertTrue(wait(sound,"value CONTAINS 'Whole recording'",5))
        XCTAssertEqual(time.value as? String,inspected)
    }

    func testTransportInLandscape() throws {
        let app = try openLibrary()
        app.labelled("Offline reference").tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let slider = app.sliders["Replay position"], play = app.buttons["Play replay"]
        XCTAssertTrue(slider.isHittable && play.isHittable)
        slider.adjust(toNormalizedSliderPosition: 0.55)
        XCTAssertTrue(play.isHittable)
        shot(app,"recorded-landscape")
    }

    func testInterruptedRecordingSaysWhy() throws {
        let app = try openLibrary()
        app.labelled("Interrupted fixture").tap()
        let warning = app.element("measurement-warning")
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertFalse(warning.label.isEmpty)
        XCTAssertFalse(app.staticTexts["Partial"].exists)
        shot(app, "23-interrupted-detail")
    }

    func testMachineFilterAndSimpleMachineForm() throws {
        let app = try openLibrary()
        let filter = app.buttons["machine-filter"]
        filter.tap()
        app.buttons["Fixture stand B"].tap()
        XCTAssertTrue(app.labelled("Offline reference").waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.labelled("Interrupted fixture").exists)
        XCTAssertEqual(filter.value as? String, "Fixture stand B")
        filter.tap()
        app.buttons["All measurements"].tap()
        XCTAssertTrue(app.labelled("Offline reference").waitForExistence(timeout: 3))
        filter.tap()
        app.buttons["Machines…"].tap()
        XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: 3))
        app.buttons["Add machine"].tap()
        XCTAssertTrue(app.textFields["Machine name"].waitForExistence(timeout: 3))
        for removed in ["Serial number", "Manufacturer", "Model", "Mounting"] { XCTAssertFalse(app.textFields[removed].exists, removed) }
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        shot(app, "24-machine-form")
        app.buttons["Cancel"].tap()
        app.buttons["Done"].tap()
    }
}
#endif
