import Foundation

// USB HID keyboard usages for a hardware keyboard with the US layout.
struct KeyStroke {
    var modifiers: UInt8
    let usage: UInt8

    static func ascii(_ byte: UInt8, capsLock: Bool = false) throws -> KeyStroke {
        let letter: UInt8
        switch byte {
        case 65...90: letter = byte - 65
        case 97...122: letter = byte - 97
        default:
            if let index = plain.firstIndex(of: byte) { return KeyStroke(modifiers: 0, usage: codes[index]) }
            if let index = shifted.firstIndex(of: byte) { return KeyStroke(modifiers: 2, usage: codes[index]) }
            let controls: [UInt8: UInt8] = [8: 42, 9: 43, 10: 40, 13: 40, 27: 41, 32: 44, 127: 76]
            guard let usage = controls[byte] else {
                throw ServiceError("unsupported_text", "此硬件键盘模式支持美式 ASCII 可打印字符、换行和制表键。")
            }
            return KeyStroke(modifiers: 0, usage: usage)
        }
        let upper = byte <= 90
        return KeyStroke(modifiers: upper != capsLock ? 2 : 0, usage: 4 + letter)
    }

    private static let plain = Array(#"1234567890-=[]\;',./"#.utf8) + [96]
    private static let shifted = Array(#"!@#$%^&*()_+{}|:"<>?~"#.utf8)
    private static let codes: [UInt8] = [30,31,32,33,34,35,36,37,38,39,45,46,47,48,49,51,52,54,55,56,53]

    static func chord(_ name: String) throws -> KeyStroke {
        if name.utf8.count == 1 { return try ascii(name.utf8.first!) }
        var parts = name.lowercased().components(separatedBy: "+")
        let last = parts.removeLast()
        let aliases: [String: UInt8] = ["cmd": 8, "command": 8, "ctrl": 1, "control": 1, "shift": 2,
                                        "option": 4, "alt": 4, "gui": 8]
        var mods: UInt8 = 0
        for part in parts {
            guard let modifier = aliases[part] else { throw ServiceError("invalid_argument", "未知的组合键修饰键。") }
            mods |= modifier
        }
        let named: [String: UInt8] = ["return":40,"enter":40,"escape":41,"esc":41,"backspace":42,"tab":43,
            "space":44,"capslock":57,"insert":73,"home":74,"pageup":75,"delete":76,"end":77,"pagedown":78,
            "right":79,"left":80,"down":81,"up":82]
        if let usage = named[last] { return KeyStroke(modifiers: mods, usage: usage) }
        if last.hasPrefix("f"), let index = UInt8(last.dropFirst()), (1...12).contains(index) {
            return KeyStroke(modifiers: mods, usage: 57 + index)
        }
        guard last.utf8.count == 1, let byte = last.utf8.first else {
            throw ServiceError("invalid_argument", "未知键名。示例为 cmd+space、return 或 escape。")
        }
        var stroke = try ascii(byte)
        stroke.modifiers |= mods
        return stroke
    }

    var pressed: [UInt8] { [0xa1, 1, modifiers, 0, usage, 0, 0, 0, 0, 0] }
    static let released: [UInt8] = [0xa1, 1, 0, 0, 0, 0, 0, 0, 0, 0]
}
