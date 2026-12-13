import Charts
import SwiftUI

enum WorkspaceTab: Hashable { case live, measurements, sensor }

/// The whole app after setup: Live, Measurements and Sensor.
struct AcquisitionMonitor: View {
  @ObservedObject var link: MonitorLink
  @Binding var settings: Bool
  @Binding var tab: WorkspaceTab
  let openDemo: () -> Void
  let openSetup: (SetupEntry) -> Void
  @EnvironmentObject private var lab: LabStore
  private struct Saved: Identifiable { let id: UUID }
  @State private var saved: Saved?

  @State private var savedInHistory: UUID?
  private var liveVisible: Bool { tab == .live && !settings && saved == nil }

  var body: some View {
    TabView(selection: $tab) {
      LiveScreen(link: link, settings: $settings, visible: liveVisible, openSensor: { tab = .sensor }, updateFirmware: { openSetup(.updateFirmware) })
        .tabItem { Label("Live", systemImage: "waveform.path.ecg") }
        .tag(WorkspaceTab.live)
      NavigationStack {
        MeasurementLibrary(sensorReady: link.ready, openLive: { tab = .live }, openSensor: { tab = .sensor }).toolbar { workspaceToolbar }
      }
      .tabItem { Label("Measurements", systemImage: "list.bullet.rectangle") }
      .tag(WorkspaceTab.measurements)
      NavigationStack {
        SensorScreen(link: link, openDemo: openDemo, openSetup: openSetup).toolbar { workspaceToolbar }
      }
      .tabItem { Label("Sensor", systemImage: "sensor.tag.radiowaves.forward") }
      .tag(WorkspaceTab.sensor)
    }
    // Keep the rolling FFT history warm across tabs. Only Live draws it.
    .onChange(of: liveVisible, initial: true) { _, visible in link.setAnalyzerView(visible ? .live : .otherWorkspaceView) }
    .onDisappear { link.setAnalyzerView(.closed) }
    .safeAreaInset(edge: .top, spacing: 0) {
      if lab.active != nil && tab != .live { LabRecordBanner(lab: lab) { tab = .live } }
      else if let id = savedInHistory, tab != .live, lab.active == nil, lab.sessions.contains(where: { $0.id == id }) {
        HStack {
          Button("Open saved measurement") { savedInHistory = nil; saved = Saved(id: id) }
          Spacer(); Button("Dismiss") { savedInHistory = nil }
        }.font(.subheadline).padding(.horizontal).frame(minHeight: 44).background(.bar)
      }
    }
    .sheet(item: $saved) { item in
      NavigationStack {
        LabDetail(id: item.id)
          .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { saved = nil } } }
      }
    }
    .onChange(of: lab.finished) { _, _ in showSaved() }
    .onChange(of: settings) { _, _ in showSaved() }
    .alert("Storage", isPresented: Binding(get: { lab.problem != nil }, set: { if !$0 { lab.problem = nil } })) { Button("OK") {} } message: { Text(lab.problem ?? "") }
  }

  /// Stop leads straight to the saved measurement.
  private func showSaved() {
    guard !settings, let id = lab.finished else { return }
    lab.finished = nil
    if liveVisible { saved = Saved(id: id) } else { savedInHistory = id }
  }

  private var workspaceToolbar: WorkspaceToolbar {
    WorkspaceToolbar(power: link.sensorPower, connected: link.ready, settings: $settings)
  }
}

private struct WorkspaceToolbar: ToolbarContent {
  let power: SensorBatteryReading
  let connected: Bool
  @Binding var settings: Bool

  var body: some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
      SensorPowerLabel(power: power, connected: connected)
        .font(.subheadline.weight(.medium)).fixedSize()
        .accessibilityIdentifier("workspace-power")
    }
    ToolbarItem(placement: .topBarTrailing) {
      Button { settings = true } label: { Image(systemName: "gearshape") }
        .accessibilityLabel("Settings").accessibilityIdentifier("open-settings")
    }
  }
}

