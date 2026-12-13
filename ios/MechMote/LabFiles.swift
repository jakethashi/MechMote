import Foundation

struct LabMachine: Codable, Identifiable, Hashable {
    var id = UUID(), created = Date(), edited = Date()
    var name = "", type = "", maker = "", model = "", serial = ""
    var position = "", orientation = "", mounting = "", notes = ""
    var archived = false
    var photo: Data?
}

extension LabMachine {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        created = try fields.decode(Date.self, forKey: .created)
        edited = try fields.decode(Date.self, forKey: .edited)
        name = try fields.decode(String.self, forKey: .name)
        func text(_ key: CodingKeys) throws -> String { try fields.decodeIfPresent(String.self, forKey: key) ?? "" }
        type = try text(.type); maker = try text(.maker); model = try text(.model); serial = try text(.serial)
        position = try text(.position); orientation = try text(.orientation); mounting = try text(.mounting); notes = try text(.notes)
        archived = try fields.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        photo = try fields.decodeIfPresent(Data.self, forKey: .photo)
    }
}

struct LabSensor: Codable, Equatable {
    let identity, firmware: String
    let range, gain, audioHz, imuHz: Int
    let policy: Int?
}

enum LabState: String, Codable {
    case recording, interrupted, finalizing, completed, incomplete, failed
    var unfinished: Bool { self == .recording || self == .interrupted || self == .finalizing }
}

struct LabChannel: Codable {
    var samples = 0, blocks = 0, gaps = 0, clipped = 0
    var missingNative = 0
    var firstSecond: Double?, lastSecond: Double?
    var strides: [Int] = []
    var minimumHz: Double?, maximumHz: Double?
}

/// One change of the delivered audio rate. The first entry is the rate at the start of the recording.
struct LabRateChange: Codable, Equatable {
    let second, hz: Double
}

struct LabExtrema: Codable, Equatable {
    var count = 0
    var low, high: Double?
    var lowUs, highUs: Int64?
    mutating func add(_ rms: Double, at time: Int64) {
        count += 1
        if low.map({ rms < $0 }) ?? true { low = rms; lowUs = time }
        if high.map({ rms > $0 }) ?? true { high = rms; highUs = time }
    }
}

/// Overview cached in the manifest so that a measurement opens without reading its raw file.
/// It is optional and versioned: manifests written before it existed still load, and a changed
/// method is recomputed once. Levels are linear full scale for sound and m/s² for vibration.
struct LabSummary: Codable, Equatable {
    // Include valid trailing windows of either channel at every segment boundary.
    static let current = 6
    var version = LabSummary.current
    var soundRMS: Double?, vibrationRMS: Double?
    var step = 1.0
    var sound: [Double?] = [], vibration: [Double?] = []
    var audioRates: [LabRateChange] = []
    var extrema: [[LabExtrema]]?
    var gaps: [LabBreak]?
    var bandwidthChanged: Bool { audioRates.count > 1 }
}

struct LabSegment: Codable {
    let number: Int, boot: UInt32
    let anchorMCUUs, anchorPhoneUs: UInt64
}

struct LabSession: Codable, Identifiable {
    var id = UUID(), created = Date()
    var format = 1, algorithm = "MechMote FFT 250ms/100ms v1"
    var title: String, sensor: LabSensor
    var machineSnapshot: LabMachine?
    var machineID: UUID?
    var notes = "", conditions = ""
    var state = LabState.recording
    var bytes: UInt64 = 0
    var duration = 0.0, segments = 0, interruptions = 0, invalidPackets = 0
    var channels = [LabChannel(), LabChannel()]
    var anchors: [LabSegment] = []
    var reason: String?
    // Must stay optional: older manifests do not contain it.
    var rawRevision: UUID?
    var summary: LabSummary?
    /// Completed captures are plotted in MCU time. The phone may receive the final
    /// packets later. Incomplete captures keep their full extent, including known outages.
    var timelineDuration: Double {
        guard state == .completed, !partial, let end = channels.compactMap(\.lastSecond).max(), end > 0 else { return duration }
        return end
    }
    var unevenCoverage: Bool {
        guard let a = channels.first, let b = channels.last,
              let a0 = a.firstSecond, let b0 = b.firstSecond, let a1 = a.lastSecond, let b1 = b.lastSecond else { return true }
        return abs(a0-b0) > 0.15 || abs(a1-b1) > 0.15
    }
    var partial: Bool {
        unevenCoverage || state == .incomplete || state == .failed || segments > 1 || interruptions > 0 || invalidPackets > 0 ||
        channels.contains { $0.samples == 0 || $0.gaps > 0 || $0.clipped > 0 }
    }
}

