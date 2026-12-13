import SwiftUI

private struct ReducedLiveDetail: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var reducedLiveDetail: Bool {
        get { self[ReducedLiveDetail.self] }
        set { self[ReducedLiveDetail.self] = newValue }
    }
}

struct BufferedTrend: View {
    let channel: PlotChannel
    let span: Int
    let clock: SpectrumPlayhead?
    let position, latest: Double
    let fetch: (ClosedRange<Double>) -> [TrendSample]
    @Environment(\.reducedLiveDetail) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var raster = TrendRaster()

    var body: some View {
        VStack(spacing: 3) {
            TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1.0/(reduced ? 30 : 60),
                                    paused: clock == nil || phase != .active)) { _ in
                let end = clock?.position(at: SpectrumPlayhead.now) ?? position
                Canvas { context, size in
                    draw(context: context, size: size, end: end)
                }
            }.frame(height: 76)
            HStack {
                Text("−\(span) s")
                Spacer()
                if channel == .vibration { Text("Log scale"); Spacer() }
                Text("0 s")
            }
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel(channel.rawValue + " trend").accessibilityValue("Last \(span) seconds")
            .accessibilityHint(channel == .vibration ? "Fixed logarithmic vibration scale" : "Fixed decibel scale")
    }

    private func draw(context: GraphicsContext, size: CGSize, end: Double) {
        let font = Font.caption2.monospacedDigit()
        let label = context.resolve(Text("88,888").font(font)).measure(in: size)
        let scale = displayScale
        let left = Int(ceil((label.width + 6) * scale)), top = Int(ceil((label.height / 2 + 1) * scale))
        let width = Int(floor(size.width * scale)) - left - 1
        let height = Int(floor(size.height * scale)) - 2 * top
        guard width > 0, height > 0 else { return }
        let plot = CGRect(x: Double(left) / scale, y: Double(top) / scale,
                          width: Double(width) / scale, height: Double(height) / scale)
        var grid = Path()
        for tick in channel.liveTicks {
            let y = plot.maxY - (channel.liveHeightFraction(tick) * Double(height - 1) + 0.5) / scale
            grid.move(to: CGPoint(x: plot.minX, y: y))
            grid.addLine(to: CGPoint(x: plot.maxX, y: y))
            let text = tick >= 1000 ? "\(Int(tick / 1000))k" : channel.tickText(tick)
            context.draw(Text(text).font(font).foregroundStyle(.secondary), at: CGPoint(x: plot.minX-5, y: y), anchor: .trailing)
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.22)), lineWidth: 0.75)
        var trace = context
        trace.clip(to: Path(plot))
        raster.draw(width: width, height: height, displayScale: scale, channel: channel, span: span,
                    end: end, latest: latest, fetch: fetch) { tile, x in
            let image = Image(decorative: tile, scale: scale, orientation: .up).renderingMode(.template).interpolation(.none)
            var colored = trace.resolve(image)
            colored.shading = .color(channel.tint)
            trace.draw(colored, in: CGRect(x: Double(left + x) / scale, y: plot.minY,
                                           width: Double(tile.width) / scale, height: plot.height))
        }
    }
}
