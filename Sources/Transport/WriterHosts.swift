import Foundation

// Accessed only on the main queue. Socket handlers serialize full actions before reaching this object.
final class WriterHosts {
    let ipad: IPadDirectTransport
    let pairing: PhonePairing
    let listener: HIDClient
    private let registry = DeviceRegistry()
    private(set) var incomingOwner: String?
    private var peers: [String:IPadDirectTransport] = [:]
    private var bindings: [String:HostBinding] = [:]
    private var lastAbsolute: [String: [UInt8]] = [:]
    private(set) var selected = "ipad"
    private(set) var quiet = false

    init(ipad: IPadDirectTransport, directory: URL) throws {
        self.ipad = ipad
        listener = HIDClient(directory: directory)
        let info = ipad.writerStatus() as? Object
        guard let token = info?["binding"] as? String, let original = Data(base64Encoded: token) else {
            throw ServiceError("ipad_bond", "缺少启动时的 iPad 绑定。")
        }
        pairing = try PhonePairing(directory: directory, initialBinding: original)
        if try !registry.permitsLegacyTransport("ipad") {
            selected = "none"
            quiet = true
            guard ipad.parkHostChannels() else { throw ServiceError("host_busy","无法停放已移除的原 iPad。") }
        }
        if let inbound = listener.primaryStatus()["iphoneInbound"] as? Object,
           inbound["claimed"] as? Bool == true {
            let host = inbound["transportKey"] as? String ?? "iphone"
            try prepare(host)
            selected = host
            incomingOwner = host
            quiet = inbound["hostHeld"] as? Bool == true
        }
    }

    // Only the registry's immutable wire key may identify an additional peer. A
    // display name or a mutable family default must never resolve a worker RPC.
    private func record(_ host: String) throws -> RegisteredDevice {
        guard let entry = try registry.list().first(where:{ $0.id == host && $0.transportKey == host }) else {
            throw ServiceError("device_unregistered", "写入端无法核实该设备登记。")
        }
        return entry
    }

    private func binding(_ host: String) throws -> HostBinding {
        if host == "iphone" {
            guard try registry.permitsLegacyTransport(host) else { throw ServiceError("device_unregistered","原手机登记已移除。") }
            return try pairing.phone()
        }
        let entry = try record(host)
        return try pairing.confirmed(name:entry.bluetoothName, address:entry.address, usbID:entry.usbID)
    }

    func family(_ host: String) throws -> String {
        if host == "ipad" { return pairing.primaryFamily }
        if host == "iphone" { return host }
        return try record(host).family
    }

    private func transport(_ host: String) throws -> IPadDirectTransport {
        if host == "ipad" { return ipad }
        guard let peer = peers[host] else { throw ServiceError("input_unavailable", "所选主机没有已准备的写入路径。") }
        return peer
    }

    // A preflight is read-only. Create a transport only during the serialized open.
    func check(_ host: String) throws {
        try pairing.checkIPad()
        if host == "ipad" {
            guard try registry.permitsLegacyTransport(host) else { throw ServiceError("device_unregistered","原 iPad 登记已移除。") }
            return
        }
        let current = try binding(host)
        guard bindings[host] == nil || bindings[host] == current else {
            throw ServiceError("binding_changed","已有通道的配对或 USB 登记发生变化。")
        }
    }

    private func prepare(_ host: String) throws {
        try check(host)
        guard host != "ipad" else { return }
        let current = try binding(host)
        if peers[host] == nil {
            guard let peer = ipad.pairedHost(name:current.name, address:current.address, logID:host) else {
                throw ServiceError("bond_missing","无法从系统已配对列表取得所选设备。")
            }
            peers[host] = peer
            bindings[host] = current
        }
    }

    private func inbound(_ host: String, from state: Object) -> Object? {
        guard host != "ipad", let input = state["iphoneInbound"] as? Object,
              input["transportKey"] as? String ?? "iphone" == host else { return nil }
        return input
    }

