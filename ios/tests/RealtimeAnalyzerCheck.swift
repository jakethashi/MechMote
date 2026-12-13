import Foundation

private func little<T: FixedWidthInteger>(_ x: T) -> [UInt8] {
  (0..<MemoryLayout<T>.size).map { UInt8(truncatingIfNeeded: x >> (8 * $0)) }
}

private struct Packet {
  let time: Double
  var bytes: [UInt8]
}

private func tone(_ hz: Double, _ time: Double) -> Double { sin(2 * .pi * hz * time) }

private func stream(
  channel: Int, stride: Int = 1, duration: Double = 1.4,
  indexBase: UInt32 = 0, boot: UInt32 = 1,
  values: (Double, Int) -> Double
) -> [Packet] {
  let hz = channel == 1 ? 16000.0 / Double(stride) : 416.0
  let axes = channel == 1 ? 1 : 3
  let count = Int(duration * hz)
  let perPacket = channel == 1 ? 80 : 8
  var output: [Packet] = []
  for start in Swift.stride(from: 0, to: count, by: perPacket) {
    let end = min(start + perPacket, count)
    let t = 2 + Double(end - 1) / hz
    var b = [UInt8(1), UInt8(channel), UInt8(start == 0 ? 1 : 0), UInt8(stride)]
    b += little(boot)
    b += little(indexBase &+ UInt32(start * stride))
    b += little(UInt64((t * 1e6).rounded()))
    b += little(UInt32((65_536_000_000 / hz).rounded()))
    for i in start..<end {
      for a in 0..<axes { b += little(Int16(clamping: Int(values(Double(i) / hz, a).rounded()))) }
    }
    output.append(Packet(time: t, bytes: b))
  }
  return output
}

private func feed(_ packets: [Packet], _ analyzer: RealtimeAnalyzer = RealtimeAnalyzer())
  -> [AnalyzerSnapshot]
{
  packets.sorted { $0.time < $1.time }.flatMap { analyzer.ingest($0.bytes) }
}

private func near(_ a: Double?, _ b: Double, _ tolerance: Double, _ label: String) {
  precondition(
    a.map { abs($0 - b) <= tolerance } == true,
    "\(label): got \(String(describing: a)), wanted \(b) ± \(tolerance)")
}

