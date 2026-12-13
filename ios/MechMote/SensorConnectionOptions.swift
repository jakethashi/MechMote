import SwiftUI
import CoreBluetooth

struct SensorConnectionOptions: View {
    @Binding var remember: Bool
    @Binding var automatic: Bool
    var rememberLabel = "Remember this MechMote"

    var body: some View {
        Toggle(rememberLabel, isOn: Binding(get: { remember }, set: { enabled in
            if !enabled { automatic = false }
            remember = enabled
        }))
        Toggle("Auto-connect", isOn: Binding(get: { remember && automatic }, set: { enabled in
            if enabled { remember = true }
            automatic = enabled
        }))
        .accessibilityIdentifier("sensor-auto-connect")
    }
}

struct SensorChoices: View {
    @ObservedObject var link: MonitorLink
    let automatic: Bool
    let target: UUID?
    let identifierPrefix: String
    let select: (MonitorLink.Candidate) -> Void

    private var automaticID: UUID? {
        guard automatic, link.connection == "Searching" else { return nil }
        if let target { return link.candidates.first { $0.id == target }?.id }
        return link.candidates.count == 1 ? link.candidates[0].id : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(link.candidates) { unit in
                Button {
                    select(unit)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(unit.peripheral.name ?? "MechMote").font(.headline)
                            Text("Signal \(unit.rssi) dBm · \(unit.id.uuidString.suffix(4))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier(identifierPrefix + unit.id.uuidString)
            }
            if link.candidates.count > 1 && automaticID == nil {
                Text("Several sensors are nearby. Choose yours.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task(id: automaticID) {
            guard let id = automaticID else { return }
            // Give other advertisements time to arrive before treating an unknown board as the only choice.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled, automaticID == id, let unit = link.candidates.first(where: { $0.id == id }) else { return }
            select(unit)
        }
    }
}
