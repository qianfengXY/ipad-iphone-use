import CoreFoundation
import Foundation

// The acceptance runner can change timings between trials without replacing the live HID connection.
struct InputTiming: Decodable {
    let downMs: Int
    let upMs: Int
    let clickMs: Int

    static let standard = InputTiming(downMs: 12, upMs: 9, clickMs: 15)

    static func current(at path: URL) throws -> InputTiming {
        let timing: InputTiming
        do {
            timing = try JSONDecoder().decode(InputTiming.self, from: Data(contentsOf: path))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return standard
        } catch {
            throw ServiceError("invalid_timing", "无法读取输入时序配置。")
        }
        guard (0...1000).contains(timing.downMs), (0...1000).contains(timing.upMs),
              (0...1000).contains(timing.clickMs) else {
            throw ServiceError("invalid_timing", "输入时序必须为 0 至 1000 毫秒。")
        }
        return timing
    }
}

private func absoluteReport(x: UInt16, y: UInt16, buttons: UInt8 = 0) -> [UInt8] {
    [0xa1, 3, buttons, UInt8(truncatingIfNeeded: x), UInt8(x >> 8),
     UInt8(truncatingIfNeeded: y), UInt8(y >> 8)]
}

private struct PointerSurface {
    let width: Int
    let height: Int

    init(_ args: Object) throws {
        guard let w = args["screenWidth"] as? Int, let h = args["screenHeight"] as? Int, w > 1, h > 1 else {
            throw ServiceError("invalid_argument", "需要有线截图的原生分辨率。")
        }
        width = w
        height = h
    }

    func point(_ args: Object, x: String = "x", y: String = "y") throws -> CGPoint {
        func coordinate(_ value: Any?, limit: Int) throws -> Double {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let pixel = Int(exactly: n.doubleValue), (0..<limit).contains(pixel) else {
                throw ServiceError("invalid_argument", "坐标超出当前有线截图的像素范围。")
            }
            return Double(pixel)
        }
        return try CGPoint(x: coordinate(args[x], limit: width), y: coordinate(args[y], limit: height))
    }

    func report(_ point: CGPoint, buttons: UInt8 = 0) -> [UInt8] {
        absoluteReport(x: UInt16((point.x * 32767 / Double(width - 1)).rounded()),
                       y: UInt16((point.y * 32767 / Double(height - 1)).rounded()), buttons: buttons)
    }
}

// On iPhone a large first jump can move the pointer without starting a swipe.
// Stay on the requested line and spend part of the existing duration on the lead-in.
private struct PhoneDragLead {
    let offset: CGPoint
    let steps: Int
    // Up to 18 held reports in the first 5 ms. These bounds were checked on
    // an iPhone 16 Pro. Return to the normal cadence for the rest of the line.
    var seconds: Double { 0.005 * Double(steps) / 18 }

    init?(from start: CGPoint, to end: CGPoint, duration: Double?) {
        let dx = end.x - start.x, dy = end.y - start.y
        guard abs(dx) > 19, abs(dx) >= 2 * abs(dy) else { return nil }
        let length = hypot(dx,dy)
        let distance: Double
        if let duration {
            // Do not accelerate fine adjustments or crowd very short gestures.
            guard length >= 400, duration >= 0.12 else { return nil }
            distance = min(342, length * 0.45)
        } else {
            // A live preview can only interpolate as far as the latest mouse event.
            distance = min(342, length)
        }
        offset = CGPoint(x:dx * distance / length, y:dy * distance / length)
        steps = Int(ceil(distance / 19))
    }

    func emit(from start: CGPoint, send: (CGPoint) throws -> Void) throws {
        let origin = ProcessInfo.processInfo.systemUptime
        for i in 1...steps {
            let fraction = Double(i) / Double(steps)
            let wait = origin + seconds * fraction - ProcessInfo.processInfo.systemUptime
            if wait > 0 { Thread.sleep(forTimeInterval:wait) }
            let point = CGPoint(x:start.x + offset.x * fraction, y:start.y + offset.y * fraction)
            try send(point)
        }
    }
}

