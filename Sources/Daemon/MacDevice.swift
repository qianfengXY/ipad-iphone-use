import ApplicationServices
import CoreText
import Foundation
import SystemConfiguration

/// Runs in the application-owned capture worker. This endpoint deliberately has no
/// LiveScreen, registry, HID client, host switch or recording source.
final class MacDevice {
    private let settings: MacControlSettings
    private let arbiter: DeviceArbiter
    private let lock = NSLock()
    private var sessions: [String:(desktop: MacDesktop, last: Double)] = [:]
    private var warmup = "idle"

    init(support: URL, arbiter: DeviceArbiter) {
        settings = MacControlSettings(support:support)
        self.arbiter = arbiter
        prepareIfEnabled()
    }

    static func matches(_ selector: String) -> Bool {
        selector.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() == "mac"
    }

    var row: Object? {
        guard settings.enabled else { return nil }
        let lease = arbiter.ownership("mac")
        return ["id":"mac", "type":"mac", "family":"mac",
                "name":SCDynamicStoreCopyComputerName(nil,nil) as String? ?? ProcessInfo.processInfo.hostName,
                "active":false, "owner":lease["owner"] ?? NSNull(), "ownerIdleMs":lease["retryAfterMs"] ?? 0]
    }

    // The menu notifies us after writing the switch. No RPC can enable control or grant an app.
    func prepareIfEnabled() {
        guard settings.enabled else {
            lock.withLock { sessions.removeAll() }
            return
        }
        let start = lock.withLock { () -> Bool in
            guard warmup == "idle" else { return false }
            warmup = "warming"
            return true
        }
        guard start else { return }
        DispatchQueue.global(qos:.utility).async { [self] in
            let ready = Self.primeVision()
            lock.withLock { warmup = ready ? "ready" : "failed" }
        }
    }

    // Use a small synthetic line, never a screenshot of a device or a user's desktop.
    private static func primeVision() -> Bool {
        guard let canvas = CGContext(data:nil,width:512,height:128,bitsPerComponent:8,bytesPerRow:0,
                                     space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        canvas.setFillColor(gray:1,alpha:1)
        canvas.fill(CGRect(x:0,y:0,width:512,height:128))
        canvas.textPosition = CGPoint(x:24,y:42)
        let font = CTFontCreateWithName("Helvetica" as CFString,36,nil)
        let text = NSAttributedString(string:"Mac 文字识别 123",attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font])
        CTLineDraw(CTLineCreateWithAttributedString(text),canvas)
        guard let image = canvas.makeImage() else { return false }
        return (try? recognizeScreen(image)) != nil
    }

    func status() -> Object {
        prepareIfEnabled()
        guard settings.enabled else { return ["enabled":false] }
        return ["enabled":true, "accessibility":AXIsProcessTrusted(), "screenRecording":CGPreflightScreenCaptureAccess(),
                "ocrWarmup":lock.withLock { warmup }]
    }

    private func check(_ writing: Bool) throws {
        guard settings.enabled else {
            throw ServiceError("mac_control_disabled", "Mac 控制已关闭。请在「iPad & iPhone Use」菜单栏的「Mac 控制」中启用。")
        }
        if writing { try arbiter.checkControl() }
    }

    // Keep the last elements snapshot per client. Another client's read cannot retarget an element ID.
    private func desktop(for id: String, remember: Bool) -> MacDesktop {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            sessions = sessions.filter { now - $0.value.last < 900 }
            if let cached = sessions[id] {
                sessions[id] = (cached.desktop,now)
                return cached.desktop
            }
            let backend = MacDesktop(policy:settings.policy) { [unowned self] writing in try self.check(writing) }
            guard remember else { return backend }
            if sessions.count >= 32, let oldest = sessions.min(by:{ $0.value.last < $1.value.last }) {
                sessions[oldest.key] = nil
            }
            sessions[id] = (backend,now)
            return backend
        }
    }

    func handle(_ tool: String, _ args: Object, caller: DeviceCaller) throws -> Object {
        try check(false)
        prepareIfEnabled()
        let op = ["mac_apps":"list_apps","mac_elements":"elements"][tool] ?? tool
        let read = MacDesktop.isRead(op,args:args) || op == "status"
        if !read {
            switch op {
            case "move","drag","long_press":
                throw ServiceError("needs_foreground","此操作需要前台指针，后台模式下不执行。")
            case "click","scroll","type","key","tap_text","open_app","batch": break
            default: throw ServiceError("unsupported_on_mac","Mac 不支持该操作。")
            }
        }
        let turn = read ? nil : try arbiter.acquire("mac",caller:caller)
        var delivered = false
        defer { if let turn { arbiter.finish(turn,retainLease:delivered) } }
        var result: Object
        do {
            let remember = op == "elements" || op == "batch"
            result = op == "status" ? status() : try desktop(for:caller.id,remember:remember).handle(op:op,args:args)
            delivered = true
        } catch let error as ServiceError {
            delivered = (error.details["completed"] as? Int ?? 0) > 0
            throw error
        }
        result["device"] = "mac"
        result["family"] = "mac"
        result["deviceID"] = "mac"
        result["queueMs"] = turn?.queueMs ?? 0
        result["switchMs"] = 0
        return result
    }
}
