import Charts
import SwiftUI

func labSize(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file) }
func labTime(_ seconds: Double) -> String { Duration.seconds(seconds.rounded()).formatted(.time(pattern: .hourMinuteSecond)) }

/// Shown on the tabs other than Live while a recording runs.
struct LabRecordBanner: View {
    @ObservedObject var lab: LabStore
    let open: () -> Void
    var body: some View {
        if let s = lab.active {
            HStack {
                Button(action: open) {
                    HStack {
                        Image(systemName: s.state == .recording ? "record.circle.fill" : "pause.circle")
                            .foregroundStyle(s.state == .recording ? .red : .orange)
                        Text(s.state == .finalizing ? "Saving" : s.state == .interrupted ? "Waiting for sensor" : "Recording")
                        Text(labTime(s.duration)).monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Recording, " + labTime(s.duration)).accessibilityHint("Opens Live")
                Button("Stop") { lab.stop() }.disabled(s.state == .finalizing).frame(minHeight: 44)
            }.padding(.horizontal).background(.bar)
        }
    }
}

/// Shown above the setup guide and the demo, where the tab bar is not available.
struct LabRecordingNotice: View {
    @ObservedObject var lab: LabStore
    var body: some View {
        if let s = lab.active {
            HStack {
                Label(s.state == .finalizing ? "Saving" : "Recording", systemImage: "record.circle").font(.subheadline)
                Spacer()
                Button("Stop") { lab.stop() }.disabled(s.state == .finalizing).frame(minHeight: 44)
            }.padding(.horizontal).background(.bar)
        }
    }
}

// MARK: - Library

struct MeasurementLibrary: View {
    let sensorReady: Bool
    let openLive: () -> Void
    let openSensor: () -> Void
    @EnvironmentObject private var lab: LabStore
    @AppStorage("libraryMachine") private var filter = ""
    @State private var machines = false
    @State private var pendingDeletion: LabSession?

    private var machine: LabMachine? { lab.machines.first { $0.id.uuidString == filter } }
    private var visible: [LabSession] {
        guard let machine else { return lab.sessions }
        return lab.sessions.filter { $0.machineID == machine.id }
    }

    var body: some View {
        List {
            if !lab.loaded {
                ProgressView("Opening library…")
            } else if lab.sessions.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No measurements yet").font(.headline)
                        Text("Connect a sensor, open Live and tap Record.").foregroundStyle(.secondary)
                        if sensorReady { Button("Open Live", action: openLive) }
                        else { Button("Open Sensor", action: openSensor) }
                    }.padding(.vertical, 4)
                }
            } else {
                Section {
                    if visible.isEmpty { Text("No measurements for this machine.").foregroundStyle(.secondary) }
                    ForEach(visible) { s in
                        NavigationLink { LabDetail(id: s.id) } label: { LabSessionRow(session: s) }
                            .accessibilityIdentifier("measurement-row-" + s.id.uuidString)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button {
                                    pendingDeletion = s
                                } label: {
                                    Label("Delete measurement", systemImage: "trash")
                                }
                                .tint(.red).accessibilityIdentifier("delete-measurement-row")
                            }
                    }
                } header: {
                    if let machine { Text(machine.name) }
                } footer: {
                    if let bytes = lab.storedBytes { Text("\(lab.sessions.count) measurements · \(labSize(bytes)) on this iPhone") }
                }
            }
        }
        .navigationTitle("Measurements").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Show", selection: $filter) {
                        Text("All measurements").tag("")
                        ForEach(lab.machines.sorted { $0.name < $1.name }) { Text($0.name).tag($0.id.uuidString) }
                    }
                    Button { machines = true } label: { Label("Machines…", systemImage: "gearshape.2") }
                } label: {
                    Image(systemName: machine == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("Filter by machine").accessibilityValue(machine?.name ?? "All measurements")
                .accessibilityIdentifier("machine-filter")
            }
        }
        .alert("Delete “\(pendingDeletion?.title ?? "")”?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { session in
            Button("Delete measurement", role: .destructive) {
                do { try lab.deleteSession(session.id) } catch { lab.problem = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Deletes this measurement and its original samples from this iPhone.")
        }
        .sheet(isPresented: $machines) { MachineList() }
        .onChange(of: lab.machines) { _, list in
            if !filter.isEmpty && !list.contains(where: { $0.id.uuidString == filter }) { filter = "" }
        }
    }
}

