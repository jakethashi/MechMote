import XCTest

/// Live, Record, the saved measurement and Compare, fed by the simulated sensor of debug builds (--mm-sim-sensor).
/// The simulated sensor produces the same packets as the firmware, so everything after the radio is the real code.
#if targetEnvironment(simulator)
final class RecordingUITests: XCTestCase {
    private let arguments = WorkspaceUITests.base + ["--mm-sim-sensor"]
    override func setUp() { continueAfterFailure = false }

    private func openLive() -> XCUIApplication {
        let app = XCUIApplication()
        app.open(arguments)
        // An earlier failed run may have left Live on the spectrum.
        let levels = app.segmentedControls.buttons["Levels"]
        if levels.waitForExistence(timeout: 5), !levels.isSelected { levels.tap() }
        XCTAssertTrue(wait(app.element("vibration-reading"), "exists == true AND value != 'Unavailable'", 15), "No simulated levels")
        return app
    }

    /// Records for the given time. With `away`, most of it is spent on the other tabs.
    private func record(_ app: XCUIApplication, seconds: Double, away: Bool) {
        app.buttons["record-start"].tap()
        let notice = app.alerts["Recordings include sound"]
        if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
        let stop = app.buttons["record-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 12), "Recording did not start")
        if away {
            app.tabBars.buttons["Measurements"].tap()
            let banner = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Recording, '")).firstMatch
            XCTAssertTrue(banner.waitForExistence(timeout: 3), "No recording banner outside Live")
            shot(app, "07-recording-on-another-tab")
            Thread.sleep(forTimeInterval: seconds / 2)
            app.tabBars.buttons["Sensor"].tap()
            Thread.sleep(forTimeInterval: seconds / 2)
            XCTAssertTrue(banner.exists)
            banner.tap()
            XCTAssertTrue(app.tabBars.buttons["Live"].isSelected)
            XCTAssertTrue(stop.waitForExistence(timeout: 3))
        } else {
            Thread.sleep(forTimeInterval: seconds)
        }
        stop.tap()
    }

    func testWeakSignalDrainingBufferAndRecovery() {
        let app = XCUIApplication()
        app.open(arguments + ["--mm-sim-link-loss", "-liveView", "spectrum"])
        let plot = app.element("spectrogram-sound")
        XCTAssertTrue(plot.waitForExistence(timeout: 10))
        let warning = app.element("link-warning")
        XCTAssertFalse(warning.exists)
        XCTAssertTrue(warning.waitForExistence(timeout: 18))
        XCTAssertTrue(wait(warning, "label == 'Sensor stream interrupted'", 16))
        let vibration = app.element("spectrogram-vibration"), record = app.buttons["record-start"]
        XCTAssertTrue(plot.isHittable && vibration.isHittable && record.isHittable)
        XCTAssertLessThan(plot.frame.maxY, vibration.frame.minY)
        XCTAssertLessThan(vibration.frame.maxY, record.frame.minY)
        shot(app, "weak-link-empty-buffer")
        XCTAssertTrue(warning.waitForNonExistence(timeout: 18))
    }

    func testLevelsStaysQuietDuringRawIMUOutage() {
        let app = XCUIApplication()
        app.open(arguments + ["--mm-sim-link-loss", "-liveView", "levels"])
        let reading = app.element("vibration-reading")
        XCTAssertTrue(wait(reading, "exists == true AND value != 'Unavailable'", 10))
        // Levels keep arriving every 40 ms while RSSI weakens and raw IMU stops for 9 s.
        XCTAssertFalse(app.element("link-warning").waitForExistence(timeout: 24))
        XCTAssertTrue(reading.exists)
    }

    func testSpectrumRendersRealGapAndShortWindowSeparately() throws {
        let app = XCUIApplication()
        app.open(arguments + ["--mm-sim-link-loss", "-liveView", "spectrum"])
        let sound = app.element("spectrogram-sound")
        XCTAssertTrue(sound.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 8) // Allow the injected loss to reach the delayed display.
        XCTAssertTrue(app.staticTexts["Blue marks show shorter measured intervals."].waitForExistence(timeout: 20))
        app.buttons["Hold spectrum"].tap()
        XCTAssertTrue(app.staticTexts["Gray columns with an amber edge mark missing data."].exists)
        let image = try XCTUnwrap(sound.screenshot().image.cgImage)
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w*h*4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        func contains(_ r: Int, _ g: Int, _ b: Int) -> Bool {
            stride(from: 0, to: pixels.count, by: 4).contains { i in
                abs(Int(pixels[i])-r) <= 5 && abs(Int(pixels[i+1])-g) <= 5 && abs(Int(pixels[i+2])-b) <= 5
            }
        }
        XCTAssertTrue(contains(98, 200, 214), "Missing marker for the measured 100 ms FFT")
        XCTAssertTrue(contains(220, 178, 109) && contains(62, 72, 84), "Missing explicit gap")
    }

    func testSpectrumFillsFromLeftAndCanSwitchToLevels() throws {
        let app = XCUIApplication()
        app.open(arguments + ["-liveView", "spectrum"])
        let plot = app.element("spectrogram-sound")
        XCTAssertTrue(wait(plot, "value CONTAINS 'Measured steps' AND NOT (value CONTAINS 'Measured steps 0,')", 10))
        // Exclude the frequency labels on the left. The reference color is the
        // empty Metal surface. Horizontal grid lines occupy a minority of rows.
        func measuredWidth() throws -> Double {
            let image = try XCTUnwrap(plot.screenshot().image.cgImage)
            let w = 160, h = 50
            var rgb = [UInt8](repeating: 0, count: w*h*4)
            try rgb.withUnsafeMutableBytes { bytes in
                let ctx = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            let left = Int(ceil(40 / plot.frame.width * Double(w))) + 1
            var measured = [Int]()
            for x in left..<(w-2) {
                let colored = (4..<(h-4)).filter { y in
                    let i = (y*w+x)*4
                    return abs(Int(rgb[i])-10) + abs(Int(rgb[i+1])-12) + abs(Int(rgb[i+2])-21) > 16
                }.count
                if colored > h/2 { measured.append(x) }
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(measured.first), left+1)
            return Double(try XCTUnwrap(measured.last) - left + 1) / Double(w - left)
        }
        let first = try measuredWidth()
        XCTAssertLessThan(first, 0.80)
        Thread.sleep(forTimeInterval: 2)
        let second = try measuredWidth()
        XCTAssertGreaterThan(second, first + 0.08)
        XCTAssertLessThan(second, 1)
        app.segmentedControls.buttons["Levels"].tap()
        XCTAssertTrue(app.element("vibration-reading").waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Spectrum"].tap()
        XCTAssertTrue(plot.waitForExistence(timeout: 5))
    }

    func testLiveLevelsSpectrumAndDisplayOptions() {
        let app = openLive()
        XCTAssertFalse(app.element("connection-prompt").exists)
        XCTAssertTrue(app.buttons["record-start"].isEnabled)
        shot(app, "06-live-levels")
        let reading = app.element("vibration-reading")
        XCTAssertFalse(app.buttons["live-options"].exists)
        func openAdvanced() {
            app.buttons["open-settings"].tap()
            app.buttons["Advanced"].tap()
        }
        func choose(_ setting: String, _ option: String) {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", setting)).firstMatch.tap()
            app.buttons[option].tap()
        }
        openAdvanced()
        choose("Vibration axis", "X axis")
        choose("Levels time range", "60 s")
        app.buttons["Done"].tap()
        XCTAssertTrue(wait(reading, "label == 'Vibration RMS · X axis'", 5))
        XCTAssertTrue(wait(app.element("Vibration trend"), "value == 'Last 60 seconds'", 5))
        openAdvanced()
        choose("Vibration axis", "Total")
        choose("Levels time range", "10 s")
        app.buttons["Done"].tap()
        XCTAssertTrue(wait(reading, "label == 'Vibration RMS · Total'", 5))
        XCTAssertTrue(wait(app.element("Vibration trend"), "value == 'Last 10 seconds'", 5))
        app.segmentedControls.buttons["Spectrum"].tap()
        XCTAssertTrue(app.staticTexts["Spectrogram"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Spectrum details"].exists)
        Thread.sleep(forTimeInterval: 3)
        shot(app, "06b-live-spectrum")
        app.segmentedControls.buttons["Levels"].tap()
        XCTAssertTrue(reading.waitForExistence(timeout: 3))
    }

    func testStopPreservesComparison() {
        let app = openLive()
        for _ in 0..<2 {
            record(app, seconds: 1, away: false)
            let done = app.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 10))
            done.tap()
        }
        app.buttons["record-start"].tap()
        XCTAssertTrue(app.buttons["record-stop"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Measurements"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'measurement-row-'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 8))
        rows.firstMatch.tap()
        let compare = app.buttons["compare-with"]
        for _ in 0..<3 where !compare.isHittable { app.swipeUp() }
        compare.tap()
        XCTAssertTrue(app.navigationBars["Compare with"].waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'compare-pick-'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Compare"].waitForExistence(timeout: 10))
        let stop = app.buttons["Stop"].firstMatch
        XCTAssertTrue(stop.isHittable)
        stop.tap()
        XCTAssertTrue(app.buttons["Open saved measurement"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Compare"].isHittable)
        XCTAssertFalse(app.buttons["Done"].isHittable)
    }

    func testZoomedReplayKeepsAllColumnsAcrossDiskReads() {
        let app = openLive()
        record(app, seconds: 24, away: false)
        // The summary chart expands above the button when the new recording has been analyzed.
        XCTAssertTrue(wait(app.element("summary-sound"), "exists == true AND value != 'Unavailable'", 20))
        let show = app.segmentedControls["replay-view"].buttons["Spectrum"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.tap()
        app.buttons["Zoom at cursor"].tap()
        let map = app.element("spectrogram-sound")
        XCTAssertTrue(wait(map, "value CONTAINS 'Recording 0 s, axis 0 s'", 10))
        app.buttons["Play replay"].tap()
        let complete = "Measured steps 120, gaps in view 0"
        XCTAssertTrue(wait(map, "value CONTAINS 'Measured steps 120, gaps in view 0'", 20))
        // A 12-second plot now scrolls while the reader replenishes its lookahead.
        // Switching signals at this point must render the full visible history immediately.
        for channel in ["Sound", "Vibration"] {
            let map = app.element("spectrogram-" + channel.lowercased())
            for _ in 0..<4 {
                let reading = map.value as? String ?? ""
                XCTAssertTrue(reading.contains(complete), reading)
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
    }

    func testSpectrumAcrossMeasurementsWithoutRecording() throws {
        try checkSpectrumAcrossMeasurements(openLive())
    }

    func testLiveSpectrumKeepsReceivedHistoryAcrossHomeWhileRecording() {
        checkLiveHistoryAcrossHome(recording: true)
    }

    func testLiveSpectrumKeepsReceivedHistoryAcrossHomeWithoutRecording() {
        checkLiveHistoryAcrossHome(recording: false)
    }

    private func checkLiveHistoryAcrossHome(recording: Bool) {
        let app = openLive()
        let start = app.buttons["record-start"], stop = app.buttons["record-stop"]
        if recording {
            start.tap()
            let notice = app.alerts["Recordings include sound"]
            if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
            XCTAssertTrue(stop.waitForExistence(timeout: 12))
        }
        app.segmentedControls.buttons["Spectrum"].tap()
        let maps = ["sound", "vibration"].map { app.element("spectrogram-" + $0) }
        let complete = "value CONTAINS 'Measured steps 120, gaps in view 0'"
        for map in maps { XCTAssertTrue(wait(map, complete, 22)) }

        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 0.8)
        app.activate()
        XCTAssertTrue(wait(recording ? stop : start, "exists == true AND hittable == true", 4))
        Thread.sleep(forTimeInterval: 2)
        // The entire 12 s chart still spans Home. Waiting another 12 s would hide the regression.
        for map in maps { XCTAssertTrue(wait(map, complete, 2), map.value as? String ?? "") }
        if recording { stop.tap() } else { XCTAssertFalse(stop.exists) }
    }

    func testLevelsShowTheIntervalSpentOnHomeWithoutRecording() throws {
        let app = XCUIApplication()
        app.open(arguments + ["-liveView", "levels", "-monitorSpan", "10"])
        let reading = app.element("vibration-reading")
        XCTAssertTrue(wait(reading, "exists == true AND value != 'Unavailable'", 10))
        Thread.sleep(forTimeInterval: 8)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 0.8)
        app.activate()
        Thread.sleep(forTimeInterval: 2)
        for (index, label) in ["Sound trend", "Vibration trend"].enumerated() {
            let columns = try measuredTrace(app.element(label), vibration: index == 1)
            // The accessibility frame can include card padding on both sides.
            // Check the drawn trace itself, and require it to span the time spent on Home.
            let first = try XCTUnwrap(columns.firstIndex(where: { !$0.isEmpty }), label)
            let last = try XCTUnwrap(columns.lastIndex(where: { !$0.isEmpty }), label)
            XCTAssertGreaterThan(last - first, columns.count * 2 / 3, label)
            var blank = 0, longest = 0
            for column in columns[first...last] {
                blank = column.isEmpty ? blank + 1 : 0
                longest = max(longest, blank)
            }
            XCTAssertLessThan(longest, (last - first) / 40,
                              "\(label): trace \(first)...\(last) of \(columns.count) px")
        }
        XCTAssertFalse(app.buttons["record-stop"].exists)
    }

    func testReturningFromHomeKeepsRecordingInOneSegment() {
        let app = openLive()
        app.buttons["record-start"].tap()
        let notice = app.alerts["Recordings include sound"]
        if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
        let stop = app.buttons["record-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 12))
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 5)
        app.activate()
        XCTAssertTrue(wait(stop, "exists == true AND hittable == true", 10))
        stop.tap()
        let menu = app.buttons["measurement-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["Measurement details"].tap()
        XCTAssertTrue(app.staticTexts["Segments / interruptions · 1 / 0"].waitForExistence(timeout: 5))
    }

    func testRecordAcrossTabsThenReviewAndCompare() {
        let app = openLive()
        record(app, seconds: 6, away: true)
        // Stop leads straight to the saved measurement.
        let vibration = app.element("summary-vibration"), sound = app.element("summary-sound")
        XCTAssertTrue(wait(vibration, "exists == true AND value != 'Unavailable'", 20), "No stored summary")
        XCTAssertTrue(wait(sound, "exists == true AND value != 'Unavailable'", 5))
        // The raw stream kept running on the other tabs, so the recording has no gap.
        XCTAssertFalse(app.element("measurement-warning").exists, "Recording was interrupted by leaving Live")
        shot(app, "08-measurement-detail")
        app.segmentedControls["replay-view"].buttons["Spectrum"].tap()
        let map = app.element("spectrogram-sound")
        XCTAssertTrue(wait(map, "value CONTAINS 'Recording 0 s, axis 0 s' AND value CONTAINS 'Whole recording' AND NOT (value CONTAINS 'Measured steps 0.')", 10))
        XCTAssertFalse(app.staticTexts["Amber marks missing spectrum windows."].exists, "Normal FFT edges were marked as missing")
        app.buttons["Play replay"].tap()
        XCTAssertTrue(app.buttons["Pause replay"].waitForExistence(timeout: 2))
        XCTAssertTrue(wait(map, "value CONTAINS 'axis 0 s' AND NOT (value CONTAINS 'Measured steps 0,')", 5))
        app.buttons["Pause replay"].tap()
        shot(app, "09-measurement-spectrum")
        app.buttons["Done"].tap()

        record(app, seconds: 4, away: false)
        XCTAssertTrue(wait(vibration, "exists == true AND value != 'Unavailable'", 20))
        let compare = app.buttons["compare-with"]
        for _ in 0..<3 where !compare.isHittable { app.swipeUp() }
        compare.tap()
        XCTAssertTrue(app.navigationBars["Compare with"].waitForExistence(timeout: 3))
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'compare-pick-'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Compare"].waitForExistence(timeout: 5))
        let difference = app.element("compare-difference-Vibration")
        XCTAssertTrue(difference.waitForExistence(timeout: 20), "No automatic comparison result")
        XCTAssertFalse(app.buttons["Compare selected intervals"].exists)
        XCTAssertFalse(app.element("lab-window-counts").exists)
        shot(app, "10-compare")
        app.buttons["compare-menu"].tap()
        app.buttons["compare-swap"].tap()
        XCTAssertTrue(difference.waitForExistence(timeout: 20))
        XCTAssertTrue(difference.waitForExistence(timeout: 5))
        XCTAssertTrue(wait(app.element("compare-difference-Sound"), "label CONTAINS 'dB' OR value CONTAINS 'dB'", 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Done"].tap()

        app.tabBars.buttons["Measurements"].tap()
        XCTAssertTrue(app.labelled("Quick recording").waitForExistence(timeout: 3))
        shot(app, "11-measurements")
    }

    func testSwipeDeletesOnlyTheChosenMeasurement() throws {
        let app = openLive()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'measurement-row-'"))
        func createRecording() throws -> String {
            record(app, seconds: 2, away: false)
            let done = app.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 10))
            done.tap()
            app.tabBars.buttons["Measurements"].tap()
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
            return rows.firstMatch.identifier
        }
        let older = try createRecording()
        app.tabBars.buttons["Live"].tap()
        let newer = try createRecording()
        XCTAssertNotEqual(older, newer)
        let row = app.buttons[older]
        let trash = app.buttons["delete-measurement-row"]
        row.swipeLeft()
        trash.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.label.contains("Quick recording"))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(row.exists)
        if !trash.isHittable { row.swipeLeft() }
        trash.tap()
        alert.buttons["Delete measurement"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons[newer].exists)
        app.terminate()
        app.open(arguments)
        app.tabBars.buttons["Measurements"].tap()
        XCTAssertTrue(app.buttons[newer].waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
    }

    func testSensorTabStatesEventsAndDiagnostics() {
        let app = openLive()
        app.tabBars.buttons["Sensor"].tap()
        let state = app.element("sensor-state"), action = app.buttons["sensor-action"]
        XCTAssertTrue(wait(state, "value == 'Connected'", 8))
        XCTAssertEqual(action.label, "Disconnect")
        XCTAssertTrue(app.element("sensor-power").waitForExistence(timeout: 3))
        shot(app, "12-sensor-connected")
        app.buttons["sensor-history"].tap()
        XCTAssertTrue(app.navigationBars["Events"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Experimental"].firstMatch.waitForExistence(timeout: 8), "Deviation events are not marked")
        XCTAssertTrue(app.buttons["events-export"].isEnabled)
        for removed in ["Sync options", "Assign machine", "Set sensor clock"] { XCTAssertFalse(app.buttons[removed].exists, removed) }
        shot(app, "13-sensor-events")
        app.navigationBars.buttons.firstMatch.tap()
        let copy = app.buttons["sensor-diagnostics"]
        for _ in 0..<3 where !copy.isHittable { app.swipeUp() }
        copy.tap()
        XCTAssertTrue(wait(copy, "label == 'Diagnostics copied'", 2))
        for _ in 0..<3 where !action.isHittable { app.swipeDown() }
        action.tap()
        XCTAssertTrue(wait(state, "value == 'Disconnected'", 5))
        XCTAssertFalse(app.element("sensor-power").exists)
        XCTAssertTrue(wait(app.element("workspace-power"), "value == 'Sensor disconnected'", 3))
        app.tabBars.buttons["Live"].tap()
        XCTAssertFalse(app.buttons["record-start"].isEnabled)
        app.tabBars.buttons["Sensor"].tap()
        action.tap()
        XCTAssertTrue(wait(state, "value == 'Connected'", 10))
        XCTAssertTrue(app.element("sensor-power").waitForExistence(timeout: 3))
        app.tabBars.buttons["Live"].tap()
        XCTAssertTrue(wait(app.element("workspace-power"), "value CONTAINS '50 percent'", 3))
        XCTAssertTrue(app.segmentedControls.buttons["Spectrum"].isEnabled)
    }
}
#endif
