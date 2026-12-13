import SwiftUI

struct SensorPowerLabel: View {
  let power: SensorBatteryReading
  var connected = true
  var detailed = false

  var body: some View {
    if !connected || power.source == .unknown {
      HStack(spacing: 4) {
        Image(systemName: "battery.0percent")
        Text(verbatim: "—")
      }
      .foregroundStyle(.secondary)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Sensor battery")
      .accessibilityValue(connected ? Text("Unavailable") : Text("Sensor disconnected"))
    } else if let percent = power.percent, let mv = power.source.millivolts {
      let iconLevel = min(100, ((percent + 12) / 25) * 25)
      HStack(spacing: 4) {
        Image(systemName: "battery.\(iconLevel)percent")
          .foregroundStyle(power.source.indicatesCharging ? Color.green : percent <= 15 ? .orange : .secondary)
          .overlay {
            if power.source.indicatesCharging {
              // Center inside the battery body, excluding the terminal on the right.
              GeometryReader { icon in
                Image(systemName: "bolt.fill").resizable().scaledToFit()
                  .foregroundStyle(.primary)
                  .frame(width: icon.size.width * 0.36, height: icon.size.height * 0.94)
                  .position(x: icon.size.width * 0.47, y: icon.size.height / 2)
              }
            }
          }
        Text(Double(percent) / 100, format: .percent)
        if detailed { Text(Double(mv) / 1000, format: .number.precision(.fractionLength(2))) + Text(" V") }
      }
      .monospacedDigit()
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(power.source.indicatesCharging ? Text("Sensor battery charging") : Text("Sensor battery"))
      .accessibilityValue(detailed ? "Approximately \(percent) percent, \(Double(mv) / 1000, specifier: "%.2f") volts" : "Approximately \(percent) percent")
    } else if power.source == .usb {
      HStack(spacing: 4) {
        Image(systemName: "powerplug")
        if detailed { Text("Level unavailable on USB") } else { Text(verbatim: "—") }
      }
      .foregroundStyle(.secondary)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Sensor powered by USB")
      .accessibilityValue("Battery level unavailable")
    }
  }
}

/// Everything about the sensor in three blocks: its connection, what it remembers, and the device itself.
struct SensorScreen: View {
  @ObservedObject var link: MonitorLink
  let openDemo: () -> Void
  let openSetup: (SetupEntry) -> Void
  @AppStorage("rememberNextSensor") private var rememberNext = true
  @State private var confirmForget = false
  @State private var copied = false

  private var connecting: Bool {
    ["Connecting", "Reconnecting", "Discovering", "Subscribing", "Waiting for device", "Searching"].contains(link.connection)
  }

  var body: some View {
    List {
      Section("Sensor") {
        Group {
          if let message = link.bluetoothMessage {
            VStack(alignment: .leading, spacing: 3) {
              Text(link.sensorName)
              Text(message).font(.subheadline).foregroundStyle(.secondary)
            }
          } else {
            LabeledContent(link.sensorName, value: state)
          }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(link.sensorName + " connection")
        .accessibilityValue(link.connection).accessibilityHint(link.bluetoothMessage ?? "")
        .accessibilityIdentifier("sensor-state")
        if link.ready {
          LabeledContent("Battery") {
            if link.sensorPower.source != .unknown { SensorPowerLabel(power: link.sensorPower, detailed: true) }
            else if link.supportsPower { Text("Unavailable").foregroundStyle(.secondary) }
            else { Text("This firmware does not report battery status.").font(.subheadline).foregroundStyle(.secondary) }
          }
          .accessibilityIdentifier("sensor-power")
          if case .usbWithBattery = link.sensorPower.source {
            Text("USB connected · charge indicator inactive").font(.footnote).foregroundStyle(.secondary)
          } else if link.sensorPower.source == .usb {
            Text(link.supportsChargeStatus
                 ? "If a battery is fitted, unplug USB until a percentage appears, then reconnect."
                 : "This firmware reports voltage only when USB is unplugged.")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }
        // One action at a time, chosen by the state of the connection.
        if link.ready {
          Button("Disconnect", role: .destructive) { link.disconnect() }.accessibilityIdentifier("sensor-action")
        } else if link.needsPairingRepair && link.bluetoothMessage == nil {
          Text(link.pairingInstructions).font(.subheadline)
          Button("Find sensor again") { link.browse() }.accessibilityIdentifier("sensor-action")
        } else if connecting {
          Button("Cancel") { link.disconnect() }.accessibilityIdentifier("sensor-action")
          if link.connection == "Waiting for device" || link.connection == "Reconnecting" {
            Button("Find another sensor") { link.browse() }
          }
        } else if link.bluetoothMessage == nil {
          if link.rememberedID != nil { Button("Reconnect") { link.reconnectNow() }.accessibilityIdentifier("sensor-action") }
          else { Button("Find sensor") { link.browse() }.accessibilityIdentifier("sensor-action") }
        }
        if link.connection == "Searching" {
          SensorChoices(link: link, automatic: link.autoReconnect && rememberNext,
                        target: link.rememberedID, identifierPrefix: "sensor-choice-") { unit in
            link.select(unit, remember: rememberNext)
          }
          if link.candidates.isEmpty { Text("Power the sensor through USB-C and keep it nearby.").font(.footnote).foregroundStyle(.secondary) }
        }
        if !link.needsPairingRepair && !link.feedback.isEmpty { Text(link.feedback).font(.footnote).foregroundStyle(.secondary) }
      }

      Section("Sensor memory") {
        if let memory = link.statistics {
          StatisticsTile(memory: memory, current: link.statsCurrent)
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        } else {
          Text("The sensor keeps a running summary while it has power. It appears here after the first connection.")
            .font(.subheadline).foregroundStyle(.secondary)
        }
        NavigationLink { SensorHistory(link: link) } label: { Label("Events and export", systemImage: "clock.arrow.circlepath") }
          .accessibilityIdentifier("sensor-history")
      }

      Section("Device") {
        if let info = link.info { LabeledContent("Firmware", value: info.version) }
        Button { openSetup(.firmware) } label: { Label("Install or update firmware", systemImage: "cable.connector") }
          .accessibilityIdentifier("sensor-firmware")
        if link.rememberedID != nil {
          Button(role: .destructive) { confirmForget = true } label: { Label("Forget this sensor", systemImage: "xmark.circle") }
            .confirmationDialog("Forget this sensor?", isPresented: $confirmForget, titleVisibility: .visible) {
              Button("Forget sensor", role: .destructive) { link.forgetDevice() }
            } message: { Text("MechMote will stop reconnecting to it. Its measurements stay on this iPhone.") }
        }
        Button(action: openDemo) { Label("Try demo", systemImage: "play.rectangle") }
          .accessibilityIdentifier("sensor-demo")
        Button {
          UIPasteboard.general.string = SensorDiagnostics.text(link)
          copied = true
        } label: { Label(copied ? "Diagnostics copied" : "Copy diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc") }
          .accessibilityIdentifier("sensor-diagnostics")
        #if DEBUG
        NavigationLink("Diagnostics (development build)") { DiagnosticsText(link: link) }
        #endif
      }
    }
    .navigationTitle("Sensor").navigationBarTitleDisplayMode(.inline)
    .task(id: copied) {
      guard copied else { return }
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      copied = false
    }
  }

  private var state: String {
    switch link.connection {
    case "Waiting for Bluetooth", "Disconnected": "Not connected"
    case "Waiting for device", "Reconnecting": "Waiting for sensor"
    case "Discovering", "Subscribing": "Connecting"
    case "Error": "Connection failed"
    default: link.connection
    }
  }
}

#if DEBUG
private struct DiagnosticsText: View {
  @ObservedObject var link: MonitorLink
  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { _ in
      ScrollView {
        Text(SensorDiagnostics.text(link)).font(.footnote.monospaced())
          .frame(maxWidth: .infinity, alignment: .leading).padding().textSelection(.enabled)
      }
    }.navigationTitle("Diagnostics")
  }
}
#endif

/// What the sensor recorded on its own: its running summary and its event journal.
struct SensorHistory: View {
  @ObservedObject var link: MonitorLink
  private struct ExportFile: Identifiable {
    let url: URL
    var id: URL { url }
  }
  @State private var exportFile: ExportFile?
  @State private var confirmPeriod = false
  @State private var confirmClock = false