// Emit every waypoint with the button held, distributing time by distance in screenshot pixels.
private func traceDrag(from start: CGPoint, through stops: [CGPoint], seconds: Double, easing: Bool,
                       emit: (CGPoint) throws -> Void) throws {
    var previous = start
    let lengths = stops.map { point -> Double in
        defer { previous = point }
        return hypot(point.x - previous.x, point.y - previous.y)
    }
    let total = lengths.reduce(0, +)
    guard total > 0 else { Thread.sleep(forTimeInterval: seconds); return }
    let corners = max(0, lengths.filter { $0 > 0 }.count - 1)
    let dwell = corners == 0 ? 0 : min(0.16, seconds * 0.4 / Double(corners))
    let movingTime = seconds - Double(corners) * dwell
    let origin = ProcessInfo.processInfo.systemUptime
    func waitUntil(_ offset: Double) {
        let remaining = origin + offset - ProcessInfo.processInfo.systemUptime
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
    }
    var elapsed = 0.0
    previous = start
    var remainingCorners = corners
    for (end, length) in zip(stops, lengths) where length > 0 {
        let duration = movingTime * length / total
        let steps = max(1, Int(ceil(duration * 30)))
        for step in 1...steps {
            let fraction = Double(step) / Double(steps)
            waitUntil(elapsed + duration * fraction)
            let position = easing ? (1 - cos(.pi * fraction)) / 2 : fraction
            try emit(CGPoint(x: previous.x + (end.x - previous.x) * position,
                             y: previous.y + (end.y - previous.y) * position))
        }
        elapsed += duration
        if remainingCorners > 0 && dwell > 0 {
            // iPadOS coalesces pointer updates. Keep intermediate vertices visible within the requested duration.
            waitUntil(elapsed + dwell/2)
            try emit(end)
            elapsed += dwell
            waitUntil(elapsed)
            remainingCorners -= 1
        }
        previous = end
    }
}

private func primaryGesture(surface: PointerSurface, start: CGPoint, stops: [CGPoint],
                            seconds: Double, hover: Double, endPause: Double, easing: Bool = false,
                            lead: PhoneDragLead? = nil,
                            send: ([UInt8]) throws -> Void) throws {
    var position = start
    try send(surface.report(start))
    Thread.sleep(forTimeInterval: hover)
    do {
        try send(surface.report(start, buttons: 1))
        func moveHeld(_ point: CGPoint) throws {
            try send(surface.report(point, buttons:1))
            position = point
        }
        if let lead { try lead.emit(from:start,send:moveHeld) }
        let remaining = seconds - endPause - (lead?.seconds ?? 0)
        try traceDrag(from:position,through:stops,seconds:remaining,easing:easing,emit:moveHeld)
        if easing {
            let samples = max(1, Int(ceil(endPause / 0.08)))
            for _ in 0..<samples {
                Thread.sleep(forTimeInterval: endPause / Double(samples))
                try send(surface.report(position, buttons: 1))
            }
        } else if endPause > 0 { Thread.sleep(forTimeInterval: endPause) }
        try send(surface.report(position))
        // Separate the last motion and button-up across Bluetooth intervals; repeat the neutral state.
        Thread.sleep(forTimeInterval: 0.07)
        try send(surface.report(position))
    } catch {
        try? send(surface.report(position))
        throw error
    }
}

