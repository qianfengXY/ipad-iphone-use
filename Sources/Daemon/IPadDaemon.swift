import CoreFoundation
import Darwin
import Foundation

private func invalid(_ field: String) -> ServiceError {
    ServiceError("invalid_argument", "参数 \(field) 无效。")
}

private func number(_ value: Any?, field: String) throws -> Double {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else {
        throw invalid(field)
    }
    return n.doubleValue
}

private func flag(_ args: Object, _ field: String, default fallback: Bool) throws -> Bool {
    guard let value = args[field] else { return fallback }
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw invalid(field) }
    return n.boolValue
}

private struct SettlePolicy {
    let minimum: Int
    let maximum: Int
    let skipped: Bool

    init(_ value: Any?) throws {
        if let value, let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
            guard !flag.boolValue else { throw invalid("settle") }
            minimum = 0
            maximum = 0
            skipped = true
            return
        }
        guard value == nil || value is Object else { throw invalid("settle") }
        let settings = value as? Object ?? [:]
        let defaults = try RuntimeSettings.shared.validated()
        let upper = try number(settings["maxMs"] ?? defaults["maxMs"]!, field: "maxMs")
        let lower = try number(settings["minMs"] ?? min(Double(defaults["minMs"]!), upper), field: "minMs")
        guard (0...60000).contains(upper), (0...upper).contains(lower),
              lower.rounded() == lower, upper.rounded() == upper else { throw invalid("settle") }
        minimum = Int(lower)
        maximum = Int(upper)
        skipped = false
    }

    func wait(on screen: LiveScreen) -> Object {
        if skipped { return ["settledMs": 0, "stable": false, "settleSkipped": true] }
        return screen.waitUntilStable(minMs: minimum, maxMs: maximum)
    }
}

private struct ScreenReflow: Error {}

final class IPadDaemon {
    var deviceID: String?
    var calibratedScrollAxes: ((Int, Int) throws -> Object)?
    var resolveHomeButton: (() throws -> Bool?)?
    private var lastPixelSize: [Int]?
    private let screen: LiveScreen
    private let backend: InputBackend
    private let host: InputHost
    private let preview: PreviewFeed
    private let calibrationURL: URL?
    var beforeBatchStep: (() throws -> Void)?
    private let actions = NSLock()
    private let images = NSLock()

    init(screen: LiveScreen, backend: InputBackend, host: InputHost = .ipad, preview: PreviewFeed, calibrationURL: URL? = nil) {
        self.screen = screen
        self.backend = backend
        self.calibrationURL = calibrationURL
        self.host = host
        self.preview = preview
        if let client = backend as? HIDClient {
            client.validateRetryGeometry = { [weak self] arguments in
                guard let self, let width = arguments["screenWidth"] as? Int,
                      let height = arguments["screenHeight"] as? Int else {
                    throw ServiceError("input_not_sent", "连接已恢复，按键尚未发送。请重新确认输入焦点。")
                }
                let frame = try self.screen.scrollFrame()
                guard frame.image.width == width, frame.image.height == height else { throw ScreenReflow() }
            }
        }
    }

    private func screenshot(_ args: Object, textOnly: Bool = false, fast: Bool = false, compact: Bool = false, rememberSize: Bool = true) throws -> Object {
        let scale = try number(args["scale"] ?? 1.0, field: "scale")
        guard (0 < scale && scale <= 1) else { throw invalid("scale") }
        guard let format = (args["format"] ?? "png") as? String, ["png", "jpeg"].contains(format) else {
            throw invalid("format")
        }
        let ocr = try flag(args, "ocr", default: false)
        let region = try PixelRegion(args["region"])
        return try images.withLock {
            let view = try screen.read(format: format, scale: scale, ocr: textOnly || ocr, includeImage: !textOnly,
                            region: region, fast: fast, compact: compact)
            if rememberSize, let w = view["width"] as? Int, let h = view["height"] as? Int {
                lastPixelSize = [w, h]
            }
            return view
        }
    }

    private func integer(_ value: Any?, field: String, within limits: ClosedRange<Int>) throws -> Int {
        guard let n = Int(exactly: try number(value, field: field)), limits.contains(n) else { throw invalid(field) }
        return n
    }

