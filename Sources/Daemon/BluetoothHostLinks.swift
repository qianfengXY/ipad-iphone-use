import Foundation

struct BluetoothHostLinks: HostLinks {
    let client: HIDClient

    private func command(_ name: String, _ host: InputHost) throws -> Object {
        try client.writerCommand(name, ["host": host.rawValue])
    }

    func check(_ host: InputHost) throws {
        let listener = client.primaryStatus()
        guard listener["hostSwitchVersion"] as? Int == 1 else { throw ServiceError("host_version", "发布端未支持双主机协议。") }
        if host != .ipad && host != .iphone {
            guard listener["registryHostVersion"] as? Int == 1,
                  try command("host_status",.ipad)["registryHostVersion"] as? Int == 1 else {
                throw ServiceError("host_version","当前写入服务仅支持原始主机，请先安装支持多台登记设备的版本。")
            }
        }
        let state = try command("host_check", host)
        guard state["hostSwitchVersion"] as? Int == 1 else {
            throw ServiceError("host_version", "发布端和写入端均须支持双主机协议。")
        }
        if host != .ipad {
            guard let id = state["usbID"] as? String else { throw ServiceError("usb_identity", "目标尚未登记 USB 身份。") }
            let family = state["family"] as? String ?? (host == .iphone ? "iphone" : "")
            let matches = try WiredDevice.connected().filter {
                $0.name.lowercased().hasPrefix(family) && !$0.serial.isEmpty && wiredUSBIdentity($0.serial) == id
            }
            guard !family.isEmpty, matches.count == 1 else { throw ServiceError("usb_identity", "当前不能唯一核实所选设备的有线身份。") }
            if state["activeHost"] as? String == "ipad", listener["connected"] as? Bool != true,
               try command("host_status", .ipad)["connected"] as? Bool != true {
                throw ServiceError("ipad_unavailable","切换前的 iPad 可写会话尚未就绪。")
            }
        }
    }

    func checkParkingSupport() throws {
        guard try command("host_status", .ipad)["registryHostVersion"] as? Int == 1 else {
            throw ServiceError("host_version","当前写入端未支持清空最后一台活动设备。")
        }
    }

    func finishParking(_ host: InputHost) throws {
        let result = try command("host_park",host)
        guard result["activeHost"] as? String == "none", result["quiet"] as? Bool == true else {
            throw ServiceError("host_busy","写入端未能确认所有通道已释放。")
        }
    }

    func quiet(_ host: InputHost) throws {
        if host == .ipad { _ = try client.listenerCommand("host_quiet") }
        _ = try command("host_quiet", host)
    }

    func close(_ host: InputHost) throws {
        if host == .ipad { _ = try client.listenerCommand("host_close") }
        _ = try command("host_close", host)
        let end = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let listener = host == .ipad ? try client.listenerCommand("status") : [:]
            let done = try command("host_status", host)["detached"] as? Bool == true
            if done && listener["control"] as? Bool != true && listener["interrupt"] as? Bool != true { return }
            Thread.sleep(forTimeInterval: 0.08)
        } while ProcessInfo.processInfo.systemUptime < end
        throw ServiceError("detach_timeout", "\(host.rawValue) 的旧通道在 5 秒内未确认释放。")
    }

    func open(_ host: InputHost) throws {
        if host == .ipad { _ = try client.listenerCommand("host_resume") }
        _ = try command("host_open", host)
    }

    func verify(_ host: InputHost) throws {
        let end = ProcessInfo.processInfo.systemUptime + 16
        var latest = ""
        repeat {
            if host == .ipad, try client.listenerCommand("status")["connected"] as? Bool == true {
                _ = try client.listenerCommand("host_verify")
                return
            }
            let s = try command("host_status", host)
            if s["connected"] as? Bool == true, s["control"] as? Bool == true, s["interrupt"] as? Bool == true {
                _ = try command("host_verify", host)
                return
            }
            if let result = s["lastReconnect"] as? Object { latest = result["result"] as? String ?? "" }
            Thread.sleep(forTimeInterval: 0.10)
        } while ProcessInfo.processInfo.systemUptime < end
        throw ServiceError("verify_timeout", "\(host.rawValue) 的控制、中断及中性报告写入在 16 秒内未就绪。\(latest)")
    }
}
