import Foundation

enum PlotChannel: String, CaseIterable {
  case sound = "Sound", vibration = "Vibration"

  var unit: String { self == .sound ? "dBFS" : "mm/s²" }
  private static let soundPlotFloor = -100.0

  /// Input is linear full scale for sound and m/s² for vibration throughout acquisition and storage.
  private func displayLevel(_ raw: Double) -> Double {
    self == .sound ? (raw == 0 ? -.infinity : 20 * log10(raw)) : raw * 1000
  }

  func levelText(_ raw: Double?, fixedDecimal: Bool = false) -> String {
    guard let raw, raw.isFinite, raw >= 0 else { return "—" }
    let level = displayLevel(raw)
    if level == -.infinity { return "−∞" }
    let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength((fixedDecimal ? 1 : 0)...1))
    if self == .vibration && level > 0 && level < 0.05 { return "<" + 0.1.formatted(format) }
    return level.formatted(format)
  }

  func plotValue(_ raw: Double) -> Double {
    let level = displayLevel(raw)
    return self == .sound ? max(Self.soundPlotFloor, level) : level
  }

  func plotRange(rawMaximum: Double) -> ClosedRange<Double> {
    if self == .sound { return Self.soundPlotFloor...0 }
    let needed = max(1, displayLevel(rawMaximum) * 1.02)
    let magnitude = pow(10.0, log10(needed).rounded(.down))
    let step = [1.0, 2, 5, 10].first { $0 * magnitude >= needed } ?? 10
    return 0...(step * magnitude)
  }

  func tickText(_ level: Double) -> String {
    let label = level.formatted(.number.precision(.fractionLength(0...1)))
    return self == .sound && level == Self.soundPlotFloor ? "≤" + label : label
  }
}

enum Wire {
  static func unsigned(_ data: [UInt8], _ offset: Int, _ width: Int) -> UInt64 {
    (0..<width).reduce(0) { $0 | UInt64(data[offset + $1]) << (8 * $1) }
  }
}

enum SensorPower: Equatable {
  case unknown, usb, battery(millivolts: Int)
  case charging(millivolts: Int), usbWithBattery(millivolts: Int)

  init(packet: Data) {
    let b = [UInt8](packet)
    guard b.count == 4, b[0] == 1 else { self = .unknown; return }
    let mv = Int(Wire.unsigned(b, 2, 2))
    switch b[1] {
    case 2 where mv == 0: self = .usb
    case 1 where (2500...4300).contains(mv): self = .battery(millivolts: mv)
    case 3 where (2500...4300).contains(mv): self = .charging(millivolts: mv)
    case 4 where (2500...4300).contains(mv): self = .usbWithBattery(millivolts: mv)
    default: self = .unknown
    }
  }

  var millivolts: Int? {
    switch self {
    case let .battery(mv), let .charging(mv), let .usbWithBattery(mv): return mv
    case .unknown, .usb: return nil
    }
  }

  var indicatesCharging: Bool {
    if case .charging = self { return true }
    return false
  }
}

struct SensorBatteryReading: Equatable {
  var source: SensorPower = .unknown
  var percent: Int?
}

struct SensorBatteryEstimator {
  private var voltages: [Int] = []
  private var lastSample: TimeInterval?
  private var displayed: Int?

  mutating func receive(_ power: SensorPower, at time: TimeInterval) -> SensorBatteryReading {
    guard let mv = power.millivolts else {
      self = Self()
      return SensorBatteryReading(source: power)
    }

    if let lastSample, time - lastSample >= 60 || time < lastSample { self = Self() }
    // A forced BLE read can return the same cached five-second ADC sample.
    if let lastSample, time - lastSample < 5 {
      return SensorBatteryReading(source: power, percent: displayed)
    }
    lastSample = time
    voltages.append(mv)
    if voltages.count > 5 { voltages.removeFirst() }

    if displayed == nil {
      displayed = roundedLevel(estimatedPercent(at: Double(mv)))
    } else if voltages.count == 5, let previous = displayed {
      // Drop the lowest and highest samples before applying the voltage curve.
      let middle = voltages.sorted().dropFirst().dropLast()
      let estimate = estimatedPercent(at: Double(middle.reduce(0, +)) / 3)
      // The midpoint between adjacent display steps is 2.5 percentage points.
      if abs(estimate - Double(previous)) >= 4 { displayed = roundedLevel(estimate) }
    }
    return SensorBatteryReading(source: power, percent: displayed)
  }

  private func roundedLevel(_ percent: Double) -> Int { 5 * Int((percent / 5).rounded()) }

  /// Approximate single-cell LiPo discharge curve.
  private func estimatedPercent(at mv: Double) -> Double {
    let curve = [(3300, 0), (3550, 5), (3700, 20), (3800, 50),
                 (3900, 75), (4050, 90), (4200, 100)]
    if mv <= Double(curve[0].0) { return 0 }
    for (lower, upper) in zip(curve, curve.dropFirst()) where mv <= Double(upper.0) {
      let fraction = (mv - Double(lower.0)) / Double(upper.0 - lower.0)
      return Double(lower.1) + fraction * Double(upper.1 - lower.1)
    }
    return 100
  }
}

