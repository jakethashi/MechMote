import CoreGraphics
import Foundation

struct TrendSample {
    let time: Double
    let level: Double?
    let continues: Bool
}

extension PlotChannel {
    var liveTicks: [Double] { self == .sound ? [-100, -50, 0] : [0, 10, 1000, 100_000] }

    /// The zero-inclusive logarithmic axis covers the magnitude of all three UInt16
    /// level fields, even when each axis reads 65,535 mm/s².
    func liveHeightFraction(_ displayValue: Double) -> Double {
        switch self {
        case .sound: return (displayValue + 100) / 100
        case .vibration: return log1p(displayValue / 0.1) / log1p(120_000 / 0.1)
        }
    }
}

/// Each tile covers a fixed interval on the sensor clock at native display resolution.
/// Moving the viewport changes only the integer pixel offset of finished tiles.
final class TrendRaster {
    private static let tileWidth = 64
    private struct Layout: Equatable {
        let width, height, span: Int
        let scale: Double
        let channel: PlotChannel
        var pixelsPerSecond: Double { Double(width) / Double(span) }
    }
    private final class Tile {
        var through = -Double.infinity
        var lastSampleTime: Double?
        var lastPoint: CGPoint?
        var bitmap: CGContext?
        var image: CGImage?
    }
    private var layout: Layout?
    private var tiles: [Int: Tile] = [:]
    private var previousVisible: ClosedRange<Int>?
    private var previousLatest = -Double.infinity

    func draw(width: Int, height: Int, displayScale: Double, channel: PlotChannel, span: Int,
              end: Double, latest: Double, fetch: (ClosedRange<Double>) -> [TrendSample],
              paint: (CGImage, Int) -> Void) {
        guard width > 0, height > 0, span > 0 else { return }
        let next = Layout(width: width, height: height, span: span, scale: displayScale, channel: channel)
        if layout != next || latest < previousLatest {
            tiles.removeAll(keepingCapacity: true)
            layout = next
        }
        previousLatest = latest
        let rate = next.pixelsPerSecond
        let left = Int((end * rate).rounded()) - width
        let first = Int(floor(Double(left) / Double(Self.tileWidth)))
        let last = Int(floor(Double(left + width - 1) / Double(Self.tileWidth)))
        let visible = first...last
        // At most the visible interval plus its two partially clipped edge tiles.
        if visible != previousVisible {
            previousVisible = visible
            tiles = tiles.filter { visible.contains($0.key) }
        }
        // Include neighboring endpoints for the 40 ms and one-second sources and
        // enough room for a stroke touching the boundary from an adjacent tile.
        let margin = 1.1 + 1.5 * displayScale / rate
        for id in visible {
            let origin = id * Self.tileWidth
            let start = Double(origin) / rate - margin
            let finish = Double(origin + Self.tileWidth) / rate + margin
            let through = min(latest, finish)
            let tile: Tile
            if let cached = tiles[id] { tile = cached }
            else { tile = Tile(); tiles[id] = tile }

            if through > tile.through {
                let from = tile.lastSampleTime ?? start
                if through >= from {
                    // Include the predecessor so the source can report continuity of the first new window.
                    Self.append(fetch(from...through), to: tile, origin: origin, layout: next)
                }
                tile.through = through
                if through >= finish { tile.bitmap = nil }
            }
            if let image = tile.image { paint(image, origin - left) }
        }
    }

    private static func makeBitmap(_ layout: Layout) -> CGContext? {
        guard let bitmap = CGContext(data: nil, width: tileWidth, height: layout.height,
            bitsPerComponent: 8, bytesPerRow: tileWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.setStrokeColor(gray: 1, alpha: 1)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.setLineWidth(1.5 * layout.scale)
        bitmap.setLineCap(.round)
        return bitmap
    }

    private static func append(_ samples: [TrendSample], to tile: Tile, origin: Int, layout: Layout) {
        guard let newest = samples.last, newest.time > (tile.lastSampleTime ?? -.infinity) else { return }
        if tile.bitmap == nil { tile.bitmap = makeBitmap(layout) }
        guard let bitmap = tile.bitmap else { return }
        tile.image = nil
        for sample in samples where sample.time > (tile.lastSampleTime ?? -.infinity) {
            tile.lastSampleTime = sample.time
            guard let raw = sample.level, raw.isFinite, raw >= 0 else { tile.lastPoint = nil; continue }
            let level = layout.channel.plotValue(raw)
            let fraction = layout.channel.liveHeightFraction(level)
            let point = CGPoint(x: sample.time * layout.pixelsPerSecond - Double(origin),
                                y: fraction * Double(layout.height - 1) + 0.5)
            if let previous = tile.lastPoint, sample.continues {
                bitmap.move(to: previous)
                bitmap.addLine(to: point)
                bitmap.strokePath()
            } else {
                let radius = 0.75 * layout.scale
                bitmap.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                              width: 2 * radius, height: 2 * radius))
            }
            tile.lastPoint = point
        }
        tile.image = bitmap.makeImage()
    }
}
