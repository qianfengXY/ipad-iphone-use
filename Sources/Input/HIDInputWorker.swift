import Darwin
import Foundation
import IOBluetooth

final class HIDInputWorker {
    private let transport: ClassicHID
    private let server: LocalServer
    private let actions = NSLock()

    init(transport: ClassicHID) throws {
        self.transport = transport
        let directory = AppPaths.run.appendingPathComponent("hid")
        server = try LocalServer(directory: directory)
    }

    func start() {
        server.start { [self] op, args in
            if op == "status" { return DispatchQueue.main.sync { transport.inputStatus } }
            return try actions.withLock {
                if ["host_quiet", "host_close", "host_resume", "host_verify"].contains(op) {
                    return try DispatchQueue.main.sync {
                        guard let until = args["deadlineUptime"] as? Double, ProcessInfo.processInfo.systemUptime < until else {
                            throw ServiceError("expired_request","发布端主机请求已过期。")
                        }
                        return try transport.hostControl(op)
                    }
                }
                if ["phone_target", "phone_claim", "phone_quiet", "phone_close", "phone_verify"].contains(op) {
                    return try DispatchQueue.main.sync {
                        guard let until = args["deadlineUptime"] as? Double, ProcessInfo.processInfo.systemUptime < until,
                              let phone = transport.incomingPhone else { throw ServiceError("expired_request", "iPhone 入站请求已过期或不可用。") }
                        if op == "phone_target" {
                            guard let host = args["host"] as? String, let usbID = args["usbID"] as? String else {
                                throw ServiceError("usb_identity","需要精确核对入站目标。")
                            }
                            return try phone.target(host,usbID:usbID,padParked:transport.padParked)
                        }
                        return try phone.control(op, usbID: args["usbID"] as? String, padParked: transport.padParked)
                    }
                }
                if op == "reconnect" {
                    guard let authenticate = args["authenticated"] as? Bool else {
                        throw ServiceError("invalid_argument", "需要 authenticated 布尔值。")
                    }
                    return DispatchQueue.main.sync {
                        transport.requestLink(authenticated: authenticate)
                        return transport.inputStatus
                    }
                }
                if op == "shutdown" {
                    DispatchQueue.main.sync { transport.shutdownService() }
                    return ["stopping": true]
                }
                let routed = op == "phone_report"
                let actionName = routed ? (args["action"] as? String ?? "") : op
                var fields = routed ? (args["arguments"] as? Object ?? [:]) : args
                fields["targetHost"] = DispatchQueue.main.sync {
                    routed ? transport.incomingPhone?.family ?? "iphone" : transport.incomingPhone?.primaryFamily ?? "ipad"
                }
                let usbID = args["usbID"] as? String
                func destination() throws -> ClassicHID {
                    if !routed { return transport }
                    guard let phone = transport.incomingPhone, phone.transportKey == (args["host"] as? String ?? "iphone") else { throw ServiceError("input_unavailable", "发布端没有手机入站路由。") }
                    return try phone.output(usbID: usbID, padParked: transport.padParked)
                }
                if routed {
                    guard let until = args["deadlineUptime"] as? Double, ProcessInfo.processInfo.systemUptime < until else {
                        throw ServiceError("expired_request", "手机输入请求已过期。")
                    }
                }
                guard let action = InputAction(rawValue: actionName) else { throw ServiceError("unknown_op", "未知输入操作。") }
                if action == .padNavigation {
                    let published = DispatchQueue.main.sync { transport.inputStatus["reportDescriptorBytes"] as? Int }
                    guard ClassicHIDDescriptor.canWriteHome(publishedBytes:published) else {
                        throw ServiceError("home_report_unavailable","当前发布端没有匹配的主屏幕报告。")
                    }
                }
                let (session, caps) = try DispatchQueue.main.sync { let link = try destination(); return (link.readyInputChannel(), link.capsLock) }
                guard let session else {
                    throw ServiceError("input_unavailable", "配对 iPad 的 HID 通道尚未就绪。")
                }
                let file = AppPaths.run.appendingPathComponent("input-timing.json")
                try performHIDAction(action, fields, caps:caps, timing:try InputTiming.current(at:file)) { report in
                    try DispatchQueue.main.sync { try destination().sendInput(report, on:session) }
                }
                return ["performed": actionName, "device": routed ? (args["host"] as? String ?? "iphone") : "ipad"]
            }
        }
    }

}