/// One row everywhere a measurement is listed: name, machine, date, length and a warning when incomplete.
struct LabSessionRow: View {
    let session: LabSession
    @EnvironmentObject private var lab: LabStore
    var body: some View {
        let machine = session.machineSnapshot?.name ?? lab.machines.first { $0.id == session.machineID }?.name
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                Text([machine, session.created.formatted(date: .abbreviated, time: .shortened), labTime(session.timelineDuration)]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if session.partial {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    .accessibilityLabel("Incomplete recording")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Machines

/// A machine is a label for filtering. Only its name is needed.
private struct MachineList: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var lab: LabStore
    @State private var edited: LabMachine?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(lab.machines.sorted { $0.name < $1.name }) { m in
                        Button { edited = m } label: {
                            HStack {
                                Text(m.name).foregroundStyle(.primary)
                                Spacer()
                                Text("\(lab.sessions.filter { $0.machineID == m.id }.count)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    Button { edited = LabMachine() } label: { Label("Add machine", systemImage: "plus") }.disabled(!lab.loaded)
                } footer: {
                    Text("Assign a measurement to a machine from its Edit details menu. The number is how many measurements a machine has.")
                }
            }
            .navigationTitle("Machines").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $edited) { MachineEditor(machine: $0) }
        }
    }
}

private struct MachineEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var lab: LabStore
    @State var machine: LabMachine
    @State private var error: String?
    @State private var remove = false
    private var existing: LabMachine? { lab.machines.first { $0.id == machine.id } }
    // Fields that earlier versions offered. They stay stored and editable when they already hold something.
    private var hasEarlierDetails: Bool {
        guard let m = existing else { return false }
        return ![m.type, m.maker, m.model, m.serial, m.position, m.orientation, m.mounting].allSatisfy(\.isEmpty) || m.photo != nil
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Machine name", text: $machine.name)
                    TextField("Notes", text: $machine.notes, axis: .vertical)
                }
                if hasEarlierDetails {
                    Section {
                        DisclosureGroup("Other saved details") {
                            TextField("Type", text: $machine.type)
                            TextField("Manufacturer", text: $machine.maker)
                            TextField("Model", text: $machine.model)
                            TextField("Serial number", text: $machine.serial)
                            TextField("Measurement position", text: $machine.position)
                            TextField("Orientation", text: $machine.orientation)
                            TextField("Mounting", text: $machine.mounting)
                            if machine.photo != nil { Button("Remove photo", role: .destructive) { machine.photo = nil } }
                        }
                    }
                }
                if existing != nil {
                    Section { Button("Delete machine", role: .destructive) { remove = true } }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(existing == nil ? "New machine" : "Machine").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try lab.saveMachine(machine); dismiss() } catch { self.error = error.localizedDescription }
                    }.disabled(machine.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog("Delete this machine?", isPresented: $remove, titleVisibility: .visible) {
                Button("Delete machine, keep measurements") { delete(false) }
                Button("Delete machine and all its measurements", role: .destructive) { delete(true) }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
    private func delete(_ cascade: Bool) {
        do { try lab.deleteMachine(machine.id, cascade: cascade); dismiss() } catch { self.error = error.localizedDescription }
    }
}

// MARK: - Detail

struct LabQuality: View {
    let session: LabSession
    var body: some View {
        ForEach(0..<2, id: \.self) { i in
            let c = session.channels[i]
            VStack(alignment: .leading, spacing: 3) {
                Text(i == 0 ? "Sound" : "Vibration").font(.subheadline.weight(.semibold))
                Text("\(c.samples) samples · \(c.gaps) breaks · \(c.clipped) clipped packets")
                if c.missingNative > 0 { Text("Missing native sample indices: \(c.missingNative)") }
                if let lo = c.minimumHz, let hi = c.maximumHz {
                    Text(String(format: "Sample rate %.1f–%.1f Hz", lo, hi))
                }
            }.font(.caption)
        }
        Text("Sensor timeline · " + replayTime(session.timelineDuration)).font(.caption)
        Text("Segments / interruptions · \(session.segments) / \(session.interruptions)").font(.caption)
        if session.unevenCoverage { Text("Channels cover different parts of the recording.").font(.caption) }
        if session.invalidPackets > 0 { Text("Invalid raw packets: \(session.invalidPackets)").font(.caption) }
        if let reason = session.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
    }
}

/// One screen per measurement: the result first, playback under it, the spectrum and technical data on demand.
struct LabDetail: View {
    let id: UUID
    @EnvironmentObject private var lab: LabStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var player = ReplayTransport()
    @State private var details = false
    @State private var detailRange: ClosedRange<Double>?
    @State private var spectrum = false
    @State private var remove = false
    @State private var editing = false
    @State private var exporting = false
    @State private var share = false
    @State private var file: URL?
    @State private var problem: String?
    @State private var picking = false
    @State private var other: UUID?

    var body: some View {
        if let s = lab.sessions.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        header(s)
                        Button("Compare…") { player.pause(); picking = true }
                            .frame(minHeight: 44).fixedSize(horizontal: true, vertical: false)
                            .disabled(lab.sessions.count < 2).accessibilityIdentifier("compare-with")
                    }
                    Picker("View", selection: $spectrum) {
                        Text("Levels").tag(false); Text("Spectrum").tag(true)
                    }.pickerStyle(.segmented).accessibilityIdentifier("replay-view")
                    if spectrum {
                        LabSpectrumReplay(session: s, raw: LabFiles.raw(lab.folder(id)), player: player)
                    } else { result(s) }
                    if let problem { Text(problem).foregroundStyle(.red) }
                }.padding(.horizontal, 16).padding(.vertical, 4)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) { PlaybackControls(player: player, duration: s.timelineDuration) }
            .toolbar(.hidden, for: .tabBar)
            .navigationTitle(s.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { player.pause(); details = true } label: { Label("Measurement details", systemImage: "info.circle") }
                        Button { player.pause(); editing = true } label: { Label("Edit details", systemImage: "pencil") }
                        Button { player.pause(); exporting = true } label: { Label(exporting ? "Preparing ZIP…" : "Export ZIP", systemImage: "square.and.arrow.up") }.disabled(exporting)
                        Button(role: .destructive) { remove = true } label: { Label("Delete", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("More").accessibilityIdentifier("measurement-menu")
                }
            }
            .navigationDestination(item: $other) { LabCompare(a: id, b: $0) }
            .task(id: id) { lab.ensureSummary(id) }
            .onChange(of: lab.loaded) { _, _ in lab.ensureSummary(id) }
            .task(id: exporting) { if exporting { await export(s) } }
            .task(id: player.run) { await player.advance(duration: s.timelineDuration) }
            .onChange(of: phase) { _, value in if value != .active { player.pause() } }
            .onDisappear { player.pause() }
            .sheet(isPresented: $details) {
                NavigationStack {
                    List {
                        Section("Recording quality") {
                            if let text = warning(s) { Text(text) }
                            LabQuality(session: s)
                        }
                        Section("Acquisition") {
                            LabeledContent("Sensor", value: s.sensor.identity)
                            LabeledContent("Firmware", value: s.sensor.firmware)
                            LabeledContent("Accelerometer range", value: "±\(s.sensor.range) g")
                            LabeledContent("Microphone gain", value: String(s.sensor.gain))
                            LabeledContent("Raw size", value: labSize(s.bytes))
                            Text(s.algorithm)
                        }
                    }.navigationTitle("Measurement details").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { details = false } }
                }
            }
            .sheet(isPresented: $editing) { LabEditSession(session: s) }
            .sheet(isPresented: $picking) {
                LabSessionPicker(excluding: id) { chosen in picking = false; player.pause(); other = chosen }
            }
            .sheet(isPresented: $share, onDismiss: { if let file { try? FileManager.default.removeItem(at: file) }; file = nil }) {
                if let file { HistoryShareSheet(url: file) }
            }
            .confirmationDialog("Delete this measurement and its original samples?", isPresented: $remove, titleVisibility: .visible) {
                Button("Delete measurement", role: .destructive) {
                    do { try lab.deleteSession(id); dismiss() } catch { problem = error.localizedDescription }
                }
            }
        } else {
            Text("This measurement is no longer available.").foregroundStyle(.secondary)
        }
    }

    private func header(_ s: LabSession) -> some View {
        let machine = s.machineSnapshot?.name ?? lab.machines.first { $0.id == s.machineID }?.name
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text([machine, s.created.formatted(date: .abbreviated, time: .shortened), labTime(s.timelineDuration)]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let warning = warning(s) {
                    Button { player.pause(); details = true } label: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).frame(width: 44, height: 44)
                    }.accessibilityLabel(warning).accessibilityIdentifier("measurement-warning")
                }
            }.frame(minHeight: 44)
            if !s.conditions.isEmpty { Text(s.conditions).font(.subheadline) }
            if !s.notes.isEmpty { Text(s.notes).font(.subheadline) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Says what is incomplete instead of a bare "Partial".
    private func warning(_ s: LabSession) -> String? {
        if let rates = s.summary?.audioRates, rates.count > 1 {
            let changes = rates.dropFirst().prefix(3).map { "\(labTime($0.second)) → \(Int(($0.hz / 1000).rounded())) kHz" }
            return "Sound bandwidth changed during the recording (" + changes.joined(separator: ", ") + (rates.count > 4 ? ", …" : "") + ")."
        }
        guard s.partial else { return nil }
        if s.state == .failed || s.state == .incomplete, let reason = s.reason { return reason }
        if s.segments > 1 || s.interruptions > 0 { return "The recording was interrupted and has separate segments." }
        if s.channels.contains(where: { $0.clipped > 0 }) { return "Some samples were clipped." }
        return "The recording has gaps or uneven coverage."
    }

    @ViewBuilder private func result(_ s: LabSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let summary = s.summary, summary.version == LabSummary.current, summary.soundRMS == nil, summary.vibrationRMS == nil {
                Text("This recording has no complete 250 ms stretch of samples, so there is no level to show.")
                    .font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("summary-empty")
            } else if let summary = s.summary {
                Text("Whole recording RMS").font(.subheadline.weight(.semibold))
                if summary.version != LabSummary.current { Text("Saved overview · limited detail").font(.caption) }
                LevelPanels {
                    reading(.vibration, summary.vibrationRMS)
                    reading(.sound, summary.soundRMS)
                }
                LabLevelExplorer(session: s, summary: summary, raw: LabFiles.raw(lab.folder(id)), player: player, part: $detailRange)
            } else if let issue = lab.summaryIssues[id] {
                Label("The recording could not be summarised. " + issue, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            } else {
                ProgressView("Reading recording…").frame(maxWidth: .infinity, minHeight: 120)
            }
        }.instrumentTile()
    }

    private func reading(_ channel: PlotChannel, _ value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(channel.rawValue, systemImage: channel.symbol).font(.caption).foregroundStyle(channel.tint)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(channel.levelText(value)).font(.title2.weight(.semibold).monospacedDigit())
                Text(channel.unit + " RMS").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(channel == .vibration ? "Vibration RMS of the whole recording" : "Sound RMS of the whole recording")
        .accessibilityValue(value == nil ? "Unavailable" : channel.levelText(value) + " " + channel.unit)
        .accessibilityIdentifier(channel == .vibration ? "summary-vibration" : "summary-sound")
    }

    private func export(_ s: LabSession) async {
        defer { exporting = false }
        let dir = lab.folder(id)
        let worker = Task.detached { try LabExport.zip(s, directory: dir) }
        do {
            let url = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            if Task.isCancelled { try? FileManager.default.removeItem(at: url); return }
            file = url; share = true
        } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
}

struct LabLevelDot: Identifiable {
    let second: Double, value: Double?, run: Int
    var id: Double { second }
}

private struct LabLevelExplorer: View {
    let session: LabSession, summary: LabSummary, raw: URL
    @ObservedObject var player: ReplayTransport
    @Binding var part: ClosedRange<Double>?
    @StateObject private var detail = LabCourseDetail()
    private var local: [[LabLevelDot]]? { detail.dots }
    // A short clip fits on a single spectrum viewport. Draw its individual windows immediately.
    var shownInterval: ClosedRange<Double>? {
        part ?? (session.timelineDuration <= SpectrumBuffer.seconds && summary.extrema != nil ? 0...session.timelineDuration : nil)
    }
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(part == nil ? "Whole recording" : "Time detail").font(.subheadline.bold())
                Spacer()
                if session.timelineDuration > SpectrumBuffer.seconds {
                    Button(part == nil ? "Zoom at cursor" : "Show whole") {
                        if part != nil { part = nil } else { zoom(player.position) }
                    }.frame(minHeight: 44)
                }
            }
            if let part { Text(replayTime(part.lowerBound) + " – " + replayTime(part.upperBound)).font(.caption.monospacedDigit()) }
            ForEach([PlotChannel.vibration, .sound], id: \.self) { ch in
                let channel = ch == .sound ? 0 : 1
                HStack {
                    Text(ch.rawValue + " · " + ch.unit).font(.caption.weight(.semibold))
                    Spacer()
                    if let point = local?[channel].last(where: { $0.second <= player.position }),
                       player.position-point.second < 0.1, let rms = point.value {
                        Text(ch.levelText(rms) + " · 250 ms ending " + replayTime(point.second)).font(.caption.monospacedDigit())
                    }
                }
                LabCourse(summary: summary, channel: ch, domain: shownInterval ?? 0...max(session.timelineDuration,0.000001),
                          position: player.position, local: local?[channel] ?? (part == nil ? nil : [])) { second in
                    player.pause(); player.seek(second)
                    if shownInterval == nil { zoom(second) }
                }
            }
            if shownInterval != nil, local == nil {
                if let problem = detail.problem { Text(problem).foregroundStyle(.secondary) } else { ProgressView("Reading time detail…") }
            }
            if let gaps = summary.gaps, gaps.contains(where: { gap in
                guard let part else { return true }
                return LabTime.seconds(gap.endUs) >= part.lowerBound && LabTime.seconds(gap.startUs) <= part.upperBound
            }) { Label("Shaded bands mark gaps or uncertain continuity.", systemImage: "rectangle.dashed").font(.caption) }
        }
        .task(id: LabCourseRequest(raw: raw, revision: session.rawRevision, interval: shownInterval)) {
            await detail.load(LabCourseRequest(raw: raw, revision: session.rawRevision, interval: shownInterval))
        }
    }
    private func zoom(_ at: Double) {
        let w = summary.step, center = floor(at / w) * w
        part = max(0,center - w/2)...min(session.timelineDuration,center + 1.5*w)
    }
}