    private func observedWords(_ region: Any?, fast: Bool, observedSize: [Int]? = nil) throws -> (rows: [ScreenWord], size: [Int]) {
        let args: Object = region.map { ["region": $0] } ?? [:]
        let expected = observedSize ?? images.withLock { lastPixelSize }
        let result: Object
        do {
            result = try screenshot(args, textOnly: true, fast: fast, rememberSize: false)
        } catch {
            let state = screen.status()
            if region != nil, let expected, let w = state["width"] as? Int, let h = state["height"] as? Int,
               expected != [w, h] { throw ScreenReflow() }
            throw error
        }
        guard let w = result["width"] as? Int, let h = result["height"] as? Int else {
            throw ServiceError("capture_unavailable", "文字定位需要原始画面尺寸。")
        }
        if region != nil, let expected, expected != [w, h] { throw ScreenReflow() }
        let rows = ScreenWord.inReadingOrder((result["ocr"] as? [Object] ?? []).compactMap(ScreenWord.init))
        return (rows, [w, h])
    }

    private func findText(_ args: Object, tapping: Bool) throws -> Object {
        guard let raw = args["text"] as? String, !normalizedScreenText(raw).isEmpty else { throw invalid("text") }
        let needle = normalizedScreenText(raw)
        let match = args["match"] as? String ?? (tapping ? "exact" : "contains")
        guard ["exact", "contains"].contains(match) else { throw invalid("match") }
        let index = try integer(args["index"] ?? 0, field: "index", within: 0...10000)
        let timeout = try integer(args["timeoutMs"] ?? 3000, field: "timeoutMs", within: 0...60000)
        let gone = try flag(args, "gone", default: false)
        guard !tapping || !gone else { throw invalid("gone") }
        _ = try PixelRegion(args["region"])
        let start = ProcessInfo.processInfo.systemUptime
        var lastAccurate = -Double.infinity
        var summary = ""
        func candidates(_ items: [ScreenWord]) -> [ScreenWord] {
            items.filter {
                let text = normalizedScreenText($0.text)
                return match == "exact" ? text == needle : text.contains(needle)
            }
        }
        repeat {
            let now = ProcessInfo.processInfo.systemUptime
            let quick = candidates(try observedWords(args["region"], fast: true, observedSize: args["_observedSize"] as? [Int]).rows)
            // Fast Vision can drop CJK glyphs. Confirm discoveries and periodically check misses at full quality.
            if gone == quick.isEmpty || now - lastAccurate >= 0.45 {
                let observed = try observedWords(args["region"], fast: false, observedSize: args["_observedSize"] as? [Int])
                let accurate = observed.rows
                lastAccurate = ProcessInfo.processInfo.systemUptime
                let matches = candidates(accurate)
                if gone ? matches.isEmpty : matches.indices.contains(index) {
                    var result: Object = ["candidates": matches.map(\.object), "gone": gone,
                        "elapsedMs": Int((lastAccurate-start)*1000)]
                    if !gone {
                        let selected = matches[index]
                        result["selected"] = selected.object
                        if tapping {
                            try perform(.click, ["x": selected.centerX, "y": selected.centerY], observedSize: observed.size)
                        }
                    }
                    return result
                }
                summary = accurate.prefix(10).map { String($0.text.prefix(32)) }.joined(separator: "、")
            }
            let timeLeft = Double(timeout)/1000 - (ProcessInfo.processInfo.systemUptime - start)
            if timeLeft <= 0 { break }
            Thread.sleep(forTimeInterval: min(0.08, timeLeft))
        } while true
        throw ServiceError("text_timeout", "等待「\(raw)」超时。当前画面文字摘要为「\(summary)」。")
    }

    private static func isTopHit(_ word: ScreenWord) -> Bool {
        ["最佳搜索结果","最佳匹配","最佳搜尋結果","最佳配對","tophit","tophits"].contains(
            normalizedScreenText(word.text).replacingOccurrences(of: " ", with: ""))
    }
    private static func isSiriSuggestions(_ word: ScreenWord) -> Bool {
        ["siri建议","siri建議","sirisuggestions"].contains(
            normalizedScreenText(word.text).replacingOccurrences(of: " ", with: ""))
    }
    /// iPhone Spotlight starts with one of these headings at the very top. Safari's start page and
    /// Home Screen widgets show the same words further down.
    static func phoneSpotlight(_ rows: [ScreenWord], height: Int) -> Bool {
        rows.contains { $0.centerY * 100 < height * 14 && (isTopHit($0) || isSiriSuggestions($0)) }
    }

