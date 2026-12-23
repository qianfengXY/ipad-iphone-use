import AppKit
import Darwin
import Foundation

@MainActor final class AppWorkers {
    private let installation: AppInstallation
    private var children: [String:Process] = [:]
    private var failures: [String:Int] = [:]
    private var retryAt: [String:Double] = [:]
    private var launchTime: [String:Double] = [:]
    private var timer: Timer?
    private var ownerFD: Int32 = -1
    private var operating = false
    private var lastConflictCheck = -Double.infinity
    private let recovery: RecoveryCheck
    private let checkLegacy: () throws -> Bool
    private let uptime: () -> Double
    private var latestMessage: String?
    private(set) var message: String {
        get { latestMessage ?? L("等待启用","Not enabled yet") }
        set { latestMessage = newValue }
    }
    var running: Bool { operating }

    init(_ installation: AppInstallation, checkLegacy: @escaping () throws -> Bool = AppInstallation.legacyIsRunning,
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.checkLegacy = checkLegacy
        self.uptime = uptime
        self.installation = installation
        recovery = RecoveryCheck(installation)
    }

    func start() throws {
        guard !operating else { return }
        guard installation.activated else { throw AppFailure(L("请先在设备菜单启用新应用。","Enable the new app from its menu first.")) }
        guard try !checkLegacy() else { throw AppFailure(L("旧服务仍在运行。请在约定的切换时间退出旧服务后再启用。","The old service is still running. Quit it, then enable this app.")) }
        try installation.prepare()
        let fd = open(installation.run.appendingPathComponent("application.lock").path,O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw AppFailure(L("无法打开应用运行锁。","Could not open the app's run lock.")) }
        guard flock(fd,LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw AppFailure(L("已有一个新应用在提供设备服务。","Another copy of the app is already running the device service."))
        }
        ownerFD = fd
        operating = true
        retryAt.removeAll()
        failures.removeAll()
        lastConflictCheck = uptime()
        reconcile()
        let clock = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        RunLoop.main.add(clock,forMode:.common)
        timer = clock
    }

    func stop() {
        operating = false
        timer?.invalidate()
        timer = nil
        recovery.cancel()
        let owned = ["writer","publisher","capture"].compactMap { children.removeValue(forKey:$0) }
        for child in owned where child.isRunning { child.terminate() }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        while owned.contains(where: { $0.isRunning }), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval:0.02)
        }
        for child in owned where child.isRunning { kill(child.processIdentifier,SIGKILL) }
        if ownerFD >= 0 { close(ownerFD); ownerFD = -1 }
    }

    func reconcile() {
        guard operating else { return }
        let now = uptime()
        do {
            if now-lastConflictCheck >= 5 {
                lastConflictCheck = now
                if try checkLegacy() {
                    stop()
                    message = L("旧服务正在运行，已暂停新应用的设备服务。","The old service is running, so this app's device service is paused.")
                    return
                }
            }
            try maintain("capture",arguments:["daemon"],now:now)
            if installation.isolated { message = L("Mac 独立验证版","Mac test build"); return }
            guard FileManager.default.fileExists(atPath:installation.run.appendingPathComponent("peer.json").path) else {
                message = L("等待登记设备","No devices added yet")
                return
            }
            try maintain("publisher",arguments:["input"],now:now)
            // The listener must publish its socket before the writer restores a target.
            guard FileManager.default.fileExists(atPath:installation.run.appendingPathComponent("hid/ipadused.sock").path) else { return }
            try maintain("writer",arguments:["writer"],now:now)
            if let writer = children["writer"], let publisher = children["publisher"],
               writer.isRunning, publisher.isRunning {
                recovery.schedule(writer:writer.processIdentifier, publisher:publisher.processIdentifier)
            }
            message = L("服务已启动","Service running")
        } catch { message = error.localizedDescription }
    }

    private func maintain(_ name: String, arguments: [String], now: Double) throws {
        if children[name] != nil { return }
        guard now >= retryAt[name,default:0] else { return }
        let child = Process()
        child.executableURL = installation.bundle.appendingPathComponent("Contents/Helpers/"+name)
        child.arguments = arguments
        child.currentDirectoryURL = installation.run
        child.environment = installation.childEnvironment
        child.standardInput = FileHandle.nullDevice
        // Helpers manage role-specific diagnostic logs. Never forward peer identifiers to the GUI.
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self, self.children[name] === ended else { return }
                self.children[name] = nil
                self.scheduleRetry(name,at:self.uptime())
            }
        }
        do {
            try child.run()
            children[name] = child
            launchTime[name] = now
        } catch {
            scheduleRetry(name,at:now)
            throw AppFailure(L("无法启动包内组件 ","Could not start a bundled component: ") + name + L("。","."))
        }
    }

    private func scheduleRetry(_ name: String, at now: Double) {
        if let since = launchTime[name], now-since >= 30 { failures[name] = 0 }
        let n = min(failures[name,default:0]+1,6)
        failures[name] = n
        retryAt[name] = now + min(30,Double(1 << (n-1)))
        message = L("正在等待重启 ","Waiting to restart ") + name
    }
}
