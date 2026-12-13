import Foundation

/// Run the executable alongside the bundled UF2. Writes only under a new temporary directory.
@main
struct FirmwareInstallCheck {
    static func main() throws {
        try secureMeasurementRoundTrip()
        precondition(FirmwareInstall.matchesRestart(previousBoot: nil, boot: 5, uptime: .seconds(3), elapsed: .seconds(4)))
        precondition(FirmwareInstall.matchesRestart(previousBoot: 4, boot: 5, uptime: .seconds(7), elapsed: .seconds(5)))
        precondition(!FirmwareInstall.matchesRestart(previousBoot: 5, boot: 5, uptime: .seconds(3), elapsed: .seconds(4)))
        precondition(!FirmwareInstall.matchesRestart(previousBoot: nil, boot: 5, uptime: .seconds(600), elapsed: .seconds(4)))
        let ejected = NSError(domain: NSPOSIXErrorDomain, code: Int(ENODEV))
        let providerError = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: ejected])
        precondition(FirmwareInstall.driveDisconnected(providerError))
        precondition(!FirmwareInstall.driveDisconnected(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let info = folder.appendingPathComponent("INFO_UF2.TXT")
        let copied = folder.appendingPathComponent("MECHMOTE.UF2")
        let text = "UF2 Bootloader 0.6.1\r\nModel: Seeed XIAO nRF52840 Sense\r\nBoard-ID: Seeed_XIAO_nRF52840_Sense\r\nSoftDevice: S140 version 7.3.0\r\n"
        let incompatible = ["", text.replacingOccurrences(of: "_Sense", with: "_Sense_Plus"),
                            text.replacingOccurrences(of: "7.3.0", with: "6.1.1"),
                            text.replacingOccurrences(of: "7.3.0", with: "7.3.01")]
        for incorrect in incompatible {
            try incorrect.write(to: info, atomically: true, encoding: .utf8)
            do { try FirmwareInstall.access(folder, copy: true); preconditionFailure("Accepted an incompatible target") }
            catch { precondition(!files.fileExists(atPath: copied.path)) }
        }
        try text.write(to: info, atomically: true, encoding: .utf8)
        try FirmwareInstall.access(folder, copy: false)
        precondition(!files.fileExists(atPath: copied.path))
        let original = try Data(contentsOf: Bundle.main.url(forResource: FirmwareInstall.filename, withExtension: "uf2")!)
        let receipt = Array(1...16).map(UInt8.init)
        for bad in ["123", "1234567", "１２３４５６", "12 456"] {
            do {
                try FirmwareInstall.access(folder, copy: true, mode: .first, pin: bad, receipt: receipt)
                preconditionFailure("Accepted invalid PIN")
            } catch { precondition(!files.fileExists(atPath: copied.path)) }
        }
        var corrupt = original
        corrupt[12] ^= 16
        do {
            _ = try FirmwareInstall.personalized(corrupt, mode: .first, pin: "012345", receipt: receipt)
            preconditionFailure("Accepted altered UF2")
        } catch { }
        try FirmwareInstall.access(folder, copy: true, mode: .first, pin: "012345", receipt: receipt)
        let result = try Data(contentsOf: copied)
        let patch = try locate(result, mode: 1, receipt: receipt)
        let salt=Array(patch[1..<17])
        var expected=[UInt8](repeating:0,count:97)
        precondition(mm_record(Array("012345".utf8),salt,&expected))
        precondition(patch[17..<114].elementsEqual(expected))
        let update = try FirmwareInstall.personalized(original, mode: .update, pin: "", receipt: receipt)
        let updated = try locate(update, mode: 0, receipt: receipt)
        precondition(updated[1..<114].allSatisfy{$0==0})
        let takeover = try FirmwareInstall.personalized(original, mode: .takeover, pin: "654321", receipt: receipt)
        _ = try locate(takeover, mode: 2, receipt: receipt)
        do {
            try FirmwareInstall.access(folder, copy: true, mode: .update, receipt: receipt)
            preconditionFailure("Overwrote existing UF2")
        } catch {}
        print("PASS UF2 board selection, damaged template, PIN validation, registration, update, takeover, receipt, overwrite refusal")
    }

    // Exercise the Swift client against the same board FFI linked into the UF2.
    static func secureMeasurementRoundTrip() throws {
        let client = SensorSecuritySession()
        let board = UnsafeMutableRawPointer.allocate(byteCount: 1024, alignment: 16)
        mm_init(board)
        defer { mm_clear(board); board.deallocate() }
        let salt = try SensorSecuritySession.random(16)
        let testPIN = "003908"
        var record = [UInt8](repeating: 0, count: 97)
        var reply = record
        precondition(mm_record(Array(testPIN.utf8), salt, &record))
        let request = try client.start(pin: testPIN, salt: salt)
        let seed = try SensorSecuritySession.random(32)
        precondition(mm_board_reply(board, record, salt, seed, Array(request.dropFirst()), &reply))
        let proof = try client.finish(reply)
        precondition(mm_board_finish(board, Array(proof.dropFirst())))
        for flags: UInt8 in [0, 1, 3, 4, 5, 7, 4, 0] {
            let body: [UInt8] = [0x51, flags, 1]
            let command = try client.seal(body)
            var decoded = [UInt8](repeating: 0, count: 3)
            precondition(command.first == 4 && mm_open(board, Array(command.dropFirst()), command.count-1, &decoded, decoded.count) == 3)
            precondition(decoded == body)
            precondition(mm_open(board, Array(command.dropFirst()), command.count-1, &decoded, decoded.count) == 0)
        }
        // Include the longest legal encrypted raw notification on MTU 247.
        for (channel,length) in [(6,20), (7,20), (17,4), (8,74), (12,20), (10,218)] {
            let payload = [UInt8(channel)] + (0..<length).map { UInt8(truncatingIfNeeded: $0) }
            var wire = [UInt8](repeating: 0,count: payload.count+24)
            precondition(mm_seal(board,payload,payload.count,&wire,wire.count) == wire.count)
            let opened = try client.open(wire)
            precondition(opened == payload && wire.count + 1 <= 244)
        }
        print("PASS Swift authenticated start/stop, replay rejection and lossless measurement envelopes")
    }

    static func locate(_ data: Data, mode: UInt8, receipt: [UInt8]) throws -> [UInt8] {
        let marker = Data("MM-PROV-V1".utf8)
        guard let range = data.range(of: marker) else { throw FirmwareInstall.Problem.image }
        let offset = range.lowerBound + 16
        let ticket = Array(data[offset..<offset+130])
        precondition(ticket[0] == mode && ticket[114..<130].elementsEqual(receipt))
        return ticket
    }
}
