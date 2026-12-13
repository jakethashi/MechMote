import Foundation

private final class LabCSV {
    let file: FileHandle
    var buffer = Data()
    init(_ url: URL, _ header: String) throws {
        try Data().write(to: url); file = try FileHandle(forWritingTo: url)
        try row(header)
    }
    deinit { try? file.close() }
    func row(_ value: String) throws {
        buffer.append(contentsOf: value.utf8); buffer.append(10)
        if buffer.count >= 65536 { try flush() }
    }
    func flush() throws { try file.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
}
private final class LabWave {
    let file: FileHandle, name: String, hz: UInt32
    var size: UInt32 = 0
    init(_ dir: URL, number: Int, hz: Double) throws {
        self.hz = UInt32(hz.rounded())
        name = "audio-\(number).wav"
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 0, count: 44).write(to: url)
        file = try FileHandle(forWritingTo: url); try file.seekToEnd()
    }
    func add(_ payload: Data) throws { try file.write(contentsOf: payload); size += UInt32(payload.count) }
    func finish() throws {
        var b = Data("RIFF".utf8); b.labAppend(size+36); b.append(contentsOf: "WAVEfmt ".utf8)
        b.labAppend(UInt32(16)); b.labAppend(UInt16(1)); b.labAppend(UInt16(1)); b.labAppend(hz)
        b.labAppend(hz*2); b.labAppend(UInt16(2)); b.labAppend(UInt16(16)); b.append(contentsOf: "data".utf8); b.labAppend(size)
        try file.seek(toOffset: 0); try file.write(contentsOf: b); try file.close()
    }
}
enum LabExport {
    static func prepare(_ session: LabSession, directory: URL, to dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.copyItem(at: directory.appendingPathComponent("raw"), to: dir.appendingPathComponent("raw"))
        try LabFiles.save(session, LabFiles.manifest(dir))
        let imu = try LabCSV(dir.appendingPathComponent("imu.csv"), "segment,boot_id,t_mcu_us,native_index,x_int16,y_int16,z_int16,flags")
        let blocks = try LabCSV(dir.appendingPathComponent("audio-blocks.csv"), "segment,boot_id,first_native_index,count,stride,t_first_mcu_us,t_last_mcu_us,period_us_q16,flags,boundary,wav,wav_first_sample")
        let features = try LabCSV(dir.appendingPathComponent("features.csv"), "segment_key,window_end_mcu_s,session_s,audio_rms_fs,vibration_rms_m_s2,audio_peak_hz,vibration_peak_hz,shared_hz")
        let events = try LabCSV(dir.appendingPathComponent("events.csv"), "segment,elapsed_phone_us,kind,detail")
        let levels = try LabCSV(dir.appendingPathComponent("levels.csv"), "boot_id,centre_mcu_s,vibration_rms_m_s2,audio_rms_fs,flags")
        let summaries = try LabCSV(dir.appendingPathComponent("windows.csv"), "boot_id,centre_mcu_s,vibration_rms_m_s2,audio_rms_fs,flags")
        var decoder = LiveDecoder(), wave: LabWave?, number = 0, waveSegment = 0
        func field(_ v: Double?) -> String { v.map { String($0) } ?? "" }
        try LabAnalysis.visit(LabFiles.raw(dir), interval: 0...Double.greatestFiniteMagnitude, packet: { r,p,t,boundary in
            if r.kind == .interruption {
                try wave?.finish(); wave = nil; decoder.disconnect()
                let reason = String(decoding: r.data, as: UTF8.self).replacingOccurrences(of: "\"", with: "\"\"")
                try events.row("\(t.number),\(r.elapsed),interruption,\"\(reason)\"")
            }
            if r.kind == .event { try events.row("\(t.number),\(r.elapsed),sensor_notification,\(r.data.base64EncodedString())") }
            if r.kind == .summary, let m = decoder.receive(Array(r.data)) {
                try summaries.row("\(m.boot),\(m.centre),\(field(m.value(3))),\(field(m.value(4))),\(m.flags)")
            }
            if r.kind == .levels, let m = MonitorLevel(Array(r.data)) {
                try levels.row("\(m.boot),\(m.centre),\(field(m.value(3))),\(field(m.value(4))),\(m.flags)")
            }
            guard let p else { return }
            if p.channel == 0 {
                if boundary || wave == nil || wave!.size >= 1_000_000_000 || waveSegment != t.number {
                    try wave?.finish(); number += 1; wave = try LabWave(dir, number: number, hz: p.sampleHz)
                    waveSegment = t.number
                }
                if let wave {
                    try blocks.row("\(t.number),\(p.boot),\(p.first),\(p.count),\(p.stride),\(p.time(0)),\(p.lastUs),\(p.period),\(p.flags),\(boundary),\(wave.name),\(wave.size/2)")
                    try wave.add(Data(r.data.dropFirst(24)))
                }
            } else {
                let b = Array(r.data)
                for i in 0..<p.count {
                    let k = 24+6*i
                    func axis(_ n: Int) -> Int16 { Int16(bitPattern: UInt16(b[n]) | UInt16(b[n+1]) << 8) }
                    try imu.row("\(t.number),\(p.boot),\(p.time(i)),\(p.first &+ UInt32(i)),\(axis(k)),\(axis(k+2)),\(axis(k+4)),\(p.flags)")
                }
            }
        }) { v in
            let f = v.frame
            try features.row("\(f.segment),\(f.time),\(v.second),\(field(f.sound?.rms)),\(field(f.vibration?.rms)),\(field(f.sound?.peakHz)),\(field(f.vibration?.peakHz)),\(field(f.sharedHz))")
        }
        try wave?.finish()
        for csv in [imu,blocks,features,events,levels,summaries] { try csv.flush() }
        try """
        MechMote Experimental Lab · export v1
        raw/packets.mml contains received measurements in arrival order. Losslessly packed PCM is expanded
        to PCM16 with the packet's original native index, flags, time anchor and sample period. Each record uses little endian:
        4D 4C, kind (1 raw, 2 interruption UTF-8, 3 summary fragment, 4 levels, 5 event notification), version 1,
        uint16 payload length, uint64 elapsed monotonic phone microseconds, payload, uint32 IEEE CRC32 over header + payload.
        Raw BLE header: version 1, channel 1 PCM / 2 XYZ, flags (1 boundary, 2 clipping), native stride,
        uint32 boot, uint32 first native index, uint64 last-sample MCU µs, uint32 period in Q16 µs per transmitted sample.
        Original signed little-endian PCM / XYZ follow. PCM full scale divisor 32768. For the supported ±4 g profile
        XYZ counts × 0.000122 × 9.80665 gives m/s². MCU times are local to each boot. Session seconds anchor
        each segment to phone receipt time with unknown transport latency. Do not infer cross-boot phase.
        WAV parts keep original samples and a rounded rate. Use audio-blocks.csv for exact timing, flags and gaps.
        No silence is inserted. UTF-8 CSV uses decimal point; empty fields mean unavailable. FFT uses 250 ms Hann
        windows every 100 ms. RMS is DC-removed, sound is relative FS, vibration is the 3-axis total in m/s².
        Segment keys in features.csv combine session segment in the upper 32 bits and DSP segment in the lower bits.
        Sensor windows and levels use their original window definitions. Raw microphone data can contain speech.
        """.write(to: dir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
    }

    static func zip(_ session: LabSession, directory: URL) throws -> URL {
        let fm = FileManager.default, temp = fm.temporaryDirectory
        let staging = temp.appendingPathComponent("mechmote-stage-" + UUID().uuidString)
        let dir = staging.appendingPathComponent("session-" + session.id.uuidString)
        defer { try? fm.removeItem(at: staging) }
        try prepare(session, directory: directory, to: dir)
        try Task.checkCancellation()
        let output = temp.appendingPathComponent("mechmote-" + UUID().uuidString + ".zip")
        var coordinatorError: NSError?, copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordinatorError) {
            do { try fm.copyItem(at: $0, to: output) } catch { copyError = error }
        }
        if let error = copyError ?? coordinatorError { try? fm.removeItem(at: output); throw error }
        if Task.isCancelled { try? fm.removeItem(at: output); throw CancellationError() }
        return output
    }
}
