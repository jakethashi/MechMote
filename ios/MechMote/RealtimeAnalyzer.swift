import Accelerate
import Combine
import Foundation

/// A one-sided line spectrum. Each ordinate is equivalent sinusoidal RMS in dB relative to
/// 1 FS or 1 m/s². The time-domain RMS is computed independently after removing DC.
struct AnalyzerSpectrum: Sendable {
  let levelsDB: [Float]
  let binHz: Double
  let sampleHz: Double
  let windowSeconds: Double
  let peakHz: Double?
  let rms: Double
  // A display-only FFT can end before the end of its 100 ms column at a transfer-rate change.
  var endOffsetSeconds: Double = 0
}

struct AnalyzerSnapshot: Sendable {
  /// End of the shared, half-open analysis interval, in MCU seconds.
  var time: Double
  let sound: AnalyzerSpectrum?
  let vibration: AnalyzerSpectrum?
  let sharedHz: Double?
  var segment: UInt64
  // Display-only spectra of a complete 100 ms interval when the 250 ms window crossed a break.
  var shortSound: AnalyzerSpectrum?
  var shortVibration: AnalyzerSpectrum?
  var hasSpectrum: Bool { sound != nil || vibration != nil || shortSound != nil || shortVibration != nil }
}

/// FFT windows arrive every 100 ms. Replay uses elapsed recording time, live uses sensor time.
struct SpectrogramTimeAxis: Equatable {
  let end: Double
  let columns: Int
  let playbackPosition: Double?
  var livePosition: Double? = nil
  var firstLiveWindow: Double? = nil
  var inspectionEnd: Double? = nil
  var cursor: Double { playbackPosition ?? livePosition ?? end }
  var span: Double { Double(columns) * Self.step }
  var filling: Bool { firstLiveWindow != nil && cursor < end - 1e-8 }
  func viewport(at position: Double) -> (start: Double, revealed: Double) {
    let left = max(end, position) - span
    // Give the first completed FFT one native column immediately.
    let right = max(inspectionEnd ?? position, firstLiveWindow.map { $0 + Self.step } ?? position)
    return (left, min(span, max(0, right - left)))
  }
  static let step = 0.1
  var start: Double { end - Double(columns) * Self.step }

  static func live(ending time: Double, since first: Double? = nil) -> Self {
    let end = max(time, first.map { $0 + SpectrumBuffer.seconds } ?? time)
    return Self(end: end, columns: Int((SpectrumBuffer.seconds / step).rounded()),
                playbackPosition: nil, livePosition: time, firstLiveWindow: first)
  }

  static func replay(position: Double, duration: Double) -> Self {
    let position = max(0, min(position, duration))
    let columns = max(1, Int(ceil(min(duration, SpectrumBuffer.seconds) / step - 1e-8)))
    // Rounding the moving edge up to a future tick leaves the newest column empty
    // whenever playback and the sensor's 100 ms grid have different phases.
    return Self(end: max(Double(columns) * step, position), columns: columns, playbackPosition: position)
  }

  func column(at time: Double) -> Int? {
    if let playbackPosition {
      guard time >= start - 1e-8, time <= (inspectionEnd ?? playbackPosition) else { return nil }
      // Each column represents the interval ending at this tick, including its endpoint.
      // At the recording origin a frame at exactly zero belongs to the first column.
      let bin = Int(ceil((time - start) / Self.step - 1e-8)) - 1
      if bin < 0 && start > 1e-8 { return nil }
      return min(columns - 1, max(0, bin))
    }
    if firstLiveWindow != nil {
      guard time >= start - 1e-8, time <= cursor + 1e-8 else { return nil }
      return min(columns - 1, max(0, Int(floor((time - start) / Self.step + 1e-8))))
    }
    let bin = columns - 1 - Int(((end - time) / Self.step).rounded())
    return (0..<columns).contains(bin) ? bin : nil
  }
}

enum LivePlaybackStyle: String {
  case responsive, buffered
  var minimum: Double { self == .responsive ? 0.18 : SpectrumPlayhead.minimumReserve }
  var initial: Double { self == .responsive ? minimum : SpectrumPlayhead.initialReserve }
  var priming: Double { self == .responsive ? 0.10 : 0.30 }
}