private struct LinkWarningEdge: View, Animatable {
  var strength: Double
  var animatableData: Double {
    get { strength }
    set { strength = newValue }
  }
  var body: some View {
    Canvas { context, size in
      guard strength > 0 else { return }
      let tint = Color(red: 0.96, green: 0.48 - 0.31*strength, blue: 0.12)
      let bounds = CGRect(origin: .zero, size: size)
      let bands = 8, width = (3 + 9*strength)/Double(bands)
      for band in 0..<bands {
        let inset = (Double(band) + 0.5)*width
        let path = Path(roundedRect: bounds.insetBy(dx: inset, dy: inset), cornerRadius: max(0, 16-inset))
        let alpha = strength * 0.75 * pow(1 - Double(band)/Double(bands), 2)
        context.stroke(path, with: .color(tint.opacity(alpha)), lineWidth: width + 0.25)
      }
    }
  }
}

private struct LiveScreen: View {
  @ObservedObject var link: MonitorLink
  @Binding var settings: Bool
  let visible: Bool
  let openSensor: () -> Void
  let updateFirmware: () -> Void
  @AppStorage("monitorAxis") private var axis = 3
  @AppStorage("monitorSpan") private var span = 10
  // Launch arguments may seed the view once. A segmented-control tap always wins.
  @State private var mode = UserDefaults.standard.string(forKey: "liveView") == "spectrum" ? "spectrum" : "levels"
  @State private var reducedDetail = false

  @Environment(\.scenePhase) private var phase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var warning: LinkWarning?
  @State private var edge = 0.0

