import Foundation

// Input is one 64-byte feature body exported from a USB frame.
@main
struct MeasurementCheck {
  static func checkBatteryEstimates() {
    func levels(_ millivolts: [Int]) -> [Int] {
      var estimator = SensorBatteryEstimator()
      return millivolts.enumerated().map { index, mv in
        let value = estimator.receive(.charging(millivolts: mv), at: Double(index * 10))
        precondition(value.source.indicatesCharging && value.source.millivolts == mv)
        return value.percent!
      }
    }

    // Alternate synthetic readings on either side of the 5% display thresholds.
    precondition(levels([3600, 3565, 3635, 3565, 3635, 3565, 3635]) == Array(repeating: 10, count: 7))
    let cycle = [3550, 3600, 3650, 3550]
    let noisy = levels(Array(repeating: cycle, count: 8).flatMap { $0 })
    precondition(noisy.first == 5 && noisy.last == 10 && zip(noisy, noisy.dropFirst()).allSatisfy { $0 <= $1 })
    precondition(levels([3800, 3800, 3800, 3800, 3800, 4200, 3800, 3800, 3800, 3800, 3800])
      .allSatisfy { $0 == 50 })
    let fullRange = levels([3800] + Array(repeating: 4200, count: 5) + Array(repeating: 3300, count: 5))
    precondition(fullRange[5] == 100 && fullRange.last == 0)
    var estimator = SensorBatteryEstimator()
    precondition(estimator.receive(.battery(millivolts: 3550), at: 0).percent == 5)
    for instant in [0.1, 0.2, 0.3, 0.4, 0.5] {
      let reading = estimator.receive(.charging(millivolts: 3650), at: instant)
      precondition(reading.percent == 5 && reading.source.indicatesCharging)
    }
    for t in [10, 20, 30, 40] { _ = estimator.receive(.charging(millivolts: 3650), at: Double(t)) }
    precondition(estimator.receive(.usbWithBattery(millivolts: 3650), at: 41) ==
                 SensorBatteryReading(source: .usbWithBattery(millivolts: 3650), percent: 15))
    precondition(estimator.receive(.battery(millivolts: 3800), at: 120).percent == 50)
    precondition(estimator.receive(.usb, at: 121) == SensorBatteryReading(source: .usb))
    precondition(estimator.receive(.charging(millivolts: 3550), at: 122).percent == 5)
    precondition(estimator.receive(.unknown, at: 123) == SensorBatteryReading())
    precondition(estimator.receive(.battery(millivolts: 3900), at: 124).percent == 75)
  }

