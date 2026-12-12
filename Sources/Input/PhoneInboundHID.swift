import Foundation
import IOBluetooth

// The SDP publisher owns incoming channels. Holding the phone connection does not select it for input.
final class PhoneInboundHID {
    private let bindings: HostBindings
    private let registry: DeviceRegistry
    private(set) var transportKey = "iphone"
    private(set) var family = "iphone"
    private var pinned: HostBinding?
    private var link: ClassicHID?
    private var claimed = false
    private var closing = false

    init(directory: URL, registry: DeviceRegistry = DeviceRegistry()) throws {
        self.registry = registry
        let original = try Data(contentsOf: directory.appendingPathComponent("peer.json"))
        bindings = try HostBindings(directory: directory, original: original)
    }

    var primaryFamily: String { bindings.ipad.family ?? "ipad" }

    private func registered(_ host: String) throws -> (HostBinding, String) {
        try bindings.checkOriginal()
        if host == "iphone" {
            guard try registry.permitsLegacyTransport(host) else { throw ServiceError("device_unregistered","原手机登记已移除。") }
            let phone = try HostBinding.read(bindings.phoneFile)
            guard phone.usbID != nil, phone.address != bindings.ipad.address else {
                throw ServiceError("usb_identity","旧手机绑定缺少独立身份。")
            }
            return (phone, "iphone")
        }
        guard let entry = try registry.list().first(where:{ $0.id == host && $0.transportKey == host }),
              entry.address != bindings.ipad.address else { throw ServiceError("device_unregistered","未找到入站目标的精确登记。") }
        return (try HostBinding(name:entry.bluetoothName,address:entry.address,usbID:entry.usbID), entry.family)
    }

    func target(_ host: String, usbID: String, padParked: Bool) throws -> Object {
        guard padParked else { throw ServiceError("host_busy","原 iPad 仍在使用发布端。") }
        let (binding, _) = try registered(host)
        guard binding.usbID == usbID, let device = IOBluetoothDevice(addressString:binding.address),
              device.isPaired(), device.name == binding.name else {
            throw ServiceError("bond_missing","入站目标的 USB 登记或系统配对未通过核对。")
        }
        if transportKey != host {
            guard !claimed, !closing else { throw ServiceError("host_busy","上一个入站目标仍在使用。") }
            shutdown()
            pinned = nil
            transportKey = host
        }
        return status
    }

    private func refresh() {
        guard let (phone, family) = try? registered(transportKey), pinned == nil || pinned == phone,
              let device = IOBluetoothDevice(addressString:phone.address), device.isPaired(), device.name == phone.name else {
            shutdown()
            return
        }
        self.family = family
        if link == nil {
            let receiver = ClassicHID(peerName:phone.name, address:phone.address, hostLabel:family == "iphone" ? "iPhone" : "iPad")
            if receiver.observeIncoming(from:device) {
                pinned = phone
                link = receiver
            }
        }
        if closing, let link, !link.hasChannels {
            _ = try? link.hostControl("host_resume")
            closing = false
            claimed = false
        }
    }

    func accept(_ channel: IOBluetoothL2CAPChannel) {
        refresh()
        guard !closing, let link, let phone = pinned, let device = channel.device,
              device.isPaired(), device.name == phone.name, classicAddress(device.addressString) == phone.address else { return }
        link.acceptIncoming(channel)
    }

    var status: Object {
        refresh()
        var result = link?.inputStatus ?? ["connected":false, "control":false, "interrupt":false]
        let ready = result["connected"] as? Bool == true
        result["registered"] = link != nil
        result["transportKey"] = transportKey
        result["message"] = ready ? "已登记设备的两条入站通道已就绪。" : "正在等待所选设备的入站通道。"
        result["available"] = ready
        result["claimed"] = claimed
        result["connected"] = claimed && ready
        result["detached"] = !claimed
        result["backend"] = "classic_hid_incoming"
        return result
    }

    func control(_ op: String, usbID: String?, padParked: Bool) throws -> Object {
        refresh()
        switch op {
        case "phone_claim":
            guard padParked else { throw ServiceError("host_busy", "iPad 发布端尚未释放。") }
            if let link, !closing, let usbID, usbID == pinned?.usbID, link.readyInputChannel() != nil {
                claimed = true
            }
        case "phone_quiet":
            if claimed { _ = try link?.hostControl("host_quiet") }
        case "phone_close":
            if claimed {
                _ = try link?.hostControl("host_close")
                closing = true
            }
        case "phone_verify":
            let active = try output(usbID: usbID, padParked: padParked)
            _ = try active.hostControl("host_verify")
        default: throw ServiceError("unknown_op", "未知的 iPhone 入站操作。")
        }
        return status
    }

    func output(usbID: String?, padParked: Bool) throws -> ClassicHID {
        refresh()
        guard claimed, !closing, padParked, let usbID, usbID == pinned?.usbID, let link,
              link.readyInputChannel() != nil else {
            throw ServiceError("input_unavailable", "已登记设备的入站通道尚未选中或不可写。")
        }
        return link
    }

    func shutdown() { link?.shutdownService(); link = nil; claimed = false; closing = false }
}