  var body: some View {
    NavigationStack {
      ScrollViewReader { reader in
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if link.secureCounter != nil && !link.secureMeasurements {
              VStack(alignment: .leading, spacing: 8) {
                Label("PIN verified", systemImage: "checkmark.shield")
                LabeledContent("Test messages received", value: String(link.secureCounter ?? 0))
                  .monospacedDigit()
                Text("This firmware sends one test message per second. Update the sensor to measure sound and vibration.")
                  .font(.subheadline)
                Button("Update sensor firmware", action: updateFirmware).buttonStyle(.borderedProminent)
              }.instrumentTile()
            } else if !link.ready { connectionPrompt }
            if link.ready && link.secureMeasurements {
              if link.measurementEnabled {
                VStack(alignment: .leading, spacing: 6) {
                  TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if link.receivingBothChannels {
                      LabeledContent("Receiving sound and vibration") {
                        Text(link.liveBytesPerSecond / 1000, format: .number.precision(.fractionLength(1))) + Text(" kB/s")
                      }.monospacedDigit()
                    } else {
                      Label(link.streamProgress, systemImage: "waveform")
                    }
                  }
                  Button("Stop live measurement") { link.enableMeasurements(false) }
                    .disabled(link.lab.active != nil)
                }.instrumentTile()
              } else {
                VStack(alignment: .leading, spacing: 8) {
                  Text("Start to use the sensor’s microphone and accelerometer.")
                  Button("Start live measurement") { link.enableMeasurements(true) }.buttonStyle(.borderedProminent)
                }.instrumentTile()
              }
            }
            Picker("View", selection: $mode) {
              Text("Levels").tag("levels")
              Text("Spectrum").tag("spectrum")
            }.pickerStyle(.segmented).disabled(!link.ready).accessibilityIdentifier("live-view")
            // Charts are not built while another tab is on screen.
            if visible && (link.secureCounter == nil || link.measurementEnabled) { if mode == "spectrum" { spectrum } else { levels } }
          }
          .padding(.horizontal, 16).padding(.vertical, 4)
        }
        #if DEBUG
        .task {
          if ProcessInfo.processInfo.arguments.contains("--mm-manual-test") {
            await checkDisconnectOnHardware(reader)
          }
        }
        #endif
      }
      .background(Color(uiColor: .systemGroupedBackground))
      .overlay { LinkWarningEdge(strength: edge).allowsHitTesting(false).accessibilityHidden(true) }
      .safeAreaInset(edge: .top, spacing: 0) {
        if let warning {
          let text = warning.reason.rawValue
          Label { Text(text) + Text(" · ") + Text(warning.seconds, format: .number.precision(.fractionLength(1))) + Text(" s buffered") }
            icon: { Image(systemName: "antenna.radiowaves.left.and.right") }
            .font(.footnote.weight(.semibold).monospacedDigit()).frame(maxWidth: .infinity)
            .padding(.vertical, 6).background(.regularMaterial)
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(text))
            .accessibilityValue(Text(warning.seconds, format: .number.precision(.fractionLength(1))) + Text(" seconds buffered"))
            .accessibilityIdentifier("link-warning")
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) { RecordControl(link: link) }
      .navigationTitle("Live").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        WorkspaceToolbar(power: link.sensorPower, connected: link.ready, settings: $settings)
      }
    }
    .onChange(of: mode) { _, selected in UserDefaults.standard.set(selected, forKey: "liveView") }
    .environment(\.reducedLiveDetail, link.playbackStyle == .responsive && reducedDetail)
    .task(id: visible && !settings && phase == .active && (link.ready && link.liveSupported || link.spectra.draining)) {
      warning = nil; edge = 0; reducedDetail = false
      guard visible, !settings, phase == .active, link.ready && link.liveSupported || link.spectra.draining else { return }
      let motion = PhoneMotion()
      motion.start()
      defer { motion.stop() }
      var budget = LiveDisplayBudget()
      var armed = link.spectra.draining, nextUpdate = 0.0
      while !Task.isCancelled {
        let now = SpectrumPlayhead.now, moving = motion.walking(at: now)
        let process = ProcessInfo.processInfo
        budget.observe(at: now, constrained: process.isLowPowerModeEnabled || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
        if reducedDetail != budget.reduced {
          reducedDetail = budget.reduced
          StreamTrace.log("display reduced=\(reducedDetail)")
        }
        if now >= nextUpdate {
          nextUpdate = now + 0.2
          if let clock = link.spectra.clock {
            if !armed && now >= clock.started && link.spectra.current && link.spectra.frames.contains(where: { $0.vibration != nil }) { armed = true }
          } else { armed = false }
          let next = link.warning(at: now, moving: moving, spectrum: mode == "spectrum", spectrumArmed: armed)
          if next?.reason != warning?.reason {
            StreamTrace.log("health-banner view=\(mode) warning=\(next?.reason.rawValue ?? "none")")
          }
          if next != nil || warning != nil { warning = next }
          let target = next?.strength ?? 0
          if abs(edge - target) > 0.01 || target == 0 && edge != 0 {
            withAnimation(reduceMotion ? nil : .easeOut(duration: target > edge ? 0.25 : 0.7)) { edge = target }
          }
        }
        do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
      }
    }
    #if DEBUG
    .task {
      if ProcessInfo.processInfo.arguments.contains("--mm-live-switch-test") {
        await checkSwitchOnHardware()
      }
    }
    #endif
  }

  private var connectionPrompt: some View {
    let title: String = switch link.connection {
    case "Disconnected": "No sensor connected"
    case "Searching": "Searching for sensors"
    case "Reconnecting", "Waiting for device": "Waiting for your sensor"
    case "Error": "Sensor connection failed"
    case "Bluetooth unavailable": "Bluetooth is unavailable"
    case "Waiting for Bluetooth": "No sensor connected"
    default: link.connection
    }
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Label(title, systemImage: "antenna.radiowaves.left.and.right")
          .font(.subheadline).accessibilityIdentifier("connection-prompt")
        Spacer()
        Button("Sensor", action: openSensor)
          .font(.subheadline.weight(.medium)).frame(minHeight: 44)
          .accessibilityIdentifier("open-sensor")
      }
      if link.connection == "Error", !link.feedback.isEmpty {
        Text(link.feedback).font(.footnote).foregroundStyle(.secondary)
      }
    }.instrumentTile()
  }

  @ViewBuilder private var levels: some View {
    if link.levelsActive || (!link.ready && link.monitorSeries.latest != nil) {
      FastMonitorPanel(series: link.monitorSeries, connected: link.ready, axis: selectedAxis, span: span)
    } else if link.ready || !link.measurements.isEmpty {
      WindowNotice(receivedAt: link.measurementReceivedAt, connected: link.ready,
                   flags: link.measurements.last?.flags ?? 0, staleAfter: 3)
      LevelPanels { forOneSecond(.vibration); forOneSecond(.sound) }
    } else {
      Text("Sound and vibration levels appear here when a sensor is connected.")
        .font(.subheadline).foregroundStyle(.secondary).instrumentTile()
    }
  }

  @ViewBuilder private var spectrum: some View {
    if link.ready && !link.liveSupported {
      Text("This sensor’s firmware does not send spectra. Update it on the Sensor tab.")
        .font(.subheadline).foregroundStyle(.secondary).instrumentTile()
    } else if link.ready || link.spectra.frames.last != nil {
      AnalyzerInstrument(liveStatus: link.liveStatus, liveDropCount: link.liveDropCount, spectra: link.spectra)
    } else {
      Text("The spectrum appears here when a sensor is connected.")
        .font(.subheadline).foregroundStyle(.secondary).instrumentTile()
    }
  }

  private var selectedAxis: Int { min(3, max(0, axis)) }

  private func forOneSecond(_ channel: PlotChannel) -> some View {
    let index = channel == .sound ? 4 : selectedAxis
    let samples = link.measurements
    let end = samples.last?.centre ?? 0
    return SignalCard(channel: channel, axis: selectedAxis, window: "1 s", value: samples.last?.value(index)) {
      BufferedTrend(channel: channel, span: span, clock: link.slowClock, position: end, latest: end) { interval in
        var previous: Measurement?
        return samples.compactMap { m in
          guard interval.contains(m.centre) else { return nil }
          let continuous = previous.map { $0.boot == m.boot && $0.segment == m.segment && m.seq == $0.seq &+ 1 } ?? false
          previous = m
          return TrendSample(time: m.centre, level: m.value(index), continues: continuous)
        }
      }.id("\(samples.last?.boot ?? 0)/\(index)")
    }.id(channel == .vibration ? "vibration-chart" : "sound-chart")
  }
}

