import SwiftUI
import Charts

struct ComparisonIdentity: View {
    let session: LabSession, collisions: [UUID: String]

    static func subtitle(_ s: LabSession) -> String {
        [LabComparisonAssessment.recorded(s.machineSnapshot?.name),
         s.created.formatted(date: .abbreviated, time: .standard),
         replayTime(s.timelineDuration)].compactMap { $0 }.joined(separator: " · ")
    }

    static func collisions(in sessions: [LabSession]) -> [UUID: String] {
        let groups = Dictionary(grouping: sessions) { [$0.title, subtitle($0)] }
        var result: [UUID: String] = [:]
        for group in groups.values where group.count > 1 {
            let ids = group.map { $0.id.uuidString }
            var length = 4
            while Set(ids.map { $0.prefix(length) }).count < ids.count { length += 1 }
            for s in group { result[s.id] = String(s.id.uuidString.prefix(length)) }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.title).font(.subheadline.weight(.semibold))
            Text([Self.subtitle(session), collisions[session.id]].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }.foregroundStyle(.primary).accessibilityElement(children: .combine)
    }
}

private func comparisonRange(_ bounds: ClosedRange<Int64>) -> String {
    func time(_ us: Int64) -> String {
        LabTime.seconds(us).formatted(.number.precision(.fractionLength(1...6)))
    }
    return time(bounds.lowerBound) + "–" + time(bounds.upperBound) + " s"
}

struct LabCompare: View {
    @State var a: UUID
    @State var b: UUID
    @EnvironmentObject private var lab: LabStore
    @State private var selected: [ClosedRange<Int64>]?
    @State private var editIntervals = false
    @State private var details = false
    @State private var frequencies = false
    @State private var channel = 1
    @State private var retry = 0
    private struct Key: Hashable { let id: UUID, revision: UUID?, algorithm: String, bounds: ClosedRange<Int64> }
    private struct Request: Equatable { let keys: [Key], attempt: Int }
    @State private var cached: [Key:LabMetrics] = [:]
    @State private var failure: (request: Request, message: String)?
    private var sessions: [LabSession] { [a,b].compactMap { id in lab.sessions.first { $0.id == id } } }
    private var keys: [Key] {
        sessions.enumerated().map { i,s in
            Key(id: s.id, revision: s.rawRevision, algorithm: s.algorithm, bounds: selected?[i] ?? 0...LabTime.us(s.timelineDuration))
        }
    }
    private var request: Request { Request(keys: keys, attempt: retry) }
    private var result: [LabMetrics]? {
        let values = keys.compactMap { cached[$0] }
        return values.count == 2 ? values : nil
    }
    private func assessment(_ ch: Int, _ pair: [LabMetrics]) -> LabComparisonAssessment {
        LabMetrics.assess(ch, pair[0], pair[1], sessions[0], sessions[1])
    }
    private func overviewNote(_ pair: [LabMetrics]) -> String? {
        let vibration = assessment(1,pair), sound = assessment(0,pair)
        return vibration.conditionNote ?? vibration.notes.first ?? sound.notes.first
    }
    private var rangeLabel: String {
        guard let selected else { return "Whole recordings" }
        if selected[0] == selected[1] { return "Both: " + comparisonRange(selected[0]) }
        return "A " + comparisonRange(selected[0]) + " · B " + comparisonRange(selected[1])
    }

