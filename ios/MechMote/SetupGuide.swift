import SwiftUI
import UniformTypeIdentifiers

enum SetupEntry { case welcome, connect, firmware, updateFirmware }
private enum DemoOrigin: String { case inactive, welcome, sensor }

/// After setup the app always opens the three-tab workspace, in Live. There is no separate Home.
struct MechMoteRoot: View {
    @ObservedObject var link: MonitorLink
    @AppStorage("setupComplete") private var complete = false
    @State private var demoOrigin = DemoOrigin.inactive
    @State private var tab = WorkspaceTab.live
    @State private var settings = false
    @State private var entry: SetupEntry?
    private var inDemo: Bool { demoOrigin != .inactive && !MonitorLink.bench }

    init(link: MonitorLink) {
        self.link = link
        let defaults = UserDefaults.standard
        let savedDemo = defaults.string(forKey: "demoOrigin").flatMap { $0 == "inactive" ? nil : $0 }
        let legacyDemo = !(defaults.string(forKey: "demoScenario") ?? "").isEmpty
        if savedDemo != nil || legacyDemo ||
            (defaults.object(forKey: "setupComplete") == nil && defaults.string(forKey: "lastSensorID") != nil) {
            defaults.set(true, forKey: "setupComplete")
        }
        // Older versions reopened the demo on cold launch. Keep Back navigation local to this run.
        if savedDemo != nil || legacyDemo {
            defaults.removeObject(forKey: "demoOrigin")
            defaults.removeObject(forKey: "demoScenario")
        }
    }

    var body: some View {
        ZStack {
            if let route = entry ?? (!complete && !inDemo && !MonitorLink.bench ? .welcome : nil) {
                SetupGuide(link: link, entry: route, canClose: complete, close: { entry = nil },
                           finish: { demoOrigin = .inactive; complete = true; entry = nil; tab = .live },
                           startDemo: { showDemo(.welcome) })
            } else if inDemo {
                DemoPlayer(back: leaveDemo, openSetup: open)
            } else {
                AcquisitionMonitor(link: link, settings: $settings, tab: $tab,
                                   openDemo: { showDemo(.sensor) }, openSetup: open)
                    .onAppear { link.startBluetooth() }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if inDemo || entry != nil { LabRecordingNotice(lab: link.lab) }
        }
        .sheet(isPresented: $settings) {
            MonitorSettings(link: link, openSetup: open)
        }
    }
    private func showDemo(_ origin: DemoOrigin) {
        complete = true; demoOrigin = origin
        settings = false; entry = nil
    }
    private func leaveDemo() {
        entry = demoOrigin == .welcome ? .welcome : nil
        demoOrigin = .inactive
    }
    private func open(_ route: SetupEntry) {
        settings = false
        demoOrigin = .inactive; entry = route
    }
}

private enum SetupStep { case welcome, prepare, search, verify, firmware, drive }

private struct SetupGuide: View {
    @ObservedObject var link: MonitorLink
    let canClose: Bool
    let close: () -> Void
    let finish: () -> Void
    let startDemo: () -> Void
    private let startingStep: SetupStep
    @State private var step: SetupStep
    @State private var remember = true
    @State private var showsInstallPIN = false
    @State private var newPIN = ""
    @State private var repeatPIN = ""
    @State private var installMode = FirmwareInstall.Mode.first
    @State private var confirmsWipe = false
    @State private var automatic: Bool
    @State private var manualSelection = false
    @State private var picking = false
    @State private var working = false
    @State private var folder: URL?
    @State private var problem: String?
    @State private var installed = false
    @State private var writeStarted = ContinuousClock.now
    @State private var driveEjected = false
    @State private var previousPeripheral: UUID?
    @State private var selectedPeripheral: UUID?
    @State private var previousHardware: UInt64?
    @State private var previousBoot: UInt32?
    @State private var started = Date()
    @State private var initialWindow: UInt64?
    @State private var baseline: Measurement?
    @State private var signalChanged = false
    @State private var ownsSearch = false