  static func main() throws {
    checkBatteryEstimates()
    for (source, charging) in [(UInt8(1), false), (3, true), (4, false)] {
      let reading = SensorPower(packet: Data([1, source, 0xd8, 0x0e]))
      precondition(reading.millivolts == 3800)
      precondition(reading.indicatesCharging == charging)
      precondition(SensorPower(packet: Data([1, source, 0, 0])) == .unknown)
    }
    let usbOnly = SensorPower(packet: Data([1, 2, 0, 0]))
    precondition(usbOnly == .usb && usbOnly.millivolts == nil && !usbOnly.indicatesCharging)
    precondition(SensorPower(packet: Data([2, 3, 0xd8, 0x0e])) == .unknown)
    let trend = (0..<10).map { i in
      LevelWindow(time: Double(i), segment: 0, sound: i < 5 ? 0.1 : 0.2, vibration: i < 5 ? 0.004 : 0.007)
    }
    let change = LevelChange(trend, perSecond: 1)
    precondition(abs((change.soundDB ?? 0)-6.020599913) < 1e-8 && abs((change.vibrationMM ?? 0)-3) < 1e-10)
    precondition(LevelChange(Array(trend.dropFirst()), perSecond: 1).vibrationMM == nil)
    var interruptedTrend = trend
    interruptedTrend[5] = LevelWindow(time: 5, segment: 1, sound: 0.2, vibration: 0.007)
    precondition(LevelChange(interruptedTrend, perSecond: 1).soundDB == nil)
    interruptedTrend[5] = LevelWindow(time: 5.3, segment: 0, sound: 0.2, vibration: 0.007)
    precondition(LevelChange(interruptedTrend, perSecond: 1).vibrationMM == nil)
    interruptedTrend[5] = LevelWindow(time: 5, segment: 0, sound: nil, vibration: 0.007)
    precondition(LevelChange(interruptedTrend, perSecond: 1).soundDB == nil && LevelChange(interruptedTrend, perSecond: 1).vibrationMM != nil)
    let pulsed = (0..<10).map { i in
      LevelWindow(time: Double(i), segment: 0, sound: i < 5 ? (i == 0 ? 1 : 0) : 0.5, vibration: 0)
    }
    let expectedDB = 20 * log10(0.5 / sqrt(0.2))
    precondition(abs((LevelChange(pulsed, perSecond: 1).soundDB ?? 0) - expectedDB) < 1e-8)
    let silent = trend.map { LevelWindow(time: $0.time, segment: 0, sound: 0, vibration: 0) }
    precondition(LevelChange(silent, perSecond: 1).soundDB == nil && LevelChange(silent, perSecond: 1).vibrationMM == 0)
    var manifest = [UInt8](repeating: 0, count: 20)
    manifest[0] = 2
    for (flags, queue, packed): (UInt8, Bool, Bool) in [(7, false, false), (15, true, false), (23, false, true), (31, true, true)] {
      manifest[19] = flags
      precondition(DeviceInfo(manifest)?.managesAudioQueue == queue && DeviceInfo(manifest)?.supportsPackedPCM == packed)
    }
    manifest[19] = 0
    precondition(DeviceInfo(manifest)?.supportsAnalyzer == false)
    manifest[19] = 1
    precondition(DeviceInfo(manifest)?.supportsAnalyzer == true)
    precondition(DeviceInfo(manifest)?.supportsMonitorLevels == false)
    manifest[19] = 3
    precondition(DeviceInfo(manifest)?.supportsMonitorLevels == true)
    var level = [UInt8](repeating: 0, count: 20)
    level[0] = 1; level[6] = 25; level[10] = 3; level[12] = 4
    precondition(MonitorLevel(level)?.value(3) == 0.005 && MonitorLevel(level)?.centre == 1.02)
    level[1] = 8
    precondition(MonitorLevel(level)?.value(3) == nil && MonitorLevel(level)?.value(4) == 0)
    level[19] = 0xff; level[18] = 0xff
    precondition(MonitorLevel(level) == nil && MonitorLevel(Array(level.dropLast())) == nil)
    let data = [UInt8](try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
    precondition(data.count == 64)
    let seq = UInt32(Wire.unsigned(data, 0, 8) / 1_000_000 + 1)
    func le<T: FixedWidthInteger>(_ x: T) -> [UInt8] {
      (0..<MemoryLayout<T>.size).map { UInt8(truncatingIfNeeded: x >> ($0 * 8)) }
    }
    var stats = [UInt8](repeating: 0, count: 40)
    stats[0] = 1; stats[1] = 1; stats[4] = 15; stats[8] = 10
    stats[12] = 12; stats[16] = 11; stats[28] = 12
    stats.replaceSubrange(32..<36, with: le(Float(0.5).bitPattern))
    stats.replaceSubrange(36..<40, with: le(Float(0.75).bitPattern))
    let snapshot = SensorStatistics(stats)!
    precondition(snapshot.vibration.rms == 0.5 && snapshot.sound.count == 11)
    var memory = StatisticsMemory(current: snapshot)
    memory.update(snapshot)
    precondition(memory.previous == nil && memory.current.seconds == 12)
    stats[4] += 1
    memory.update(SensorStatistics(stats)!)
    precondition(memory.previous == nil)
    stats[8] += 1
    memory.update(SensorStatistics(stats)!)
    let saved = try JSONDecoder().decode(StatisticsMemory.self, from: JSONEncoder().encode(memory))
    precondition(saved.previous?.period == 10 && saved.current.period == 11)
    stats[12] = 1
    precondition(SensorStatistics(stats) == nil && SensorStatistics(Array(stats.dropLast())) == nil)
    func parts(_ boot: UInt32, _ n: UInt32, flags: UInt32 = 0) -> [[UInt8]] {
      var body = data
      body.replaceSubrange(0..<8, with: le(UInt64(n - 1) * 1_000_000))
      body.replaceSubrange(16..<20, with: le(flags))
      return stride(from: 0, to: 64, by: 10).map { i in
        var b: [UInt8] = [2, UInt8(i / 10)]
        b += le(n)
        b += le(boot)
        b += body[i..<min(64, i + 10)]
        return b
      }
    }
    var d = LiveDecoder()
    let input = parts(17, seq)
    let first = input.compactMap { d.receive($0) }.first!
    precondition(first.seq == seq && first.micCount == Wire.unsigned(data, 8, 4))
    precondition(first.value(3) == Double(Float(bitPattern: UInt32(Wire.unsigned(data, 48, 4)))))
    precondition(input.compactMap { d.receive($0) }.isEmpty)
    let broken = parts(17, seq + 1)
    precondition(
      (Array(broken.prefix(2)) + Array(broken.suffix(3))).compactMap { d.receive($0) }.isEmpty)
    d.disconnect()
    let next = parts(17, seq + 2, flags: 4).compactMap { d.receive($0) }.first!
    precondition(d.missing == 1 && d.interrupted == 1 && next.segment != first.segment)
    precondition(next.value(4) == nil && next.value(3) != nil)
    let reboot = parts(18, 1).compactMap { d.receive($0) }.first!
    precondition(reboot.boot == 18 && reboot.segment != next.segment)
    var packed = Array(parts(19, 1)[0].prefix(10))
    packed[1] = 0x80
    packed += parts(19, 1).flatMap { Array($0.dropFirst(10)) }
    precondition(d.receive(Array(packed.dropLast())) == nil)
    let whole = d.receive(packed)!
    precondition(whole.boot == 19 && whole.value(4) == first.value(4))
    print(
      "74-byte packet, real USB body, BLE fragments, duplicate, missing fragment, sequence gap, quality and reboot passed"
    )
  }
}
