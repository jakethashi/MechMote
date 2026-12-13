import Foundation

struct LabPoint {
    let second: Double, frame: AnalyzerSnapshot
}
struct LabCheckpoint {
    var second = 0.0, offset: UInt64 = 0, timeline = LabTimeline()
}

enum LabAnalysis {
    static func index(_ raw: URL) throws -> [LabCheckpoint] {
        let reader = try LabReader(raw)
        var marks = [LabCheckpoint()], timeline = LabTimeline(), second = 0.0
        while true {
            try Task.checkCancellation()
            let offset = reader.offset
            guard let r = try reader.next() else { break }
            if second >= marks.last!.second + 2 {
                marks.append(LabCheckpoint(second: second, offset: offset, timeline: timeline))
            }
            if timeline.boot == nil { second = max(second,Double(r.elapsed)/1e6) }
            if r.kind == .interruption { timeline.boundary() }
            if r.kind == .raw, let p = SignalPacket(Array(r.data)) {
                _ = timeline.accept(p, elapsed: r.elapsed)
                second = max(second, timeline.time(Double(p.lastUs)/1e6))
            }
        }
        return marks
    }

    static func visit(_ raw: URL, interval: ClosedRange<Double>, from mark: LabCheckpoint = LabCheckpoint(),
                      packet: ((LabRecord, SignalPacket?, LabTimeline, Bool) throws -> Void)? = nil,
                      frame: (LabPoint) throws -> Void) throws {
        let reader = try LabReader(raw, offset: mark.offset), engine = RealtimeAnalyzer()
        let limits = LabTime.us(interval.lowerBound)...LabTime.us(interval.upperBound)
        var timeline = mark.timeline
        func emit(_ frames: [AnalyzerSnapshot]) throws {
            for f in frames {
                let tick = timeline.sessionUs(UInt64(LabTime.us(f.time)))
                guard limits.contains(tick) else { continue }
                let t = LabTime.seconds(tick)
                var display = f
                display.segment = (UInt64(timeline.number) << 32) &+ f.segment
                try frame(LabPoint(second: t, frame: display))
            }
        }
        while true {
            try Task.checkCancellation()
            guard let record = try reader.next() else {
                try emit(engine.finishSegment())
                break
            }
            if record.kind == .interruption {
                try emit(engine.finishSegment())
                engine.reset(); timeline.boundary()
            }
            guard record.kind == .raw, let p = SignalPacket(Array(record.data)) else {
                if timeline.boot == nil, Double(record.elapsed)/1e6 > interval.upperBound+1 { break }
                try packet?(record, nil, timeline, false); continue
            }
            if let boot = timeline.boot, boot != p.boot {
                try emit(engine.finishSegment())
                engine.reset()
            }
            let boundary = timeline.accept(p, elapsed: record.elapsed)
            try packet?(record, p, timeline, boundary.new || boundary.gap)
            // One source may trail the other by the analyzer's patience. Read that far past the interval.
            if timeline.time(Double(p.lastUs)/1e6) > interval.upperBound + Double(RealtimeAnalyzer.patience) / 1e6 + 0.3 { break }
            try emit(engine.ingest(record.data))
        }
    }

    static func chunk(_ raw: URL, marks: [LabCheckpoint], interval: ClosedRange<Double>) throws -> [LabPoint] {
        let mark = marks.last { $0.second <= interval.lowerBound - Double(RealtimeAnalyzer.patience) / 1e6 - 0.3 } ?? LabCheckpoint()
        var result: [LabPoint] = []
        try visit(raw, interval: interval, from: mark) { result.append($0) }
        return result
    }

