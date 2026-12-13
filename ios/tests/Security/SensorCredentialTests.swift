import XCTest
import Security
@testable import MechMote

final class SensorCredentialTests: XCTestCase {
    func testBatteryCapabilityIsOptionalForAnAuthenticatedSensor() throws {
        var info = [UInt8](repeating: 0, count: 20)
        info[0] = 2
        info[19] = 3
        XCTAssertFalse(try XCTUnwrap(DeviceInfo(info)).supportsSecurePower)
        info[19] |= 32
        XCTAssertTrue(try XCTUnwrap(DeviceInfo(info)).supportsSecurePower)
        var estimator = SensorBatteryEstimator()
        let voltage = SensorPower(packet: Data([1, 3, 0xd8, 0x0e]))
        let reading = estimator.receive(voltage, at: 1)
        XCTAssertEqual(reading.source, .charging(millivolts: 3800))
        XCTAssertEqual(reading.percent, 50)
        XCTAssertNil(estimator.receive(SensorPower(packet: Data([1, 2, 0, 0])), at: 6).percent)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testRestartOnboardingForgetsEverySensorPIN() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MM_TEST_DELETE_ALL"] == "1",
                          "Requires a disposable simulator app library.")
        let first = UUID(), second = UUID()
        try SensorPIN.remember("010203", for: first)
        try SensorPIN.remember("405060", for: second)
        UserDefaults.standard.set(first.uuidString, forKey: "lastSensorID")
        UserDefaults.standard.set(true, forKey: "setupComplete")
        try MonitorLink().resetLocalApplication()
        XCTAssertNil(try SensorPIN.load(first))
        XCTAssertNil(try SensorPIN.load(second))
        XCTAssertNil(UserDefaults.standard.object(forKey: "lastSensorID"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "setupComplete"))
    }
    #endif

    func testOnlyReadyAccessMetadataReleasesTheSaltForAPINAttempt() throws {
        let salt = Array(1...16).map(UInt8.init)
        let ready = try SensorAccessMetadata([1, 1] + salt)
        XCTAssertEqual(try ready.verificationSalt(), salt)

        let blocked: [UInt8: SensorSecurityError] = [
            0: .registrationUnavailable, 2: .cooldown, 3: .invalidInstallTicket,
            4: .sensorStartup, 5: .sensorStorage, 6: .missingRegistration,
            7: .damagedRegistration, 8: .writeVerification, 9: .profile, 255: .profile
        ]
        for (state, expected) in blocked {
            let metadata = try SensorAccessMetadata([1, state] + salt)
            XCTAssertThrowsError(try metadata.verificationSalt()) { error in
                XCTAssertEqual(error as? SensorSecurityError, expected, "Access state \(state)")
            }
        }
    }

    func testAccessMetadataRequiresTheKnownVersionAndExactLength() {
        let valid: [UInt8] = [1, 1] + Array(repeating: 0, count: 16)
        var differentVersion = valid
        differentVersion[0] = 2
        for invalid in [[], Array(valid.dropLast()), valid + [0], differentVersion] {
            XCTAssertThrowsError(try SensorAccessMetadata(invalid)) { error in
                XCTAssertEqual(error as? SensorSecurityError, .profile)
            }
        }
    }

    func testRememberAndForgetAreDeviceLocal() throws {
        let id = UUID()
        defer { try? SensorPIN.forget(id) }
        XCTAssertNil(try SensorPIN.load(id))
        try SensorPIN.remember("001234", for: id)
        XCTAssertEqual(try SensorPIN.load(id), "001234")
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "MechMote.PIN.v1",
            kSecAttrAccount: id.uuidString, kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            kSecReturnAttributes: true
        ]
        var value: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &value), errSecSuccess)
        let attrs = try XCTUnwrap(value as? NSDictionary)
        XCTAssertEqual(attrs[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertFalse((attrs[kSecAttrSynchronizable] as? NSNumber)?.boolValue ?? false)
        try SensorPIN.remember("000987", for: id)
        XCTAssertEqual(try SensorPIN.load(id), "000987")
        try SensorPIN.forget(id)
        XCTAssertNil(try SensorPIN.load(id))
    }

    func testOnlyTheReceiptOfTheCableSelectedSensorCompletesInstallation() throws {
        let receipt = Array(1...16).map(UInt8.init)
        var payload: [UInt8] = [0x50, 1, 1, 12, 0, 0, 0]
        payload += receipt + [4, 3, 2, 1]
        let reading = try SecureCounterReading(payload, installationReceipt: receipt)
        XCTAssertEqual(reading.boot,12)
        XCTAssertEqual(reading.count,0x01020304)
        var another = receipt; another[0] ^= 1
        XCTAssertThrowsError(try SecureCounterReading(payload, installationReceipt: another))
        XCTAssertThrowsError(try SecureCounterReading(Array(payload.dropLast())))
        XCTAssertFalse(reading.supportsMeasurements)
        payload[2] = 2
        XCTAssertTrue(try SecureCounterReading(payload, installationReceipt: receipt).supportsMeasurements)
        XCTAssertThrowsError(try SecureCounterReading(payload, installationReceipt: another))
        payload[2] = 3
        XCTAssertThrowsError(try SecureCounterReading(payload))
    }

    func testExistingRegistrationCanReconnectWithoutConfirmingRejectedInstallation() throws {
        let expectedReceipt = Array(1...16).map(UInt8.init)
        var response: [UInt8] = [0x50, 1, 2, 12, 0, 0, 0]
        response += Array(repeating: 0, count: 16) + [1, 0, 0, 0]
        XCTAssertTrue(try SecureCounterReading(response).supportsMeasurements)
        XCTAssertThrowsError(try SecureCounterReading(response, installationReceipt: expectedReceipt)) { error in
            XCTAssertEqual(error as? SensorSecurityError, .target)
        }
    }

    func testOnlySixASCIIDigitsCanBeStored() throws {
        let id = UUID()
        for value in ["", "12345", "1234567", "１２３４５６", "12 456"] {
            XCTAssertThrowsError(try SensorPIN.remember(value, for: id))
        }
        XCTAssertNil(try SensorPIN.load(id))
    }
}