private func synthetic() {
  let early = SpectrogramTimeAxis.replay(position: 2, duration: 35)
  precondition(early.start == 0 && early.end == 12 && early.columns == 120)
  precondition(early.column(at: 0.25) == 2 && early.column(at: 2) == 19 && early.column(at: 2.01) == nil)
  let short = SpectrogramTimeAxis.replay(position: 1.5, duration: 3.04)
  precondition(short.columns == 31 && short.column(at: 1.45) == 14)
  let first = SpectrogramTimeAxis.live(ending: 30, since: 30)
  precondition(first.columns == 120 && first.start == 30 && first.column(at: 30) == 0)
  for i in 0...120 {
    let time = 30 + Double(i) / 10
    let a = SpectrogramTimeAxis.live(ending: time, since: 30)
    let viewport = a.viewport(at: time)
    precondition(a.columns == 120 && a.start == 30 && viewport.start == 30)
    precondition(abs(viewport.revealed - max(0.1, time - 30)) < 1e-7)
    precondition(a.column(at: 30) == 0 && a.column(at: time + 0.1) == nil)
  }
  let scrolling = SpectrogramTimeAxis.live(ending: 42.05, since: 30)
  precondition(abs(scrolling.start - 30.05) < 1e-7 && scrolling.columns == 120)
  precondition(scrolling.viewport(at: 42.1).revealed == 12)
  var fast = SpectrumPlayhead.live(first: 0, at: 100, style: .responsive)
  for n in 1...100 {
    let time = Double(n) / 10
    fast.receive(through: time, at: 100 + time)
    let lag = time - fast.position(at: 100 + time)
    precondition(lag >= 0 && lag < 0.32)
  }
  fast.receive(through: 12, at: 112)
  precondition(fast.targetReserve > 2)
  for n in 121...260 { fast.receive(through: Double(n)/10, at: 100 + Double(n)/10) }
  precondition(fast.targetReserve < 0.25 && fast.limit - fast.position(at: 126) < 0.35)
  var budget = LiveDisplayBudget()
  for i in 0...13 { budget.observe(at: Double(i)*0.1, constrained: false) }
  precondition(budget.reduced)
  for i in 0...180 { budget.observe(at: 1.35 + Double(i)*0.05, constrained: false) }
  precondition(!budget.reduced)
  budget.observe(at: 10.4, constrained: true)
  precondition(budget.reduced)
  let rolled = SpectrogramTimeAxis.replay(position: 14.3, duration: 35)
  near(rolled.start, 2.3, 1e-8, "replay starts at elapsed time after scrolling")
  precondition(rolled.column(at: 2.3) == nil && rolled.column(at: 2.4) == 0 && rolled.column(at: 14.3) == 119)
  let afterGap = SpectrogramTimeAxis.replay(position: 18, duration: 35)
  precondition(afterGap.column(at: 5.9) == nil && afterGap.column(at: 14.3) == 82)
  precondition((1...120).compactMap { rolled.column(at: 2.3 + Double($0) / 10) } == Array(0..<120))
  precondition(SpectrogramTimeAxis.live(ending: 630).column(at: 630) == 119)
  // The recorder and playback timer have independent phases. A complete stream fills every
  // visible column on every step, including the moving right edge.
  for i in 0..<1000 {
    let position = 13 + Double(i) * 0.01317, phase = 0.009404
    let axis = SpectrogramTimeAxis.replay(position: position, duration: 60)
    let latest = Int(floor((position - phase) / 0.1))
    let pixels = (latest-119...latest).compactMap { axis.column(at: phase + Double($0) * 0.1) }
    precondition(pixels == Array(0..<120), "Blank replay column with continuous data")
  }
  let audio = stream(channel: 1) { t, _ in 500 + 8192 * tone(1000, t) + 4096 * tone(80, t) }
  let imu = stream(channel: 2) { t, a in
    let amplitudes = [300.0, -400.0, 0.0]
    return (a == 2 ? 8192 : 400) + amplitudes[a] * tone(80, t)
  }
  let analyzer = RealtimeAnalyzer()
  let both = feed(audio + imu, analyzer)
  var startup = SpectrumPlayhead.live(first: 200, at: 0)
  for i in 1...8 { startup.receive(through: 200 + Double(i)/10, at: Double(i)/10) }
  precondition(startup.position(at: 0.8) > 200.2 && startup.targetReserve == 5)
  // Physical trace: the cursor ran dry with a 5 s target. Two new 100 ms
  // windows used to arm a further ~4.6 s hold while more complete data arrived.
  near(startup.position(at: 2), 200.8, 1e-8, "Stops at the last measured instant")
  startup.receive(through: 201, at: 2, reserveFloor: 5)
  precondition(startup.started == 2 && startup.position(at: 2.05) > 200.83)
  for i in 1...20 {
    let t = 2 + Double(i)/10, before = startup.position(at: t)
    startup.receive(through: 201 + Double(i)/10, at: t, reserveFloor: 5)
    precondition(startup.position(at: t + 0.05) > before + 0.04)
  }
  var bandwidth = StreamBandwidth()
  bandwidth.update(missingPCM: 80, missingXYZ: 0, audioHz: 16000, at: 0)
  precondition(bandwidth.policy == 0)
  bandwidth.update(missingPCM: 0, missingXYZ: 32, audioHz: 16000, at: 2)
  precondition(bandwidth.policy == 2)
  bandwidth.update(missingPCM: 10000, missingXYZ: 0, audioHz: 8000, at: 4)
  precondition(bandwidth.policy == 2)
  bandwidth.update(missingPCM: 10000, missingXYZ: 0, audioHz: 8000, at: 12)
  precondition(bandwidth.policy == 4)
  bandwidth.update(missingPCM: 0, missingXYZ: 0, audioHz: 4000, at: 71)
  precondition(bandwidth.policy == 4)
  bandwidth.update(missingPCM: 0, missingXYZ: 0, audioHz: 4000, at: 72)
  precondition(bandwidth.policy == 2)
  bandwidth.update(missingPCM: 0, missingXYZ: 0, audioHz: 8000, at: 132)
  precondition(bandwidth.policy == 0)
  let s = both.last!
  // Check 60 display ticks/s while delivery alternates between steady, 6 s batches
  // and steady again. Only the first unpredictable stall may exhaust the initial reserve.
  var playout = SpectrumPlayhead.live(first: 100, at: 0)
  var previous = 100.0
  var delivered = 0
  for tick in 1...12_600 {
    let host = Double(tick)/60
    let batched = tick > 3600 && tick <= 7200
    if tick.isMultiple(of: batched ? 360 : 6) {
      let before = playout.position(at: host)
      let latest = tick/6
      for i in (delivered+1)...latest { playout.receive(through: 100 + Double(i)/10, at: host) }
      delivered = latest
      near(playout.position(at: host), before, 1e-8, "An arrival cannot jump the cursor")
    }
    let position = playout.position(at: host)
    precondition(position >= previous && position <= playout.limit && position - previous <= 1.15/60 + 1e-8)
    if tick > 4500 && tick < 7200 { precondition(position > previous, "Repeated 6 s batches interrupted playback") }
    if tick == 3600 || tick == 12_600 {
      near(playout.targetReserve, 1.5, 0.01, "Return to stable target")
      near(playout.limit - position, 1.5, 0.15, "Actual latency follows stable target")
    }
    if tick == 7200 { near(playout.targetReserve, 7.5, 0.01, "Grow beyond five seconds") }
    previous = position
  }
  let stopped = playout.limit
  near(playout.position(at: 300), stopped, 1e-8, "No invented data after exhaustion")
  playout.receive(through: stopped+0.1, at: 300)
  near(playout.targetReserve, 10, 0, "Cap the adaptive target")
  near(playout.position(at: 301), stopped+0.1, 1e-8, "Play the first real samples after starvation")
  playout.receive(through: stopped+10, at: 301)
  precondition(playout.position(at: 302) >= stopped+1 && playout.position(at: 302) < stopped+1.26)
  // Moving away is context only. A single RSSI outlier, clipped data arriving on time
  // or a normal startup cannot cause a radio warning.
  var radio = RadioStrength()
  let qualityClock = SpectrumPlayhead(origin: 0, started: 0, limit: 6)
  var waiting = (0...60).map { AnalyzerSnapshot(time: Double($0)/10, sound: s.sound,
                                                vibration: s.vibration, sharedHz: nil, segment: 1) }
  func warning(_ host: Double, last: Double?, repeated: Bool = false, disconnected: Bool = false) -> LinkWarning? {
    LinkWarning.evaluate(clock: qualityClock, at: host, radio: radio, repeatedLoss: repeated,
                         lastSample: last, disconnected: disconnected, moving: true) {
      LinkWarning.spectrumReserve(waiting, from: $0)
    }
  }
  radio.record(-91, at: 1)
  radio.record(-91, at: 1.9)
  precondition(radio.weakness(at: 2) > 0 && warning(2, last: 2) == nil)
  let responsiveClock = SpectrumPlayhead.live(first: 0, at: 0, style: .responsive)
  for reserve in [0.0, 0.1, 0.3] {
    precondition(LinkWarning.evaluate(clock: responsiveClock, at: 2, radio: radio, repeatedLoss: false,
                 lastSample: 1.96, disconnected: false, moving: true, reserve: { _ in reserve }) == nil)
  }
  precondition(warning(2, last: nil) == nil && warning(2, last: 2, repeated: true) == nil)
  let delayedWarning = warning(4.5, last: 2)!, empty = warning(6.1, last: 2)!
  precondition(delayedWarning.reason == .delayed && empty.reason == .interrupted && empty.seconds == 0)
  precondition(delayedWarning.strength < empty.strength && warning(6.2, last: 6.18) == nil)
  precondition(warning(6.2, last: nil, disconnected: true)?.reason == .disconnected)
  var losses = RecentDeliveryLoss()
  for t in [1.0, 1.1, 1.2] { losses.record(at: t) }
  precondition(!losses.repeated(at: 1.2))
  losses.record(at: 2)
  precondition(losses.repeated(at: 2.4) && !losses.repeated(at: 3.6))
  waiting[13] = AnalyzerSnapshot(time: 1.3, sound: s.sound, vibration: nil, sharedHz: nil, segment: 1)
  near(LinkWarning.spectrumReserve(waiting, from: 1), 0.2, 1e-8, "Contiguous IMU reserve ends at first gap")
  precondition(warning(1, last: 1, repeated: true)?.reason == .gaps)
  waiting[13] = AnalyzerSnapshot(time: 1.3, sound: nil, vibration: s.vibration, sharedHz: nil, segment: 1)
  near(LinkWarning.spectrumReserve(waiting, from: 1), 0.2, 1e-8, "Healthy XYZ cannot mask a PCM hole")
  waiting[13].shortSound = s.sound
  near(LinkWarning.spectrumReserve(waiting, from: 1), 5, 1e-8, "A measured short spectrum counts toward the reserve")
  let history = SpectrumBuffer()
  let lastTick = SpectrumBuffer.capacity + 14
  for tick in 0...lastTick {
    history.append(AnalyzerSnapshot(time: Double(tick) / 10, sound: s.sound, vibration: s.vibration,
                                    sharedHz: s.sharedHz, segment: s.segment))
  }
  precondition(history.frames.count == SpectrumBuffer.capacity && history.frames.first?.time == 1.5 && history.live?.time == Double(lastTick)/10)
  history.pause()
  precondition(history.live == nil && history.frames.last?.time == Double(lastTick)/10)
  history.append(s) // A late frame must not revive the paused stream.
  precondition(history.live == nil && history.frames.count == SpectrumBuffer.capacity)
  history.append(AnalyzerSnapshot(time: Double(lastTick)/10 + SpectrumBuffer.retention + 1, sound: nil, vibration: nil, sharedHz: nil, segment: s.segment + 1))
  precondition(history.frames.count == 1 && history.live?.sound == nil)
  history.clear()
  precondition(history.frames.isEmpty && history.live == nil)
  history.append(s) // A new boot may start below the previous timestamp.
  precondition(history.live?.time == s.time)
  let snd = s.sound!
  let vib = s.vibration!
  near(snd.peakHz, 1000, 0.3, "dominant audio line")
  near(vib.peakHz, 80, 0.3, "dominant vibration line")
  near(s.sharedHz, 80, 0.3, "secondary acoustic line also present in vibration")
  near(snd.rms, sqrt((0.25 * 0.25 + 0.125 * 0.125) / 2), 0.0001, "full-band audio RMS")
  near(vib.rms, 500 * 0.000122 * 9.80665 / sqrt(2), 0.001, "3-axis RMS after DC removal")
  let peak = Int((1000 / snd.binHz).rounded())
  near(Double(snd.levelsDB[peak]), 20 * log10(0.25 / sqrt(2)), 0.02, "one-sided RMS-equivalent")
  precondition(snd.levelsDB.count == 2049 && vib.levelsDB.count == 65)
  precondition(both.first(where: { $0.sharedHz != nil })!.time >= 2.5)
  precondition(analyzer.missingNativeSamples == [0, 0] && analyzer.gapEvents == [0, 0])
  precondition(analyzer.receivedSamples == [22400, 582] && analyzer.invalidPackets == 0)

  let unrelated = stream(channel: 2) { t, a in a == 2 ? 8192 : 300 * tone(135, t) }
  precondition(feed(audio + unrelated).allSatisfy { $0.sharedHz == nil })
  let highToneOnly = stream(channel: 1) { t, _ in 12000 * tone(997.7, t) }
  precondition(feed(highToneOnly + imu).allSatisfy { $0.sharedHz == nil })
  let silence = stream(channel: 1) { _, _ in -1340 }
  let quietIMU = stream(channel: 2) { _, a in a == 2 ? 8192 : 15 }
  let quiet = feed(silence + quietIMU).last!
  near(quiet.sound!.rms, 0, 1e-10, "constant PCM")
  near(quiet.vibration!.rms, 0, 1e-8, "gravity")
  precondition(
    quiet.sharedHz == nil && quiet.sound!.peakHz == nil && quiet.vibration!.peakHz == nil)
  precondition(feed(silence + imu).allSatisfy { $0.sharedHz == nil })
  let acousticOnly = feed(audio).last!
  precondition(
    acousticOnly.vibration == nil && acousticOnly.sharedHz == nil && acousticOnly.sound != nil)

  // Independent deterministic broadband samples exercise spurious shared narrowband matches.
  var seed: UInt64 = 10
  func noise() -> Double {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Double(Int(seed >> 40) - (1 << 23)) / Double(1 << 23)
  }
  let noiseAudio = stream(channel: 1, duration: 4) { _, _ in 2000 * noise() }
  let noiseIMU = stream(channel: 2, duration: 4) { _, _ in 600 * noise() }
  precondition(feed(noiseAudio + noiseIMU).allSatisfy { $0.sharedHz == nil })

  // A falling tone with X and Y in quadrature has constant vector magnitude.
  // Summing axis powers preserves the sweep; an FFT of |acceleration| would lose it.
  func sweepPhase(_ t: Double) -> Double { 2 * .pi * (145 * t - 10 * t * t) }
  let sweepingAudio = stream(channel: 1, duration: 3) { t, _ in 5000 * sin(sweepPhase(t)) }
  let sweepingIMU = stream(channel: 2, duration: 3) { t, a in
    switch a {
    case 0: return 500 * sin(sweepPhase(t))
    case 1: return 500 * cos(sweepPhase(t))
    default: return 8192
    }
  }
  let sweeps = feed(sweepingAudio + sweepingIMU).filter { $0.time >= 2.6 }
  for f in sweeps {
    let mid = f.time - 2 - 0.125
    near(f.sharedHz, 145 - 20 * mid, 0.75, "coast-down shared ridge at window centre")
  }

  for spacing in [2, 4, 8] {
    let reduced = stream(channel: 1, stride: spacing, indexBase: UInt32.max - 1050) {
      t, _ in 8000 * tone(100, t)
    }
    let receiver = RealtimeAnalyzer()
    let last = feed(reduced, receiver).last!
    near(last.sound?.sampleHz, 16000 / Double(spacing), 0.01, "decimated sample rate")
    near(last.sound?.peakHz, 100, 0.3, "decimated tone")
    precondition(receiver.missingNativeSamples[0] == 0 && receiver.gapEvents[0] == 0)
  }

  let disturbed = RealtimeAnalyzer()
  var damaged = audio
  damaged.remove(at: 130)  // 80 missing audio samples at 2.65 s
  damaged[181].bytes[2] |= 2  // clipping at 2.91 s
  let bad = feed(damaged + imu, disturbed)
  precondition(disturbed.missingNativeSamples == [80, 0] && disturbed.gapEvents == [1, 0])
  precondition(disturbed.clippedPackets == [1, 0])
  for f in bad where f.time >= 2.7 && f.time <= 3.1 {
    precondition(f.sound == nil && f.sharedHz == nil && f.vibration != nil)
  }
  for t in [2.7, 3.0] { precondition(bad.first { $0.time == t }!.shortSound == nil) }
  for t in [2.8, 2.9, 3.1] {
    let f = bad.first { $0.time == t }!
    precondition(f.shortSound?.windowSeconds == 0.1 && f.sound == nil && f.shortVibration == nil)
    near(f.shortSound?.peakHz, 1000, 1, "Short contiguous audio preview")
  }
  // A backwards anchor at a later audio boundary must not erase the old run
  // while delayed XYZ packets can still complete its FFT windows.
  var overlap = audio
  let affected = 150
  let oldUs = Wire.unsigned(overlap[affected].bytes, 12, 8)
  overlap[affected].bytes.replaceSubrange(12..<20, with: little(oldUs - 200))
  let reference = feed(overlap + imu)
  let lagged = (overlap + imu).sorted {
    ($0.time + ($0.bytes[1] == 2 ? 0.6 : 0)) < ($1.time + ($1.bytes[1] == 2 ? 0.6 : 0))
  }
  let timed = RealtimeAnalyzer()
  let delayedWindows = lagged.flatMap { timed.ingest($0.bytes) }
  for f in reference where f.time >= 2.5 && f.time < 2.75 {
    let counterpart = delayedWindows.first { $0.time == f.time }
    precondition(counterpart?.sound != nil, "A later overlapping anchor erased earlier PCM")
  }
  precondition(bad.first!.segment != bad.last!.segment && bad.last?.sound != nil)
  _ = disturbed.ingest(imu.last!.bytes)
  _ = disturbed.ingest([1, 1, 1, 1])
  precondition(disturbed.invalidPackets == 2)
  var wrongStride = imu.last!.bytes
  wrongStride[3] = 2
  _ = disturbed.ingest(wrongStride)
  precondition(disturbed.invalidPackets == 3)
  let firstBoot = bad.last!.segment
  let rebooted = feed(stream(channel: 1, boot: 2) { _, _ in 5 }, disturbed)
  precondition(rebooted.last!.segment > firstBoot && rebooted.last!.vibration == nil)
  precondition(disturbed.invalidPackets == 0 && disturbed.clippedPackets == [0, 0])

  // Keep the last complete old-rate window and reject every window crossing the switch.
  let switched = RealtimeAnalyzer()
  _ = feed(audio.filter { $0.time < 2.7 }, switched)
  let lowRate = stream(channel: 1, stride: 8) { t, _ in 3000 * tone(140, t) }.filter {
    $0.time > 2.74
  }
  let newRate = feed(lowRate, switched)
  precondition(switched.gapEvents[0] == 1 && newRate.first?.time == 2.7 && newRate.first?.sound?.sampleHz == 16000)
  precondition(newRate.filter { $0.time == 2.8 || $0.time == 2.9 }.allSatisfy { $0.sound == nil })
  precondition(newRate.first { $0.time == 3.0 }?.sound?.sampleHz == 2000)
  near(newRate.last?.sound?.peakHz, 140, 0.25, "recovered after sample-rate change")
  let halfRate = stream(channel: 1, stride: 2) { t, _ in 3000 * tone(400, t) }
  for transition in [2.71, 2.75, 2.78] {
    let packets = audio.filter { $0.time < transition } + halfRate.filter { $0.time >= transition + 0.0098 }
    let frame = feed(packets).first { $0.time == 2.8 }!
    precondition(frame.sound == nil && frame.sharedHz == nil)
    let preview = frame.shortSound!
    precondition([0.04, 0.075].contains(preview.windowSeconds))
    precondition(preview.endOffsetSeconds + preview.windowSeconds <= 0.100001)
    near(preview.peakHz, transition == 2.78 ? 1000 : 400, 4, "Measured side of the transfer-rate boundary")
  }
  let stoppedMic = audio.filter { $0.time < 2.74 } + halfRate.filter { $0.time > 2.87 }
  let missing = feed(stoppedMic).first { $0.time == 2.8 }!
  precondition(missing.sound == nil && missing.shortSound == nil)
  // A radio stall delivers one source's blocks late and in a burst. No samples are missing, so every
  // 100 ms window must still appear, with both spectra, in order.
  let late = RealtimeAnalyzer()
  var arrival: [(at: Double, packet: Packet)] = audio.map { ($0.time, $0) }
  arrival += imu.map { p in (p.time >= 2.6 ? max(p.time, 3.05) : p.time, p) }  // held back, order kept
  var delayed: [AnalyzerSnapshot] = []
  for item in arrival.enumerated().sorted(by: { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }) {
    delayed += late.ingest(item.element.packet.bytes)
  }
  precondition(late.gapEvents == [0, 0] && late.invalidPackets == 0)
  for (a, b) in zip(delayed, delayed.dropFirst()) { precondition(abs(b.time - a.time - 0.1) < 1e-6, "skipped window") }
  for f in delayed where f.time >= 2.3 { precondition(f.sound != nil && f.vibration != nil, "window lost to late delivery") }
  precondition(delayed.last!.time >= 3.2 && Set(delayed.filter { $0.time >= 2.3 }.map(\.segment)).count == 1)
  let burstAudio = stream(channel: 1, duration: 9) { t, _ in 3000 * tone(80, t) }
  let burstIMU = stream(channel: 2, duration: 9) { t, _ in 300 * tone(80, t) }
  for delayedChannel in [1, 2] {
    let packets = (burstAudio + burstIMU).sorted { $0.time < $1.time }
    func delivered(_ p: Packet) -> Double {
      p.bytes[1] == delayedChannel && p.time >= 2.6 ? max(10.1, p.time) : p.time
    }
    let engine = RealtimeAnalyzer()
    let resolved = packets.sorted { (delivered($0), $0.time) < (delivered($1), $1.time) }
      .flatMap { engine.ingest($0.bytes) }.filter { $0.time >= 2.3 }
    precondition(resolved.count == 87 && resolved.allSatisfy { $0.vibration != nil && $0.sound != nil },
                 "A delayed but complete channel must not leave stripes")
  }
  // A later PCM loss or clipped packet must not erase good, earlier windows that still await XYZ.
  let orderedFaults = feed(damaged + imu)
  let batchedFaults = RealtimeAnalyzer()
  let orderedDelivery = (damaged + imu).sorted { $0.time < $1.time }
  func deliveryTime(_ p: Packet) -> Double {
    p.bytes[1] == 2 && p.time >= 2.6 ? max(3.05, p.time) : p.time
  }
  let batched = orderedDelivery.sorted { (deliveryTime($0), $0.time) < (deliveryTime($1), $1.time) }
      .flatMap { batchedFaults.ingest($0.bytes) }
  precondition(orderedFaults.map(\.time) == batched.map(\.time))
  for (expected, actual) in zip(orderedFaults, batched) {
    precondition(expected.sound?.rms == actual.sound?.rms && expected.vibration?.rms == actual.vibration?.rms)
  }
  // A source that stays silent for longer than the patience must not hold back the other one.
  let alone = RealtimeAnalyzer()
  var solo: [AnalyzerSnapshot] = []
  let longAudio = stream(channel: 1, duration: 12) { t, _ in 3000 * tone(80, t) }
  for p in (longAudio + imu.filter { $0.time < 2.2 }).sorted(by: { $0.time < $1.time }) { solo += alone.ingest(p.bytes) }
  precondition(solo.last!.time >= 13.8 && solo.last!.sound != nil && solo.last!.vibration == nil)
  print(
    "Signal checks passed: calibrated tone/RMS, shared secondary line, sweep, independent tones and noise, silence/gravity, axis combination, three decimations, index wrap, clipping, gaps, rate change, invalid packets, reboot, late bursts, stalled source."
  )
}