struct LabCourseRequest: Equatable {
    let raw: URL, revision: UUID?, interval: ClosedRange<Double>?
}

@MainActor final class LabCourseDetail: ObservableObject {
    @Published private(set) var dots: [[LabLevelDot]]?
    @Published private(set) var problem: String?
    private var index: [LabCheckpoint]?
    private var request: LabCourseRequest?

    func load(_ next: LabCourseRequest) async {
        if next.raw != request?.raw || next.revision != request?.revision { index = nil }
        request = next; dots = nil; problem = nil
        guard let part = next.interval else { return }
        let url = next.raw, cached = index
        let worker = Task.detached {
            let marks = try cached ?? LabAnalysis.index(url)
            var dots = [[LabLevelDot](), [LabLevelDot]()], run = [0,0]
            var previous: LabPoint?
            let mark = marks.last { $0.second <= part.lowerBound - Double(RealtimeAnalyzer.patience)/1e6 - 0.3 } ?? LabCheckpoint()
            try LabAnalysis.visit(url, interval: part, from: mark) { point in
                if let previous, point.frame.segment != previous.frame.segment || point.second-previous.second > 0.101 {
                    run[0] += 1; run[1] += 1
                }
                previous = point
                for (ch,signal) in [point.frame.sound, point.frame.vibration].enumerated() {
                    if signal == nil { run[ch] += 1 }
                    dots[ch].append(LabLevelDot(second: point.second, value: signal?.rms, run: run[ch]))
                }
            }
            return (marks, dots)
        }
        do {
            let (marks, values) = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == next else { return }
            index = marks; dots = values
        } catch is CancellationError {} catch {
            if !Task.isCancelled, request == next { problem = error.localizedDescription }
        }
    }
}