/// Observe scheduling deadlines only while a live view is visible. Hysteresis prevents
/// repeated resolution switches when one interaction briefly occupies the main thread.
struct LiveDisplayBudget {
  private(set) var reduced = false
  private var last: Double?, start: Double?, late = 0, healthySince: Double?
  mutating func observe(at now: Double, constrained: Bool) {
    if let last, now - last > 0.078 { late += 1 }
    last = now
    if start == nil { start = now }
    if constrained { reduced = true; healthySince = nil }
    guard let start, now - start >= 1 else { return }
    if constrained || late >= 3 { reduced = true; healthySince = nil }
    else if late == 0 {
      if healthySince == nil { healthySince = now }
      if let healthySince, now - healthySince >= 5 { reduced = false }
    } else { healthySince = nil }
    self.start = now; late = 0
  }
}

/// Live playback learns how much measured history to keep from actual delivery intervals.
/// Recorded playback uses the same position calculation at a fixed 1× rate.
struct SpectrumPlayhead: Equatable {
  static let initialReserve = 5.0, minimumReserve = 1.5, maximumReserve = 10.0
  // Leave room for an arriving batch while the cursor is gradually catching up.
  static let historyAhead = maximumReserve + 2
  static var now: Double { ProcessInfo.processInfo.systemUptime }
  var origin: Double, started: Double, limit: Double
  private(set) var targetReserve = initialReserve
  private var rate = 1.0, lastArrival = 0.0, holdUntil = 0.0
  private var startupDeadline: Double?
  private var style = LivePlaybackStyle.buffered

  init(origin: Double, started: Double, limit: Double) {
    self.origin = origin; self.started = started; self.limit = limit
  }

  func position(at now: Double) -> Double { min(limit, origin + max(0, now - started) * rate) }

  func limited(to end: Double) -> Self {
    var copy = self
    copy.limit = min(end, limit)
    return copy
  }

  static func live(first: Double, at now: Double, style: LivePlaybackStyle = .buffered) -> Self {
    var clock = Self(origin: first, started: now + style.priming, limit: first)
    clock.style = style
    clock.targetReserve = style.initial
    clock.startupDeadline = clock.started
    clock.lastArrival = now
    clock.holdUntil = now + 8
    return clock
  }

  static func resumed(through latest: Double, earliest: Double, at now: Double, style: LivePlaybackStyle) -> Self {
    var clock = Self.live(first: max(earliest, latest - style.initial), at: now, style: style)
    clock.limit = latest
    clock.started = now
    clock.startupDeadline = nil
    return clock
  }

  mutating func receive(through time: Double, at now: Double, reserveFloor: Double = 0, style newStyle: LivePlaybackStyle? = nil) {
    guard time > limit else { return }
    let elapsed = max(0, now - lastArrival)
    if let newStyle, newStyle != style {
      style = newStyle; targetReserve = style.initial; holdUntil = now
    }
    let responsive = style == .responsive
    let needed = min(Self.maximumReserve, max(style.minimum, reserveFloor, elapsed * 1.2 + (responsive ? 0.03 : 0.3)))
    if needed > style.minimum && needed >= targetReserve - (responsive ? 0.03 : 0.15) {
      holdUntil = now + (responsive ? 2 : 8)
    }
    let quietTime = max(0, now - max(holdUntil, lastArrival))
    targetReserve = max(needed, targetReserve - (responsive ? 0.45 : 0.12) * quietTime)
    lastArrival = now

    let cursor = position(at: now)
    limit = time
    // Re-anchor at exactly what was visible before this arrival. Only an outage
    // beyond retained history can require skipping to a new visible interval.
    origin = max(cursor, time - Self.historyAhead)
    let ahead = time - origin
    started = now
    // Prime once at launch. After starvation move as soon as measured time is
    // available. The adaptive reserve grows by easing the rate, never by holding the graph.
    if let deadline = startupDeadline, now < deadline && ahead + 1e-8 < style.priming {
      started = deadline
      rate = 1
    } else {
      startupDeadline = nil
      let error = ahead - targetReserve
      rate = abs(error) < 0.08 ? 1 : min(responsive ? 1.5 : 1.15, max(0.85, 1 + (responsive ? 0.65 : 0.24) * error))
    }
  }
}

