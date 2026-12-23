import AppKit

// Sends what happens on the interactive preview straight to the device. One held device turn
// covers a burst of events, and nothing here waits for the picture to settle: whoever is
// clicking is already watching it.
final class DirectControl {
    enum Navigation: String {
        case back, home, switcher, previousApp, nextApp
    }

    enum Event {
        case pointer(x: Int, y: Int, buttons: Int, hover: Bool)
        case scroll(x: Int, y: Int, dx: Int, dy: Int)
        case key(String)
        case navigate(Navigation)
        case swipe(x: Int, y: Int, toX: Int, toY: Int, duration: Int)
    }

    struct Target {
        let device: String
        let width: Int
        let height: Int
        let source: String
    }

    // Only successive positions with the same button mask can be coalesced.
    // Charge their request time to the 90 Hz period. Keep button transitions,
    // keys, wheel and navigation separated by a full gap after the reply.
    struct SendTiming {
        let buttons: Int?
        let started, finished: TimeInterval

        func nextStart(buttons next: Int?) -> TimeInterval {
            guard let buttons, buttons == next else { return finished + 0.011 }
            return max(finished, started + PreviewClock.period)
        }
    }

    private let path: String
    private let report: @MainActor (String?) -> Void
    private let queue = DispatchQueue(label:"deviceuse.direct-control")
    private let lock = NSLock()
    // Guarded by lock.
    private var pending: [(Target, Event)] = []
    private var draining = false
    private var live = false
    private var stamp: UInt64 = 0
    private var blockedUntil = 0.0
    // Told on the main thread whether the device pointer can follow the mouse right now.
    // The preview hides the Mac pointer only while it can. Set once, before the first event.
    var follow: (@MainActor (Bool) -> Void)?
    // Confined to queue.
    private let clientID = UUID().uuidString
    private var clientName = ControlClient.directPrefix
    private var token: String?
    private var device: String?
    private var phone = false
    private var held: (target: Target, x: Int, y: Int, buttons: Int)?
    private var downAt = 0.0
    private var lastSend: SendTiming?
    private lazy var clock = PreviewClock()
    private var lastActivity = 0.0
    private var failed = false

