import SwiftUI

struct BoardGuide: View {
    enum Mode: String { case power, cable, reset }
    let mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showCredit = false
    @State private var demonstratePresses = false

    // Viewports and component centers are in the original 1400 × 1050 photograph's pixels.
    private var viewport: CGRect {
        mode == .reset ? CGRect(x: 200, y: 110, width: 620, height: 376)
                       : CGRect(x: 0, y: 78, width: 1440, height: 875)
    }
    private var description: String {
        switch mode {
        case .power: "Front of the XIAO nRF52840 Sense with the USB-C port at the top. RESET is on its left and the user LED is on its right."
        case .cable: "Front of the XIAO nRF52840 Sense. Plug the USB-C data cable into the silver port at the top edge."
        case .reset: "Close-up of the small silver switch marked RST, immediately left of the USB-C port. Press the center twice quickly."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if mode == .reset && !reduceMotion {
                    KeyframeAnimator(initialValue: 0.0, trigger: demonstratePresses) { pulse in
                        photograph(pulse: pulse)
                    } keyframes: { _ in
                        LinearKeyframe(0, duration: 0.35)
                        CubicKeyframe(1, duration: 0.18)
                        CubicKeyframe(0, duration: 0.15)
                        LinearKeyframe(0, duration: 0.16)
                        CubicKeyframe(1, duration: 0.18)
                        CubicKeyframe(0, duration: 0.18)
                    }.onAppear { demonstratePresses.toggle() }
                } else { photograph(pulse: 0) }
            }
            .aspectRatio(viewport.width / viewport.height, contentMode: .fit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(description)
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("setup-photo-" + mode.rawValue)

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(mode == .reset ? "Marked RST on the board" : "XIAO nRF52840 Sense")
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 0)
                Button { showCredit = true } label: {
                    HStack(spacing: 4) { Text("Seeed Studio"); Image(systemName: "info.circle") }
                        .font(.caption).frame(minHeight: 44)
                }.accessibilityLabel("Photo credit")
            }.padding(.horizontal, 12)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.secondary.opacity(0.18)).allowsHitTesting(false) }
        .sheet(isPresented: $showCredit) {
            NavigationStack {
                List {
                    Section {
                        Text("XIAO nRF52840 Sense · Seeed Studio")
                        Text("MechMote crops the original photograph and adds labels and a highlight. These annotated views are shared under CC BY-SA 4.0.")
                            .font(.subheadline)
                        Link("Original photograph", destination: URL(string: "https://files.seeedstudio.com/wiki/XIAO-BLE/102010469_Front-14.jpg")!)
                            .accessibilityIdentifier("board-photo-source")
                        Link("CC BY-SA 4.0 license", destination: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!)
                            .accessibilityIdentifier("board-photo-license")
                    }
                }
                .navigationTitle("Photo credit").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showCredit = false } } }
            }.presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        }
    }

    private func photograph(pulse: Double) -> some View {
        Canvas { context, size in
            let scale = size.width / viewport.width
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: (x - viewport.minX) * scale, y: (y - viewport.minY) * scale)
            }
            let ink = Color(red: 0.02, green: 0.31, blue: 0.33)
            let origin = point(0, 0)
            context.draw(Image("XIAOSenseFront"), in: CGRect(origin: origin, size: CGSize(width: 1400 * scale, height: 1050 * scale)))

            func callout(_ label: String, from start: CGPoint, elbow: CGPoint, to end: CGPoint, leading: Bool, dot: Bool = true) {
                var line = Path()
                line.move(to: start); line.addLine(to: elbow); line.addLine(to: end)
                context.stroke(line, with: .color(.white), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                context.stroke(line, with: .color(ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                if dot {
                    let marker = Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6))
                    context.fill(marker, with: .color(ink)); context.stroke(marker, with: .color(.white), lineWidth: 1)
                }
                let text = Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(ink)
                context.draw(text, at: CGPoint(x: start.x + (leading ? 5 : -5), y: start.y), anchor: leading ? .leading : .trailing)
            }
            if mode == .reset {
                let center = point(520, 285)
                let radius = 52 * scale
                callout("RESET", from: point(342, 285), elbow: point(392, 285),
                        to: CGPoint(x: center.x - radius, y: center.y), leading: false, dot: false)
                let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                context.stroke(circle, with: .color(.white), lineWidth: 5)
                context.stroke(circle, with: .color(ink), lineWidth: 2.5)
                if pulse > 0 {
                    let r = radius + 10 * pulse
                    let halo = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
                    context.stroke(halo, with: .color(ink.opacity(pulse * 0.75)), lineWidth: 2)
                }
            } else {
                callout("USB-C", from: point(1050, 154), elbow: point(910, 154), to: point(805, 194), leading: true)
                if mode == .power {
                    callout("RESET", from: point(337, 268), elbow: point(415, 268), to: point(520, 285), leading: false)
                    callout("User LED", from: point(1050, 415), elbow: point(1000, 415), to: point(881, 311), leading: true)
                }
            }
        }.background(Color.white).clipped()
    }
}