/// One control starts and stops a recording. Readiness is checked here, not on a preparation screen.
private struct RecordControl: View {
  @ObservedObject var link: MonitorLink
  @EnvironmentObject private var lab: LabStore
  @AppStorage("backgroundRecordingNoticeSeen") private var noticeSeen = false
  @State private var notice = false
  @State private var preparing = false
  @State private var problem: String?

  var body: some View {
    VStack(spacing: 6) {
      if let problem {
        Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
          .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("record-problem")
      }
      if let s = lab.active {
        if let note = note(for: s) { Text(note).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
        Button { lab.stop() } label: {
          HStack {
            Image(systemName: "stop.fill")
            Text(s.state == .finalizing ? "Saving…" : "Stop")
            Spacer()
            Text(labTime(s.duration)).monospacedDigit()
          }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
        .disabled(s.state == .finalizing)
        .accessibilityIdentifier("record-stop")
        .accessibilityLabel(s.state == .finalizing ? "Saving measurement" : "Stop recording")
        .accessibilityValue(labTime(s.duration))
      } else if preparing {
        Button { preparing = false } label: {
          HStack { ProgressView().tint(.white); Text("Preparing…"); Spacer(); Text("Cancel") }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).tint(.gray).controlSize(.large)
        .accessibilityIdentifier("record-preparing").accessibilityLabel("Preparing to record. Cancel")
      } else {
        Button(action: tapRecord) {
          Label("Record", systemImage: "record.circle").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
        .disabled(!link.ready || !lab.loaded)
        .accessibilityIdentifier("record-start")
        .accessibilityHint(link.ready ? "Starts recording sound and vibration" : "Connect a sensor first")
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
    .alert("Recordings include sound", isPresented: $notice) {
      Button("Record") { noticeSeen = true; begin() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Record saves sound and vibration from your sensor, including nearby speech. Recording continues when you lock your iPhone or switch apps. Tap Stop to finish. Data stays on this iPhone until you export it.")
    }
    .task(id: preparing) {
      guard preparing else { return }
      // Raw samples start about a second and a half after they are requested.
      for _ in 0..<80 {
        if link.labChannelReady(0) && link.labChannelReady(1) { start(); return }
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
      preparing = false
      problem = link.ready ? "The sensor is not sending raw samples. Check the connection and try again." : "The sensor disconnected."
    }
    .onChange(of: link.ready) { _, ready in if !ready && preparing { preparing = false; problem = "The sensor disconnected." } }
  }

  private func note(for s: LabSession) -> String? {
    if s.state == .interrupted { return "Waiting for the sensor. Data will continue in a new segment, or stop to save now." }
    if link.liveStatus == "No recent samples" { return "Waiting for sensor packets…" }
    if s.interruptions > 0 || s.invalidPackets > 0 || s.channels.contains(where: { $0.gaps > 0 || $0.clipped > 0 }) {
      return "Gaps or clipping detected in this recording."
    }
    return nil
  }
  private func tapRecord() {
    problem = nil
    if noticeSeen { begin() } else { notice = true }
  }
  private func begin() {
    guard lab.active == nil, link.ready else { return }
    guard link.liveSupported, link.labSensor?.range == 4 else {
      problem = "This sensor cannot record raw data. Update its firmware on the Sensor tab."; return
    }
    guard ((try? LabFiles.available(lab.root)) ?? 0) > 8_000_000 else {
      problem = "Free at least 8 MB on this iPhone to record."; return
    }
    if link.secureMeasurements { link.enableMeasurements(true) }
    if link.labChannelReady(0) && link.labChannelReady(1) { start() } else { preparing = true }
  }
  private func start() {
    preparing = false
    guard lab.active == nil, let sensor = link.labSensor else { return }
    do { try lab.start(LabSession(title: "Quick recording", sensor: sensor)) }
    catch { problem = error.localizedDescription }
  }
}

private struct WindowNotice: View {
  let receivedAt: Date?
  let connected: Bool
  let flags: Int
  let staleAfter: Double

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      if let receivedAt {
        let age = max(0, context.date.timeIntervalSince(receivedAt))
        if !connected || age >= staleAfter {
          Label("Last reading · \(Int(age)) s ago", systemImage: "clock")
        } else if flags != 0 {
          let reasons = ["Sound unavailable", "Vibration unavailable", "Gap in sound", "Gap in vibration", "Sound clipped", "Vibration clipped"]
          Label(reasons.indices.filter { flags & (1 << $0) != 0 }.map { reasons[$0] }.joined(separator: " · "),
                systemImage: "exclamationmark.triangle")
        }
      } else if connected {
        Label("Waiting for measurements", systemImage: "clock")
      }
    }.font(.caption).foregroundStyle(.secondary)
  }
}

struct LevelPanels<Content: View>: View {
  @Environment(\.dynamicTypeSize) private var typeSize
  @ViewBuilder let content: () -> Content
  var body: some View {
    let layout = typeSize > .large ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
    layout { content() }
  }
}

struct SignalCard<Plot: View>: View {
  let channel: PlotChannel
  let axis: Int
  let window: String
  let value: Double?
  @ViewBuilder let plot: () -> Plot
  @Environment(\.dynamicTypeSize) private var typeSize

  private var caption: String {
    let scope = channel == .sound ? "" : (axis == 3 ? "Total" : ["X axis", "Y axis", "Z axis"][axis]) + " · "
    return scope + window + " RMS"
  }
  private var heading: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 7) {
        Image(systemName: channel.symbol).foregroundStyle(channel.tint).accessibilityHidden(true)
        Text(channel.rawValue)
      }.font(.headline)
      Text(caption).font(.caption).foregroundStyle(.secondary)
    }
  }
  private var reading: some View {
    HStack(alignment: .firstTextBaseline, spacing: 5) {
      Text(channel.levelText(value)).font(.title2.weight(.semibold).monospacedDigit())
      Text(channel.unit).font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }
    .lineLimit(1).minimumScaleFactor(0.75)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(channel == .vibration ? "Vibration RMS · " + ["X axis", "Y axis", "Z axis", "Total"][axis] : "Sound RMS")
    .accessibilityValue(value == nil ? "Unavailable" : channel.levelText(value) + " " + channel.unit)
    .accessibilityIdentifier(channel == .vibration ? "vibration-reading" : "sound-reading")
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if typeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 6) { heading; reading }
      } else {
        ViewThatFits(in: .horizontal) {
          HStack(alignment: .center) { heading.fixedSize(); Spacer(minLength: 10); reading }
          VStack(alignment: .leading, spacing: 4) { heading; reading }
        }
      }
      plot()
    }.instrumentTile()
  }
}