    /// Whole-recording levels and a coarse time course, from the same windows Compare uses.
    static func overview(_ raw: URL, duration: Double) throws -> LabSummary {
        let span = max(duration, 0.25)
        let points = Int(min(60, max(1, span / 0.2)))
        let step = span / Double(points)
        var squares = [[Double]](repeating: [Double](repeating: 0, count: points), count: 2)
        var counts = [[Int]](repeating: [Int](repeating: 0, count: points), count: 2)
        var extrema = Array(repeating: Array(repeating: LabExtrema(), count: points), count: 2)
        let metrics = try summarize(raw, interval: 0...duration) { point in
            let i = min(points-1, max(0, Int(point.second / step)))
            if let v = point.frame.sound?.rms { extrema[0][i].add(v, at: LabTime.us(point.second)); squares[0][i] += v*v; counts[0][i] += 1 }
            if let v = point.frame.vibration?.rms { extrema[1][i].add(v, at: LabTime.us(point.second)); squares[1][i] += v*v; counts[1][i] += 1 }
        }
        func course(_ c: Int) -> [Double?] {
            (0..<points).map { counts[c][$0] > 0 ? sqrt(squares[c][$0] / Double(counts[c][$0])) : nil }
        }
        return LabSummary(soundRMS: metrics.audio.rms, vibrationRMS: metrics.vibration.rms, step: step,
                          sound: course(0), vibration: course(1), audioRates: metrics.audioRates, extrema: extrema, gaps: metrics.breaks)
    }

    static func summarize(_ raw: URL, interval: ClosedRange<Double>, each: ((LabPoint) -> Void)? = nil) throws -> LabMetrics {
        let lo = LabTime.us(interval.lowerBound), hi = LabTime.us(interval.upperBound)
        var metrics = LabMetrics()
        var previousIndex: [UInt32?] = [nil, nil], previousEnd: [Int64?] = [nil, nil]
        var previousStride = [0, 0], epoch = 0
        try visit(raw, interval: interval, packet: { r,p,t,_ in
            guard let p else {
                if r.kind == .interruption || r.kind == .raw {
                    let at = Int64(clamping: r.elapsed)
                    if lo <= at && at < hi { metrics.interrupted = true }
                }
                return
            }
            let c = p.channel
            let first = t.sessionUs(p.time(0)), last = t.sessionUs(p.lastUs)
            let period = max(1, Int64((Double(p.period)/65536).rounded()))
            let end = last + min(Int64.max - last, period)
            if epoch != t.number {
                if epoch > 0 {
                    for i in 0..<2 {
                        if let before = previousEnd[i], before < hi && first >= lo {
                            metrics.reasons[i].insert(.continuity)
                            metrics.addBreak(i, before, max(first,before), uncertain: true)
                        }
                    }
                }
                previousIndex = [nil,nil]; previousEnd = [nil,nil]; epoch = t.number
            }
            if let expected = previousIndex[c], let before = previousEnd[c] {
                let profile = previousStride[c] != p.stride
                let lost = expected != p.first
                let discontinuity = abs(first - before) > max(2500, 2 * period)
                if lost || discontinuity || (!profile && p.flags & 1 != 0) {
                    let start = min(first,before), stop = max(first,before)
                    if start < hi && (stop > lo || start == stop && start >= lo) {
                        let uncertain = !lost || first <= before
                        metrics.reasons[c].insert(uncertain ? .continuity : .gap)
                        metrics.addBreak(c, start, stop, uncertain: uncertain)
                    }
                }
            }
            previousIndex[c] = p.first &+ UInt32(p.count*p.stride)
            previousStride[c] = p.stride
            previousEnd[c] = end
            guard first < hi, end > lo else { return }
            metrics.rawCoverage[c].add(max(first,lo), min(end,hi))
            metrics.seen[c] = true
            metrics.first[c] = min(metrics.first[c],LabTime.seconds(first))
            metrics.last[c] = max(metrics.last[c],LabTime.seconds(end))
            metrics.hzSum[c] += p.sampleHz*Double(p.count); metrics.hzCount[c] += p.count
            if p.flags & 2 != 0 { metrics.reasons[c].insert(.clipping) }
            metrics.strides[c].insert(p.stride)
            if c == 0, metrics.lastAudioStride != p.stride {
                metrics.lastAudioStride = p.stride
                metrics.audioRates.append(LabRateChange(second: LabTime.seconds(first), hz: p.sampleHz.rounded()))
            }
        }) { value in
            let end = LabTime.us(value.second)
            guard end >= 250_000, lo <= end - 250_000, end <= hi else { return }
            metrics.audio.add(value.frame.sound)
            metrics.vibration.add(value.frame.vibration)
            for (i, spectrum) in [value.frame.sound, value.frame.vibration].enumerated() where spectrum != nil {
                metrics.windowCoverage[i].add(end-250_000, end)
            }
            if let shared = value.frame.sharedHz { metrics.sharedSum += shared; metrics.sharedCount += 1 }
            each?(value)
        }
        // Preserve the established allowance for channel startup/tail latency.
        for i in 0..<2 where metrics.seen[i] {
            if metrics.first[i]-interval.lowerBound > 0.15 || interval.upperBound-metrics.last[i] > 0.15 {
                metrics.reasons[i].insert(.edge)
            }
        }
        return metrics
    }
}

