import Foundation
import IOBluetooth

private extension HostBinding {
    func matches(_ device: IOBluetoothDevice?) -> Bool {
        guard let device, let address = device.addressString, let name = device.name else { return false }
        return (try? HostBinding(name: name, address: address, usbID: usbID, family: family)) == self && device.isPaired()
    }
}

// Pairing is handled by macOS. Recheck both the saved binding and system bond before use.
final class PhonePairing {
    private let bindings: HostBindings

    init(directory: URL, initialBinding: Data) throws {
        bindings = try HostBindings(directory: directory, original: initialBinding)
    }

    // LocalServer checks the same-user peer. Never log or return addresses through the public tool API.
    static func pairedInventory() -> Object {
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        let peers: [Object] = paired.compactMap { device in
            guard device.isPaired(), let name = device.name, let address = device.addressString,
                  let binding = try? HostBinding(name:name,address:address) else { return nil }
            return ["name":binding.name,"address":binding.address]
        }
        return ["peers":peers]
    }

    var primaryFamily: String { bindings.ipad.family ?? "ipad" }

    func checkIPad() throws {
        try bindings.checkOriginal()
        guard bindings.ipad.matches(IOBluetoothDevice(addressString: bindings.ipad.address)) else {
            throw ServiceError("ipad_bond", "原 iPad 系统配对或设备登记不一致。")
        }
    }

    func phone() throws -> HostBinding {
        try checkIPad()
        guard let binding = try? HostBinding.read(bindings.phoneFile), binding.address != bindings.ipad.address, binding.usbID != nil,
              binding.matches(IOBluetoothDevice(addressString: binding.address)) else {
            throw ServiceError("iphone_unpaired", "未核实独立的 iPhone 配对。请从菜单栏选择「添加设备」。")
        }
        return binding
    }

    func confirmed(name: String, address: String, usbID: String) throws -> HostBinding {
        try checkIPad()
        let record = try HostBinding(name:name,address:address,usbID:usbID)
        guard record.address != bindings.ipad.address, record.matches(IOBluetoothDevice(addressString:record.address)) else {
            throw ServiceError("bond_missing","所选登记与系统已配对设备不一致。")
        }
        return record
    }
}