struct LabIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum LabFiles {
    // Serialize manifest revision checks and writes. The raw scan and FFT never hold this lock.
    static let manifestLock = NSLock()
    static func folder(_ root: URL, _ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    static func raw(_ dir: URL) -> URL { dir.appendingPathComponent("raw/packets.mml") }
    // A user starts recording after unlock. Keep the stream and each atomic replacement
    // of its manifest writable during subsequent screen locks.
    static var recordingProtection: Data.WritingOptions {
        #if os(iOS)
        return .completeFileProtectionUntilFirstUserAuthentication
        #else
        return []
        #endif
    }
    static func manifest(_ dir: URL) -> URL { dir.appendingPathComponent("manifest.json") }
    static func save<T: Encodable>(_ value: T, _ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)))
        }
        var options: Data.WritingOptions = .atomic
        if url.lastPathComponent == "manifest.json" { options.formUnion(recordingProtection) }
        try encoder.encode(value).write(to: url, options: options)
    }
    static func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            return try Date.ISO8601FormatStyle().parse(text)
        }
        return try decoder.decode(type, from: Data(contentsOf: url))
    }
    static func available(_ dir: URL) throws -> Int64 {
        let fs = try FileManager.default.attributesOfFileSystem(forPath: dir.path)
        guard let n = fs[.systemFreeSize] as? NSNumber else { throw LabIssue("Available space is unknown.") }
        return n.int64Value
    }
}

// V1 record: "ML", kind, version, uint16 payload length, uint64 elapsed host µs,
// payload, uint32 CRC32 of header + payload. All integers little endian.
enum LabKind: UInt8 { case raw = 1, interruption, summary, levels, event }
struct LabRecord {
    let kind: LabKind, elapsed: UInt64, data: Data
    static let table: [UInt32] = (0..<256).map { i in
        var n = UInt32(i)
        for _ in 0..<8 { n = n & 1 == 0 ? n >> 1 : (n >> 1) ^ 0xedb88320 }
        return n
    }
    static func crc(_ bytes: Data) -> UInt32 {
        ~bytes.reduce(UInt32.max) { (v, b) in table[Int((v ^ UInt32(b)) & 255)] ^ (v >> 8) }
    }
    func encoded() throws -> Data {
        guard data.count <= 1024 else { throw LabIssue("Oversized Lab packet.") }
        var result = Data([77, 76, kind.rawValue, 1])
        result.labAppend(UInt16(data.count))
        result.labAppend(elapsed)
        result.append(data)
        result.labAppend(Self.crc(result))
        return result
    }
}