struct DeviceInfo {
  let supportsAnalyzer, supportsMonitorLevels, supportsStatistics: Bool
  let managesAudioQueue, supportsPackedPCM, supportsSecurePower: Bool
  let identity: UInt64, version: String, audioHz: Int, imuHz: Int, range: Int, gain: Int
  init?(_ b: [UInt8]) {
    guard b.count == 20, b[0] == 2 else { return nil }
    version = "\(b[1]).\(b[2]).\(b[3])"
    supportsAnalyzer = b[19] & 1 != 0
    supportsMonitorLevels = b[19] & 2 != 0
    supportsStatistics = b[19] & 4 != 0
    managesAudioQueue = b[19] & 8 != 0
    supportsPackedPCM = b[19] & 16 != 0
    supportsSecurePower = b[19] & 32 != 0
    identity = Wire.unsigned(b, 4, 8)
    audioHz = Int(Wire.unsigned(b, 12, 2))
    imuHz = Int(Wire.unsigned(b, 14, 2))
    range = Int(b[16])
    gain = Int(b[17])
  }
}

struct SensorStatus {
  let mask: UInt8, boot: UInt32, uptime: UInt32
  let micGaps, imuGaps, fifo, invalid, txLoss: Int
  init?(_ b: [UInt8]) {
    guard b.count == 20, b[0] == 2 else { return nil }
    mask = b[1]
    boot = UInt32(Wire.unsigned(b, 2, 4))
    uptime = UInt32(Wire.unsigned(b, 6, 4))
    micGaps = Int(Wire.unsigned(b, 10, 2))
    imuGaps = Int(Wire.unsigned(b, 12, 2))
    fifo = Int(Wire.unsigned(b, 14, 2))
    invalid = Int(Wire.unsigned(b, 16, 2))
    txLoss = Int(Wire.unsigned(b, 18, 2))
  }
}

struct SensorCounters {
  let micClip, imuClip, micDrops, busErrors, usbDrops: UInt64
  init?(_ b: [UInt8]) {
    guard b.count == 20, b[0] == 2, b[1] == 1 else { return nil }
    micClip = Wire.unsigned(b, 2, 4)
    imuClip = Wire.unsigned(b, 6, 4)
    micDrops = Wire.unsigned(b, 10, 4)
    busErrors = Wire.unsigned(b, 14, 4)
    usbDrops = Wire.unsigned(b, 18, 2)
  }
}

struct Measurement: Identifiable {
  let boot, seq: UInt32
  let start: UInt64, micCount, imuCount, flags: Int
  let values: [Double]
  let segment: UInt64
  var id: UInt64 { UInt64(boot) << 32 | UInt64(seq) }
  var centre: Double { Double(start) / 1e6 + 0.5 }
  func value(_ i: Int) -> Double? {
    let mask = (i == 4 || i == 5) ? 21 : 42
    return flags & mask == 0 ? values[i] : nil
  }
}

struct LiveDecoder {
  private var bytes: [UInt8] = []
  private var currentBoot: UInt32?, currentSeq: UInt32?
  private var last: (boot: UInt32, seq: UInt32)?
  private var segment: UInt64 = 0
  private(set) var missing: UInt64 = 0
  private(set) var interrupted = 0
  mutating func disconnect() {
    if !bytes.isEmpty { interrupted += 1 }
    currentBoot = nil
    currentSeq = nil
    bytes = []
    segment += 1
  }
  mutating func receive(_ b: [UInt8]) -> Measurement? {
    guard b.count >= 10, b[0] == 2 else { return nil }
    let part = Int(b[1])
    let boot = UInt32(Wire.unsigned(b, 6, 4))
    let seq = UInt32(Wire.unsigned(b, 2, 4))
    let payload: [UInt8]
    if part == 0x80 {
      guard b.count == 74 else { return nil }
      if !bytes.isEmpty { interrupted += 1 }
      payload = Array(b.dropFirst(10))
    } else {
      guard part <= 6, b.count == (part == 6 ? 14 : 20) else { return nil }
      if part == 0 {
        if !bytes.isEmpty { interrupted += 1 }
        bytes = []
        currentBoot = boot
        currentSeq = seq
      }
      guard boot == currentBoot, seq == currentSeq, part * 10 == bytes.count else { return nil }
      bytes.append(contentsOf: b.dropFirst(10))
      guard bytes.count == 64 else { return nil }
      payload = bytes
    }
    bytes = []
    currentSeq = nil
    currentBoot = nil
    let start = Wire.unsigned(payload, 0, 8)
    guard UInt32(truncatingIfNeeded: start / 1_000_000 + 1) == seq, start % 1_000_000 == 0 else {
      return nil
    }
    let values = (0..<7).map {
      Double(Float(bitPattern: UInt32(Wire.unsigned(payload, 36 + 4 * $0, 4))))
    }
    guard values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
    if let last {
      if boot != last.boot {
        segment += 1
      } else {
        let delta = seq &- last.seq
        guard delta > 0, delta < 0x8000_0000 else { return nil }
        if delta > 1 {
          missing += UInt64(delta - 1)
          segment += 1
        }
      }
    }
    last = (boot, seq)
    let flags = Int(Wire.unsigned(payload, 16, 4))
    if flags != 0 { segment += 1 }
    let result = Measurement(
      boot: boot, seq: seq, start: start,
      micCount: Int(Wire.unsigned(payload, 8, 4)), imuCount: Int(Wire.unsigned(payload, 12, 4)),
      flags: flags, values: values, segment: segment)
    if flags != 0 { segment += 1 }
    return result
  }
}