struct LabSpectrumMean {
    var count = 0, peakCount = 0
    var squareSum = 0.0, peakSum = 0.0, step = 0.0
    var power: [Double] = [], contributions: [Int] = []
    var rms: Double? { count > 0 ? sqrt(squareSum/Double(count)) : nil }
    var peak: Double? { peakCount > 0 ? peakSum/Double(peakCount) : nil }
    mutating func add(_ s: AnalyzerSpectrum?) {
        guard let s else { return }
        count += 1; squareSum += s.rms*s.rms
        if let hz = s.peakHz { peakSum += hz; peakCount += 1 }
        if power.isEmpty {
            step = s.binHz; power = Array(repeating: 0, count: s.levelsDB.count)
            contributions = Array(repeating: 0, count: power.count)
        }
        // Use the first window's frequency grid; interpolate power, never dB, for clock variation.
        for i in power.indices {
            let bin = Double(i)*step/s.binHz, left = Int(bin)
            guard left < s.levelsDB.count, Double(i)*step <= s.sampleHz/2 else { break }
            let right = min(left+1, s.levelsDB.count-1)
            let a = pow(10, Double(s.levelsDB[left])/10), b = pow(10, Double(s.levelsDB[right])/10)
            power[i] += a + (b-a)*(bin-Double(left)); contributions[i] += 1
        }
    }
    func db(_ i: Int) -> Double? {
        guard contributions[i] == count, count > 0 else { return nil }
        return 10*log10(max(1e-20, power[i]/Double(count)))
    }
}
struct LabCoverage {
    private(set) var microseconds: Int64 = 0
    private var through: Int64 = 0
    mutating func add(_ start: Int64, _ end: Int64) {
        microseconds += max(0, end - max(through, start))
        through = max(through, end)
    }
}

struct LabBreak: Codable, Equatable {
    let channel: Int, startUs, endUs: Int64
    let uncertain: Bool
}

enum LabQualityReason: String, CaseIterable {
    case gap = "Missing sample indices."
    case continuity = "Restart or uncertain sample continuity."
    case clipping = "Clipped samples."
    case edge = "Incomplete sample coverage at the selection edge."
}