    func status(_ host: String) -> Object {
        var s = (try? transport(host).writerStatus() as? Object) ?? [:]
        var incoming: Object?
        if host != "ipad" {
            incoming = inbound(host, from:listener.primaryStatus())
            if incomingOwner == host {
                s = incoming ?? ["connected":false,"control":false,"interrupt":false]
                s["backend"] = "classic_hid_incoming"
            }
            s["inbound"] = incoming
            let confirmed = try? binding(host)
            s["bonded"] = confirmed != nil
            s["usbID"] = confirmed?.usbID
            s["family"] = try? family(host)
            s.removeValue(forKey:"binding")
        } else { s["bonded"] = ipad.hostBondValid(); s["family"] = pairing.primaryFamily }
        if host != selected || quiet { s["connected"] = false }
        if host != "ipad" {
            let connected = s["connected"] as? Bool == true
            s["state"] = connected ? "ready" : "inactive"
            s["message"] = connected ? "所选设备的控制和中断通道均可写。" : "所选设备暂无活动写入会话。"
        }
        s["writerReportDescriptorBytes"] = ClassicHIDDescriptor.active.count
        s["hostSwitchVersion"] = 1
        s["registryHostVersion"] = 1
        s["activeHost"] = selected
        s["device"] = host
        s["quiet"] = quiet
        let directDetached = (try? transport(host).hostDetached()) ?? true
        s["detached"] = directDetached && !(incoming?["claimed"] as? Bool ?? (incomingOwner == host))
        return s
    }

    private func claimIncoming(_ host: String, _ link: IPadDirectTransport, available: Object?) throws -> Bool {
        guard available?["available"] as? Bool == true, let usbID = bindings[host]?.usbID,
              ipad.hostDetached() else { return false }
        if !link.hostDetached() {
            guard let state = link.writerStatus() as? Object, let phase = state["phase"] as? String,
                  ["standby", "backoff"].contains(phase), state["pendingPSM"] as? Int == 0,
                  state["heldControl"] as? Bool == false, state["heldInterrupt"] as? Bool == false else { return false }
        }
        guard link.parkHostChannels(), link.hostDetached() else { return false }
        // Keep ownership conservative if the IPC reply is lost. Rollback will release the publisher.
        incomingOwner = host
        let state = try listener.listenerCommand("phone_claim", ["usbID":usbID])
        incomingOwner = state["claimed"] as? Bool == true ? host : nil
        return incomingOwner == host
    }

    func incomingReport(_ host: String, _ action: InputAction, fields: Object) throws -> (HIDClient, Object)? {
        guard incomingOwner == host else { return nil }
        guard selected == host, !quiet, let bound = bindings[host], let usbID = bound.usbID,
              try binding(host) == bound else { throw ServiceError("input_unavailable", "所选主机的入站会话尚未选中。") }
        return (listener, ["action":action.rawValue, "usbID":usbID, "host":host, "arguments":fields])
    }