private func checkPackedPCM() {
  let header = [UInt8(2), 1, 3, 1] + little(UInt32(7)) + little(UInt32.max - 6)
    + little(UInt64(2_000_000)) + little(UInt32(4_096_000))
  for bits in 0...15 {
    let mask = (1 << bits) - 1
    let minimum = -16_384
    let count = min(240, 216 * 8 / max(1, bits))
    var bitstream = [UInt8](repeating: 0, count: (count * bits + 7) / 8)
    var expected = header
    expected[0] = 1
    for i in 0..<count {
      let offset = (i * 9199) & mask
      expected += little(Int16(minimum + offset))
      for bit in 0..<bits where (offset & (1 << bit)) != 0 {
        let index = i * bits + bit
        bitstream[index / 8] |= 1 << (index % 8)
      }
    }
    let frame = Data(header + [UInt8(count), UInt8(bits)] + little(Int16(minimum)) + bitstream)
    precondition(SignalPacket.unpackPCM(frame) == Data(expected))
    precondition(SignalPacket.unpackPCM(frame.dropLast()) == nil)
  }
  // Invalid count, signed overflow, nonzero padding and an unknown width.
  for body: [UInt8] in [[0, 0, 0, 0], [1, 1, 255, 127, 1], [1, 1, 0, 0, 128], [1, 16, 0, 0, 0, 0]] {
    precondition(SignalPacket.unpackPCM(Data(header + body)) == nil)
  }
}

