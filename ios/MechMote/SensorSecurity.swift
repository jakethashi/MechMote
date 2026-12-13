import Foundation
import Security

enum SensorSecurityError: LocalizedError, Equatable {
    case pin, random, profile, registrationUnavailable, cooldown, confirmation, frame, storage, target
    case invalidInstallTicket, sensorStartup, sensorStorage, missingRegistration, damagedRegistration, writeVerification
    var errorDescription: String? {
        switch self {
        case .pin: return "Enter exactly six digits."
        case .random: return "The phone could not generate a secure session. Try again."
        case .profile: return "This sensor needs compatible secure firmware. Open the cable installation guide."
        case .registrationUnavailable: return "The sensor reports that PIN access is unavailable. This firmware gives no specific cause. Use Copy diagnostics on the Sensor tab."
        case .cooldown: return "Too many PIN attempts. Wait before trying again. Repeated attempts can extend the wait to 15 minutes."
        case .invalidInstallTicket: return "The sensor rejected the setup data in this firmware. Open the cable installation guide and check the selected firmware and sensor."
        case .sensorStartup: return "The sensor could not start its security hardware. If this persists after a restart, use Copy diagnostics on the Sensor tab."
        case .sensorStorage: return "The sensor cannot read its security storage. Check its power and use Copy diagnostics on the Sensor tab."
        case .missingRegistration: return "This sensor has no PIN registration. Choose First install in the cable installation guide to set it up."
        case .damagedRegistration: return "The PIN registration on the sensor is damaged. Use Copy diagnostics on the Sensor tab before changing the installation."
        case .writeVerification: return "The sensor could not confirm a write to its security storage. Check its power and use Copy diagnostics on the Sensor tab."
        case .confirmation: return "The sensor could not verify this PIN. Check the PIN before trying again."
        case .frame: return "The secure session could not verify the sensor response. Reconnect to try again."
        case .storage: return "The PIN could not be saved or removed from this iPhone’s Keychain."
        case .target: return "The sensor did not confirm this cable installation. Check the selected sensor. If it was already set up, reconnect with its existing PIN."
        }
    }
}

struct SensorAccessMetadata {
    let state: UInt8
    private let salt: ArraySlice<UInt8>

    init(_ bytes: [UInt8]) throws {
        guard bytes.count == 18, bytes[0] == 1 else { throw SensorSecurityError.profile }
        state = bytes[1]
        salt = bytes.dropFirst(2)
    }

    func verificationSalt() throws -> [UInt8] {
        switch state {
        case 0: throw SensorSecurityError.registrationUnavailable
        case 1: return Array(salt)
        case 2: throw SensorSecurityError.cooldown
        case 3: throw SensorSecurityError.invalidInstallTicket
        case 4: throw SensorSecurityError.sensorStartup
        case 5: throw SensorSecurityError.sensorStorage
        case 6: throw SensorSecurityError.missingRegistration
        case 7: throw SensorSecurityError.damagedRegistration
        case 8: throw SensorSecurityError.writeVerification
        default: throw SensorSecurityError.profile
        }
    }
}

enum SensorPIN {
    static func valid(_ pin: String) -> Bool {
        pin.utf8.count == 6 && pin.utf8.allSatisfy { (48...57).contains($0) }
    }
    private static func query(_ id: UUID?) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: "MechMote.PIN.v1", kSecAttrSynchronizable: false]
        if let id { query[kSecAttrAccount] = id.uuidString }
        return query
    }
    static func load(_ id: UUID) throws -> String? {
        var q = query(id)
        q[kSecReturnData] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data,
              let pin = String(data: bytes, encoding: .ascii), valid(pin) else { throw SensorSecurityError.storage }
        return pin
    }
    static func forget(_ id: UUID?) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SensorSecurityError.storage }
    }
    static func remember(_ pin: String, for id: UUID) throws {
        guard valid(pin) else { throw SensorSecurityError.pin }
        var q = query(id)
        let attrs: [CFString: Any] = [kSecValueData: Data(pin.utf8),
                                      kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SensorSecurityError.storage }
        q.merge(attrs) { _, rhs in rhs }
        guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { throw SensorSecurityError.storage }
    }
}

/// Installation receipt on the first authenticated frame of every connection.
struct SecureCounterReading {
    let supportsMeasurements: Bool
    let boot: UInt32
    let count: UInt32
    init(_ body: [UInt8], installationReceipt: [UInt8]? = nil) throws {
        guard body.count == 27, body[0] == 0x50, body[1] == 1, [1,2].contains(body[2]) else { throw SensorSecurityError.frame }
        supportsMeasurements = body[2] == 2
        if let receipt = installationReceipt, !body[7..<23].elementsEqual(receipt) { throw SensorSecurityError.target }
        func word(_ offset: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(body[offset+$1]) << (8*$1) }
        }
        boot = word(3); count = word(23)
    }
}

final class SensorSecuritySession {
    private let state = UnsafeMutableRawPointer.allocate(byteCount: 1024, alignment: 16)
    init() { mm_init(state) }
    deinit { mm_clear(state); state.deallocate() }

    static func random(_ size: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size)
        guard SecRandomCopyBytes(kSecRandomDefault,size,&bytes) == errSecSuccess else { throw SensorSecurityError.random }
        return bytes
    }
    func start(pin: String, salt: [UInt8]) throws -> Data {
        guard SensorPIN.valid(pin), salt.count == 16 else { throw SensorSecurityError.pin }
        var request = [UInt8](repeating: 0, count: 65)
        guard mm_client_start(state,Array(pin.utf8),salt,try Self.random(32),&request) else { throw SensorSecurityError.profile }
        return Data([1]+request)
    }
    func finish(_ bytes: [UInt8]) throws -> Data {
        var proof = [UInt8](repeating: 0,count: 32)
        guard bytes.count == 97, mm_client_finish(state,bytes,&proof) else { throw SensorSecurityError.confirmation }
        return Data([3]+proof)
    }
    func seal(_ body: [UInt8]) throws -> Data {
        guard !body.isEmpty, body.count <= 219 else { throw SensorSecurityError.frame }
        var packet = [UInt8](repeating: 0, count: body.count + 24)
        guard mm_seal(state, body, body.count, &packet, packet.count) == packet.count else { throw SensorSecurityError.frame }
        return Data([4] + packet)
    }
    func open(_ bytes: [UInt8]) throws -> [UInt8] {
        var plain = [UInt8](repeating: 0,count: 224)
        guard bytes.count > 24, bytes.count <= 248 else { throw SensorSecurityError.frame }
        let count = mm_open(state,bytes,bytes.count,&plain,plain.count)
        guard count > 0 else { throw SensorSecurityError.frame }
        return Array(plain.prefix(count))
    }
}