struct LabMetrics {
    var audio = LabSpectrumMean(), vibration = LabSpectrumMean()
    var sharedSum = 0.0, sharedCount = 0, interrupted = false
    var rawCoverage = [LabCoverage(), LabCoverage()], windowCoverage = [LabCoverage(), LabCoverage()]
    var reasons: [Set<LabQualityReason>] = [[], []]
    var breaks: [LabBreak] = []
    mutating func addBreak(_ channel: Int, _ start: Int64, _ end: Int64, uncertain: Bool) {
        breaks.append(LabBreak(channel: channel, startUs: start, endUs: end, uncertain: uncertain))
    }
    var seen = [false,false], strides: [Set<Int>] = [[],[]]
    var first = [Double.infinity,Double.infinity], last = [-Double.infinity,-Double.infinity]
    var hzSum = [0.0,0.0], hzCount = [0,0]
    var audioRates: [LabRateChange] = [], lastAudioStride = 0
    var sharedHz: Double? { sharedCount > 0 ? sharedSum/Double(sharedCount) : nil }
    static func assess(_ channel: Int, _ a: LabMetrics, _ b: LabMetrics,
                       _ sa: LabSession, _ sb: LabSession) -> LabComparisonAssessment {
        var result = LabComparisonAssessment()
        let sound = channel == 0
        if a.interrupted || b.interrupted { result.blockers.append("Interrupted stream or unreadable packet.") }
        if sa.sensor.identity != sb.sensor.identity { result.blockers.append("Different sensors; their relative calibration is unknown.") }
        if sa.algorithm != sb.algorithm { result.blockers.append("Analysis versions differ.") }
        if sound {
            if sa.sensor.gain != sb.sensor.gain { result.blockers.append("Microphone gain differs.") }
            if sa.sensor.audioHz != sb.sensor.audioHz { result.blockers.append("Microphone sample profile differs.") }
        } else if sa.sensor.range != 4 || sb.sensor.range != 4 || sa.sensor.imuHz != sb.sensor.imuHz {
            result.blockers.append("Acceleration range or sample profile differs.")
        }
        let reasons = a.reasons[channel].union(b.reasons[channel])
        result.blockers += LabQualityReason.allCases.filter { reasons.contains($0) }.map(\.rawValue)
        if !a.seen[channel] || !b.seen[channel] { result.blockers.append(sound ? "No sound data." : "No vibration data.") }
        else {
            if a.strides[channel].count > 1 || b.strides[channel].count > 1 {
                result.blockers.append("Transfer profile changed. Choose a stable interval.")
            } else if a.strides[channel] != b.strides[channel] { result.blockers.append("Transfer bandwidth differs.") }
            let hzA = a.hzSum[channel]/Double(a.hzCount[channel]), hzB = b.hzSum[channel]/Double(b.hzCount[channel])
            if abs(hzA-hzB) > min(hzA,hzB)*0.02 { result.blockers.append("Measured sample rates differ by more than 2%.") }
            if (sound ? min(a.audio.count,b.audio.count) : min(a.vibration.count,b.vibration.count)) == 0 {
                result.blockers.append("No complete window in this selection.")
            }
        }
        let ma = sa.machineSnapshot, mb = sb.machineSnapshot
        if !sound {
            result.field(.mounting, ma?.mounting, mb?.mounting, blocks: true)
            result.field(.orientation, ma?.orientation, mb?.orientation, blocks: true)
        }
        result.field(.position, ma?.position, mb?.position, blocks: !sound)
        result.field(.conditions, sa.conditions, sb.conditions, blocks: false)
        return result
    }

    static func limitation(_ channel: Int, _ a: LabMetrics, _ b: LabMetrics, _ sa: LabSession, _ sb: LabSession) -> String? {
        let blockers = assess(channel,a,b,sa,sb).blockers
        return blockers.isEmpty ? nil : blockers.joined(separator: " ")
    }
}

struct LabComparisonAssessment {
    fileprivate enum Field: String {
        case mounting = "Mounting", orientation = "Orientation"
        case position = "Measurement position", conditions = "Operating conditions"
    }
    var blockers: [String] = [], notes: [String] = []
    private(set) var conditionNote: String?, channelNote: String?
    var allowsAmplitude: Bool { blockers.isEmpty }

    static func recorded(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.caseInsensitiveCompare("Not recorded") != .orderedSame else { return nil }
        return value
    }

    fileprivate mutating func field(_ field: Field, _ a: String?, _ b: String?, blocks: Bool) {
        let left = Self.recorded(a), right = Self.recorded(b), label = field.rawValue
        let note: String
        switch (left, right) {
        case let (left?, right?):
            guard left.caseInsensitiveCompare(right) != .orderedSame else { return }
            note = field == .conditions ? "Recorded operating conditions differ." : label + " differs."
            if blocks { blockers.append(note); return }
        case (nil,nil):
            note = field == .conditions ? "Operating conditions not recorded." : label + " not recorded for either measurement."
        case (nil,_): note = label + " not recorded for A."
        case (_,nil): note = label + " not recorded for B."
        }
        notes.append(note)
        if field == .conditions { conditionNote = note }
        else if channelNote == nil && (field == .mounting || left != nil || right != nil) { channelNote = note }
    }
}

struct LabComparisonChange {
    let difference: Double?, percent: Double?
    init(channel: PlotChannel, a: Double, b: Double) {
        if channel == .sound {
            difference = a > 0 && b > 0 ? 20 * log10(b/a) : nil
            percent = nil
        } else {
            difference = (b-a)*1000
            percent = a > 0.0024 ? 100*(b-a)/a : nil
        }
    }
}
