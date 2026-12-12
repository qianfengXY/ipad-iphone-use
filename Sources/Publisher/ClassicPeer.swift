import Darwin
import Foundation
import IOBluetooth

func classicAddress(_ address: String?) -> String {
    (address ?? "").uppercased().replacingOccurrences(of: "-", with: ":")
}

func isClassicAddress(_ address: String) -> Bool {
    let bytes = classicAddress(address).split(separator: ":", omittingEmptySubsequences: false)
    return bytes.count == 6 && bytes.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
}

func pairedClassicPeer(name: String, address: String) -> IOBluetoothDevice? {
    let expected = classicAddress(address)
    guard isClassicAddress(expected) else { return nil }
    let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
    let matches = devices.filter { classicAddress($0.addressString) == expected }
    var candidates = matches
    if let byAddress = IOBluetoothDevice(addressString: expected),
       !candidates.contains(where: { $0 === byAddress }) { candidates.append(byAddress) }
    record("已配对列表地址匹配 \(matches.count) 项。已按完整地址核对系统设备对象。")
    var paired: [IOBluetoothDevice] = []
    for (index, device) in candidates.enumerated() {
        let bonded = device.isPaired(), connected = device.isConnected()
        let handle = connected ? String(format: "0x%04X", device.connectionHandle) : "无"
        let same = device.name == name && classicAddress(device.addressString) == expected
        record("目标候选 \(index + 1)：名称和地址匹配 \(same)，isPaired=\(bonded)，isConnected=\(connected)，ACL 句柄 \(handle)。")
        if same && bonded { paired.append(device) }
    }
    // The framework may return both cached and live objects for one bonded radio.
    return paired.first(where: { $0.isConnected() }) ?? paired.first
}
