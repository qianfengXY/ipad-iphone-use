import AppKit
import IOBluetooth

/// Publish only the service description while waiting for a first system bond.
/// This window never accepts an input channel or confirms a pairing on the user's behalf.
@MainActor enum PairingGuide {
    @MainActor private final class Advertisement {
        var record: IOBluetoothSDPServiceRecord?
        func withdraw() {
            if let current = record { _ = current.remove(); record = nil }
        }
    }

    static func begin(installation: AppInstallation) -> Bool {
        let offer = Advertisement()
        let fm = FileManager.default
        let first = !fm.fileExists(atPath:installation.run.appendingPathComponent("peer.json").path)
        if first {
            guard (try? AppInstallation.legacyIsRunning()) == false else { return false }
            offer.record = IOBluetoothSDPServiceRecord.publishedServiceRecord(
                with:ClassicHIDDescriptor.hidService(reconnect:true))
            if offer.record == nil {
                let issue = NSAlert()
                issue.messageText = "暂时无法提供蓝牙键鼠服务"
                issue.informativeText = "请检查 Mac 的蓝牙是否已打开，退出其他蓝牙键鼠服务，再从菜单栏选择「添加设备…」。"
                issue.runModal()
                return false
            }
        }
        let timer = Timer(timeInterval:120,repeats:false) { _ in
            MainActor.assumeIsolated { offer.withdraw() }
        }
        RunLoop.main.add(timer,forMode:.common)
        RunLoop.main.add(timer,forMode:.modalPanel)
        defer { timer.invalidate(); offer.withdraw() }
        let mac = Host.current().localizedName ?? "这台 Mac"
        let alert = NSAlert()
        alert.messageText = "在设备上选择「\(mac)」"
        alert.informativeText = "让 Mac 的「系统设置 → 蓝牙」保持打开。在 iPad 或 iPhone 上打开「设置 → 蓝牙」，选择这台 Mac。核对双方配对码一致后确认。\n\n首次配对窗口持续两分钟。配对完成后回到这里继续。"
        alert.addButton(withTitle:"已完成配对")
        alert.addButton(withTitle:"取消")
        if let url = URL(string:"x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}