private struct FastMonitorPanel: View {
  @ObservedObject var series: MonitorSeries
  let connected: Bool
  let axis, span: Int
  #if DEBUG
  @State private var displayed = 0
  @State private var readouts = 0
  @State private var lastAudit = Date.distantPast
  @State private var captured = false
  #endif

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      WindowNotice(receivedAt: series.lastReceived, connected: connected,
                   flags: Int(series.latest?.flags ?? 0), staleAfter: 1)
      LevelPanels { card(.vibration); card(.sound) }
      if let clock = series.clock {
        Text("Live readings · buffer target \(clock.targetReserve, format: .number.precision(.fractionLength(1))) s")
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
    }
    #if DEBUG
    .onChange(of: series.readout?.tick) { _, _ in
      if MonitorLink.bench { readouts += 1 }
    }
    .onChange(of: series.latest?.tick) { _, _ in
      guard ProcessInfo.processInfo.arguments.contains("--mm-monitor-bench") else { return }
      displayed += 1
      if Date().timeIntervalSince(lastAudit) >= 1 {
        lastAudit = Date()
        let msg = "MMMONVIEW t=\(lastAudit.timeIntervalSince1970) displayed=\(displayed) received=\(series.received) readouts=\(readouts)\n"
        FileHandle.standardOutput.write(Data(msg.utf8))
      }
      if !captured && displayed >= 275 {
        captured = true
        Task { @MainActor in
          await Task.yield()
          saveMonitorScreenshot("mechmote-hardware-monitor.png")
        }
      }
    }
    #endif
  }

  private func card(_ channel: PlotChannel) -> some View {
    let index = channel == .sound ? 4 : axis
    return SignalCard(channel: channel, axis: axis, window: "40 ms", value: series.readout?.value(index)) {
      let end = series.latest?.centre ?? 0
      BufferedTrend(channel: channel, span: span, clock: series.clock, position: end, latest: end) { interval in
        series.samples(in: interval, axis: index)
      }.id("\(series.latest?.boot ?? 0)/\(index)")
    }.id(channel == .vibration ? "vibration-chart" : "sound-chart")
  }
}

