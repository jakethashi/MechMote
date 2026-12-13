import Foundation

// Host test. Feed an explicit saved or generated packet fixture; no audio or hardware APIs.
@main struct LabCheck {
    static func check(_ ok: @autoclosure () -> Bool, _ why: String) throws {
        if !ok() { throw LabIssue(why) }
    }
    static func wait(_ condition: () -> Bool) throws {
        let until = Date().addingTimeInterval(10)
        while !condition() && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        try check(condition(), "Timed out waiting for library I/O")
    }
    static func main() throws {
        let args = CommandLine.arguments
        let input = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        let store = LabStore(root: root); try wait { store.loaded }
        var a = LabMachine(), b = LabMachine()
        a.name = "Fixture stand A"; b.name = "Fixture stand B"
        try store.saveMachine(a); try store.saveMachine(b)
        let sensor = LabSensor(identity: "offline-fixture",firmware: "test replay",range: 4,gain: 20,audioHz: 16000,imuHz: 416,policy: 0)
        var s = LabSession(title: "Offline reference",sensor: sensor,machineSnapshot: a,machineID: a.id)
        let writer = try LabWriter(root: root, session: s) { _ in }
        var liveFrames: [AnalyzerSnapshot] = [], at = 0, audio = 0, xyz = 0, count = 0, examples = [Data]()
        let live = RealtimeAnalyzer()
        while at < input.count {
            let n = Int(input[at]) | Int(input[at+1]) << 8
            let data = input.subdata(in: at+2..<at+2+n); at += n+2
            guard let p = SignalPacket(Array(data)) else { throw LabIssue("Invalid test packet") }
            if p.channel == 0 { audio += p.count } else { xyz += p.count }
            if examples.count < 1500 { examples.append(data) }
            liveFrames += live.ingest(data)
            writer.append(.raw,data); count += 1
            if count % 64 == 0 { writer.drain() }
        }
        writer.finish(); writer.drain()
        let dir = store.folder(s.id), raw = LabFiles.raw(dir)
        s = try LabFiles.read(LabSession.self,LabFiles.manifest(dir))
        try check(!s.state.unfinished && s.channels[0].samples == audio && s.channels[1].samples == xyz, "Writer lost samples")
        let indexed = try LabAnalysis.index(raw)
        let offline = try LabAnalysis.chunk(raw, marks: indexed, interval: 0...s.duration)
        try check(liveFrames.count == offline.count, "Different live and replay frame counts")
        for (f,v) in zip(liveFrames,offline) {
            try check(f.time == v.frame.time && f.sound?.rms == v.frame.sound?.rms && f.vibration?.rms == v.frame.vibration?.rms &&
                      f.sharedHz == v.frame.sharedHz && f.sound?.levelsDB == v.frame.sound?.levelsDB, "Replay differs from live DSP")
        }
        let interval = (s.duration*0.4)...(s.duration*0.7)
        let seek = try LabAnalysis.chunk(raw,marks: indexed,interval: interval)
        let sequential = offline.filter { interval.contains($0.second) }
        try check(seek.count == sequential.count && !seek.isEmpty, "Missing seek data")
        for (f,v) in zip(seek,sequential) { try check(f.frame.sound?.levelsDB == v.frame.sound?.levelsDB && f.frame.sharedHz == v.frame.sharedHz, "Scrub pre-roll mismatch") }
        try check(LabTime.parse("1:01:02.000001") == 3_662_000_001 &&
                  LabTime.parse("1,0000005") == 1_000_001 && LabTime.parse("1:60") == nil, "Exact time entry failed")
        for point in offline.filter({ $0.second > 0.6 && $0.frame.sound != nil && $0.frame.vibration != nil }).prefix(26) {
            let end = LabTime.us(point.second), start = end - 250_000
            for (lo, hi, count) in [(start,end,1),(start+1,end,0),(start,end-1,0)] {
                let metrics = try LabAnalysis.summarize(raw, interval: LabTime.seconds(lo)...LabTime.seconds(hi))
                try check(metrics.audio.count == count && metrics.vibration.count == count, "Exact 250 ms window boundary failed")
            }
            let two = try LabAnalysis.summarize(raw, interval: LabTime.seconds(start)...LabTime.seconds(end+100_000))
            try check(two.windowCoverage.allSatisfy { $0.microseconds == 350_000 }, "Overlapping windows counted twice")
        }
        let x = try LabAnalysis.summarize(raw,interval: interval), y = try LabAnalysis.summarize(raw,interval: interval)
        try check(x.audio.count > 0 && x.audio.rms == y.audio.rms && x.vibration.rms == y.vibration.rms && x.audio.power == y.audio.power, "A/B identity")
        // The stored overview uses the same windows as a comparison of the whole recording.
        try check(s.summary == nil, "A manifest without an overview must still load")
        let whole = try LabAnalysis.summarize(raw,interval: 0...max(s.duration,0.25)), overview = try LabAnalysis.overview(raw,duration: s.duration)
        try check(overview.soundRMS == whole.audio.rms && overview.vibrationRMS == whole.vibration.rms && overview.soundRMS != nil, "Overview differs from comparison")
        try check(overview.audioRates.count == 1 && overview.audioRates[0].hz == 16000 && !overview.bandwidthChanged, "Audio rate history is wrong")
        try check(!overview.vibration.isEmpty && overview.vibration.count <= 60 && overview.vibration.contains { $0 != nil }, "Time course is empty")
        var changed = s
        changed.sensor = LabSensor(identity: sensor.identity, firmware: sensor.firmware, range: 4,gain: 12,audioHz: 16000,imuHz: 416,policy: 0)
        try check(LabMetrics.limitation(0,x,y,s,changed) != nil, "Different gain incorrectly comparable")
        var bandwidth = y; bandwidth.strides[0] = [8]
        try check(LabMetrics.limitation(0,x,bandwidth,s,s) != nil, "Different bandwidth incorrectly comparable")
        let zipFile = try LabExport.zip(s,directory: dir)
        try FileManager.default.moveItem(at: zipFile,to: root.deletingLastPathComponent().appendingPathComponent("reference.zip"))

        // Quick capture via the same store input used by the BLE delegate.
        let quick = LabSession(title: "Interrupted fixture", sensor: sensor)
        try store.start(quick)
        do { try store.start(quick); throw LabIssue("Second recorder accepted") }
        catch let e as LabIssue { try check(e.message.contains("already active"),e.message) }
        for d in examples.prefix(60) { store.append(.raw,d,sensorID: sensor.identity) }
        store.interrupt("Test background or disconnect")
        store.append(.raw,examples[0],sensorID: "different")
        for data in examples.prefix(60) {
            var reboot = data; reboot[4] ^= 0x40
            store.append(.raw,reboot,sensorID: sensor.identity)
        }
        store.stop(); try wait { store.active == nil }
        var q = store.sessions.first { $0.id == quick.id }!
        try check(q.state == .incomplete && q.anchors.count == 2 && q.interruptions == 1 && q.anchors[0].boot != q.anchors[1].boot, "Gap or reboot lost")
        q.machineID = b.id; try store.saveSession(q)
        a.name = "Renamed stand"; try store.saveMachine(a)
        let third = LabSession(title: "Third fixture", sensor: sensor,machineSnapshot: b,machineID: b.id)
        try store.start(third); for d in examples.prefix(90) { store.append(.raw,d,sensorID: sensor.identity) }
        store.stop(); try wait { store.active == nil }
        // A finished recording gets its overview in the background, without being asked.
        try wait { store.sessions.first { $0.id == third.id }?.summary != nil }
        let reloaded = LabStore(root: root); try wait { reloaded.loaded }
        try check(reloaded.sessions.first { $0.id == third.id }?.summary?.version == LabSummary.current, "Overview was not saved in the manifest")
        // A measurement saved before overviews existed gets one on request, once.
        try check(reloaded.sessions.first { $0.id == s.id }?.summary == nil, "Unexpected overview in an older manifest")
        reloaded.ensureSummary(s.id); reloaded.ensureSummary(s.id)
        try wait { reloaded.sessions.first { $0.id == s.id }?.summary != nil }
        try check(reloaded.sessions.first { $0.id == s.id }?.summary == overview, "Stored overview differs from the direct one")
        let rewritten = try LabFiles.read(LabSession.self,LabFiles.manifest(dir))
        try check(rewritten.summary == overview, "Older manifest was not updated")
        try check(reloaded.sessions.count == 3 && reloaded.machines.count == 2 && reloaded.sessions.first { $0.id == s.id }?.machineSnapshot?.name == "Fixture stand A","Catalogue or snapshot changed on relaunch")
        try reloaded.deleteMachine(b.id,cascade: false)
        try check(reloaded.sessions.count == 3 && reloaded.sessions.first { $0.id == q.id }?.machineID == nil,"Deleting machine destroyed measurements")
        try reloaded.saveMachine(b)
        q.machineID = b.id; try reloaded.saveSession(q)
        let scratch = root.deletingLastPathComponent().appendingPathComponent("faults")
        try FileManager.default.createDirectory(at: scratch,withIntermediateDirectories: true)
        var checks = 0
        let storageTest = LabSession(title: "Storage fault", sensor: sensor)
        let low = try LabWriter(root: scratch, session: storageTest, freeSpace: { _ in checks += 1; return checks == 1 ? 50_000_000 : 100 }) { _ in }
        for d in examples.prefix(30) { low.append(.raw,d) }
        low.append(.interruption,Data("test".utf8)); low.drain(); low.finish(); low.drain()
        let faultDir = LabFiles.folder(scratch,storageTest.id)
        var fault = try LabFiles.read(LabSession.self,LabFiles.manifest(faultDir))
        try check(fault.state == .incomplete && (fault.reason?.contains("space") == true || fault.reason?.contains("full") == true),"Low storage was not reported")
        fault.summary = overview
        fault.state = .recording
        try LabFiles.save(fault,LabFiles.manifest(faultDir))
        let file = try FileHandle(forWritingTo: LabFiles.raw(faultDir)); try file.seekToEnd(); try file.write(contentsOf: Data([77,76,1])); try file.close()
        let recovered = LabStore(root: scratch); try wait { recovered.loaded }
        let fixed = recovered.sessions.first!
        try check(fixed.state == .incomplete && fixed.bytes == fault.bytes && fixed.channels[0].samples == fault.channels[0].samples,"Crash recovery did not preserve valid prefix")
        try check(fixed.summary == nil && fixed.rawRevision != fault.rawRevision, "Recovery reused derived data")
        let actualSize = try FileManager.default.attributesOfItem(atPath: LabFiles.raw(faultDir).path)[.size] as! NSNumber
        try check(actualSize.uint64Value == fixed.bytes,"Torn tail not truncated")
        var oldEditor = fault
        oldEditor.notes = "Edited after recovery"
        try recovered.saveSession(oldEditor)
        let edited = try LabFiles.read(LabSession.self, LabFiles.manifest(faultDir))
        try check(edited.summary == nil && edited.rawRevision == fixed.rawRevision &&
                  edited.notes == oldEditor.notes && edited.state == .incomplete, "An old editor restored stale measurements")
        try recovered.reset()
        try check(!FileManager.default.fileExists(atPath: scratch.path), "Confirmed reset left files behind")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let backlog = LabSession(title: "Queue pressure", sensor: sensor)
        let blocked = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var queries = 0
        let throttled = try LabWriter(root: scratch, session: backlog, freeSpace: { _ in
            queries += 1
            if queries == 2 { blocked.signal(); release.wait() }
            return 50_000_000
        }) { _ in }
        throttled.append(.interruption, Data("Test disk delay".utf8))
        try check(blocked.wait(timeout: .now()+3) == .success, "Could not exercise queue pressure")
        for _ in 0..<320 { throttled.append(.raw, examples[0]) }
        release.signal(); throttled.drain()
        let ended = try LabFiles.read(LabSession.self,LabFiles.manifest(LabFiles.folder(scratch,backlog.id)))
        try check(ended.state == .incomplete && ended.reason?.contains("queue") == true && ended.channels.map(\.blocks).reduce(0,+) < 320, "Backpressure not reported")
        var corrupt = try LabRecord(kind: .raw, elapsed: 0, data: examples[0]).encoded()
        corrupt[16] ^= 0x40
        let damaged = scratch.appendingPathComponent("bad-crc")
        try corrupt.write(to: damaged)
        do { _ = try LabReader(damaged).next(); throw LabIssue("Checksum accepted") }
        catch let e as LabIssue { try check(e.message.contains("checksum"),e.message) }
        if args.contains("--ui-fixtures") {
            for (name, microphone, limit) in [("Short reference", sensor.gain, input.count / 2),
                                               ("Different gain fixture", sensor.gain + 5, input.count)] {
                let profile = LabSensor(identity: sensor.identity, firmware: sensor.firmware, range: sensor.range,
                                        gain: microphone, audioHz: sensor.audioHz, imuHz: sensor.imuHz, policy: sensor.policy)
                let session = LabSession(title: name, sensor: profile, machineSnapshot: a, machineID: a.id)
                let output = try LabWriter(root: root, session: session) { _ in }
                var offset = 0, blocks = 0
                while offset < limit {
                    let length = Int(input[offset]) | Int(input[offset + 1]) << 8
                    output.append(.raw, input.subdata(in: offset+2..<offset+2+length))
                    offset += length+2
                    blocks += 1
                    if blocks.isMultiple(of: 64) { output.drain() }
                }
                output.finish(); output.drain()
            }
        }
        print("Packets \(count), PCM \(audio), XYZ \(xyz), bytes \(s.bytes), duration \(s.duration), frames \(offline.count), paired \(offline.filter { $0.frame.sound != nil && $0.frame.vibration != nil }.count), seek frames \(seek.count), checkpoints \(indexed.count)")
        print("A/B identical; gain and bandwidth guarded; two machines / three sessions; interruption, boot change, storage reserve and crash recovery passed.")
    }
}