  var body: some View {
    List {
      if link.statistics != nil || link.info?.supportsStatistics == true {
        Section {
          Button("Start new summary period") { confirmPeriod = true }
            .disabled(!link.canResetStatistics)
            .confirmationDialog("Start a new summary period on this sensor?", isPresented: $confirmPeriod, titleVisibility: .visible) {
              Button("Start new period") { link.startNewPeriod() }
              Button("Cancel", role: .cancel) {}
            } message: { Text("The iPhone keeps the previous summary. Changing the sensor’s stored period uses a protected command. iOS may ask to pair.") }
          if !link.statsMessage.isEmpty { Text(link.statsMessage).font(.footnote).foregroundStyle(.secondary) }
        } footer: { Text("The summary on the Sensor tab covers one period.") }
      }
      Section {
        if link.events.isEmpty { Text("No events received yet.").foregroundStyle(.secondary) }
        ForEach(Array(link.events.reversed().prefix(100)), id: \.archiveKey) { event in
          VStack(alignment: .leading, spacing: 2) {
            HStack {
              Text(event.name)
              if event.experimental {
                Text("Experimental").font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                  .background(.quaternary, in: Capsule())
              }
            }
            Text("#\(event.id) · " + event.detail).font(.caption).foregroundStyle(.secondary)
            if let name = event.machineName { Text(name).font(.caption) }
          }.accessibilityElement(children: .combine)
        }
      } header: { Text("Events") } footer: {
        VStack(alignment: .leading, spacing: 6) {
          if link.events.contains(where: \.experimental) {
            Text("Experimental events come from detection methods that are not validated. They are kept for reference and are not a diagnosis.")
          }
          if !link.feedback.isEmpty {
            Text(link.feedback)
            if link.hasEventHistory { Button("Try again") { link.retry() }.font(.footnote) }
          }
        }
      }
      if link.canSyncClock {
        Button("Add a time reference to the sensor") { confirmClock = true }
          .confirmationDialog("Save the iPhone time in the sensor journal?", isPresented: $confirmClock, titleVisibility: .visible) {
            Button("Save time reference") { link.syncClock() }
            Button("Cancel", role: .cancel) {}
          } message: { Text("This protected command may ask you to pair in iOS. You can read and export events without pairing.") }
      }
    }
    .navigationTitle("Events").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          let url = FileManager.default.temporaryDirectory.appendingPathComponent("mechmote-events.csv")
          do {
            try link.csv.write(to: url, atomically: true, encoding: .utf8)
            exportFile = ExportFile(url: url)
          } catch { link.feedback = error.localizedDescription }
        } label: { Image(systemName: "square.and.arrow.up") }
          .disabled(link.events.isEmpty).accessibilityLabel("Export events as CSV").accessibilityIdentifier("events-export")
      }
    }
    .onAppear { link.setHistoryOpen(true) }
    .onDisappear { link.setHistoryOpen(false) }
    .sheet(item: $exportFile) { HistoryShareSheet(url: $0.url) }
  }
}