    var body: some View {
        List {
            if sessions.count == 2 {
                Section {
                    let collisions = ComparisonIdentity.collisions(in: sessions)
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { i,s in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(i == 0 ? "A" : "B").font(.headline)
                            ComparisonIdentity(session: s, collisions: collisions)
                        }.accessibilityElement(children: .combine)
                            .accessibilityLabel((i == 0 ? "A · Reference · " : "B · Comparison · ") + [s.title, ComparisonIdentity.subtitle(s), collisions[s.id]].compactMap { $0 }.joined(separator: " · "))
                            .accessibilityValue(comparisonRange(keys[i].bounds))
                            .accessibilityIdentifier(i == 0 ? "compare-A" : "compare-B")
                    }
                } header: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { Text("A · Reference"); Text("B · Comparison") }.fixedSize()
                        VStack(alignment: .leading) { Text("A · Reference"); Text("B · Comparison") }
                    }
                }
                Section {
                    Button { editIntervals = true } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Comparison range").font(.subheadline.weight(.semibold))
                                Text(rangeLabel).font(.subheadline.monospacedDigit())
                                if selected == nil {
                                    Text(keys.enumerated().map { i,key in
                                        (i == 0 ? "A 0–" : "B 0–") + LabTime.seconds(key.bounds.upperBound).formatted(.number.precision(.fractionLength(1))) + " s"
                                    }.joined(separator: " · ")).font(.caption.monospacedDigit())
                                    Text("Includes all recorded phases.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(); Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("compare-range")
                    if let pair = result, let note = overviewNote(pair) {
                        Button { details = true } label: {
                            Label(note, systemImage: "info.circle").font(.footnote)
                        }.accessibilityHint("Shows recorded conditions and limitations")
                    }
                }
                if let pair = result {
                    Section {
                        metricRow(1,pair); metricRow(0,pair)
                    }
                    Section { Button("Explore frequencies") { frequencies = true }.accessibilityIdentifier("compare-frequencies") }
                } else if let failure, failure.request == request {
                    Text(failure.message)
                    Button("Retry") { retry += 1 }
                } else { ProgressView("Calculating…").accessibilityIdentifier("compare-progress") }
            } else { Text("This measurement is no longer available.") }
        }
        .navigationTitle("Compare").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Button("Swap A and B") { (a,b) = (b,a); selected?.swapAt(0,1) }.accessibilityIdentifier("compare-swap")
                Button("Comparison details") { details = true }.disabled(result == nil)
            } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Comparison options").accessibilityIdentifier("compare-menu")
        }
        .navigationDestination(isPresented: $frequencies) {
            List {
                Picker("Spectrum", selection: $channel) { Text("Vibration").tag(1); Text("Sound").tag(0) }
                    .pickerStyle(.segmented).accessibilityIdentifier("compare-signal")
                Section {
                    if let pair = result { spectrum(pair) }
                } header: { Text("Average spectrum over selected range") } footer: { Text(rangeLabel) }
            }.navigationTitle("Explore frequencies").navigationBarTitleDisplayMode(.inline)
        }
        .sheet(isPresented: $details) { comparisonDetails }
        .sheet(isPresented: $editIntervals) {
            if sessions.count == 2 {
                LabIntervalEditor(sessions: sessions, draft: keys.map(\.bounds)) { bounds in
                    let full = sessions.map { 0...LabTime.us($0.timelineDuration) }
                    selected = bounds == full ? nil : bounds
                    editIntervals = false
                }
            }
        }
        .task(id: request) { await calculate(request) }
        .task { lab.ensureSummary(a); lab.ensureSummary(b) }
    }

    @MainActor private func calculate(_ wanted: Request) async {
        let inputs = wanted.keys
        guard inputs.count == 2, result == nil else { return }
        let previous = cached, urls = inputs.map { LabFiles.raw(lab.folder($0.id)) }
        let worker = Task.detached {
            try inputs.enumerated().map { i,key in
                if let value = previous[key] { return value }
                return try LabAnalysis.summarize(urls[i], interval: LabTime.seconds(key.bounds.lowerBound)...LabTime.seconds(key.bounds.upperBound))
            }
        }
        do {
            let values = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, wanted == request else { return }
            cached = Dictionary(uniqueKeysWithValues: zip(inputs, values))
            failure = nil
        } catch is CancellationError {} catch {
            if !Task.isCancelled, wanted == request { failure = (wanted,error.localizedDescription) }
        }
    }

    private var comparisonDetails: some View {
        NavigationStack {
            List {
                if let pair = result {
                    ForEach([1,0], id: \.self) { ch in
                        Section(ch == 1 ? "Vibration" : "Sound") {
                            let state = assessment(ch,pair)
                            ForEach(state.blockers + state.notes, id: \.self) { Text($0) }
                            ForEach(pair.indices, id: \.self) { i in
                                let m = pair[i], name = i == 0 ? "A" : "B"
                                LabeledContent(name + " · raw coverage", value: String(format: "%.6f s",LabTime.seconds(m.rawCoverage[ch].microseconds)))
                                LabeledContent(name + " · window coverage", value: String(format: "%.6f s",LabTime.seconds(m.windowCoverage[ch].microseconds)))
                                LabeledContent(name + " · full windows", value: String(ch == 1 ? m.vibration.count : m.audio.count))
                            }
                        }
                    }
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { i,s in
                        Section((i == 0 ? "A · " : "B · ") + s.title) {
                            let m = s.machineSnapshot
                            ForEach([("Mounting",m?.mounting),("Orientation",m?.orientation),("Position",m?.position),("Operating conditions",s.conditions)], id: \.0) { label,v in
                                LabeledContent(label, value: LabComparisonAssessment.recorded(v) ?? "Not recorded")
                            }
                            LabeledContent("Analysis", value: s.algorithm)
                            LabeledContent("Microphone gain", value: String(s.sensor.gain))
                            LabeledContent("Acceleration range", value: "±\(s.sensor.range) g")
                        }
                    }
                    Text("Changes use unrounded RMS values from complete 250 ms windows. Displayed values are rounded independently.").font(.footnote)
                }
            }.navigationTitle("Comparison details").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { details = false } }
        }
    }

    private func metricRow(_ ch: Int, _ pair: [LabMetrics]) -> some View {
        let metric: PlotChannel = ch == 0 ? .sound : .vibration
        let values = pair.map { ch == 0 ? $0.audio.rms : $0.vibration.rms }
        let state = assessment(ch,pair)
        return VStack(alignment: .leading, spacing: 4) {
            Text(ch == 0 ? "Sound level" : "Vibration").font(.subheadline).foregroundStyle(.secondary)
            if let reason = state.blockers.first {
                Button { details = true } label: { Label(reason, systemImage: "info.circle") }
                    .accessibilityIdentifier("compare-warning-" + metric.rawValue)
            } else if let a = values[0], let b = values[1] {
                let change = LabComparisonChange(channel: metric, a: a, b: b)
                Text(headline(change, metric)).font(.headline)
                    .accessibilityIdentifier("compare-difference-" + metric.rawValue)
                if metric == .vibration, let absolute = change.difference, let pct = change.percent, pct.rounded() != 0 {
                    Text("Change: " + absolute.formatted(.number.sign(strategy: .always(includingZero: false)).precision(.fractionLength(1))) + " mm/s²").font(.caption)
                }
            }
            if let note = state.channelNote, note != overviewNote(pair) {
                Button(note) { details = true }.font(.caption)
            }
            Text("A " + metric.levelText(values[0], fixedDecimal: true) + " → B " + metric.levelText(values[1], fixedDecimal: true) + " " + metric.unit)
                .font(.subheadline.monospacedDigit())
        }.padding(.vertical, 2)
    }

    private func headline(_ change: LabComparisonChange, _ metric: PlotChannel) -> String {
        guard let d = change.difference else { return "Sound ratio unavailable at zero signal" }
        let pct = change.percent?.rounded()
        let asPercent = (pct ?? 0) != 0
        let value = pct.flatMap { $0 == 0 ? nil : $0 } ?? ((d * 10).rounded() / 10)
        guard value != 0 else { return "No difference at this precision" }
        let unit = asPercent ? "%" : (metric == .sound ? " dB" : " mm/s²")
        return abs(value).formatted(.number.precision(.fractionLength(asPercent ? 0 : 1))) + unit + (value > 0 ? " higher in B" : " lower in B")
    }

    @ViewBuilder private func spectrum(_ pair: [LabMetrics]) -> some View {
        let state = assessment(channel,pair)
        let sound = channel == 0, x = sound ? pair[0].audio : pair[0].vibration, y = sound ? pair[1].audio : pair[1].vibration
        if !state.allowsAmplitude {
            ForEach(state.blockers, id: \.self) { Text($0) }.accessibilityIdentifier("compare-spectrum-warning")
        } else if !x.power.isEmpty && !y.power.isEmpty {
            Chart(plotSeries(x,y), id: \.id) { point in
                LineMark(x: .value("Frequency (Hz)",point.hz), y: .value("Level (dB)",point.db))
                    .foregroundStyle(by: .value("Recording",point.name))
                    .lineStyle(StrokeStyle(lineWidth: 1.4, dash: point.name == "A" ? [] : [4,2]))
            }
            .chartXAxisLabel("Hz").chartYAxisLabel(sound ? "dB re 1 FS" : "dB re 1 m/s²").frame(height: 190)
            .accessibilityLabel("Average spectra of A and B").accessibilityIdentifier("compare-spectrum")
            ForEach(Array(sessions.enumerated()), id: \.element.id) { i,s in
                Text((i == 0 ? "A · Reference · " : "B · Comparison · ") + s.title + " · " + s.created.formatted(date: .abbreviated, time: .standard)).font(.caption)
            }
        } else { Text("No complete spectrum in this selection.") }
        if let note = state.notes.first { Button(note) { details = true }.font(.footnote) }
    }
    private struct Bin { let id: String, name: String, hz: Double, db: Double }
    private func plotSeries(_ a: LabSpectrumMean, _ b: LabSpectrumMean) -> [Bin] {
        let high = min(Double(a.power.count-1)*a.step,Double(b.power.count-1)*b.step)
        var bins: [Bin] = []
        for (name,s) in [("A",a),("B",b)] {
            // Keep the strongest line per display column so narrow peaks survive decimation.
            let count = min(s.power.count,Int(high/s.step)+1), width = max(1,(count+383)/384)
            for i in stride(from: 1, to: count, by: width) {
                if let best = (i..<min(i+width,count)).compactMap({ k in s.db(k).map { (k,$0) } }).max(by: { $0.1 < $1.1 }) {
                    bins.append(Bin(id: "\(name)\(i)", name: name,hz: Double(best.0)*s.step, db: best.1))
                }
            }
        }
        return bins
    }
}

