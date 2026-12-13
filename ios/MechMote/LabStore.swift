import Combine
import Foundation

private struct MachineCatalog: Codable {
    var machines: [LabMachine] = []
    // Committed deletion intent survives interruption between the catalogue and session writes.
    var deleting: UUID?
    var cascade = false
}

final class LabStore: ObservableObject {
    let root: URL
    @Published private(set) var machines: [LabMachine] = []
    @Published private(set) var sessions: [LabSession] = []
    @Published private(set) var loaded = false
    @Published private(set) var active: LabSession?
    @Published var problem: String?
    @Published var finished: UUID?
    private let maintenance = DispatchQueue(label: "MechMote.lab.open", qos: .userInitiated)
    private var writer: LabWriter?
    private var waiting = false, retired = false
    var demandChanged: (() -> Void)?
    var wantsRaw: Bool { writer != nil }
    @Published private(set) var summaryIssues: [UUID: String] = [:]
    private var summarizing = Set<UUID>()
    /// Computes the stored overview once per measurement and method version.
    func ensureSummary(_ id: UUID) {
        guard loaded, !retired, active?.id != id, summaryIssues[id] == nil, !summarizing.contains(id),
              let s = sessions.first(where: { $0.id == id }), s.summary?.version != LabSummary.current else { return }
        summarizing.insert(id)
        let raw = LabFiles.raw(folder(id)), manifest = LabFiles.manifest(folder(id)), duration = s.timelineDuration
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try LabAnalysis.overview(raw, duration: duration) }
            DispatchQueue.main.async {
                self.summarizing.remove(id)
                guard !self.retired, let i = self.sessions.firstIndex(where: { $0.id == id }) else { return }
                do {
                    let updated = try LabFiles.manifestLock.withLock {
                        var stored = try LabFiles.read(LabSession.self, manifest)
                        guard !stored.state.unfinished, stored.rawRevision == s.rawRevision, stored.bytes == s.bytes else { return stored }
                        stored.summary = try result.get()
                        try LabFiles.save(stored, manifest)
                        return stored
                    }
                    guard !updated.state.unfinished else { return }
                    self.sessions[i] = updated
                    if updated.rawRevision != s.rawRevision { self.ensureSummary(id) }
                } catch { self.summaryIssues[id] = error.localizedDescription }
            }
        }
    }
    @Published private(set) var storedBytes: UInt64?
    private func refreshFootprint() {
        maintenance.async {
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
            guard let files = FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: keys) else { return }
            var bytes: UInt64 = 0
            for case let file as URL in files {
                guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                bytes += UInt64(max(0,values.fileSize ?? 0))
            }
            DispatchQueue.main.async { if !self.retired { self.storedBytes = bytes } }
        }
    }
    func folder(_ id: UUID) -> URL { LabFiles.folder(root, id) }

    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MechMoteLab")) {
        self.root = root
        maintenance.async {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                var local = root, values = URLResourceValues()
                values.isExcludedFromBackup = true
                try local.setResourceValues(values)
                let url = root.appendingPathComponent("machines.json")
                var catalog = fm.fileExists(atPath: url.path) ? try LabFiles.read(MachineCatalog.self, url) : MachineCatalog()
                if catalog.deleting != nil { try Self.finishRemoval(&catalog, root: root) }
                var items: [LabSession] = [], issues: [String] = []
                for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where UUID(uuidString: dir.lastPathComponent) != nil {
                    do {
                        var s = try LabFiles.read(LabSession.self, LabFiles.manifest(dir))
                        guard s.id.uuidString == dir.lastPathComponent, s.format == 1, s.channels.count == 2, s.duration.isFinite, s.duration >= 0 else { throw LabIssue("Unsupported measurement manifest.") }
                        if s.state.unfinished { s = try LabWriter.recover(s, directory: dir) }
                        items.append(s)
                    } catch { issues.append("\(dir.lastPathComponent): \(error.localizedDescription)") }
                }
                let found = items.sorted { $0.created > $1.created }, machineList = catalog.machines, warning = issues.joined(separator: "\n")
                DispatchQueue.main.async {
                    guard !self.retired else { return }
                    self.sessions = found; self.machines = machineList; self.loaded = true; self.refreshFootprint()
                    if !warning.isEmpty { self.problem = warning }
                }
            } catch { DispatchQueue.main.async { if !self.retired { self.problem = error.localizedDescription } } }
        }
    }

    private func readyToEdit() throws {
        guard loaded && !retired else { throw LabIssue("Wait for the local library to finish opening.") }
    }
    func saveMachine(_ machine: LabMachine) throws {
        try readyToEdit()
        var m = machine
        m.mounting = LabComparisonAssessment.recorded(m.mounting) ?? ""
        m.orientation = LabComparisonAssessment.recorded(m.orientation) ?? ""
        m.position = LabComparisonAssessment.recorded(m.position) ?? ""
        m.name = m.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.name.isEmpty else { throw LabIssue("Enter a machine name.") }
        m.edited = Date()
        var list = machines.filter { $0.id != m.id }; list.append(m)
        try LabFiles.save(MachineCatalog(machines: list), root.appendingPathComponent("machines.json"))
        machines = list; refreshFootprint()
    }
    private static func finishRemoval(_ catalog: inout MachineCatalog, root: URL) throws {
        guard let id = catalog.deleting else { return }
        let fm = FileManager.default
        for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where UUID(uuidString: dir.lastPathComponent) != nil {
            let url = LabFiles.manifest(dir)
            var session = try LabFiles.read(LabSession.self, url)
            guard session.machineID == id else { continue }
            if catalog.cascade { try fm.removeItem(at: dir) }
            else { session.machineID = nil; try LabFiles.save(session, url) }
        }
        catalog.machines.removeAll { $0.id == id }; catalog.deleting = nil
        try LabFiles.save(catalog, root.appendingPathComponent("machines.json"))
    }
    func deleteMachine(_ id: UUID, cascade: Bool) throws {
        try readyToEdit()
        guard writer == nil else { throw LabIssue("Finish the recording before deleting a machine.") }
        var c = MachineCatalog(machines: machines, deleting: id, cascade: cascade)
        try LabFiles.save(c, root.appendingPathComponent("machines.json"))
        do { try Self.finishRemoval(&c, root: root) }
        catch { loaded = false; throw error }
        machines = c.machines; refreshFootprint()
        if cascade { sessions.removeAll { $0.machineID == id } }
        else { for i in sessions.indices where sessions[i].machineID == id { sessions[i].machineID = nil } }
    }
    func saveSession(_ s: LabSession) throws {
        try readyToEdit()
        guard let i = sessions.firstIndex(where: { $0.id == s.id }), s.id != active?.id else { throw LabIssue("Measurement is unavailable.") }
        let manifest = LabFiles.manifest(folder(s.id))
        sessions[i] = try LabFiles.manifestLock.withLock {
            var stored = try LabFiles.read(LabSession.self, manifest)
            guard !stored.state.unfinished else { throw LabIssue("Measurement recovery is in progress.") }
            stored.title = s.title; stored.notes = s.notes; stored.conditions = s.conditions; stored.machineID = s.machineID
            try LabFiles.save(stored, manifest)
            return stored
        }
        refreshFootprint()
    }
    func deleteSession(_ id: UUID) throws {
        try readyToEdit()
        guard active?.id != id else { throw LabIssue("Finish recording first.") }
        try FileManager.default.removeItem(at: folder(id)); sessions.removeAll { $0.id == id }; refreshFootprint()
    }
    func start(_ session: LabSession) throws {
        try readyToEdit()
        guard writer == nil else { throw LabIssue("A measurement is already active.") }
        writer = try LabWriter(root: root, session: session) { [weak self] value in
            DispatchQueue.main.async { self?.updated(value) }
        }
        active = session; waiting = false; demandChanged?()
    }
    private func updated(_ value: LabSession) {
        guard active?.id == value.id, !retired else { return }
        if value.state.unfinished {
            guard active?.state != .finalizing else { return }
            var v = value
            if waiting { v.state = .interrupted }; active = v
        } else {
            writer = nil; active = nil; sessions.insert(value, at: 0); finished = value.id; refreshFootprint(); demandChanged?()
            ensureSummary(value.id)
        }
    }
    func append(_ kind: LabKind, _ data: Data, sensorID: String?) {
        guard let writer, let session = active, session.state != .finalizing else { return }
        guard sensorID == session.sensor.identity else { interrupt("A different sensor connected."); return }
        if waiting {
            guard kind == .raw, SignalPacket(Array(data)) != nil else { return }
            waiting = false
        }
        writer.append(kind, data)
    }
    func interrupt(_ reason: String) {
        guard let writer, !waiting, !writer.closing else { return }
        waiting = true; active?.state = .interrupted
        writer.append(.interruption, Data(reason.utf8))
    }
    func stop() { guard let writer else { return }; active?.state = .finalizing; writer.finish() }
    func reset() throws {
        maintenance.sync {}
        writer?.finish(); writer?.drain()
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        retired = true; active = nil; writer = nil
    }
}
