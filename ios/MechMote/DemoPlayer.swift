import SwiftUI
import Charts

private struct DemoRecording: Decodable {
    let title, description: String
    let audioHz, vibrationHz, stepSeconds, windowSeconds: Double
    let frames: [Frame]

    struct Frame: Decodable {
        let sound: Double, axes: [Double], soundDB, vibrationDB: [Float]
        let soundHz, vibrationHz, soundBin, vibrationBin: Double
        let sharedHz: Double?
        var vibration: Double { sqrt(axes.reduce(0) { $0 + $1 * $1 }) }
    }

    func time(at index: Int) -> Double { Double(index) * stepSeconds + windowSeconds }

    func snapshot(at index: Int) -> AnalyzerSnapshot {
        let frame = frames[index]
        let mic = AnalyzerSpectrum(levelsDB: frame.soundDB, binHz: frame.soundBin, sampleHz: audioHz,
                                   windowSeconds: windowSeconds, peakHz: frame.soundHz, rms: frame.sound)
        let imu = AnalyzerSpectrum(levelsDB: frame.vibrationDB, binHz: frame.vibrationBin, sampleHz: vibrationHz,
                                   windowSeconds: windowSeconds, peakHz: frame.vibrationHz, rms: frame.vibration)
        return AnalyzerSnapshot(time: time(at: index), sound: mic, vibration: imu, sharedHz: frame.sharedHz, segment: 0)
    }
}

struct DemoPlayer: View {
    let back: () -> Void
    let openSetup: (SetupEntry) -> Void
    @State private var recording: DemoRecording?
    @State private var frames: [AnalyzerSnapshot] = []
    @StateObject private var player = ReplayTransport()
    @State private var spectrum = false
    @State private var loadError = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        page("Demo") { clip in
            let end = clip.time(at: clip.frames.count - 1)
            Picker("View", selection: $spectrum) {
                Text("Levels").tag(false); Text("Spectrum").tag(true)
            }.pickerStyle(.segmented).accessibilityIdentifier("replay-view")
            if spectrum {
                SpectrumPlot(liveStatus: "Recorded spectrum", liveDropCount: 0, frames: frames, current: false,
                             playbackAxis: player.axis(duration: end), clock: player.clock, requestID: player.generation,
                             inspect: { time, edge in player.inspect(min(time,end), edge: edge) })
            } else {
                LevelPanels { card(.vibration, clip); card(.sound, clip) }
            }
        }
        .task {
            do {
                guard let url = Bundle.main.url(forResource: "DemoFrames", withExtension: "json") else { throw CocoaError(.fileNoSuchFile) }
                let (clip, snapshots) = try await Task.detached {
                    let clip = try JSONDecoder().decode(DemoRecording.self, from: Data(contentsOf: url))
                    return (clip, clip.frames.indices.map { clip.snapshot(at: $0) })
                }.value
                guard !Task.isCancelled else { return }
                guard clip.frames.count >= 2, clip.stepSeconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
                frames = snapshots; recording = clip
            } catch { loadError = true }
        }
        .task(id: player.run) {
            if let clip = recording { await player.advance(duration: clip.time(at: clip.frames.count-1)) }
        }
        .onChange(of: phase) { _, value in if value != .active { player.pause() } }
        .onDisappear { player.pause() }
    }

    private func page<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: (DemoRecording) -> Content) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let clip = recording {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Demo · " + clip.title, systemImage: "play.rectangle").font(.headline)
                                .accessibilityIdentifier("demo-recording-title")
                            Text(clip.description).font(.subheadline).foregroundStyle(.secondary)
                        }.instrumentTile()
                        content(clip)
                    } else if loadError { Text("The recorded measurement could not be opened.") }
                    else { ProgressView("Opening recording…") }
                }.padding(.horizontal)
            }.background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let clip = recording { PlaybackControls(player: player, duration: clip.time(at: clip.frames.count-1)) }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: back) { Label("Back", systemImage: "chevron.backward").labelStyle(.titleAndIcon) }
                        .accessibilityIdentifier("demo-back")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Connect sensor") { openSetup(.connect) }
                        Button("Install firmware") { openSetup(.firmware) }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Use your own sensor").accessibilityIdentifier("demo-menu")
                }
            }
        }
    }

    private func card(_ channel: PlotChannel, _ clip: DemoRecording) -> some View {
        func value(_ i: Int) -> Double { channel == .sound ? clip.frames[i].sound : clip.frames[i].vibration }
        return SignalCard(channel: channel, axis: 3, window: "\(Int((clip.windowSeconds * 1000).rounded())) ms", value: frames.lastIndex { $0.time <= player.position }.map(value)) {
            BufferedTrend(channel: channel, span: 10, clock: player.clock,
                          position: player.position, latest: clip.time(at: clip.frames.count-1)) { interval in
                clip.frames.indices.compactMap { i in
                    let time = clip.time(at: i)
                    return interval.contains(time) ? TrendSample(time: time, level: value(i), continues: i > 0) : nil
                }
            }.id(player.generation)
        }
    }
}
