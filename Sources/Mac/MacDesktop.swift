import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Keeps one listing so a window is captured from the same snapshot it was found in.
struct SCContentBox {
    let value: SCShareableContent
    init(_ value: SCShareableContent) { self.value = value }
}

/// Operates apps on this Mac without moving the user's pointer or changing the frontmost app.
/// Coordinates in requests and replies are pixels of the target window's own screenshot, origin top-left.
/// Steps that would need the real pointer are refused with `needs_foreground`.
final class MacDesktop {
    private struct View {
        let window: MacWindow
        let scale: CGFloat
        let elements: [MacElement]
    }

    private let policy: URL
    private let lock = NSLock()
    private var views: [CGWindowID: View] = [:]
    private static let reads: Set<String> = ["list_apps", "screenshot", "ocr", "elements", "wait_for_text"]
    private let beforeStep: (Bool) throws -> Void

    init(policy: URL, beforeStep: @escaping (Bool) throws -> Void = { _ in }) {
        self.policy = policy
        self.beforeStep = beforeStep
    }

    private func allowed() -> Set<String> { MacControlSettings.allowed(at: policy) }

    private func requireControl(_ window: MacWindow) throws {
        try beforeStep(true)
        if MacControlSettings.refused(window.bundle) {
            throw ServiceError("mac_app_refused", "出于安全考虑，不操作「\(window.app)」。可以截图和读取文字。")
        }
        guard allowed().contains(window.bundle) else {
            throw ServiceError("mac_app_not_allowed", "尚未允许操作「\(window.app)」。请在菜单栏「Mac 控制」中勾选该应用。",
                               details: ["bundle": window.bundle])
        }
    }

    private func text(_ args: Object, _ name: String) throws -> String {
        guard let value = args[name] as? String, !value.isEmpty else {
            throw ServiceError("invalid_argument", "缺少参数 \(name)。")
        }
        return value
    }

    private func target(_ args: Object) throws -> (window: MacWindow, content: SCContentBox) {
        let content = try MacScreen.content()
        let all = MacScreen.windows(in: content)
        if let value = args["window"] {
            guard let number = value as? Int, let hit = all.first(where: { Int($0.id) == number }) else {
                throw ServiceError("mac_window_not_found", "指定的窗口已不存在，请调用 mac_apps。")
            }
            return (hit, SCContentBox(content))
        }
        let app = try text(args, "app").lowercased()
        let title = (args["title"] as? String)?.lowercased()
        let matches = all.filter {
            ($0.app.lowercased() == app || $0.bundle.lowercased() == app)
                && (title == nil || $0.title.lowercased().contains(title!))
        }
        // ScreenCaptureKit lists windows front to back, so the first match is the one the user saw last.
        guard let hit = matches.first(where: { $0.onScreen }) ?? matches.first else {
            throw ServiceError("mac_window_not_found", "没有找到这个应用的窗口。可先用 mac_apps 查看名称，或用 open_app 打开。")
        }
        return (hit, SCContentBox(content))
    }

    private func observe(_ args: Object, limit: Int = 300) throws -> View {
        try MacAccessibility.requireTrust()
        let found = try target(args)
        let scale = try MacScreen.image(of: found.window, in: found.content.value).scale
        let root = try MacAccessibility.window(for: found.window)
        let view = View(window: found.window, scale: scale,
                        elements: MacAccessibility.elements(under: root, clip: found.window.frame, limit: limit))
        return view
    }

    /// Rows keep their index in the full listing, so an id stays valid whichever filter produced the reply.
    private func describe(_ view: View, everything: Bool, find: String?) -> [Object] {
        let needle = find?.lowercased()
        return view.elements.enumerated().compactMap { index, element in
            guard everything || needle != nil || element.pressable || element.editable else { return nil }
            if let needle, !element.label.lowercased().contains(needle),
               !(element.value ?? "").lowercased().contains(needle) { return nil }
            var row: Object = [
                "id": "e\(index)", "role": String(element.role.dropFirst(2)), "label": String(element.label.prefix(80)),
                "x": Int((element.frame.midX - view.window.frame.minX) * view.scale),
                "y": Int((element.frame.midY - view.window.frame.minY) * view.scale)]
            if let value = element.value, value != element.label { row["value"] = String(value.prefix(80)) }
            if element.editable { row["edit"] = true }
            if !element.pressable, !element.editable { row["text"] = true }
            return row
        }
    }