/// One bounded history serves the immediate recorder/diagnostics and delayed live display.
final class SpectrumBuffer: ObservableObject {
  static let seconds = 12.0
  static let retention = seconds + SpectrumPlayhead.historyAhead + 0.5
  static let capacity = Int((retention / SpectrogramTimeAxis.step).rounded()) + 1
  let objectWillChange = ObservableObjectPublisher()
  private(set) var frames: [AnalyzerSnapshot] = []
  private(set) var current = false
  private(set) var draining = false
  private(set) var clock: SpectrumPlayhead?
  var live: AnalyzerSnapshot? { current ? frames.last : nil }

  func append(_ frame: AnalyzerSnapshot, at now: Double = SpectrumPlayhead.now, reserveFloor: Double = 0, style: LivePlaybackStyle = .buffered) {
    guard frames.last.map({ frame.time > $0.time }) ?? true else { return }
    objectWillChange.send()
    if clock != nil && (current || draining) { clock?.receive(through: frame.time, at: now, reserveFloor: reserveFloor, style: style) }
    else { clock = frame.hasSpectrum ? .live(first: frame.time, at: now, style: style) : nil }
    frames.removeAll { $0.time < frame.time - Self.retention - 1e-8 }
    if frames.count >= Self.capacity { frames.removeFirst() }
    frames.append(frame)
    current = true
    draining = false
  }

  func restore(_ tail: [AnalyzerSnapshot], at now: Double, style: LivePlaybackStyle) {
    guard let last = tail.last, last.time > (frames.last?.time ?? -.infinity) else { return }
    objectWillChange.send()
    let previous = frames.last?.time ?? -.infinity
    frames.append(contentsOf: tail.filter { $0.time > previous })
    frames.removeAll { $0.time < last.time - Self.retention - 1e-8 }
    if frames.count > Self.capacity { frames.removeFirst(frames.count - Self.capacity) }
    clock = .resumed(through: last.time, earliest: frames[0].time, at: now, style: style)
    current = true; draining = false
  }

  func pause(drain: Bool = false) {
    guard current || draining else { return }
    objectWillChange.send()
    draining = drain
    if !drain, let clock { self.clock = clock.limited(to: clock.position(at: SpectrumPlayhead.now)) }
    current = false
  }

  func clear() {
    objectWillChange.send()
    frames.removeAll(keepingCapacity: true)
    current = false
    clock = nil
    draining = false
  }
}

struct SignalPacket {
  // Canonical PCM16 is used by DSP, the recorder, replay and export. Compact
  // notifications are independent, including the first one after a lost packet.
  static func unpackPCM(_ data: Data) -> Data? {
    let b = [UInt8](data)
    guard b.count >= 28, b[0] == 2, b[1] == 1, b[2] & 0xFC == 0, b[3] == 1 else { return nil }
    let count = Int(b[24]), bits = Int(b[25])
    guard (1...240).contains(count), bits <= 15, b.count == 28 + (count * bits + 7) / 8 else { return nil }
    let minimum = Int(Int16(bitPattern: UInt16(b[26]) | UInt16(b[27]) << 8))
    var output = Array(repeating: UInt8(0), count: 24 + count * 2)
    output.replaceSubrange(0..<24, with: b.prefix(24))
    output[0] = 1
    let mask = (1 << bits) - 1
    var index = 28, buffered = 0, accumulator = 0
    for i in 0..<count {
      while buffered < bits {
        accumulator |= Int(b[index]) << buffered
        index += 1
        buffered += 8
      }
      let value = minimum + (accumulator & mask)
      guard value <= Int(Int16.max) else { return nil }
      output[24 + i * 2] = UInt8(truncatingIfNeeded: value)
      output[25 + i * 2] = UInt8(truncatingIfNeeded: value >> 8)
      accumulator >>= bits
      buffered -= bits
    }
    guard accumulator == 0 else { return nil }
    return Data(output)
  }

  let channel: Int
  let stride: Int
  let boot: UInt32
  let first: UInt32
  let count: Int
  let lastUs: UInt64
  let period: UInt64
  let flags: UInt8
  let sampleHz: Double

