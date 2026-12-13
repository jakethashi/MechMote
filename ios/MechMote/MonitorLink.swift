import Foundation
import CoreBluetooth
import SwiftUI
import UserNotifications

private let sensorUUIDs = (0...34).map {
    CBUUID(string: String(format: "bac400%02x-0472-4c12-8665-35709c0ed001", $0))
}
private func uuid(_ index: Int) -> CBUUID { sensorUUIDs[index] }
private func uint(_ bytes: [UInt8], _ start: Int, _ size: Int) -> UInt32 {
    (0..<size).reduce(0) { $0 | UInt32(bytes[start + $1]) << (8 * $1) }
}
private func le(_ value: UInt32, _ size: Int) -> [UInt8] {
    (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}
struct Event: Identifiable, Codable {
    let kind, channel, reason: UInt8
    let id, boot, tick, a, b, c: UInt32
    var journalEpoch: UInt32?
    var machineName: String?
    var archiveKey: String { "\(journalEpoch ?? 0)/\(boot)/\(id)" }
    let profile, ref10: UInt32
    init?(_ bytes: [UInt8]) {
        guard bytes.count == 32, bytes[0] == 1 else { return nil }
        kind = bytes[1]; channel = bytes[2]; reason = bytes[3]
        id = uint(bytes, 4, 4); boot = uint(bytes, 8, 4); tick = uint(bytes, 12, 4)
        profile = uint(bytes, 16, 2); ref10 = uint(bytes, 18, 2)
        a = uint(bytes, 20, 4); b = uint(bytes, 24, 4); c = uint(bytes, 28, 4)
    }
    var name: String {
        let names = ["Unknown","Boot","Calibrated","Started","Stopped","Deviation","Coast-down","Rejected","Minute","Clock sync","Statistics checkpoint"]
        return Int(kind) < names.count ? names[Int(kind)] : names[0]
    }
    /// Calibration, run, deviation and coast-down records come from algorithms that are not validated yet.
    var experimental: Bool { (2...7).contains(kind) }
    var source: String { ["System","Microphone","IMU","Combined"][min(Int(channel), 3)] }
    var detail: String {
        if kind == 6 { return String(format: "%@ · %.3f s", source, Double(c)/1000) }
        if kind == 7 {
            let reasons = ["OK","Weak or ambiguous peak","Frequency jump","Sample gap","Clipping","Timeout","Channels disagree","Reversal"]
            return source + " · " + (Int(reason) < reasons.count ? reasons[Int(reason)] : "Unknown reason")
        }
        return "Boot \(boot) · \(tick) ms"
    }
}
private struct Archive: Codable { var cursor: UInt32 = 0; var events: [Event] = []; var epoch: UInt32? }
final class MonitorLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // A development run can expose only feature counters on the attached Xcode console.
    // The normal application keeps no continuous console trace.
    static var bench: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--mm-bench") || ProcessInfo.processInfo.arguments.contains("--mm-monitor-bench") || Self.liveBench
        #else
        return false
        #endif
    }
    /// Unvalidated research functions exist only in development builds.
    static var research: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// A development run can replace the radio by a synthetic sensor, so that Live and recording work in the simulator.
    static var simulated: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--mm-sim-sensor")
        #else
        return false
        #endif
    }
    static var liveBench: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--mm-live-bench")
        #else
        return false
        #endif
    }

    enum AnalyzerView { case live, otherWorkspaceView, closed }
    @Published private var analyzerView: AnalyzerView = MonitorLink.liveBench ? .live : .closed
    var liveRequested: Bool { analyzerView == .live }
    @Published private(set) var liveSupported = false
    @Published private(set) var sensorPower = SensorBatteryReading()
    private var batteryEstimator = SensorBatteryEstimator()
    private var lastPowerRequest = -Double.infinity
    private var securePower: Bool { secureMeasurements && info?.supportsSecurePower == true }
    var supportsChargeStatus: Bool { securePower || chars[uuid(17)]?.properties.contains(.read) == true || Self.simulated }
    var supportsPower: Bool { supportsChargeStatus || chars[uuid(16)]?.properties.contains(.read) == true }

    private func updatePower(_ power: SensorPower) {
        let next = batteryEstimator.receive(power, at: ProcessInfo.processInfo.systemUptime)
        if next != sensorPower { sensorPower = next }
    }

    private func readPower(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard analyzerForeground, ready, let device, let c = chars[uuid(supportsChargeStatus ? 17 : 16)], c.properties.contains(.read),
              force || now - lastPowerRequest >= 10 else { return }
        lastPowerRequest = now
        device.readValue(for: c)
    }
    @Published private(set) var liveStatus = "Monitor"
    let spectra = SpectrumBuffer()
    @Published private(set) var liveBytesPerSecond: Double = 0
    @Published private(set) var liveDropCount = 0
    @Published private(set) var liveReception: AnalyzerReception?
    @Published private(set) var livePolicy = UserDefaults.standard.object(forKey: "liveAudioPolicy") == nil
        ? 1 : UserDefaults.standard.integer(forKey: "liveAudioPolicy")
    let monitorSeries = MonitorSeries()
    private(set) var slowClock: SpectrumPlayhead?
    private var levelsRequest: Bool?
    @Published private(set) var levelsActive = false
    private let analyzerReceiver = AnalyzerReceiver()
    private var analyzerGeneration: UInt64 = 0
    private var analyzerForeground = true
    // Sample only on lifecycle transitions. A timer would wake the process being measured.
    private var traceStart: (wall: Double, cpu: Double)?
    private var traceBLE = 0, traceRaw = 0, traceSummaries = 0, traceStatus = 0
    private func traceActivityBoundary() {
        guard StreamTrace.enabled else { return }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let wall = ProcessInfo.processInfo.systemUptime
        if let start = traceStart {
            StreamTrace.log("activity foreground=\(analyzerForeground) seconds=\(wall-start.wall) cpuSeconds=\(cpu-start.cpu) ble=\(traceBLE) raw=\(traceRaw) summaries=\(traceSummaries) status=\(traceStatus)")
        }
        traceStart = (wall, cpu)
        traceBLE = 0; traceRaw = 0; traceSummaries = 0; traceStatus = 0
    }
    let lab: LabStore = {
        if let value = ProcessInfo.processInfo.environment["MM_TEST_RECORDING_DIRECTORY"], let run = UUID(uuidString: value) {
            return LabStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("LabTest-" + run.uuidString))
        }
        return LabStore()
    }()
    private var lastLabSample = [0.0, 0.0]
    func labChannelReady(_ channel: Int) -> Bool {
        ready && analyzerForeground && lastLabSample[channel] > 0 &&
        ProcessInfo.processInfo.systemUptime - lastLabSample[channel] < 2
    }
    var labSensor: LabSensor? {
        guard ready, let info else { return nil }
        return LabSensor(identity: String(info.identity, radix: 16), firmware: info.version, range: info.range,
                         gain: info.gain, audioHz: info.audioHz, imuHz: info.imuHz, policy: appliedPolicy)
    }
    // Continue an already connected Live view across screen lock. Opening an idle app
    // without a sensor does not start scanning or sampling in the background.
    private var backgroundLive = false
    private var wantsRawStream: Bool {
        lab.wantsRaw || (analyzerForeground ? analyzerView != .closed : backgroundLive && liveRequested)
    }
    private var wantsLevels: Bool { analyzerForeground || wantsRawStream }
    private var wantsSpectra: Bool { analyzerForeground && wantsRawStream }
    private var notificationRequest: Bool?
    private var policyWrite: Int?
    private var bandwidth = StreamBandwidth()
    private var requestedPolicy: Int {
        if livePolicy == 1 && info?.supportsPackedPCM == true { return 16 }
        return livePolicy == 0 ? bandwidth.policy : livePolicy
    }
    @Published private var appliedWirePolicy: Int?
    var appliedPolicy: Int? { appliedWirePolicy == 16 ? 1 : appliedWirePolicy }
    private var analyzerWatch: DispatchWorkItem?
    private var lastAnalyzerArrival = 0.0
    private var radioStrength = RadioStrength()
    private var streamLossTimes: [Double] = []
    private var rawDeliveryLoss = RecentDeliveryLoss()
    private var nextHealthTrace = 0.0
    private var lastChannelReceipt: [Double?] = [nil, nil]
    private func channelIsFresh(_ channel: Int) -> Bool {
        guard let time = lastChannelReceipt[channel] else { return false }
        return SpectrumPlayhead.now - time < 2
    }
    var receivingBothChannels: Bool {
        channelIsFresh(0) && channelIsFresh(1) && liveBytesPerSecond > 0
    }
    var streamProgress: String {
        if channelIsFresh(0) && channelIsFresh(1) { return "Receiving sound and vibration…" }
        if channelIsFresh(0) { return "Receiving sound · waiting for vibration" }
        if channelIsFresh(1) { return "Receiving vibration · waiting for sound" }
        return "Waiting for sensor samples…"
    }
    private var spectrumIdentity: UInt64?
    private var spectrumBoot: UInt32?
    @Published var playbackStyle = LivePlaybackStyle(rawValue: UserDefaults.standard.string(forKey: "livePlaybackStyle") ?? "") ?? .responsive {
        didSet { UserDefaults.standard.set(playbackStyle.rawValue, forKey: "livePlaybackStyle") }
    }
    private func reserveFloor(at now: Double, gaps: Int) -> Double {
        let weakness = radioStrength.weakness(at: now)
        if playbackStyle == .responsive { return playbackStyle.minimum + min(3, Double(gaps) * 0.35) }
        return SpectrumPlayhead.minimumReserve + 2.5 * weakness + Double(gaps) * (0.8 + 0.9 * weakness)
    }
    func warning(at now: Double, moving: Bool, spectrum: Bool, spectrumArmed: Bool) -> LinkWarning? {
        let disconnected = !ready && spectra.draining
        let clock: SpectrumPlayhead, last: Double?, repeated: Bool
        let reserve: (Double) -> Double
        if spectrum {
            guard spectrumArmed, let playhead = spectra.clock else { return nil }
            clock = playhead
            last = lastChannelReceipt[0].flatMap { sound in lastChannelReceipt[1].map { min(sound, $0) } }
            repeated = rawDeliveryLoss.repeated(at: now)
            reserve = { LinkWarning.spectrumReserve(self.spectra.frames, from: $0) }
        } else {
            guard levelsActive || disconnected, let playhead = monitorSeries.clock else { return nil }
            clock = playhead
            last = monitorSeries.lastReceipt
            repeated = monitorSeries.deliveryLoss.repeated(at: now)
            reserve = monitorSeries.contiguousReserve
        }
        let warning = LinkWarning.evaluate(clock: clock, at: now, radio: radioStrength,
            repeatedLoss: repeated, lastSample: last, disconnected: disconnected, moving: moving, reserve: reserve)
        if StreamTrace.enabled, now >= nextHealthTrace {
            nextHealthTrace = now + 1
            let age = last.map { now - $0 } ?? -1
            StreamTrace.log("health view=\(spectrum ? "spectrum" : "levels") warning=\(warning?.reason.rawValue ?? "none") rssi=\(rssi ?? 0) age=\(age) reserve=\(reserve(clock.position(at: now))) target=\(clock.targetReserve) repeatedLoss=\(repeated) lostLevels=\(monitorSeries.lost)")
        }
        return warning
    }

    func setAnalyzerView(_ view: AnalyzerView) {
        guard analyzerView != view else { return }
        analyzerView = view
        benchLog("analyzer_view=\(view)")
        StreamTrace.log("analyzerView=\(view)")
        if view != .live { backgroundLive = false }
        reconcileAnalyzer()
        reconcileTelemetry()
    }
    func setAnalyzerForeground(_ active: Bool) {
        guard analyzerForeground != active else { return }
        traceActivityBoundary()
        benchLog("foreground=\(active)")
        StreamTrace.log("foreground=\(active)")
        backgroundLive = !active && ready && liveRequested
        analyzerForeground = active
        if !active {
            if wantsRawStream {
                analyzerWatch?.cancel(); analyzerWatch = nil
            } else { resetAnalyzer() }
        } else if wantsRawStream, let boot = status?.boot {
            let generation = analyzerGeneration
            analyzerReceiver.restore(boot: boot) { [weak self] tail in
                guard let self, self.analyzerGeneration == generation, self.wantsRawStream else { return }
                self.spectra.restore(tail, at: SpectrumPlayhead.now, style: self.playbackStyle)
            }
        }
        reconcileAnalyzer()
        reconcileTelemetry()
        updateEventSubscriptions()
        if !active {
            if !needsSlowLevels {
                slowClock = nil; decoder.disconnect(); partialWindows = decoder.interrupted
            }
            timer?.cancel(); pending = nil; partial = []
            if !allowsConnectionWork { reconnectWork?.cancel(); central?.stopScan() }
        } else if ready, let c = chars[uuid(7)] {
            readPower(force: true)
            device?.readValue(for: c)
            readStatistics()
        } else if let device, wantsConnection, !ready, !cancellingForRecovery {
            watchHandshake(device, seconds: 10)
        } else if wantsConnection, device == nil, !needsPairingRepair, central?.state == .poweredOn {
            if choosingManually { scan() }
            else if preferred != nil && (autoReconnect || explicitReconnect) { reconnectNow() }
        }

    }
    func setLivePolicy(_ value: Int) {
        guard [0,1,2,4,8].contains(value) else { return }
        bandwidth = StreamBandwidth()
        livePolicy = value
        UserDefaults.standard.set(value,forKey:"liveAudioPolicy")
        reconcileAnalyzer()
    }
    private func resetAnalyzer(clearHistory: Bool = false, drain: Bool = false) {
        bandwidth = StreamBandwidth()
        lastLabSample = [0,0]
        rawDeliveryLoss = RecentDeliveryLoss(); streamLossTimes = []; lastChannelReceipt = [nil, nil]
        if clearHistory { spectra.clear(); spectrumIdentity = nil; spectrumBoot = nil } else { spectra.pause(drain: drain) }
        analyzerGeneration &+= 1
        analyzerReceiver.reset()
        analyzerWatch?.cancel(); analyzerWatch = nil
        liveBytesPerSecond = 0; liveDropCount = 0; liveReception = nil
        lastAnalyzerArrival = 0
    }
    private var needsSlowLevels: Bool { wantsRawStream && info?.supportsMonitorLevels != true }
    private func reconcileLevels() {
        guard ready, let device, info?.supportsMonitorLevels == true, let levels = chars[uuid(12)] else { return }
        let wanted = wantsLevels
        if !wanted { monitorSeries.pause() }
        if levelsRequest == nil && levels.isNotifying != wanted {
            levelsRequest = wanted
            device.setNotifyValue(wanted, for: levels)
        }
    }
    private func reconcileAnalyzer() {
        #if DEBUG
        if Self.simulated { simulatorReconcile(); return }
        #endif
        if secureMeasurements { reconcileSecureStream(); return }
        reconcileLevels()
        guard let device, ready else {
            liveStatus = liveRequested ? "Waiting for sensor" : "Monitor"; return
        }
        guard liveSupported, let stream = chars[uuid(10)] else {
            liveStatus = liveRequested ? "Sensor firmware update required" : "Monitor"; return
        }
        let desired = wantsRawStream
        if !desired && (lastAnalyzerArrival != 0 || analyzerWatch != nil) { resetAnalyzer() }
        if desired, let policy = chars[uuid(11)], policyWrite == nil, appliedWirePolicy != requestedPolicy {
            policyWrite = requestedPolicy
            device.writeValue(Data([1,UInt8(requestedPolicy)]),for:policy,type:.withResponse)
        }
        if notificationRequest == nil && stream.isNotifying != desired {
            notificationRequest = desired
            device.setNotifyValue(desired,for:stream)
        }
        if !desired { liveStatus = liveRequested ? "Paused in background" : "Monitor" }
        else if !stream.isNotifying { liveStatus = "Starting stream" }
        else if lastAnalyzerArrival == 0 { liveStatus = "Waiting for samples" }
        if wantsSpectra && stream.isNotifying && analyzerWatch == nil { watchAnalyzer() }
    }
    private func watchAnalyzer() {
        let start = ProcessInfo.processInfo.systemUptime
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.analyzerWatch = nil
            guard self.wantsSpectra, self.ready else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.device?.readRSSI()
            if StreamTrace.enabled {
                let age = self.lastChannelReceipt.map { $0.map { now - $0 } ?? -1 }
                StreamTrace.log("watch pcmAge=\(age[0]) imuAge=\(age[1]) rssi=\(self.rssi ?? 0)")
            }
            if self.lastAnalyzerArrival < start && now - self.lastAnalyzerArrival >= 2 {
                if self.lastAnalyzerArrival != 0 && self.spectra.clock.map({ $0.position(at: now) >= $0.limit }) == true {
                    if self.spectra.current { self.spectra.pause(drain: true) }
                }
                self.liveStatus = "No recent samples"
            }
            self.watchAnalyzer()
        }
        analyzerWatch = work
        DispatchQueue.main.asyncAfter(deadline:.now()+2,execute:work)
    }
    private func analyzerData(_ wire:Data) {
        guard ready, wantsRawStream, let boot = status?.boot else { return }
        // A malformed v2 packet remains invalid in the normal integrity counters.
        let data = wire.first == 2 ? (SignalPacket.unpackPCM(wire) ?? wire) : wire
        if let active = lab.active, let sensor = labSensor {
            if sensor.identity == active.sensor.identity && (sensor.gain != active.sensor.gain || sensor.range != active.sensor.range || sensor.firmware != active.sensor.firmware) {
                lab.interrupt("Sensor configuration changed. Start a new measurement."); lab.stop()
            } else { lab.append(.raw, data, sensorID: sensor.identity) }
        }
        if let id = info?.identity, spectrumIdentity != id || spectrumBoot != boot {
            spectra.clear(); spectrumIdentity = id; spectrumBoot = boot
        }
        lastAnalyzerArrival = ProcessInfo.processInfo.systemUptime
        if let packet = SignalPacket(Array(data)), packet.boot == boot {
            lastChannelReceipt[packet.channel] = lastAnalyzerArrival
            if packet.flags & 2 == 0 { lastLabSample[packet.channel] = lastAnalyzerArrival }
        }
        guard wantsSpectra else {
            analyzerReceiver.deferUntilForeground(data, at: lastAnalyzerArrival)
            return
        }
        let generation = analyzerGeneration
        analyzerReceiver.receive(data, wireBytes: wire.count, boot:boot, audit:Self.liveBench || StreamTrace.checkSamples) { [weak self] snapshots, rates in
            guard let self, self.analyzerGeneration == generation, self.wantsRawStream else { return }
            if !snapshots.isEmpty {
                let now = SpectrumPlayhead.now
                let floor = self.reserveFloor(at: now, gaps: self.streamLossTimes.filter { now - $0 <= 4 }.count)
                for snapshot in snapshots { self.spectra.append(snapshot, at: now, reserveFloor: floor, style: self.playbackStyle) }
                if self.liveStatus != "Streaming" { self.liveStatus = "Streaming" }
            }
            if let rates, self.analyzerForeground {
                let newGaps = max(0, rates.gapEvents - (self.liveReception?.gapEvents ?? 0))
                let now = SpectrumPlayhead.now
                if StreamTrace.enabled {
                    let clock = self.spectra.clock
                    StreamTrace.log("rx packets=\(rates.packetCount) Bps=\(Int(rates.bytesPerSecond)) audioHz=\(rates.sampleRates[0]) fftHz=\(rates.completeSpectraPerSecond) gaps=\(rates.gapEvents) missingPCM=\(rates.missingNativeSamples[0]) missingXYZ=\(rates.missingNativeSamples[1]) clipPCM=\(rates.clippedPackets[0]) clipXYZ=\(rates.clippedPackets[1]) invalid=\(rates.invalidPackets) phoneDrops=\(rates.phoneDrops) limit=\(clock?.limit ?? 0) cursor=\(clock?.position(at: now) ?? 0) hold=\(max(0,(clock?.started ?? now)-now))")
                }
                let old = self.liveReception?.missingNativeSamples ?? [0, 0]
                if rates.missingNativeSamples[0] > old[0] || rates.missingNativeSamples[1] > old[1] {
                    self.rawDeliveryLoss.record(at: now)
                }
                if self.livePolicy == 0 && self.info?.managesAudioQueue != true {
                    let previousPolicy = self.requestedPolicy
                    self.bandwidth.update(missingPCM: rates.missingNativeSamples[0] - old[0],
                                          missingXYZ: rates.missingNativeSamples[1] - old[1],
                                          audioHz: rates.sampleRates[0], at: now)
                    if self.requestedPolicy != previousPolicy { self.reconcileAnalyzer() }
                }
                self.streamLossTimes = Array((self.streamLossTimes.filter { now - $0 <= 4 } +
                    Array(repeating: now, count: min(3, newGaps))).suffix(3))
                self.liveReception = rates
                self.liveBytesPerSecond = rates.bytesPerSecond
                self.liveDropCount = rates.gapEvents  // discontinuities in sample indices, per channel
                if Self.bench {
                    let s = self.spectra.live
                    let line = "MMLIVE t=\(Date().timeIntervalSince1970) boot=\(boot) packets=\(rates.packetCount) Bps=\(Int(rates.bytesPerSecond)) gaps=\(rates.gapEvents) phoneDrops=\(rates.phoneDrops) invalid=\(rates.invalidPackets) pcm=\(rates.samples[0]) imu=\(rates.samples[1]) pcmHz=\(rates.sampleRates[0]) imuHz=\(rates.sampleRates[1]) soundHz=\(s?.sound?.peakHz ?? -1) vibHz=\(s?.vibration?.peakHz ?? -1) sharedHz=\(s?.sharedHz ?? -1) fftHz=\(rates.completeSpectraPerSecond) missingPCM=\(rates.missingNativeSamples[0]) missingXYZ=\(rates.missingNativeSamples[1]) end=\(s?.time ?? -1)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                }
            }
        }
    }

    private func benchLog(_ text: String) {
        if Self.bench { FileHandle.standardOutput.write(Data(("MMBENCH " + text + "\n").utf8)) }
    }
    @Published var connection = "Waiting for Bluetooth" {
        didSet {
            guard oldValue != connection else { return }
            logConnection(connection)
            StreamTrace.log("connection=\(connection)")
            benchLog("state=" + connection)
        }
    }
    @Published var events: [Event] = []
    @Published var feedback = ""
    @Published var ready = false
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var journalEpoch: UInt32 = 0, eventKeys = Set<String>()
    private var cursor: UInt32 = 0, latest: UInt32 = 0
    private var pending: UInt32?, partial: [UInt8] = [], timer: DispatchWorkItem?
    private var retries = 0
    private var lastAlarm: UInt32 = 0
    private var storing = true
    private var archiveURL: URL?
    private func loadArchive(_ id: UUID?) {
        cursor = 0; events = []; storing = true; journalEpoch = 0; eventKeys = []
        archiveURL = id.map { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("history-\($0.uuidString).json") }
        guard let url = archiveURL, FileManager.default.fileExists(atPath:url.path) else { return }
        do {
            let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf:url))
            cursor = archive.cursor; events = archive.events; journalEpoch = archive.epoch ?? 0; eventKeys = Set(events.map(\.archiveKey))
        } catch { storing = false; feedback = "Saved history could not be read. Export or restore the archive before syncing." }
    }
    struct Candidate: Identifiable {
        let peripheral: CBPeripheral, rssi: Int
        var id: UUID { peripheral.identifier }
    }
    @Published var candidates: [Candidate] = []
    @Published var sensorName = "MechMote"
    @Published var rssi: Int?
    @Published var info: DeviceInfo?
    @Published var status: SensorStatus?
    @Published var details: SensorCounters?
    @Published var measurements: [Measurement] = []
    private(set) var measurementReceivedAt: Date?
    @Published var validAt: Date?
    @Published private(set) var verifiedWindow: Measurement?
    @Published private(set) var lastConnection = UserDefaults.standard.object(forKey: "lastConnection") as? Date
    @Published private(set) var connectionLog: [String] = []
    @Published private(set) var rebooted = false
    @Published private(set) var rememberedID = UserDefaults.standard.string(forKey: "lastSensorID").flatMap(UUID.init(uuidString:))
    @Published var asksForPIN = false
    @Published private(set) var secureCounter: UInt32?
    @Published private(set) var secureMeasurements = false
    @Published private(set) var measurementEnabled = false
    private var pendingControl: [UInt8]?
    private var appliedControl: [UInt8]?
    private var controlTimeout: DispatchWorkItem?
    private var loggedFirstWindow = false
    func enableMeasurements(_ enabled: Bool) {
        guard ready, secureMeasurements, enabled || lab.active == nil else { return }
        measurementEnabled = enabled
        if !enabled { resetAnalyzer(); monitorSeries.pause(); verifiedWindow = nil }
        reconcileAnalyzer()
    }
    private func reconcileSecureStream() {
        guard ready, let p = device, let input = chars[uuid(32)], let exchange else { return }
        let flags: UInt8 = measurementEnabled && wantsLevels ? (wantsRawStream ? 3 : 1) : 0
        let powerFlag: UInt8 = securePower && analyzerForeground ? 4 : 0
        let control: [UInt8] = [0x51, flags | powerFlag, UInt8(requestedPolicy)]
        if pendingControl == nil, control != appliedControl {
            do {
                let wire = try exchange.seal(control)
                pendingControl = control
                p.writeValue(wire, for: input, type: .withResponse)
                let timeout = DispatchWorkItem { [weak self] in
                    guard let self, self.exchange === exchange, self.pendingControl == control else { return }
                    self.fail("The sensor did not confirm the stream settings. Reconnect to try again.")
                }
                controlTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now()+5, execute: timeout)
            } catch { fail(error.localizedDescription) }
        }
        if flags & 2 == 0 {
            if analyzerWatch != nil || lastAnalyzerArrival != 0 { resetAnalyzer() }
            liveStatus = measurementEnabled ? "Monitor" : "Measurement stopped"
        } else if let appliedControl, appliedControl[1] & 2 != 0 {
            if wantsSpectra && analyzerWatch == nil { watchAnalyzer() }
            if lastAnalyzerArrival == 0 { liveStatus = "Waiting for samples" }
        }
    }
    private var retryPINFor: UUID?
    private var pinTarget: CBPeripheral?
    private var attemptPIN: String?
    private var exchange: SensorSecuritySession?
    private var secureBoot: UInt32?
    private var installationReceipt: [UInt8]?
    private var installationPIN: String?
    func verifyInstallation(receipt: [UInt8], pin: String?) {
        installationReceipt = receipt; installationPIN = pin
    }
    func endInstallVerification() {
        installationReceipt = nil; installationPIN = nil
    }
    private var securityStage = 0

    func answerPIN(_ pin: String) {
        guard let p = pinTarget, SensorPIN.valid(pin) else { cancelAttempt(); return }
        pinTarget = nil; asksForPIN = false
        attemptPIN = pin; connectTransport(p)
    }
    private func securePacket(_ id: CBUUID, _ wire: Data, from p: CBPeripheral) throws {
        guard let input = chars[uuid(32)] else { throw SensorSecurityError.profile }
        let bytes = [UInt8](wire)
        if id == uuid(34), securityStage == 0 {
            let metadata = try SensorAccessMetadata(bytes)
            logConnection("Sensor access state \(metadata.state); secure notifications active")
            let salt = try metadata.verificationSalt()
            guard let pin = attemptPIN else { throw SensorSecurityError.pin }
            connection = "Verifying sensor PIN"
            let session = SensorSecuritySession()
            exchange = session; securityStage = 1
            Task {
                do {
                    let request = try await Task.detached { try session.start(pin: pin, salt: salt) }.value
                    guard self.exchange === session, self.device === p, self.securityStage == 1 else { return }
                    self.securityStage = 2
                    p.writeValue(request, for: input, type: .withResponse)
                } catch { if self.exchange === session { self.fail(error.localizedDescription) } }
            }
        } else if id == uuid(33), bytes.first == 2, securityStage == 2, let exchange {
            logConnection("Received sensor proof")
            retryPINFor = p.identifier
            let proof = try exchange.finish(Array(bytes.dropFirst()))
            securityStage = 3
            p.writeValue(proof, for: input, type: .withResponse)
        } else if id == uuid(33), bytes.first == 4, securityStage >= 3, let exchange {
            let body = try exchange.open(Array(bytes.dropFirst()))
            if securityStage == 4 && secureMeasurements {
                switch body.first {
                case 0x52:
                    guard body.count == 3, let pendingControl,
                          body.dropFirst().elementsEqual(pendingControl.dropFirst()) else { throw SensorSecurityError.frame }
                    controlTimeout?.cancel(); controlTimeout = nil
                    appliedControl = pendingControl; self.pendingControl = nil
                    levelsActive = body[1] & 1 != 0 && measurementEnabled
                    appliedWirePolicy = Int(body[2])
                    reconcileSecureStream()
                case 17:
                    guard ready, securePower, body.count == 5 else { throw SensorSecurityError.frame }
                    receive(uuid(17), Data(body.dropFirst()), from: p)
                case 6, 7, 8, 10, 12:
                    guard let channel = body.first else { throw SensorSecurityError.frame }
                    if channel == 7 {
                        guard let frame = SensorStatus(Array(body.dropFirst())), frame.boot == secureBoot else { throw SensorSecurityError.frame }
                    }
                    if [8, 10, 12].contains(channel) && !measurementEnabled { return }
                    receive(uuid(Int(channel)), Data(body.dropFirst()), from: p)
                default: throw SensorSecurityError.frame
                }
                return
            }
            let reading = try SecureCounterReading(body, installationReceipt: installationReceipt)
            guard securityStage == 3 || !reading.supportsMeasurements else { throw SensorSecurityError.frame }
            let boot = reading.boot, count = reading.count
            if let current = secureCounter, (secureBoot != boot || count <= current) { throw SensorSecurityError.frame }
            if securityStage == 3 {
                logConnection("Authenticated sensor receipt verified")
                connectionDeadline?.cancel(); connectionDeadline = nil
                if rememberSelection, let pin = attemptPIN {
                    try SensorPIN.remember(pin, for:p.identifier)
                    if let old = rememberedID, old != p.identifier { try SensorPIN.forget(old) }
                    rememberedID = p.identifier
                    UserDefaults.standard.set(p.identifier.uuidString, forKey:"lastSensorID")
                }
                lastConnection = Date()
                if let lastConnection { UserDefaults.standard.set(lastConnection, forKey:"lastConnection") }
                retryPINFor = nil; attemptPIN = nil; securityStage = 4
                secureMeasurements = reading.supportsMeasurements
                connection = secureMeasurements ? "Reading sensor status" : "PIN verified · test firmware"
                if secureMeasurements { watchHandshake(p, seconds: 8) }
            }
            if !secureMeasurements, secureCounter != nil, count == 2 {
                UserDefaults.standard.set(Date(), forKey: "lastAdvancingSecureCounter")
            }
            secureBoot = boot; secureCounter = count
        } else { throw SensorSecurityError.frame }
    }
    private var rememberSelection = false
    private var explicitReconnect = false
    private static let pairingState = "Pairing needs attention"
    @Published private(set) var needsPairingRepair = false
    var pairingInstructions: String {
        "Open iPhone Settings → Bluetooth. Under My Devices, tap ⓘ beside \(sensorName), then Forget This Device. Return here and find the sensor again."
    }
    private var retired = false
    var connectedPeripheralID: UUID? { device?.identifier }
    var remembersCurrent: Bool { device != nil && device?.identifier == rememberedID }
    private func logConnection(_ text: String) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--mm-link-trace") {
            FileHandle.standardOutput.write(Data(("MMLINK " + text + "\n").utf8))
        }
        #endif
        connectionLog.append(Date().formatted(date: .omitted, time: .standard) + "  " + text)
        if connectionLog.count > 30 { connectionLog.removeFirst() }
    }
    private func logFailure(_ stage: String, _ error: Error?) {
        let detail = (error as NSError?).map { "\($0.domain) \($0.code): \($0.localizedDescription)" } ?? "No reason supplied by iOS"
        let message = "\(stage): \(detail)"
        logConnection(message)
        benchLog(message)
    }
    @Published var missingWindows: UInt64 = 0
    @Published var partialWindows = 0
    @Published var autoReconnect = UserDefaults.standard.object(forKey:"autoReconnect") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoReconnect,forKey:"autoReconnect")
            if !autoReconnect {
                reconnectWork?.cancel()
                if connection == "Reconnecting" { disconnect() }
            }
        }
    }
    private var wantsConnection = !UserDefaults.standard.bool(forKey:"manuallyDisconnected")
    private var reconnectWork: DispatchWorkItem?
    private var connectionDeadline: DispatchWorkItem?
    private var cancellingForRecovery = false
    private var backoff = 1
    private var decoder = LiveDecoder()
    @Published private(set) var statistics: StatisticsMemory?
    @Published private(set) var statsCurrent = false
    @Published private(set) var resetPeriod: UInt32?
    @Published private(set) var statsMessage = ""
    private var resetTimeout: DispatchWorkItem?
    private var statsOwner: String?
    private var statisticsReadPending = false

    private func selectStatistics(_ hardware: String?) {
        guard hardware != statsOwner else { return }
        statsOwner = hardware
        statsCurrent = false; statsMessage = ""
        statistics = hardware.flatMap { UserDefaults.standard.data(forKey: "levelStatistics-" + $0) }
            .flatMap { try? JSONDecoder().decode(StatisticsMemory.self, from: $0) }
        if let statistics { benchLog("stats_cache seconds=\(statistics.current.seconds) period=\(statistics.current.period)") }
    }
    private func readStatistics() {
        guard analyzerForeground, ready, info?.supportsStatistics == true, !statisticsReadPending, let device, let ch = chars[uuid(13)] else { return }
        statisticsReadPending = true
        device.readValue(for: ch)
    }
    private func receiveStatistics(_ bytes: [UInt8]) {
        statisticsReadPending = false
        guard let hardware = statsOwner, ready, let snapshot = SensorStatistics(bytes),
              snapshot.boot == status?.boot else { return }
        var memory = statistics ?? StatisticsMemory(current: snapshot)
        memory.update(snapshot)
        statistics = memory; statsCurrent = true
        if let data = try? JSONEncoder().encode(memory) {
            UserDefaults.standard.set(data, forKey: "levelStatistics-" + hardware)
        }
        if let resetPeriod, resetPeriod != snapshot.period {
            finishReset("New period started.")
        }
        benchLog("stats boot=\(snapshot.boot) period=\(snapshot.period) seconds=\(snapshot.seconds) sound=\(snapshot.sound.count) vibration=\(snapshot.vibration.count) flash=\(snapshot.persistent)")
    }
    var canResetStatistics: Bool {
        ready && statsCurrent && statistics?.current.persistent == true && resetPeriod == nil
    }
    private func finishReset(_ message: String) {
        resetTimeout?.cancel(); resetTimeout = nil; resetPeriod = nil; statsMessage = message
    }
    func startNewPeriod() {
        guard canResetStatistics, let period = statistics?.current.period, chars[uuid(3)] != nil else { return }
        resetPeriod = period; statsMessage = "Waiting for sensor confirmation…"
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishReset("Sensor did not confirm the new period. Check the connection and try again.")
        }
        resetTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now()+45, execute: timeout)
        write(3,[1,4] + le(period,4))
    }
    private var chartOwner: UInt64?
    #if DEBUG
    private var simulateLostPairing = ProcessInfo.processInfo.arguments.contains("--mm-sim-lost-pairing")
    private let simulateLinkLoss = ProcessInfo.processInfo.arguments.contains("--mm-sim-link-loss")
    private var simTimer: Timer?
    private var simTick = 0, simImu = 0, simEpoch = 0.0
    private var simRawFrom: Double?, simFresh = [true, true]
    #endif
    private var preferred: UUID? { rememberedID }
    override init() {
        super.init()
        lab.demandChanged = { [weak self] in
            self?.reconcileAnalyzer()
            self?.reconcileTelemetry()
        }
        loadArchive(preferred)
        if let preferred { selectStatistics(UserDefaults.standard.string(forKey: "hardware-" + preferred.uuidString)) }
        if ![0,1,2,4,8].contains(livePolicy) { livePolicy = 1 }
        #if DEBUG
        if Self.liveBench, let option = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--mm-live-policy=") }),
           let value = Int(option.dropFirst("--mm-live-policy=".count)), [0,1,2,4,8].contains(value) { livePolicy = value }
        #endif
    }
    func startBluetooth() {
        guard !retired else { return }
        #if DEBUG
        if Self.simulated { if wantsConnection { simulatorStart() }; return }
        #endif
        if central == nil { central = CBCentralManager(delegate:self, queue:.main) }
    }
    func resetLocalApplication() throws {
        try SensorPIN.forget(nil)
        try lab.reset()
        // Detach delegates and invalidate pending work before removing its persistence targets.
        retired = true; storing = false
        central?.delegate = nil; device?.delegate = nil
        cancelAttempt()
        let files = FileManager.default
        let directories = [files.urls(for: .documentDirectory, in: .userDomainMask)[0],
                           files.urls(for: .cachesDirectory, in: .userDomainMask)[0], files.temporaryDirectory]
        for directory in directories where files.fileExists(atPath: directory.path) {
            for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                if (name.hasPrefix("history-") && url.pathExtension == "json") || name.hasPrefix("mechmote-") {
                    try files.removeItem(at: url)
                }
            }
        }
        let notifications = UNUserNotificationCenter.current()
        notifications.removeAllPendingNotificationRequests()
        notifications.removeAllDeliveredNotifications()
        if let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
    }
    func cancelAttempt() {
        pinTarget = nil; asksForPIN = false
        wantsConnection = false; explicitReconnect = false; choosingManually = false
        if needsPairingRepair { needsPairingRepair = false; feedback = "" }
        reconnectWork?.cancel(); central?.stopScan()
        if let device { central?.cancelPeripheralConnection(device) }
        resetLink(); candidates = []; connection = "Disconnected"
        #if DEBUG
        simulatorStop()
        #endif
    }
    func forgetDevice() {
        if let rememberedID { do { try SensorPIN.forget(rememberedID) } catch { feedback = error.localizedDescription; return } }
        rememberSelection = false
        rememberedID = nil
        UserDefaults.standard.removeObject(forKey:"lastSensorID")
        if needsPairingRepair || connection == "Reconnecting" || connection == "Waiting for device" { cancelAttempt() }
    }
    func rememberCurrent(_ enabled: Bool) {
        guard let device else { return }
        rememberSelection = enabled
        if !enabled {
            if remembersCurrent { forgetDevice() }
        } else if ready && !remembersCurrent {
            rememberedID = device.identifier
            UserDefaults.standard.set(device.identifier.uuidString, forKey:"lastSensorID")
        }
    }
    func reconnectNow() {
        if needsPairingRepair { browse(); return }
        #if DEBUG
        if Self.simulated { wantsConnection = true; simulatorStart(); return }
        #endif
        guard let id = preferred else { browse(); return }
        startBluetooth()
        guard device == nil else { return }
        choosingManually = false; explicitReconnect = true; wantsConnection = true
        UserDefaults.standard.set(false, forKey:"manuallyDisconnected")
        guard allowsConnectionWork, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [uuid(0)]).first { $0.identifier == id }
        if let p = connected ?? central.retrievePeripherals(withIdentifiers:[id]).first {
            logConnection(connected == nil ? "Trying remembered sensor" : "Reusing system connection")
            attach(p); connection = "Reconnecting"
        }
        else { scan() }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        benchLog("radio=\(central.state.rawValue) auth=\(CBManager.authorization.rawValue)")
        reconnectWork?.cancel()
        guard !retired else { return }
        if central.state == .poweredOn {
            guard allowsConnectionWork else { return }
            if wantsConnection && choosingManually { scan() }
            else if wantsConnection && (autoReconnect || explicitReconnect), preferred != nil { reconnectNow() }
            else if Self.bench && wantsConnection { scan() }
            else { connection = needsPairingRepair ? Self.pairingState : "Disconnected" }
        } else {
            resetLink()
            candidates = []; connection = "Bluetooth unavailable"
        }
    }
    private var choosingManually = false
    var bluetoothMessage: String? {
        switch central?.state {
        case .poweredOff: return "Turn on Bluetooth to find your sensor."
        case .unauthorized: return "Allow Bluetooth access for MechMote in iPhone Settings."
        case .unsupported: return "Bluetooth is unavailable on this device."
        default: return nil
        }
    }
    func browse() {
        if needsPairingRepair { needsPairingRepair = false; feedback = "" }
        #if DEBUG
        if Self.simulated { wantsConnection = true; simulatorStart(); return }
        #endif
        startBluetooth()
        if !ready && device != nil { cancelAttempt() }
        guard device == nil else { return }
        feedback = ""
        wantsConnection = true; choosingManually = true; explicitReconnect = false
        reconnectWork?.cancel()
        if central.state == .poweredOn { if central.isScanning { central.stopScan() }; scan() }
    }
    private var allowsConnectionWork: Bool { wantsLevels || alertsEnabled }
    private func scan() {
        guard allowsConnectionWork, central.state == .poweredOn, device == nil, !central.isScanning else { return }
        candidates = []; connection = choosingManually || preferred == nil ? "Searching" : "Waiting for device"
        central.scanForPeripherals(withServices:[uuid(0)])
    }
    func select(_ candidate: Candidate, remember: Bool? = nil) {
        guard device == nil else { return }
        wantsConnection = true; UserDefaults.standard.set(false, forKey:"manuallyDisconnected")
        let choice = remember ?? (UserDefaults.standard.object(forKey:"rememberNextSensor") as? Bool ?? true)
        rssi = candidate.rssi; attach(candidate.peripheral, remember: choice)
    }
    private func attach(_ p: CBPeripheral, remember: Bool? = nil) {
        guard allowsConnectionWork, device == nil, central.state == .poweredOn else { return }
        guard pinTarget == nil else { return }
        choosingManually = false; rememberSelection = remember ?? (p.identifier == preferred)
        reconnectWork?.cancel(); central.stopScan()
        if !rememberSelection && rememberedID == p.identifier {
            do { try SensorPIN.forget(p.identifier) } catch { fail(error.localizedDescription); return }
            rememberedID = nil; UserDefaults.standard.removeObject(forKey:"lastSensorID")
        }
        do {
            if let installationPIN {
                attemptPIN = installationPIN; self.installationPIN = nil
            } else {
                attemptPIN = rememberSelection && retryPINFor != p.identifier ? try SensorPIN.load(p.identifier) : nil
            }
        }
        catch { fail(error.localizedDescription); return }
        guard attemptPIN != nil else {
            pinTarget = p; asksForPIN = true; connection = "Enter sensor PIN"; return
        }
        connectTransport(p)
    }
    private func connectTransport(_ p: CBPeripheral) {
        guard allowsConnectionWork, device == nil, central.state == .poweredOn else { cancelAttempt(); return }
        selectStatistics(UserDefaults.standard.string(forKey: "hardware-" + p.identifier.uuidString))
        device = p; sensorName = p.name ?? "MechMote"; connection = "Connecting"
        central.connect(p)
        watchHandshake(p, seconds: 8)
    }

    private func watchHandshake(_ p: CBPeripheral, seconds: Double) {
        connectionDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self, weak p] in
            guard let self, let p, self.device === p, !self.ready, self.wantsConnection,
                  self.allowsConnectionWork else { return }
            if self.securityStage == 4 {
                if self.secureMeasurements { self.fail("The sensor did not send its measurement profile. Reconnect to try again.") }
                return
            }
            if self.connection == "Checking sensor access" { self.fail("The sensor did not report its access state. Reconnect to try again."); return }
            if self.securityStage > 0 { self.fail("PIN verification timed out. Check the sensor and try again."); return }
            self.recoverHandshake(p, reason: "Timed out while " + self.connection.lowercased())
        }
        connectionDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: deadline)
    }

    private func recoverHandshake(_ p: CBPeripheral, reason: String) {
        guard device === p, !cancellingForRecovery else { return }
        logConnection(reason)
        connectionDeadline?.cancel()
        cancellingForRecovery = true
        connection = "Reconnecting"
        if p.state == .disconnected { resumeDiscovery(after: p) }
        else { central.cancelPeripheralConnection(p) }
    }

    private func resumeDiscovery(after p: CBPeripheral) {
        guard cancellingForRecovery, device === p else { return }
        resetLink()
        guard wantsConnection, allowsConnectionWork, central.state == .poweredOn else {
            connection = "Disconnected"; return
        }
        if preferred != p.identifier { choosingManually = true }
        logConnection("Looking for a current sensor advertisement")
        scan()
    }
    func disconnect() {
        if lab.active != nil { lab.interrupt("Sensor disconnected manually."); lab.stop() }
        wantsConnection = false; UserDefaults.standard.set(true, forKey:"manuallyDisconnected")
        cancelAttempt()
    }
    private func resetLink(drain: Bool = false) {
        controlTimeout?.cancel(); controlTimeout = nil; appliedControl = nil; pendingControl = nil
        secureMeasurements = false; measurementEnabled = false; loggedFirstWindow = false
        exchange = nil; attemptPIN = nil; secureCounter = nil; secureBoot = nil; securityStage = 0
        pinTarget = nil; asksForPIN = false
        updatePower(.unknown); lastPowerRequest = -.infinity
        connectionDeadline?.cancel(); connectionDeadline = nil; cancellingForRecovery = false
        lab.interrupt("BLE connection interrupted.")
        verifiedWindow = nil; rebooted = false
        statsCurrent = false; statisticsReadPending = false
        if resetPeriod != nil { finishReset("Disconnected. Reconnect to check the active period.") }
        persist(); timer?.cancel(); pending = nil; partial = []; chars = [:]; ready = false
        info = nil; status = nil; details = nil; rssi = nil; device = nil
        pendingTelemetry.removeAll(); pendingEventSubscriptions.removeAll()
        if !drain, let clock = slowClock { slowClock = clock.limited(to: clock.position(at: SpectrumPlayhead.now)) }
        monitorSeries.pause(drain: drain); levelsRequest = nil; levelsActive = false
        radioStrength = RadioStrength()
        resetAnalyzer(clearHistory: !drain, drain: drain);liveSupported = false;notificationRequest = nil;policyWrite = nil;appliedWirePolicy = nil
        liveStatus = liveRequested ? "Waiting for sensor" : "Monitor"
        decoder.disconnect(); partialWindows = decoder.interrupted
    }
    func clearGraph() { slowClock = nil; measurements = []; validAt = nil; measurementReceivedAt = nil; monitorSeries.clear() }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String:Any], rssi RSSI:NSNumber) {
        guard allowsConnectionWork, device == nil else { return }
        if !candidates.contains(where: { $0.id == peripheral.identifier }) {
            logConnection(peripheral.identifier == preferred ? "Remembered sensor advertised" : "Another MechMote advertised")
        }
        candidates.removeAll { $0.id == peripheral.identifier }
        candidates.append(Candidate(peripheral:peripheral,rssi:RSSI.intValue))
        if wantsConnection && !choosingManually && (autoReconnect || explicitReconnect) && preferred == peripheral.identifier { attach(peripheral) }
        else if Self.bench && wantsConnection && preferred == nil && peripheral.name == "MechMote" {
            attach(peripheral)
        }
    }
    private func retryConnection() {
        guard allowsConnectionWork, wantsConnection, autoReconnect, rememberSelection, preferred != nil, central.state == .poweredOn else { return }
        connection = "Reconnecting"
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantsConnection, self.autoReconnect else { return }; self.scan()
        }
        reconnectWork?.cancel(); reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline:.now()+Double(backoff),execute:work); backoff = min(backoff*2,16)
    }
    func centralManager(_ central:CBCentralManager,didFailToConnect p:CBPeripheral,error:Error?) {
        guard device === p else { return }
        if cancellingForRecovery { resumeDiscovery(after: p); return }
        logFailure("Connection attempt failed", error)
        if handlePairingFailure(error) { return }
        resetLink(); feedback = error?.localizedDescription ?? "Connection failed"; connection = "Disconnected"; retryConnection()
    }
    func centralManager(_ central:CBCentralManager,didConnect p:CBPeripheral) {
        guard wantsConnection, device === p else { central.cancelPeripheralConnection(p);return }
        guard !cancellingForRecovery else { central.cancelPeripheralConnection(p); return }
        watchHandshake(p, seconds: 10)
        connection = "Discovering"; p.delegate = self
        latest = 0; partial = []; pending = nil; lastAlarm = 0
        loadArchive(p.identifier); p.discoverServices([uuid(0)])
    }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral p:CBPeripheral,error:Error?) {
        guard device === p else { return }
        if cancellingForRecovery { resumeDiscovery(after: p); return }
        if connection == "Checking sensor access" {
            fail("The sensor disconnected before reporting its access state. Reconnect to try again."); return
        }
        if connection == "Verifying sensor PIN" && (2...3).contains(securityStage) {
            retryPINFor = p.identifier
            fail("Verification ended. Check the PIN and retry after the sensor’s waiting period."); return
        }
        logFailure("Link disconnected while \(connection)", error)
        if handlePairingFailure(error) { return }
        resetLink(drain: wantsConnection && wantsRawStream); connection = "Disconnected"
        if allowsConnectionWork && wantsConnection && autoReconnect && preferred == p.identifier && central.state == .poweredOn {
            reconnectNow()
        }
    }
    private func handlePairingFailure(_ error: Error?) -> Bool {
        guard let error = error as NSError?, error.domain == CBErrorDomain,
              error.code == CBError.Code.peerRemovedPairingInformation.rawValue else { return false }
        wantsConnection = false; explicitReconnect = false
        reconnectWork?.cancel()
        needsPairingRepair = true
        if let device, device.state != .disconnected { central.cancelPeripheralConnection(device) }
        resetLink()
        feedback = error.localizedDescription
        connection = Self.pairingState
        return true
    }
    private func fail(_ message:String) {
        logConnection("Connection failed at step \(securityStage). \(message)")
        cancelAttempt()
        feedback = message; connection = "Error"
    }
    func peripheral(_ p:CBPeripheral,didDiscoverServices error:Error?) {
        guard device === p else { return }
        if handlePairingFailure(error) { return }
        guard !cancellingForRecovery else { return }
        if let error { recoverHandshake(p, reason: error.localizedDescription); return }
        guard let service = p.services?.first(where:{$0.uuid == uuid(0)}) else {
            fail("Service unavailable"); return
        }
        p.discoverCharacteristics([32,33,34].map(uuid),for:service)
    }
    func peripheral(_ p:CBPeripheral,didDiscoverCharacteristicsFor service:CBService,error:Error?) {
        guard device === p else { return }
        if handlePairingFailure(error) { return }
        guard !cancellingForRecovery else { return }
        if let error { recoverHandshake(p, reason: error.localizedDescription); return }
        for c in service.characteristics ?? [] { chars[c.uuid] = c }
        guard let input = chars[uuid(32)], input.properties.contains(.write),
              let output = chars[uuid(33)], output.properties.contains(.notify),
              chars[uuid(34)]?.properties.contains(.read) == true,
              p.maximumWriteValueLength(for: .withResponse) >= 66 else {
            fail(SensorSecurityError.profile.localizedDescription); return
        }
        connection = "Checking sensor access"
        watchHandshake(p, seconds: 25)
        p.setNotifyValue(true, for: output)
    }
    private var pendingTelemetry: Set<CBUUID> = []
    private func reconcileTelemetry() {
        guard let device else { return }
        for index in [7, 8] {
            // During locked Live or Record, keep boot/status and the RMS source supported by this firmware.
            let wanted = analyzerForeground || (!ready && allowsConnectionWork) || (index == 7 && wantsRawStream) || (index == 8 && needsSlowLevels)
            let id = uuid(index)
            guard let c = chars[id], c.isNotifying != wanted, pendingTelemetry.insert(id).inserted else { continue }
            device.setNotifyValue(wanted, for: c)
        }
    }
    private var historyOpen = false
    private var pendingEventSubscriptions: Set<CBUUID> = []
    var hasEventHistory: Bool { ready && chars[uuid(1)] != nil && chars[uuid(5)] != nil }
    var canSyncClock: Bool { ready && chars[uuid(3)] != nil }

    func setHistoryOpen(_ open: Bool) {
        guard historyOpen != open else { return }
        historyOpen = open
        if !open { timer?.cancel(); pending = nil; partial = []; persist() }
        updateEventSubscriptions()
    }

    private func updateEventSubscriptions() {
        guard ready, let device else { return }
        // Journal status and pages are needed only while browsing. Live sensor alerts are independent.
        for (index, wanted) in [(1, historyOpen && analyzerForeground), (5, historyOpen && analyzerForeground), (4, alertsEnabled)] {
            let id = uuid(index)
            guard let ch = chars[id], ch.isNotifying != wanted, !pendingEventSubscriptions.contains(id) else { continue }
            pendingEventSubscriptions.insert(id)
            device.setNotifyValue(wanted, for: ch)
        }
    }

    private func checkReady() {
        guard !ready, !cancellingForRecovery, info != nil, status != nil, device != nil else { return }
        guard secureMeasurements && securityStage == 4 && chars[uuid(33)]?.isNotifying == true else { return }
        connectionDeadline?.cancel(); connectionDeadline = nil
        ready = true; backoff = 1; feedback = ""; connection = "Connected"
        if lab.wantsRaw, let active = lab.active, active.sensor.identity == labSensor?.identity {
            measurementEnabled = true
        }
        readPower()
        explicitReconnect = false
        if rememberSelection { rememberCurrent(true) }
        lastConnection = Date()
        UserDefaults.standard.set(lastConnection, forKey:"lastConnection")
        UserDefaults.standard.set(false,forKey:"manuallyDisconnected")
        readStatistics(); reconcileAnalyzer(); reconcileTelemetry(); updateEventSubscriptions()
    }
    func peripheral(_ p:CBPeripheral,didReadRSSI RSSI:NSNumber,error:Error?) {
        if device === p && error == nil && (-120...0).contains(RSSI.intValue) {
            radioStrength.record(RSSI.intValue, at: SpectrumPlayhead.now)
            rssi = RSSI.intValue
        }
    }
    func peripheral(_ p:CBPeripheral,didUpdateNotificationStateFor c:CBCharacteristic,error:Error?) {
        if c.uuid == uuid(33) {
            guard device === p else { return }
            guard error == nil, c.isNotifying, let meta = chars[uuid(34)] else {
                fail("Could not start secure notifications."); return
            }
            p.readValue(for: meta); return
        }
        guard device === p else { return }
        if handlePairingFailure(error) { return }
        if cancellingForRecovery { return }
        if pendingTelemetry.remove(c.uuid) != nil {
            if let error {
                if !ready { recoverHandshake(p, reason: error.localizedDescription) } else { feedback = error.localizedDescription }
                return
            }
            checkReady(); reconcileTelemetry()
            return
        }
        if pendingEventSubscriptions.remove(c.uuid) != nil {
            if let error { feedback = error.localizedDescription; return }
            if analyzerForeground && historyOpen && c.isNotifying {
                if c.uuid == uuid(1) { p.readValue(for: c) }
                next()
            }
            updateEventSubscriptions()
            return
        }
        if c.uuid == uuid(12) {
            levelsRequest = nil
            levelsActive = error == nil && c.isNotifying
            benchLog("monitor_levels=\(levelsActive)")
            if let error { feedback = error.localizedDescription; return }
            reconcileLevels(); return
        }
        if c.uuid == uuid(10) {
            notificationRequest = nil
            if let error { resetAnalyzer();liveStatus = error.localizedDescription;return }
            reconcileAnalyzer();return
        }
        if let error { if c.uuid == uuid(7) || c.uuid == uuid(8) { fail(error.localizedDescription) };return }
        checkReady()
    }
    private func write(_ index: Int, _ bytes: [UInt8]) {
        guard let ch = chars[uuid(index)] else { return }
        device?.writeValue(Data(bytes), for: ch, type: .withResponse)
    }
    // CONFIG requires encryption. Only a confirmed user action may initiate this write.
    func syncClock() {
        guard canSyncClock else { return }
        write(3,[1,3] + le(UInt32(Date().timeIntervalSince1970),4))
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard device === p else { return }
        if handlePairingFailure(error) { return }
        if c.uuid == uuid(32), let error { fail(error.localizedDescription); return }
        if c.uuid == uuid(3), resetPeriod != nil {
            if let error { finishReset(error.localizedDescription); return }
            // ATT write completion precedes the firmware command queue. Confirm the new period by reading it.
            readStatistics(); return
        }
        if c.uuid == uuid(11) {
            if let error {
                policyWrite = nil;feedback = error.localizedDescription;return
            }
            p.readValue(for:c);return
        }
        if let error { feedback = error.localizedDescription }
    }
    private func persist() {
        guard storing, let url = archiveURL else { return }
        do { try JSONEncoder().encode(Archive(cursor: cursor, events: events, epoch: journalEpoch)).write(to: url, options: .atomic) }
        catch { feedback = "History save failed: \(error.localizedDescription)" }
    }
    private func next() {
        guard analyzerForeground, ready, historyOpen, chars[uuid(5)]?.isNotifying == true, storing,
              pending == nil, cursor < latest else { return }
        pending = cursor + 1; partial = []; retries = 0; requestPage()
    }
    private func requestPage() {
        guard let pending else { return }
        write(5,[1]+le(pending,4)+[UInt8(partial.count)])
        timer?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.pending != nil else { return }
            if self.retries < 2 { self.retries += 1; self.requestPage() }
            else { self.feedback = "History transfer interrupted"; self.pending = nil }
        }
        timer = timeout; DispatchQueue.main.asyncAfter(deadline: .now()+3, execute: timeout)
    }
    func retry() { next() }
    private func history(_ bytes: [UInt8]) {
        guard bytes.count == 20, let id = pending, uint(bytes,4,4) == id, Int(bytes[2]) == partial.count else { return }
        timer?.cancel()
        if bytes[1] == 0 {
            let n = Int(bytes[3]); guard n == min(12,32-partial.count) else { pending = nil; feedback = "Invalid history page"; return }
            partial += bytes[8..<(8+n)]
            if partial.count < 32 { retries = 0; requestPage(); return }
            guard var e = Event(partial), e.id == id else { pending = nil; feedback = "Invalid record"; return }
            e.journalEpoch = journalEpoch
            if e.kind != 10, eventKeys.insert(e.archiveKey).inserted { events.append(e) }
        } else if bytes[1] != 1 { pending = nil; feedback = "History request rejected"; return }
        cursor = id; pending = nil
        if cursor % 16 == 0 || cursor == latest { persist() }
        next()
    }
    // Deviation alerts are experimental. A release build never subscribes to them, whatever was stored earlier.
    @Published private(set) var alertsEnabled = MonitorLink.research && UserDefaults.standard.bool(forKey:"localAlertsEnabled") {
        didSet { if alertsEnabled != oldValue { updateEventSubscriptions() } }
    }
    func setAlerts(_ enable: Bool) {
        guard Self.research else { return }
        if !enable {
            alertsEnabled = false; UserDefaults.standard.set(false, forKey:"localAlertsEnabled"); return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert,.sound]) { [weak self] allowed, _ in
            DispatchQueue.main.async {
                guard let self, !self.retired else { return }
                self.alertsEnabled = allowed
                UserDefaults.standard.set(allowed, forKey:"localAlertsEnabled")
                if !allowed { self.feedback = "Allow notifications in iPhone Settings to receive sensor alerts." }
            }
        }
    }
    private func notify(_ id: UInt32) {
        guard alertsEnabled, lastAlarm != id, let device else { return }; lastAlarm = id
        let content = UNMutableNotificationContent()
        content.title = "MechMote"; content.body = "Sustained deviation from the calibrated profile."; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "\(device.identifier)-\(id)", content: content, trigger: nil))
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard device === p, !cancellingForRecovery else { return }
        guard c.uuid == uuid(33) || c.uuid == uuid(34) else { return }
        do {
            if let error { throw error }
            guard let wire = c.value else { throw SensorSecurityError.frame }
            try securePacket(c.uuid, wire, from:p)
        } catch { fail(error.localizedDescription) }
    }
    private func receive(_ id: CBUUID, _ data: Data, from p: CBPeripheral?) {
        if id == uuid(16) || id == uuid(17) {
            guard ready else { return }
            updatePower(SensorPower(packet: data))
            return
        }
        if id == uuid(10) { analyzerData(data);return }
        if !analyzerForeground, ready {
            if id == uuid(13) { statisticsReadPending = false; if resetPeriod == nil { return } }
            if id == uuid(7) && !wantsRawStream { return }
            if id == uuid(8) && !needsSlowLevels { return }
            if id == uuid(12) && !wantsLevels { return }
            if [1, 5, 9].contains(where: { uuid($0) == id }) { return }
        }
        if lab.wantsRaw {
            let kind: LabKind? = id == uuid(8) ? .summary : id == uuid(12) ? .levels : id == uuid(4) ? .event : nil
            if let kind { lab.append(kind, data, sensorID: labSensor?.identity) }
        }
        let b = [UInt8](data)
        if id == uuid(13) { receiveStatistics(b); return }
        if id == uuid(12) {
            guard ready, let level = MonitorLevel(b), level.boot == status?.boot else { return }
            let now = SpectrumPlayhead.now
            monitorSeries.add(level, at: now, reserveFloor: reserveFloor(at: now, gaps: monitorSeries.deliveryLoss.count(at: now)), style: playbackStyle, publish: analyzerForeground)
            #if DEBUG
            if Self.bench && level.tick % 25 == 0 {
                let text = "MMFAST t=\(Date().timeIntervalSince1970) boot=\(level.boot) tick=\(level.tick) received=\(monitorSeries.received) missing=\(monitorSeries.lost) invalid=\(monitorSeries.invalid) flags=\(level.flags) xyz=\(level.x),\(level.y),\(level.z) pcm=\(level.sound) raw=\(chars[uuid(10)]?.isNotifying ?? false)\n"
                FileHandle.standardOutput.write(Data(text.utf8))
            }
            #endif
            return
        }
        if id == uuid(11) {
            let submitted = policyWrite;policyWrite = nil
            guard b.count >= 2, b[0] == 1, [0,1,2,4,8,16].contains(Int(b[1])) else { feedback = "Unsupported stream configuration";return }
            appliedWirePolicy = Int(b[1])
            if submitted == requestedPolicy && submitted != appliedWirePolicy {
                feedback = "Sensor did not apply the requested stream profile";return
            }
            reconcileAnalyzer();return
        }
        if id == uuid(6) {
            guard let p, let decoded = DeviceInfo(b) else { fail("Unsupported device info");return }
            let key = "hardware-" + p.identifier.uuidString
            let identity = String(decoded.identity,radix:16)
            if let stored = UserDefaults.standard.string(forKey:key), stored != identity {
                fail("Device hardware identity changed");return
            }
            if let chartOwner, chartOwner != decoded.identity {
                clearGraph(); decoder = LiveDecoder();missingWindows = 0;partialWindows = 0
            }
            selectStatistics(identity)
            chartOwner = decoded.identity
            liveSupported = decoded.supportsAnalyzer && secureMeasurements
            UserDefaults.standard.set(identity,forKey:key);info = decoded;checkReady();return
        }
        if id == uuid(7) {
            guard let value = SensorStatus(b) else { fail("Unsupported sensor status");return }
            if let previous = status, previous.boot != value.boot {
                updatePower(.unknown); lastPowerRequest = -.infinity
                lab.interrupt("Sensor restarted."); statsCurrent = false; verifiedWindow = nil; resetAnalyzer(clearHistory: true); reconcileAnalyzer()
            }
            if let identity = info?.identity {
                let key = "setupBoot-" + String(identity, radix: 16)
                if let old = UserDefaults.standard.object(forKey:key) as? NSNumber, old.uint32Value != value.boot {
                    rebooted = true; logConnection("Device restarted")
                }
                if UserDefaults.standard.object(forKey:key) as? NSNumber != NSNumber(value:value.boot) {
                    UserDefaults.standard.set(NSNumber(value:value.boot),forKey:key)
                }
            }
            if let last = measurements.last, last.boot != value.boot { clearGraph() }
            status = value;checkReady()
            readPower()
            if !statsCurrent || resetPeriod != nil || value.uptime % 5 == 0 { readStatistics() }
            return
        }
        if id == uuid(9) { details = SensorCounters(b);return }
        if id == uuid(8) {
            guard ready, let m = decoder.receive(b), m.boot == status?.boot else { return }
            if measurements.last?.boot != m.boot { measurements = []; validAt = nil }
            let now = SpectrumPlayhead.now
            if slowClock == nil || measurements.isEmpty { slowClock = .live(first: m.centre, at: now, style: playbackStyle) }
            else { slowClock?.receive(through: m.centre, at: now, reserveFloor: reserveFloor(at: now, gaps: 0), style: playbackStyle) }
            measurementReceivedAt = Date()
            measurements.append(m)
            let capacity = 302 + Int(SpectrumPlayhead.historyAhead)
            if measurements.count > capacity { measurements.removeFirst(measurements.count - capacity) }
            if m.flags == 0 && m.micCount > 0 && m.imuCount > 0 {
                validAt = Date(); verifiedWindow = m
                if secureMeasurements && !loggedFirstWindow {
                    loggedFirstWindow = true
                    UserDefaults.standard.set(Date(), forKey: "lastVerifiedSecureWindow")
                }
            }
            benchLog("t=\(Date().timeIntervalSince1970) wireBytes=\(b.count) boot=\(m.boot) seq=\(m.seq) flags=\(m.flags) pcm=\(m.micCount) imu=\(m.imuCount) vibr=\(m.values[3]) sound=\(m.values[4]) lost=\(decoder.missing) partial=\(decoder.interrupted)")
            missingWindows = decoder.missing;partialWindows = decoder.interrupted
            if analyzerForeground, m.seq%5 == 0, let p { if analyzerWatch == nil { p.readRSSI() };if let ch = chars[uuid(9)] { p.readValue(for:ch) } };return
        }
        guard b.first == 1 else { feedback = "Unsupported BLE version";return }
        switch id {
        case uuid(1) where historyOpen && b.count == 16:
            latest = uint(b,4,4)
            if latest < cursor { journalEpoch &+= 1; lastAlarm = 0; pending = nil; partial = []; timer?.cancel(); cursor = 0; persist() }
            let capacity = uint(b,12,4)
            if latest > capacity && cursor < latest-capacity { cursor = latest-capacity; feedback = "Older records expired on the sensor" }
            next()
        case uuid(4) where b.count == 8:
            let id = uint(b,4,4); if b[1] == 5 { notify(id) }
        case uuid(5): history(b)
        default: break
        }
    }
    func assignEvent(_ key: String, machineName: String?) {
        guard storing, let i = events.firstIndex(where: { $0.archiveKey == key }) else { return }
        events[i].machineName = machineName; persist()
    }
    private func csvMachine(_ name: String?) -> String {
        guard let name else { return "" }
        return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    var csv: String {
        let heading = "id,boot,millis,kind,channel,reason,profile,ref_hz,a,b,c,journal_epoch,machine"
        return ([heading] + events.map { "\($0.id),\($0.boot),\($0.tick),\($0.kind),\($0.channel),\($0.reason),\($0.profile),\(Double($0.ref10)/10),\($0.a),\($0.b),\($0.c),\($0.journalEpoch ?? 0),\(csvMachine($0.machineName))" }).joined(separator:"\n")
    }
}

