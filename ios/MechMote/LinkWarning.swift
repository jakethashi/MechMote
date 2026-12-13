import Foundation
#if os(iOS)
import CoreMotion
#endif

/// Protect the next samples when the phone sees missing native indices. The board normally
/// chooses its own bandwidth. Explicit user profiles bypass this temporary limit.
struct StreamBandwidth {
    private(set) var policy = 0
    private var previousLoss: Double?
    private var changed: Double?

    mutating func update(missingPCM: Int, missingXYZ: Int, audioHz: Double, at now: Double) {
        guard audioHz > 0 else { return }
        let lost = missingPCM > 0 || missingXYZ > 0
        let repeated = previousLoss.map { now - $0 <= 8 } ?? false
        if lost { previousLoss = now }
        guard changed.map({ now - $0 >= 6 }) ?? true else { return }
        if lost && (repeated || missingPCM >= 3200 || missingXYZ >= 84) {
            let actualStride = [1, 2, 4, 8].min { abs(16_000 / Double($0) - audioHz) < abs(16_000 / Double($1) - audioHz) }!
            let next = min(8, max(policy, actualStride) * 2)
            if next != policy && actualStride < 8 { policy = next; changed = now }
        } else if policy > 0, !lost, now - max(previousLoss ?? now, changed ?? now) >= 60 {
            policy = policy > 2 ? policy / 2 : 0
            changed = now
        }
    }
}

/// RSSI values are connected reads. Expire old samples and require two weak reads.
struct RadioStrength {
    private var weakReads = 0
    private var previous: Double?
    private var smoothed = -60.0
    mutating func record(_ dbm: Int, at now: Double) {
        guard (-120...0).contains(dbm) else { return }
        if let previous, now - previous <= 5 {
            smoothed += 0.55 * (Double(dbm) - smoothed)
        } else { smoothed = Double(dbm); weakReads = 0 }
        weakReads = smoothed <= -75 ? min(weakReads + 1, 3) : 0
        previous = now
    }
    func weakness(at now: Double) -> Double {
        guard let previous, (0...5).contains(now - previous), weakReads >= 2 else { return 0 }
        return min(1, max(0.1, (-73 - smoothed) / 17))
    }
}

/// Keep two independent observations; several missing packets in one BLE burst count once.
struct RecentDeliveryLoss {
    private var previous: Double?, latest: Double?
    mutating func record(at now: Double) {
        if let latest, now - latest < 0.6 { return }
        previous = latest
        latest = now
    }
    func count(at now: Double) -> Int {
        [previous, latest].compactMap { $0 }.filter { now - $0 <= 4 }.count
    }
    func repeated(at now: Double) -> Bool {
        guard let latest, let previous else { return false }
        return now - latest <= 1.5 && now - previous <= 4
    }
}

struct LinkWarning {
    enum Reason: String {
        case delayed = "Sensor data delayed"
        case interrupted = "Sensor stream interrupted"
        case gaps = "Gaps in sensor data"
        case disconnected = "Sensor disconnected"
    }
    let reason: Reason
    let strength, seconds: Double

    static func spectrumReserve(_ frames: [AnalyzerSnapshot], from cursor: Double) -> Double {
        var through = cursor
        for frame in frames where frame.time > cursor + 1e-7 {
            guard frame.time - through <= SpectrogramTimeAxis.step + 0.002,
                  (frame.vibration ?? frame.shortVibration) != nil,
                  (frame.sound ?? frame.shortSound) != nil else { break }
            through = frame.time
        }
        return through - cursor
    }

    /// A small reserve is normal in Responsive. Start with evidence of a delivery problem
    /// on the displayed stream. RSSI and motion can then increase the visual emphasis.
    static func evaluate(clock: SpectrumPlayhead, at now: Double, radio: RadioStrength,
                         repeatedLoss: Bool, lastSample: Double?, disconnected: Bool,
                         moving: Bool, reserve: (Double) -> Double) -> Self? {
        guard disconnected || lastSample != nil else { return nil }
        let age = lastSample.map { max(0, now - $0) } ?? 0
        guard disconnected || age >= 1.2 || repeatedLoss else { return nil }
        let seconds = reserve(clock.position(at: now))
        let urgency = max(0, 1 - seconds / (0.7 * clock.targetReserve))
        let reason: Reason
        if disconnected { reason = .disconnected }
        else if age >= 1.8 && seconds < 0.05 { reason = .interrupted }
        else if age >= 1.2 { reason = .delayed }
        else if urgency > 0 { reason = .gaps }
        else { return nil }
        let weak = radio.weakness(at: now)
        let severity = 0.18 + 0.52 * urgency + (disconnected ? 0.2 : min(0.2, age * 0.06))
        return Self(reason: reason, strength: min(1, severity + weak * (moving ? 0.17 : 0.09)), seconds: seconds)
    }
}

#if os(iOS)
/// Detect a short cadence of footstep-like impulses without collecting location or storing motion.
final class PhoneMotion {
    private let manager = CMMotionManager()
    private var lastTimestamp = -1.0, lastPeak = -10.0, steps = 0
    private var released = true
    func start() {
        guard manager.isAccelerometerAvailable, !manager.isAccelerometerActive else { return }
        manager.accelerometerUpdateInterval = 0.05
        manager.startAccelerometerUpdates()
    }
    func stop() {
        manager.stopAccelerometerUpdates()
        lastTimestamp = -1; lastPeak = -10; steps = 0; released = true
    }
    func walking(at now: Double) -> Bool {
        guard let sample = manager.accelerometerData else { return false }
        if sample.timestamp != lastTimestamp {
            lastTimestamp = sample.timestamp
            let a = sample.acceleration
            let magnitude = sqrt(a.x*a.x + a.y*a.y + a.z*a.z)
            if magnitude < 1.04 { released = true }
            if released && magnitude > 1.13 && sample.timestamp - lastPeak >= 0.31 {
                steps = sample.timestamp - lastPeak <= 0.92 ? steps + 1 : 1
                lastPeak = sample.timestamp; released = false
            }
        }
        return steps >= 3 && now - lastPeak < 1.5
    }
}
#endif
