import Foundation

// If this process wakes iOSScreenCaptureAssistant itself, its first connection can fail. The process
// then never sees a wired screen, however often it asks. Only a new process gets a working connection.
final class DiscoveryRecovery {
    static let shared = DiscoveryRecovery(file:AppPaths.run.appendingPathComponent("capture-restarts.json"))
    static let message = "画面服务没有响应，正在自动重新启动。请稍等几秒再试。"
    /// Set by the capture service only. Everything else leaves the process alone.
    var restart: (() -> Void)?
    private let file: URL
    private let clock: () -> Double
    private let lock = NSLock()
    private var sawScreen = false
    private var restarting = false

    init(file: URL, clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.file = file
        self.clock = clock
    }

    func noteScreen() { lock.withLock { sawScreen = true } }

    /// Call after a full search with a device on USB has found nothing. A locked or untrusted device
    /// looks the same, so allow three restarts in ten minutes.
    func recover() -> Bool {
        lock.withLock {
            guard let restart, !sawScreen else { return false }
            if restarting { return true }
            let now = clock()
            let saved = (try? Data(contentsOf:file)).flatMap { try? JSONDecoder().decode([Double].self,from:$0) } ?? []
            // Uptime starts over with the Mac, so ignore times from the future.
            let recent = saved.filter { (0..<600).contains(now-$0) }
            guard recent.count < 3, let data = try? JSONEncoder().encode(recent + [now]),
                  (try? data.write(to:file,options:.atomic)) != nil else { return false }
            restarting = true
            restart()
            return true
        }
    }
}
