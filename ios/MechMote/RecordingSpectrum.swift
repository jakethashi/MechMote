import SwiftUI

/// A fixed time/frequency raster. Each cell retains the strongest measured bin, so a short
/// event remains visible even when several FFT windows fall in one column of a long recording.
private final class RecordedBandMap {
    let channel: PlotChannel
    let range: FrequencyRange
    let width: Int, duration: Double
    private let shared: Bool
    private let height = SpectrumMap.height
    private var levels: [Float]
    private var coverage: [Double], short: [Bool]
    private var firstStart: Double?, lastEnd = 0.0
    private var expectedSpectrum: ClosedRange<Double>?
    private(set) var image: CGImage?
    private(set) var windows = 0, hasPartial = false, hasShort = false, limited = false

    init(channel: PlotChannel, duration: Double, shared: Bool) {
        self.channel = channel; self.shared = shared; self.duration = duration
        range = FrequencyRange(channel: channel, shared: shared, sampleHz: 16000)
        width = Int(min(768, max(1, ceil(duration / SpectrogramTimeAxis.step) * 2)))
        levels = Array(repeating: .nan, count: width * SpectrumMap.height)
        short = Array(repeating: false, count: width)
        coverage = Array(repeating: 0, count: width)
    }

    func add(_ spectrum: AnalyzerSpectrum, at time: Double) {
        let end = min(duration, time - spectrum.endOffsetSeconds)
        let start = max(lastEnd, time - spectrum.endOffsetSeconds - min(SpectrogramTimeAxis.step, spectrum.windowSeconds))
        guard end > start else { return }
        let measured = FrequencyRange(channel: channel, shared: shared, sampleHz: spectrum.sampleHz)
        let db = spectralColumns(spectrum, range: range, count: height, measuredHigh: measured.high)
        guard db.count == height else { return }
        if firstStart == nil { firstStart = start }
        lastEnd = end
        let span = duration / Double(width)
        let first = min(width-1, Int(floor(start/span)))
        let last = min(width-1, Int(ceil(end/span))-1)
        guard first <= last else { return }
        windows += 1
        let shortened = spectrum.windowSeconds < 0.25
        hasShort = hasShort || shortened
        limited = limited || measured.high < range.high
        for x in first...last {
            let overlap = min(end,Double(x+1)*span) - max(start,Double(x)*span)
            guard overlap > 1e-8 else { continue }
            coverage[x] += overlap
            short[x] = short[x] || shortened
            for y in db.indices where !db[y].isNaN {
                let i = x*height+y
                if levels[i].isNaN || db[y] > levels[i] { levels[i] = db[y] }
            }
        }
    }

    func finish(samples: LabChannel?, continuous: Bool) throws {
        // Each 100 ms column represents a completed FFT. At the edges of a good
        // recording there can be raw samples without a column on that time grid.
        var lower = 0.0, upper = duration
        if continuous, let samples, samples.gaps == 0, samples.clipped == 0,
           let start = samples.firstSecond, let end = samples.lastSecond, let firstStart {
            if start <= 0.15 && firstStart - start <= 0.25 { lower = firstStart }
            if duration - end <= 0.15 && end - lastEnd <= SpectrogramTimeAxis.step + 0.001 { upper = lastEnd }
        }
        let expected = lower...max(lower,upper)
        expectedSpectrum = expected
        var pixels = [UInt8](repeating: 255, count: width*height*4)
        let span = duration / Double(width)
        for x in 0..<width {
            let expectedWidth = max(0, min(Double(x+1)*span,expected.upperBound) - max(Double(x)*span,expected.lowerBound))
            let incomplete = coverage[x] + 0.00001 < expectedWidth
            hasPartial = hasPartial || incomplete
            for y in 0..<height {
                let db = levels[x*height+y]
                let rgb: [UInt8]
                if incomplete && y == 0 { rgb = [220,178,109] }
                else if short[x] && y == 0 { rgb = [98,200,214] }
                else if coverage[x] == 0 { rgb = [62,72,84] }
                else if db.isNaN { rgb = [37,46,57] }
                else {
                    let scaled = min(1,max(0,(db-channel.floor)/(channel.ceiling-channel.floor)))
                    rgb = HeatScale.rgb[Int(scaled*255)]
                }
                let i = ((height-1-y)*width+x)*4
                pixels[i] = rgb[0]; pixels[i+1] = rgb[1]; pixels[i+2] = rgb[2]
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let raster = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw LabIssue("The recording spectrum could not be drawn.") }
        image = raster
    }

    func reading(at point: CGPoint) -> String {
        let x = min(width-1, max(0, Int(point.x * Double(width))))
        let y = min(height-1, max(0, Int((1-point.y) * Double(height))))
        if let expectedSpectrum, !expectedSpectrum.contains(point.x*duration) {
            return "Recording edge · no complete FFT window at this time."
        }
        guard coverage[x] > 0 else { return "No measured spectrum here." }
        let db = levels[x*height+y]
        guard !db.isNaN else { return "Outside the recorded frequency range." }
        let lo = range.hz(Double(y)/Double(height)), hi = range.hz(Double(y+1)/Double(height))
        return String(format: "%@ · %.0f–%.0f Hz · peak %.1f %@", channel.rawValue, lo, hi, db, channel.reference)
    }
}

private final class RecordingSpectrum {
    let sound, vibration: RecordedBandMap
    subscript(_ channel: PlotChannel) -> RecordedBandMap { channel == .sound ? sound : vibration }

