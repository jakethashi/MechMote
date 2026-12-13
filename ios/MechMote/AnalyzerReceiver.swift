import Foundation
import os

// Explicit opt-in for a USB-attached development console. Only timing and counters leave the app.
enum StreamTrace {
    static let enabled = ProcessInfo.processInfo.arguments.contains("--mm-watch-stream")
    static let checkSamples = ProcessInfo.processInfo.arguments.contains("--mm-check-samples")
    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        let line = "MMWATCH \(Date().timeIntervalSince1970) \(message())\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

struct AnalyzerReception {
    let bytesPerSecond: Double
    let gapEvents: Int
    let invalidPackets: Int
    let phoneDrops: Int
    let samples: [Int]
    let sampleRates: [Double]
    let completeSpectraPerSecond: Double
    let missingNativeSamples: [Int]
    let clippedPackets: [Int]
    let packetCount: Int
}

/// Core Bluetooth delivers on the main queue. Keep sensor processing serial and bounded
/// even if a large batch of notifications arrives during an animation or a scene change.
final class AnalyzerReceiver {
    private let queue = DispatchQueue(label: "mechmote.analyzer", qos: .userInitiated)
    // A burst can carry several seconds of raw audio and IMU. Cap queued payloads
    // at 2048 ATT values (about one MiB even at the largest supported payload).
    private let slots = DispatchSemaphore(value: 2048)
    // Retiring a stream invalidates its queued work before it can publish into a new stream.
    private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let engine = RealtimeAnalyzer()
    private var bytes = 0
    private var completeSpectra = 0
    private var packets = 0
    private var intervalStart = 0.0
    private var auditSeconds: [UInt64?] = [nil, nil]
    private var phoneDrops = 0  // touched only on the Core Bluetooth (main) queue

    // The BLE/main queue owns this tail. The recorder writes the entire session independently.
    private var deferred: ArraySlice<(arrival: Double, packet: Data)> = []
    private var trimmed = false

    func deferUntilForeground(_ packet: Data, at arrival: Double) {
        let cutoff = arrival - SpectrumBuffer.retention - Double(RealtimeAnalyzer.patience)/1e6 - 1
        while let first = deferred.first, first.arrival < cutoff || deferred.count >= 8192 {
            deferred.removeFirst()
            trimmed = true
        }
        // ArraySlice retains the discarded prefix until its storage is replaced.
        if deferred.startIndex >= 1024 { deferred = ArraySlice(Array(deferred)) }
        deferred.append((arrival, packet))
    }

    func restore(boot: UInt32, deliver: @escaping ([AnalyzerSnapshot]) -> Void) {
        guard !deferred.isEmpty else { return }
        let packets = deferred, startFresh = trimmed, epoch = generation.withLock { $0 }
        deferred = []; trimmed = false
        queue.async {
            guard self.generation.withLock({ $0 == epoch }) else { return }
            if startFresh { self.engine.reset() }
            var frames = [AnalyzerSnapshot]()
            for (_, packet) in packets {
                guard self.generation.withLock({ $0 == epoch }) else { return }
                let b = Array(packet)
                if b.count >= 24, Wire.unsigned(b,4,4) == UInt64(boot) {
                    frames.append(contentsOf: self.engine.ingest(b))
                    if frames.count >= 2 * SpectrumBuffer.capacity {
                        frames.removeFirst(frames.count - SpectrumBuffer.capacity)
                    }
                }
            }
            // Foreground throughput measures new radio traffic only.
            self.intervalStart = 0; self.bytes = 0; self.completeSpectra = 0
            let tail = Array(frames.suffix(SpectrumBuffer.capacity))
            DispatchQueue.main.async { deliver(tail) }
        }
    }

    func reset() {
        deferred = []; trimmed = false
        generation.withLock { $0 &+= 1 }
        phoneDrops = 0
        queue.async {
            self.engine.reset()
            self.bytes = 0
            self.packets = 0
            self.completeSpectra = 0
            self.intervalStart = 0
            self.auditSeconds = [nil, nil]
        }
    }

    func receive(_ data: Data, wireBytes: Int, boot: UInt32, audit: Bool,
                 deliver: @escaping ([AnalyzerSnapshot], AnalyzerReception?) -> Void) {
        guard slots.wait(timeout: .now()) == .success else {
            phoneDrops += 1
            return
        }
        let epoch = generation.withLock { $0 }
        let dropped = phoneDrops
        let arrival = ProcessInfo.processInfo.systemUptime
        queue.async {
            defer { self.slots.signal() }
            guard self.generation.withLock({ $0 == epoch }) else { return }
            let b = [UInt8](data)
            guard b.count >= 24, Wire.unsigned(b,4,4) == UInt64(boot) else { return }
            if self.intervalStart == 0 { self.intervalStart = arrival }
            self.bytes += wireBytes
            self.packets += 1
            let snapshots = self.engine.ingest(b)
            self.completeSpectra += snapshots.filter { $0.sound != nil && $0.vibration != nil }.count
            if audit { self.audit(b) }
            var report: AnalyzerReception?
            let elapsed = arrival - self.intervalStart
            if elapsed >= 1 {
                report = AnalyzerReception(
                    bytesPerSecond: Double(self.bytes) / elapsed,
                    gapEvents: self.engine.gapEvents.reduce(0,+),
                    invalidPackets: self.engine.invalidPackets, phoneDrops: dropped,
                    samples: self.engine.receivedSamples, sampleRates: self.engine.latestRateHz,
                    completeSpectraPerSecond: Double(self.completeSpectra) / elapsed,
                    missingNativeSamples: self.engine.missingNativeSamples, clippedPackets: self.engine.clippedPackets,
                    packetCount: self.packets)
                self.bytes = 0; self.intervalStart = arrival; self.completeSpectra = 0
            }
            if !snapshots.isEmpty || report != nil {
                let metrics = report
                DispatchQueue.main.async { deliver(snapshots, metrics) }
            }
        }
    }

    private func audit(_ b: [UInt8]) {
        guard b[0] == 1, (1...2).contains(Int(b[1])) else { return }
        let ch = Int(b[1])-1
        let anchor = Wire.unsigned(b,12,8), second = anchor/1_000_000
        guard auditSeconds[ch] != second else { return }
        auditSeconds[ch] = second
        // Sparse payload checksums enable a USB comparison without recording microphone audio on iPhone.
        var hash: UInt32 = 2166136261
        for byte in b.dropFirst(24) { hash = (hash ^ UInt32(byte)) &* 16777619 }
        let bytes = b.count-24
        let line = "MMPACKET boot=\(Wire.unsigned(b,4,4)) channel=\(b[1]) stride=\(b[3]) first=\(Wire.unsigned(b,8,4)) lastUs=\(anchor) bytes=\(bytes) hash=\(hash)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}
