import Darwin
import Foundation
import IOBluetooth

private let reportMap = ClassicHIDDescriptor.active

private let controlPSM: BluetoothL2CAPPSM = 0x11
private let interruptPSM: BluetoothL2CAPPSM = 0x13

private func child(_ element: IOBluetoothSDPDataElement?, at index: Int) -> IOBluetoothSDPDataElement? {
    guard let children = element?.getArrayValue(), children.indices.contains(index) else { return nil }
    return children[index] as? IOBluetoothSDPDataElement
}

private func checkRecord(_ service: IOBluetoothSDPServiceRecord, label: String) -> Bool {
    var control: BluetoothL2CAPPSM = 0
    let rc = service.getL2CAPPSM(&control)
    let additional = child(service.getAttributeDataElement(0x000d), at: 0)
    let interrupt = child(child(additional, at: 0), at: 1)?.getNumberValue()?.uint16Value
    let descriptor = child(child(service.getAttributeDataElement(0x0206), at: 0), at: 1)
    let length = descriptor?.getSize() ?? 0
    let interruptText = interrupt.map { String(format: "0x%04X", $0) } ?? "无"
    record("\(label)：控制 PSM \(String(format: "0x%04X", control))（返回 \(rc)），中断 PSM \(interruptText)，描述符 \(length) 字节。")
    return rc == kIOReturnSuccess && control == controlPSM && interrupt == interruptPSM
        && length == reportMap.count && service.matchesUUID16(0x1124)
}

final class ClassicHID: NSObject, IOBluetoothL2CAPChannelDelegate {
    private let peerName: String
    private let hostLabel: String
    private(set) var incomingPhone: PhoneInboundHID?
    var hasChannels: Bool { !channels.isEmpty }
    var padParked: Bool { hostHeld && channels.isEmpty }
    private var service: IOBluetoothSDPServiceRecord?
    private var listeners: [IOBluetoothUserNotification] = []
    private var channels: [BluetoothL2CAPPSM: IOBluetoothL2CAPChannel] = [:]
    private let peerAddress: String
    private var target: IOBluetoothDevice?
    private var aclMonitor: ClassicACLMonitor?
    private var signals: [DispatchSourceSignal] = []
    private var pendingPSM: BluetoothL2CAPPSM?
    private var linkRequest: ClassicLinkRequest?
    private var reconnectResult = "尚未尝试"
    private var reconnectTime: String?
    private var reconnectMethod: String?
    private var pendingChannel: IOBluetoothL2CAPChannel?
    private var requestID: UUID?
    private var led: UInt8 = 0
    private var suspended = false
    private var closingForSwitch = Set<ObjectIdentifier>()
    private var hostHeld = false
    private var lastAbsolute: [UInt8]?
    private var inputReports = 0

    init(peerName: String, address: String, hostLabel: String = "iPad") {
        self.hostLabel = hostLabel
        self.peerName = peerName
        self.peerAddress = classicAddress(address)
    }

