import XCTest

/// Live tests need a powered MechMote. Stored replay also runs on a simulator with a saved session.
final class ConnectionUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func requirePhone() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Uses a physical MechMote")
        #endif
    }

    /// Run explicitly on a paired phone with permission to capture nearby sound.
    func testTenMinuteBackgroundRecording() throws {
        try requirePhone()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MM_TEST_BACKGROUND_RECORDING"] == "1",
                          "Requires a supervised ten-minute sensor recording.")
        executionTimeAllowance = 900
        let app = XCUIApplication()
        app.open()
        app.tabBars.buttons["Live"].tap()
        let record = app.buttons["record-start"]
        XCTAssertTrue(wait(record, "exists == true AND enabled == true AND hittable == true", 30))
        record.tap()
        let notice = app.alerts["Recordings include sound"]
        if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
        let stop = app.buttons["record-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 12))
        XCUIDevice.shared.press(.home)
        // The target receives no UI queries while iOS schedules the Bluetooth central.
        Thread.sleep(forTimeInterval: 600)
        app.activate()
        XCTAssertTrue(wait(stop, "exists == true AND hittable == true", 10))
        stop.tap()
        XCTAssertTrue(app.buttons["measurement-menu"].waitForExistence(timeout: 15))
    }

    /// Opens the Sensor tab and connects, whatever state the phone was left in.
    private func connect(_ app: XCUIApplication, timeout: Double = 20) -> Bool {
        app.tabBars.buttons["Sensor"].tap()
        let state = app.element("sensor-state"), action = app.buttons["sensor-action"]
        if wait(state, "value == 'Connected'", 3) { return true }
        if action.exists && ["Find sensor", "Reconnect"].contains(action.label) { action.tap() }
        let candidate = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sensor-choice-'")).firstMatch
        if !wait(state, "value == 'Connected'", 4), candidate.exists { candidate.tap() }
        return wait(state, "value == 'Connected'", timeout)
    }

    func testSetupVerifiesBothChannelsOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open()
        if !app.buttons["setup-connect"].exists {
            app.buttons["open-settings"].firstMatch.tap()
            app.buttons["settings-setup"].tap()
        }
        app.buttons["setup-connect"].tap()
        let existing = app.buttons["Verify connected sensor"]
        if existing.exists { existing.tap() } else { app.buttons["Start scanning"].tap() }
        let open = app.buttons["Open Live"]
        XCTAssertTrue(open.waitForExistence(timeout: 25), "Setup must receive a fresh, valid window from both channels")
        open.tap()
        XCTAssertTrue(app.tabBars.buttons["Sensor"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Sensor"].tap()
        XCTAssertTrue(wait(app.element("sensor-state"), "value == 'Connected'", 3))
        app.buttons["sensor-history"].tap()
        XCTAssertTrue(app.buttons["events-export"].waitForExistence(timeout: 5))
        XCTAssertTrue(wait(app.buttons["events-export"], "enabled == true", 15))
    }

    func testManualDisconnectStaysDisconnectedOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "YES"])
        XCTAssertTrue(connect(app))
        app.tabBars.buttons["Live"].tap()
        XCTAssertTrue(wait(app.element("vibration-reading"), "exists == true AND value != 'Unavailable'", 8))
        XCTAssertTrue(app.buttons["record-start"].isEnabled)
        shot(app, "phone-live")
        app.tabBars.buttons["Sensor"].tap()
        let state = app.element("sensor-state"), action = app.buttons["sensor-action"]
        XCTAssertEqual(action.label, "Disconnect")
        action.tap()
        XCTAssertTrue(wait(state, "value == 'Disconnected'", 5))
        // A manual disconnect must not be undone by automatic reconnection.
        XCTAssertFalse(wait(state, "value == 'Connected'", 6))
        action.tap()
        XCTAssertTrue(wait(state, "value == 'Connected'", 15))
    }

    func testSpectrumAcrossMeasurementsOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "YES", "-liveView", "spectrum"])
        XCTAssertTrue(connect(app))
        try checkSpectrumAcrossMeasurements(app)
    }

    func testSpectrumSwitchesToLevelsAndRemembersSelectionOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-liveView", "spectrum"])
        if !app.element("spectrogram-sound").waitForExistence(timeout: 5) {
            XCTAssertTrue(connect(app))
            app.tabBars.buttons["Live"].tap()
        }
        let plot = app.element("spectrogram-sound"), level = app.element("vibration-reading")
        XCTAssertTrue(wait(plot, "value CONTAINS 'Measured steps' AND NOT (value CONTAINS 'Measured steps 0,')", 15))
        app.segmentedControls.buttons["Levels"].tap()
        XCTAssertTrue(wait(level, "exists == true AND value != 'Unavailable'", 6))
        app.segmentedControls.buttons["Spectrum"].tap()
        XCTAssertTrue(plot.waitForExistence(timeout: 4))
        app.segmentedControls.buttons["Levels"].tap()
        XCTAssertTrue(level.waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.open()
        XCTAssertTrue(wait(level, "exists == true AND value != 'Unavailable'", 15))
    }

    func testMeasuredLevelsScrollWithoutRepaintingHistoryOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-liveView", "levels", "-monitorSpan", "60"])
        if !wait(app.element("vibration-reading"), "exists == true AND value != 'Unavailable'", 6) {
            XCTAssertTrue(connect(app))
            app.tabBars.buttons["Live"].tap()
        }
        let plots = [app.element("Vibration trend"), app.element("Sound trend")]
        for plot in plots { XCTAssertTrue(plot.waitForExistence(timeout: 5)) }
        Thread.sleep(forTimeInterval: 15)

        let before = try plots.enumerated().map { try measuredTrace($1, vibration: $0 == 0) }
        Thread.sleep(forTimeInterval: 2)
        for (i, plot) in plots.enumerated() {
            let a = before[i], b = try measuredTrace(plot, vibration: i == 0)
            XCTAssertEqual(a.count, b.count)
            let matches = (1...max(1, a.count/5)).contains { shift in
                var measured = 0
                for x in 3..<(a.count-shift-12) {
                    if a[x+shift] != b[x] { return false }
                    if !b[x].isEmpty { measured += 1 }
                }
                return measured > 20
            }
            XCTAssertTrue(matches, "The historical trace must translate by whole pixels: " + plot.label)
        }
    }

    /// Streams the live spectrum from the real sensor and counts the 100 ms steps that stay empty.
    func testLiveSpectrumStaysContinuousOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "YES", "-liveView", "spectrum"])
        let image = app.element("spectrogram-sound")
        if !image.waitForExistence(timeout: 8) {
            XCTAssertTrue(connect(app))
            app.tabBars.buttons["Live"].tap()
        }
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        func numbers(_ image: XCUIElement) -> (measured: Int, gaps: Int)? {
            guard let text = image.value as? String,
                  let match = text.firstMatch(of: /Measured steps (\d+), gaps in view (\d+)/) else { return nil }
            return (Int(match.1)!, Int(match.2)!)
        }
        var log: [String] = []
        var worst: [String: Int] = [:], measured: [String: Int] = [:]
        Thread.sleep(forTimeInterval: 17)
        // Sample actual drawable pixels too: slot counts can pass even if the GPU drew an empty tile.
        func checkDrawable(_ map: XCUIElement) throws {
            let image = try XCTUnwrap(map.screenshot().image.cgImage)
            let w = 160, h = 50
            var pixels = [UInt8](repeating: 0, count: w*h*4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            // Omit axis labels and rounded corners. Even the measured noise floor has blue > 60.
            let empty = (24..<158).filter { x in
                (4..<46).filter { y in pixels[(y*w+x)*4+2] < 35 }.count > 37
            }
            XCTAssertLessThanOrEqual(empty.count, 1, "Empty vertical columns in the Metal image: \(empty)")
        }
        for step in 0..<22 {
            Thread.sleep(forTimeInterval: 5)
            for channel in ["Vibration", "Sound"] {
                let map = app.element("spectrogram-" + channel.lowercased())
                guard let n = numbers(map) else { log.append("\(channel) \(step): unreadable"); continue }
                worst[channel] = max(worst[channel] ?? 0, n.gaps)
                measured[channel] = max(measured[channel] ?? 0, n.measured)
                log.append("\(channel) \(step): measured \(n.measured), gaps in view \(n.gaps)")
                if step.isMultiple(of: 5), n.measured + n.gaps == 120 { try checkDrawable(map) }
            }
        }
        let vibration = app.element("spectrogram-vibration")
        XCTAssertTrue(image.isHittable && vibration.isHittable)
        XCTAssertLessThan(image.frame.maxY, vibration.frame.minY)
        XCTAssertLessThan(vibration.frame.maxY, app.buttons["record-start"].frame.minY)
        shot(app, "phone-spectrum-pair")
        app.buttons["Hold spectrum"].tap()
        let heldSound = image.value as? String, heldVibration = vibration.value as? String
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertEqual(image.value as? String, heldSound)
        XCTAssertEqual(vibration.value as? String, heldVibration)
        app.buttons["Resume spectrum"].tap()
        let report = log.joined(separator: "\n")
        print("MMSPECTRUM\n" + report)
        let attachment = XCTAttachment(string: report)
        attachment.name = "spectrum-continuity"; attachment.lifetime = .keepAlways
        add(attachment)
        for channel in ["Vibration", "Sound"] {
            XCTAssertGreaterThanOrEqual(measured[channel] ?? 0, 110, "\(channel) spectrogram did not fill\n" + report)
            // A real radio may lose a block now and then. More than half a second in view is a fault.
            XCTAssertLessThanOrEqual(worst[channel] ?? 0, 5, "\(channel) spectrogram has gaps\n" + report)
        }
    }

    /// The isolated directory keeps test microphone data out of the user's measurement library.
    func testAdaptiveRecordingOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        let run = UUID().uuidString
        app.launchEnvironment["MM_TEST_RECORDING_DIRECTORY"] = run
        app.open(WorkspaceUITests.base + ["-liveAudioPolicy","0"])
        XCTAssertTrue(connect(app))
        app.tabBars.buttons["Live"].tap()
        app.buttons["record-start"].tap()
        let notice = app.alerts["Recordings include sound"]
        if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
        XCTAssertTrue(app.buttons["record-stop"].waitForExistence(timeout: 12))
        print("MM_PROFILE_ACTIVE " + run)
        Thread.sleep(forTimeInterval: 60)
        app.buttons["record-stop"].tap()
        XCTAssertTrue(wait(app.element("summary-vibration"), "exists == true AND value != 'Unavailable'", 20))
        XCTAssertTrue(wait(app.element("summary-sound"), "exists == true AND value != 'Unavailable'", 5))
        // The manifest is inspected afterward for actual per-channel sample rates and flags.
        app.buttons["Done"].tap()
    }

    func testRecordOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "YES"])
        XCTAssertTrue(connect(app))
        app.tabBars.buttons["Live"].tap()
        app.buttons["record-start"].tap()
        let notice = app.alerts["Recordings include sound"]
        if notice.waitForExistence(timeout: 2) { notice.buttons["Record"].tap() }
        let stop = app.buttons["record-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 12))
        app.tabBars.buttons["Measurements"].tap()
        Thread.sleep(forTimeInterval: 5)
        app.tabBars.buttons["Live"].tap()
        stop.tap()
        XCTAssertTrue(wait(app.element("summary-vibration"), "exists == true AND value != 'Unavailable'", 20))
        XCTAssertFalse(app.element("measurement-warning").exists, "Leaving Live interrupted the recording")
        shot(app, "phone-measurement")
        app.buttons["Done"].tap()
    }

    func testEventJournalOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "YES"])
        try XCTSkipUnless(connect(app, timeout: 15), "Requires a powered journal-capable XIAO")
        let history = app.buttons["sensor-history"]
        for _ in 0..<3 where !history.isHittable { app.swipeUp() }
        history.tap()
        XCTAssertTrue(app.navigationBars["Events"].waitForExistence(timeout: 4))
        let export = app.buttons["events-export"]
        XCTAssertTrue(wait(export, "enabled == true", 15))
        export.tap()
        XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 5) || app.otherElements["ActivityListView"].exists)
    }

    func testSetupConnectAndRememberOnPhone() throws {
        try requirePhone()
        let app = XCUIApplication()
        app.open(["-setupComplete", "NO"])
        let start = app.buttons["setup-connect"]
        XCTAssertTrue(start.waitForExistence(timeout: 5)); start.tap()
        XCTAssertEqual(app.switches["Remember this MechMote"].value as? String, "1")
        let automatic = app.switches["sensor-auto-connect"]
        if automatic.value as? String == "0" { automatic.tap() }
        if app.buttons["Find another device"].exists { app.buttons["Find another device"].tap() }
        else { app.buttons["Start scanning"].tap() }
        // A single real board must reach verification without tapping a search result.
        XCTAssertTrue(app.staticTexts["Your MechMote is ready"].waitForExistence(timeout: 20))
        app.buttons["Open Live"].tap()
        XCTAssertTrue(app.element("vibration-reading").waitForExistence(timeout: 8))
        app.terminate()
        app.open([])
        XCTAssertTrue(app.element("vibration-reading").waitForExistence(timeout: 15))
        app.tabBars.buttons["Sensor"].tap()
        XCTAssertTrue(wait(app.element("sensor-state"), "value == 'Connected'", 15))
        XCTAssertTrue(app.buttons["Forget this sensor"].exists)
    }

    // Explicit hardware bench option, since this briefly disconnects all Bluetooth accessories.
    func testPhoneBluetoothPowerCycle() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MM_TEST_PHONE_RADIO"] == "1")
        try requirePhone()
        let app = XCUIApplication()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        app.open(["-setupComplete", "YES"])
        let status = app.element("sensor-state")
        XCTAssertTrue(connect(app), "No initial physical connection")
        settings.activate()
        let toggle = settings.switches["Bluetooth"].firstMatch
        if !toggle.exists {
            let row = settings.cells.containing(.staticText, identifier: "Bluetooth").firstMatch
            for _ in 0..<4 {
                if row.exists { row.tap(); break }
                let back = settings.navigationBars.buttons.firstMatch
                guard back.exists else { break }
                back.tap()
            }
        }
        try XCTSkipUnless(toggle.waitForExistence(timeout: 5) && toggle.value as? String == "1",
                          "System Bluetooth switch is unavailable or initially off")
        defer {
            settings.activate()
            if toggle.exists && toggle.value as? String == "0" { toggle.tap() }
            app.activate()
        }
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0", "System did not switch Bluetooth off")
        app.activate()
        let unavailable = wait(status, "value == 'Bluetooth unavailable'", 8)
        settings.activate()
        if toggle.exists && toggle.value as? String == "0" { toggle.tap() }
        XCTAssertEqual(toggle.value as? String, "1", "Bluetooth switch did not return to on")
        app.activate()
        XCTAssertTrue(unavailable)
        XCTAssertTrue(wait(status, "value == 'Connected'", 20))
    }
}
