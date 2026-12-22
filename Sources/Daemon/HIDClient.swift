import Darwin
import Foundation

// The Bluetooth and camera workers keep the two identities already granted TCC access.
final class HIDClient: InputBackend {
    private let endpoint: String
    private let observation: URL
    private let direct: String
    private let binding: URL
    private let verification: URL
    private let paused: URL
    private let recoveryLock = NSLock()
    private var lastInputRecovery: Object?
    var validateRetryGeometry: ((Object) throws -> Void)?
    let hostKey: String
    var forPhone: Bool { hostKey == "iphone" }

    convenience init(directory: URL, forPhone: Bool = false) {
        self.init(directory:directory, hostKey:forPhone ? "iphone" : "ipad")
    }

    init(directory: URL, hostKey: String) {
        self.hostKey = hostKey
        paused = directory.appendingPathComponent("reconnect-paused")
        endpoint = directory.appendingPathComponent("hid/ipadused.sock").path
        observation = directory.appendingPathComponent("reconnect-status.json")
        direct = directory.appendingPathComponent("direct/ipadused.sock").path
        binding = directory.appendingPathComponent("peer.json")
        verification = directory.appendingPathComponent("restart-verification.json")
    }

    func primaryStatus() -> Object {
        do { return try call("status", [:], endpoint:endpoint, timeout:2) }
        catch { return ["backend":"classic_hid","state":"unavailable","connected":false,"message":error.localizedDescription] }
    }

    private func directStatus() -> Object? {
        guard FileManager.default.fileExists(atPath:direct),
              var info = try? call("status", [:], endpoint:direct, timeout:2),
              let token = info.removeValue(forKey:"binding") as? String,
              let bytes = try? Data(contentsOf:binding), token == bytes.base64EncodedString() else { return nil }
        return info
    }

    var status: Object {
        if hostKey != "ipad" {
            let scoped = (try? writerCommand("host_status", ["host":hostKey])) ?? [:]
            return scoped.filter { $0.key != "binding" }.merging(["device":hostKey]) { _, new in new }
        }
        var info = primaryStatus()
        let listener = info["pid"] as? Int
        let writer = directStatus()
        if info["connected"] as? Bool != true, let other = writer {
            if other["connected"] as? Bool == true {
                info = other
                info["listenerPID"] = listener
            } else {
                info["writer"] = other
                if let last = other["lastReconnect"] { info["lastReconnect"] = last }
            }
        }
        if let writer, let instance = writer["instanceID"] as? String,
           let bytes = try? Data(contentsOf:verification), bytes.count <= 8192,
           let verified = (try? JSONSerialization.jsonObject(with:bytes)) as? Object,
           verified["instanceID"] as? String == instance, let listener, verified["listenerPID"] as? Int == listener {
            info["restartVerification"] = verified
        }
        if writer?["managedRecovery"] as? Bool != true, info["lastReconnect"] == nil, let pid = listener,
           let raw = try? Data(contentsOf:observation), raw.count <= 8192,
           let event = (try? JSONSerialization.jsonObject(with:raw)) as? Object, event["listenerPID"] as? Int == pid {
            info["lastReconnect"] = event
        }
        info["lastInputRecovery"] = recoveryLock.withLock { lastInputRecovery }
        return info
    }

    // Resolve only writable channels. The camera daemon holds its host gate throughout this wait.
    private func iPadDestination() throws -> (endpoint: String, waited: Bool) {
        func writable(_ state: Object) -> Bool {
            state["connected"] as? Bool == true && state["control"] as? Bool == true && state["interrupt"] as? Bool == true
        }
        let start = ProcessInfo.processInfo.systemUptime
        var waiting = false
        var wakeRequested = false
        var lastPhase = "waiting"
        var retryMs = 0
        func note(_ outcome: String, backend: String? = nil) {
            var entry: Object = ["at":ISO8601DateFormatter().string(from: Date()), "outcome":outcome,
                                 "wakeRequested":wakeRequested, "phase":lastPhase,
                                 "elapsedMs":Int((ProcessInfo.processInfo.systemUptime - start) * 1000),
                                 "retryInMs":retryMs]
            entry["backend"] = backend
            recoveryLock.withLock { lastInputRecovery = entry }
        }
        do {
            repeat {
                let publisher = primaryStatus()
                let writer = directStatus()
                if let selected = writer?["activeHost"] as? String, selected != "ipad" {
                    throw ServiceError("host_busy","当前写入端正在服务另一台登记设备，未发送 iPad 输入。")
                }
                if writable(publisher), publisher["hostHeld"] as? Bool != true {
                    if waiting {
                        lastPhase = "ready"; retryMs = 0
                        note("ready", backend:"publisher")
                    }
                    return (endpoint, waiting)
                }
                if let writer, writable(writer) {
                    if waiting {
                        lastPhase = writer["phase"] as? String ?? "ready"; retryMs = 0
                        note("ready", backend:"writer")
                    }
                    return (direct, waiting)
                }
                waiting = true
                guard !FileManager.default.fileExists(atPath: paused.path) else {
                    throw ServiceError("input_paused", "蓝牙输入已暂停，未发送动作。")
                }
                if let writer {
                    guard writer["activeHost"] as? String == "ipad",
                          (publisher["iphoneInbound"] as? Object)?["claimed"] as? Bool != true else {
                        throw ServiceError("host_busy", "另一个主机持有写入会话，未发送 iPad 动作。")
                    }
                    if writer["bonded"] as? Bool == false {
                        throw ServiceError("bond_missing", "iPad 的已登记配对不可用，未发送动作。")
                    }
                    lastPhase = writer["phase"] as? String ?? "waiting"
                    retryMs = writer["retryInMs"] as? Int ?? 0
                    if !wakeRequested && writer["managedRecovery"] as? Bool == true && publisher["hostSwitchVersion"] as? Int == 1 {
                        // If a transition left the iPad parked, resume that same host without closing a channel.
                        if publisher["hostHeld"] as? Bool == true { _ = try listenerCommand("host_resume") }
                        do {
                            _ = try writerCommand("host_open", ["host":"ipad"])
                            wakeRequested = true
                        } catch let error as ServiceError where error.code == "channel_pending" {
                            // An earlier open still owns its callback. Let the worker finish it.
                        }
                    }
                }
                Thread.sleep(forTimeInterval: 0.12)
            } while ProcessInfo.processInfo.systemUptime - start < 16
            throw ServiceError("input_reconnect_timeout", "等待已配对 iPad 的两个输入通道超时，未发送动作。写入端状态 \(lastPhase)，剩余退避 \(retryMs) 毫秒。")
        } catch {
            note((error as? ServiceError)?.code ?? "failed")
            throw error
        }
    }

