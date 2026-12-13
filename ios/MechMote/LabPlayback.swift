import SwiftUI

/// The requested cursor is shared by the dock, levels and both spectra. An inspection
/// freezes the visible right edge until playback catches it, or the user moves the slider.
@MainActor final class ReplayTransport: ObservableObject {
    @Published private(set) var position = 0.0
    @Published private(set) var generation = 0
    @Published private(set) var wantsPlay = false
    @Published private(set) var scrubbing = false
    @Published var ready = true
    @Published private(set) var viewportEnd: Double?
    @Published private(set) var clock: SpectrumPlayhead?
    struct Run: Equatable { let active: Bool, generation: Int }
    var run: Run { Run(active: running, generation: generation) }
    var running: Bool { wantsPlay && !scrubbing && ready }
    func pause() { wantsPlay = false; scrubbing = false; clock = nil }
    func toggle(duration: Double) {
        if wantsPlay { pause(); return }
        if position >= duration { seek(0) }
        wantsPlay = true
    }
    func scrub(_ active: Bool) { scrubbing = active; clock = nil }
    func seek(_ second: Double, keeping edge: Double? = nil) {
        position = second; viewportEnd = edge; generation += 1; clock = nil
        StreamTrace.log("replay-request generation=\(generation) cursor=\(second) at=\(SpectrumPlayhead.now)")
    }
    func inspect(_ second: Double, edge: Double) { pause(); seek(second, keeping: edge) }
    func axis(duration: Double) -> SpectrogramTimeAxis {
        var axis = SpectrogramTimeAxis.replay(position: position, duration: duration)
        if let end = viewportEnd, end >= axis.end {
            axis = SpectrogramTimeAxis(end: end, columns: axis.columns, playbackPosition: position, inspectionEnd: end)
        }
        return axis
    }
    func advance(duration: Double) async {
        guard running else { clock = nil; return }
        let timer = SpectrumPlayhead(origin: position, started: SpectrumPlayhead.now, limit: duration)
        clock = timer
        while running && !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard running, !Task.isCancelled else { return }
            position = min(duration, timer.position(at: SpectrumPlayhead.now))
            if let edge = viewportEnd, position >= edge { viewportEnd = nil }
            if position >= duration { pause() }
        }
    }
}

func replayTime(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond(padHourToLength: 1, fractionalSecondsLength: 1) : .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1)))
}