private struct LabIntervalEditor: View {
    let sessions: [LabSession]
    @State var draft: [ClosedRange<Int64>]
    let apply: ([ClosedRange<Int64>]) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var lab: LabStore
    @State private var exact: Int?
    @State private var start = ""
    @State private var end = ""
    private var full: [ClosedRange<Int64>] { sessions.map { 0...LabTime.us($0.timelineDuration) } }
    private func valid(_ range: ClosedRange<Int64>, _ i: Int) -> Bool {
        full[i].contains(range.lowerBound) && full[i].contains(range.upperBound) &&
            (range == full[i] || range.upperBound - range.lowerBound >= 250_000)
    }
    private func exactRange(_ i: Int) -> ClosedRange<Int64>? {
        guard let lo = LabTime.parse(start), let hi = LabTime.parse(end), hi >= lo, valid(lo...hi,i) else { return nil }
        return lo...hi
    }
    private var maxVibration: Double {
        sessions.compactMap { s in
            let summary = s.summary
            return summary?.extrema?[1].compactMap(\.high).max() ?? summary?.vibration.compactMap { $0 }.max()
        }.max() ?? 0
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach(sessions.indices, id: \.self) { i in
                    let s = sessions[i], role = i == 0 ? "A" : "B"
                    Section {
                        ComparisonRangePlot(session: s, role: role, raw: LabFiles.raw(lab.folder(s.id)),
                                            bounds: $draft[i], maxVibration: maxVibration)
                        Button("Exact times…") {
                            start = String(format: "%.6f", LabTime.seconds(draft[i].lowerBound))
                            end = String(format: "%.6f", LabTime.seconds(draft[i].upperBound))
                            exact = i
                        }.accessibilityIdentifier("compare-exact-\(i)").accessibilityLabel("Exact times for " + role)
                    } header: {
                        Text(role + " · " + s.title + " · " + s.created.formatted(date: .omitted,time: .standard))
                    }
                }
                Button("Use whole recordings") { draft = full }.accessibilityIdentifier("compare-whole")
            }
            .navigationTitle("Comparison range").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(draft) }.disabled(!draft.indices.allSatisfy { valid(draft[$0],$0) })
                }
            }
            .alert("Exact times", isPresented: Binding(get: { exact != nil },set: { if !$0 { exact = nil } })) {
                TextField("Start in seconds", text: $start).keyboardType(.numbersAndPunctuation)
                TextField("End in seconds", text: $end).keyboardType(.numbersAndPunctuation)
                if let i = exact {
                    Button("Set") { if let range = exactRange(i) { draft[i] = range } }.disabled(exactRange(i) == nil)
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Times are measured from the start of this recording.") }
        }
    }
}