    init(link: MonitorLink, entry: SetupEntry, canClose: Bool, close: @escaping () -> Void,
         finish: @escaping () -> Void, startDemo: @escaping () -> Void) {
        self.link = link; self.canClose = canClose; self.close = close; self.finish = finish; self.startDemo = startDemo
        _automatic = State(initialValue: link.autoReconnect)
        let knownSensor = link.rememberedID != nil || link.secureCounter != nil
        _installMode = State(initialValue: entry == .updateFirmware || knownSensor ? .update : .first)
        startingStep = switchStep(entry)
        _step = State(initialValue: startingStep)
    }

    private var verified: Bool {
        guard (!installed || link.secureMeasurements && link.secureCounter != nil), link.ready, let w = link.verifiedWindow, w.id != initialWindow, w.boot == link.status?.boot,
              let receipt = link.validAt, receipt >= started, Date().timeIntervalSince(receipt) < 4 else { return false }
        return true
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    if let progress { ProgressView(value: Double(progress.0), total: Double(progress.1)).accessibilityLabel("Step \(progress.0) of \(progress.1)") }
                    switch step {
                    case .welcome:
                        intro("Welcome to MechMote", "Explore the hidden behavior of machines through sound and vibration.")
                        choice("Connect sensor", "Connect over Bluetooth with your sensor’s existing PIN.", "antenna.radiowaves.left.and.right") { move(.prepare) }
                            .accessibilityIdentifier("setup-connect")
                        choice("Install firmware", "Turn a new XIAO board into a MechMote sensor.", "cable.connector") { move(.firmware) }
                            .accessibilityIdentifier("setup-firmware")
                        choice("Try demo", "See a recorded measurement without any hardware.", "play.rectangle") { startDemo() }
                            .accessibilityIdentifier("setup-demo")
                        Text("The sensor is a Seeed Studio XIAO nRF52840 Sense board. Its microphone picks up sound and its accelerometer measures vibration.")
                            .font(.footnote).foregroundStyle(.secondary)
                    case .prepare:
                        intro("Prepare your sensor", "Power on your XIAO and turn on Bluetooth on this iPhone. Have your sensor’s six-digit PIN ready.")
                        BoardGuide(mode: .power)
                        connectionOptions
                        if link.ready {
                            primary("Verify connected sensor") { beginVerification() }
                            Button("Find another device") { scan(replace: true, manual: true) }
                        } else { primary("Start scanning") { scan() } }
                        Button("I need to install firmware first") { move(.firmware) }
                    case .search:
                        search
                    case .verify:
                        verification
                    case .firmware:
                        intro("Install MechMote firmware", "Firmware \(FirmwareInstall.version) turns your XIAO nRF52840 Sense into a wireless sensor. Use the original Sense board and a USB-C data cable.")
                        BoardGuide(mode: .cable).onAppear { captureRunningBoard() }
                        Text("Plug the board into your unlocked USB-C iPhone. Allow the accessory if asked. Keep it connected through the copy.")
                        connectionOptions
                        Picker("Operation", selection: $installMode) {
                            Text("First install").tag(FirmwareInstall.Mode.first)
                            Text("Update").tag(FirmwareInstall.Mode.update)
                            Text("Take ownership").tag(FirmwareInstall.Mode.takeover)
                        }.accessibilityIdentifier("firmware-operation")
                        if installMode == .update {
                            Text("Update keeps the PIN already saved on this sensor.").font(.footnote)
                        }
                        if let problem { Text(problem).foregroundStyle(.orange) }
                        primary("Cable connected") { captureRunningBoard(); move(.drive) }
                    case .drive:
                        intro("Open the bootloader drive", "With USB-C at the top, press the small switch to its left twice quickly.")
                        BoardGuide(mode: .reset)
                        if working { ProgressView(folder == nil ? "Checking board…" : "Copying firmware…") }
                        else if folder != nil {
                            Label("Bootloader detected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            Text("Installing version \(FirmwareInstall.version) replaces the program on this board. Keep the cable connected.")
                            if installMode == .takeover {
                                Toggle("Erase history on this sensor and replace its PIN", isOn: $confirmsWipe)
                            }
                            primary("Install MechMote firmware") {
                                if installMode == .update { copyFirmware(pin: "") }
                                else {
                                    newPIN = ""; repeatPIN = ""
                                    showsInstallPIN = true
                                }
                            }.disabled(installMode == .takeover && !confirmsWipe)
                            Button("Choose another drive") { folder = nil; problem = nil; picking = true }
                        } else {
                            Text("In the folder picker, open Browse → Locations, select the XIAO drive itself, then tap Open.")
                            primary(problem == nil ? "Choose XIAO drive" : "Try again") { picking = true }
                            Text("No drive? Use a data cable, unlock the phone, double-press RESET again, and check Locations in Files.").font(.footnote).foregroundStyle(.secondary)
                        }
                        if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                }
                .padding(20).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
            }
            .id(step)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(step == .welcome ? "" : "Setup guide").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .welcome {
                    ToolbarItem(placement: .cancellationAction) { Button("Back", action: back).disabled(working) }
                }
                if canClose { ToolbarItem(placement: .confirmationAction) { Button("Close") { cancelPending(); close() }.disabled(working) } }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                working = true; problem = nil
                Task {
                    do {
                        try await Task.detached { try FirmwareInstall.access(url, copy: false) }.value
                        confirmsWipe = false; folder = url
                    }
                    catch { folder = nil; problem = error.localizedDescription }
                    working = false
                }
            } catch { if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription } }
        }
        .alert(installMode == .takeover ? "Set a new sensor PIN" : "Set sensor PIN", isPresented: $showsInstallPIN) {
            SecureField("Six-digit PIN", text: $newPIN).keyboardType(.numberPad)
            SecureField("Repeat PIN", text: $repeatPIN).keyboardType(.numberPad)
            Button("Cancel", role: .cancel) { newPIN = ""; repeatPIN = "" }
            Button(installMode == .takeover ? "Erase and install" : "Install", role: installMode == .takeover ? .destructive : nil) {
                let pin = newPIN
                newPIN = ""; repeatPIN = ""
                copyFirmware(pin: pin)
            }
            .disabled(!SensorPIN.valid(newPIN) || newPIN != repeatPIN)
        } message: {
            Text("Enter the same six digits twice to install the firmware. You’ll use this PIN to connect to the sensor.")
        }
        .onChange(of: link.verifiedWindow?.id) { _, _ in
            guard step == .verify, verified, let window = link.verifiedWindow else { return }
            if baseline == nil { applyConnectionOptions() }
            if let first = baseline, first.boot == window.boot {
                let vibration = window.values[3], sound = window.values[4]
                if vibration > max(first.values[3]*2, first.values[3]+0.12) || sound > max(first.values[4]*3, first.values[4]+0.004) {
                    signalChanged = true
                }
            } else { baseline = window; signalChanged = false }
        }
        .onChange(of: remember) { _, _ in if step == .verify && verified { applyConnectionOptions() } }
        .onChange(of: automatic) { _, _ in if step == .verify && verified { applyConnectionOptions() } }
        .onChange(of: link.ready) { _, ready in
            if ready && step == .search { beginVerification() }
        }
        .onChange(of: link.connection) { _, state in
            if step == .verify && installed && state == "Disconnected" && automatic && remember {
                scan()
            }
        }
    }

    private var progress: (Int, Int)? {
        switch step {
        case .prepare: (1, 4)
        case .search: installed ? (4, 5) : (2, 4)
        case .verify: installed ? (5, 5) : (verified ? 4 : 3, 4)
        case .firmware: (1, 5)
        case .drive: (folder == nil ? 2 : 3, 5)
        default: nil
        }
    }
    private var connectionOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            SensorConnectionOptions(remember: $remember, automatic: $automatic)
            Text("Remember saves this sensor on your iPhone. Auto-connect finds it now and reconnects when it returns.")
                .font(.footnote).foregroundStyle(.secondary)
        }.instrumentTile()
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 16) {
            if installed {
                intro("Waiting for your XIAO to restart", driveEjected
                      ? "The USB drive became unavailable during the write. Keep the board powered while MechMote checks its firmware over Bluetooth."
                      : "Firmware copied. The XIAO restarts automatically and its USB drive disappears. Keep it powered while MechMote looks for it over Bluetooth.")
            } else {
                intro("Choose your sensor", "Keep the board you want to use powered on and nearby.")
            }
            connectionOptions
            if link.needsPairingRepair {
                pairingRecovery
            } else if let message = link.bluetoothMessage { Label(message, systemImage: "exclamationmark.triangle") }
            else if link.connection == "Searching" {
                ProgressView("Scanning for MechMote devices…")
                SensorChoices(link: link, automatic: remember && automatic && !manualSelection,
                              target: installed ? selectedPeripheral ?? previousPeripheral : link.rememberedID,
                              identifierPrefix: "setup-device-") { unit in
                    selectedPeripheral = unit.id
                    beginVerification()
                    link.select(unit, remember: remember)
                }
                if link.candidates.isEmpty { Text("No device found yet. Make sure your XIAO is powered on and nearby.").foregroundStyle(.secondary) }
            } else { Text(link.connection) }
            if !link.needsPairingRepair { Button("Try again") { scan(manual: manualSelection) } }
            Button("Open firmware instructions") { cancelPending(); move(.firmware) }
        }
    }
    private var verification: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 14) {
                if link.secureMeasurements && link.ready && !link.measurementEnabled {
                    intro("PIN verified", "Start a live measurement to verify the sensor’s microphone and accelerometer.")
                    primary("Start live measurement") { link.enableMeasurements(true) }
                } else if !link.secureMeasurements, let count = link.secureCounter {
                    intro("PIN verified", "This test firmware sends an authenticated counter only. Sound and vibration require the measurement firmware.")
                    LabeledContent("Secure counter", value: String(count))
                    Button("Done") { ownsSearch = false; link.endInstallVerification(); finish() }
                } else if verified, let w = link.verifiedWindow {
                    intro(installed ? "Firmware verified" : "Your MechMote is ready", "The sensor is sending sound and vibration measurements.")
                    Label(link.sensorName + " · firmware " + (link.info?.version ?? ""), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    LabeledContent("Sound", value: PlotChannel.sound.levelText(w.value(4)) + " dBFS")
                    LabeledContent("Vibration", value: PlotChannel.vibration.levelText(w.value(3)) + " mm/s²")
                    Label(signalChanged ? "Signal change detected" : "Optional: gently tap the table beside the sensor.", systemImage: signalChanged ? "waveform" : "hand.tap")
                    connectionOptions
                    primary("Open Live", action: complete)
                } else if link.needsPairingRepair {
                    pairingRecovery
                } else {
                    if link.ready {
                        intro("Checking measurements", "Waiting for a fresh sound and vibration reading from this sensor.")
                    } else if ["Disconnected","Error","Bluetooth unavailable"].contains(link.connection) {
                        intro("Couldn’t connect", "The sensor must be connected before its measurements can be checked.")
                        Label(link.bluetoothMessage ?? (link.feedback.isEmpty ? "The sensor disconnected." : link.feedback), systemImage: "exclamationmark.triangle")
                        Button("Try again") { scan(manual: manualSelection) }
                    } else {
                        intro("Connecting to your sensor", "Keep the XIAO powered and nearby.")
                        ProgressView(link.connection)
                        if !link.feedback.isEmpty { Text(link.feedback).font(.footnote) }
                    }
                    if installed, !link.secureMeasurements, let info = link.info, info.version != FirmwareInstall.version {
                        Text("This device reports firmware \(info.version). Select the board you just installed.")
                    }
                    if installed, previousHardware != nil, link.info?.identity == previousHardware,
                       let boot = link.status?.boot, boot == previousBoot {
                        Text("This XIAO is still reporting its previous boot. Keep it powered while it restarts.")
                    } else if installed, let status = link.status,
                              !FirmwareInstall.matchesRestart(previousBoot: nil, boot: status.boot,
                                                              uptime: .seconds(status.uptime), elapsed: writeStarted.duration(to: .now)) {
                        Text("This sensor was already running before the copy. Choose the XIAO you installed.")
                    }
                    if context.date.timeIntervalSince(started) > 10 { Text("Check the board’s power, firmware and Bluetooth, then try the connection again.").font(.footnote) }
                    Button("Choose another sensor") { scan(replace: true, manual: true) }
                    Button("Open firmware instructions") { cancelPending(); move(.firmware) }
                }
            }
        }
    }
    @ViewBuilder private var pairingRecovery: some View {
        intro("Pair the sensor again", link.pairingInstructions)
        primary("Find sensor again") { scan(manual: true) }
    }
    private func complete() {
        guard verified else { return }
        applyConnectionOptions()
        ownsSearch = false; link.endInstallVerification(); finish()
    }
    private func applyConnectionOptions() {
        link.rememberCurrent(remember)
        if remember && link.autoReconnect != automatic { link.autoReconnect = automatic }
    }
    private func captureRunningBoard() {
        guard link.ready, let info = link.info, let status = link.status else { return }
        previousPeripheral = link.connectedPeripheralID
        previousHardware = info.identity
        previousBoot = status.boot
    }
    private func move(_ next: SetupStep) {
        if next == .firmware {
            link.endInstallVerification(); installed = false; driveEjected = false; folder = nil; selectedPeripheral = nil
            previousPeripheral = nil; previousBoot = nil; previousHardware = nil
        }
        step = next; problem = nil
    }
    private func beginVerification() {
        started = Date(); initialWindow = link.verifiedWindow?.id; baseline = nil; signalChanged = false; move(.verify)
    }
    private func scan(replace: Bool = false, manual: Bool = false) {
        manualSelection = manual
        if replace { link.cancelAttempt() }
        ownsSearch = true; link.browse()
        if link.ready { beginVerification() } else { move(.search) }
    }
    private func cancelPending() {
        link.endInstallVerification()
        if ownsSearch && !link.ready { link.cancelAttempt() }
        ownsSearch = false
    }
    private func back() {
        cancelPending()
        if canClose && step == startingStep { close(); return }
        switch step {
        case .search: move(installed ? .firmware : .prepare)
        case .verify: if installed { move(.firmware) } else if link.ready { move(.prepare) } else { scan(manual: true) }
        case .drive: folder = nil; move(.firmware)
        default: installed = false; folder = nil; move(.welcome)
        }
    }
    private func copyFirmware(pin: String) {
        let mode = installMode
        guard step == .drive, let folder, !working,
              mode == .update || SensorPIN.valid(pin),
              mode != .takeover || confirmsWipe else { return }
        let receipt: [UInt8]
        do { receipt = try SensorSecuritySession.random(16) } catch { problem = error.localizedDescription; return }
        working = true; problem = nil; writeStarted = .now
        Task {
            defer { working = false; self.folder = nil }
            do {
                try await Task.detached { try FirmwareInstall.access(folder, copy: true, mode: mode, pin: pin, receipt: receipt) }.value
                driveEjected = false
            } catch FirmwareInstall.Problem.ejectedDuringWrite {
                driveEjected = true
            } catch {
                problem = error.localizedDescription
                return
            }
            #if DEBUG
            // Record just the cable operation so a later connection failure can be diagnosed.
            UserDefaults.standard.set(Int(mode.rawValue), forKey: "lastCableInstallMode")
            #endif
            installed = true; link.verifyInstallation(receipt: receipt, pin: mode == .update ? nil : pin)
            scan(replace: true)
        }
    }
    private func intro(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(title).font(.largeTitle.bold()); Text(detail).foregroundStyle(.secondary) }
    }
    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
    }
    private func choice(_ title: String, _ detail: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2).foregroundStyle(.tint).frame(width: 32)
                VStack(alignment: .leading, spacing: 4) { Text(title).font(.headline); Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                Spacer(minLength: 4); Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }.instrumentTile().contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private func switchStep(_ entry: SetupEntry) -> SetupStep {
    switch entry { case .welcome: .welcome; case .connect: .prepare; case .firmware, .updateFirmware: .firmware }
}