/// 40 ms on-device RMS. Axis values are transmitted in mm/s², sound in full scale.
struct MonitorLevel {
  let boot, tick: UInt32
  let flags: UInt8
  let x, y, z, total, sound: Double
  var centre: Double { (Double(tick) + 0.5) * 0.04 }

  init?(_ bytes: [UInt8]) {
    guard bytes.count == 20, bytes[0] == 1, bytes[1] & 0xC0 == 0 else { return nil }
    boot = UInt32(Wire.unsigned(bytes, 2, 4))
    tick = UInt32(Wire.unsigned(bytes, 6, 4))
    flags = bytes[1]
    x = Double(Wire.unsigned(bytes, 10, 2)) / 1000
    y = Double(Wire.unsigned(bytes, 12, 2)) / 1000
    z = Double(Wire.unsigned(bytes, 14, 2)) / 1000
    total = sqrt(x*x + y*y + z*z)
    sound = Double(Float(bitPattern: UInt32(Wire.unsigned(bytes, 16, 4))))
    guard sound.isFinite, (0...1).contains(sound) else { return nil }
  }
  func value(_ axis: Int) -> Double? {
    guard flags & (axis == 4 ? 21 : 42) == 0 else { return nil }
    switch axis {
    case 0: return x
    case 1: return y
    case 2: return z
    case 3: return total
    default: return sound
    }
  }
}

// Snapshot of one sensor-owned period. Re-reading it replaces the previous snapshot.
struct SensorStatistics: Codable {
  struct Channel: Codable {
    let count: UInt32
    let rms, highest: Double
  }
  let boot, period, seconds: UInt32
  let persistent: Bool
  let sound, vibration: Channel
  let receivedAt: Date

  init?(_ bytes: [UInt8], receivedAt: Date = Date()) {
    guard bytes.count == 40, bytes[0] == 1, bytes[1] <= 1 else { return nil }
    func u32(_ i: Int) -> UInt32 { UInt32(Wire.unsigned(bytes, i, 4)) }
    func channel(_ i: Int, limit: UInt32) -> Channel? {
      let count = u32(i), rms = Double(Float(bitPattern: u32(i+4))), max = Double(Float(bitPattern: u32(i+8)))
      guard count <= limit, rms.isFinite, max.isFinite, rms >= 0, max >= 0,
            rms <= max + max * 1e-6, count != 0 || max == 0 else { return nil }
      return Channel(count: count, rms: rms, highest: max)
    }
    boot = u32(4); period = u32(8); seconds = u32(12)
    guard period != 0, let sound = channel(16, limit: seconds), let vibration = channel(28, limit: seconds) else { return nil }
    self.sound = sound; self.vibration = vibration
    persistent = bytes[1] == 1
    self.receivedAt = receivedAt
  }
}

struct StatisticsMemory: Codable {
  var current: SensorStatistics
  var previous: SensorStatistics?

  mutating func update(_ snapshot: SensorStatistics) {
    if current.period != snapshot.period { previous = current }
    current = snapshot
  }
}

/// Each entry is one delivered RMS window, in linear FS and total dynamic m/s².
struct LevelWindow {
  let time: Double
  let segment: UInt64
  let sound, vibration: Double?
}

struct LevelChange {
  let soundDB: Double?, vibrationMM: Double?
  init(_ windows: [LevelWindow], perSecond: Int) {
    let count = perSecond * 10
    let recent = windows.suffix(count)
    guard perSecond > 0, recent.count == count,
          zip(recent, recent.dropFirst()).allSatisfy({ a, b in
            a.segment == b.segment && abs((b.time - a.time) * Double(perSecond) - 1) < 0.1
          }) else { soundDB = nil; vibrationMM = nil; return }
    func pooled(_ half: ArraySlice<LevelWindow>, _ key: KeyPath<LevelWindow, Double?>) -> Double? {
      var power = 0.0
      for window in half {
        guard let level = window[keyPath: key], level.isFinite, level >= 0 else { return nil }
        power += level * level
      }
      return sqrt(power / Double(half.count))
    }
    let before = recent.prefix(count / 2), after = recent.suffix(count / 2)
    if let a = pooled(before, \.sound), let b = pooled(after, \.sound), a > 0, b > 0 {
      soundDB = 20 * log10(b / a)
    } else { soundDB = nil }
    if let a = pooled(before, \.vibration), let b = pooled(after, \.vibration) {
      vibrationMM = (b-a)*1000
    } else { vibrationMM = nil }
  }
}
