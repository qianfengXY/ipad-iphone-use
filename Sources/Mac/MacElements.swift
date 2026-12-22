import AppKit
import ApplicationServices
import Foundation

/// One control read from the accessibility tree. `frame` uses global display points with a top-left origin.
struct MacElement {
    let ref: AXUIElement
    let role: String
    let label: String
    let value: String?
    let frame: CGRect
    let pressable: Bool
    let editable: Bool
}

enum MacAccessibility {
    static func requireTrust() throws {
        guard AXIsProcessTrusted() else {
            throw ServiceError("accessibility_denied",
                               "无法读取或操作 Mac 应用的界面。请在「系统设置 → 隐私与安全性 → 辅助功能」允许 iPad & iPhone Use。")
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func text(_ element: AXUIElement, _ name: String) -> String? {
        guard let value = attribute(element, name) else { return nil }
        if let string = value as? String { return string.isEmpty ? nil : string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute as String),
              let extent = attribute(element, kAXSizeAttribute as String),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        (attribute(element, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }

    /// The accessibility window that matches a captured window. Public API has no window-number lookup, so match the frame.
    static func window(for target: MacWindow) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        let candidates = (attribute(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        var best: (element: AXUIElement, distance: CGFloat)?
        for candidate in candidates {
            guard let area = frame(candidate) else { continue }
            var distance = abs(area.minX - target.frame.minX) + abs(area.minY - target.frame.minY)
                + abs(area.width - target.frame.width) + abs(area.height - target.frame.height)
            if text(candidate, kAXTitleAttribute as String) ?? "" != target.title { distance += 0.5 }
            if best == nil || distance < best!.distance { best = (candidate, distance) }
        }
        guard let best, best.distance < 12 else {
            throw ServiceError("mac_elements_unavailable", "这个窗口没有提供可读取的界面元素，可改用截图和文字识别。")
        }
        return best.element
    }

    private static let roles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXSlider", "AXLink", "AXDisclosureTriangle", "AXSwitch",
        "AXIncrementor", "AXMenuItem", "AXMenuBarItem", "AXStaticText", "AXRow", "AXCell", "AXTabGroup", "AXImage"]
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]

    static func elements(under root: AXUIElement, clip: CGRect, limit: Int) -> [MacElement] {
        var found: [MacElement] = []
        var visited = 0
        func walk(_ element: AXUIElement, depth: Int) {
            guard found.count < limit, visited < 6000, depth < 48 else { return }
            visited += 1
            let role = text(element, kAXRoleAttribute as String) ?? ""
            if roles.contains(role), role != "AXSecureTextField", let area = frame(element),
               area.width > 1, area.height > 1, area.intersects(clip) {
                var names: CFArray?
                let actions = AXUIElementCopyActionNames(element, &names) == .success ? (names as? [String] ?? []) : []
                var settable = DarwinBoolean(false)
                let canSet = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success
                    && settable.boolValue && textRoles.contains(role)
                let label = text(element, kAXTitleAttribute as String) ?? text(element, kAXDescriptionAttribute as String)
                    ?? text(element, kAXPlaceholderValueAttribute as String) ?? ""
                let value = text(element, kAXValueAttribute as String)
                let pressable = actions.contains(kAXPressAction as String)
                if pressable || canSet || !(label.isEmpty && (value ?? "").isEmpty) {
                    found.append(MacElement(ref: element, role: role, label: label, value: value, frame: area,
                                            pressable: pressable, editable: canSet))
                }
            }
            for child in children(element) { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    static func press(_ element: AXUIElement) throws {
        let status = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard status == .success else {
            throw ServiceError("mac_action_failed", "应用没有接受这次按下。", details: ["ax": Int(status.rawValue)])
        }
    }

    static func setValue(_ element: AXUIElement, _ string: String) throws {
        let status = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, string as CFString)
        guard status == .success else {
            throw ServiceError("mac_action_failed", "应用没有接受这段文字。", details: ["ax": Int(status.rawValue)])
        }
    }

    static func focus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Writes at the caret of a text element. Autocorrect and auto-capitalisation do not touch text set this way.
    static func insert(_ string: String, into element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, string as CFString) == .success
    }

    /// Same, for whichever element the app itself considers focused.
    static func insert(_ string: String, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let focused = attribute(app, kAXFocusedUIElementAttribute as String),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return insert(string, into: focused as! AXUIElement)
    }

    /// Process-directed keys cannot be scoped to an arbitrary background window.
    static func requireFocusedWindow(_ target: MacWindow) throws {
        let app = AXUIElementCreateApplication(target.pid)
        let expected = try window(for:target)
        let focus = attribute(app,kAXFocusedUIElementAttribute as String)
        let focused = focus.flatMap { value -> CFTypeRef? in
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return attribute(value as! AXUIElement,kAXWindowAttribute as String)
        } ?? attribute(app,kAXFocusedWindowAttribute as String)
        if let focused, CFEqual(expected,focused) { return }
        if focused == nil, let windows = attribute(app,kAXWindowsAttribute as String) as? [AXUIElement],
           windows.count == 1, CFEqual(windows[0],expected) { return }
        throw ServiceError("needs_foreground","指定窗口没有应用内焦点，已停止输入以免影响其他文稿。")
    }

    /// Selects all text of the app's focused text element, the background equivalent of Command-A.
    static func selectAll(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let focused = attribute(app, kAXFocusedUIElementAttribute as String),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        guard let count = (attribute(element, kAXNumberOfCharactersAttribute as String) as? NSNumber)?.intValue else { return false }
        var range = CFRange(location: 0, length: count)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    /// Presses a window's own close button, the background equivalent of Command-W.
    static func close(_ window: AXUIElement) -> Bool {
        guard let button = attribute(window, kAXCloseButtonAttribute as String),
              CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    }

    /// Measured on macOS 27.2: a background app accepts this press and then does nothing, so callers must not rely on it.
    static func pressMenuShortcut(pid: pid_t, character: String, flags: CGEventFlags) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = attribute(app, kAXMenuBarAttribute as String),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        // AXMenuItemCmdModifiers: 0 is Command alone; 1 adds Shift, 2 Option, 4 Control.
        var wanted = 0
        if flags.contains(.maskShift) { wanted |= 1 }
        if flags.contains(.maskAlternate) { wanted |= 2 }
        if flags.contains(.maskControl) { wanted |= 4 }
        var visited = 0
        func search(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            guard visited < 4000, depth < 8 else { return nil }
            visited += 1
            if text(element, kAXMenuItemCmdCharAttribute as String)?.lowercased() == character {
                let held = (attribute(element, kAXMenuItemCmdModifiersAttribute as String) as? NSNumber)?.intValue ?? 0
                if held == wanted { return element }
            }
            for child in children(element) {
                if let hit = search(child, depth: depth + 1) { return hit }
            }
            return nil
        }
        guard let item = search(bar as! AXUIElement, depth: 0) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }
}

/// Keyboard and pointer events delivered to one process. The global pointer and the frontmost app stay untouched.
enum MacTargetedInput {
    private static let keys: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "forwarddelete": 117]
    private static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate,
        "option": .maskAlternate, "ctrl": .maskControl, "control": .maskControl]

    private static func source() throws -> CGEventSource {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw ServiceError("mac_event_unavailable", "系统没有提供事件通道。")
        }
        return source
    }

    static func parse(_ combo: String) throws -> (name: String, code: CGKeyCode, flags: CGEventFlags) {
        var flags: CGEventFlags = []
        var main: (String, CGKeyCode)?
        for part in combo.lowercased().split(separator: "+").map(String.init) {
            if let flag = modifiers[part] { flags.insert(flag) } else if let value = keys[part] { main = (part, value) } else {
                throw ServiceError("invalid_argument", "不认识的按键：\(part)")
            }
        }
        guard let main else { throw ServiceError("invalid_argument", "组合键里缺少主键。") }
        return (main.0, main.1, flags)
    }

    static func key(code: CGKeyCode, flags: CGEventFlags, pid: pid_t) throws {
        let origin = try source()
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: origin, virtualKey: code, keyDown: down) else {
                throw ServiceError("mac_event_unavailable", "无法创建按键事件。")
            }
            event.flags = flags
            event.postToPid(pid)
            usleep(12_000)
        }
    }

    static func type(_ string: String, pid: pid_t) throws {
        let origin = try source()
        let units = Array(string.utf16)
        var start = 0
        while start < units.count {
            var end = min(start + 16, units.count)
            // Keep a surrogate pair inside one event.
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            let slice = Array(units[start..<end])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: origin, virtualKey: 0, keyDown: down) else {
                    throw ServiceError("mac_event_unavailable", "无法创建输入事件。")
                }
                event.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: slice)
                event.postToPid(pid)
            }
            usleep(10_000)
            start = end
        }
    }

    static func click(at point: CGPoint, pid: pid_t) throws {
        let origin = try source()
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: origin, mouseType: kind, mouseCursorPosition: point,
                                      mouseButton: .left) else {
                throw ServiceError("mac_event_unavailable", "无法创建点击事件。")
            }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.postToPid(pid)
            usleep(25_000)
        }
    }

    static func scroll(at point: CGPoint, dx: Int32, dy: Int32, pid: pid_t) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: try source(), units: .pixel, wheelCount: 2,
                                  wheel1: dy, wheel2: dx, wheel3: 0) else {
            throw ServiceError("mac_event_unavailable", "无法创建滚动事件。")
        }
        event.location = point
        event.postToPid(pid)
    }
}