/// Bins describe the range of measured full-window RMS. Their center is only the label for the bin.
struct LabCourse: View {
    let summary: LabSummary, channel: PlotChannel, domain: ClosedRange<Double>
    let position: Double
    var selected: ClosedRange<Double>? = nil
    var local: [LabLevelDot]? = nil
    var yDomain: ClosedRange<Double>? = nil
    var tap: ((Double) -> Void)? = nil
    var body: some View {
        let c = channel == .sound ? 0 : 1
        let bins = summary.extrema?[c] ?? []
        let legacy = c == 0 ? summary.sound : summary.vibration
        let gaps = (summary.gaps ?? []).filter { $0.channel == c && LabTime.seconds($0.endUs) >= domain.lowerBound && LabTime.seconds($0.startUs) <= domain.upperBound }
        Chart {
            if let selected, selected.overlaps(domain) {
                let visible = selected.clamped(to: domain)
                RectangleMark(xStart: .value("Selection start",visible.lowerBound), xEnd: .value("Selection end",visible.upperBound))
                    .foregroundStyle(Color.accentColor.opacity(0.13))
                if domain.contains(selected.upperBound) { RuleMark(x: .value("Selection end",selected.upperBound)).foregroundStyle(Color.accentColor) }
            }
            if let local {
                ForEach(local) { p in
                    if let rms = p.value {
                        LineMark(x: .value("Time",p.second), y: .value(channel.unit,channel.plotValue(rms)), series: .value("Run",p.run))
                            .foregroundStyle(channel.tint)
                    }
                }
            } else if !bins.isEmpty {
                ForEach(bins.indices, id: \.self) { i in
                    if let low = bins[i].low, let high = bins[i].high {
                        let time = (Double(i)+0.5)*summary.step
                        RuleMark(x: .value("Bin",time), yStart: .value("Minimum",channel.plotValue(low)), yEnd: .value("Maximum",channel.plotValue(high))).foregroundStyle(channel.tint)
                        PointMark(x: .value("Bin",time), y: .value("Maximum",channel.plotValue(high))).symbolSize(7).foregroundStyle(channel.tint)
                    }
                }
            } else {
                ForEach(legacy.indices, id: \.self) { i in
                    if let value = legacy[i] {
                        PointMark(x: .value("Bin",(Double(i)+0.5)*summary.step), y: .value(channel.unit,channel.plotValue(value))).foregroundStyle(channel.tint)
                    }
                }
            }
            ForEach(gaps.indices, id: \.self) { i in
                let g = gaps[i], start = LabTime.seconds(g.startUs), end = LabTime.seconds(g.endUs)
                RectangleMark(xStart: .value("Gap start",start), xEnd: .value("Gap end",end)).foregroundStyle(.orange.opacity(0.25))
                RuleMark(x: .value("Break",start)).foregroundStyle(.orange).lineStyle(StrokeStyle(lineWidth: 0.8, dash: [2,2]))
            }
            if domain.contains(position) { RuleMark(x: .value("Cursor",position)).foregroundStyle(.secondary) }
        }
        .modifier(CourseYScale(domain: yDomain))
        .chartXScale(domain: domain)
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
        .chartOverlay { proxy in GeometryReader { geo in
            if let plot = proxy.plotFrame, let tap {
                let rect = geo[plot]
                Rectangle().fill(.clear).contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { event in
                    guard rect.contains(event.location), let time: Double = proxy.value(atX: event.location.x-rect.minX) else { return }
                    tap(min(domain.upperBound,max(domain.lowerBound,time)))
                })
            }
        } }
        .frame(height: 76)
        .accessibilityLabel(channel.rawValue + " over time, " + channel.unit)
        .accessibilityIdentifier("lab-course-" + channel.rawValue.lowercased())
    }
}

