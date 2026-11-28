import Foundation
import CoreBluetooth
import IOBluetooth

class DisplayLink: NSObject {
    enum State {
        case connecting(String)
        case ready(String)
        case disconnected(String)
    }

    var onState: ((State) -> Void)?
    var onSent: (() -> Void)?
    private var deadline: DispatchWorkItem?
    private(set) var ready = false

    func connect() {}
    func disconnect() {}
    func send(_ payload: [UInt8]) {}

    func report(_ state: State) {
        if case .ready = state { ready = true } else { ready = false }
        onState?(state)
    }

    func timeout(after seconds: Double, _ message: String) {
        cancelTimeout()
        let item = DispatchWorkItem { [weak self] in self?.fail(message) }
        deadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancelTimeout() {
        deadline?.cancel()
        deadline = nil
    }

    func fail(_ message: String) {
        disconnect()
        report(.disconnected(message))
    }

    func sent() {
        cancelTimeout()
        onSent?()
    }
}

final class ClassicLink: DisplayLink, IOBluetoothRFCOMMChannelDelegate {
    struct PairedDevice {
        let name: String
        let address: String
    }

    static func pairedDevices() -> [PairedDevice] {
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).compactMap { device in
            guard let name = device.name, name.localizedCaseInsensitiveContains("timebox"),
                  let address = device.addressString else { return nil }
            return PairedDevice(name: name, address: address)
        }.sorted { $0.name < $1.name }
    }

    private let address: String
    private let service = IOBluetoothSDPUUID(uuid16: 0x1101)!
    private var device: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var packet = Data()
    private var offset = 0
    private var buffer: NSData?

    init(address: String) {
        self.address = address
        super.init()
    }

    override func connect() {
        guard let device = IOBluetoothDevice(addressString: address), device.isPaired() else {
            return fail("Pair the Timebox in Bluetooth settings first.")
        }
        self.device = device
        report(.connecting("Opening the Timebox serial connection…"))
        timeout(after: 18, "The Timebox didn’t open the serial connection. Power-cycle it or try Bluetooth LE.")
        if let id = channelID(for: device) {
            open(device, channelID: id)
        } else {
            let result = device.performSDPQuery(self, uuids: [service])
            if result != kIOReturnSuccess { fail("Couldn’t look up the Timebox serial service.") }
        }
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        guard self.device === device, channel == nil else { return }
        guard status == kIOReturnSuccess, let id = channelID(for: device) else {
            return fail("The paired Timebox didn’t advertise a serial port. Try Bluetooth LE.")
        }
        open(device, channelID: id)
    }

    private func channelID(for device: IOBluetoothDevice) -> BluetoothRFCOMMChannelID? {
        var id: BluetoothRFCOMMChannelID = 0
        guard let record = device.getServiceRecord(for: service),
              record.getRFCOMMChannelID(&id) == kIOReturnSuccess, id != 0 else { return nil }
        return id
    }

    private func open(_ device: IOBluetoothDevice, channelID: BluetoothRFCOMMChannelID) {
        let result = device.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: self)
        if result != kIOReturnSuccess {
            fail("Couldn’t open the Timebox serial port (\(result)). Try Bluetooth LE.")
        }
    }

    override func disconnect() {
        cancelTimeout()
        let previous = channel
        device = nil
        channel = nil
        _ = previous?.setDelegate(nil)
        _ = previous?.close()
        buffer = nil
        packet.removeAll()
    }

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard let channel, channel === self.channel else { return }
        guard status == kIOReturnSuccess else {
            return fail("The Timebox serial connection failed (\(status)). Try Bluetooth LE.")
        }
        cancelTimeout()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak channel] in
            guard let self, let channel, channel === self.channel else { return }
            self.report(.ready(self.device?.name ?? "Timebox"))
        }
    }

    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        guard let channel, channel === self.channel else { return }
        fail("The Timebox Bluetooth connection closed.")
    }

    override func send(_ payload: [UInt8]) {
        guard ready, buffer == nil, packet.isEmpty else { return }
        packet = TimeboxProtocol.classic(payload)
        offset = 0
        timeout(after: 5, "The Timebox serial write timed out.")
        writeNext()
    }

    private func writeNext() {
        guard let channel else { return fail("The Timebox Bluetooth connection closed.") }
        guard offset < packet.count else {
            packet.removeAll()
            sent()
            return
        }
        let mtu = Int(channel.getMTU())
        guard mtu > 0 else { return fail("The Timebox reported an invalid serial packet size.") }
        let end = min(offset + mtu, packet.count)
        let chunk = packet.subdata(in: offset..<end) as NSData
        offset = end
        buffer = chunk
        let result = channel.writeAsync(UnsafeMutableRawPointer(mutating: chunk.bytes),
                                        length: UInt16(chunk.length), refcon: nil)
        if result != kIOReturnSuccess { fail("Couldn’t write to the Timebox (\(result)).") }
    }

    func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!,
                                    refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        guard let channel, channel === self.channel, buffer != nil else { return }
        buffer = nil
        guard status == kIOReturnSuccess else { return fail("The Timebox write failed (\(status)).") }
        writeNext()
    }
}