struct StatisticsTile: View {
  let memory: StatisticsMemory
  let current: Bool
  @Environment(\.dynamicTypeSize) private var typeSize

  private func duration(_ seconds: UInt32) -> String {
    Duration.seconds(Int64(seconds)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
  }
  @ViewBuilder private func row(_ channel: PlotChannel, _ summary: SensorStatistics.Channel) -> some View {
    let name = channel.rawValue + " · " + channel.unit
    let overall = channel.levelText(summary.count > 0 ? summary.rms : nil)
    let highest = channel.levelText(summary.count > 0 ? summary.highest : nil)
    if typeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: 4) {
        Text(name).font(.subheadline.weight(.semibold))
        Text("Overall RMS · " + overall)
        Text("Max 1 s RMS · " + highest)
      }
    } else {
      GridRow {
        Text(name)
        Text(overall)
        Text(highest)
      }
    }
  }
  private func table(_ s: SensorStatistics) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
      if !typeSize.isAccessibilitySize {
        GridRow { Color.clear.frame(height: 1); Text("Overall RMS").gridColumnAlignment(.trailing); Text("Max 1 s RMS").gridColumnAlignment(.trailing) }
          .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
      }
      row(.vibration, s.vibration)
      row(.sound, s.sound)
    }.font(.subheadline.monospacedDigit())
  }

  var body: some View {
    let s = memory.current
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("Sensor memory", systemImage: "memorychip").font(.headline).layoutPriority(1)
        Spacer()
        Text(duration(s.seconds)).font(.subheadline.weight(.semibold).monospacedDigit())
          .accessibilityLabel("Measured duration " + duration(s.seconds))
      }
      table(s)
      if s.sound.count != s.seconds || s.vibration.count != s.seconds {
        Text("Valid seconds · vibration \(s.vibration.count) / \(s.seconds) · sound \(s.sound.count) / \(s.seconds)")
          .font(.caption2).foregroundStyle(.secondary)
      }
      if !current {
        Text("Saved on this iPhone · " + s.receivedAt.formatted(date: .abbreviated, time: .shortened))
          .font(.caption).foregroundStyle(.secondary)
      } else if !s.persistent {
        Text("Sensor flash unavailable · current boot only").font(.caption).foregroundStyle(.orange)
      }
      if let old = memory.previous {
        DisclosureGroup("Previous saved period") {
          VStack(alignment: .leading, spacing: 6) {
            Text(duration(old.seconds) + " · " + old.receivedAt.formatted(date: .abbreviated, time: .shortened))
              .foregroundStyle(.secondary)
            table(old)
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.font(.caption)
      }
    }.instrumentTile()
  }
}