    init(raw: URL, session: LabSession, shared: Bool) throws {
        let duration = session.timelineDuration
        guard duration.isFinite, duration > 0 else { throw LabIssue("This recording has no time span.") }
        sound = RecordedBandMap(channel: .sound, duration: duration, shared: shared)
        vibration = RecordedBandMap(channel: .vibration, duration: duration, shared: shared)
        try LabAnalysis.visit(raw, interval: 0...duration) { point in
            if let s = PlotChannel.sound.displaySpectrum(point.frame) { sound.add(s, at: point.second) }
            if let v = PlotChannel.vibration.displaySpectrum(point.frame) { vibration.add(v, at: point.second) }
        }
        let continuous = session.segments == 1 && session.interruptions == 0 && session.invalidPackets == 0
        try sound.finish(samples: session.channels.first, continuous: continuous)
        try Task.checkCancellation()
        try vibration.finish(samples: session.channels.last, continuous: continuous)
    }

    // Only completed, immutable rasters are published. At most two recordings, < 1 MB each.
    @MainActor static let cache: NSCache<NSString, RecordingSpectrum> = {
        let cache = NSCache<NSString, RecordingSpectrum>()
        cache.countLimit = 2
        return cache
    }()
}

struct LabSpectrumReplay: View {
    let session: LabSession, raw: URL
    @ObservedObject var player: ReplayTransport
    @State private var zoom = false
    @State private var map: RecordingSpectrum?
    @State private var issue: String?
    @State private var retry = 0
    @State private var selection: Selection?
    @Environment(\.scenePhase) private var phase
    @AppStorage("analyzerSharedBand") private var sharedStored = false
    private var shared: Bool { MonitorLink.research && sharedStored }
    private var key: String {
        "\(raw.path)|\(session.rawRevision?.uuidString ?? "")|\(session.bytes)|\(session.timelineDuration)|\(shared)"
    }
    private struct Selection {
        let channel: PlotChannel, point: CGPoint, generation: Int
    }
    private struct Load: Equatable {
        let key: String, retry: Int, active: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.timelineDuration > SpectrumBuffer.seconds {
                HStack {
                    Spacer()
                    Button(zoom ? "Show whole" : "Zoom at cursor") { zoom.toggle() }
                        .font(.subheadline).frame(minHeight: 44)
                }
            }
            if zoom {
                LabSpectrumDetail(session: session, raw: raw, player: player)
            } else {
                overview
                    .task(id: Load(key: key, retry: retry, active: phase == .active)) {
                        guard phase == .active else { return }
                        await load()
                    }
                    .onDisappear { player.ready = true }
            }
        }
    }