final class LowEnergyLink: DisplayLink, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let service = CBUUID(string: "49535343-FE7D-4AE5-8FA9-9FAFD205E455")
    private let writeID = CBUUID(string: "49535343-8841-43F4-A8D4-ECBE34729BB3")
    private let notifyID = CBUUID(string: "49535343-1E4D-4BD9-BA61-23C647249616")
    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?
    private var sequence: UInt8 = 0
    private var chunks: [Data] = []
    private var withResponse = false
    private var awaitingResponse = false
    private var writeGeneration = UUID()
    private var pendingWrite = false

    override func connect() {
        if CBCentralManager.authorization == .notDetermined {
            report(.connecting("Allow Bluetooth access when macOS asks."))
        } else {
            report(.connecting("Starting Bluetooth LE…"))
        }
        timeout(after: 75, "Bluetooth access is still pending. Allow Timebox Desk in Privacy & Security → Bluetooth.")
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    override func disconnect() {
        cancelTimeout()
        central?.stopScan()
        if let device {
            device.delegate = nil
            central?.cancelPeripheralConnection(device)
        }
        central?.delegate = nil
        central = nil
        device = nil
        writer = nil
        chunks.removeAll()
        pendingWrite = false
        awaitingResponse = false
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn:
            report(.connecting("Looking for a nearby Timebox…"))
            timeout(after: 22, "No Timebox connected over Bluetooth LE. Check power and range, or pair the audio device in Bluetooth settings.")
            if let connected = central.retrieveConnectedPeripherals(withServices: [service]).first(where: {
                $0.name?.localizedCaseInsensitiveContains("timebox") == true
            }) {
                attach(connected, using: central)
            } else {
                central.scanForPeripherals(withServices: nil)
            }
        case .poweredOff: fail("Turn on Bluetooth in System Settings.")
        case .unauthorized: fail("Allow Timebox Desk in System Settings → Privacy & Security → Bluetooth.")
        case .unsupported: fail("Bluetooth LE is unavailable on this Mac.")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central, device == nil else { return }
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard [advertisedName, peripheral.name].contains(where: {
            $0?.localizedCaseInsensitiveContains("timebox") == true
        }) else { return }
        attach(peripheral, using: central)
    }

    private func attach(_ peripheral: CBPeripheral, using central: CBCentralManager) {
        central.stopScan()
        device = peripheral
        peripheral.delegate = self
        report(.connecting("Connecting to \(peripheral.name ?? "Timebox")…"))
        if peripheral.state == .connected { peripheral.discoverServices([service]) }
        else { central.connect(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === device else { return }
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === device else { return }
        fail(error?.localizedDescription ?? "The Timebox Bluetooth LE connection failed.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === device else { return }
        fail(error?.localizedDescription ?? "The Timebox Bluetooth LE connection closed.")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        guard let uart = peripheral.services?.first(where: { $0.uuid == service }) else {
            return fail("This Timebox didn’t expose the expected display service over Bluetooth LE.")
        }
        peripheral.discoverCharacteristics([writeID, notifyID], for: uart)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === device else { return }
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == writeID }),
              characteristic.properties.contains(.writeWithoutResponse) || characteristic.properties.contains(.write) else {
            return fail("This Timebox’s Bluetooth LE display endpoint is unavailable.")
        }
        writer = characteristic
        withResponse = !characteristic.properties.contains(.writeWithoutResponse)
        if let notify = service.characteristics?.first(where: { $0.uuid == notifyID }),
           notify.properties.contains(.notify) || notify.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: notify)
        }
        cancelTimeout()
        report(.ready(peripheral.name ?? "Timebox"))
    }

    override func send(_ payload: [UInt8]) {
        guard ready, let device, !pendingWrite else { return }
        sequence &+= 1
        let packet = TimeboxProtocol.ble(payload, sequence: sequence)
        let limit = device.maximumWriteValueLength(for: withResponse ? .withResponse : .withoutResponse)
        guard limit > 0 else { return fail("The Timebox reported an invalid Bluetooth LE packet size.") }
        chunks = stride(from: 0, to: packet.count, by: limit).map { offset in
            packet.subdata(in: offset..<min(offset + limit, packet.count))
        }
        writeGeneration = UUID()
        pendingWrite = true
        timeout(after: 5, "The Timebox Bluetooth LE write timed out.")
        writeNext()
    }

    private func writeNext() {
        guard pendingWrite, let device, let writer, !awaitingResponse else { return }
        while !chunks.isEmpty {
            if withResponse {
                awaitingResponse = true
                device.writeValue(chunks.removeFirst(), for: writer, type: .withResponse)
                return
            }
            guard device.canSendWriteWithoutResponse else {
                let generation = writeGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    guard let self, self.writeGeneration == generation else { return }
                    self.writeNext()
                }
                return
            }
            device.writeValue(chunks.removeFirst(), for: writer, type: .withoutResponse)
        }
        pendingWrite = false
        sent()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic === writer, awaitingResponse else { return }
        awaitingResponse = false
        if let error { return fail(error.localizedDescription) }
        writeNext()
    }
}