    func prepareForInput() throws {
        if hostKey == "ipad" { _ = try iPadDestination() }
    }

    func perform(_ action: InputAction, arguments: Object) throws {
        if hostKey != "ipad" {
            let duration = Int(ceil(min(60000, max(0, arguments["duration"] as? Double ?? 0))/1000))
            let length = (arguments["text"] as? String ?? "").utf8.count
            _ = try writerCommand("host_report", ["host":hostKey,"action":action.rawValue,"arguments":arguments], timeout:15+duration+length)
            return
        }
        let gestureMs = (action == .drag || action == .longPress) ? (arguments["duration"] as? Double ?? 500) : 0
        let seconds = Int(ceil(min(60000, max(0, gestureMs)) / 1000))
        let timeout = 15 + seconds + (arguments["text"] as? String ?? "").utf8.count
        let destination = try iPadDestination()
        if destination.waited { try validateRetryGeometry?(arguments) }
        do {
            _ = try call(action.rawValue, arguments, endpoint:destination.endpoint, timeout:timeout)
        } catch let error as ServiceError where error.code == "input_unavailable" {
            // Both workers use this code exclusively before obtaining a writable session.
            // Write errors, changed sessions and missing IPC replies may follow partial delivery.
            guard [.move, .click, .longPress, .drag, .scroll].contains(action),
                  let validateRetryGeometry else {
                throw ServiceError("input_not_sent", "取得写入会话前连接已改变，未发送动作。请重新确认当前界面。")
            }
            let retry = try iPadDestination()
            try validateRetryGeometry(arguments)
            _ = try call(action.rawValue, arguments, endpoint:retry.endpoint, timeout:timeout)
        }
    }

    func writerCommand(_ op: String, _ args: Object, timeout: Int = 3) throws -> Object {
        var fields = args
        if ["host_open","host_quiet","host_close","host_verify","host_park"].contains(op) {
            fields["deadlineUptime"] = ProcessInfo.processInfo.systemUptime + 2
        }
        return try call(op,fields,endpoint:direct,timeout:timeout)
    }

    func listenerCommand(_ op: String, _ args: Object = [:], timeout: Int = 3) throws -> Object {
        var fields = args
        fields["deadlineUptime"] = ProcessInfo.processInfo.systemUptime + 2
        return try call(op, fields, endpoint:endpoint, timeout:timeout)
    }

    private func call(_ op: String, _ args: Object, endpoint: String, timeout: Int) throws -> Object {
        let offline = ServiceError("input_unavailable", "蓝牙输入进程未就绪。请用 deviceuse start 启动已绑定的 iPad。")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw offline }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(try AppPaths.socketName(endpoint).utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw offline }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        var limits = timeval(tv_sec: timeout, tv_usec: 0), one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limits, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limits, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { throw offline }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw offline }
        var request = try JSONSerialization.data(withJSONObject: ["op": op, "args": args])
        request.append(10)
        let incomplete = ServiceError("input_response", "蓝牙输入请求中断，已发送的动作不会自动重试。")
        try request.withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { throw incomplete }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, start.advanced(by: offset), raw.count - offset)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw incomplete }
                offset += n
            }
        }
        var response = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while response.count < 65536 {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw incomplete }
            response.append(contentsOf: chunk.prefix(n))
            if response.last == 10 { break }
        }
        guard response.last == 10, let reply = try JSONSerialization.jsonObject(with: response) as? Object else {
            throw incomplete
        }
        if reply["ok"] as? Bool == true, let result = reply["result"] as? Object { return result }
        guard let error = reply["error"] as? [String: String],
              let code = error["code"], let message = error["message"] else { throw incomplete }
        throw ServiceError(code, message)
    }
}