#if DEBUG
/// Synthetic sensor for the simulator (`--mm-sim-sensor`). It produces the same packets as the firmware
/// and feeds them to the production decoders, so Live, recording, replay and comparison can be exercised
/// without a radio. Timing follows the firmware: 40 ms level windows, one-second summaries, 16 kHz PCM and
/// 416 Hz XYZ, with raw samples starting about 1.4 s after they are requested.
extension MonitorLink {
    private static let simBoot: UInt32 = 7
    private static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
    fileprivate func simulatorStart() {
        guard simTimer == nil, connection != "Connecting", !retired else { return }
        connection = "Connecting"; sensorName = "MechMote (simulated)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.wantsConnection, self.simTimer == nil, !self.retired else { return }
            if self.simulateLostPairing {
                self.simulateLostPairing = false
                _ = self.handlePairingFailure(CBError(.peerRemovedPairingInformation))
                return
            }
            let identity: UInt64 = 0x51D0_5E45_0001
            var info: [UInt8] = [2, 0, 2, 4]
            info += Self.bytes(identity); info += Self.bytes(UInt16(16000)); info += Self.bytes(UInt16(416)); info += [4, 20, 0, 7]
            var status: [UInt8] = [2, 3]
            status += Self.bytes(Self.simBoot); status += Self.bytes(UInt32(2)); status += [UInt8](repeating: 0, count: 10)
            self.info = DeviceInfo(info); self.status = SensorStatus(status)
            self.selectStatistics("simulated"); self.chartOwner = identity
            self.liveSupported = true; self.levelsActive = true; self.appliedWirePolicy = self.livePolicy; self.rssi = -52
            self.ready = true; self.feedback = ""; self.connection = "Connected"; self.lastConnection = Date()
            UserDefaults.standard.set(false, forKey:"manuallyDisconnected")
            if self.events.isEmpty {
                for (n, kind) in [(1, 1), (2, 3), (3, 5)] {
                    var record: [UInt8] = [1, UInt8(kind), 0, 0]
                    record += Self.bytes(UInt32(n)); record += Self.bytes(Self.simBoot); record += Self.bytes(UInt32(n * 1500))
                    record += [UInt8](repeating: 0, count: 16)
                    if let event = Event(record) { self.events.append(event) }
                }
            }
            // Sensor time starts two seconds after its boot.
            let charging = ProcessInfo.processInfo.arguments.contains("--mm-sim-charging")
            self.receive(uuid(17), Data([1, charging ? 3 : 1, 0xd8, 0x0e]), from: nil)
            self.simTick = 50; self.simImu = Int((50 * 0.04 * 416).rounded(.up))
            self.simEpoch = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.simulatorStep() }
            RunLoop.main.add(timer, forMode: .common)
            self.simTimer = timer
            self.reconcileAnalyzer()
        }
    }
    fileprivate func simulatorStop() {
        simTimer?.invalidate(); simTimer = nil; simRawFrom = nil
    }
    fileprivate func simulatorReconcile() {
        guard ready else { liveStatus = liveRequested ? "Waiting for sensor" : "Monitor"; return }
        simTimer?.fireDate = wantsLevels ? Date() : .distantFuture
        if !wantsRawStream {
            if lastAnalyzerArrival != 0 { resetAnalyzer() }
            simRawFrom = nil; liveStatus = liveRequested ? "Paused in background" : "Monitor"
        } else if simRawFrom == nil {
            simRawFrom = ProcessInfo.processInfo.systemUptime + 1.4; simFresh = [true, true]
            liveStatus = "Starting stream"
        }
    }
    private func simulatorStep() {
        guard ready else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let due = 50 + Int((now - simEpoch) / 0.04)
        // After a pause, continue from the present. The skipped windows are a real gap.
        if due - simTick > 50 { simTick = due - 1; simImu = Int((Double(simTick) * 0.04 * 416).rounded(.up)) }
        while simTick < due { simulatorEmit(simTick, streaming: simRawFrom.map { now >= $0 } ?? false); simTick += 1 }
    }
    private func simulatorEmit(_ k: Int, streaming: Bool) {
        let t0 = Double(k) * 0.04
        if simulateLinkLoss, k.isMultiple(of: 50) {
            radioStrength.record((10..<24).contains(t0) ? -92 : -55, at: SpectrumPlayhead.now)
        }
        // A slowly breathing 29.5 Hz machine with a tone at four times that frequency.
        let breath: Double = 1 + 0.4 * sin(2 * Double.pi * t0 / 5)
        let loud: Double = 1500 + 900 * sin(2 * Double.pi * t0 / 7)
        let lsb: Double = 0.000122 * 9.80665, half = 0.5.squareRoot()
        var pcm = [Int16](repeating: 0, count: 640)
        var square = 0.0
        for i in 0..<640 {
            let n = k * 640 + i
            let phase: Double = 2 * Double.pi * Double(n) / 16000
            var v: Double = 0.6 * sin(118 * phase)
            v += 0.25 * sin(236 * phase)
            v += 0.1 * sin(1180 * phase)
            v = loud * v + Double(n * 7919 % 121 - 60)
            pcm[i] = Int16(max(-32000, min(32000, v))); square += v * v
        }
        let sound = min(1, sqrt(square / 640) / 32768)
        let rms: [Double] = [350 * breath * half * lsb, 200 * half * lsb, 120 * breath * half * lsb]
        var level: [UInt8] = [1, 0]
        level += Self.bytes(Self.simBoot); level += Self.bytes(UInt32(k))
        for axis in rms { level += Self.bytes(UInt16(min(65535, axis * 1000))) }
        level += Self.bytes(Float(sound).bitPattern)
        receive(uuid(12), Data(level), from: nil)
        if streaming {
            func packet(_ channel: UInt8, first: Int, count: Int, period: UInt32, samples: [Int16]) -> Data {
                let boundary = simFresh[Int(channel) - 1]
                simFresh[Int(channel) - 1] = false
                let last = (UInt64(first + count - 1) * UInt64(period) + 32768) >> 16
                var b: [UInt8] = [1, channel, boundary ? 1 : 0, 1]
                b += Self.bytes(Self.simBoot); b += Self.bytes(UInt32(first)); b += Self.bytes(last); b += Self.bytes(period)
                for s in samples { b += Self.bytes(s) }
                return Data(b)
            }
            for part in 0..<4 {
                // In the link-loss fixture, omit one 10 ms PCM notification before the longer IMU outage.
                if simulateLinkLoss && k == 175 && part == 1 { continue }
                analyzerData(packet(1, first: k * 640 + part * 160, count: 160, period: 4_096_000,
                                    samples: Array(pcm[(part * 160)..<(part * 160 + 160)])))
            }
            let end = Int((Double(k + 1) * 0.04 * 416).rounded(.up))
            if end > simImu && !(simulateLinkLoss && (15..<24).contains(t0)) {
                var xyz: [Int16] = []
                for j in simImu..<end {
                    let turn: Double = 2 * Double.pi * 29.5 * Double(j) / 416
                    xyz.append(Int16(350 * breath * sin(turn)))
                    xyz.append(Int16(200 * sin(2 * turn)))
                    xyz.append(Int16(8192 + 120 * breath * sin(turn + 1)))
                }
                analyzerData(packet(2, first: simImu, count: end - simImu, period: 157_538_462, samples: xyz))
            }
        }
        simImu = Int((Double(k + 1) * 0.04 * 416).rounded(.up))
        guard (k + 1) % 25 == 0 else { return }
        let seq = UInt32((k + 1) / 25)
        let total = sqrt(rms.reduce(0) { $0 + $1 * $1 })
        let values: [Double] = [rms[0], rms[1], rms[2], total, sound, sound * 1.5, total * 1.5]
        var summary: [UInt8] = [2, 0x80]
        summary += Self.bytes(seq); summary += Self.bytes(Self.simBoot)
        summary += Self.bytes(UInt64(seq - 1) * 1_000_000)
        summary += Self.bytes(UInt32(16000)); summary += Self.bytes(UInt32(416)); summary += Self.bytes(UInt32(0))
        summary += [UInt8](repeating: 0, count: 16)
        for value in values { summary += Self.bytes(Float(value).bitPattern) }
        receive(uuid(8), Data(summary), from: nil)
        if seq % 5 == 0 {
            var memory: [UInt8] = [1, 1, 0, 0]
            memory += Self.bytes(Self.simBoot); memory += Self.bytes(UInt32(1)); memory += Self.bytes(seq)
            for value in [sound, total] {
                memory += Self.bytes(seq); memory += Self.bytes(Float(value * 0.9).bitPattern); memory += Self.bytes(Float(value * 1.4).bitPattern)
            }
            receive(uuid(13), Data(memory), from: nil)
        }
    }
}
#endif

