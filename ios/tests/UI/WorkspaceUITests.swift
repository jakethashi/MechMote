import XCTest

/// The three-tab workspace, Settings, the setup guide and the demo. Runs on a simulator without a sensor.
final class WorkspaceUITests: XCTestCase {
    // Preferences a test changes must not be given here: a launch argument overrides the stored value for the whole run.
    static let base = ["-setupComplete", "YES", "-demoOrigin", "inactive", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    override func setUp() { continueAfterFailure = false }

    func testBatteryBesideSettingsOnEveryTab() throws {
        let app = XCUIApplication()
        #if targetEnvironment(simulator)
        app.open(Self.base + ["--mm-sim-sensor", "--mm-sim-charging", "-manuallyDisconnected", "NO"])
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MM_TEST_BATTERY"] == "1",
                          "Runs with a connected XIAO on a configured iPhone.")
        app.open()
        #endif
        let tabs = app.tabBars.firstMatch
        tabs.buttons["Sensor"].tap()
        XCTAssertTrue(wait(app.element("sensor-state"), "value == 'Connected'", 20))
        for title in ["Sensor", "Measurements", "Live"] {
            if !tabs.buttons[title].isSelected { tabs.buttons[title].tap() }
            let power = app.navigationBars.firstMatch.descendants(matching: .any)["workspace-power"].firstMatch
            XCTAssertTrue(power.waitForExistence(timeout: 4), title)
            let gear = app.buttons["open-settings"].firstMatch
            XCTAssertTrue(gear.isHittable && power.isHittable, title)
            XCTAssertLessThan(power.frame.midX, gear.frame.midX, title)
            XCTAssertEqual(power.frame.midY, gear.frame.midY, accuracy: 10, title)
            if title == "Sensor" { shot(app, "Sensor-power-in-toolbar") }
            #if targetEnvironment(simulator)
            XCTAssertTrue(wait(power, "value CONTAINS '50 percent'", 4))
            XCTAssertEqual(power.label, "Sensor battery charging")
            #endif
        }
        app.buttons["open-settings"].firstMatch.tap()
        XCTAssertTrue(app.element("settings-power").waitForExistence(timeout: 4))
        app.buttons["Done"].tap()
    }