    func handle(_ op: String, host: String) throws -> Object {
        if op == "host_check" { try check(host); return status(host) }
        if op == "host_status" { return status(host) }
        if host != "ipad", peers[host] == nil, selected != host, ["host_quiet","host_close"].contains(op) {
            return status(host)
        }
        if op == "host_park" {
            if selected == "none" { return status(host) }
            guard selected == host, quiet, status(host)["detached"] as? Bool == true else {
                throw ServiceError("host_busy","旧主机仍持有输入通道。")
            }
            selected = "none"
            incomingOwner = nil
            lastAbsolute.removeValue(forKey:host)
            return status(host)
        }
        if op == "host_open" {
            guard host == selected || quiet else { throw ServiceError("host_busy","另一个主机仍在接收报告。") }
            try prepare(host)
        }
        let link = try transport(host)
        if incomingOwner == host {
            switch op {
            case "host_quiet":
                _ = try listener.listenerCommand("phone_quiet")
                if selected == host { quiet = true }
                return status(host)
            case "host_close":
                guard selected != host || quiet else { throw ServiceError("host_busy", "手机仍在接受报告。") }
                _ = try listener.listenerCommand("phone_close")
                return status(host)
            case "host_verify":
                guard selected == host, !quiet, let usbID = bindings[host]?.usbID else {
                    throw ServiceError("not_writable", "手机入站通道尚未选中。")
                }
                _ = try listener.listenerCommand("phone_verify", ["usbID":usbID])
                return status(host)
            default: break
            }
        }
        switch op {
        case "host_quiet":
            if selected == host && !quiet {
                if let session = link.writerSession() {
                    try releaseHIDReports(lastAbsolute: lastAbsolute[host]) { report in
                        guard link.sendWriterReport(Data(report), session: session) else { throw ServiceError("release_failed", "未能向原主机完整发送松开报告。") }
                    }
                }
                quiet = true
            }
        case "host_close":
            guard selected != host || quiet else { throw ServiceError("host_busy", "仍在接受目标主机的报告。") }
            guard link.parkHostChannels() else { throw ServiceError("channel_close", "目标通道关闭失败。") }
        case "host_open":
            if selected != "none", host != selected, !(try transport(selected).hostDetached()) {
                throw ServiceError("host_busy", "上一个主机的通道尚未释放。")
            }
            try check(host)
            var publisher = listener.primaryStatus()
            if host != "ipad", publisher["registryHostVersion"] as? Int == 1 {
                guard let usb = bindings[host]?.usbID else { throw ServiceError("usb_identity","目标缺少 USB 登记。") }
                _ = try listener.listenerCommand("phone_target", ["host":host,"usbID":usb])
                publisher = listener.primaryStatus()
            }
            let incoming = inbound(host,from:publisher)
            if host != "ipad", try claimIncoming(host, link, available:incoming) {
                selected = host; quiet = false
                return status(host)
            }
            if incomingOwner != nil {
                guard let observed = publisher["iphoneInbound"] as? Object, observed["claimed"] as? Bool == false else { throw ServiceError("host_busy", "手机入站通道尚未释放。") }
                incomingOwner = nil
            }
            guard link.resumeHostChannels() else { throw ServiceError("channel_pending", "先前的通道请求尚未完成。") }
            selected = host; quiet = false
        case "host_verify":
            guard selected == host, !quiet, link.hostBondValid(), let session = link.writerSession(),
                  link.sendWriterReport(Data(KeyStroke.released), session: session) else {
                throw ServiceError("not_writable", "目标的两个 PSM 或中断写入尚未就绪。")
            }
        default: throw ServiceError("unknown_op", "未知的写入端主机操作。")
        }
        return status(host)
    }

    func session(_ host: String) throws -> (IPadDirectTransport, NSObject, Bool) {
        try check(host)
        let link = try transport(host)
        guard host == selected, !quiet, link.hostBondValid(), let session = link.writerSession() else {
            throw ServiceError("input_unavailable", "请求的主机没有活动写入会话。")
        }
        return (link, session, link.writerCaps())
    }

    func send(_ bytes: [UInt8], to host: String, session: NSObject) throws {
        let link = try transport(host)
        guard host == selected, !quiet, link.hostBondValid(), link.sendWriterReport(Data(bytes), session: session) else {
            throw ServiceError("input_write", "本次报告未能完整写入原主机的同一会话。")
        }
        if bytes.count == 7, bytes.prefix(2).elementsEqual([0xa1, 3]) { lastAbsolute[host] = bytes }
    }

    func tick(listener: Object, available: Bool) {
        guard !quiet, incomingOwner == nil, let link = try? transport(selected) else { return }
        if selected == "ipad", listener["hostHeld"] as? Bool == true { return }
        if selected != "ipad", let incoming = inbound(selected,from:listener),
           incoming["available"] as? Bool == true {
            do {
                if try claimIncoming(selected,link, available:incoming) { return }
                if link.hostDetached() { _ = link.resumeHostChannels() }
            } catch { return }
        }
        let occupied = ["control","interrupt","connected"].contains { listener[$0] as? Bool == true }
        link.checkRecovery(listenerAvailable: available, occupied: occupied)
    }
}