    /// Resolves `element: "e12"` against the last `elements` reply for that window.
    private func element(_ args: Object) throws -> (view: View, element: MacElement) {
        let name = try text(args, "element")
        guard name.hasPrefix("e"), let index = Int(name.dropFirst()) else {
            throw ServiceError("invalid_argument", "element 形如 e12，取自最近一次 mac_elements 的结果。")
        }
        let found = try target(args)
        guard let view = lock.withLock({ views[found.window.id] }), view.window.pid == found.window.pid,
              view.window.bundle == found.window.bundle, view.elements.indices.contains(index) else {
            throw ServiceError("mac_element_stale", "这个元素编号已失效，请重新调用 mac_elements。")
        }
        return (view, view.elements[index])
    }

    private func global(_ args: Object, in window: MacWindow, scale: CGFloat) throws -> CGPoint {
        guard let x = args["x"] as? Int, let y = args["y"] as? Int else {
            throw ServiceError("invalid_argument", "需要 element，或窗口截图像素坐标 x 和 y。")
        }
        let point = CGPoint(x: window.frame.minX + CGFloat(x) / scale, y: window.frame.minY + CGFloat(y) / scale)
        guard window.frame.contains(point) else { throw ServiceError("invalid_argument","坐标超出目标窗口。") }
        return point
    }

    private func capture(_ args: Object) throws -> (window: MacWindow, image: CGImage, scale: CGFloat) {
        let found = try target(args)
        let shot = try MacScreen.image(of: found.window, in: found.content.value)
        return (found.window, shot.image, shot.scale)
    }

    private func matches(_ view: View, _ wanted: String, exact: Bool) -> [Int] {
        let needle = wanted.lowercased()
        return view.elements.indices.filter { index in
            let item = view.elements[index]
            let labels = [item.label.lowercased(), (item.value ?? "").lowercased()]
            return exact ? labels.contains(needle) : labels.contains { $0.contains(needle) }
        }
    }

