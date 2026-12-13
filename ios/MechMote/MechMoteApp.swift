import SwiftUI

@main
struct MechMoteApp: App {
    var body: some Scene { WindowGroup { AppSessionHost() } }
}

private struct AppSessionHost: View {
    @State private var session = UUID()
    var body: some View {
        AppSession(didReset: { session = UUID() })
            .id(session)
    }
}

private struct AppSession: View {
    let didReset: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var sensorPIN = ""
    @StateObject private var link = MonitorLink()
    @AppStorage("keepAnalyzerAwake") private var keepAnalyzerAwake = true
    private var preventAutoLock: Bool {
        scenePhase == .active && (MonitorLink.bench || (keepAnalyzerAwake && link.liveRequested && link.liveSupported && link.ready))
    }
    var body: some View {
        MechMoteRoot(link: link)
            .environmentObject(link.lab)
            .alert("Enter sensor PIN", isPresented: $link.asksForPIN) {
                SecureField("Six digits", text: $sensorPIN).keyboardType(.numberPad)
                Button("Connect") { let code = sensorPIN; sensorPIN = ""; link.answerPIN(code) }
                    .disabled(!SensorPIN.valid(sensorPIN))
                Button("Cancel", role: .cancel) { sensorPIN = ""; link.cancelAttempt() }
            } message: { Text("Use the six-digit PIN chosen when this sensor was installed.") }
            .modifier(LabAwake(lab: link.lab, foreground: scenePhase == .active, monitor: preventAutoLock, enabled: keepAnalyzerAwake))
            .environment(\.resetMechMote, {
                try link.resetLocalApplication()
                didReset()
            })
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase != .inactive { link.setAnalyzerForeground(phase == .active) }
            }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

private struct LabAwake: ViewModifier {
    @ObservedObject var lab: LabStore
    let foreground, monitor, enabled: Bool
    func body(content: Content) -> some View {
        content.onChange(of: foreground && (monitor || (enabled && lab.active != nil)), initial: true) { _, value in
            UIApplication.shared.isIdleTimerDisabled = value
        }
    }
}

private struct ResetActionKey: EnvironmentKey {
    static let defaultValue: () throws -> Void = {}
}
extension EnvironmentValues {
    var resetMechMote: () throws -> Void {
        get { self[ResetActionKey.self] }
        set { self[ResetActionKey.self] = newValue }
    }
}

struct ResetAppConfirmation: ViewModifier {
    @Binding var presented: Bool
    @Environment(\.resetMechMote) private var reset
    @State private var error: String?
    func body(content: Content) -> some View {
        content.alert("Reset MechMote on this iPhone?", isPresented: $presented) {
            Button("Reset app and forget devices", role: .destructive) {
                do { try reset() } catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This erases remembered sensors and their saved PINs, settings, Lab machines, recordings and history from this iPhone. Setup will open. To reconnect wirelessly, use the PIN already set on your sensor.")
        }
        .alert("Reset could not finish", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("Try again") { presented = true }
        } message: { Text(error ?? "") }
    }
}