/// Only the Monitor subscribes to redraws from this ring. Settings and navigation stay idle.
final class MonitorSeries: ObservableObject {
    private var ring = [MonitorLevel?](repeating: nil, count: 25 * (300 + Int(SpectrumPlayhead.historyAhead) + 2))
    private(set) var clock: SpectrumPlayhead?
    private var lastPublish = -Double.infinity, lastReadout = -Double.infinity
    private var head = 0, count = 0
    private(set) var received = 0, lost = 0, invalid = 0
    private(set) var lastReceived: Date?
    private(set) var readout: MonitorLevel?
    private(set) var lastReceipt: Double?
    private(set) var deliveryLoss = RecentDeliveryLoss()
    private var trackLoss = false
    var latest: MonitorLevel? { count == 0 ? nil : ring[(head + ring.count - 1) % ring.count] }
    func clear() {
        objectWillChange.send()
        deliveryLoss = RecentDeliveryLoss(); lastReceipt = nil
        clock = nil; lastPublish = -.infinity; lastReadout = -.infinity
        head = 0; count = 0; received = 0; lost = 0; invalid = 0; lastReceived = nil; readout = nil; trackLoss = false
    }
    func pause(drain: Bool = false) {
        trackLoss = false
        deliveryLoss = RecentDeliveryLoss(); lastReceipt = nil
        if !drain, let clock { self.clock = clock.limited(to: clock.position(at: SpectrumPlayhead.now)) }
        objectWillChange.send()
    }
    func add(_ point: MonitorLevel, at now: Double, reserveFloor: Double, style: LivePlaybackStyle, publish: Bool = true) {
        if let prior = latest {
            if prior.boot != point.boot || (prior.tick > 0xF0000000 && point.tick < 0x10000000) { clear() }
            else {
                guard point.tick > prior.tick else { return }
                if trackLoss, point.tick - prior.tick > 1 {
                    lost += Int(point.tick - prior.tick - 1)
                    deliveryLoss.record(at: now)
                }
            }
        }
        if trackLoss { clock?.receive(through: point.centre, at: now, reserveFloor: reserveFloor, style: style) }
        else { clock = .live(first: point.centre, at: now, style: style) }
        // Display clocks draw between arrivals. Publish occasional limits and numeric values.
        if !trackLoss || now - lastPublish >= (style == .responsive ? 0.10 : 0.20) || readout?.flags != point.flags {
            if publish { objectWillChange.send() }
            lastPublish = now
            if !trackLoss || now - lastReadout >= 0.2 || readout?.flags != point.flags {
                readout = point; lastReadout = now
            }
        }
        ring[head] = point; head = (head + 1) % ring.count; count = min(count + 1, ring.count)
        received += 1; if point.flags != 0 { invalid += 1 }
        trackLoss = true; lastReceived = Date(); lastReceipt = now
    }
    private func point(_ i: Int) -> MonitorLevel { ring[(head + ring.count - count + i) % ring.count]! }
    private func firstIndex(at time: Double) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if point(mid).centre < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    func contiguousReserve(from cursor: Double) -> Double {
        var through = cursor
        for i in firstIndex(at: cursor + 1e-7)..<count {
            let level = point(i)
            guard level.centre - through <= 0.040001, level.flags == 0 else { break }
            through = level.centre
        }
        return through - cursor
    }
    func samples(in interval: ClosedRange<Double>, axis: Int) -> [TrendSample] {
        let lo = firstIndex(at: interval.lowerBound)
        var result: [TrendSample] = [], prior: UInt32?
        for i in lo..<count {
            let p = point(i)
            if p.centre > interval.upperBound { break }
            result.append(TrendSample(time: p.centre, level: p.value(axis), continues: prior.map { p.tick == $0 &+ 1 } ?? false))
            prior = p.tick
        }
        return result
    }
}
