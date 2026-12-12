import AVFoundation
import Foundation
func migrateConnectedLegacy(directory: URL, registry: DeviceRegistry) throws {
    try registry.migrate(directory:directory)
    if try registry.legacyMigrationRecorded(for:"ipad") { return }
    // The D profile already binds the address to this exact USB hash; prefer it to a name match.
    let tablets = try WiredDevice.connected().filter { $0.name.lowercased().hasPrefix("ipad") && normalizedID($0.serial).count >= 12 }
    try registry.migrate(directory:directory,candidateIPadUSB:tablets.map { wiredUSBIdentity($0.serial) })
    if tablets.count == 1, try !registry.legacyMigrationRecorded(for:"ipad"), let name = wiredBluetoothName(tablets[0]) {
        try registry.migrate(directory:directory,verifiedIPad:(name,wiredUSBIdentity(tablets[0].serial)))
    }
}

@discardableResult
func registerPairedDevice(registry: DeviceRegistry, family: String, bluetoothName: String,
                          displayName: String? = nil, usbID: String? = nil,
                          paired: [(name: String, address: String)], bluetoothAddress: String? = nil,
                          bootstrapDirectory: URL? = nil) throws -> RegisteredDevice {
    guard ["ipad","iphone"].contains(family) else { throw ServiceError("invalid_device","设备类型须为 ipad 或 iphone。") }
    let name = bluetoothName.trimmingCharacters(in:.whitespacesAndNewlines)
    // The Bluetooth-authorized input helper supplies this read-only snapshot of system bonds.
    let (peerName,address) = try DeviceRegistry.verifiedPeer(named:name,paired:paired,address:bluetoothAddress)
    let attached = try WiredDevice.connected().filter { $0.name.lowercased().hasPrefix(family) }
    guard !attached.isEmpty, attached.allSatisfy({ normalizedID($0.serial).count >= 12 }) else {
        throw ServiceError("usb_identity","请用数据线接入并信任目标设备，待系统识别后再登记。")
    }
    // The system reports a physical USB port for each local ImageCapture device. Its identity
    // stays tied to that port even when the order of the AVFoundation screens changes.
    let named = attached.map { ($0,wiredBluetoothName($0)) }
    var matches = named.filter { $0.1?.caseInsensitiveCompare(peerName) == .orderedSame }.map(\.0)
    if attached.count == 1 && matches.isEmpty && named[0].1 == nil {
        let candidate = attached[0], hash = wiredUSBIdentity(candidate.serial)
        let source = try findWiredScreen(family:family,expectedUSB:hash) { _, _ in }
        if source.localizedName.caseInsensitiveCompare(peerName) == .orderedSame { matches = [candidate] }
    } else if named.contains(where:{ $0.1 == nil }) {
        throw ServiceError("usb_identity","同类型设备的 USB 名称尚未全部可核对；可暂时只连接要添加的那一台。")
    }
    guard matches.count == 1, let usb = matches.first else {
        throw ServiceError("usb_identity","接线设备的本机名称与蓝牙配对无法唯一对应。")
    }
    let hash = wiredUSBIdentity(usb.serial)
    guard usbID == nil || usbID == hash else { throw ServiceError("usb_identity","接线设备与所选 USB 身份不一致。") }
    let confirmed = try selectedUSBDevice(in:WiredDevice.connected(),family:family,expected:hash)
    guard usb.registryID != 0, confirmed.registryID == usb.registryID else {
        throw ServiceError("device_identity_changed","登记期间 USB 设备发生变化，已停止。")
    }
    return try registry.register(family:family,bluetoothName:peerName,address:address,usbID:hash,name:displayName,bootstrapDirectory:bootstrapDirectory)
}