func performHIDAction(_ action: InputAction, _ args: Object, caps: Bool, timing: InputTiming,
                      send: ([UInt8]) throws -> Void) throws {
    func press(_ down: [UInt8], release: [UInt8]) throws {
        try send(down)
        Thread.sleep(forTimeInterval: Double(timing.downMs)/1000)
        do { try send(release) }
        catch {
            // A best-effort neutral report is only permitted on the original session.
            try? send(release)
            throw error
        }
        Thread.sleep(forTimeInterval: Double(timing.upMs)/1000)
    }

    switch action {
    case .key, .type, .home:
        let strokes: [KeyStroke]
        if action == .type {
            guard let text = args["text"] as? String else { throw ServiceError("invalid_argument", "需要文本。") }
            strokes = try text.utf8.map { try KeyStroke.ascii($0, capsLock: caps) }
        } else if action == .home {
            strokes = [try KeyStroke.chord("cmd+h")]
        } else {
            guard let keys = args["key"] as? String else { throw ServiceError("invalid_argument", "需要按键名称。") }
            // The paired consumer descriptor declares Volume Up and Down in report 5, bits 1 and 2.
            if let bit = ["volume_up":UInt8(2),"volume_down":UInt8(4)][keys.lowercased()] {
                guard ClassicHIDDescriptor.inputBytes[5] == 1 else {
                    throw ServiceError("unsupported_action","此连接没有可用的音量键。")
                }
                try press([0xa1,5,bit],release:[0xa1,5,0])
                return
            }
            strokes = [try KeyStroke.chord(keys)]
        }
        for (index, stroke) in strokes.enumerated() {
            do { try press(stroke.pressed, release: KeyStroke.released) }
            catch {
                throw ServiceError("input_interrupted", "已完整发送 \(index) 个按键，第 \(index + 1) 个未能确认完成。\(error.localizedDescription)")
            }
        }
    case .doubleHome, .padNavigation:
        // The paired consumer descriptor already declares AC Home in report 5, bit 0.
        // The transport supplies targetHost from the actual session, never the client.
        let phone = action == .doubleHome
        guard args["targetHost"] as? String == (phone ? "iphone" : "ipad"), ClassicHIDDescriptor.inputBytes[5] == 1 else {
            throw ServiceError("unsupported_action","此连接没有可用的主屏幕按键。")
        }
        let name = phone ? "switcher" : args["action"] as? String
        guard name == "switcher" || name == "home" else {
            throw ServiceError("invalid_argument","未知的 iPad 导航操作。")
        }
        for index in 0..<(name == "switcher" ? 2 : 1) {
            if index > 0 { Thread.sleep(forTimeInterval:0.09) }
            try press([0xa1,5,1],release:[0xa1,5,0])
        }
    case .appSwitcher:
        try AppSwitcherRoute(hasHomeButton: args["hasHomeButton"] as? Bool).requireGesture()
        // Drag the iPad's bottom indicator, pause in the middle, then release the primary button.
        let surface = try PointerSurface(args)
        // Cmd-Tab from Home restores a foreground app with a draggable Home indicator.
        // This also works when the caller starts on Home or has the Dock open.
        if args["targetHost"] as? String != "iphone" {
            try press(KeyStroke.chord("cmd+h").pressed, release: KeyStroke.released)
            Thread.sleep(forTimeInterval: 0.62)
            try press(KeyStroke.chord("cmd+tab").pressed, release: KeyStroke.released)
            Thread.sleep(forTimeInterval: 0.65)
        }
        // Start just inside the lower edge, relative to the current display.
        let inset = max(1, min(surface.width, surface.height) / 80)
        let bottom = CGPoint(x: Double(surface.width / 2), y: Double(surface.height - 1 - inset))
        let middle = CGPoint(x: Double(surface.width / 2), y: Double(surface.height / 2))
        try primaryGesture(surface: surface, start: bottom, stops: [middle], seconds: 1.28,
                           hover: 0.38, endPause: 0.76, easing: true, send: send)
    case .scroll:
        guard ClassicHIDDescriptor.inputBytes[4] == 2 else {
            throw ServiceError("unsupported_action", "当前配对描述符没有滚轮报告。")
        }
        let surface = try PointerSurface(args)
        let point = try surface.point(args)
        let delta = try ScrollDelta(args)
        let ticksPerFrame = 16
        let frames = (max(abs(delta.dx), abs(delta.dy)) + ticksPerFrame - 1) / ticksPerFrame
        guard frames > 0 else { return }
        try send(surface.report(point))
        var previousX = 0, previousY = 0
        for index in 1...frames {
            // Give the host an interval to process the hover and each relative report.
            Thread.sleep(forTimeInterval: 0.016)
            let x = delta.dx * index / frames, y = delta.dy * index / frames
            let wheel = Int8(previousY - y), pan = Int8(x - previousX)
            try send([0xa1, 4, UInt8(bitPattern: wheel), UInt8(bitPattern: pan)])
            previousX = x
            previousY = y
        }
    case .move, .click, .drag, .longPress:
        let surface = try PointerSurface(args)
        let start = try surface.point(args)
        if action == .move {
            // Direct control streams raw pointer states. Tool calls never carry a button mask.
            guard let held = (args["buttons"] ?? 0) as? Int, (0...7).contains(held) else {
                throw ServiceError("invalid_argument", "指针按键状态无效。")
            }
            if held == 1, args["targetHost"] as? String == "iphone", let previous = args["dragFrom"] as? Object {
                let from = try surface.point(previous)
                let press = previous["press"] as? Bool == true
                var position = from
                func moveHeld(_ point: CGPoint) throws {
                    try send(surface.report(point,buttons:1))
                    position = point
                }
                do {
                    if press { try moveHeld(from) }
                    if let lead = PhoneDragLead(from:from,to:start,duration:nil) {
                        try lead.emit(from:from,send:moveHeld)
                    }
                    if surface.report(position) != surface.report(start) { try moveHeld(start) }
                } catch {
                    // A combined press hasn't reached the preview's held/history state yet.
                    if press { try? send(surface.report(position)) }
                    throw error
                }
                return
            }
            try send(surface.report(start, buttons: UInt8(held)))
            return
        }
        if action == .click {
            let buttons: [String: UInt8] = ["left": 1, "right": 2, "middle": 4]
            guard let button = buttons[args["button"] as? String ?? "left"],
                  let count = (args["count"] ?? 1) as? Int, (1...2).contains(count) else {
                throw ServiceError("invalid_argument", "鼠标按键或点击次数无效。")
            }
            try send(surface.report(start))
            Thread.sleep(forTimeInterval: Double(timing.clickMs)/1000)
            for _ in 0..<count { try press(surface.report(start, buttons: button), release: surface.report(start)) }
            return
        }
        guard let ms = (args["duration"] ?? 500) as? NSNumber, CFGetTypeID(ms) != CFBooleanGetTypeID(),
              (0...60000).contains(ms.doubleValue) else {
            throw ServiceError("invalid_argument", "手势时长范围为 0 至 60000 毫秒。")
        }
        var stops: [CGPoint] = []
        if action == .drag {
            guard let path = (args["path"] ?? [Object]()) as? [Object] else {
                throw ServiceError("invalid_argument", "路径需要包含 x 和 y 的坐标数组。")
            }
            stops = try path.map { try surface.point($0) }
            stops.append(try surface.point(args, x: "toX", y: "toY"))
        }
        let seconds = ms.doubleValue/1000
        let endPause = action == .drag ? min(0.08, seconds * 0.17) : 0
        // Preserve explicit waypoints, vertical gestures and the iPad's existing timing.
        var lead: PhoneDragLead?
        if action == .drag, args["targetHost"] as? String == "iphone", stops.count == 1 {
            lead = PhoneDragLead(from:start,to:stops[0],duration:seconds - endPause)
        }
        let hover = max(lead == nil ? 0.14 : 0.04, Double(timing.clickMs)/1000)
        try primaryGesture(surface:surface,start:start,stops:stops,seconds:seconds,
                           hover:hover,endPause:endPause,lead:lead,send:send)
    default:
        throw ServiceError("unsupported_action", "当前配对描述符不支持此输入动作。")
    }
}

// Release every report used by the paired descriptor. Preserve the last absolute location.
func releaseHIDReports(lastAbsolute: [UInt8]?, send: ([UInt8]) throws -> Void) throws {
    try send(KeyStroke.released)
    try send([0xa1, 2, 0, 0, 0])
    var absolute = lastAbsolute ?? absoluteReport(x: 16384, y: 16384)
    absolute[2] = 0
    try send(absolute)
}
