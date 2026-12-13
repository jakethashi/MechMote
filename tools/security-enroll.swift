import Foundation
import AppKit

// Personalize an internal test image on the local Mac. The two secure fields
// never pass through argv, environment, stdout or a temporary PIN file.
@main
struct EnrollDevelopmentSensor {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let dialog=NSAlert()
        dialog.messageText="Set the PIN for your cable-connected MechMote"
        dialog.informativeText="Enter the same six digits twice. This development installation enrolls an unclaimed sensor and keeps its measurement history."
        let first=NSSecureTextField(), repeatPIN=NSSecureTextField()
        first.placeholderString="Six-digit PIN"; repeatPIN.placeholderString="Repeat PIN"
        let stack=NSStackView(views:[first,repeatPIN])
        stack.orientation = .vertical; stack.alignment = .leading
        stack.frame=NSRect(x:0,y:0,width:300,height:60)
        first.widthAnchor.constraint(equalToConstant:290).isActive=true
        repeatPIN.widthAnchor.constraint(equalTo:first.widthAnchor).isActive=true
        dialog.accessoryView=stack;dialog.addButton(withTitle:"Install");dialog.addButton(withTitle:"Cancel")
        dialog.window.initialFirstResponder=first
        guard dialog.runModal() == .alertFirstButtonReturn else {exit(2)}
        let pin=first.stringValue
        guard SensorPIN.valid(pin),pin == repeatPIN.stringValue else {throw SensorSecurityError.pin}
        first.stringValue="";repeatPIN.stringValue=""
        let image=try FirmwareInstall.personalized(Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1])),
            mode:.first,pin:pin,receipt:SensorSecuritySession.random(16))
        try image.write(to:URL(fileURLWithPath:CommandLine.arguments[2]),options:.withoutOverwriting)
    }
}
