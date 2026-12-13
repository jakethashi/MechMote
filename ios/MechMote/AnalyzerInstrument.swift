import SwiftUI

struct FrequencyRange: Equatable {
  let high: Double
  let low = 20.0

  init(channel: PlotChannel, shared: Bool, sampleHz: Double) {
    if shared || channel == .vibration { high = 180 }
    else {
      // Fixed axes across small changes of the on-wire period. Stay inside Nyquist.
      high = [6400.0, 3200, 1600, 800].first { $0 <= sampleHz * 0.5 } ?? 800
    }
  }

  func fraction(_ hz: Double) -> Double { log(hz / low) / log(high / low) }
  func hz(_ fraction: Double) -> Double { low * pow(high / low, fraction) }
  var ticks: [Double] {
    if high <= 180 { return [low, 50, 100, high] }
    if high <= 800 { return [low, 100, high] }
    if high <= 1600 { return [low, 100, 500, high] }
    return [low, 100, 1000, high]
  }
}

func hzLabel(_ value: Double) -> String {
  if value < 1000 { return value.formatted(.number.precision(.fractionLength(0))) }
  return (value / 1000).formatted(.number.precision(.fractionLength(0...1))) + "k"
}

private func frequency(_ hz: Double?) -> String {
  hz.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " Hz" } ?? "—"
}

// A fixed, luminance-ordered scale. The table is shared by the heatmap and its legend.
enum HeatScale {
  private static let stops: [(Double, Double, Double)] = [
    (48, 37, 76), (67, 53, 121), (112, 66, 146), (166, 68, 119),
    (222, 113, 81), (248, 183, 104), (255, 246, 187)
  ]
  static let rgb: [[UInt8]] = (0...255).map { i in
    let pos = Double(i) / 255 * Double(stops.count - 1)
    let ix = min(stops.count - 2, Int(pos)), t = pos - Double(ix)
    let a = stops[ix], b = stops[ix + 1]
    return [UInt8(a.0 + (b.0-a.0)*t), UInt8(a.1 + (b.1-a.1)*t), UInt8(a.2 + (b.2-a.2)*t)]
  }
  static let colors = stride(from: 0, through: 255, by: 17).map { ix in
    let c = rgb[ix]
    return Color(red: Double(c[0])/255, green: Double(c[1])/255, blue: Double(c[2])/255)
  }
  static let background = Color(red: 0.039, green: 0.047, blue: 0.082)
}

// Return the strongest measured bin in each screen cell. Low-frequency cells narrower
// than one bin display the nearest bin. NaN marks cells outside this recording's bandwidth.
func spectralColumns(_ s: AnalyzerSpectrum, range: FrequencyRange, count: Int,
                             measuredHigh: Double) -> [Float] {
  guard s.levelsDB.count > 1, s.binHz > 0 else { return [] }
  return (0..<count).map { i in
    let low = range.hz(Double(i) / Double(count)) / s.binHz
    guard low * s.binHz < measuredHigh else { return .nan }
    let high = min(measuredHigh, range.hz(Double(i + 1) / Double(count))) / s.binHz
    let last = s.levelsDB.count - 1
    let firstBin = min(last, max(1, Int(ceil(low))))
    let endBin = min(last, Int(ceil(high)) - 1)
    if firstBin > endBin {
      return s.levelsDB[min(last, max(1, Int(((low + high) / 2).rounded())))]
    }
    return s.levelsDB[firstBin...endBin].max() ?? -.infinity
  }
}

private struct SpectrumHistory {
  static let height = SpectrumMap.height
  static let seconds = SpectrumBuffer.seconds
  private var columns: [SpectrumColumn] = []
  private var nextSlot = 0
  private var lastIngested: Double?
  private(set) var axis = SpectrogramTimeAxis.live(ending: 0)
  private(set) var range: FrequencyRange?
  private(set) var frame: AnalyzerSnapshot?
  private(set) var map: SpectrumMap?
  var measuredColumnCount: Int { map?.measured ?? 0 }
  var gapColumnCount: Int { map?.gaps ?? 0 }
  var limitedBandwidth: Bool { map?.limitedBandwidth ?? false }

