import AppKit
import Darwin
import Foundation

struct AppInstallation {
    let bundle: URL
    let support: URL
    let logs: URL
    // The side build has its own bundle ID, storage, socket, logs and no physical input workers.
    var isolated: Bool { Bundle.main.bundleIdentifier?.hasSuffix(".macdev") == true }
    var run: URL { support.appendingPathComponent("run",isDirectory:true) }
    var activationFile: URL { support.appendingPathComponent("activation.json") }
    var activated: Bool {
        guard !FileManager.default.fileExists(atPath:support.appendingPathComponent(".import-pending").path),
              let bytes = try? Data(contentsOf:activationFile),
              let flag = try? JSONDecoder().decode(Activation.self,from:bytes) else { return false }
        return flag.version == 1 && flag.enabled
    }

    struct Activation: Codable {
        let version: Int
        let enabled: Bool
    }

    static func installed(_ bundle: Bundle = .main) throws -> Self {
        guard let id = bundle.bundleIdentifier, !id.isEmpty, !id.contains("/") else {
            throw AppFailure(L("应用标识无效，请检查构建。","The app identifier is invalid. Check the build."))
        }
        let fm = FileManager.default
        let lib = try fm.url(for:.libraryDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
        let appSupport = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
        return Self(bundle:bundle.bundleURL, support:appSupport.appendingPathComponent(id,isDirectory:true),
                    logs:lib.appendingPathComponent("Logs",isDirectory:true).appendingPathComponent(id,isDirectory:true))
    }

    func prepare() throws {
        for directory in [support,run,logs] {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        }
        // Every socket endpoint is relative to this private directory so long home paths fit sockaddr_un.
        guard FileManager.default.changeCurrentDirectoryPath(run.path) else { throw AppFailure(L("无法进入应用运行目录。","Could not open the app's runtime folder.")) }
    }
    func activate() throws {
        try prepare()
        let gate = open(support.appendingPathComponent(".activation.lock").path,O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard gate >= 0 else { throw AppFailure(L("无法锁定激活状态。","Could not lock the activation state.")) }
        defer { close(gate) }
        guard flock(gate,LOCK_EX | LOCK_NB) == 0,
              !FileManager.default.fileExists(atPath:support.appendingPathComponent(".import-pending").path) else {
            throw AppFailure(L("设备资料尚在导入，请完成后重试。","Device data is still being imported. Try again when it finishes."))
        }
        try JSONEncoder().encode(Activation(version:1,enabled:true)).write(to:activationFile,options:.atomic)
    }

    var childEnvironment: [String:String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys.filter({ $0.hasPrefix("IPADUSE_") }) { env.removeValue(forKey:key) }
        env["IPADUSE_APP_SUPPORT"] = support.path
        env["IPADUSE_APP_LOGS"] = logs.path
        env["IPADUSE_APP_BUNDLE"] = bundle.path
        env["IPADUSE_APP_PARENT_PID"] = String(getpid())
        if isolated { env["IPADUSE_MAC_ONLY"] = "1" }
        return env
    }

    static func legacyIsRunning() throws -> Bool {
        let ids = ["local.ipaduse.ipadused","local.ipaduse.m0.capture"]
        if NSWorkspace.shared.runningApplications.contains(where:{ ids.contains($0.bundleIdentifier ?? "") }) { return true }
        // A legacy supervisor can respawn the previous writer even when its sockets have gone away.
        let query = Process()
        query.executableURL = URL(fileURLWithPath:"/usr/bin/pgrep")
        query.arguments = ["-U",String(geteuid()),"-f",#"(^|/)(iPad Use|iPad Use 取帧)\.app/Contents/MacOS/(ipadused|ipadframe)( |$)|/probes/reconnect/supervise\.py( |$)"#]
        query.standardOutput = FileHandle.nullDevice
        query.standardError = FileHandle.nullDevice
        try query.run()
        query.waitUntilExit()
        switch query.terminationStatus {
        case 0: return true
        case 1: return false
        default: throw AppFailure(L("无法核对旧服务是否已退出。","Could not check whether the old service has quit."))
        }
    }
}

struct AppFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