private struct CourseYScale: ViewModifier {
    let domain: ClosedRange<Double>?
    @ViewBuilder func body(content: Content) -> some View {
        if let domain { content.chartYScale(domain: domain) } else { content }
    }
}

/// Choosing the second measurement is the only step before a comparison.
private struct LabSessionPicker: View {
    let excluding: UUID
    let choose: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var lab: LabStore
    var body: some View {
        NavigationStack {
            let reference = lab.sessions.first { $0.id == excluding }
            let machine = reference?.machineID
            let others = lab.sessions.filter { $0.id != excluding }.sorted { x,y in
                if let machine, (x.machineID == machine) != (y.machineID == machine) { return x.machineID == machine }
                return x.created > y.created
            }
            let collisions = ComparisonIdentity.collisions(in: lab.sessions)
            List {
                if let reference {
                    Section("A · Reference") { ComparisonIdentity(session: reference, collisions: collisions) }
                }
                Section("Choose B") {
                    ForEach(others) { s in
                        Button { choose(s.id) } label: { ComparisonIdentity(session: s, collisions: collisions) }
                            .accessibilityIdentifier("compare-pick-" + s.id.uuidString)
                    }
                }
            }
            .navigationTitle("Compare with").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct LabEditSession: View {
    @State var session: LabSession
    @EnvironmentObject private var lab: LabStore
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Measurement name", text: $session.title)
                Picker("Machine", selection: $session.machineID) {
                    Text("None").tag(nil as UUID?)
                    ForEach(lab.machines.sorted { $0.name < $1.name }) { Text($0.name).tag(Optional($0.id)) }
                }.pickerStyle(.menu)
                TextField("Notes", text: $session.notes, axis: .vertical)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Edit details").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try lab.saveSession(session); dismiss() } catch { self.error = error.localizedDescription }
                    }.disabled(session.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
