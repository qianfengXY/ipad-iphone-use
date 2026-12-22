import Foundation

struct DeviceCaller {
    let id: String
    let name: String
    let keepsLease: Bool
    private(set) var isInputCheck = false
    private(set) var isDirectControl = false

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
            isInputCheck = envelope["_inputCheck"] as? Bool == true
            isDirectControl = envelope["_directControl"] as? Bool == true
        } else if envelope["clientID"] == nil {
            id = UUID().uuidString
            name = "本地客户端"
            keepsLease = false
        } else { throw ServiceError("invalid_client", "客户端标识无效。") }
    }
}

// The physical transmitter and local Mac have independent queues, under one pause and lease lock.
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
    // Display only. Never retain caller IDs here or consult this history for ownership.
    private var displaySessions: [String:(name: String, until: Double)] = [:]
    private let displaySeconds: Double
    // What the interactive preview last did on each device. A direct session gives the device
    // up as soon as another client asks, unless a button is down or input has only just stopped.
    private var directs: [String:(held: Bool, at: Double)] = [:]
    private let yieldSeconds: Double
    private let uptime: () -> Double
    private final class Lane {
        var waiting: [Turn] = []
        var slot: Reservation?
        var lastDevice: String?
        var quantumEnd = 0.0
        func next(at time: Double) -> String? {
            if time < quantumEnd, let lastDevice {
                return waiting.first(where: { $0.device == lastDevice })?.id
            }
            return waiting.first?.id
        }
    }
    private let transmitter = Lane()
    private let desktop = Lane()
    private func lane(_ device: String) -> Lane { device == "mac" ? desktop : transmitter }
    private var running: Bool { transmitter.slot?.running == true || desktop.slot?.running == true }
    private let pauseMarker: URL?
    private var paused: Bool
    private var pauseGeneration: UInt64 = 0
    private let idleSeconds: Double
    private let transactionSeconds: Double
    private let quantumSeconds: Double
    init(idleSeconds: Double = 4, transactionSeconds: Double = 20, quantumSeconds: Double = 0.35,
         pauseMarker: URL? = nil, displaySeconds: Double = 120, yieldSeconds: Double = 0.3,
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.displaySeconds = displaySeconds
        self.yieldSeconds = yieldSeconds
        self.uptime = uptime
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
        ["paused":paused,"draining":paused && running]
    }
    func controlState() -> Object {
        condition.lock(); defer { condition.unlock() }
        return state
    }
    func setPaused(_ value: Bool) throws -> Object {
        condition.lock(); defer { condition.unlock() }
        guard paused != value else { return state }
        if !value && running {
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
            displaySessions.removeAll()
            for input in [transmitter, desktop] {
                input.waiting.removeAll()
                if input.slot?.running == false { input.slot = nil }
            }
            leases = leases.filter { $0.key == lane($0.key).slot?.turn.device }
        }
        condition.broadcast()
        return state
    }
    func checkControl() throws {
        condition.lock(); defer { condition.unlock() }
        if paused { throw pausedError }
    }
    private var now: Double { uptime() }

    func noteDirect(_ device: String, held: Bool?) {
        condition.lock(); defer { condition.unlock() }
        directs[device] = (held ?? directs[device]?.held ?? false, now)
    }
    // A held state the preview stopped repeating is stale: the service has released the button.
    private func directHeld(_ device: String) -> Bool {
        guard let state = directs[device] else { return false }
        return state.held && now - state.at <= 3
    }
    // Call with the lock held. Ends an idle direct session in favour of a waiting client.
    private func yieldDirect(_ device: String) -> Bool {
        let input = lane(device)
        if let slot = input.slot, slot.turn.device == device {
            guard !slot.running, slot.turn.caller.isDirectControl else { return false }
        }
        guard !directHeld(device), now - (directs[device]?.at ?? 0) >= yieldSeconds else { return false }
        if input.slot?.turn.device == device { input.slot = nil }
        leases[device] = nil
        directs[device] = nil
        condition.broadcast()
        return true
    }
    private func expire() {
        for input in [transmitter, desktop] {
            if let s = input.slot, !s.running, s.until <= now {
                input.slot = nil
                if !input.waiting.contains(where:{ $0.device == s.turn.device }) { leases[s.turn.device] = nil }
                condition.broadcast()
            }
        }
        leases = leases.filter { device, lease in
            let input = lane(device)
            return lease.until > now || input.slot?.turn.device == device || input.waiting.contains(where: { $0.device == device })
        }
    }
    // One consistent, read-only view of the input slot and all device leases. No client
    // tokens, command arguments, or typed text are included in the preview protocol.
    func previewActivity() -> Object {
        condition.lock()
        defer { condition.unlock() }
        expire()
        var clients: Object = [:]
        for (id, lease) in leases {
            if lease.caller.isInputCheck {
                clients[id] = ["phase":"checking", "name":""]
                continue
            }
            let phase: String
            if let slot = lane(id).slot, slot.turn.device == id {
                phase = slot.running ? "running" : "reserved"
            } else if lane(id).waiting.contains(where: { $0.device == id }) {
                phase = "queued"
            } else {
                phase = "recent"
            }
            var row: Object = ["name":lease.caller.name, "phase":phase]
            if lease.caller.isDirectControl { row["direct"] = true }
            clients[id] = row
        }
        var result = state
        result["clients"] = clients
        let time = now
        displaySessions = displaySessions.filter { $0.value.until > time }
        if !displaySessions.isEmpty { result["waiting"] = displaySessions.mapValues { $0.name } }
        return result
    }

    func ownership(_ device: String) -> Object {
        condition.lock(); defer { condition.unlock() }
        expire()
        guard let lease = leases[device] else { return [:] }
        return details(device, lease)
    }
    private func details(_ device: String, _ lease: Lease) -> Object {
        if lease.caller.isInputCheck { return ["checkingInput":true, "retryAfterMs":250] }
        let timeout = lane(device).slot?.turn.device == device ? transactionSeconds : idleSeconds
        return ["owner":lease.caller.name,"idleTimeoutMs":Int(timeout * 1000),
                "retryAfterMs":max(1,Int((lease.until-now)*1000))]
    }
    func acquire(_ device: String, caller: DeviceCaller, deadline: Double = 90) throws -> Turn {
        condition.lock(); defer { condition.unlock() }
        expire()
        if paused { throw pausedError }
        let generation = pauseGeneration
        if !caller.isDirectControl {
            // Wait out the last few hundred milliseconds of direct input rather than refusing.
            let entered = now
            while let lease = leases[device], lease.caller.id != caller.id, lease.caller.isDirectControl {
                if yieldDirect(device) { break }
                guard now - entered < 1, !directHeld(device) else { break }
                _ = condition.wait(until:Date().addingTimeInterval(0.05))
                expire()
                if paused || generation != pauseGeneration { throw pausedError }
            }
        }
        if let lease = leases[device], lease.caller.id != caller.id {
            if lease.caller.isInputCheck {
                throw ServiceError("device_busy","设备正在检查输入连接，请稍后再试。",details:details(device,lease))
            }
            throw ServiceError("device_busy", "设备正由「\(lease.caller.name)」操作。", details:details(device,lease))
        }
        let turn = Turn(id:UUID().uuidString,device:device,caller:caller,queueMs:0)
        let start = now
        leases[device] = Lease(caller:caller,until:start+idleSeconds)
        let input = lane(device)
        input.waiting.append(turn)
        while true {
            if paused || generation != pauseGeneration { throw pausedError }
            expire()
            let time = now
            if input.slot == nil && input.next(at:time) == turn.id {
                input.waiting.removeAll { $0.id == turn.id }
                if input.lastDevice != device { input.quantumEnd = time + quantumSeconds }
                input.lastDevice = device
                let acquired = Turn(id:turn.id,device:device,caller:caller,queueMs:Int((time-start)*1000))
                leases[device] = Lease(caller:caller,until:time+transactionSeconds)
                if !caller.isInputCheck { displaySessions[device] = nil }
                input.slot = Reservation(turn:acquired,until:time+transactionSeconds,running:true)
                return acquired
            }
            if time-start >= deadline {
                input.waiting.removeAll { $0.id == turn.id }
                if input.slot?.turn.device != device && !input.waiting.contains(where: { $0.device == device }) { leases[device] = nil }
                condition.broadcast()
                throw ServiceError("device_queue_timeout","等待输入通道超时，未发送此请求。")
            }
            _ = condition.wait(until:Date().addingTimeInterval(min(0.12,deadline-(time-start))))
        }
    }
    func didSwitch(_ turn: Turn) {
        condition.lock(); defer { condition.unlock() }
        if transmitter.slot?.turn.id == turn.id { transmitter.quantumEnd = now + quantumSeconds }
    }
    func continueTurn(_ token: String, device: String, caller: DeviceCaller) throws -> Turn {
        condition.lock(); defer { condition.unlock() }
        expire()
        if paused { throw pausedError }
        let input = lane(device)
        guard var s = input.slot, s.turn.id == token, s.turn.device == device, s.turn.caller.id == caller.id, !s.running else {
            throw ServiceError("operation_expired","当前请求与设备的操作会话不匹配或会话已过期。")
        }
        s.running = true
        input.slot = s
        return s.turn
    }
    func finish(_ turn: Turn, keep: Bool = false, retainLease: Bool = true) {
        condition.lock(); defer { condition.unlock() }
        let input = lane(turn.device)
        guard var s = input.slot, s.turn.id == turn.id else { return }
        if keep && !paused {
            s.running = false
            s.until = now+transactionSeconds
            input.slot = s
            leases[turn.device] = Lease(caller:turn.caller,until:s.until)
        } else {
            input.slot = nil
            let remember = retainLease && turn.caller.keepsLease && !turn.caller.isInputCheck
            if !paused && remember && displaySeconds > 0 {
                displaySessions[turn.device] = (turn.caller.name, now + displaySeconds)
            }
            let queued = input.waiting.contains(where:{ $0.device == turn.device })
            // DirectControl already waited for idle before ending its reserved turn.
            let keepOwner = queued || (remember && !turn.caller.isDirectControl)
            leases[turn.device] = !paused && keepOwner ? Lease(caller:turn.caller,until:now+idleSeconds) : nil
        }
        condition.broadcast()
    }
    // Idle host restoration and administrative changes must not split a multi-RPC batch.
    func withIdleSlot(whilePaused: Bool = false, _ body: () throws -> Void) rethrows -> Bool {
        condition.lock(); expire()
        if (paused && !whilePaused) || transmitter.slot != nil || !transmitter.waiting.isEmpty { condition.unlock(); return false }
        let caller = DeviceCaller()
        let turn = Turn(id:UUID().uuidString,device:"",caller:caller,queueMs:0)
        transmitter.slot = Reservation(turn:turn,until:now,running:true)
        condition.unlock()
        defer { finish(turn) }
        try body()
        return true
    }
}
