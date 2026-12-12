import CoreBluetooth
import Darwin
import Foundation
import OSLog

private let systemLog = Logger(subsystem: "io.github.qianfengxy.ipad-iphone-use", category: "Bluetooth")
private var serviceLog: FileHandle?

func record(_ message: String) {
    systemLog.info("\(message, privacy: .public)")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    serviceLog?.write(Data(line.utf8))
}

@main
struct Publisher {
    static func main() {
        AppPaths.watchParent()
        guard CommandLine.arguments.dropFirst().elementsEqual(["input"]) else { exit(64) }
        guard CBManager.authorization == .allowedAlways else {
            record("请先在主应用内允许蓝牙访问。")
            exit(2)
        }
        guard let binding = try? HostBinding.read(AppPaths.run.appendingPathComponent("peer.json")) else {
            record("未找到有效的主设备登记。")
            exit(3)
        }

        // Keep framework output separate because it may contain device addresses.
        let file = AppPaths.logs.appendingPathComponent("input-\(UUID().uuidString).log")
        let fd = Darwin.open(file.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { record("创建蓝牙日志失败，系统错误号 \(errno)。"); exit(1) }
        serviceLog = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        let transport = ClassicHID(peerName:binding.name, address:binding.address)
        do {
            let worker = try HIDInputWorker(transport:transport)
            transport.start()
            worker.start()
            withExtendedLifetime(worker) { RunLoop.main.run() }
        } catch {
            record(error.localizedDescription)
            exit((error as? ServiceError)?.code == "daemon_running" ? 0 : 1)
        }
    }
}