    func handle(op: String, args: Object) throws -> Object {
        let writing = !Self.isRead(op, args: args)
        try beforeStep(writing)
        if writing, let target = args[op == "open_app" ? "name" : "app"] as? String,
           MacControlSettings.refused(target) || ["terminal","终端"].contains(target.lowercased()) {
            throw ServiceError("mac_app_refused","这个应用只允许读取。")
        }
        switch op {
        case "list_apps":
            let content = try MacScreen.content()
            let granted = allowed()
            return ["windows": MacScreen.windows(in: content).map { window -> Object in
                var row = window.summary
                row["control"] = MacControlSettings.refused(window.bundle) ? "refused"
                    : (granted.contains(window.bundle) ? "allowed" : "read_only")
                return row
            }]
        case "screenshot", "ocr":
            let shot = try capture(args)
            var reply: Object = shot.window.summary
            reply["width"] = shot.image.width
            reply["height"] = shot.image.height
            if op == "ocr" || args["ocr"] as? Bool == true {
                reply["ocr"] = try recognizeScreen(shot.image, fast: args["fast"] as? Bool ?? false)
            }
            if op == "screenshot", args["screenshot"] as? Bool != false {
                let png = args["format"] as? String == "png"
                let encoded = try MacScreen.encode(shot.image, scale: min(1, max(0.1, args["scale"] as? Double ?? 0.5)), png: png)
                reply["data"] = encoded.data.base64EncodedString()
                reply["mimeType"] = png ? "image/png" : "image/jpeg"
                reply["imageWidth"] = encoded.width
                reply["imageHeight"] = encoded.height
            }
            return reply
        case "elements":
            let view = try observe(args, limit: min(600, max(20, args["limit"] as? Int ?? 300)))
            lock.withLock {
                if views.count >= 16, views[view.window.id] == nil, let old = views.keys.first { views[old] = nil }
                views[view.window.id] = view
            }
            var reply = view.window.summary
            let rows = describe(view, everything: args["all"] as? Bool == true, find: args["find"] as? String)
            reply["elements"] = rows
            reply["total"] = view.elements.count
            reply["shown"] = rows.count
            return reply
        case "wait_for_text":
            let wanted = try text(args, "text")
            let deadline = Date().addingTimeInterval(Double(min(30_000, max(0, args["timeoutMs"] as? Int ?? 5_000))) / 1000)
            let gone = args["gone"] as? Bool == true
            while true {
                try beforeStep(false)
                let view = try observe(args)
                let hits = matches(view, wanted, exact: args["match"] as? String == "exact")
                if hits.isEmpty == gone { return ["found": !gone, "matches": hits.map { "e\($0)" }] }
                if Date() >= deadline { throw ServiceError("text_timeout", gone ? "文字仍在窗口里。" : "没有等到这段文字。") }
                usleep(200_000)
            }
        case "open_app":
            let name = try text(args, "name")
            let workspace = NSWorkspace.shared
            let location = workspace.urlForApplication(withBundleIdentifier: name)
                ?? ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
                    .map { URL(fileURLWithPath: $0).appendingPathComponent(name + ".app") }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
            guard let location else { throw ServiceError("mac_app_not_found", "没有找到应用「\(name)」。") }
            guard let bundle = Bundle(url: location)?.bundleIdentifier, !MacControlSettings.refused(bundle) else {
                throw ServiceError("mac_app_refused", "这个应用只允许读取。")
            }
            guard allowed().contains(bundle) else {
                throw ServiceError("mac_app_not_allowed", "尚未允许操作「\(name)」。")
            }
            let setup = NSWorkspace.OpenConfiguration()
            setup.activates = false
            setup.addsToRecentItems = false
            workspace.openApplication(at: location, configuration: setup, completionHandler: nil)
            return ["performed": "open_app", "bundle": bundle, "activated": false]
        case "tap_text":
            let wanted = try text(args, "text")
            let view = try observe(args)
            try requireControl(view.window)
            let hits = matches(view, wanted, exact: args["match"] as? String != "contains")
            let choice = args["index"] as? Int ?? 0
            guard hits.indices.contains(choice) else {
                throw ServiceError("text_not_found", "窗口的界面元素里没有这段文字，可改用 ocr 后按坐标 click。",
                                   details: ["matches": hits.count])
            }
            let item = view.elements[hits[choice]]
            if item.pressable { try MacAccessibility.press(item.ref) } else {
                try MacTargetedInput.click(at: CGPoint(x: item.frame.midX, y: item.frame.midY), pid: view.window.pid)
            }
            return ["performed": "tap_text", "element": "e\(hits[choice])", "via": item.pressable ? "press" : "targeted_click"]
        case "click":
            if args["element"] != nil {
                let found = try element(args)
                try requireControl(found.view.window)
                if found.element.pressable {
                    try MacAccessibility.press(found.element.ref)
                    return ["performed": "click", "via": "press"]
                }
                try MacTargetedInput.click(at: CGPoint(x: found.element.frame.midX, y: found.element.frame.midY),
                                           pid: found.view.window.pid)
                return ["performed": "click", "via": "targeted_click"]
            }
            let shot = try capture(args)
            try requireControl(shot.window)
            try MacAccessibility.requireTrust()
            try MacTargetedInput.click(at: try global(args, in: shot.window, scale: shot.scale), pid: shot.window.pid)
            return ["performed": "click", "via": "targeted_click"]
        case "type":
            let string = try text(args, "text")
            if args["element"] != nil {
                let found = try element(args)
                try requireControl(found.view.window)
                if found.element.editable, args["append"] as? Bool != true {
                    try MacAccessibility.setValue(found.element.ref, string)
                    return ["performed": "type", "via": "set_value"]
                }
                if MacAccessibility.insert(string, into: found.element.ref) {
                    return ["performed": "type", "via": "insert"]
                }
                guard MacAccessibility.focus(found.element.ref) else {
                    throw ServiceError("needs_foreground", "这个输入框无法在后台取得焦点。")
                }
                try MacTargetedInput.type(string, pid: found.view.window.pid)
                return ["performed": "type", "via": "targeted_keys", "exact": false]
            }
            let found = try target(args)
            try requireControl(found.window)
            try MacAccessibility.requireTrust()
            try MacAccessibility.requireFocusedWindow(found.window)
            if MacAccessibility.insert(string, pid: found.window.pid) {
                return ["performed": "type", "via": "insert"]
            }
            // Posted keys pass through the app's autocorrect, so the text may not arrive exactly as sent.
            try MacTargetedInput.type(string, pid: found.window.pid)
            return ["performed": "type", "via": "targeted_keys", "exact": false]
        case "key":
            let found = try target(args)
            try requireControl(found.window)
            try MacAccessibility.requireTrust()
            let combo = try MacTargetedInput.parse(try text(args, "key"))
            if !combo.flags.contains(.maskCommand) || (combo.flags == .maskCommand && combo.name == "a") {
                try MacAccessibility.requireFocusedWindow(found.window)
            }
            if combo.flags.contains(.maskCommand) {
                // A background app ignores Command shortcuts, posted or pressed through its menu bar.
                // Only the two with a direct accessibility equivalent are carried out.
                if combo.flags == .maskCommand, combo.name == "a", MacAccessibility.selectAll(pid: found.window.pid) {
                    return ["performed": "key", "via": "select_range"]
                }
                if combo.flags == .maskCommand, combo.name == "w" {
                    // Measured: a never-saved document closed this way vanished without a save prompt.
                    guard let confirm = args["discardUnsaved"] as? NSNumber,
                          CFGetTypeID(confirm) == CFBooleanGetTypeID(), confirm.boolValue else {
                        throw ServiceError("close_needs_confirmation",
                                           "后台关窗可能不提示保存，未保存的内容会丢失。确认可以丢弃时加上 discardUnsaved: true。")
                    }
                    if MacAccessibility.close(try MacAccessibility.window(for: found.window)) {
                        return ["performed": "key", "via": "close_button"]
                    }
                }
                throw ServiceError("needs_foreground", "后台的应用不响应这个快捷键。")
            }
            try MacTargetedInput.key(code: combo.code, flags: combo.flags, pid: found.window.pid)
            return ["performed": "key", "via": "targeted_keys"]
        case "scroll":
            let shot = try capture(args)
            try requireControl(shot.window)
            try MacAccessibility.requireTrust()
            let dx = max(-Int32.max, Int32(clamping: args["dx"] as? Int ?? 0))
            let dy = max(-Int32.max, Int32(clamping: args["dy"] as? Int ?? 0))
            // Same convention as the mobile devices: positive dy reveals content further down.
            try MacTargetedInput.scroll(at: try global(args, in: shot.window, scale: shot.scale),
                                        dx: -dx, dy: -dy, pid: shot.window.pid)
            return ["performed": "scroll", "via": "targeted_scroll"]
        case "move", "drag", "long_press":
            throw ServiceError("needs_foreground", "这个动作需要真实指针，后台模式下不执行。")
        case "batch":
            guard let actions = args["actions"] as? [Object], actions.count <= 128 else {
                throw ServiceError("invalid_argument", "actions 需要最多 128 项的数组。")
            }
            var results: [Object] = []
            let steps = try actions.map { action -> (String, Object) in
                guard let name = action["op"] as? String, name != "batch", let fields = action["args"] as? Object,
                      action["device"] == nil, fields["device"] == nil else {
                    throw ServiceError("invalid_argument", "批次每项需要 op 和 args，不可嵌套或切换设备。")
                }
                return (name,fields)
            }
            for (name, step) in steps {
                var fields = step
                for key in ["app", "title", "window"] where fields[key] == nil { fields[key] = args[key] }
                if name == "wait" {
                    var delay = min(10_000, max(0, fields["ms"] as? Int ?? 0))
                    while delay > 0 {
                        try beforeStep(writing)
                        let slice = min(delay, 100)
                        usleep(UInt32(slice) * 1000)
                        delay -= slice
                    }
                    results.append(["performed": "wait"])
                    continue
                }
                do { results.append(try handle(op: name, args: fields)) } catch let error as ServiceError {
                    var details = error.details
                    details["completed"] = results.count
                    details["results"] = results
                    throw ServiceError(error.code, "已完成 \(results.count) 项。" + error.message, details: details)
                }
            }
            return ["completed": results.count, "results": results]
        default:
            throw ServiceError("unsupported_on_mac", "Mac 后端不支持 \(op)。")
        }
    }

    static func isRead(_ op: String, args: Object = [:]) -> Bool {
        guard op == "batch", let actions = args["actions"] as? [Object] else { return reads.contains(op) }
        return actions.allSatisfy { action in
            guard let name = action["op"] as? String else { return false }
            return name == "wait" || reads.contains(name)
        }
    }
}
