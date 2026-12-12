import Foundation

struct InputHost: RawRepresentable, Hashable {
    let rawValue: String
    static let ipad = InputHost(rawValue:"ipad")!
    static let iphone = InputHost(rawValue:"iphone")!

    init?(rawValue: String) {
        let isID = rawValue.utf8.count == 24 && rawValue.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        guard rawValue == "ipad" || rawValue == "iphone" || isID else { return nil }
        self.rawValue = rawValue
    }

    static func parse(_ value: Any?) throws -> InputHost {
        guard let value else { return .ipad }
        guard let text = value as? String, let host = Self(rawValue: text), host == .ipad || host == .iphone else {
            throw ServiceError("invalid_device", "device 只能是 ipad 或 iphone。")
        }
        return host
    }
}

protocol HostLinks {
    func check(_ host: InputHost) throws
    func quiet(_ host: InputHost) throws
    func checkParkingSupport() throws
    func finishParking(_ host: InputHost) throws
    func close(_ host: InputHost) throws
    func open(_ host: InputHost) throws
    func verify(_ host: InputHost) throws
}

// The caller holds the request gate across the transition, the entire action/batch and its screenshot.
final class HostSwitch {
    private let links: HostLinks
    private let capture: (InputHost) throws -> Void
    private let onActiveChange: (InputHost?) -> Void
    private(set) var active: InputHost? = .ipad {
        didSet { onActiveChange(active) }
    }
    private(set) var last = "默认 iPad"

    init(links: HostLinks, onActiveChange: @escaping (InputHost?) -> Void = { _ in }, capture: @escaping (InputHost) throws -> Void) {
        self.onActiveChange = onActiveChange
        self.links = links
        self.capture = capture
    }

    // The writer is authoritative after a daemon restart or a lost IPC reply.
    private(set) var isParked = false

    func observeActive(_ host: InputHost) {
        isParked = false
        recoverySource = host
        active = host
    }

    func confirmNoActiveHost() {
        isParked = true
        active = nil
        last = "所有输入通道已释放"
    }

    func parkForRemoval(_ host: InputHost) throws {
        guard active == host else {
            if isParked || active != nil { return }
            throw ServiceError("host_busy","输入端状态仍待核实。")
        }
        try links.checkParkingSupport()
        recoverySource = host
        active = nil
        do {
            try links.quiet(host)
            try links.close(host)
            try links.finishParking(host)
            confirmNoActiveHost()
        } catch {
            let original = error
            do { try bringUp(host) } catch { throw ServiceError("rollback_failed","释放失败，原主机也未能恢复。") }
            throw original
        }
    }

    private var recoverySource: InputHost = .iphone
    func requireRecovery(from source: InputHost? = nil) {
        isParked = false
        recoverySource = source ?? active.flatMap { $0 == .ipad ? nil : $0 } ?? .iphone
        active = nil
    }

    private func bringUp(_ host: InputHost) throws {
        try links.open(host)
        try links.verify(host)
        try capture(host)
        isParked = false
        active = host
    }

    func select(_ target: InputHost) throws {
        if active == target { return }
        if isParked {
            try links.check(target)
            do {
                try bringUp(target)
            } catch {
                let original = error
                requireRecovery(from: target)
                try links.quiet(target)
                try links.close(target)
                try links.finishParking(target)
                confirmNoActiveHost()
                throw original
            }
            last = "已打开并核实所选设备"
            return
        }
        guard let old = active else {
            guard target == .ipad else { throw ServiceError("ipad_recovery", "正在恢复 iPad，手机输入暂停。") }
            // A lost reply can leave either target selected in the worker.
            if recoverySource != .ipad {
                try links.quiet(recoverySource)
                try links.close(recoverySource)
            }
            try bringUp(.ipad)
            last = "iPad 已恢复"
            return
        }
        // Check both system bonds and transport capabilities before touching the working host.
        do {
            if target != .ipad { try links.check(old) }
            try links.check(target)
        } catch {
            last = "主机预检失败。\(error.localizedDescription)"
            throw error
        }
        recoverySource = old
        active = nil
        var targetTouched = false
        do {
            try links.quiet(old)
            try links.close(old)
            targetTouched = true
            recoverySource = target
            try bringUp(target)
            last = "\(old.rawValue) → \(target.rawValue) 已通过写入核对"
        } catch {
            let failure = error.localizedDescription
            active = nil
            do {
                if targetTouched {
                    try links.quiet(target)
                    try links.close(target)
                }
                recoverySource = old
                try bringUp(old)
            } catch {
                last = "切换失败：\(failure)。恢复 \(old.rawValue) 失败：\(error.localizedDescription)"
                throw ServiceError("rollback_failed", last)
            }
            last = "切换失败：\(failure)。已恢复 \(old.rawValue)"
            throw ServiceError("switch_failed", last)
        }
    }
}

// A queued timer may survive cancellation while another request owns the gate.
struct HostIdlePolicy {
    private(set) var generation: UInt64 = 0

    mutating func arm(for host: InputHost?, idleSeconds: Int, recovering: Bool, defaultHost: InputHost = .ipad) -> (UInt64, Int)? {
        generation &+= 1
        guard host != defaultHost else { return nil }
        return (generation, recovering || host == nil ? 5 : idleSeconds)
    }
}
