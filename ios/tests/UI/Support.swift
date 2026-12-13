import XCTest

extension XCUIApplication {
    func open(_ arguments: [String] = []) {
        if !arguments.isEmpty { launchArguments = arguments }
        launch()
    }
    func element(_ identifier: String) -> XCUIElement { descendants(matching: .any)[identifier].firstMatch }
    func labelled(_ text: String) -> XCUIElement {
        descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }
}

extension XCTestCase {
    /// Keeps a screenshot in the result bundle and, when MM_SHOT_DIR is set, also as a PNG in that folder.
    func shot(_ app: XCUIApplication, _ name: String) {
        let image = app.screenshot()
        let attachment = XCTAttachment(screenshot: image)
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["MM_SHOT_DIR"] {
            try? image.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
    }
    // Store the exact colored pixel rows at every native display column. Labels,
    // grid lines and the system background are neutral in either appearance.
    func measuredTrace(_ plot: XCUIElement, vibration: Bool) throws -> [[Int]] {
        let image = try XCTUnwrap(plot.screenshot().image.cgImage)
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        try bytes.withUnsafeMutableBytes { pixels in
            let ctx = try XCTUnwrap(CGContext(data: pixels.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (0..<w).map { x in
            (0..<h).filter { y in
                let i = (w*y+x)*4
                let r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
                return vibration ? b - max(r, g) > 24 : min(g, b) - r > 24
            }
        }
    }
    func swapComparison(_ app: XCUIApplication) {
        app.buttons["compare-menu"].tap()
        let action = app.buttons["compare-swap"]
        XCTAssertTrue(wait(action, "exists == true AND hittable == true", 4))
        action.tap()
        if !action.waitForNonExistence(timeout: 3), action.isHittable {
            action.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        }
        XCTAssertTrue(action.waitForNonExistence(timeout: 3))
    }

    func setCompareTimes(_ app: XCUIApplication, side: Int, start: String, end: String) {
        let exact = app.buttons["compare-exact-\(side)"]
        for _ in 0..<3 where !exact.isHittable { app.swipeUp() }
        exact.tap()
        let alert = app.alerts["Exact times"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        for (index, text) in [start,end].enumerated() {
            let field = alert.textFields.element(boundBy: index)
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.96,dy: 0.5)).tap()
            let length = (field.value as? String)?.count ?? 15
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: length+1) + text)
        }
        let set = alert.buttons["Set"]
        XCTAssertTrue(set.isEnabled); set.tap()
    }

    /// The full 12 seconds should already be measured on the first frame back, even without Record.
    func checkSpectrumAcrossMeasurements(_ app: XCUIApplication) throws {
        app.tabBars.buttons["Live"].tap()
        let spectrum = app.segmentedControls.buttons["Spectrum"]
        if !spectrum.isSelected { spectrum.tap() }
        let maps = ["sound", "vibration"].map { app.element("spectrogram-" + $0) }
        let complete = "value CONTAINS 'Measured steps 120, gaps in view 0'"
        func lastSensorSecond(_ map: XCUIElement) throws -> Int {
            let value = try XCTUnwrap(map.value as? String)
            let stamp = try XCTUnwrap(value.firstMatch(of: /Sensor time (\d+) s/), value)
            return try XCTUnwrap(Int(stamp.1))
        }
        for map in maps { XCTAssertTrue(wait(map, complete, 30), "Initial spectrum: \(String(describing: map.value))") }
        for seconds in [3, 15] {
            let before = try maps.map(lastSensorSecond)
            app.tabBars.buttons["Measurements"].tap()
            XCTAssertTrue(app.tabBars.buttons["Measurements"].isSelected)
            Thread.sleep(forTimeInterval: Double(seconds))
            app.tabBars.buttons["Live"].tap()
            for (i, map) in maps.enumerated() {
                XCTAssertTrue(wait(map, complete, 2), "After \(seconds) s away: \(String(describing: map.value))")
                let after = try lastSensorSecond(map)
                XCTAssertGreaterThanOrEqual(after - before[i], seconds - 1, "The chart showed stale sensor data")
                print("tab-history \(map.identifier) away=\(seconds)s elapsedSensor=\(after - before[i])s \(map.value ?? "")")
            }
            shot(app, "Live-after-\(seconds)s-in-Measurements")
        }
    }

    func wait(_ element: XCUIElement, _ format: String, _ seconds: Double = 10) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)], timeout: seconds) == .completed
    }
}
