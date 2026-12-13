import Foundation
import CryptoKit
import Darwin

enum FirmwareInstall {
    static let version = "0.3.0-dev4"
    static let filename = "MechMote-Sense-" + version
    static let sha256 = "a5b7014c1763e165f20075321710a06da41a83b6cc0bbb9840188da640784871"

    enum Mode: UInt8 { case update = 0, first = 1, takeover = 2 }
    private static let marker = Array("MM-PROV-V1".utf8) + [0x72,0x89,0xa2,0xec,0x59,0x1b]
    static func personalized(_ template: Data, mode: Mode, pin: String, receipt: [UInt8]) throws -> Data {
        guard receipt.count == 16, receipt.contains(where: { $0 != 0 }),
              !template.isEmpty, template.count % 512 == 0, template.count <= 2 * (0xed000-0x27000),
              SHA256.hash(data: template).map({String(format:"%02x",$0)}).joined() == sha256 else { throw Problem.image }
        let count = template.count / 512
        func word(_ i: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(template[i+$1]) << (8*$1) }
        }
        var slot: Int?
        for block in 0..<count {
            let at = block*512, data = at+32
            guard word(at) == 0x0a324655, word(at+4) == 0x9e5d5157, word(at+8) == 0x2000,
                  word(at+12) == 0x27000+UInt32(block*256), word(at+16) == 256,
                  word(at+20) == UInt32(block), word(at+24) == UInt32(count),
                  word(at+28) == 0xada52840, word(at+508) == 0x0ab16f30 else { throw Problem.image }
            if template[data..<data+16].elementsEqual(marker) {
                guard slot == nil, template[data+16..<data+150].allSatisfy({ $0 == 0 }) else { throw Problem.image }
                slot = data+16
            }
        }
        guard let slot else { throw Problem.image }
        var salt = [UInt8](repeating: 0,count: 16), verifier = [UInt8](repeating: 0,count: 97)
        if mode != .update {
            guard SensorPIN.valid(pin) else { throw SensorSecurityError.pin }
            salt = try SensorSecuritySession.random(16)
            guard mm_record(Array(pin.utf8),salt,&verifier) else { throw Problem.image }
        }
        var ticket = [mode.rawValue]+salt+verifier+receipt
        var crc: UInt32 = .max
        for byte in ticket {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0) }
        }
        crc = ~crc
        ticket += (0..<4).map { UInt8(truncatingIfNeeded: crc >> (8*$0)) }
        var image = template
        image.replaceSubrange(slot..<slot+ticket.count, with: ticket)
        return image
    }

    enum Problem: LocalizedError {
        case location, board, radio, image, ejectedDuringWrite
        var errorDescription: String? {
            switch self {
            case .ejectedDuringWrite: return "The drive disconnected during the firmware write."
            case .location: return "Choose the board itself under Browse → Locations. Its top folder contains INFO_UF2.TXT."
            case .board: return "This firmware needs the original XIAO nRF52840 Sense. Check the board model and select its USB drive."
            case .radio: return "This release needs the factory S140 7.3.0 Bluetooth firmware. Check the board’s bootloader information before continuing."
            case .image: return "The firmware in this app is missing or damaged. Reinstall MechMote and try again."
            }
        }
    }

    static func validate(_ text: String) throws {
        let lines = text.components(separatedBy: .newlines)
        guard lines.contains(where: { $0.hasPrefix("UF2 Bootloader") }) else { throw Problem.location }
        guard lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "Board-ID: Seeed_XIAO_nRF52840_Sense" }) else { throw Problem.board }
        guard lines.contains(where: {
            $0.split(whereSeparator: \.isWhitespace) == ["SoftDevice:", "S140", "version", "7.3.0"]
        }) else { throw Problem.radio }
    }

    /// Both STATUS and measurement windows report time since board startup. Allow for whole-second telemetry.
    static func matchesRestart(previousBoot: UInt32?, boot: UInt32, uptime: Duration, elapsed: Duration) -> Bool {
        previousBoot != boot && uptime <= elapsed + .seconds(2)
    }

    static func driveDisconnected(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain, [ENOENT, ENXIO, ENODEV, EIO, ESTALE, ENOTCONN].contains(Int32(clamping: error.code)) { return true }
        if error.domain == NSCocoaErrorDomain, [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return driveDisconnected(underlying) }
        return false
    }

    /// The folder grant is held for each coordinated operation, including the final board identity check.
    static func access(_ folder: URL, copy: Bool, mode: Mode = .update, pin: String = "", receipt: [UInt8] = []) throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var failure: Error?
        var attemptedWrite = false
        let action: (URL) -> Void = { root in
            do {
                guard let info = try? String(contentsOf: root.appendingPathComponent("INFO_UF2.TXT"), encoding: .utf8) else { throw Problem.location }
                try validate(info)
                if copy {
                    guard let url = Bundle.main.url(forResource: filename, withExtension: "uf2") else { throw Problem.image }
                    let data = try personalized(Data(contentsOf: url), mode: mode, pin: pin, receipt: receipt)
                    // UF2 mass storage consumes blocks as they arrive. Write directly to the chosen drive.
                    attemptedWrite = true
                    try data.write(to: root.appendingPathComponent("MECHMOTE.UF2"), options: .withoutOverwriting)
                }
            } catch { failure = error }
        }
        let coordinator = NSFileCoordinator()
        if copy { coordinator.coordinate(writingItemAt: folder, options: .forMerging, error: &coordinationError, byAccessor: action) }
        else { coordinator.coordinate(readingItemAt: folder, options: [], error: &coordinationError, byAccessor: action) }
        if let error = failure ?? coordinationError {
            if attemptedWrite && (driveDisconnected(error as NSError)
                || !FileManager.default.fileExists(atPath: folder.appendingPathComponent("INFO_UF2.TXT").path)) {
                throw Problem.ejectedDuringWrite
            }
            throw error
        }
    }
}
