import Dispatch
import Foundation
import IOBluetooth

// All mutable state lives on the main queue, also used by the HID publisher.
final class ClassicACLMonitor: NSObject {
    var acceptsLink: () -> Bool = { true }
    private let bonded: IOBluetoothDevice
    private let address: String
    private var connectNotice: IOBluetoothUserNotification?
    private var disconnectNotice: IOBluetoothUserNotification?
    private var current: IOBluetoothDevice?
    private var usedObserver = false
    private var epoch = 0
    private var attempts = 0
    private var started: UInt64?
    private var logStream: Process?
    private var observing = false

    init(bonded: IOBluetoothDevice, address: String) {
        self.bonded = bonded
        self.address = address
    }

    func install() -> Bool {
        disconnectNotice = bonded.register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:)))
        connectNotice = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(connected(_:device:)))
        record("的公开通知登记：设备连接=\(connectNotice != nil)，目标断开=\(disconnectNotice != nil)。")
        guard connectNotice != nil && disconnectNotice != nil else { stopObserving(); return false }
        return true
    }

    private func matches(_ device: IOBluetoothDevice) -> Bool {
        device === bonded || classicAddress(device.addressString) == address
    }

    @objc private func connected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let arrival = DispatchTime.now().uptimeNanoseconds
        let receive = {
            guard self.matches(device) else { return }
            let delay = (DispatchTime.now().uptimeNanoseconds - arrival) / 1_000
            record("收到目标的公开连接通知，处理延迟 \(delay) 微秒，同一配对对象=\(device === self.bonded)。")
            self.attach(device, fromObserver: false)
        }
        if Thread.isMainThread { receive() } else { DispatchQueue.main.async(execute: receive) }
    }

    @objc private func disconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let receive = {
            guard self.matches(device) else { return }
            record("收到目标的公开断开通知。")
            self.endLink()
        }
        if Thread.isMainThread { receive() } else { DispatchQueue.main.async(execute: receive) }
    }

    // The companion log observer signals only on this bonded address and a real ACL event.
    func observedACLConnection() {
        let token = epoch
        record("收到目标 ACL 已建立的系统旁证。")
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) {
            guard self.epoch == token, self.current == nil else { return }
            self.attach(self.bonded, fromObserver: true)
        }
    }

    // On this macOS build, the native device callback can arrive after the HID PSMs.
    // Subscribe only to ACL transitions for the configured hardware address.
    func observeSystemACL() {
        guard isClassicAddress(address) else { return }
        observing = true
        launchStream()
        if bonded.isConnected() { attach(bonded, fromObserver: true) }
    }

    func stopObserving() {
        observing = false
        acceptsLink = { false }
        connectNotice?.unregister()
        disconnectNotice?.unregister()
        connectNotice = nil
        disconnectNotice = nil
        endLink()
        if let logStream, logStream.isRunning { logStream.terminate() }
        logStream = nil
    }

    private func launchStream() {
        guard observing, logStream == nil else { return }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        let predicate = #"process == "bluetoothd" AND category == "CBStackDeviceMonitor" AND eventMessage BEGINSWITH[c] "ACL ""#
        process.arguments = ["stream", "--style", "ndjson", "--level", "debug", "--predicate", predicate]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch {
            record("设备 ACL 事件监听未启动，将重试。")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.launchStream() }
            return
        }
        logStream = process
        record("已启动指定配对设备的 ACL 事件监听。")
        let connected = "acl connected: \(address.lowercased()), result 0"
        let disconnected = "acl disconnected: \(address.lowercased()), result 0"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let source = output.fileHandleForReading
            var pending = Data()
            while true {
                let chunk = source.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[..<end]
                    let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                    pending.removeSubrange(...end)
                    guard let message = (event?["eventMessage"] as? String)?.lowercased() else { continue }
                    let transition = message.components(separatedBy: ", ").prefix(2).joined(separator: ", ")
                    guard transition == connected || transition == disconnected else { continue }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.logStream === process else { return }
                        if transition == connected { self.observedACLConnection() } else { self.endLink() }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.logStream === process else { return }
                self.logStream = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.launchStream() }
            }
        }
    }

    func endLink() {
        epoch += 1
        current = nil
        usedObserver = false
        started = nil
    }

    private func attach(_ device: IOBluetoothDevice, fromObserver: Bool) {
        guard acceptsLink(), matches(device), device.isPaired() else { return }
        if let current {
            // A delayed native notification can supply a different, live object for the same bond.
            guard usedObserver, !fromObserver, current !== device, !current.isConnected() else { return }
        }
        current = device
        usedObserver = fromObserver
        attempts += 1
        started = DispatchTime.now().uptimeNanoseconds
        let source = fromObserver ? "ACL 已建立后 25 毫秒内未处理公开连接通知" : "公开连接通知"
        record("第 \(attempts) 次对配对目标调用公开 openConnection，来源为\(source)。")
        let rc = device.openConnection(self)
        if rc != kIOReturnSuccess { endLink() }
        record("openConnection 提交返回 \(String(format: "0x%08X", UInt32(bitPattern: rc)))，即时 isConnected=\(device.isConnected())。")
    }

    @objc(connectionComplete:status:)
    private func connectionComplete(_ device: IOBluetoothDevice?, status rc: IOReturn) {
        let arrival = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async {
            guard let device, self.matches(device), self.current != nil,
                  let start = self.started, arrival >= start else { return }
            if rc != kIOReturnSuccess { self.endLink() }
            let connected = device.isConnected()
            let handle = connected ? String(format: "0x%04X", device.connectionHandle) : "无"
            record("目标连接完成，返回 \(String(format: "0x%08X", UInt32(bitPattern: rc)))，耗时 \((arrival - start)/1_000) 微秒，isConnected=\(connected)，ACL 句柄 \(handle)。")
        }
    }

    func status() {
        record("当前已登记连接和断开通知，累计 openConnection 调用 \(attempts) 次。")
    }
}