    @MainActor private func load() async {
        let key = self.key as NSString
        issue = nil
        if let cached = RecordingSpectrum.cache.object(forKey: key) {
            map = cached; player.ready = true; return
        }
        map = nil; player.ready = false
        let raw = self.raw, session = self.session, shared = self.shared
        let reader = Task.detached(priority: .userInitiated) { try RecordingSpectrum(raw: raw, session: session, shared: shared) }
        do {
            let result = try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
            try Task.checkCancellation()
            RecordingSpectrum.cache.setObject(result, forKey: key)
            map = result; player.ready = true
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription; player.pause(); player.ready = true
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Spectrogram").font(.title3.bold())
            Text("Frequency (Hz, log)").font(.caption).foregroundStyle(.white.opacity(0.8))
            ForEach(PlotChannel.allCases, id: \.self) { channel in panel(channel) }
            HStack {
                Text(replayTime(0)); Spacer(); Text(replayTime(session.timelineDuration/2)); Spacer(); Text(replayTime(session.timelineDuration))
            }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.78)).padding(.leading, 40)
            HStack {
                if let issue {
                    Text(issue)
                    Button("Retry") { retry += 1 }.frame(minHeight: 44)
                } else if let map {
                    if let s = selection, s.generation == player.generation, !player.wantsPlay {
                        Text(map[s.channel].reading(at: s.point))
                    } else {
                        Text("Tap a band to inspect its peak level.")
                    }
                } else { ProgressView().tint(.white); Text("Reading whole recording…") }
            }.font(.caption.monospacedDigit()).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            if let map {
                if map.sound.hasPartial || map.vibration.hasPartial { Text("Amber marks missing spectrum windows.").font(.caption) }
                if map.sound.limited || map.vibration.limited { Text("Gray bands are outside the recorded bandwidth.").font(.caption) }
                if map.sound.hasShort || map.vibration.hasShort { Text("Blue marks show shorter measured intervals.").font(.caption) }
            }
        }.padding(12).foregroundStyle(.white)
            .background(Color(red: 0.078, green: 0.083, blue: 0.135), in: RoundedRectangle(cornerRadius: 17))
    }

    private func panel(_ channel: PlotChannel) -> some View {
        let band = map?[channel]
        let range = FrequencyRange(channel: channel, shared: shared, sampleHz: 16000)
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { Text(channel.rawValue).font(.headline); Spacer(minLength: 8); SpectrumLegend(channel: channel) }
                VStack(alignment: .leading) { Text(channel.rawValue).font(.headline); SpectrumLegend(channel: channel) }
            }
            HStack(spacing: 6) {
                GeometryReader { geo in
                    ForEach(range.ticks, id: \.self) { hz in
                        Text(hzLabel(hz)).font(.caption2.monospacedDigit()).fixedSize()
                            .position(x: geo.size.width/2, y: 7+(geo.size.height-14)*(1-range.fraction(hz)))
                    }
                }.frame(width: 34)
                GeometryReader { geo in
                    ZStack {
                        HeatScale.background
                        if let image = band?.image {
                            Image(decorative: image, scale: 1).resizable().interpolation(.none)
                            if band?.windows == 0 { Text("No measured spectrum").font(.footnote) }
                            ReplayCursor(position: player.position, duration: session.timelineDuration, clock: player.clock)
                        }
                    }.frame(width: geo.size.width, height: geo.size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { tap in
                            guard band != nil, geo.size.width > 0, geo.size.height > 0 else { return }
                            let point = CGPoint(x: min(1,max(0,tap.location.x/geo.size.width)),
                                                y: min(1,max(0,tap.location.y/geo.size.height)))
                            player.pause(); player.seek(point.x*session.timelineDuration)
                            selection = Selection(channel: channel, point: point, generation: player.generation)
                        })
                }
            }.frame(height: 124)
                .accessibilityElement(children: .ignore).accessibilityLabel("\(channel.rawValue) spectrogram")
                .accessibilityValue("Recording \(player.position.formatted(.number.precision(.fractionLength(0...1)))) s, axis 0 s to \(session.timelineDuration.formatted(.number.precision(.fractionLength(0...1)))) s. Whole recording. Measured steps \(band?.windows ?? 0).")
                .accessibilityIdentifier("spectrogram-" + channel.rawValue.lowercased())
        }
    }
}

private struct ReplayCursor: View {
    let position, duration: Double
    let clock: SpectrumPlayhead?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0/60, paused: clock == nil || reduceMotion)) { _ in
            Canvas { context, size in
                let t = clock?.position(at: SpectrumPlayhead.now) ?? position
                let x = max(1.5, min(size.width-1.5, size.width*t/max(duration,0.000001)))
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(line, with: .color(.black.opacity(0.85)), lineWidth: 3)
                context.stroke(line, with: .color(.white), lineWidth: 1.5)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}
