import Foundation
import CoreBluetooth
import Darwin

// An independent central for the physical two-client test. A scan only observes
// MechMote advertisements. A connection requires one explicit UUID and PIN.
private let service = CBUUID(string:"bac40000-0472-4c12-8665-35709c0ed001")
private func channel(_ n: Int) -> CBUUID {
    CBUUID(string:String(format:"bac400%02x-0472-4c12-8665-35709c0ed001",n))
}

@main
final class BenchCentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var peer: CBPeripheral?
    private var input: CBCharacteristic?
    private var meta: CBCharacteristic?
    private let exchange = SensorSecuritySession()
    private var pin = ""
    private var target: UUID?
    private var phase = 0
    private var firstCounter: UInt32?
    private var boot: UInt32?
    private var found = Set<UUID>()

    static func main() {
        let client = BenchCentral()
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--scan"] { }
        else if args.count == 2, args[0] == "--device", let target = UUID(uuidString: args[1]),
                isatty(STDIN_FILENO) != 0, let typed = getpass("Sensor PIN (hidden): ") {
            client.pin = String(cString: typed)
            _ = memset_s(typed,strlen(typed),0,strlen(typed))
            guard SensorPIN.valid(client.pin) else { exit(2) }
            client.target = target
        } else {
            fputs("Use --scan or --device UUID at an interactive terminal.\n",stderr); exit(2)
        }
        client.central = CBCentralManager(delegate:client,queue:.main)
        DispatchQueue.main.asyncAfter(deadline:.now()+(client.target == nil ? 8 : 35)) {
            if client.target == nil, client.central.state == .poweredOn {
                print("Scan complete: \(client.found.count) MechMote advertisements"); exit(0)
            }
            client.fail("Timed out before receiving two authenticated counters")
        }
        withExtendedLifetime(client){ RunLoop.main.run() }
    }
    func fail(_ message: String) -> Never {
        central.stopScan()
        if let peer { central.cancelPeripheralConnection(peer) }
        fputs(message+"\n",stderr);exit(1)
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: central.scanForPeripherals(withServices:[service])
        case .unknown, .resetting: break
        default: fail("Bluetooth unavailable (state \(central.state.rawValue))")
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String:Any], rssi RSSI:NSNumber) {
        if found.insert(p.identifier).inserted { print("MechMote \(p.identifier.uuidString) · RSSI \(RSSI)") }
        guard target == p.identifier, peer == nil else { return }
        central.stopScan(); peer = p; p.delegate = self; central.connect(p)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { fail("Transport unavailable") }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { fail("Transport disconnected") }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([service]) }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let s = p.services?.first(where:{$0.uuid == service}) else {fail("Missing service")}
        p.discoverCharacteristics([32,33,34].map(channel), for:s)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService,error:Error?) {
        guard error == nil, let chars=s.characteristics, let output=chars.first(where:{$0.uuid==channel(33)}),
              let request=chars.first(where:{$0.uuid==channel(32)}), let info=chars.first(where:{$0.uuid==channel(34)}) else {
            fail("Secure firmware required")
        }
        input=request;meta=info;p.setNotifyValue(true,for:output)
    }
    func peripheral(_ p:CBPeripheral,didUpdateNotificationStateFor ch:CBCharacteristic,error:Error?) {
        guard error==nil, ch.isNotifying, let meta else {fail("Notification subscription failed")}
        p.readValue(for:meta)
    }
    func peripheral(_ p:CBPeripheral,didWriteValueFor ch:CBCharacteristic,error:Error?) {
        if error != nil { fail("Write rejected") }
    }
    func peripheral(_ p:CBPeripheral,didUpdateValueFor ch:CBCharacteristic,error:Error?) {
        guard error==nil,let data=ch.value,let input else {fail("GATT read failed")}
        let bytes=[UInt8](data)
        do {
            if ch.uuid==channel(34), phase==0 {
                guard bytes.count==18, bytes[0]==1, bytes[1]==1 else {fail("Sensor locked or in cooldown")}
                phase=1
                let request=try exchange.start(pin:pin,salt:Array(bytes.dropFirst(2)));pin=""
                p.writeValue(request,for:input,type:.withResponse)
            } else if ch.uuid==channel(33), phase==1, bytes.first==2 {
                phase=2
                p.writeValue(try exchange.finish(Array(bytes.dropFirst())),for:input,type:.withResponse)
            } else if ch.uuid==channel(33), phase==2, bytes.first==4 {
                let body=try exchange.open(Array(bytes.dropFirst()))
                let reading=try SecureCounterReading(body)
                let counter=reading.count, currentBoot=reading.boot
                if let firstCounter {
                    guard boot==currentBoot,counter>firstCounter else {fail("Counter did not advance in the same boot")}
                    print("PASS Two authenticated counters; same boot");central.cancelPeripheralConnection(p);exit(0)
                }
                boot=currentBoot;firstCounter=counter
            } else {fail("Unexpected protocol message")}
        } catch {fail(error.localizedDescription)}
    }
}
