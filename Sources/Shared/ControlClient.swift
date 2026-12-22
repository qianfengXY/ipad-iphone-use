import Darwin
import Foundation

// Display metadata only. Authorization and leases always use the original session ID.
// Don't put process IDs, executable paths, arguments or environment values into the preview.
enum ControlClient {
    // Sessions opened by the interactive preview. The text after the prefix names where the
    // pointer events came from, and is shown as written.
    static let directPrefix = "直接操作"

    private static func key(_ value: String) -> String {
        value.prefix(96).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func known(_ label: String) -> String? {
        switch key(label) {
        case "codex", "codexmcpclient", "codexclirs", "codexcli", "codexdesktop", "codexapp",
             "openaicodex", "comopenaicodex", "codexappserver": return "Codex"
        case "claude", "claudeai", "anthropicclaude": return "Claude"
        case "claudedesktop", "claudefordesktop", "comanthropicclaudefordesktop",
             "remotetoolsbridge": return "Claude Desktop"
        case "claudecode", "claudecodecli", "anthropicaiclaudecode", "claudecli": return "Claude Code"
        case "antigravity", "googleantigravity", "comgoogleantigravity", "antigravityide",
             "antigravitymcp", "antigravitymcpclient", "antigravityagent", "antigravitycli": return "Antigravity"
        case "dsh", "dshmcpclient", "deepseekharness", "deepseekharnessdsh", "deepseekaidshmcpclient",
             "comdeepseekdsh", "deepseekdsh", "deepseekaidsh": return "DSH"
        default: return nil
        }
    }

    private static func generic(_ name: String) -> Bool {
        name.hasPrefix("终端 ") || ["", "终端", "本地客户端", "mcp客户端", "mcp", "mcpclient",
            "modelcontextprotocolclient", "client", "unknown", "unknownclient", "mcpclientstdio",
            "mcpclientpython", "mcpsdk", "mcpclienttypescript", "python", "node", "stdio"].contains(key(name))
    }

    static func display(_ raw: String, title: String = "", hint: String = "",
                        host: () -> String? = { nil }) -> String {
        let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if let product = known(name) ?? known(title) { return product }
        let fallback = name.hasPrefix("终端") ? "终端" : "未识别客户端"
        if generic(name) {
            if let product = host() ?? known(hint) { return product }
        }
        let text = generic(name) ? title : name
        // Keep ordinary names for other MCP clients. Never render paths, account labels or opaque IDs.
        guard !generic(text), text.count <= 48, UUID(uuidString:text) == nil,
              text.range(of:#"^[\p{L}\p{N}][\p{L}\p{N} ._()+-]*$"#, options:.regularExpression) != nil,
              text.range(of:#"[0-9a-fA-F]{16,}"#, options:.regularExpression) == nil else { return fallback }
        return text
    }

    // Inspect only this same-user socket's caller chain. A CLI may have launched through a shell
    // or node. Stop at a normal terminal or a different user, and never read command lines.
    private static func peer(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue:pid))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 1 else { return nil }
        return pid
    }

    static func host(_ fd: Int32) -> String? {
        guard var pid = peer(fd) else { return nil }
        for _ in 0..<12 {
            var info = proc_bsdinfo()
            let bytes = Int32(MemoryLayout.size(ofValue:info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
                  info.pbi_uid == geteuid() else { break }
            var buffer = [CChar](repeating:0,count:256)
            if proc_name(pid,&buffer,UInt32(buffer.count)) > 0 {
                let name = String(cString:buffer)
                if let label = known(name) { return label }
                switch key(name) {
                case "antigravityhelper", "antigravityhelperplugin": return "Antigravity"
                case "claudehelper", "claudehelperplugin": return "Claude Desktop"
                case "codexhelper", "codexhelperplugin": return "Codex"
                case "deepseekharnesshelper": return "DSH"
                case "terminal", "iterm2", "weztermgui", "ghostty": return nil
                default: break
                }
            }
            guard info.pbi_ppid > 1, info.pbi_ppid != info.pbi_pid else { break }
            pid = pid_t(info.pbi_ppid)
        }
        return nil
    }

    static func identify(_ socket: Int32, _ fields: [String:Any]) -> [String:Any] {
        var args = fields
        // Only our supervising app can originate a recovery check or a direct preview session.
        args.removeValue(forKey:"_inputCheck")
        args.removeValue(forKey:"_directControl")
        let title = args.removeValue(forKey:"clientTitle") as? String ?? ""
        let hint = args.removeValue(forKey:"clientHint") as? String ?? ""
        guard args["clientID"] is String else { return args }
        let name = args["clientName"] as? String ?? ""
        if name == "输入恢复检查" {
            if peer(socket) == getppid() {
                args["_inputCheck"] = true
            } else {
                args["clientName"] = "未识别客户端"
            }
            return args
        }
        if name == "设备菜单" { return args }
        if name.hasPrefix(directPrefix) {
            if peer(socket) == getppid() {
                args["_directControl"] = true
            } else {
                args["clientName"] = "未识别客户端"
            }
            return args
        }
        args["clientName"] = display(name,title:title,hint:hint) { host(socket) }
        return args
    }
}