private struct ComparisonRangePlot: View {
    let session: LabSession, role: String, raw: URL
    @Binding var bounds: ClosedRange<Int64>
    let maxVibration: Double
    @StateObject private var detail = LabCourseDetail()
    @State private var zoom: ClosedRange<Double>?
    private var full: ClosedRange<Int64> { 0...LabTime.us(session.timelineDuration) }
    private var domain: ClosedRange<Double> { zoom ?? 0...max(session.timelineDuration,0.000001) }
    private var request: LabCourseRequest {
        LabCourseRequest(raw: raw, revision: session.rawRevision,
                         interval: zoom ?? (session.timelineDuration <= SpectrumBuffer.seconds ? domain : nil))
    }
    private var selected: ClosedRange<Double> { LabTime.seconds(bounds.lowerBound)...LabTime.seconds(bounds.upperBound) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(comparisonRange(bounds)).font(.headline.monospacedDigit())
            Text("Duration " + replayTime(LabTime.seconds(bounds.upperBound - bounds.lowerBound))).font(.caption)
            if let summary = session.summary {
                let ch: PlotChannel = summary.vibrationRMS == nil && summary.soundRMS != nil ? .sound : .vibration
                Text(ch.rawValue + " · " + ch.unit).font(.caption).foregroundStyle(.secondary)
                LabCourse(summary: summary, channel: ch, domain: domain, position: selected.lowerBound,
                          selected: selected, local: detail.dots?[ch == .vibration ? 1 : 0],
                          yDomain: ch.plotRange(rawMaximum: maxVibration)) { at in
                    if session.timelineDuration > SpectrumBuffer.seconds { zoomAt(at) }
                }
                if zoom != nil, detail.dots == nil {
                    if let problem = detail.problem { Text(problem).font(.caption) } else { ProgressView("Reading time detail…") }
                }
                if let gaps = summary.gaps, gaps.contains(where: {
                    $0.channel == (ch == .sound ? 0 : 1) && LabTime.seconds($0.endUs) >= domain.lowerBound && LabTime.seconds($0.startUs) <= domain.upperBound
                }) { Label("Shaded bands mark gaps or uncertain continuity.", systemImage: "rectangle.dashed").font(.caption) }
                if session.timelineDuration > SpectrumBuffer.seconds {
                    Button(zoom == nil ? "Zoom at start" : "Show overview") {
                        if zoom != nil { zoom = nil } else { zoomAt(selected.lowerBound) }
                    }.font(.subheadline)
                }
            }
            if full.upperBound >= 250_000 {
                ComparisonHandles(role: role, bounds: $bounds, domain: LabTime.us(domain.lowerBound)...LabTime.us(domain.upperBound), full: full)
            } else { Text("This recording is shorter than one 250 ms window.").font(.caption) }
        }.task(id: request) { await detail.load(request) }
    }

    private func zoomAt(_ at: Double) {
        let span = SpectrumBuffer.seconds
        let lo = min(max(0,at-span/2),max(0,session.timelineDuration-span))
        zoom = lo...min(session.timelineDuration,lo+span)
    }
}

