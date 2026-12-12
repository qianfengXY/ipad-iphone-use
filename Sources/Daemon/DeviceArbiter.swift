import Foundation

struct DeviceCaller {
    let id: String
    let name: String
    let keepsLease: Bool

    init() {
        id = UUID().uuidString
        name = "本地客户端"
        keepsLease = false
    }

    init(_ envelope: Object) throws {
        if let id = envelope["clientID"] as? String, !id.isEmpty, id.utf8.count <= 128 {
            self.id = id
            let name = envelope["clientName"] as? String ?? "本地客户端"
            self.name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
            keepsLease = true
        } else if envelope["clientID"] == nil {
            id = UUID().uuidString
            name = "本地客户端"
            keepsLease = false
        } else { throw ServiceError("invalid_client", "客户端标识无效。") }
    }
}

// One physical transmitter. A transaction spans all of a client's subrequests; readers never enter this queue.
final class DeviceArbiter {
    struct Turn {
        let id: String
        let device: String
        let caller: DeviceCaller
        let queueMs: Int
    }
    private struct Lease {
        let caller: DeviceCaller
        var until: Double
    }
    private struct Reservation {
        let turn: Turn
        var until: Double
        var running: Bool
    }
    private let condition = NSCondition()
    private var leases: [String:Lease] = [:]
    private var waiting: [Turn] = []
    private var slot: Reservation?
    private let pauseMarker: URL?
    private var paused: Bool
    private var pauseGeneration: UInt64 = 0
    private var lastDevice: String?
    private var quantumEnd = 0.0
    private let idleSeconds: Double
    private let transactionSeconds: Double
    private let quantumSeconds: Double
    init(idleSeconds: Double = 4, transactionSeconds: Double = 20, quantumSeconds: Double = 0.35, pauseMarker: URL? = nil) {
        self.pauseMarker = pauseMarker
        paused = pauseMarker.map { FileManager.default.fileExists(atPath:$0.path) } ?? false
        self.idleSeconds = idleSeconds
        self.transactionSeconds = transactionSeconds
        self.quantumSeconds = quantumSeconds
    }
    private var pausedError: ServiceError {
        ServiceError("control_paused","控制已暂停，请在 Mac 菜单中恢复控制。")
    }
    private var state: Object {
        ["paused":paused,"draining":paused && slot?.running == true]
    }
    func controlState() -> Object {
        condition.lock(); defer { condition.unlock() }
        return state
    }
    func setPaused(_ value: Bool) throws -> Object {
        condition.lock(); defer { condition.unlock() }
        guard paused != value else { return state }
        if !value && slot?.running == true {
            throw ServiceError("control_draining","当前操作正在收尾，完成后可恢复控制。")
        }
        if let marker = pauseMarker {
            if value {
                try Data().write(to:marker,options:.atomic)
            } else {
                do { try FileManager.default.removeItem(at:marker) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { }
            }
        }
        paused = value
        if value {
            pauseGeneration &+= 1
            waiting.removeAll()
            if slot?.running == false { slot = nil }
            leases = leases.filter { $0.key == slot?.turn.device }
        }
        condition.broadcast()
        return state
    }
    func checkControl() throws {
        condition.lock(); defer { condition.unlock() }
        if paused { throw pausedError }
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private func expire() {
        if let s = slot, !s.running, s.until <= now {
            slot = nil
            if !waiting.contains(where:{ $0.device == s.turn.device }) { leases[s.turn.device] = nil }
            condition.broadcast()
        }
        leases = leases.filter { device, lease in
            lease.until > now || slot?.turn.device == device || waiting.contains(where: { $0.device == device })
        }
    }
    func ownership(_ device: String) -> Object {
        condition.lock(); defer { condition.unlock() }
        expire()
        guard let lease = leases[device] else { return [:] }
        return details(device, lease)
    }
    private func details(_ device: String, _ lease: Lease) -> Object {
        let timeout = slot?.turn.device == device ? transactionSeconds : idleSeconds
        return ["owner":lease.caller.name,"idleTimeoutMs":Int(timeout * 1000),
                "retryAfterMs":max(1,Int((lease.until-now)*1000))]
    }
    private func next(at time: Double) -> String? {
        if time < quantumEnd, let lastDevice {
            // Within a slice, serve this device's own FIFO. Leave the slice open for a short burst.
            return waiting.first(where:{ $0.device == lastDevice })?.id
        }
        return waiting.first?.id
    }
    func acquire(_ device: String, caller: DeviceCaller, deadline: Double = 90) throws -> Turn {
        condition.lock(); defer { condition.unlock() }
        expire()
        if paused { throw pausedError }
        let generation = pauseGeneration
        if let lease = leases[device], lease.caller.id != caller.id {
            throw ServiceError("device_busy", "设备正由「\(lease.caller.name)」操作。", details:details(device,lease))
        }
        let turn = Turn(id:UUID().uuidString,device:device,caller:caller,queueMs:0)
        let start = now
        leases[device] = Lease(caller:caller,until:start+idleSeconds)
        waiting.append(turn)
        while true {
            if paused || generation != pauseGeneration { throw pausedError }
            expire()
            let time = now
            if slot == nil && next(at:time) == turn.id {
                waiting.removeAll { $0.id == turn.id }
                if lastDevice != device { quantumEnd = time + quantumSeconds }
                lastDevice = device
                let acquired = Turn(id:turn.id,device:device,caller:caller,queueMs:Int((time-start)*1000))
                leases[device] = Lease(caller:caller,until:time+transactionSeconds)
                slot = Reservation(turn:acquired,until:time+transactionSeconds,running:true)
                return acquired
            }
            if time-start >= deadline {
                waiting.removeAll { $0.id == turn.id }
                if slot?.turn.device != device && !waiting.contains(where: { $0.device == device }) { leases[device] = nil }
                condition.broadcast()
                throw ServiceError("device_queue_timeout","等待输入通道超时，未发送此请求。")
            }
            _ = condition.wait(until:Date().addingTimeInterval(min(0.12,deadline-(time-start))))
        }
    }
    func didSwitch(_ turn: Turn) {
        condition.lock(); defer { condition.unlock() }
        if slot?.turn.id == turn.id { quantumEnd = now + quantumSeconds }
    }
    func continueTurn(_ token: String, device: String, caller: DeviceCaller) throws -> Turn {
        condition.lock(); defer { condition.unlock() }
        expire()
        if paused { throw pausedError }
        guard var s = slot, s.turn.id == token, s.turn.device == device, s.turn.caller.id == caller.id, !s.running else {
            throw ServiceError("operation_expired","当前请求与设备的操作会话不匹配或会话已过期。")
        }
        s.running = true
        slot = s
        return s.turn
    }
    func finish(_ turn: Turn, keep: Bool = false, retainLease: Bool = true) {
        condition.lock(); defer { condition.unlock() }
        guard var s = slot, s.turn.id == turn.id else { return }
        if keep && !paused {
            s.running = false
            s.until = now+transactionSeconds
            slot = s
            leases[turn.device] = Lease(caller:turn.caller,until:s.until)
        } else {
            slot = nil
            let queued = waiting.contains(where:{ $0.device == turn.device })
            leases[turn.device] = !paused && (queued || (retainLease && turn.caller.keepsLease)) ? Lease(caller:turn.caller,until:now+idleSeconds) : nil
        }
        condition.broadcast()
    }
    // Idle host restoration and administrative changes must not split a multi-RPC batch.
    func withIdleSlot(whilePaused: Bool = false, _ body: () throws -> Void) rethrows -> Bool {
        condition.lock(); expire()
        if (paused && !whilePaused) || slot != nil || !waiting.isEmpty { condition.unlock(); return false }
        let caller = DeviceCaller()
        let turn = Turn(id:UUID().uuidString,device:"",caller:caller,queueMs:0)
        slot = Reservation(turn:turn,until:now,running:true)
        condition.unlock()
        defer { finish(turn) }
        try body()
        return true
    }
}
