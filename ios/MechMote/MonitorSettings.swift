import SwiftUI

extension PlotChannel {
  var symbol: String { self == .sound ? "waveform" : "wave.3.right" }
  var tint: Color { self == .sound ? .teal : Self.vibrationColor }
  private static let vibrationColor = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? UIColor(red: 0.73, green: 0.66, blue: 1, alpha: 1) : .systemIndigo
  })
  var reference: String { self == .sound ? "dBFS" : "dB re 1 m/s²" }
  var floor: Float { self == .sound ? -100 : -80 }
  var ceiling: Float { self == .sound ? -10 : 10 }
  func displaySpectrum(_ frame: AnalyzerSnapshot?) -> AnalyzerSpectrum? {
    self == .sound ? (frame?.sound ?? frame?.shortSound) : (frame?.vibration ?? frame?.shortVibration)
  }
}

/// Shared by the three workspace tabs. Advanced controls expand in place.
struct MonitorSettings: View {
  @ObservedObject var link: MonitorLink
  let openSetup: (SetupEntry) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var confirmReset = false
  @State private var advanced = false
  @AppStorage("monitorAxis") private var axis = 3
  @AppStorage("monitorSpan") private var span = 10
  @AppStorage("rememberNextSensor") private var rememberNext = true
  @AppStorage("keepAnalyzerAwake") private var keepAwake = true
  #if DEBUG
  @AppStorage("analyzerSharedBand") private var sharedBand = false
  #endif

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SensorConnectionOptions(remember: Binding(get: { link.ready ? link.remembersCurrent : rememberNext }, set: { enabled in
            rememberNext = enabled
            link.rememberCurrent(enabled)
          }), automatic: $link.autoReconnect, rememberLabel: "Remember this sensor")
        } header: { Text("Connection") } footer: {
          Text("A remembered sensor reconnects by itself when it is powered and nearby.")
        }
        Section("Display") {
          Toggle("Keep screen awake in Live", isOn: $keepAwake)
        }
        Section {
          DisclosureGroup("Advanced", isExpanded: $advanced) {
            Picker("Live playback", selection: $link.playbackStyle) {
              Text("Responsive").tag(LivePlaybackStyle.responsive)
              Text("Buffered").tag(LivePlaybackStyle.buffered)
            }
            Picker("Audio transfer", selection: Binding(get: { link.livePolicy }, set: link.setLivePolicy)) {
              Text("Full bandwidth · 16 kHz").tag(1)
              Text("Adaptive").tag(0)
              #if DEBUG
              Text("8 kHz").tag(2)
              Text("4 kHz").tag(4)
              Text("2 kHz").tag(8)
              #else
              if [2, 4, 8].contains(link.livePolicy) { Text("\(16 / link.livePolicy) kHz").tag(link.livePolicy) }
              #endif
            }
            Picker("Vibration axis", selection: $axis) {
              Text("Total").tag(3)
              Text("X axis").tag(0)
              Text("Y axis").tag(1)
              Text("Z axis").tag(2)
            }
            Picker("Levels time range", selection: $span) {
              Text("10 s").tag(10)
              Text("60 s").tag(60)
              Text("5 min").tag(300)
            }
          }
          .pickerStyle(.menu)
        } footer: {
          if advanced {
            Text("Buffered playback smooths delays. Adaptive audio can lower the recorded bandwidth on a weak connection.")
          }
        }
        Section {
          Button { openSetup(.welcome) } label: { Label("Setup guide", systemImage: "questionmark.circle") }
            .accessibilityIdentifier("settings-setup")
        }
        Section {
          Button("Restart onboarding and erase data…", role: .destructive) { confirmReset = true }
            .accessibilityIdentifier("settings-delete-all")
        } footer: {
          Text("MechMote \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
        }
        #if DEBUG
        Section("Development build only") {
          Toggle("Limit spectra to 20–180 Hz", isOn: $sharedBand)
          Toggle("Experimental deviation notifications", isOn: Binding(get: { link.alertsEnabled }, set: link.setAlerts))
          Button("Clear live charts") { link.clearGraph() }
        }
        #endif
      }
      .safeAreaInset(edge: .top, spacing: 0) { LabRecordingNotice(lab: link.lab) }
      .modifier(ResetAppConfirmation(presented: $confirmReset))
      .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          SensorPowerLabel(power: link.sensorPower, connected: link.ready)
            .font(.subheadline.weight(.medium)).accessibilityIdentifier("settings-power")
        }
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
      }
    }
  }
}

/// Plain text for a support request. It replaces the diagnostic screens of earlier versions.
enum SensorDiagnostics {
  static func text(_ link: MonitorLink) -> String {
    let bundle = Bundle.main
    var lines = ["MechMote \(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")) · iOS \(UIDevice.current.systemVersion)",
                 "Sensor: \(link.sensorName) · \(link.connection)"]
    if let date = link.lastConnection { lines.append("Last connection: \(date.formatted(.iso8601))") }
    if let date = link.measurementReceivedAt { lines.append("Last data: \(date.formatted(.iso8601))") }
    if let rssi = link.rssi { lines.append("Signal strength: \(rssi) dBm") }
    if let info = link.info {
      lines.append("Firmware \(info.version) · microphone \(info.audioHz) Hz · accelerometer \(info.imuHz) Hz · ±\(info.range) g · gain \(info.gain)")
      if info.managesAudioQueue { lines.append("Audio queue managed by sensor") }
      if info.supportsPackedPCM { lines.append("Packed PCM supported by sensor") }
    }
    if let s = link.status {
      lines.append("Boot \(s.boot) · uptime \(s.uptime) s · microphone/IMU \(s.mask & 1 == 1 ? "on" : "off")/\(s.mask & 2 == 2 ? "on" : "off")")
      lines.append("Gap events mic/IMU \(s.micGaps)/\(s.imuGaps) · FIFO overruns \(s.fifo) · invalid windows \(s.invalid) · device BLE drops \(s.txLoss)")
    }
    if let d = link.details {
      lines.append("Clipped samples mic/IMU \(d.micClip)/\(d.imuClip) · dropped PCM blocks \(d.micDrops) · IMU bus errors \(d.busErrors) · USB drops \(d.usbDrops)")
    }
    lines.append("1 s windows missing/incomplete \(link.missingWindows)/\(link.partialWindows) · 40 ms windows received/missing/flagged \(link.monitorSeries.received)/\(link.monitorSeries.lost)/\(link.monitorSeries.invalid)")
    lines.append("Stream: \(link.liveStatus)" + (link.appliedPolicy.map { " · audio " + ($0 == 0 ? "automatic" : "\(16 / $0) kHz") } ?? ""))
    if let rx = link.liveReception {
      lines.append(String(format: "Payload %.1f kB/s · discontinuities %d · paired spectra %.1f/s", link.liveBytesPerSecond / 1000, link.liveDropCount, rx.completeSpectraPerSecond))
      lines.append("Missing native samples mic/IMU \(rx.missingNativeSamples.map(String.init).joined(separator: "/")) · clipped packets \(rx.clippedPackets.map(String.init).joined(separator: "/")) · phone queue drops \(rx.phoneDrops) · invalid packets \(rx.invalidPackets)")
    }
    if !link.feedback.isEmpty { lines.append("Message: \(link.feedback)") }
    if !link.connectionLog.isEmpty { lines.append("Connection log:"); lines += link.connectionLog.suffix(20) }
    return lines.joined(separator: "\n")
  }
}

struct HistoryShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
