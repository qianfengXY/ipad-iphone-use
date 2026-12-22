import Darwin
import Foundation

// Check the existing daemon lifetime lock without writing or creating a file.
private func cameraDaemonGone(_ lockFile: URL) -> Bool {
    let fd = open(lockFile.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return false }
    flock(fd, LOCK_UN)
    return true
}

// Both transports use the same HID report encoder and read the same live timing configuration.
@_cdecl("IPadStartDirectWorker")
func startDirectWorker(_ object: UnsafeMutableRawPointer, _ root: UnsafePointer<CChar>) -> Int32 {
    guard let transport = Unmanaged<AnyObject>.fromOpaque(object).takeUnretainedValue() as? IPadDirectTransport else { return 1 }
    let directory=URL(fileURLWithPath:String(cString:root),isDirectory:true)
    do {
        let server=try LocalServer(directory:directory.appendingPathComponent("direct"))
        let actions=NSLock()
        let hosts=try WriterHosts(ipad:transport,directory:directory)
        let listener=hosts.listener
        let paused=directory.appendingPathComponent("reconnect-paused").path
        let timer=DispatchSource.makeTimerSource(queue:DispatchQueue(label:"local.ipaduse.direct.recovery"))
        timer.schedule(deadline:.now(),repeating:.milliseconds(350),leeway:.milliseconds(35))
        let cameraLock = directory.appendingPathComponent("ipadused.lock")
        var orphanRecovery = false
        timer.setEventHandler {
            let state=listener.primaryStatus()
            let available=state["pid"] is Int && !FileManager.default.fileExists(atPath:paused)
            let selection = DispatchQueue.main.sync { (hosts.selected, hosts.quiet) }
            if selection.0 == "none" { orphanRecovery = false; return }
            let away = selection.0 != "ipad" || selection.1
            let interrupted = away || state["hostHeld"] as? Bool == true || orphanRecovery
            let orphan = available && interrupted && cameraDaemonGone(cameraLock)
            if orphan, actions.try() {
                defer { actions.unlock() }
                // A dead camera daemon cannot renew its phone lease. Reuse the existing iPad pairing.
                orphanRecovery = true
                do {
                    let detached = try DispatchQueue.main.sync {
                        let old = hosts.selected
                        if old == "ipad" { return true }
                        _ = try hosts.handle("host_quiet", host:old)
                        return try hosts.handle("host_close", host:old)["detached"] as? Bool == true
                    }
                    guard detached else { return }
                    if try !DeviceRegistry().permitsLegacyTransport("ipad") {
                        _ = try DispatchQueue.main.sync { try hosts.handle("host_park",host:hosts.selected) }
                        orphanRecovery = false
                        return
                    }
                    try DispatchQueue.main.sync { try hosts.check("ipad") }
                    if state["hostHeld"] as? Bool == true { _ = try listener.listenerCommand("host_resume") }
                    try DispatchQueue.main.sync {
                        _ = try hosts.handle("host_open", host:"ipad")
                        hosts.tick(listener:state,available:true)
                    }
                    if state["connected"] as? Bool == true {
                        _ = try listener.listenerCommand("host_verify")
                        orphanRecovery = false
                    } else if try DispatchQueue.main.sync(execute: { try hosts.handle("host_status",host:"ipad")["connected"] as? Bool == true }) {
                        _ = try DispatchQueue.main.sync { try hosts.handle("host_verify",host:"ipad") }
                        orphanRecovery = false
                    }
                } catch { NSLog("等待原 iPad 通道恢复。%@",error.localizedDescription) }
                return
            }
            if !orphan { orphanRecovery = false }
            DispatchQueue.main.sync { hosts.tick(listener:state,available:available) }
        }
        timer.resume()
        server.start { op,args in
            if op=="shutdown" { return actions.withLock { timer.cancel(); return ["stopping":true] } }
            if op=="paired_inventory" { return DispatchQueue.main.sync { PhonePairing.pairedInventory() } }
            if op=="status" { return DispatchQueue.main.sync { hosts.status("ipad") } }
            if ["host_check","host_status","host_quiet","host_close","host_open","host_verify","host_park"].contains(op) {
                guard let host=args["host"] as? String, host == "ipad" || host == "iphone" || (host.utf8.count == 24 && host.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })) else { throw ServiceError("invalid_host","无效的目标主机。") }
                return try actions.withLock { try DispatchQueue.main.sync {
                    if op != "host_check" && op != "host_status" {
                        guard let until = args["deadlineUptime"] as? Double, ProcessInfo.processInfo.systemUptime < until else {
                            throw ServiceError("expired_request","写入端主机请求已过期。")
                        }
                    }
                    return try hosts.handle(op,host:host)
                } }
            }
            let host = op == "host_report" ? args["host"] as? String : "ipad"
            let name = op == "host_report" ? args["action"] as? String : op
            let fields = op == "host_report" ? args["arguments"] as? Object : args
            guard let host, let name, let fields, let action=InputAction(rawValue:name) else { throw ServiceError("unknown_op","未知的目标或输入动作。") }
            return try actions.withLock {
                if action == .padNavigation {
                    let published = listener.primaryStatus()["reportDescriptorBytes"] as? Int
                    guard ClassicHIDDescriptor.canWriteHome(publishedBytes:published) else {
                        throw ServiceError("home_report_unavailable","当前发布端没有匹配的主屏幕报告。")
                    }
                }
                if action == .scroll {
                    let published = listener.primaryStatus()["reportDescriptorBytes"] as? Int
                    guard ClassicHIDDescriptor.canWriteWheel(publishedBytes: published) else {
                        throw ServiceError("unsupported_action", "发布端和写入端需要使用同一份带滚轮的描述符。")
                    }
                }
                if host != "ipad", let (publisher, request) = try DispatchQueue.main.sync(execute: { try hosts.incomingReport(host, action, fields:fields) }) {
                    let duration = Int(ceil(min(60000, max(0, fields["duration"] as? Double ?? 0))/1000))
                    let length = (fields["text"] as? String ?? "").utf8.count
                    return try publisher.listenerCommand("phone_report", request, timeout:15+duration+length)
                }
                let (_,session,caps) = try DispatchQueue.main.sync { try hosts.session(host) }
                let timing=try InputTiming.current(at:directory.appendingPathComponent("input-timing.json"))
                var scoped = fields
                scoped["targetHost"] = try DispatchQueue.main.sync { try hosts.family(host) }
                try performHIDAction(action,scoped,caps:caps,timing:timing) { bytes in
                    try DispatchQueue.main.sync { try hosts.send(bytes,to:host,session:session) }
                }
                return ["performed":name,"device":host]
            }
        }
        return 0
    } catch { NSLog("无法启动直接输入 socket。%@",error.localizedDescription); return 1 }
}