    func start() {
        hostHeld = (try? DeviceRegistry().permitsLegacyTransport("ipad")) != true
        incomingPhone = try? PhoneInboundHID(directory: AppPaths.run)
        _ = incomingPhone?.status
        target = pairedClassicPeer(name: peerName, address: peerAddress)
        let definition = ClassicHIDDescriptor.hidService(reconnect:true)
        // Only the record returned by the local SDP server contains the assigned PSMs.
        record("向本机 SDP 服务器提交经典 HID（0x1124），申请两个标准 PSM。")
        guard let published = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: definition) else {
            record("IOBluetooth 发布接口返回空记录。")
            exit(6)
        }
        service = published
        var handle: BluetoothSDPServiceRecordHandle = 0
        let handleStatus = published.getHandle(&handle)
        record("SDP 发布返回记录，句柄 \(handle)，句柄读取返回 \(handleStatus)。")
        let valid = checkRecord(published, label: "发布后 SDP 回读")
        guard handleStatus == kIOReturnSuccess, handle != 0, valid else {
            stop("已发布记录未满足经典 HID 的标准通道或描述符要求。")
        }
        for psm in [controlPSM, interruptPSM] {
            guard let listener = IOBluetoothL2CAPChannel.register(
                forChannelOpenNotifications: self, selector: #selector(opened(_:channel:)), withPSM: psm,
                direction: kIOBluetoothUserNotificationChannelDirectionIncoming
            ) else { stop("注册入站 L2CAP 通知失败，PSM \(psm)。") }
            listeners.append(listener)
        }
        guard let target else { stop("无法核实主设备的系统配对。") }
        let monitor = ClassicACLMonitor(bonded: target, address: peerAddress)
        monitor.acceptsLink = { [weak self] in self?.hostHeld == false }
        aclMonitor = monitor
        guard monitor.install() else { stop("蓝牙连接通知登记不完整。") }
        monitor.observeSystemACL()
        watch(SIGINFO) { $0.status() }
        watch(SIGHUP) { $0.requestLink(authenticated:true) }
        let reconnectValue = published.getAttributeDataElement(0x0205)?.getNumberValue()?.boolValue
        record("发布后 HIDReconnectInitiate 回读 \(reconnectValue.map(String.init) ?? "未知")。")
        let name = IOBluetoothHostController.default()?.nameAsString() ?? "未知"
        record("经典 HID 服务已发布，句柄 \(handle)；两个入站通知已登记。Mac 蓝牙名称「\(name)」，SDP 服务名「\(published.getServiceName() ?? "未知")」。等待 iPad 发现并配对。")
    }

    func requestLink(authenticated: Bool) {
        guard !hostHeld, linkRequest == nil, pendingPSM == nil, !(channels[controlPSM] != nil && channels[interruptPSM] != nil),
              let peer = target, matchesTarget(peer), peer.isPaired() else { return }
        reconnectTime = ISO8601DateFormatter().string(from: Date())
        reconnectMethod = authenticated ? "authenticated_openConnection" : "openConnection"
        reconnectResult = "等待已配对目标的 ACL 完成回调"
        let request = ClassicLinkRequest(peer: peer, authenticated: authenticated, acquired: { [weak self] device, arrival in
            guard let self else { return }
            self.linkRequest = nil
            self.target = device
            self.reconnectResult = "ACL 回调成功，正在申请 HID 通道"
            self.openMissingChannel(on: device, arrival:arrival)
        }, failed: { [weak self] reason in
            self?.linkRequest = nil
            self?.reconnectResult = reason
        })
        linkRequest = request
        request.start()
    }

    private func stop(_ message: String) -> Never {
        listeners.forEach { $0.unregister() }
        if let service { record("撤回本次临时 SDP 记录，返回 \(service.remove())。") }
        record(message)
        exit(6)
    }

    private func watch(_ sig: Int32, action: @escaping (ClassicHID) -> Void) {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { [weak self] in
            if let self { action(self) }
        }
        source.resume()
        signals.append(source)
    }

    private func status() {
        aclMonitor?.status()
        let active = [controlPSM, interruptPSM].map { psm in
            let label = psm == controlPSM ? "控制" : "中断"
            guard let channel = channels[psm] else { return "\(label)=无" }
            return "\(label)=\(channel.isIncoming() ? "入站" : "出站") CID \(String(format: "0x%04X", channel.localChannelID))"
        }
        record("蓝牙服务状态：入站通知 \(listeners.count)，\(active.joined(separator: "，"))，挂起 \(suspended)。")
    }

    func observeIncoming(from device: IOBluetoothDevice) -> Bool {
        guard matchesTarget(device), device.isPaired() else { return false }
        target = device
        let monitor = ClassicACLMonitor(bonded: device, address: peerAddress)
        guard monitor.install() else { return false }
        aclMonitor = monitor
        monitor.observeSystemACL()
        record("已监听登记的 iPhone 入站连接。")
        return true
    }

    func acceptIncoming(_ channel: IOBluetoothL2CAPChannel) {
        guard channel.isIncoming(), [controlPSM, interruptPSM].contains(channel.psm),
              matchesTarget(channel.device), channel.device?.isPaired() == true else { return }
        accept(channel, incoming: true)
    }

    private func matchesTarget(_ device: IOBluetoothDevice?) -> Bool {
        guard let device else { return false }
        if !peerAddress.isEmpty {
            return classicAddress(device.addressString) == peerAddress || device === target
        }
        return device.name == peerName
    }

    @objc private func opened(_ notice: IOBluetoothUserNotification, channel: IOBluetoothL2CAPChannel) {
        let receive = {
            let psm = channel.psm
            record("入站通知回调：PSM \(String(format: "0x%04X", psm))，incoming=\(channel.isIncoming())，目标匹配 \(self.matchesTarget(channel.device))。")
            guard (psm == controlPSM || psm == interruptPSM), channel.isIncoming() else { return }
            guard self.matchesTarget(channel.device) else {
                self.incomingPhone?.accept(channel)
                return
            }
            if self.hostHeld {
                // This notification delivers only a pinned iPad channel owned by this listener.
                _ = channel.close()
                return
            }
            self.accept(channel, incoming: true)
        }
        if Thread.isMainThread { receive() }
        else { DispatchQueue.main.async(execute: receive) }
    }

    private func accept(_ channel: IOBluetoothL2CAPChannel, incoming: Bool) {
        guard !hostHeld else { return }
        let psm = channel.psm
        if let current = channels[psm], current !== channel {
            record("PSM \(psm) 已有本服务接管的通道，保留原通道。")
            return
        }
        channels[psm] = channel
        if incoming {
            let rc = channel.setDelegate(self)
            guard rc == kIOReturnSuccess else {
                channels.removeValue(forKey: psm)
                record("设置入站代理失败，返回 \(rc)。")
                return
            }
        }
        let local = String(format: "0x%04X", channel.localChannelID)
        let remote = String(format: "0x%04X", channel.remoteChannelID)
        record("已接管目标 \(hostLabel) \(incoming ? "入站" : "出站") PSM \(String(format: "0x%04X", psm))，本地 CID \(local)，远端 CID \(remote)，isPaired=\(channel.device?.isPaired() == true)。")
    }

    private func openMissingChannel(on peer: IOBluetoothDevice, arrival: UInt64? = nil) {
        if channels[controlPSM] == nil { openOutgoing(controlPSM, on: peer, arrival:arrival) }
        else if channels[interruptPSM] == nil { openOutgoing(interruptPSM, on: peer, arrival:arrival) }
        else { status() }
    }

    private func openOutgoing(_ psm: BluetoothL2CAPPSM, on peer: IOBluetoothDevice, arrival: UInt64? = nil) {
        guard pendingPSM == nil else { return }
        let token = UUID()
        pendingPSM = psm
        requestID = token
        var channel: IOBluetoothL2CAPChannel?
        let microseconds = arrival.map { (DispatchTime.now().uptimeNanoseconds - $0)/1000 }
        record("调用公开 openL2CAPChannelAsync，PSM=\(psm)，回调到提交 \(microseconds.map(String.init) ?? "未计") 微秒。")
        let rc = peer.openL2CAPChannelAsync(&channel, withPSM: psm, delegate: self)
        record("出站 PSM \(String(format: "0x%04X", psm)) 提交返回 \(rc)（\(String(format: "0x%08X", UInt32(bitPattern: rc)))），返回通道对象 \(channel != nil)。")
        guard rc == kIOReturnSuccess else { finishFailedOpen(psm, rc: rc); return }
        if requestID == token { pendingChannel = channel }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            guard self.requestID == token, self.pendingPSM == psm else { return }
            record("出站 PSM \(String(format: "0x%04X", psm)) 等待完成回调超时（20 秒）。")
            self.reconnectResult = "PSM \(psm) 完成回调超时，保留待定请求"
        }
    }

    func l2capChannelOpenComplete(_ channel: IOBluetoothL2CAPChannel!, status rc: IOReturn) {
        let arrival=DispatchTime.now().uptimeNanoseconds
        let deliver = {
            guard let psm = self.pendingPSM else { return }
            if let channel, let expected = self.pendingChannel, channel !== expected { return }
            self.pendingChannel = nil
            self.pendingPSM = nil
            self.requestID = nil
            record("出站 PSM \(String(format: "0x%04X", psm)) 打开完成回调 \(rc)（\(String(format: "0x%08X", UInt32(bitPattern: rc)))）。")
            guard rc == kIOReturnSuccess, let channel, channel.psm == psm, !channel.isIncoming(),
                  self.matchesTarget(channel.device), channel.device?.isPaired() == true else {
                if rc == kIOReturnSuccess, let channel { _ = channel.close() }
                self.finishFailedOpen(psm, rc: rc)
                return
            }
            self.accept(channel, incoming: false)
            if psm == controlPSM, self.channels[controlPSM] === channel,
               self.channels[interruptPSM] == nil, let peer = self.target {
                self.openOutgoing(interruptPSM, on: peer, arrival:arrival)
            } else { self.status() }
        }
        if Thread.isMainThread { deliver() } else { DispatchQueue.main.sync(execute:deliver) }
    }

    private func finishFailedOpen(_ psm: BluetoothL2CAPPSM, rc: IOReturn? = nil) {
        requestID = nil
        pendingPSM = nil
        pendingChannel = nil
        if psm == controlPSM {
            record("未建立出站控制通道，本次重连在控制阶段结束。")
        } else { record("中断通道打开失败，保留现有控制通道。") }
        reconnectResult = "PSM \(psm) 打开失败" + (rc.map { String(format: "（0x%08X）", UInt32(bitPattern: $0)) } ?? "")
        status()
    }

    func l2capChannelClosed(_ channel: IOBluetoothL2CAPChannel!) {
        guard let channel else { return }
        DispatchQueue.main.async {
            if self.pendingChannel === channel, let psm = self.pendingPSM {
                self.finishFailedOpen(psm)
                return
            }
            guard self.channels[channel.psm] === channel else { return }
            self.closingForSwitch.remove(ObjectIdentifier(channel))
            self.channels.removeValue(forKey: channel.psm)
            self.suspended = false
            record("目标 \(self.hostLabel) 通道已关闭，PSM \(String(format: "0x%04X", channel.psm))。")
        }
    }

    @discardableResult
    private func write(_ payload: [UInt8], to channel: IOBluetoothL2CAPChannel, trace: Bool = true) -> Bool {
        var payload = payload
        let size = UInt16(payload.count)
        let status = payload.withUnsafeMutableBytes { channel.writeSync($0.baseAddress, length: size) }
        if trace { record("目标 PSM \(String(format: "0x%04X", channel.psm))：writeSync 返回 \(status)，报告长度 \(size) 字节，内容 \(payload.map { String(format: "%02X", $0) }.joined(separator: " "))。") }
        return status == kIOReturnSuccess
    }

    func l2capChannelData(_ channel: IOBluetoothL2CAPChannel!, data: UnsafeMutableRawPointer!, length: Int) {
        guard let channel, let data, length > 0 else { return }
        let bytes = Array(UnsafeRawBufferPointer(start: data, count: length))
        DispatchQueue.main.async { self.handleData(bytes, on: channel) }
    }

    private func handleData(_ bytes: [UInt8], on channel: IOBluetoothL2CAPChannel) {
        guard channels[channel.psm] === channel else { return }
        let op = bytes[0] >> 4
        let param = bytes[0] & 0x0f
        if channel.psm == interruptPSM {
            if bytes.count == 3, bytes[0] == 0xa2, bytes[1] == 1 {
                led = bytes[2]
                record("收到目标主机对键盘报告 1 的 HIDP LED 输出。")
            }
            return
        }
        switch op {
        case 1:
            if param == 3 { suspended = true }
            if param == 4 { suspended = false }
        case 4:
            write(ClassicHIDDescriptor.getReport(bytes, leds: led), to: channel)
        case 5 where param == 2 && bytes.count == 3 && bytes[1] == 1:
            led = bytes[2]
            write([0], to: channel)
        case 6: write([0xa0, 1], to: channel)
        case 7: write(param == 1 ? [0] : [3], to: channel)
        default: write([3], to: channel)
        }
    }

    func readyInputChannel() -> IOBluetoothL2CAPChannel? {
        guard !hostHeld, closingForSwitch.isEmpty, !suspended, let control = channels[controlPSM], let input = channels[interruptPSM],
              matchesTarget(control.device), matchesTarget(input.device),
              classicAddress(control.device?.addressString) == classicAddress(input.device?.addressString),
              input.device?.isPaired() == true else { return nil }
        return input
    }

    var inputStatus: Object {
        let connected = readyInputChannel() != nil
        var info: Object = ["hostSwitchVersion": 1, "hostHeld": hostHeld, "backend": "classic_hid", "state": connected ? "ready" : (suspended ? "suspended" : "listening"),
                "connected": connected, "control": channels[controlPSM] != nil,
                "interrupt": channels[interruptPSM] != nil, "pid": getpid(),
                "message": connected ? "配对 iPad 的 HID 控制与中断通道均已连接。" : "等待配对 iPad 的 HID 通道。"]
        if let incomingPhone { info["iphoneInbound"] = incomingPhone.status; info["registryHostVersion"] = 1 }
        if service != nil { info["reportDescriptorBytes"] = ClassicHIDDescriptor.active.count }
        info["inputReports"] = inputReports
        if let channel = channels[controlPSM] { info["controlCID"] = Int(channel.localChannelID) }
        if let channel = channels[interruptPSM] { info["interruptCID"] = Int(channel.localChannelID) }
        if let reconnectTime, let reconnectMethod {
            info["lastReconnect"] = ["at":reconnectTime,"method":reconnectMethod,
                "result":connected ? "两个 HID 通道已就绪" : reconnectResult]
        }
        return info
    }

    var capsLock: Bool { led & 0x02 != 0 }

    func sendInput(_ bytes: [UInt8], on session: IOBluetoothL2CAPChannel) throws {
        guard !hostHeld, readyInputChannel() === session else {
            throw ServiceError("input_disconnected", "HID 会话已更换，动作已中止。")
        }
        if bytes.count == 7 && bytes[0] == 0xa1 && bytes[1] == 3 { lastAbsolute = bytes }
        guard write(bytes, to: session, trace: false) else {
            throw ServiceError("input_write", "iPad 的 HID 中断通道写入失败。")
        }
        inputReports += 1
    }

    func hostControl(_ op: String) throws -> Object {
        switch op {
        case "host_quiet":
            guard linkRequest == nil, pendingPSM == nil else {
                throw ServiceError("host_busy", "发布端还有一个未完成的 iPad 连接请求。")
            }
            if !hostHeld, let session = readyInputChannel() {
                try releaseHIDReports(lastAbsolute: lastAbsolute) { try sendInput($0, on: session) }
            }
            hostHeld = true
        case "host_close":
            guard hostHeld else { throw ServiceError("host_busy", "须先暂停发布端报告。") }
            for key in [interruptPSM, controlPSM] {
                if let channel = channels[key], !closingForSwitch.contains(ObjectIdentifier(channel)) {
                    let rc = channel.close()
                    guard rc == kIOReturnSuccess else { throw ServiceError("channel_close", "发布端关闭 PSM \(key) 返回 \(rc)。") }
                    closingForSwitch.insert(ObjectIdentifier(channel))
                }
            }
        case "host_resume":
            // Only the top-level publisher uses the original iPad binding.
            if incomingPhone != nil, try !DeviceRegistry().permitsLegacyTransport("ipad") {
                throw ServiceError("device_unregistered","原 iPad 登记已移除。")
            }
            if let phone = incomingPhone, phone.status["claimed"] as? Bool == true {
                _ = try phone.control("phone_quiet", usbID: nil, padParked: padParked)
                let state = try phone.control("phone_close", usbID: nil, padParked: padParked)
                guard state["detached"] as? Bool == true else { throw ServiceError("host_busy", "正在释放 iPhone 入站通道。") }
            }
            hostHeld = false
        case "host_verify":
            guard !hostHeld, let session = readyInputChannel() else { throw ServiceError("not_writable", "发布端通道暂不可写。") }
            try sendInput(KeyStroke.released, on: session)
        default: throw ServiceError("unknown_op", "未知主机操作。")
        }
        return inputStatus
    }

    func shutdownService() {
        incomingPhone?.shutdown()
        aclMonitor?.stopObserving()
        listeners.forEach { $0.unregister() }
        listeners.removeAll()
        let open = Array(channels.values)
        channels.removeAll()
        for channel in open { _ = channel.close() }
        if let service { _ = service.remove(); self.service = nil }
    }

}
