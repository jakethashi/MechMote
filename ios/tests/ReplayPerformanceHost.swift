import SwiftUI
import Darwin.Mach
// Test host for tools/check_player.py --prepare-bench. Compiled only in the temporary benchmark app.
struct PhysicalReplayProbe: View {
    @StateObject var player = ReplayTransport()
    @State var session: LabSession?
    @State var folder: URL?
    @State var showLevels = true
    @State var overview: LabSummary?
    var body: some View {
        VStack {
            if let session, let folder {
                Picker("View", selection: $showLevels) { Text("Levels").tag(true); Text("Spectrum").tag(false) }.pickerStyle(.segmented)
                if showLevels {
                    if let overview {
                        ForEach([PlotChannel.vibration,.sound], id: \.self) { channel in
                            Text(channel.rawValue + " · " + channel.unit)
                            LabCourse(summary: overview, channel: channel, domain: 0...session.duration, position: player.position)
                        }
                    } else { ProgressView("Preparing levels…") }
                } else { LabSpectrumDetail(session: session, raw: LabFiles.raw(folder), player: player) }
                PlaybackControls(player: player, duration: session.duration)
            } else { Text("Bench fixture") }
        }
        .onChange(of: player.position) { _,_ in StreamTrace.log("bench-cursor gen=\(player.generation) at=\(SpectrumPlayhead.now)") }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("library")
            guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
            for d in dirs.sorted(by: { $0.path < $1.path }) {
                guard let s = try? LabFiles.read(LabSession.self,LabFiles.manifest(d)) else { continue }
                folder = d; session = s; showLevels = true; overview = nil
                overview = try? await Task.detached { try LabAnalysis.overview(LabFiles.raw(d), duration: s.duration) }.value
                try? await Task.sleep(for: .seconds(2))
                let t = SpectrumPlayhead.now
                showLevels = false
                try? await Task.sleep(for: .milliseconds(50))
                while !player.ready, !Task.isCancelled, SpectrumPlayhead.now-t < 30 {
                    try? await Task.sleep(for: .milliseconds(15))
                }
                guard player.ready, !Task.isCancelled else { StreamTrace.log("bench-load-failed"); return }
                StreamTrace.log("bench-index duration=\(s.duration) seconds=\(SpectrumPlayhead.now-t) bytes=\(s.bytes)")
                func memory(_ stage: String) {
                    var info = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride/4)
                    let code = withUnsafeMutablePointer(to: &info) { ptr in ptr.withMemoryRebound(to: Int32.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
                    StreamTrace.log("bench-memory stage=\(stage) duration=\(s.duration) bytes=\(code == KERN_SUCCESS ? info.phys_footprint : 0)")
                }
                memory("initial")
                StreamTrace.log("bench-device os=\(UIDevice.current.systemVersion) powerSave=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
                for i in 0..<50 {
                    guard !Task.isCancelled else { return }
                    let center = 30 + Double(i/2 % 6) * (s.duration-60)/6
                    let target = i%2 == 0 ? center : center+1
                    StreamTrace.log("bench-seek kind=\(i%2 == 0 ? "miss" : "hit") gen=\(player.generation+1) duration=\(s.duration)")
                    player.seek(target)
                    try? await Task.sleep(for: .milliseconds(600))
                }
                memory("50")
                let until = SpectrumPlayhead.now + 60
                var i = 0
                while SpectrumPlayhead.now < until {
                    guard !Task.isCancelled else { return }
                    let j = i%30
                    player.seek((0.05 + 0.9*Double(j<15 ? j : 29-j)/14)*s.duration)
                    i+=1
                    try? await Task.sleep(for: .milliseconds(64))
                }
                try? await Task.sleep(for: .seconds(1)); memory("stress"); StreamTrace.log("bench-stress count=\(i) duration=\(s.duration)")
                session = nil; player.pause(); player.seek(0)
                try? await Task.sleep(for: .milliseconds(300))
            }
            StreamTrace.log("bench-finished")
        }
    }
}
