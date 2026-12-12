import Foundation
import IOBluetooth

// The callback belongs to this single, already bonded peer. Connection security is negotiated by the stack.
final class ClassicLinkRequest: NSObject {
    private let peer: IOBluetoothDevice
    private let authenticated: Bool
    private let acquired: (IOBluetoothDevice, UInt64) -> Void
    private let failed: (String) -> Void
    private var done = false

    init(peer: IOBluetoothDevice, authenticated: Bool, acquired: @escaping (IOBluetoothDevice, UInt64) -> Void,
         failed: @escaping (String) -> Void) {
        self.peer = peer
        self.authenticated = authenticated
        self.acquired = acquired
        self.failed = failed
    }

    func start() {
        guard peer.isPaired(), isClassicAddress(classicAddress(peer.addressString)) else { finish("目标未配对"); return }
        record("向已核实的配对设备提交 ACL，请求认证=\(authenticated)。")
        let rc = authenticated
            ? peer.openConnection(self, withPageTimeout:0x2000, authenticationRequired:true)
            : peer.openConnection(self)
        record("公开 openConnection 提交返回 \(String(format:"0x%08X", UInt32(bitPattern:rc)))。")
        if rc != kIOReturnSuccess { finish("ACL 提交失败 \(rc)"); return }
        DispatchQueue.main.asyncAfter(deadline:.now() + 12) { [weak self] in self?.finish("12 秒内未收到 ACL 完成回调") }
    }

    @objc(connectionComplete:status:)
    private func completed(_ device: IOBluetoothDevice?, status rc: IOReturn) {
        let arrival=DispatchTime.now().uptimeNanoseconds
        let submit = {
            guard !self.done else { return }
            guard rc == kIOReturnSuccess else { self.finish("ACL 回调失败 \(rc)"); return }
            self.done=true
            // Use the pinned object that received openConnection. Cached getters are diagnostic only.
            self.acquired(self.peer,arrival)
            record("同一 ACL 完成回调 rc=0 已提交 HID 请求，回调对象等于绑定对象=\(device === self.peer)。")
        }
        if Thread.isMainThread { submit() } else { DispatchQueue.main.sync(execute:submit) }
    }

    private func finish(_ reason:String) {
        guard !done else { return }
        done=true
        record("\(reason)。")
        failed(reason)
    }
}