  mutating func update(from frames: [AnalyzerSnapshot], channel: PlotChannel, shared: Bool,
                       axis: SpectrogramTimeAxis, availableThrough: Double, traceID: String?) {
    if let last = frames.last, let ingested = lastIngested, last.time < ingested {
      self = SpectrumHistory()
    }
    let position = axis.cursor
    let visible = frames.last { $0.time <= position + 1e-8 }
    if frames.contains(where: { $0.time <= position + 1e-8 && channel.displaySpectrum($0) != nil }) {
      // Each column keeps its own measured bandwidth on a common frequency grid.
      let next = FrequencyRange(channel: channel, shared: shared, sampleHz: 16000)
      if next != range { self = SpectrumHistory(); range = next }
    }
    let cutoff = lastIngested ?? -.infinity
    self.axis = axis
    frame = visible
    if range != nil {
      for snapshot in frames where snapshot.time > cutoff { appendColumn(snapshot, channel: channel, shared: shared) }
      lastIngested = frames.last?.time
    }
    map = SpectrumMap(columns: columns, axis: axis, availableThrough: availableThrough, traceID: traceID)
  }

  private mutating func appendColumn(_ snapshot: AnalyzerSnapshot, channel: PlotChannel, shared: Bool) {
    let signal = channel.displaySpectrum(snapshot)
    guard let range else { return }
    let levels: [Float] = signal.map {
      let measuredHigh = FrequencyRange(channel: channel, shared: shared, sampleHz: $0.sampleHz).high
      return spectralColumns($0, range: range, count: Self.height, measuredHigh: measuredHigh)
    } ?? []
    columns.removeAll { $0.time < snapshot.time - SpectrumBuffer.retention - 0.2 }
    if columns.count == SpectrumMap.capacity { columns.removeFirst() }
    columns.append(SpectrumColumn(time: snapshot.time, slot: nextSlot, db: levels,
                                  floor: channel.floor, ceiling: channel.ceiling, windowSeconds: signal?.windowSeconds ?? 0,
                                  endOffsetSeconds: signal?.endOffsetSeconds ?? 0))
    nextSlot = (nextSlot + 1) % SpectrumMap.capacity
  }

  func reading(at point: CGPoint, unit: String) -> String? {
    guard let map else { return nil }
    let time = map.time(at: point.x)
    let row = min(Self.height-1, max(0, Int((1-point.y) * Double(Self.height))))
    if time >= axis.start + axis.viewport(at: axis.cursor).revealed { return axis.playbackPosition == nil ? "Waiting for samples" : "Not played yet" }
    let slot = map.slot(at: time)
    guard let range, slot >= 0, let column = columns.last(where: { $0.slot == Int(slot) }) else {
      return "No complete window here"
    }
    let lo = range.hz(Double(row)/Double(Self.height)), hi = range.hz(Double(row+1)/Double(Self.height))
    let db = column.db[row]
    if db.isNaN { return "Outside the recorded frequency range" }
    guard db.isFinite else { return "No finite level in this band" }
    let measuredEnd = column.time - column.endOffsetSeconds
    let label: String
    if axis.playbackPosition != nil { label = String(format: "%.2f s", measuredEnd) }
    else if axis.filling { label = String(format: "%.2f s", measuredEnd - axis.start) }
    else { label = String(format: "%+.2f s", measuredEnd - axis.cursor) }
    let note = column.shortWindow || axis.playbackPosition != nil ? String(format: " · %.0f ms FFT", column.windowSeconds * 1000) : ""
    return String(format: "%@ · %.0f–%.0f Hz · %.1f %@", label, lo, hi, db, unit) + note
  }


}