struct PlaybackControls: View {
    @ObservedObject var player: ReplayTransport
    let duration: Double
    @State private var entering = false
    @State private var typed = ""
    var body: some View {
        VStack(spacing: 0) {
            ReplaySlider(player: player, duration: duration).frame(minHeight: 44)
            HStack {
                Button { player.toggle(duration: duration) } label: {
                    Image(systemName: player.wantsPlay ? "pause.fill" : player.position >= duration ? "arrow.counterclockwise" : "play.fill")
                        .frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(player.wantsPlay ? "Pause replay" : player.position >= duration ? "Restart replay" : "Play replay")
                Spacer()
                Button { player.pause(); typed = ""; entering = true } label: {
                    Text(replayTime(player.position) + " / " + replayTime(duration)).font(.subheadline.monospacedDigit()).frame(minHeight: 44)
                }.accessibilityLabel("Go to time").accessibilityValue(replayTime(player.position))
            }
        }.padding(.horizontal).padding(.top, 4).background(.bar)
        .alert("Go to time", isPresented: $entering) {
            TextField("Seconds or h:mm:ss", text: $typed).keyboardType(.numbersAndPunctuation)
            Button("Go") { if let tick = LabTime.parse(typed) { player.seek(LabTime.seconds(tick)) } }
                .disabled(LabTime.parse(typed).map { $0 > LabTime.us(duration) } ?? true)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Enter a time between 0 and " + replayTime(duration) + ".") }
    }
}

/// UISlider exposes cancellation separately from touch-up (including interruptions).
private struct ReplaySlider: UIViewRepresentable {
    @ObservedObject var player: ReplayTransport
    let duration: Double
    @MainActor final class Coordinator: NSObject {
        var slider: ReplaySlider
        init(_ slider: ReplaySlider) { self.slider = slider }
        @objc func begin() { slider.player.scrub(true) }
        @objc func changed(_ sender: UISlider) { slider.player.seek(Double(sender.value)*slider.duration) }
        @objc func end() { slider.player.scrub(false) }
        @objc func cancel() { slider.player.pause() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UISlider {
        let v = UISlider()
        v.accessibilityLabel = "Replay position"
        let c = context.coordinator
        v.addTarget(c, action: #selector(Coordinator.begin), for: .touchDown)
        v.addTarget(c, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        v.addTarget(c, action: #selector(Coordinator.end), for: [.touchUpInside,.touchUpOutside])
        v.addTarget(c, action: #selector(Coordinator.cancel), for: .touchCancel)
        return v
    }
    func updateUIView(_ uiView: UISlider, context: Context) {
        context.coordinator.slider = self
        if !uiView.isTracking { uiView.value = duration > 0 ? Float(player.position/duration) : 0 }
        uiView.accessibilityValue = replayTime(player.position)
    }
}

struct PlaybackChunk {
    let frames: [AnalyzerSnapshot]
    let range: ClosedRange<Double>
    static let lead = 8.0
    static let byteBudget = 8 * 1024 * 1024
    init(raw: URL, marks: [LabCheckpoint], range: ClosedRange<Double>) throws {
        self.range = range
        var snapshots: [AnalyzerSnapshot] = [], bytes = 0
        let mark = marks.last { $0.second <= range.lowerBound - Double(RealtimeAnalyzer.patience)/1e6 - 0.3 } ?? LabCheckpoint()
        try LabAnalysis.visit(raw, interval: range, from: mark) { point in
            var f = point.frame; f.time = point.second
            bytes += MemoryLayout<AnalyzerSnapshot>.stride
            for spectrum in [f.sound, f.vibration, f.shortSound, f.shortVibration] {
                bytes += (spectrum?.levelsDB.count ?? 0) * MemoryLayout<Float>.stride
            }
            guard bytes <= Self.byteBudget else { throw LabIssue("This interval exceeds the replay memory budget.") }
            snapshots.append(f)
        }
        frames = snapshots
    }
}

@MainActor final class ReplayDisk: ObservableObject {
    @Published private(set) var chunk: PlaybackChunk?
    @Published private(set) var error: String?
    @Published private(set) var revision = 0
    private var marks: [LabCheckpoint]?
    private var task: Task<Void,Never>?, cancelRead: (() -> Void)?
    private var inFlight: ClosedRange<Double>?, requested: SpectrogramTimeAxis?
    private var source: URL?, duration = 0.0
    private var epoch = UUID()
    func suspend() {
        epoch = UUID(); cancelRead?(); task?.cancel(); task = nil; cancelRead = nil; inFlight = nil
    }
    func close() {
        suspend()
        marks = nil; chunk = nil; source = nil; requested = nil; inFlight = nil; error = nil
    }
    func covers(_ axis: SpectrogramTimeAxis) -> Bool {
        guard let range = chunk?.range else { return false }
        return range.lowerBound <= max(0,axis.start-0.1) && range.upperBound >= min(duration,axis.inspectionEnd ?? axis.cursor)
    }
    func request(_ axis: SpectrogramTimeAxis, raw: URL, duration: Double, retry: Bool = false) {
        if source != raw { close(); source = raw; self.duration = duration }
        if retry || requested != axis { error = nil }
        requested = axis
        if let flight = inFlight, !flight.contains(max(0,axis.start-0.1)) || !flight.contains(min(duration,axis.inspectionEnd ?? axis.cursor)) {
            cancelRead?()
        }
        guard task == nil, error == nil else { return }
        if covers(axis), let upper = chunk?.range.upperBound, upper >= duration || upper - axis.cursor > PlaybackChunk.lead { return }
        let token = epoch
        task = Task { [weak self] in await self?.load(raw, token: token) }
    }
    private func load(_ raw: URL, token: UUID) async {
        defer { if token == epoch { task = nil; cancelRead = nil; inFlight = nil } }
        if marks == nil {
            let indexing = Task.detached {
                let start = SpectrumPlayhead.now
                let marks = try LabAnalysis.index(raw)
                StreamTrace.log("replay-index file=\(raw.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) seconds=\(SpectrumPlayhead.now-start) marks=\(marks.count)")
                return marks
            }
            cancelRead = { indexing.cancel() }
            do {
                let found = try await indexing.value
                guard token == epoch else { return }; marks = found
            } catch { if token == epoch { self.error = error.localizedDescription }; return }
        }
        guard let marks else { return }
        while token == epoch, let axis = requested {
            let range = max(0,axis.start-0.3)...min(duration,max(axis.inspectionEnd ?? axis.cursor,axis.cursor+2*PlaybackChunk.lead))
            if covers(axis), let upper = chunk?.range.upperBound, upper >= duration || upper - axis.cursor > PlaybackChunk.lead { return }
            inFlight = range
            let read = Task.detached { try PlaybackChunk(raw: raw, marks: marks, range: range) }
            cancelRead = { read.cancel() }
            do {
                let next = try await read.value
                guard token == epoch, let latest = requested else { return }
                if range.contains(max(0,latest.start-0.1)), range.contains(min(duration,latest.inspectionEnd ?? latest.cursor)) {
                    chunk = next; revision += 1; error = nil
                }
            } catch is CancellationError { continue }
            catch {
                guard token == epoch else { return }
                if requested != axis { continue }
                self.error = error.localizedDescription; return
            }
        }
    }
}

struct LabSpectrumDetail: View {
    let session: LabSession, raw: URL
    @ObservedObject var player: ReplayTransport
    @StateObject private var disk = ReplayDisk()
    @Environment(\.scenePhase) private var phase
    private struct Snapshot {
        let chunk: PlaybackChunk, axis: SpectrogramTimeAxis
        let request, revision: Int
    }
    @State private var lastSnapshot: Snapshot?
    @State private var acknowledgedID = ""
    @State private var shownChannels: Set<PlotChannel> = []
    var body: some View {
        let target = player.axis(duration: session.timelineDuration)
        let hit = disk.covers(target)
        let next = hit ? disk.chunk.map { Snapshot(chunk: $0, axis: target, request: player.generation, revision: disk.revision) } : nil
        let shown = next ?? lastSnapshot
        let axis = shown?.axis ?? .replay(position: 0, duration: session.timelineDuration)
        let frames = shown?.chunk.frames.filter { $0.time >= axis.start-0.2 && $0.time <= max(axis.end,axis.cursor+PlaybackChunk.lead) } ?? []
        let confirmed = acknowledgedID == "\(session.id)/\(player.generation)/\(disk.revision)" && shownChannels.count == 2
        let status: String?
        if let failure = disk.error { status = failure }
        else if !hit { status = lastSnapshot.map { "Showing " + replayTime($0.axis.cursor) + " · Loading " + replayTime(target.cursor) } ?? "Reading recording…" }
        else { status = confirmed ? nil : "Updating spectrum…" }
        return SpectrumPlot(liveStatus: "Recorded spectrum", liveDropCount: 0, frames: frames, current: false, playbackAxis: axis,
                         clock: hit ? player.clock?.limited(to: disk.chunk?.range.upperBound ?? axis.cursor) : nil,
                         replacement: shown?.revision ?? -1, requestID: shown?.request ?? -1, sessionID: session.id,
                         inspect: { time, edge in if hit && confirmed { player.inspect(min(time,session.timelineDuration), edge: edge) } },
                         presented: { id, channel in
                             guard disk.covers(player.axis(duration: session.timelineDuration)),
                                   id == "\(session.id)/\(player.generation)/\(disk.revision)" else { return }
                             if acknowledgedID != id { acknowledgedID = id; shownChannels = [] }
                             shownChannels.insert(channel)
                             if shownChannels.count == 2 && !player.ready { player.ready = true }
                         }, replayStatus: status, retry: disk.error == nil ? nil : {
                             disk.request(target, raw: raw, duration: session.timelineDuration, retry: true)
                         })
        .onChange(of: Source(raw: raw, axis: target, foreground: phase == .active), initial: true) { _, source in
            if source.foreground { disk.request(source.axis, raw: source.raw, duration: session.timelineDuration) }
            else { player.pause(); disk.suspend() }
        }
        .onChange(of: Status(axis: target, hit: hit, generation: player.generation, revision: disk.revision), initial: true) { _, status in
            if !status.hit || status.generation != lastSnapshot?.request { player.ready = false }
            // The cache can finish another read between two SwiftUI updates. Keep the samples,
            // cursor, and cache revision together so an old axis can never address a new chunk.
            if let next { lastSnapshot = next }
        }
        .onAppear { player.ready = false }
        .onDisappear { disk.close(); player.ready = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            player.pause(); disk.close(); disk.request(target, raw: raw, duration: session.timelineDuration)
        }
    }
    private struct Source: Equatable { let raw: URL, axis: SpectrogramTimeAxis, foreground: Bool }
    private struct Status: Equatable { let axis: SpectrogramTimeAxis, hit: Bool, generation, revision: Int }
}
