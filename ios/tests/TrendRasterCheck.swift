import CoreGraphics
import Foundation

/// Compare the visible history after canceling the integer scroll offset, including
/// tile seams, an arriving high-amplitude pulse, missing windows and a timeline reset.
@main
struct TrendRasterCheck {
    static func main() {
        let width = 613, height = 143, start = 100_000.0
        let first = start + 310.02, second = first + 2.37
        var fetched = 0
        for channel in PlotChannel.allCases {
            let samples: [TrendSample] = (0..<8000).map { tick in
                let t = start + Double(tick) * 0.04
                let missing = t >= first - 5 && t <= first - 3
                let level = channel == .sound ? 0.0001 : 0.005
                let varying = level * Double(1 + ((tick * 127 + tick / 7) % 29))
                let peak = channel == .sound ? 0.96 : 72
                let raw = t >= first + 0.2 && t < first + 0.8 ? peak : varying
                return TrendSample(time: t, level: missing ? nil : raw, continues: tick != 0)
            }
            for span in [10, 60, 300] {
                let cache = TrendRaster()
                let rate = Double(width) / Double(span)
                func render(_ end: Double, latest: Double) -> [UInt8] {
                    var bytes = [UInt8](repeating: 0, count: width * height * 4)
                    bytes.withUnsafeMutableBytes { memory in
                        let ctx = CGContext(data: memory.baseAddress, width: width, height: height,
                                            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
                        cache.draw(width: width, height: height, displayScale: 3, channel: channel, span: span,
                                   end: end, latest: latest, fetch: { interval in
                            fetched += 1
                            return samples.filter { interval.contains($0.time) }
                        }) { image, x in
                            ctx.draw(image, in: CGRect(x: x, y: 0, width: image.width, height: image.height))
                        }
                    }
                    return stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] }
                }
                let a = render(first, latest: first)
                precondition(a.filter { $0 > 0 }.count > width, "Empty trace")
                let work = fetched
                precondition(render(first, latest: first) == a && fetched == work)
                let b = render(second, latest: second)
                let shift = Int((second * rate).rounded() - (first * rate).rounded())
                for y in 0..<height {
                    // Exclude the open tip and the stroke caps at the plot boundary.
                    for x in 3..<(width - shift - 5) {
                        precondition(b[y * width + x] == a[y * width + x + shift], "Past sample changed: \(channel), \(span) s")
                    }
                }
                if span == 10 {
                    let gapX = width - Int((4 * rate).rounded())
                    precondition((0..<height).allSatisfy { a[$0 * width + gapX] == 0 }, "Line bridged a gap")
                }
                precondition(render(first, latest: first) == a, "Rebuilding after seek changed the trace")
            }
        }
        print("Stable history: identical translated pixels for sound and vibration at 10, 60 and 300 s, including a new peak, gaps and seek.")
    }
}