private struct ComparisonHandles: View {
    let role: String
    @Binding var bounds: ClosedRange<Int64>
    let domain, full: ClosedRange<Int64>
    private var span: Int64 { max(1, domain.upperBound-domain.lowerBound) }

    private func set(_ value: Int64, end: Bool) {
        if end { bounds = bounds.lowerBound...min(full.upperBound, max(bounds.lowerBound+250_000,value)) }
        else { bounds = max(full.lowerBound,min(bounds.upperBound-250_000,value))...bounds.upperBound }
    }

    @State private var anchor: Int64?

    private func x(_ value: Int64, width: CGFloat) -> CGFloat {
        44 + width * CGFloat(min(1,max(0,Double(value-domain.lowerBound)/Double(span))))
    }
    var body: some View {
        GeometryReader { g in
            let width = max(1,g.size.width-88)
            let left = x(bounds.lowerBound,width: width), right = x(bounds.upperBound,width: width)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(width: width,height: 4).offset(x: 44)
                Capsule().fill(Color.accentColor).frame(width: max(0,right-left),height: 4).offset(x: left)
                handle(end: false, width: width)
                handle(end: true, width: width)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(height: 44)
    }

    private func handle(end: Bool, width: CGFloat) -> some View {
        let value = end ? bounds.upperBound : bounds.lowerBound
        let center = x(value,width: width) + (end ? 22 : -22)
        let duration = replayTime(LabTime.seconds(bounds.upperBound-bounds.lowerBound))
        let seconds = LabTime.seconds(value).formatted(.number.precision(.fractionLength(1...6)))
        return Image(systemName: end ? "chevron.right" : "chevron.left")
            .font(.caption.bold()).foregroundStyle(Color.accentColor)
            .frame(width: 23,height: 28).background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor) }
            .frame(width: 44,height: 44).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { gesture in
                    let initial = anchor ?? min(domain.upperBound,max(domain.lowerBound,value))
                    anchor = initial
                    let shift = Int64((Double(gesture.translation.width/width)*Double(span)).rounded())
                    set(min(domain.upperBound,max(domain.lowerBound,initial + shift)),end: end)
                }.onEnded { _ in anchor = nil })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(role + (end ? " selection end" : " selection start"))
            .accessibilityValue(seconds + " s, duration " + duration)
            .accessibilityAdjustableAction { direction in
                set(value + (direction == .increment ? 100_000 : -100_000),end: end)
            }
            .position(x: center,y: 22)
    }
}