extension Data {
    mutating func labAppend<T: FixedWidthInteger>(_ n: T) {
        var value = n.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}

final class LabReader {
    private let file: FileHandle
    private var buffer = Data(), cursor = 0
    private(set) var offset: UInt64
    init(_ url: URL, offset: UInt64 = 0) throws {
        file = try FileHandle(forReadingFrom: url)
        self.offset = offset
        try file.seek(toOffset: offset)
    }
    deinit { try? file.close() }
    private func fill(_ n: Int) throws -> Bool {
        if buffer.count - cursor < n {
            buffer = Data(buffer.dropFirst(cursor))
            cursor = 0
            buffer.append(try file.read(upToCount: 65536) ?? Data())
        }
        return buffer.count - cursor >= n
    }
    func next() throws -> LabRecord? {
        guard try fill(14) else {
            if cursor != buffer.count { throw LabIssue("Truncated record header.") }
            return nil
        }
        let h = Array(buffer[cursor..<cursor+14])
        guard h[0...1].elementsEqual([77,76]), h[3] == 1, let kind = LabKind(rawValue: h[2]) else {
            throw LabIssue("Unknown Lab record format.")
        }
        let length = Int(Wire.unsigned(h, 4, 2)), total = 18 + length
        guard length <= 1024, try fill(total) else { throw LabIssue("Truncated or oversized record.") }
        let body = buffer.subdata(in: cursor..<cursor+total-4)
        let checksum = Wire.unsigned(Array(buffer[cursor+total-4..<cursor+total]), 0, 4)
        guard UInt64(LabRecord.crc(body)) == checksum else { throw LabIssue("Packet checksum mismatch.") }
        cursor += total
        offset += UInt64(total)
        return LabRecord(kind: kind, elapsed: Wire.unsigned(h, 6, 8), data: Data(body.dropFirst(14)))
    }
}

// One segment maps MCU time to session time. The first received packet anchors the segment
// to the phone's monotonic clock. Sample intervals inside the segment use MCU time only.
enum LabTime {
    // All selection boundaries use nearest microsecond, with half ticks rounded away from zero.
    static func us(_ seconds: Double) -> Int64 {
        guard seconds > 0 else { return 0 }
        let scaled = (seconds * 1_000_000).rounded()
        return scaled < Double(Int64.max) ? Int64(scaled) : .max
    }
    static func seconds(_ us: Int64) -> Double { Double(us) / 1_000_000 }