struct AnalyzerInstrument: View {
  let liveStatus: String
  let liveDropCount: Int
  @ObservedObject var spectra: SpectrumBuffer
  @Environment(\.scenePhase) private var phase

  var body: some View {
    // Only labels and the lookup table need a 10 Hz refresh. Metal evaluates the
    // same clock at every display refresh, even between batches of BLE notifications.
    TimelineView(.animation(minimumInterval: 0.1, paused: !(spectra.current || spectra.draining) || phase != .active)) { _ in
      let now = SpectrumPlayhead.now
      let clock = spectra.clock
      let cursor = clock?.position(at: now) ?? 0
      SpectrumPlot(liveStatus: liveStatus, liveDropCount: liveDropCount, frames: spectra.frames,
                   current: spectra.current, playbackAxis: nil, livePosition: floor(cursor*10 + 1e-8)/10,
                   clock: spectra.current || spectra.draining ? clock : nil, buffering: spectra.current && now < (clock?.started ?? now))
    }
  }
}

struct SpectrumPlot: View {
  let liveStatus: String
  let liveDropCount: Int
  let frames: [AnalyzerSnapshot]
  let current: Bool
  let playbackAxis: SpectrogramTimeAxis?
  var livePosition: Double = 0
  var clock: SpectrumPlayhead?
  var buffering = false
  var replacement = 0, requestID = 0
  var sessionID: UUID?
  var inspect: ((Double, Double) -> Void)?
  var presented: ((String, PlotChannel) -> Void)?
  var replayStatus: String?
  var retry: (() -> Void)?
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  // The 20–180 Hz preset is a development aid. A release build ignores a value stored by an older version.
  @AppStorage("analyzerSharedBand") private var sharedStored = false
  private var shared: Bool { MonitorLink.research && sharedStored }
  @State private var histories: [PlotChannel: SpectrumHistory] = [:]
  @State private var held: [PlotChannel: SpectrumHistory]?
  private struct Selection {
    let channel: PlotChannel
    let point: CGPoint
  }
  @State private var selection: Selection?
  #if DEBUG
  @State private var screenshotStart: Double?
  @State private var screenshotSaved = false
  #endif