@main
struct RealtimeAnalyzerCheck {
  static func main() throws {
    guard CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--packets" else {
      checkPackedPCM()
      synthetic()
      return
    }
    // Host fixture uses little-endian uint16 lengths followed by unchanged characteristic values.
    let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
    let analyzer = RealtimeAnalyzer()
    var i = 0
    print(
      "end_s,audio_rms,imu_rms,audio_hz,imu_hz,shared_hz,audio_bin_hz,audio_260_db,audio_320_db,audio_display_window_s,imu_display_window_s")
    func string(_ v: Double?) -> String { v.map { String($0) } ?? "" }
    while i < bytes.count {
      precondition(i + 2 <= bytes.count)
      let n = Int(Wire.unsigned(bytes, i, 2))
      i += 2
      precondition(i + n <= bytes.count)
      let frame = Data(bytes[i..<i + n])
      let canonical = frame.first == 2 ? SignalPacket.unpackPCM(frame) ?? frame : frame
      for s in analyzer.ingest(Array(canonical)) {
        func line(_ hz: Double) -> Double? {
          guard let a = s.sound else { return nil }
          let k = Int((hz / a.binHz).rounded())
          guard k < a.levelsDB.count else { return nil }
          return Double(a.levelsDB[k])
        }
        let columns: [Double?] = [
          s.time, s.sound?.rms, s.vibration?.rms, s.sound?.peakHz, s.vibration?.peakHz, s.sharedHz,
          s.sound?.binHz, line(260), line(320), (s.sound ?? s.shortSound)?.windowSeconds,
          (s.vibration ?? s.shortVibration)?.windowSeconds,
        ]
        print(columns.map(string).joined(separator: ","))
      }
      i += n
    }
  }
}