    func testRecordedSpectrumSharesPlaybackTransport() throws {
        let app = XCUIApplication()
        app.open(Self.base + ["-analyzerChannel", "Sound"])
        app.tabBars.buttons["Sensor"].tap()
        let demo = app.buttons["sensor-demo"]
        for _ in 0..<3 where !demo.isHittable { app.swipeUp() }
        demo.tap()
        app.segmentedControls["replay-view"].buttons["Spectrum"].tap()
        XCTAssertFalse(app.buttons["Hold spectrum"].exists)
        let map = app.element("spectrogram-sound")
        app.buttons["Play replay"].tap()
        XCTAssertTrue(wait(map, "value CONTAINS 'Measured steps' AND NOT (value CONTAINS 'Measured steps 0,')", 6))
        Thread.sleep(forTimeInterval: 2)
        app.buttons["Pause replay"].tap()
        let held = map.value as? String
        let image = try XCTUnwrap(map.screenshot().image.cgImage)
        // Inspect the drawable itself. Accessibility values alone also pass with an empty GPU surface.
        let w = 120, h = 72
        var rgba = [UInt8](repeating: 0, count: w*h*4)
        try rgba.withUnsafeMutableBytes { pixels in
            let context = try XCTUnwrap(CGContext(data: pixels.baseAddress, width: w, height: h,
                                                  bitsPerComponent: 8, bytesPerRow: w*4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let colored = stride(from: 0, to: rgba.count, by: 4).filter { i in
            Int(rgba[i]) - Int(rgba[i+1]) > 25 && rgba[i] > 80
        }
        XCTAssertGreaterThan(colored.count, 8, "No measured spectral bands rendered")
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(map.value as? String, held)
        app.buttons["Play replay"].tap()
        let advanced = NSPredicate { _, _ in (map.value as? String) != held }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: advanced, object: nil)], timeout: 4), .completed)
        app.buttons["demo-back"].tap()
        XCTAssertTrue(app.tabBars.buttons["Sensor"].waitForExistence(timeout: 5))
    }

    #if targetEnvironment(simulator)
    func testLostPairingShowsRecoveryUntilUserScansAgain() {
        let app = XCUIApplication()
        app.open(Self.base + ["--mm-sim-sensor", "--mm-sim-lost-pairing", "-manuallyDisconnected", "NO"])
        app.tabBars.buttons["Sensor"].tap()
        let action = app.buttons["sensor-action"]
        XCTAssertTrue(wait(action, "label == 'Find sensor again'", 5))
        XCTAssertTrue(app.labelled("Forget This Device").exists)
        XCTAssertFalse(wait(app.element("sensor-state"), "value == 'Connected'", 3))
        action.tap()
        XCTAssertTrue(wait(app.element("sensor-state"), "value == 'Connected'", 5))
    }

    func testDisconnectedWorkspace() {
        let app = XCUIApplication()
        app.open(Self.base)
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        XCTAssertTrue(tabs.buttons["Live"].isSelected)
        for name in ["Live", "Measurements", "Sensor"] { XCTAssertTrue(tabs.buttons[name].exists, name) }
        XCTAssertEqual(tabs.buttons.count, 3)
        XCTAssertFalse(app.buttons["home-lab"].exists)
        XCTAssertTrue(app.element("connection-prompt").exists)
        let record = app.buttons["record-start"]
        XCTAssertTrue(record.exists)
        XCTAssertFalse(record.isEnabled)
        XCTAssertFalse(app.segmentedControls.buttons["Spectrum"].isEnabled)
        shot(app, "01-live-no-sensor")
        app.buttons["open-sensor"].tap()
        XCTAssertTrue(tabs.buttons["Sensor"].isSelected)
        XCTAssertTrue(app.element("sensor-state").waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["sensor-firmware"].exists)
        shot(app, "02-sensor-no-sensor")
        tabs.buttons["Measurements"].tap()
        XCTAssertTrue(app.navigationBars["Measurements"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["machine-filter"].exists)
        XCTAssertFalse(app.buttons["New measurement"].exists)
        XCTAssertFalse(app.buttons["Sensor history"].exists)
    }

    func testSettingsHoldOnlyPreferences() {
        let app = XCUIApplication()
        app.open(Self.base)
        app.buttons["open-settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["sensor-auto-connect"].exists)
        XCTAssertTrue(app.switches["Keep screen awake in Live"].exists)
        let transfer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Audio transfer'")).firstMatch
        let playback = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Live playback'")).firstMatch
        XCTAssertFalse(transfer.exists)
        XCTAssertFalse(playback.exists)
        app.buttons["Advanced"].tap()
        playback.tap()
        app.buttons["Buffered"].tap()
        transfer.tap()
        app.buttons["Adaptive"].tap()
        app.terminate()
        app.open(Self.base)
        app.buttons["open-settings"].firstMatch.tap()
        XCTAssertFalse(transfer.exists)
        app.buttons["Advanced"].tap()
        XCTAssertTrue(wait(playback, "value CONTAINS 'Buffered' OR label CONTAINS 'Buffered'", 4))
        XCTAssertTrue(wait(transfer, "value CONTAINS 'Adaptive' OR label CONTAINS 'Adaptive'", 4))
        playback.tap()
        app.buttons["Responsive"].tap()
        transfer.tap()
        app.buttons["Full bandwidth · 16 kHz"].tap()
        XCTAssertTrue(wait(transfer, "value CONTAINS '16 kHz' OR label CONTAINS '16 kHz'", 4))
        app.buttons["Advanced"].tap()
        XCTAssertFalse(playback.exists)
        for removed in ["Diagnostics", "Sensor history", "Reset app", "settings-demo"] {
            XCTAssertFalse(app.buttons[removed].exists, removed)
        }
        XCTAssertFalse(app.switches["Stream live spectrum"].exists)
        shot(app, "03-settings")
        app.buttons["settings-setup"].tap()
        XCTAssertTrue(app.staticTexts["Welcome to MechMote"].waitForExistence(timeout: 5))
        for choice in ["setup-connect", "setup-firmware", "setup-demo"] { XCTAssertTrue(app.buttons[choice].exists, choice) }
        XCTAssertFalse(app.buttons["Learn how it works"].exists)
        shot(app, "04-setup-welcome")
        app.buttons["setup-connect"].tap()
        XCTAssertTrue(app.staticTexts["Prepare your sensor"].waitForExistence(timeout: 5))
        app.buttons["Back"].tap()
        XCTAssertTrue(app.staticTexts["Welcome to MechMote"].waitForExistence(timeout: 3))
        app.buttons["Close"].tap()
        XCTAssertTrue(app.tabBars.buttons["Live"].waitForExistence(timeout: 5))
    }

    func testFirstLaunchOffersThreeChoicesAndDemo() {
        let app = XCUIApplication()
        app.open(["-setupComplete", "NO", "-demoOrigin", "inactive", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        XCTAssertTrue(app.staticTexts["Welcome to MechMote"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        app.buttons["setup-demo"].tap()
        XCTAssertTrue(app.element("demo-recording-title").waitForExistence(timeout: 8))
        XCTAssertTrue(app.element("vibration-reading").waitForExistence(timeout: 5))
        app.segmentedControls["replay-view"].buttons["Spectrum"].tap()
        XCTAssertTrue(app.staticTexts["Spectrogram"].waitForExistence(timeout: 5))
        for removed in ["sound-change", "vibration-change"] { XCTAssertFalse(app.element(removed).exists, removed) }
        XCTAssertFalse(app.buttons["Spectrum details"].exists)
        shot(app, "05-demo")
        app.buttons["demo-menu"].tap()
        XCTAssertFalse(app.buttons["Reset app"].exists)
        XCTAssertFalse(app.buttons["Setup guide"].exists)
        app.buttons["Install firmware"].tap()
        XCTAssertTrue(app.buttons["Cable connected"].waitForExistence(timeout: 5))
    }

    func testDemoOpensFromSensorTabAndReturns() {
        let app = XCUIApplication()
        app.open(Self.base)
        app.tabBars.buttons["Sensor"].tap()
        let demo = app.buttons["sensor-demo"]
        for _ in 0..<3 where !demo.isHittable { app.swipeUp() }
        demo.tap()
        XCTAssertTrue(app.buttons["demo-back"].waitForExistence(timeout: 8))
        app.buttons["demo-back"].tap()
        XCTAssertTrue(app.tabBars.buttons["Sensor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Sensor"].isSelected)
    }

    func testBoardPhotoInstructions() {
        let app = XCUIApplication()
        app.open(Self.base)
        app.buttons["open-settings"].firstMatch.tap()
        app.buttons["settings-setup"].tap()
        func checkPhoto(_ name: String) {
            let photo = app.element("setup-photo-" + name)
            XCTAssertTrue(photo.waitForExistence(timeout: 5), name)
            XCTAssertGreaterThan(photo.frame.width, 200)
        }
        app.buttons["setup-connect"].tap()
        checkPhoto("power")
        app.buttons["Back"].tap()
        app.buttons["setup-firmware"].tap()
        checkPhoto("cable")
        app.buttons["firmware-operation"].tap()
        app.buttons["Update"].tap()
        app.buttons["Cable connected"].tap()
        checkPhoto("reset")
        app.buttons["Photo credit"].tap()
        XCTAssertTrue(app.navigationBars["Photo credit"].waitForExistence(timeout: 4))
        for identifier in ["board-photo-source", "board-photo-license"] { XCTAssertTrue(app.element(identifier).isHittable, identifier) }
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Choose XIAO drive"].exists)
    }

    func testRememberedSensorDefaultsToUpdateFromSensorTab() {
        let app = XCUIApplication()
        app.open(Self.base + ["-lastSensorID", "D066133D-646B-47D9-8424-21AE7BC24CA8"])
        app.tabBars.firstMatch.buttons["Sensor"].tap()
        app.buttons["sensor-firmware"].tap()
        let operation = app.buttons["firmware-operation"]
        XCTAssertTrue(operation.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Update keeps the PIN already saved on this sensor."].exists)
    }

    func testSetupUsesDirectScanAndStandardFirmwareInstaller() {
        let app = XCUIApplication()
        app.open(["-setupComplete", "NO", "-demoOrigin", "inactive"])
        app.buttons["setup-connect"].tap()
        XCTAssertTrue(app.buttons["Start scanning"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Set my pairing PIN over USB-C"].exists)
        app.buttons["I need to install firmware first"].tap()
        let next = app.buttons["Cable connected"]
        XCTAssertTrue(next.waitForExistence(timeout: 4))
        XCTAssertTrue(next.isEnabled)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        next.tap()
        XCTAssertTrue(app.buttons["Choose XIAO drive"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
    }

    #if targetEnvironment(simulator)
    func testPINConfirmationBeforeFirmwareCopy() throws {
        let app = XCUIApplication()
        app.open(["-setupComplete", "NO", "-demoOrigin", "inactive", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        app.buttons["setup-firmware"].tap()
        app.buttons["Cable connected"].tap()
        app.buttons["Choose XIAO drive"].tap()
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 10))
        let folderName = "MechMote PIN Test Drive"
        if !app.buttons[folderName + ", Actions Menu"].exists {
            let browse = app.buttons["Browse"].firstMatch
            let local = app.staticTexts["On My iPhone"].firstMatch
            if !local.exists && browse.exists { browse.tap() }
            if local.waitForExistence(timeout: 2) { local.tap() }
            let fixture = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", folderName + ",")).firstMatch
            try XCTSkipUnless(fixture.waitForExistence(timeout: 4), "Provide a simulated UF2 drive named " + folderName)
            fixture.tap()
        }
        try XCTSkipIf(app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] 'MECHMOTE.UF2'")).firstMatch.exists,
                      "This fixture already contains an upload.")
        app.buttons["Open"].tap()
        let upload = app.buttons["Install MechMote firmware"]
        XCTAssertTrue(upload.waitForExistence(timeout: 5))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        upload.tap()
        let prompt = app.alerts["Set sensor PIN"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 4))
        let pin = prompt.secureTextFields["Six-digit PIN"]
        let confirm = prompt.secureTextFields["Repeat PIN"]
        let install = prompt.buttons["Install"]
        XCTAssertFalse(install.isEnabled)
        pin.tap(); pin.typeText("001234")
        confirm.tap(); confirm.typeText("001234")
        XCTAssertTrue(install.isEnabled)
        prompt.buttons["Cancel"].tap()
        XCTAssertTrue(upload.waitForExistence(timeout: 4))
        upload.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 4))
        XCTAssertFalse(install.isEnabled)
        pin.tap(); pin.typeText("012345")
        confirm.tap(); confirm.typeText("01234")
        XCTAssertFalse(install.isEnabled)
        confirm.typeText("5")
        XCTAssertTrue(install.isEnabled)
        install.tap()
        XCTAssertTrue(app.staticTexts["Waiting for your XIAO to restart"].waitForExistence(timeout: 12))
    }
    #endif

    func testDefaultConnectionOptions() {
        let app = XCUIApplication()
        app.open(["-setupComplete", "NO", "-demoOrigin", "inactive", "-autoReconnect", "YES", "-rememberNextSensor", "YES"])
        app.buttons["setup-connect"].tap()
        let remember = app.switches["Remember this MechMote"]
        let automatic = app.switches["sensor-auto-connect"]
        XCTAssertTrue(remember.waitForExistence(timeout: 5))
        XCTAssertEqual(remember.value as? String, "1")
        XCTAssertEqual(automatic.value as? String, "1")
        automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(remember.value as? String, "1")
        XCTAssertEqual(automatic.value as? String, "0")
        // Leave the stored preference as it was found.
        automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "1")
    }

    /// Destroys the simulator's library. Opt in with MM_TEST_DELETE_ALL=1 so a fixture is not lost by accident.
    func testDeleteAllDataReturnsToWelcome() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MM_TEST_DELETE_ALL"] == "1", "Set MM_TEST_DELETE_ALL=1 to run the destructive reset")
        let app = XCUIApplication()
        app.open(Self.base)
        app.buttons["open-settings"].firstMatch.tap()
        let delete = app.buttons["settings-delete-all"]
        for _ in 0..<3 where !delete.isHittable { app.swipeUp() }
        XCTAssertEqual(delete.label, "Restart onboarding and erase data…")
        delete.tap()
        let confirmation = app.alerts["Reset MechMote on this iPhone?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(delete.isHittable)
        delete.tap()
        confirmation.buttons["Reset app and forget devices"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForNonExistence(timeout: 5))
        app.terminate()
        app.open(["-AppleLanguages", "(en)"])
        XCTAssertTrue(app.staticTexts["Welcome to MechMote"].waitForExistence(timeout: 5))
        app.buttons["setup-connect"].tap()
        XCTAssertTrue(app.buttons["Start scanning"].waitForExistence(timeout: 5))
    }
    #endif
}