  init?(_ bytes: [UInt8]) {
    guard (26...514).contains(bytes.count), bytes[0] == 1, bytes[1] == 1 || bytes[1] == 2,
      bytes[2] & 0xFC == 0
    else { return nil }
    channel = Int(bytes[1]) - 1
    stride = Int(bytes[3])
    guard channel == 0 ? [1, 2, 4, 8].contains(stride) : stride == 1 else { return nil }
    let bytesPerSample = channel == 0 ? 2 : 6
    count = (bytes.count - 24) / bytesPerSample
    guard count > 0, (bytes.count - 24) % bytesPerSample == 0 else { return nil }
    boot = UInt32(Wire.unsigned(bytes, 4, 4))
    first = UInt32(Wire.unsigned(bytes, 8, 4))
    lastUs = Wire.unsigned(bytes, 12, 8)
    period = Wire.unsigned(bytes, 20, 4)
    flags = bytes[2]
    guard period > 0 else { return nil }
    sampleHz = 65_536_000_000 / Double(period)
    let nativeHz = sampleHz * Double(stride)
    guard (channel == 0 ? 14500...17500 : 370...465).contains(nativeHz),
      (UInt64(count - 1) * period + 32768) >> 16 <= lastUs
    else { return nil }
  }

  func time(_ i: Int) -> UInt64 { lastUs - ((UInt64(count - 1 - i) * period + 32768) >> 16) }
}

/// Retains recent runs until both channels have had time to finish their windows.
private final class ChannelRing {
  let axes: Int
  let capacity: Int
  let scale: Float
  private var times: [UInt64]
  private var runs: [UInt32]
  private var periods: [UInt32]
  private var run: UInt32 = 0
  private var values: [Float]
  private var start = 0
  private(set) var count = 0
  var expectedIndex: UInt32?
  var lastPacketUs: UInt64?
  var stride = 0

  init(axes: Int, capacity: Int, scale: Float) {
    self.axes = axes
    self.capacity = capacity
    self.scale = scale
    times = .init(repeating: 0, count: capacity)
    runs = .init(repeating: 0, count: capacity)
    periods = .init(repeating: 0, count: capacity)
    values = .init(repeating: 0, count: capacity * axes)
  }

  func discardSamples() {
    start = 0
    count = 0
  }
  func reset() {
    discardSamples()
    expectedIndex = nil
    lastPacketUs = nil
    stride = 0
  }

  func markBoundary() { run &+= 1 }

  func discardOverlappingTail(from time: UInt64) { count = lowerBound(time) }

  func append(_ packet: SignalPacket, _ bytes: [UInt8]) {
    for i in 0..<packet.count {
      let slot = (start + count) % capacity
      times[slot] = packet.time(i)
      runs[slot] = run
      periods[slot] = UInt32(packet.period)
      for axis in 0..<axes {
        let offset = 24 + 2 * (axes * i + axis)
        let raw = UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        values[slot * axes + axis] = Float(Int16(bitPattern: raw)) * scale
      }
      if count == capacity { start = (start + 1) % capacity } else { count += 1 }
    }
  }

  private func time(_ i: Int) -> UInt64 { times[(start + i) % capacity] }