    private func openApplication(_ name: String) throws -> Object {
        let aliases = ["备忘录": "Notes", "设置": "Settings", "文件": "Files", "照片": "Photos",
                       "日历": "Calendar", "时钟": "Clock", "提醒事项": "Reminders", "浏览器": "Safari"]
        let ascii = name.unicodeScalars.allSatisfy { $0.isASCII }
        let query = aliases[name] ?? (ascii ? name : name.applyingTransform(.toLatin, reverse: false)?
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: " ", with: "")) ?? ""
        guard !query.isEmpty, query.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw ServiceError("app_name", "无法用当前实体键盘可靠搜索此名称。")
        }
        let info = screen.status()
        if info["state"] as? String == "locked" { throw ServiceError("locked","目标设备已锁定，需要用户解锁。") }
        guard let w = info["width"] as? Int, let h = info["height"] as? Int else {
            throw ServiceError("capture_unavailable", "打开 App 时需要 USB 画面确认搜索结果。")
        }
        let geometry = [w, h]
        func observe() throws -> [ScreenWord] {
            let frame = try observedWords(nil, fast: false)
            guard frame.size == geometry else { throw ScreenReflow() }
            return frame.rows
        }
        func heading(_ word: ScreenWord) -> Bool {
            Self.isTopHit(word)
        }
        func spotlight(_ rows: [ScreenWord]) -> Bool {
            rows.contains { heading($0) || Self.isSiriSuggestions($0) }
        }
        @discardableResult func settleSearch() -> Object { screen.waitUntilStable(minMs: 150, maxMs: 800) }
        func emptyField(_ row: ScreenWord) -> Bool {
            var label = normalizedScreenText(row.text).filter { $0.isLetter }
            if label.hasPrefix("q") { label.removeFirst() }
            return ["搜索","搜尋","搜素","search"].contains(label)
        }
        let original = try observe()
        if !spotlight(original) {
            try backend.perform(.key, arguments: ["key": "cmd+space"])
            settleSearch()
            let end = ProcessInfo.processInfo.systemUptime + 2
            var confirmed = false
            repeat {
                let opened = try observe()
                // Compact iPad Spotlight can show only its field over the previous window.
                // Require a new placeholder at this location after opening the system overlay.
                confirmed = spotlight(opened) || opened.contains { current in
                    emptyField(current) && !original.contains { previous in
                        emptyField(previous) && abs(previous.centerX - current.centerX) < current.height
                            && abs(previous.centerY - current.centerY) < current.height
                    }
                }
                if !confirmed { Thread.sleep(forTimeInterval: 0.08) }
            } while !confirmed && ProcessInfo.processInfo.systemUptime < end
            guard confirmed else {
                throw ServiceError("spotlight_unconfirmed", "未从当前画面确认聚焦搜索框，已停止输入。")
            }
        }
        let expected = Set([name, query, aliases.first(where: { $0.value == query })?.key ?? name].map(normalizedScreenText))
        func firstResult(_ items: [ScreenWord]) -> ScreenWord? {
            guard let section = items.first(where: heading) else { return nil }
            // Match a label in the first result row below the live Top Hit heading, in either orientation.
            let matches = items.filter { row in
                let label = normalizedScreenText(row.text)
                return row.y >= section.y + section.height && row.centerY-section.centerY < h/3 &&
                    (expected.contains(label) || (query == "Safari" && label.contains("safari") && label.contains("浏览器")))
            }
            return matches.min { $0.y < $1.y }
        }
        try backend.perform(.key, arguments: ["key": "cmd+a"])
        // Submit only after OCR has found the corresponding application in the first result section.
        for letter in query {
            try backend.perform(.type, arguments: ["text": String(letter)])
            Thread.sleep(forTimeInterval: 0.07)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var best: ScreenWord?
        var shown: [ScreenWord] = []
        repeat {
            settleSearch()
            shown = try observe()
            best = firstResult(shown)
        } while best == nil && ProcessInfo.processInfo.systemUptime < deadline
        guard let best else { throw ServiceError("app_not_found", "聚焦未显示名称匹配的 App「\(name)」。") }
        // Return opens the first hit. In the iPad's icon grid another app can stand ahead of the
        // requested one (网易云音乐 before 音乐): its label is then to the left on the same line.
        // Click the requested entry's icon, which sits directly above its label.
        let preceded = host == .ipad && shown.contains { other in
            other.x + other.width <= best.x && abs(other.centerY - best.centerY) <= best.height
        }
        if preceded {
            try perform(.click, ["x": best.centerX, "y": max(0, best.y - 2 * best.height)], observedSize: geometry)
        } else {
            try backend.perform(.key, arguments: ["key": "return"])
        }
        // Launching can take seconds. Clicking the result too early would land inside the new app.
        // Only the result heading counts: Safari's own start page also shows Siri Suggestions.
        func searchClosed() throws -> Bool {
            let end = ProcessInfo.processInfo.systemUptime + 3
            repeat {
                settleSearch()
                if !(try observe()).contains(where: heading) { return true }
                Thread.sleep(forTimeInterval: 0.1)
            } while ProcessInfo.processInfo.systemUptime < end
            return false
        }
        var opened = try searchClosed()
        if !opened {
            let rows = try observe()
            if let current = firstResult(rows) {
                try perform(.click, ["x": current.centerX, "y": current.centerY], observedSize: geometry)
                opened = try searchClosed()
            } else { opened = !rows.contains(where: heading) }
        }
        guard opened else { throw ServiceError("app_open_unconfirmed", "聚焦面板仍在，未能确认 App 已打开。") }
        // Let the launch animation finish, because the device can ignore a key pressed during it.
        var finalState = screen.waitUntilStable(minMs: 500, maxMs: 1500)
        finalState["app"] = name
        finalState["searchResult"] = best.text
        return finalState
    }

    private func wait(_ args: Object) throws -> Object {
        let ms = try number(args["ms"], field: "ms")
        guard (0...60000).contains(ms), ms == ms.rounded() else { throw invalid("ms") }
        Thread.sleep(forTimeInterval: ms / 1000)
        return ["waitedMs": Int(ms)]
    }

    private func prepared(_ action: InputAction, _ args: Object, observedSize: [Int]? = nil) throws -> Object {
        try backend.prepareForInput()
        var coordinates: [String] = []
        switch action {
        case .move, .click, .longPress, .scroll: coordinates = ["x", "y"]
        case .drag: coordinates = ["x", "y", "toX", "toY"]
        default: break
        }
        for name in coordinates {
            let n = try number(args[name], field: name)
            guard n >= 0 && n == n.rounded() else { throw invalid(name) }
        }
        if action == .click {
            let count = try number(args["count"] ?? 1, field: "count")
            guard count == 1 || count == 2 else { throw invalid("count") }
            guard let button = (args["button"] ?? "left") as? String,
                  ["left", "right", "middle"].contains(button) else { throw invalid("button") }
        }
        if action == .longPress || action == .drag {
            let duration = try number(args["duration"] ?? 500, field: "duration")
            guard (0...60000).contains(duration) else { throw invalid("duration") }
        }
        let field: String?
        switch action {
        case .type: field = "text"
        case .key: field = "key"
        case .openApp: field = "name"
        default: field = nil
        }
        if let field {
            guard let text = args[field] as? String, action == .type || !text.isEmpty else { throw invalid(field) }
        }
        var arguments = args
        arguments.removeValue(forKey:"_observedSize")
        arguments.removeValue(forKey:"buttons")
        if action == .appSwitcher {
            arguments.removeValue(forKey: "hasHomeButton")
            if let hasButton = try resolveHomeButton?() { arguments["hasHomeButton"] = hasButton }
            try AppSwitcherRoute(hasHomeButton: arguments["hasHomeButton"] as? Bool).requireGesture()
        }
        let frame = screen.status()
        if frame["state"] as? String == "locked" { throw ServiceError("locked","目标设备已锁定，需要用户解锁。") }
        if !coordinates.isEmpty || action == .appSwitcher {
            guard frame["state"] as? String == "ready", let w = frame["width"] as? Int, let h = frame["height"] as? Int else {
                throw ServiceError("capture_unavailable", "指针定位需要当前有线截图的分辨率。")
            }
            let previous = observedSize ?? (args["_observedSize"] as? [Int]) ?? images.withLock { lastPixelSize }
            if let previous, previous != [w, h] { throw ScreenReflow() }
            arguments["screenWidth"] = w
            arguments["screenHeight"] = h
        }
        return arguments
    }

    private func perform(_ action: InputAction, _ args: Object, observedSize: [Int]? = nil) throws {
        let arguments = try prepared(action, args, observedSize: observedSize)
        try backend.perform(action, arguments: arguments)
        preview.record(host, action, arguments, deviceID:deviceID)
    }

    // The direct preview already holds the selected device turn and a live screen demand.
    // Use that screen's size and hardware, never coordinates or a model supplied by the caller.
    func navigate(_ action: String, width: Int, height: Int) throws {
        try actions.withLock {
            let before = screen.currentFingerprint
            do {
                // A bottom swipe can resolve to Home or, after a pause, the switcher.
                // On the notification cover both should reveal the underlying screen.
                if host == .iphone, action == "home" || action == "switcher",
                   let view = try? screen.scrollFrame() {
                    guard view.image.width == width, view.image.height == height else { throw ScreenReflow() }
                    if PhoneNotificationCenter.isVisible(in:view.image) {
                        try perform(.key,["key":"escape"])
                        _ = screen.waitUntilStable(minMs:320,maxMs:850)
                        guard let after = try? screen.scrollFrame(), after.source == view.source,
                              after.sequence != view.sequence,
                              !PhoneNotificationCenter.isVisible(in:after.image) else {
                            throw ServiceError("navigation_unconfirmed","未确认通知中心已收起，请查看手机画面。")
                        }
                        return
                    }
                    // Cmd-H alone is ignored by the iPhone card view.
                    if action == "home", PhoneAppCards.detect(view.image) != nil {
                        try backend.perform(.doubleHome,arguments:[:])
                        _ = screen.waitUntilStable(minMs:520,maxMs:880)
                    }
                }
                switch action {
                case "back":
                    try perform(.key,["key":"cmd+["])
                case "home":
                    var reference = before
                    if host == .iphone, before?.isDark == true {
                        // A sleeping lock screen spends the first input on waking. Wake it, then compare.
                        try perform(.move,["x":width/2,"y":height/2],observedSize:[width,height])
                        _ = screen.waitUntilStable(minMs:300,maxMs:650)
                        reference = screen.currentFingerprint
                    }
                    // On iPad a single consumer Home can dismiss the cards back
                    // into the app. Use Cmd-H and the existing stable-frame check.
                    // A person sees the result, so skip the waits that screenshots need.
                    _ = try step("home",args:["settle":false])
                    if host == .iphone, let reference {
                        let settled = screen.waitUntilStable(minMs:320,maxMs:750)
                        if settled["stable"] as? Bool == true, let after = screen.currentFingerprint,
                           reference.matches(after,delta:12,permille:30) {
                            // The lock screen ignores Cmd-H. Swipe up from the bottom edge as a finger would.
                            try perform(.drag,["x":width/2,"y":height-12,"toX":width/2,"toY":height*45/100,
                                               "duration":300],observedSize:[width,height])
                        }
                    }
                case "switcher":
                    if host == .iphone {
                        try backend.perform(.doubleHome,arguments:[:])
                    } else {
                        try openPadSwitcher(width:width,height:height)
                    }
                case "previousApp", "nextApp":
                    if host == .iphone {
                        try selectRecentPhoneApp(width:width,height:height)
                    } else {
                        let button = try resolveHomeButton?()
                        try AppSwitcherRoute(hasHomeButton:button).requireGesture()
                        let fields = try Self.appSwipe(width:width,height:height,right:action == "previousApp")
                        try perform(.drag,fields,observedSize:[width,height])
                    }
                default:
                    throw ServiceError("invalid_argument","未知的导航操作。")
                }
                // A successful Bluetooth write does not mean that iOS accepted the shortcut.
                // Do not retry or click an assumed location if the app ignored it.
                if action != "home", let before {
                    _ = screen.waitUntilStable(minMs:240,maxMs:620)
                    if let after = screen.currentFingerprint, before.matches(after,delta:12,permille:20) {
                        let hint = action == "back" ? "当前页面可能不支持 ⌘[，可点 App 内的返回按钮。" :
                            "设备画面没有明显变化，未能确认 App 切换。"
                        throw ServiceError("navigation_unconfirmed",hint)
                    }
                }
            } catch is ScreenReflow {
                throw ServiceError("screen_changed","设备画面尺寸已变化，请按新画面重新操作。")
            }
        }
    }

    // Only opening the switcher uses double Home. Keep the hardware and
    // geometry checks for both the fast path and older workers.
    private func openPadSwitcher(width: Int, height: Int) throws {
        let args = try prepared(.appSwitcher,[:],observedSize:[width,height])
        if try Self.sendPadSwitcher(via:backend) {
            preview.record(host,.appSwitcher,args,deviceID:deviceID)
        } else {
            try perform(.appSwitcher,[:],observedSize:[width,height])
        }
    }

    static func sendPadSwitcher(via backend: InputBackend) throws -> Bool {
        do {
            try backend.perform(.padNavigation,arguments:["action":"switcher"])
            return true
        } catch let error as ServiceError where error.code == "unknown_op" || error.code == "home_report_unavailable" {
            // Both rejections precede the first write. Never retry after a partial
            // key sequence, a lost reply, a target mismatch, or a slow animation.
            return false
        }
    }

    // iPhone presents the previous app in the middle. Swiping either way toggles
    // the two most recent apps without a stored list of names or screenshots.
    private func selectRecentPhoneApp(width: Int, height: Int) throws {
        let original = try screen.scrollFrame()
        let open = PhoneAppCards.detect(original.image) == nil
        if open { try backend.perform(.doubleHome,arguments:[:]) }
        let start = ProcessInfo.processInfo.systemUptime
        let timeout = start + (open ? 1.6 : 0.8)
        if open { _ = screen.waitUntilStable(minMs:520,maxMs:950) }
        var candidate: (cards: PhoneAppCards, time: Double)?
        while ProcessInfo.processInfo.systemUptime < timeout {
            let view = try screen.scrollFrame()
            guard view.source == original.source, view.image.width == width, view.image.height == height else {
                throw ScreenReflow()
            }
            if view.capturedAt > start, ProcessInfo.processInfo.systemUptime - view.capturedAt < 0.25,
               let cards = PhoneAppCards.detect(view.image) {
                if let previous = candidate, previous.cards == cards, view.capturedAt - previous.time >= 0.08 {
                    let tap = cards.selection(width:width,height:height)
                    try perform(.click,["x":tap.x,"y":tap.y],observedSize:[width,height])
                    return
                }
                if candidate?.cards != cards { candidate = (cards,view.capturedAt) }
            } else { candidate = nil }
            Thread.sleep(forTimeInterval:0.045)
        }
        throw ServiceError("cards_unconfirmed","未识别到稳定的 iPhone 多任务卡片，未自动点按。请在多任务中选择 App。")
    }

    static func appSwipe(width: Int, height: Int, right: Bool) throws -> Object {
        guard width > 2, height > 2 else { throw invalid("screenWidth") }
        let direction = right ? 1 : -1
        let edge = min(width,height)
        let y = height - 1 - max(1,edge / 80)
        return ["x":width / 2 - direction * edge / 14,"y":y,
                "toX":width / 2 + direction * (edge * 2 / 5),"toY":y,"duration":290]
    }

    private func scroll(_ args: Object) throws -> Object {
        let pixels = try PixelScroll(args, host: host)
        let policy = try SettlePolicy(args["settle"])
        let fields = try prepared(.scroll, args)
        let before = try screen.scrollFrame()
        let width = before.image.width, height = before.image.height
        guard fields["screenWidth"] as? Int == width, fields["screenHeight"] as? Int == height else { throw ScreenReflow() }
        let x = try integer(args["x"], field: "x", within: 0...(width - 1))
        let y = try integer(args["y"], field: "y", within: 0...(height - 1))
        let axes = try calibratedScrollAxes?(width, height)
        let initial = try pixels.convert(host: host, calibrationURL: calibrationURL, measuredAxes: axes)
        var result: Object = ["performed": "scroll", "requestedPixels": ["dx": pixels.dx, "dy": pixels.dy],
                              "sentTicks": ["dx": initial.x, "dy": initial.y], "promoted": initial.promoted]
        if initial.x == 0 && initial.y == 0 {
            result["moved"] = false
            result["actualPixels"] = ["dx": 0, "dy": 0]
            result["measurement"] = "zero_request"
            return result
        }
        var start = before
        var ticks = (x: initial.x, y: initial.y)
        var reports: [Object] = []
        var totalX = 0, totalY = 0, sentX = 0, sentY = 0
        let minimum = max(300, policy.minimum)
        let maximum = max(minimum, policy.skipped ? 1200 : policy.maximum)
        for pass in 0..<2 {
            let wire = fields.merging(["dx": ticks.x, "dy": ticks.y]) { _, new in new }
            do {
                try backend.perform(.scroll, arguments: wire)
            } catch {
                if pass == 0 { throw error }
                // The first pass was already delivered. Never ask a caller to replay it.
                result["correctionError"] = (error as? ServiceError)?.code ?? "delivery_uncertain"
                result["moved"] = NSNull()
                result["actualPixels"] = NSNull()
                result["measurement"] = "incomplete_correction"
                break
            }
            let sentAt = ProcessInfo.processInfo.systemUptime
            preview.record(host, .scroll, fields, deviceID:deviceID)
            sentX += ticks.x
            sentY += ticks.y
            var receipt: Object = ["sentTicks": ["dx": ticks.x, "dy": ticks.y]]
            let stability = screen.waitUntilStable(minMs: minimum, maxMs: maximum)
            result.merge(stability) { _, new in new }
            let next = try? screen.scrollFrame()
            if let next, next.source == before.source,
               next.image.width != width || next.image.height != height {
                // Scroll was delivered in the old orientation. Return a current frame without replaying it.
                let view = try screenshot([:])
                result.merge(view) { _, new in new }
                result["screenChanged"] = true
            }
            guard let after = next, after.sequence != start.sequence,
                  after.capturedAt > sentAt, after.source == before.source,
                  after.image.width == width, after.image.height == height else {
                result["moved"] = NSNull()
                result["actualPixels"] = NSNull()
                result["measurement"] = "no_comparable_frame"
                reports.append(receipt)
                break
            }
            let motion = ScrollMotion.measure(before: start.image, after: after.image, x: x, y: y, dx: pixels.dx, dy: pixels.dy)
            receipt.merge(motion) { _, new in new }
            reports.append(receipt)
            result.merge(motion) { _, new in new }
            guard let actual = motion["actualPixels"] as? [String: Int],
                  let vx = actual["dx"], let vy = actual["dy"] else { break }
            totalX += vx
            totalY += vy
            result["moved"] = totalX != 0 || totalY != 0
            result["actualPixels"] = ["dx": totalX, "dy": totalY]
            guard pass == 0, !initial.promoted, stability["stable"] as? Bool == true,
                  let remaining = pixels.correction(after: totalY, minimumY: initial.minimumY) else { break }
            let extra = try PixelScroll(["dx": 0, "dy": remaining], host: host)
                .convert(host: host, calibrationURL: calibrationURL, measuredAxes: axes)
            let current = screen.status()
            guard current["state"] as? String == "ready", current["width"] as? Int == width,
                  current["height"] as? Int == height,
                  current["sourceTag"] as? String == before.source else { break }
            start = after
            ticks = (extra.x, extra.y)
        }
        result["passes"] = reports
        result["sentTicks"] = ["dx": sentX, "dy": sentY]
        return result
    }

    /// Wait for the first visible reaction to an input, so an unchanged old frame is not taken as settled.
    private func pictureChanged(from before: FrameFingerprint, within seconds: Double) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if let now = screen.currentFingerprint, !before.matches(now, delta:12, permille:30) { return true }
            Thread.sleep(forTimeInterval:0.02)
        } while ProcessInfo.processInfo.systemUptime < end
        return false
    }

    private func step(_ op: String, args: Object) throws -> Object {
        switch op {
        case "wait": return try wait(args)
        case "scroll": return try scroll(args)
        case "wait_until_stable": return try SettlePolicy(args).wait(on: screen)
        case "wait_for_text": return try findText(args, tapping: false)
        case "tap_text":
            let policy = try SettlePolicy(args["settle"])
            let selection = try findText(args, tapping: true)
            return selection.merging(policy.wait(on: screen)) { _, new in new }
        case "home":
            let policy = try SettlePolicy(args["settle"])
            let before = screen.currentFingerprint
            try perform(.home, args)
            if host == .iphone && policy.skipped { return ["performed":"home"] }
            if let before, !pictureChanged(from:before, within:0.9), screen.currentFingerprint != nil {
                if host == .ipad {
                    // Exposé can consume Cmd-H. Return to the recent app, then issue the same Home shortcut.
                    try backend.perform(.key,arguments:["key":"cmd+tab"])
                    _ = screen.waitUntilStable(minMs:550,maxMs:950)
                }
                // A key pressed during an animation can be ignored. Pressing Home again is harmless.
                let retry = screen.currentFingerprint
                try perform(.home,args)
                if let retry { _ = pictureChanged(from:retry, within:0.9) }
            }
            if policy.skipped { return ["performed":"home"] }
            // The old app stays still for a moment before it closes, so the usual short wait ends too soon.
            var settled = args["settle"] == nil ? screen.waitUntilStable(minMs:350,maxMs:1200) : policy.wait(on:screen)
            if host == .iphone {
                // Home from an app just opened by search goes back to Spotlight, which ignores Cmd-H.
                // Home is already sent, so a failed reading must not turn it into an error.
                if let view = try? observedWords(nil, fast:false), Self.phoneSpotlight(view.rows, height:view.size[1]) {
                    let search = screen.currentFingerprint
                    try backend.perform(.key,arguments:["key":"cmd+space"])
                    if let search { _ = pictureChanged(from:search, within:0.9) }
                    settled = args["settle"] == nil ? screen.waitUntilStable(minMs:350,maxMs:1200) : policy.wait(on:screen)
                }
            }
            return ["performed":"home"].merging(settled) { _, new in new }
        case "open_app":
            guard let name = args["name"] as? String, !name.isEmpty else { throw invalid("name") }
            let result = try openApplication(name)
            preview.record(host, .openApp, [:], deviceID:deviceID)
            return result
        default:
            guard let action = InputAction(rawValue: op), !action.directOnly else { throw ServiceError("unknown_op", "未知操作 \(op)。") }
            let submit = action == .type ? try flag(args, "submit", default: false) : false
            try perform(action, args)
            if submit { try backend.perform(.key, arguments: ["key": "return"]) }
            return ["performed": op]
        }
    }

    func handle(op: String, args: Object) throws -> Object {
        switch op {
        case "configure": return try RuntimeSettings.shared.configure(args)
        case "shutdown":
            screen.stop()
            return ["stopping": true, "pid": getpid()]
        case "status": return ["daemon": "ready", "pid": getpid(), "capture": screen.status(), "input": backend.status]
        case "wait": return try wait(args)
        default:
            return try screen.withDemand {
                do { return try handleScreenOperation(op, args) }
                catch is ScreenReflow { return try refreshedView() }
            }
        }
    }

    private func refreshedView() throws -> Object {
        var view = try screenshot([:])
        view["performed"] = false
        view["screenChanged"] = true
        view["message"] = "屏幕尺寸已变化。这是最新画面，请按新画面确定目标坐标。"
        return view
    }

    private func handleScreenOperation(_ op: String, _ args: Object) throws -> Object {
        switch op {
        case "screenshot": return try screenshot(args)
        case "ocr": return try screenshot(args, textOnly: true)
        case "wait_for_text", "wait_until_stable": return try step(op, args: args)
        case "batch":
            let policy = try SettlePolicy(args["settle"])
            let includeImage = try flag(args, "screenshot", default: true)
            guard let steps = args["actions"] as? [Object], steps.count <= 128 else { throw invalid("actions") }
            return try actions.withLock {
                var details: [Object] = []
                for (index, item) in steps.enumerated() {
                    do {
                        try beforeBatchStep?()
                        guard let op = item["op"] as? String, var params = item["args"] as? Object else {
                            throw invalid("actions[\(index)]")
                        }
                        params["_observedSize"] = args["_observedSize"]
                        let stepSettle = try params["settle"].map { try SettlePolicy($0) }
                        let started = ProcessInfo.processInfo.systemUptime
                        var value = try self.step(op, args: params)
                        if let stepSettle, value["stable"] == nil { value.merge(stepSettle.wait(on: screen)) { _, new in new } }
                        value["stepMs"] = Int(((ProcessInfo.processInfo.systemUptime-started)*1000).rounded())
                        value["op"] = op
                        if value["screenChanged"] as? Bool == true {
                            var view = value
                            value.removeValue(forKey: "data")
                            details.append(value)
                            view["completed"] = details.count
                            view["results"] = details
                            return view
                        }
                        details.append(value)
                    } catch is ScreenReflow {
                        var view = try refreshedView()
                        view["completed"] = details.count
                        view["results"] = details
                        return view
                    } catch {
                        throw ServiceError((error as? ServiceError)?.code ?? "batch_failed",
                                           "已完成 \(index) 项。第 \(index + 1) 项失败。\(error.localizedDescription)")
                    }
                }
                let stability = policy.wait(on: screen)
                var result = stability
                if includeImage {
                    result.merge(try screenshot(args, compact: true)) { _, new in new }
                } else if try flag(args, "ocr", default: false) {
                    result["ocr"] = try screenshot(args, textOnly: true, compact: true)["ocr"]
                }
                result["completed"] = steps.count
                result["results"] = details
                return result
            }
        default:
            let includeImage = try flag(args, "screenshot", default: true)
            let policy = try SettlePolicy(args["settle"])
            return try actions.withLock {
                let detail = try step(op, args: args)
                let stability = (detail["stable"] == nil && (includeImage || args["settle"] != nil)) ? policy.wait(on: screen) : [:]
                var result = includeImage ? try screenshot(args, compact: true) : [:]
                result.merge(detail) { _, new in new }
                if !includeImage, try flag(args, "ocr", default: false) {
                    result["ocr"] = try screenshot(args, textOnly: true, compact: true)["ocr"]
                }
                return result.merging(stability) { _, new in new }
            }
        }
    }
}

func runIPadDaemon() {
    // An observer may disappear between accept, socket configuration and the first write.
    signal(SIGPIPE, SIG_IGN)
    let directory = AppPaths.run
    do {
        let server = try LocalServer(directory: directory)
        DiscoveryRecovery.shared.restart = {
            // Leave time to answer the waiting client. The app starts this service again.
            DispatchQueue.global().asyncAfter(deadline:.now() + 1) { exit(0) }
        }
        let screen = LiveScreen()
        let daemon = DeviceService(screen: screen, directory: directory)
        server.start(preview: daemon.preview.stream, identify: ControlClient.identify) { try daemon.handle(op: $0, args: $1) }
        if ProcessInfo.processInfo.environment["IPADUSE_MAC_ONLY"] != "1" { daemon.restoreOnStartup() }
        withExtendedLifetime((server, screen, daemon)) { RunLoop.main.run() }
    } catch {
        let reason = error.localizedDescription + "\n"
        FileHandle.standardError.write(Data(reason.utf8))
        exit((error as? ServiceError)?.code == "daemon_running" ? 0 : 1)
    }
}