    init(path: String, report: @escaping @MainActor (String?) -> Void) {
        self.path = path
        self.report = report
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func submit(_ event: Event, to target: Target) {
        lock.lock()
        // Hover opens a session too, so the device pointer follows as soon as the mouse is
        // over the picture. Another client can still take the device the moment we are idle.
        // After a refusal, wait a little before asking again on plain movement.
        if case .pointer(_,_,_,let hover) = event, hover, !live, now < blockedUntil { lock.unlock(); return }
        stamp &+= 1
        if let last = pending.last, last.0.device == target.device {
            switch (last.1, event) {
            case (.pointer(_,_,let before,_), .pointer(_,_,let after,_)) where before == after:
                pending[pending.count - 1] = (target, event)
                lock.unlock()
                return
            case (.scroll(_,_,let dx,let dy), .scroll(let x,let y,let moreX,let moreY)):
                pending[pending.count - 1] = (target, .scroll(x:x, y:y, dx:dx + moreX, dy:dy + moreY))
                lock.unlock()
                return
            default: break
            }
        }
        pending.append((target, event))
        let start = !draining
        draining = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    // The pointer left the picture or the window lost focus: hand the device back now
    // instead of waiting for the idle timer. A press in progress is left alone.
    func release() {
        queue.async {
            guard self.held == nil, self.token != nil, self.lock.withLock({ self.pending.isEmpty }) else { return }
            self.finish()
        }
    }

    // Releases any held button and returns the device to other clients.
    func stop() {
        lock.withLock { pending.removeAll(); stamp &+= 1 }
        queue.async { self.finish() }
    }

    private func drain() {
        while true {
            lock.lock()
            guard !pending.isEmpty else {
                draining = false
                lock.unlock()
                break
            }
            let (target, event) = pending.removeFirst()
            lock.unlock()
            do {
                let resumed = token != nil && held == nil
                do { try deliver(event, to:target) }
                catch let error as NSError where resumed && error.userInfo["serviceCode"] as? String == "operation_expired" {
                    // Another client asked for the device while we were idle and was given it.
                    // Only this pre-dispatch rejection is safe to retry. A missing reply after
                    // Back could otherwise pop two pages, or switch straight back to the same app.
                    forget()
                    try deliver(event, to:target)
                }
                if failed { failed = false; tell(nil) }
            } catch {
                // Moving the mouse over a busy device is not an error worth a message.
                if case .pointer(_,_,_,let hover) = event, hover { quiet() } else { fail(error) }
            }
        }
        lastActivity = now
        scheduleIdle()
    }

    private func tell(_ text: String?) {
        let report = self.report
        DispatchQueue.main.async { MainActor.assumeIsolated { report(text) } }
    }

    private func notify(_ available: Bool) {
        guard let follow else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { follow(available) } }
    }

    private func quiet() {
        lock.withLock { pending.removeAll(); blockedUntil = now + 0.7 }
        finish()
        notify(false)
    }

    private func fail(_ error: Error) {
        lock.withLock { pending.removeAll(); blockedUntil = now + 0.7 }
        finish()
        failed = true
        notify(false)
        tell(error.localizedDescription)
    }

    private func envelope(_ id: String) -> [String:Any] {
        ["device":id, "clientID":clientID, "clientName":clientName]
    }

    private func send(_ arguments: [String:Any], _ target: Target, tool: String = "direct_input") throws {
        var fields = arguments
        fields["viewWidth"] = target.width
        fields["viewHeight"] = target.height
        var request = envelope(target.device)
        request["tool"] = tool
        request["arguments"] = fields
        request["operationID"] = token
        let buttons = arguments["buttons"] as? Int
        if let lastSend {
            let next = lastSend.nextStart(buttons:buttons)
            if buttons != nil && buttons == lastSend.buttons {
                clock.wait(until:next)
            } else {
                let gap = next - now
                if gap > 0 { Thread.sleep(forTimeInterval:gap) }
            }
        }
        let started = now
        let reply = try PreviewStream.command("device_tool", args:request, path:path, timeoutSeconds:6)
        lastSend = SendTiming(buttons:buttons, started:started, finished:now)
        if reply["screenChanged"] as? Bool == true {
            throw NSError(domain:"iPadUsePreview",code:4,userInfo:[NSLocalizedDescriptionKey:L("画面尺寸已变化，请按新画面重新操作。","The screen size changed. Try again on the new picture.")])
        }
    }

    private func pointer(_ x: Int, _ y: Int, _ buttons: Int, _ target: Target) throws {
        var fields: [String:Any] = ["kind":"pointer", "x":x, "y":y, "buttons":buttons]
        // Supply the last delivered point, never an unsent mouse event. Coalescing can
        // otherwise turn the start of a swipe into a single large jump after switch-in.
        if phone, buttons == 1, let held, held.buttons == 1, now - downAt < 0.15,
           held.target.device == target.device, held.target.width == target.width, held.target.height == target.height {
            fields["dragFrom"] = ["x":held.x, "y":held.y]
        }
        try send(fields, target)
    }

    // While positioning the pointer the mouse may have already moved. Only consume
    // the adjacent held sample, never a release, a different target or a later event.
    private func queuedSwipe(from x: Int, _ y: Int, on target: Target) -> (Int,Int)? {
        lock.withLock {
            guard let (next,event) = pending.first, next.device == target.device,
                  next.width == target.width, next.height == target.height,
                  case let .pointer(tx,ty,1,false) = event,
                  abs(tx-x) > 19, abs(tx-x) >= 2 * abs(ty-y) else { return nil }
            pending.removeFirst()
            return (tx,ty)
        }
    }

    private func deliver(_ event: Event, to target: Target) throws {
        if token != nil, device != target.device { finish() }
        if token == nil {
            clientName = ControlClient.directPrefix + " · " + target.source
            let begun = try PreviewStream.command("begin_device_operation", args:envelope(target.device), path:path, timeoutSeconds:20)
            guard let id = begun["operationID"] as? String else {
                throw NSError(domain:"iPadUsePreview", code:3, userInfo:[NSLocalizedDescriptionKey:L("设备未接受直接操作。","The device did not accept direct control.")])
            }
            token = id
            device = target.device
            phone = begun["family"] as? String == "iphone"
            lock.withLock { live = true }
            notify(true)
        }
        switch event {
        case .navigate(let action):
            guard held == nil else { return }
            try send(["kind":"navigation", "action":action.rawValue], target)
        case .swipe(let x, let y, let tx, let ty, let duration):
            guard held == nil else { return }
            // One complete stroke in the current turn, including the button-up.
            try send(["x":x,"y":y,"toX":tx,"toY":ty,"duration":duration,
                      "settle":false,"screenshot":false],target,tool:"drag")
        case .key(let name):
            try send(["kind":"key", "key":name], target)
        case .scroll(let x, let y, let dx, let dy):
            try send(["kind":"scroll", "x":x, "y":y, "dx":dx, "dy":dy], target)
        case .pointer(let x, let y, let buttons, _):
            let before = held?.buttons ?? 0
            if buttons != 0 && before == 0 {
                // The device needs to see the pointer arrive before the button goes down.
                try pointer(x, y, 0, target)
                Thread.sleep(forTimeInterval:0.04)
                downAt = now
                if phone, buttons == 1, let (tx,ty) = queuedSwipe(from:x,y,on:target) {
                    try send(["kind":"pointer","x":tx,"y":ty,"buttons":1,
                              "dragFrom":["x":x,"y":y,"press":true]],target)
                    held = (target,tx,ty,1)
                    return
                }
            } else if buttons == 0 && before != 0 {
                let wait = downAt + 0.03 - now
                if wait > 0 { Thread.sleep(forTimeInterval:wait) }
            }
            try pointer(x, y, buttons, target)
            held = buttons == 0 ? nil : (target:target, x:x, y:y, buttons:buttons)
            if buttons == 0 && before != 0 {
                Thread.sleep(forTimeInterval:0.03)
                try pointer(x, y, 0, target)
            }
        }
    }

    private func scheduleIdle() {
        let mark = lock.withLock { stamp }
        queue.asyncAfter(deadline:.now() + 0.8) { self.idle(mark) }
    }

    private func idle(_ mark: UInt64) {
        guard lock.withLock({ stamp == mark && !draining }) else { return }
        if let held {
            // Still pressed and not moving: repeat the state so the service knows we are here.
            do { try pointer(held.x, held.y, held.buttons, held.target) }
            catch { fail(error); return }
            scheduleIdle()
            return
        }
        guard token != nil else { return }
        if now - lastActivity >= 2.4 { finish() } else { scheduleIdle() }
    }

    private func forget() {
        token = nil
        lastSend = nil
        device = nil
        held = nil
        lock.withLock { live = false }
    }

    private func finish() {
        if let held { try? pointer(held.x, held.y, 0, held.target) }
        held = nil
        if let id = device, token != nil {
            var request = envelope(id)
            request["operationID"] = token
            _ = try? PreviewStream.command("end_device_operation", args:request, path:path, timeoutSeconds:5)
        }
        token = nil
        lastSend = nil
        device = nil
        lock.withLock { live = false }
    }
}