extension View {
  func instrumentTile() -> some View {
    padding(14).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
  }
}

#if DEBUG
@MainActor func saveMonitorScreenshot(_ name: String) {
  guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
    .compactMap(\.keyWindow).first,
    let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
  else { return }
  let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
  }
  do {
    if let png = image.pngData() { try png.write(to: folder.appendingPathComponent(name), options: .atomic) }
  } catch { print("MechMote screenshot failed: \(error.localizedDescription)") }
}
  extension LiveScreen {
    @MainActor fileprivate func checkSwitchOnHardware() async {
      func log(_ text: String) {
        FileHandle.standardOutput.write(Data(("MMBENCH live_switch " + text + "\n").utf8))
      }
      func firstPair(after time: Double = -1) async -> AnalyzerSnapshot? {
        for _ in 0..<350 {
          if link.ready, let frame = link.spectra.live, frame.time > time,
             frame.sound != nil, frame.vibration != nil { return frame }
          try? await Task.sleep(nanoseconds: 100_000_000)
          if Task.isCancelled { return nil }
        }
        return nil
      }
      link.setAnalyzerView(.live)
      guard let initial = await firstPair(), let last = await firstPair(after: initial.time + 2) else {
        log("pass=false stage=on_demand"); return
      }
      link.setAnalyzerView(.otherWorkspaceView)
      let fast = link.monitorSeries.received
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      guard !Task.isCancelled else { return }
      let advanced = (link.spectra.live?.time ?? last.time) - last.time > 2
      let received = link.monitorSeries.received - fast
      link.setAnalyzerView(.live)
      let resumed = await firstPair(after: last.time)
      log("pass=\(advanced && received >= 40 && resumed != nil) history_advanced=\(advanced) fast_windows=\(received)")
    }

    @MainActor fileprivate func checkDisconnectOnHardware(_ reader: ScrollViewProxy) async {
      func waitFor(_ seconds: Int, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<(seconds * 10) {
          if condition() { return true }
          try? await Task.sleep(nanoseconds: 100_000_000)
          if Task.isCancelled { return false }
        }
        return condition()
      }
      func write(_ message: String) {
        FileHandle.standardOutput.write(Data(("MMMANUAL " + message + "\n").utf8))
      }
      guard
        await waitFor(35, { link.ready && link.measurements.count >= 12 && link.validAt != nil })
      else {
        write("initial_connection_failed")
        return
      }
      saveMonitorScreenshot("mechmote-hardware-monitor.png")
      reader.scrollTo("vibration-chart", anchor: .top)
      try? await Task.sleep(nanoseconds: 750_000_000)
      saveMonitorScreenshot("mechmote-hardware-trends.png")
      let last = link.measurements.last?.id
      let preferred = UserDefaults.standard.string(forKey: "lastSensorID").flatMap(
        UUID.init(uuidString:))
      // Invoke exactly the actions used by the three monitor buttons on this physical phone.
      link.disconnect()
      let unexpectedlyActive = await waitFor(
        7, { link.ready || link.connection != "Disconnected" || link.measurements.last?.id != last }
      )
      write("manual_hold_pass=\(!unexpectedlyActive)")
      link.browse()
      guard await waitFor(12, { link.candidates.contains(where: { $0.id == preferred }) }),
        let choice = link.candidates.first(where: { $0.id == preferred })
      else {
        write("rescan_failed")
        return
      }
      link.select(choice)
      let resumed = await waitFor(
        20,
        { link.ready && link.measurements.last?.id != last && link.measurements.last?.flags == 0 })
      write("selected_sensor_resumed=\(resumed)")
    }
  }
#endif