    static func parse(_ text: String) -> Int64? {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".").components(separatedBy: ":")
        guard (1...3).contains(fields.count) else { return nil }
        var total: Decimal = 0
        for (i, field) in fields.enumerated() {
            let pieces = field.components(separatedBy: ".")
            guard !field.isEmpty, pieces.count <= (i == fields.count-1 ? 2 : 1),
                  pieces.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  field.count <= 20, let n = Decimal(string: field, locale: Locale(identifier: "en_US_POSIX")),
                  i == 0 || n < 60 else { return nil }
            total = total * 60 + n
        }
        var ticks = total * 1_000_000, rounded: Decimal = 0
        NSDecimalRound(&rounded, &ticks, 0, .plain)
        guard rounded <= Decimal(Int64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}

struct LabTimeline {
    var boot: UInt32?, number = 0
    var nextIndex = [UInt32?](repeating: nil, count: 2), strides = [0,0]
    var lastUs = [UInt64?](repeating: nil, count: 2)
    private var floorUs: Int64 = 0, latestUs: Int64 = 0, startUs: Int64 = 0
    private var anchor: UInt64 = 0
    mutating func boundary() { boot = nil }
    func sessionUs(_ sensor: UInt64) -> Int64 {
        if sensor < anchor { return max(floorUs, startUs - Int64(clamping: anchor - sensor)) }
        let delta = Int64(clamping: sensor - anchor)
        return startUs + min(Int64.max - startUs, delta)
    }
    func time(_ sensorSeconds: Double) -> Double { LabTime.seconds(sessionUs(UInt64(LabTime.us(sensorSeconds)))) }
    mutating func accept(_ p: SignalPacket, elapsed: UInt64) -> (new: Bool, gap: Bool) {
        let fresh = boot != p.boot
        if fresh {
            boot = p.boot; number += 1
            floorUs = latestUs
            startUs = max(floorUs, Int64(clamping: elapsed))
            anchor = p.lastUs
            nextIndex = [nil,nil]; strides = [0,0]; lastUs = [nil,nil]
        }
        let c = p.channel
        let gap = nextIndex[c].map { $0 != p.first || strides[c] != p.stride || p.flags & 1 != 0 ||
            abs(Double(p.time(0)) - Double(lastUs[c] ?? 0) - Double(p.period)/65536) > max(2500, 2 * Double(p.period)/65536)
        } ?? false
        nextIndex[c] = p.first &+ UInt32(p.count * p.stride)
        strides[c] = p.stride; lastUs[c] = p.lastUs
        latestUs = max(latestUs, sessionUs(p.lastUs))
        return (fresh, gap)
    }
}

struct LabAudit {
    var timeline = LabTimeline()
    private var lastRawReceipt = [UInt64?](repeating: nil, count: 2)
    func missingAtStop(_ elapsed: UInt64) -> String? {
        let names = ["sound", "vibration"]
        let stale = names.indices.filter { i in
            let last = lastRawReceipt[i] ?? 0
            return elapsed > last && elapsed - last >= 2_000_000
        }
        guard !stale.isEmpty else { return nil }
        return "No recent " + stale.map { names[$0] }.joined(separator: " or ") + " packets at Stop. The uncovered time is shown in the recording."
    }
    mutating func apply(_ r: LabRecord, to s: inout LabSession) {
        s.duration = max(s.duration, Double(r.elapsed)/1e6)
        if r.kind == .interruption {
            s.interruptions += 1; timeline.boundary(); s.reason = String(decoding: r.data, as: UTF8.self)
        }
        guard r.kind == .raw else { return }
        guard let p = SignalPacket(Array(r.data)) else { s.invalidPackets += 1; return }
        lastRawReceipt[p.channel] = r.elapsed
        let expected = timeline.nextIndex[p.channel], sameProfile = timeline.boot == p.boot && timeline.strides[p.channel] == p.stride
        let mark = timeline.accept(p, elapsed: r.elapsed)
        s.segments = timeline.number
        if mark.new {
            s.anchors.append(LabSegment(number: timeline.number, boot: p.boot, anchorMCUUs: p.lastUs, anchorPhoneUs: r.elapsed))
        }
        if mark.new && timeline.number > 1 { s.reason = "Recording contains separate time segments." }
        let i = p.channel
        if mark.gap { s.channels[i].gaps += 1 }
        if sameProfile, let expected {
            let missing = p.first &- expected
            if missing < 0x80000000 { s.channels[i].missingNative += Int(missing) }
        }
        let first = timeline.time(Double(p.time(0))/1e6), last = timeline.time(Double(p.lastUs)/1e6)
        s.channels[i].firstSecond = min(s.channels[i].firstSecond ?? first, first)
        s.channels[i].lastSecond = max(s.channels[i].lastSecond ?? last,last)
        if p.flags & 2 != 0 { s.channels[i].clipped += 1 }
        s.channels[i].samples += p.count; s.channels[i].blocks += 1
        if !s.channels[i].strides.contains(p.stride) { s.channels[i].strides.append(p.stride) }
        s.channels[i].minimumHz = min(s.channels[i].minimumHz ?? p.sampleHz, p.sampleHz)
        s.channels[i].maximumHz = max(s.channels[i].maximumHz ?? p.sampleHz, p.sampleHz)
        s.duration = max(s.duration, timeline.time(Double(p.lastUs)/1e6))
    }
}

final class LabWriter {
    let directory: URL
    private let queue = DispatchQueue(label: "MechMote.lab.disk", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 256)
    private let clock = DispatchTime.now().uptimeNanoseconds
    private var file: FileHandle?, audit = LabAudit(), session: LabSession, checkpoint = 0.0
    private let freeSpace: (URL) throws -> Int64
    private let update: (LabSession) -> Void
    // Input methods have one producer (the BLE/main queue); mutable file state belongs to queue.
    private(set) var closing = false
    init(root: URL, session: LabSession, freeSpace: @escaping (URL) throws -> Int64 = LabFiles.available, update: @escaping (LabSession) -> Void) throws {
        self.session = session; self.update = update; self.freeSpace = freeSpace
        directory = LabFiles.folder(root, session.id)
        let fm = FileManager.default
        guard try freeSpace(root) > 8_000_000 else { throw LabIssue("At least 8 MB free space is required to start.") }
        guard session.state == .recording, session.bytes == 0, !fm.fileExists(atPath: directory.path) else {
            throw LabIssue("This measurement already exists.")
        }
        let raw = LabFiles.raw(directory)
        try fm.createDirectory(at: raw.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try Data().write(to: raw, options: LabFiles.recordingProtection)
            file = try FileHandle(forWritingTo: raw)
            try LabFiles.save(session, LabFiles.manifest(directory))
        } catch { try? fm.removeItem(at: directory); throw error }
    }
    func append(_ kind: LabKind, _ data: Data) {
        guard !closing else { return }
        guard slots.wait(timeout: .now()) == .success else { finish("Disk queue filled. Recording stopped."); return }
        let record = LabRecord(kind: kind, elapsed: (DispatchTime.now().uptimeNanoseconds-clock)/1000, data: data)
        queue.async { [self] in
            defer { slots.signal() }
            guard let file else { return }
            do {
                let b = try record.encoded()
                try file.write(contentsOf: b)
                audit.apply(record, to: &session)
                session.bytes += UInt64(b.count)
                if kind == .interruption { session.state = .interrupted }
                if kind == .raw { session.state = .recording }
                if kind == .interruption || session.duration >= checkpoint+1 {
                    try file.synchronize()
                    try LabFiles.save(session, LabFiles.manifest(directory))
                    update(session); checkpoint = session.duration
                    if try freeSpace(directory) < 4_000_000 { complete("Storage is nearly full.") }
                }
            } catch { complete(error.localizedDescription) }
        }
    }
    func finish(_ fault: String? = nil) {
        guard !closing else { return }
        closing = true
        let stoppedAt = (DispatchTime.now().uptimeNanoseconds - clock) / 1000
        queue.async { [self] in complete(fault, stoppedAt: stoppedAt) }
    }
    func drain() { queue.sync {} }
    private func complete(_ fault: String?, stoppedAt: UInt64? = nil) {
        guard let file else { return }
        self.file = nil
        let missingTail = stoppedAt.flatMap { audit.missingAtStop($0) }
        if let stoppedAt { session.duration = max(session.duration, Double(stoppedAt)/1e6) }
        session.state = .finalizing
        // The last committed byte count excludes a partially written record after ENOSPC.
        // Leave an unfinished manifest on disk until the stream has been closed.
        try? LabFiles.save(session, LabFiles.manifest(directory))
        var failure = fault
        do {
            if fault != nil { try file.truncate(atOffset: session.bytes) }
            try file.synchronize()
        } catch { failure = error.localizedDescription }
        do { try file.close() } catch { failure = error.localizedDescription }
        session.state = failure == nil && missingTail == nil && !session.partial && session.segments == 1 ? .completed : .incomplete
        if let reason = failure ?? missingTail { session.reason = reason }
        do { try LabFiles.save(session, LabFiles.manifest(directory)) }
        catch { session.state = .failed; session.reason = error.localizedDescription }
        update(session)
    }

    static func recover(_ original: LabSession, directory: URL) throws -> LabSession {
        var s = original
        // Persist the unfinished state before touching raw. A second recovery safely repeats the scan.
        s.summary = nil
        s.rawRevision = UUID()
        s.state = .finalizing
        try LabFiles.manifestLock.withLock { try LabFiles.save(s, LabFiles.manifest(directory)) }
        s.anchors = []; s.channels = [LabChannel(), LabChannel()]; s.duration = 0; s.bytes = 0
        s.interruptions = 0; s.invalidPackets = 0; s.segments = 0
        var audit = LabAudit()
        let raw = LabFiles.raw(directory)
        let reader = try LabReader(raw)
        var reason = "Recording ended before finalization."
        do { while let r = try reader.next() { audit.apply(r, to: &s); s.bytes = reader.offset } }
        catch let e as LabIssue {
            reason += " " + e.message
            let f = try FileHandle(forWritingTo: raw)
            defer { try? f.close() }; try f.truncate(atOffset: s.bytes); try f.synchronize()
        }
        s.state = .incomplete; s.reason = reason
        try LabFiles.manifestLock.withLock { try LabFiles.save(s, LabFiles.manifest(directory)) }
        return s
    }
}