  private func lowerBound(_ us: UInt64) -> Int {
    var lo = 0
    var hi = count
    while lo < hi {
      let mid = lo + (hi - lo) / 2
      if time(mid) < us { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }

  func window(endingAt end: UInt64, duration: UInt64) -> (axes: [[Float]], rate: Double)? {
    guard count > 1, end >= duration else { return nil }
    let begin = end - duration
    let lo = lowerBound(begin)
    let hi = lowerBound(end)
    guard hi - lo >= 32 else { return nil }
    let last = (start + hi - 1) % capacity
    guard runs[(start + lo) % capacity] == runs[last] else { return nil }
    let rate = 65_536_000_000 / Double(periods[last])
    let tolerance = UInt64(1.7e6 / rate)
    guard time(lo) - begin <= tolerance, end - time(hi - 1) <= tolerance else { return nil }
    let expected = Double(duration) * rate / 1e6
    guard abs(Double(hi - lo) - expected) <= max(2, 0.015 * expected) else { return nil }
    let samples = (0..<axes).map { axis in
      (lo..<hi).map { values[((start + $0) % capacity) * axes + axis] }
    }
    return (samples, rate)
  }
}

private struct Line {
  let hz: Double
  let db: Float
}

private struct SpectrumResult {
  let spectrum: AnalyzerSpectrum
  let sharedCandidates: [Line]
}

private final class FourierPlan {
  let size: Int
  private let setup: vDSP_DFT_Setup
  private var input: [Float]
  private let zero: [Float]
  private var real: [Float]
  private var imaginary: [Float]

  init?(_ size: Int) {
    guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else { return nil }
    self.size = size
    self.setup = setup
    zero = .init(repeating: 0, count: size)
    input = zero
    real = zero
    imaginary = zero
  }
  deinit { vDSP_DFT_DestroySetup(setup) }

  func spectrum(_ axes: [[Float]], rate: Double, duration: Double, scale: Float) -> SpectrumResult {
    let n = axes[0].count
    var hann = [Float](repeating: 0, count: n)
    // Periodic Hann; the ratio below uses the actual sum so DC normalization is explicit.
    vDSP_hann_window(&hann, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
    let gain = 1 / hann.reduce(0, +)
    var power = [Float](repeating: 0, count: size / 2 + 1)
    var varianceSum = 0.0
    for axis in axes {
      let mean = axis.reduce(0.0) { $0 + Double($1) } / Double(n)
      var sumSquares = 0.0
      for i in 0..<n {
        let value = Double(axis[i]) - mean
        input[i] = Float(value) * hann[i]
        sumSquares += value * value
      }
      if n < size { for i in n..<size { input[i] = 0 } }
      varianceSum += sumSquares / Double(n)
      vDSP_DFT_Execute(setup, input, zero, &real, &imaginary)
      for k in power.indices {
        power[k] += (real[k] * real[k] + imaginary[k] * imaginary[k]) * gain * gain
      }
    }
    for k in 1..<(power.count - 1) { power[k] *= 2 }
    let levels = power.map { 10 * log10f(max(1e-16, $0)) }
    let rms = sqrt(varianceSum)
    let bin = rate / Double(size)
    let low = min(power.count - 2, max(1, Int(ceil(20 / bin))))
    let high = power.count - 2
    let maximum = power[low...high].max() ?? 0

    // A gate operates on physical bin power and the local observed background. Shared tones
    // must also carry a visible fraction of the full spectrum to reject leakage from out-of-band tones.
    func lines(through last: Int, minimumContrast: Float) -> [Line] {
      guard rms > Double(scale) * 1.5, last >= low + 3, maximum > 0 else { return [] }
      let band = power[low...last]
      let sorted = band.sorted()
      let floor = max(sorted[sorted.count / 2], 1e-16)
      let threshold = max(floor * minimumContrast, maximum * 0.004)
      let bandPower = band.reduce(0, +)
      return (low...last).compactMap { k in
        let peak = power[k]
        guard peak >= threshold, peak > power[k - 1], peak >= power[k + 1],
          peak >= bandPower * 0.065
        else { return nil }
        let left = Double(levels[k - 1])
        let mid = Double(levels[k])
        let right = Double(levels[k + 1])
        let curvature = left - 2 * mid + right
        let shift = curvature < -1e-7 ? min(0.5, max(-0.5, 0.5 * (left - right) / curvature)) : 0
        return Line(hz: (Double(k) + shift) * bin, db: levels[k])
      }
    }
    let dominant = lines(through: high, minimumContrast: 10).max { $0.db < $1.db }
    let common = lines(through: min(high, Int(floor(180 / bin))), minimumContrast: 32)
      .filter { $0.hz >= 20 && $0.hz <= 180 }
    return SpectrumResult(
      spectrum: AnalyzerSpectrum(
        levelsDB: levels, binHz: bin, sampleHz: rate,
        windowSeconds: duration, peakHz: dominant?.hz, rms: rms), sharedCandidates: common)
  }
}

/// One instance per connected sensor, called serially. Uses MCU time for samples and windows.
final class RealtimeAnalyzer {
  /// How far one source may trail the other before windows are computed without it, in MCU microseconds.
  /// Radio stalls deliver a source's blocks late and in bursts. They still belong to their own windows.
  static let patience = UInt64(SpectrumPlayhead.maximumReserve * 1_000_000)
  // Cover a late channel plus the FFT window, including the fastest accepted sensor clocks.
  private let channels = [
    ChannelRing(axes: 1, capacity: Int(SpectrumPlayhead.maximumReserve + 1) * 17_500, scale: 1 / 32768),
    ChannelRing(axes: 3, capacity: Int(SpectrumPlayhead.maximumReserve + 1) * 465, scale: 0.000122 * 9.80665),
  ]
  private var plans: [Int: FourierPlan] = [:]
  private var boot: UInt32?
  private var segment: UInt64 = 0
  private var lastTick: UInt64?
  private var commonHz: Double?
  private var commonCount = 0
  private var audioSwitches: [UInt64] = []
  private(set) var missingNativeSamples = [0, 0]
  private(set) var gapEvents = [0, 0]
  private(set) var clippedPackets = [0, 0]
  private(set) var latestRateHz = [0.0, 0.0]
  private(set) var receivedSamples = [0, 0]
  private(set) var invalidPackets = 0

  func reset() {
    for channel in channels { channel.reset() }
    segment &+= 1
    lastTick = nil
    commonHz = nil
    commonCount = 0
    boot = nil
    audioSwitches.removeAll(keepingCapacity: true)
    missingNativeSamples = [0, 0]
    gapEvents = [0, 0]
    clippedPackets = [0, 0]
    receivedSamples = [0, 0]
    latestRateHz = [0, 0]
    invalidPackets = 0
  }

  func ingest(_ data: Data) -> [AnalyzerSnapshot] { ingest([UInt8](data)) }

  /// Returns one snapshot for every 100 ms window that this packet completed, oldest first.
  func ingest(_ bytes: [UInt8]) -> [AnalyzerSnapshot] {
    guard let packet = SignalPacket(bytes) else {
      invalidPackets += 1
      return []
    }
    if let prior = boot, prior != packet.boot { reset() }
    boot = packet.boot
    let ch = packet.channel
    let ring = channels[ch]
    let strideChange = ring.stride != 0 && ring.stride != packet.stride
    var boundary = packet.flags & 1 != 0 || strideChange
    if let last = ring.lastPacketUs, packet.lastUs <= last {
      // A late duplicate must not rewind the MCU timeline.
      invalidPackets += 1
      return []
    }
    if let expected = ring.expectedIndex, packet.first != expected {
      let diff = packet.first &- expected
      if !strideChange {
        guard diff < 0x8000_0000 else {
          invalidPackets += 1
          return []
        }
        missingNativeSamples[ch] += Int(diff)
      }
      boundary = true
    }
    if let prior = ring.lastPacketUs {
      let delta = Double(packet.time(0)) - Double(prior)
      // The FIR needs up to 13 ms of real input at a rate change. A larger
      // discontinuity belongs to the ordinary loss path.
      if ch == 0 && strideChange && abs(delta) <= 15_000 && packet.flags & 2 == 0 {
        let switchedAt = packet.time(0)
        audioSwitches.removeAll { $0 + Self.patience + 250_000 < switchedAt }
        if audioSwitches.count >= 64 { audioSwitches.removeFirst() }
        audioSwitches.append(switchedAt)
      }
      if delta <= 0 {
        // Binary time lookup needs monotonic anchors even across a profile switch.
        ring.discardOverlappingTail(from: packet.time(0))
        boundary = true
      } else if !strideChange && abs(delta - 1e6 / packet.sampleHz) > max(4000, 3e6 / packet.sampleHz) {
        boundary = true
      }
    }
    if boundary || packet.flags & 2 != 0 {
      if boundary && ring.lastPacketUs != nil { gapEvents[ch] += 1 }
      ring.markBoundary()
      commonHz = nil
      commonCount = 0
      segment &+= 1
    }
    ring.lastPacketUs = packet.lastUs
    ring.expectedIndex = packet.first &+ UInt32(packet.count * packet.stride)
    ring.stride = packet.stride
    receivedSamples[ch] += packet.count
    latestRateHz[ch] = packet.sampleHz
    if packet.flags & 2 != 0 { clippedPackets[ch] += 1 } else { ring.append(packet, bytes) }

    let anchors = channels.compactMap(\.lastPacketUs)
    let newest = anchors.max()!
    // Wait for the other source's block, so that a block delivered late still fills its own window.
    // A source that has fallen far behind must not freeze the healthy one.
    let usableEnd = anchors.filter { newest - $0 <= Self.patience }.min()!
    return advance(through: usableEnd)
  }

  /// Replay knows no further packets can arrive for this segment. Each ring still
  /// requires a complete measured window before it can return a spectrum.
  func finishSegment() -> [AnalyzerSnapshot] {
    guard let last = channels.compactMap(\.lastPacketUs).max() else { return [] }
    return advance(through: last)
  }

  private func advance(through end: UInt64) -> [AnalyzerSnapshot] {
    let tick = end / 100_000
    var first = tick
    if let previous = lastTick {
      guard tick > previous else { return [] }
      if tick - previous > Self.patience / 100_000 + 3 {
        // A discontinuity beyond retained raw history starts a new run.
        segment &+= 1
        commonCount = 0
        commonHz = nil
      } else {
        first = previous + 1
      }
    }
    lastTick = tick
    return (first...tick).map { snapshot(endingAt: $0 * 100_000) }
  }

  private func spectrum(_ ring: ChannelRing, endingAt end: UInt64, duration: UInt64) -> SpectrumResult? {
    guard let block = ring.window(endingAt: end, duration: duration) else { return nil }
    var size = 32
    while size < block.axes[0].count { size *= 2 }
    if plans[size] == nil { plans[size] = FourierPlan(size) }
    return plans[size]?.spectrum(block.axes, rate: block.rate, duration: Double(duration) / 1e6, scale: ring.scale)
  }

  private func soundPreview(endingAt end: UInt64) -> AnalyzerSpectrum? {
    let ring = channels[0]
    if let normal = spectrum(ring, endingAt: end, duration: 100_000) { return normal.spectrum }
    guard end >= 100_000, audioSwitches.contains(where: {
      $0 >= end - 100_000 && $0 <= end + 15_000
    }) else { return nil }
    // At a profile boundary, use a measured subinterval entirely on one side,
    // inside this specific column. Prefer the longest, then the most recent.
    for duration: UInt64 in [75_000, 40_000] {
      for offset in [0, 100_000 - duration] {
        if var result = spectrum(ring, endingAt: end - offset, duration: duration)?.spectrum {
          result.endOffsetSeconds = Double(offset) / 1e6
          return result
        }
      }
    }
    return nil
  }

  private func snapshot(endingAt end: UInt64) -> AnalyzerSnapshot {
    let spectra = channels.map { spectrum($0, endingAt: end, duration: 250_000) }
    let candidate = shared(spectra[0], spectra[1])
    if let hz = candidate {
      commonCount = abs((commonHz ?? hz) - hz) < 8 ? commonCount + 1 : 1
    } else {
      commonCount = 0
    }
    commonHz = candidate
    return AnalyzerSnapshot(
      time: Double(end) / 1e6, sound: spectra[0]?.spectrum, vibration: spectra[1]?.spectrum,
      sharedHz: commonCount >= 3 ? commonHz : nil, segment: segment,
      shortSound: spectra[0] == nil ? soundPreview(endingAt: end) : nil,
      shortVibration: spectra[1] == nil ? spectrum(channels[1], endingAt: end, duration: 100_000)?.spectrum : nil)
  }

  private func shared(_ sound: SpectrumResult?, _ vibration: SpectrumResult?) -> Double? {
    guard let sound, let vibration else { return nil }
    // Both quarter-second windows have an intrinsic 4 Hz frequency scale, independent of zero padding.
    let tolerance = max(4, max(sound.spectrum.binHz, vibration.spectrum.binHz))
    var best: (strength: Float, hz: Double)?
    for a in sound.sharedCandidates {
      for b in vibration.sharedCandidates where abs(a.hz - b.hz) <= tolerance {
        let strength = a.db + b.db
        if best == nil || strength > best!.strength { best = (strength, (a.hz + b.hz) / 2) }
      }
    }
    return best?.hz
  }
}
