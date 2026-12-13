import Foundation

@main struct LabPlayerCheck {
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func check(_ ok: Bool, _ why: String) throws { if !ok { throw LabIssue(why) } }
        let s = LabSession(title: "Fixture", sensor: LabSensor(identity: "fixture", firmware: "test", range: 4, gain: 20, audioHz: 16000, imuHz: 416, policy: 0))
        func summary(_ name: String, _ interval: ClosedRange<Double>) throws -> LabMetrics {
            try LabAnalysis.summarize(url(name), interval: interval)
        }
        let tailReader = try LabReader(url("single"))
        var delayed = s, audit = LabAudit()
        while let record = try tailReader.next() {
            audit.apply(LabRecord(kind: record.kind, elapsed: record.elapsed + record.elapsed / 4, data: record.data), to: &delayed)
        }
        delayed.state = .completed
        try check(delayed.duration - delayed.timelineDuration > 1.9 && delayed.timelineDuration > 7.9,
                  "Phone delivery time extended a continuous sensor timeline")
        try check(audit.missingAtStop(10_000_000) == nil && audit.missingAtStop(13_000_000) != nil,
                  "Stop must distinguish late delivery from a silent receiver")
        delayed.state = .incomplete
        try check(delayed.timelineDuration == delayed.duration, "A known outage was trimmed")
        let clean = try summary("single", 1...3)
        for tick in 10...35 {
            let end = tick*100_000, start = end-250_000
            for (lo, hi, count) in [(start,end,1),(start+1,end,0),(start,end-1,0)] {
                let m = try summary("down", Double(lo)/1e6...Double(hi)/1e6)
                try check(m.audio.count == count && m.vibration.count == count, "Exact interval failed at \(lo)…\(hi)")
            }
        }
        let off = try summary("single",1.021...1.271)
        try check(LabMetrics.limitation(0,off,clean,s,s) == "No complete window in this selection.", "Off-grid explanation")
        let union = try summary("single",0.75...1.10)
        try check(union.windowCoverage.allSatisfy { $0.microseconds == 350000 }, "Window union")
        let clip = try summary("clip",1.5...2.5)
        try check(clip.audio.count == 6 && clip.vibration.count == 8 && clip.reasons[0] == [.clipping] && clip.reasons[1].isEmpty, "Clipping isolation")
        for r in [1.50...2, 2.50...3] { try check(try summary("clip",r).reasons.allSatisfy(\.isEmpty), "Clipping leaked outside selection") }
        let down = try summary("down",0...8), up = try summary("up",0...8)
        for (x,y) in [(down,clean),(clean,up),(down,up),(down,down)] {
            try check(LabMetrics.limitation(0,x,y,s,s)?.contains("Choose a stable interval") == true && x.reasons[0].isEmpty &&
                LabMetrics.limitation(1,x,y,s,s) == nil,"Profile isolation")
        }
        for name in ["boot", "down", "up"] {
            let raw = url(name), index = try LabAnalysis.index(raw)
            let sequential = try LabAnalysis.chunk(raw, marks: [], interval: 0...8)
            for interval in [0.0...0.5, 3.8...4.65, 5.3...5.8, 7.5...8] {
                let seek = try LabAnalysis.chunk(raw, marks: index, interval: interval)
                let expected = sequential.filter { interval.contains($0.second) }
                try check(seek.count == expected.count, "Missing seek frames at \(interval)")
                for (p,q) in zip(seek,expected) {
                    try check(p.second == q.second && p.frame.sound?.levelsDB == q.frame.sound?.levelsDB &&
                              p.frame.vibration?.levelsDB == q.frame.vibration?.levelsDB &&
                              p.frame.shortSound?.levelsDB == q.frame.shortSound?.levelsDB,
                              "Seek mismatch across \(name) at \(q.second)")
                }
            }
        }
        // A trailing channel is normal at Stop, a reboot or an explicit link break.
        // Keep only sound before the first boundary, then only vibration near EOF.
        for reboot in [false, true] {
            let input = try LabReader(url(reboot ? "boot" : "single"))
            let file = url(reboot ? "asymmetric-boot" : "asymmetric-break")
            var wire = Data(), crossed = false
            while let record = try input.next() {
                guard let p = SignalPacket(Array(record.data)) else { continue }
                if record.elapsed >= 4_000_000, !crossed {
                    crossed = true
                    if !reboot {
                        wire.append(try LabRecord(kind: .interruption, elapsed: record.elapsed, data: Data()).encoded())
                    }
                }
                if (2_000_000..<4_000_000).contains(record.elapsed) && p.channel == 1 { continue }
                if record.elapsed >= 6_000_000 && p.channel == 0 { continue }
                wire.append(try record.encoded())
            }
            try wire.write(to: file)
            for (interval, sound) in [(2.5...3.5, true), (6.5...7.5, false)] {
                let found = try LabAnalysis.summarize(file, interval: interval)
                let full = try summary(reboot ? "boot" : "single", interval)
                let kept = sound ? found.audio : found.vibration
                let expected = sound ? full.audio : full.vibration
                let absent = sound ? found.vibration : found.audio
                try check(kept.count > 0 && kept.count == expected.count && kept.rms == expected.rms &&
                          absent.count == 0, "Incorrect channel tail at \(interval), reboot=\(reboot)")
            }
        }
        var mounted = s
        var magnet = LabMachine()
        magnet.mounting = "Magnet"
        mounted.machineSnapshot = magnet
        func assessment(_ a: LabSession, _ b: LabSession, _ ch: Int = 1) -> LabComparisonAssessment {
            LabMetrics.assess(ch, clean, clean, a, b)
        }
        var legacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(magnet)) as! [String: Any]
        legacyJSON.removeValue(forKey: "mounting")
        legacyJSON["orientation"] = NSNull()
        let legacy = try JSONDecoder().decode(LabMachine.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        try check(legacy.mounting.isEmpty && legacy.orientation.isEmpty && legacy.id == magnet.id, "Legacy snapshot lost its identity")
        let missing = assessment(s, mounted)
        try check(missing.allowsAmplitude && missing.notes.contains("Mounting not recorded for A."), "Missing snapshot")
        for value in ["", "  ", "Not recorded"] {
            var empty = mounted
            empty.machineSnapshot?.mounting = value
            try check(assessment(empty, mounted).notes == missing.notes &&
                      assessment(empty, mounted).allowsAmplitude, "Absent mounting representations disagree")
        }
        try check(assessment(mounted, s).notes.contains("Mounting not recorded for B.") &&
                  assessment(s,s).notes.contains("Mounting not recorded for either measurement."), "Unknown sides")
        var otherMount = mounted
        otherMount.machineSnapshot?.mounting = " magnet  "
        try check(assessment(otherMount, mounted).allowsAmplitude, "Equivalent mounting")
        otherMount.machineSnapshot?.mounting = "Adhesive"
        let different = assessment(otherMount,mounted)
        try check(!different.allowsAmplitude && different.blockers.contains("Mounting differs.") &&
                  !different.notes.isEmpty && assessment(otherMount,mounted,0).allowsAmplitude, "Known conflict with unknown orientation")
        let gain = LabSession(title: "Gain", sensor: LabSensor(identity: "fixture", firmware: "test", range: 4, gain: 35, audioHz: 16000, imuHz: 416, policy: 0))
        let soundIssues = LabMetrics.assess(0,clip,clean,s,gain)
        try check(soundIssues.blockers.contains("Microphone gain differs.") && soundIssues.blockers.contains(LabQualityReason.clipping.rawValue)
                  && assessment(s,gain).allowsAmplitude, "Gain and clipping must block only the sound comparison")
        try check(LabComparisonChange(channel: .vibration, a: 0.0024, b: 0.0048).percent == nil &&
                  LabComparisonChange(channel: .vibration, a: 0.0024001, b: 0.0048).percent != nil, "Strict percent threshold")
        try check(LabComparisonChange(channel: .sound, a: 0, b: 0).difference == nil && assessment(s,s,0).allowsAmplitude,
                  "Undefined ratio must not forbid a valid spectrum")
        let twice = try summary("double",1...3), zero = try summary("zero",1...3)
        try check(zero.audio.rms == 0 && zero.vibration.rms == 0 && LabMetrics.limitation(0,zero,clean,s,s) == nil, "Valid silence")
        guard let a = clean.vibration.rms, let b = twice.vibration.rms, let x = clean.audio.rms, let y = twice.audio.rms else { throw LabIssue("Missing level") }
        try check(abs(20*log10(y/x)-6.0206) < 0.0001 && abs((b-a)/a-1)<1e-8 && abs((a-b)/b+0.5)<1e-8,"Known amplitude and swap")
        let nav = try LabAnalysis.overview(url("long"),duration: 3600), marks = try LabAnalysis.index(url("long"))
        try check(nav.extrema?.first?.count == 60 && nav.extrema?[0][1].low == 0, "Quiet events lost from overview")
        for section in [97.0...106, 237...243] {
            let points = try LabAnalysis.chunk(url("long"),marks: marks,interval: section)
            let runs = zip(points,points.dropFirst()).filter { $0.0.frame.sound?.rms != 0 && $0.1.frame.sound?.rms == 0 }
            try check(runs.count == (section.lowerBound == 97 ? 2 : 1), "Quiet events lost from local detail")
        }
        let gaps = nav.gaps ?? []
        try check(gaps.count == 3 && gaps.filter { $0.channel == 0 }.count == 2 &&
                  gaps.contains { $0.channel == 0 && abs($0.startUs-310_000_000)<10 && abs($0.endUs-311_000_000)<10 }, "Per-channel gap coordinates")
        let damaged = url("recovered")
        try FileManager.default.createDirectory(at: LabFiles.raw(damaged).deletingLastPathComponent(), withIntermediateDirectories: true)
        let reader = try LabReader(url("down"))
        var prefix = Data()
        while let record = try reader.next(), record.elapsed < 3_000_000 { prefix.append(try record.encoded()) }
        let valid = prefix.count
        prefix.append(contentsOf: [77,76,1]); try prefix.write(to: LabFiles.raw(damaged))
        var old = s; old.summary = try LabAnalysis.overview(url("down"),duration: 8)
        let repaired = try LabWriter.recover(old,directory: damaged)
        try check(repaired.summary == nil && repaired.rawRevision != nil && repaired.duration < 3.01 && repaired.bytes == valid, "Stale recovered overview")
        print("PASS 26/26 exact, 0/52 shortened; coverage, profile, clipping, zero, 2× and swap, recovery; 60 bins, local quiet intervals and three channel gaps.")
    }
}