  private var displayed: [PlotChannel: SpectrumHistory] { held ?? histories }
  private var displayAxis: SpectrogramTimeAxis { displayed[.sound]?.axis ?? timeAxis }
  private func liveAxis(at position: Double) -> SpectrogramTimeAxis {
    .live(ending: position, since: frames.first(where: { $0.hasSpectrum })?.time)
  }
  private var timeAxis: SpectrogramTimeAxis { playbackAxis ?? liveAxis(at: livePosition) }
  private func secondsLabel(_ time: Double) -> String {
    max(0, time).formatted(.number.precision(.fractionLength(0...1))) + " s"
  }
  private var timeDescription: String {
    let a = displayAxis
    if let position = a.playbackPosition { return "Recording \(secondsLabel(position)), axis \(secondsLabel(a.start)) to \(secondsLabel(a.end))" }
    if a.filling { return "Live \(secondsLabel(a.cursor - a.start)) of \(secondsLabel(a.span))" }
    return "Last \(secondsLabel(a.end - a.start))"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      waterfall
      if liveDropCount > 0 {
        Label("Stream gaps this session · \(liveDropCount)",
              systemImage: "antenna.radiowaves.left.and.right")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .onChange(of: Input(axis: timeAxis, latest: frames.last?.time, replacement: replacement, request: requestID), initial: true) { old, new in
      if old.replacement != new.replacement || old.request != new.request && new.axis.start < old.axis.start {
        histories.removeAll()
      }
      if old.request != new.request && new.axis.inspectionEnd == nil { selection = nil }
      accept()
    }
    .onChange(of: clock != nil) { _, running in if running && playbackAxis != nil { selection = nil } }
    .onChange(of: shared) { _, _ in resetView() }
  }

  private struct Input: Equatable {
    let axis: SpectrogramTimeAxis
    let latest: Double?
    let replacement, request: Int
  }

  private func resetView() {
    histories = [:]
    held = nil
    selection = nil
    accept()
  }

  private func accept() {
    if frames.isEmpty && playbackAxis == nil { histories = [:]; held = nil; selection = nil; return }
    #if DEBUG
    let firstPaint = histories[.sound]?.frame == nil
    #endif
    histories = updatedHistories(axis: timeAxis, through: max(playbackAxis?.inspectionEnd ?? timeAxis.cursor, clock?.limit ?? frames.last?.time ?? timeAxis.cursor))
    #if DEBUG
    guard let frame = frames.last else { return }
    if firstPaint && ProcessInfo.processInfo.arguments.contains("--mm-live-switch-test") {
      let line = "MMBENCH analyzer_first_paint columns=\(histories[.sound]?.measuredColumnCount ?? 0) end=\(frame.time)\n"
      FileHandle.standardOutput.write(Data(line.utf8))
    }
    guard MonitorLink.bench, !screenshotSaved, frame.sound != nil else { return }
    if frame.time < (screenshotStart ?? .infinity) { screenshotStart = frame.time }
    if let start = screenshotStart, frame.time-start >= 12 {
      screenshotSaved = true
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 300_000_000)
        saveMonitorScreenshot("mechmote-live-analyzer.png")
      }
    }
    #endif
  }

  private func updatedHistories(axis: SpectrogramTimeAxis, through end: Double) -> [PlotChannel: SpectrumHistory] {
    var updated = histories
    for channel in PlotChannel.allCases {
      updated[channel, default: SpectrumHistory()].update(from: frames, channel: channel, shared: shared,
                                                          axis: axis, availableThrough: end, traceID: sessionID.map { "\($0)/\(requestID)/\(replacement)" })
    }
    return updated
  }

  private func freeze() {
    let position = clock?.position(at: SpectrumPlayhead.now) ?? timeAxis.cursor
    let axis = timeAxis
    let atTap = axis.playbackPosition == nil ? liveAxis(at: position) :
      SpectrogramTimeAxis(end: max(Double(axis.columns) * SpectrogramTimeAxis.step, position),
                          columns: axis.columns, playbackPosition: position)
    held = updatedHistories(axis: atTap, through: position)
  }

  private var waterfall: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Spectrogram").font(.title3.bold())
          Text("Frequency (Hz, log)").font(.caption).foregroundStyle(.white.opacity(0.8))
        }
        Spacer()
        if playbackAxis == nil { Button {
          if held == nil { freeze() } else { held = nil; selection = nil }
        } label: {
          Image(systemName: held == nil ? "pause.fill" : "play.fill")
            .font(.body).frame(width: 44, height: 44).background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(held == nil ? "Hold spectrum" : "Resume spectrum")
        .disabled(histories[.sound]?.frame == nil && held == nil) }
      }
      ForEach(PlotChannel.allCases, id: \.self) { channel in
        panel(channel, display: displayed[channel] ?? SpectrumHistory())
      }
      HStack {
        let a = displayAxis
        let elapsed = a.playbackPosition != nil || a.filling
        let origin = a.filling ? a.start : 0
        Text(elapsed ? secondsLabel(a.start - origin) : "−\(secondsLabel(a.end - a.start))")
        Spacer()
        Text(elapsed ? secondsLabel((a.start + a.end) / 2 - origin) : "−\(secondsLabel((a.end - a.start) / 2))")
        Spacer()
        Text(elapsed ? secondsLabel(a.end - origin) : "0 s")
      }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.78)).padding(.leading, 40)
      if playbackAxis != nil {
        replayCaption
      } else {
      if let selection, let reading = displayed[selection.channel]?.reading(at: selection.point, unit: selection.channel.reference) {
        Text(selection.channel.rawValue + " · " + reading).font(.caption.monospacedDigit())
      } else if held != nil {
        Text("Tap a band to read its level.").font(.caption)
      } else if playbackAxis == nil {
        if current, let clock {
          Text("Buffer target \(clock.targetReserve, format: .number.precision(.fractionLength(1))) s")
            .font(.caption.monospacedDigit()).accessibilityIdentifier("spectrum-buffer-target")
        } else { Text(liveStatus).font(.caption) }
      }
      if displayed.values.contains(where: { $0.gapColumnCount > 0 }) {
        Text("Gray columns with an amber edge mark missing data.").font(.caption)
      }
      if displayed.values.contains(where: { ($0.map?.shortCount ?? 0) > 0 }) {
        Text("Blue marks show shorter measured intervals.").font(.caption)
      }
      if displayed.values.contains(where: { $0.limitedBandwidth }) {
        Text("Gray bands are outside the recorded bandwidth.").font(.caption)
      }
      }
    }.padding(12).foregroundStyle(.white)
      .background(Color(red: 0.078, green: 0.083, blue: 0.135), in: RoundedRectangle(cornerRadius: 17))
  }

  /// Keep the plot and slider in place while readouts, gap notices and disk status change.
  private var replayCaption: some View {
    let reading = selection.flatMap { s in
      displayed[s.channel]?.reading(at: s.point, unit: s.channel.reference)
    }
    var notes: [String] = []
    if displayed.values.contains(where: { $0.gapColumnCount > 0 }) { notes.append("Amber edges mark missing data.") }
    if displayed.values.contains(where: { ($0.map?.shortCount ?? 0) > 0 }) { notes.append("Blue marks show shorter windows.") }
    if displayed.values.contains(where: { $0.limitedBandwidth }) { notes.append("Gray bands are outside the recorded bandwidth.") }
    let text = replayStatus ?? reading ?? (notes.isEmpty ? "Tap a band to inspect its measured level." : notes.joined(separator: " "))
    return Text(verbatim: "Ag\nAg").font(.caption).hidden().accessibilityHidden(true)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .overlay(alignment: .leading) {
        HStack {
          Text(text).font(.caption.monospacedDigit()).lineLimit(2).accessibilityLabel(text)
          if let retry { Spacer(); Button("Retry", action: retry).frame(minWidth: 44, minHeight: 44) }
        }
      }
  }

  private func panel(_ channel: PlotChannel, display: SpectrumHistory) -> some View {
    let range = display.range ?? FrequencyRange(channel: channel, shared: shared, sampleHz: 16000)
    let signal = display.axis.playbackPosition.map { $0 - (display.frame?.time ?? -.infinity) > 0.25 } == true
      ? nil : channel.displaySpectrum(display.frame)
    let sensorTime = playbackAxis == nil ? display.frame.map { ". Sensor time \(Int($0.time)) s" } ?? "" : ""
    let heading = HStack(spacing: 6) {
      Text(channel.rawValue).font(.headline)
      if playbackAxis != nil {
        Text("16.00 kSa/s").hidden().accessibilityHidden(true)
          .overlay(alignment: .leading) {
            if let signal {
              Text("\((signal.sampleHz/1000).formatted(.number.precision(.fractionLength(1...2)))) kSa/s")
            }
          }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.78))
      } else if let signal {
        Text("\((signal.sampleHz/1000).formatted(.number.precision(.fractionLength(1...2)))) kSa/s")
          .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.78))
      }
    }
    return VStack(alignment: .leading, spacing: 4) {
      ViewThatFits(in: .horizontal) {
        HStack { heading; Spacer(minLength: 8); SpectrumLegend(channel: channel) }
        VStack(alignment: .leading) { heading; SpectrumLegend(channel: channel) }
      }
      HStack(spacing: 6) {
        GeometryReader { geo in
          ForEach(range.ticks, id: \.self) { hz in
            Text(hzLabel(hz)).font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.82)).fixedSize()
              .position(x: geo.size.width/2, y: 7+(geo.size.height-14)*(1-range.fraction(hz)))
          }
        }.frame(width: 34)
        GeometryReader { geo in
          ZStack {
            HeatScale.background
            if let map = display.map {
              SpectrumSurface(map: map, channel: channel, active: scenePhase == .active,
                              clock: held == nil && !reduceMotion && !buffering ? clock : nil, presented: presented)
                .allowsHitTesting(false)
            }
            Canvas { context, size in
              for hz in range.ticks.dropFirst().dropLast() {
                let y = size.height * (1-range.fraction(hz))
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(path, with: .color(.white.opacity(0.14)), style: StrokeStyle(lineWidth: 0.65, dash: [2, 4]))
              }
            }
            if display.range == nil && display.axis.playbackPosition == nil {
              Text(current ? "Waiting for \(channel.rawValue.lowercased()) samples…" : liveStatus).font(.footnote.weight(.medium))
                .padding(9).background(HeatScale.background.opacity(0.92), in: Capsule())
            }
            if display.axis.playbackPosition != nil && display.measuredColumnCount == 0 {
              Text(display.axis.playbackPosition == 0 ? "Play or scrub to see the spectrum" : "No complete window here")
                .font(.footnote.weight(.medium)).padding(9).background(HeatScale.background.opacity(0.92), in: Capsule())
            }
            if let selection {
              let cursor = selection.point
              Path { path in
                let x = cursor.x * geo.size.width
                path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: geo.size.height))
              }.stroke(.white.opacity(0.65), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
            }
            if let cursor = selection?.point, selection?.channel == channel {
              Circle().strokeBorder(.black, lineWidth: 3).frame(width: 14, height: 14)
                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                .position(x: cursor.x * geo.size.width, y: cursor.y * geo.size.height)
            }
          }.frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { event in
              guard display.frame != nil, geo.size.width > 0, geo.size.height > 0 else { return }
              if playbackAxis != nil {
                let fraction = max(0, min(1, event.location.x / geo.size.width))
                let time = display.axis.start + fraction * display.axis.span
                guard time <= display.axis.start + display.axis.viewport(at: display.axis.cursor).revealed else { return }
                inspect?(time, display.axis.inspectionEnd ?? min(display.axis.end, display.axis.cursor))
              } else if held == nil { freeze() }
              selection = Selection(channel: channel, point: CGPoint(x: min(1, max(0, event.location.x / geo.size.width)),
                               y: min(1, max(0, event.location.y / geo.size.height))))
            })
        }.clipShape(RoundedRectangle(cornerRadius: 4))
      }.frame(height: 124)
      .background {
        if StreamTrace.enabled && playbackAxis != nil {
          GeometryReader { geo in
            Color.clear.onChange(of: geo.frame(in: .global), initial: true) { _, rect in
              StreamTrace.log("replay-layout session=\(sessionID?.uuidString ?? "demo") channel=\(channel.rawValue) y=\(rect.minY) h=\(rect.height)")
            }
          }
        }
      }
      .accessibilityElement(children: .ignore).accessibilityLabel("\(channel.rawValue) spectrogram")
      .accessibilityValue("\(timeDescription)\(sensorTime), \(Int(range.low)) to \(Int(range.high)) hertz. Dominant peak \(frequency(signal?.peakHz)). Measured steps \(display.measuredColumnCount), gaps in view \(display.gapColumnCount).")
      .accessibilityIdentifier("spectrogram-" + channel.rawValue.lowercased())
    }
  }

}

struct SpectrumLegend: View {
  let channel: PlotChannel
  var body: some View {
    HStack(spacing: 4) {
      Text("≤\(Int(channel.floor))")
      LinearGradient(colors: HeatScale.colors, startPoint: .leading, endPoint: .trailing)
        .frame(width: 40, height: 5).clipShape(Capsule()).accessibilityHidden(true)
      Text("≥\(Int(channel.ceiling)) \(channel.reference)")
    }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.84))
  }
}
