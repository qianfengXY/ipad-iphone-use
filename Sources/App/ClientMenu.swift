import AppKit
import Foundation

/// Client configuration is independent from Bluetooth and never runs during launch.
@MainActor final class ClientMenu: NSObject {
    private let executable: URL
    private var busy = false
    init(bundle: URL) {
        executable = bundle.appendingPathComponent("Contents/MacOS/deviceuse")
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu(title:L("接入 AI 客户端","Connect AI Client"))
        menu.autoenablesItems = false
        func add(_ title: String, _ key: String, copy: Bool = false) {
            let item = menu.addItem(withTitle:title, action:#selector(connect(_:)), keyEquivalent:"")
            item.representedObject = key
            item.tag = copy ? 1 : 0
            item.target = self
            item.isEnabled = !busy
        }
        add(L("接入 Codex…","Connect Codex…"), "codex")
        add(L("接入 Claude Desktop…","Connect Claude Desktop…"), "claude")
        menu.addItem(.separator())
        add(L("复制 Codex 配置","Copy Codex Configuration"), "codex", copy:true)
        add(L("复制通用 MCP 配置（JSON）","Copy MCP Configuration (JSON)"), "json", copy:true)
        add(L("复制 Antigravity 配置","Copy Antigravity Configuration"), "antigravity", copy:true)
        add(L("复制 DSH（DeepSeek Harness）配置","Copy DSH (DeepSeek Harness) Configuration"), "dsh", copy:true)
        return menu
    }

    private func notice(_ title: String, _ body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle:L("好","OK"))
        NSApp.activate()
        alert.runModal()
    }

    private struct Inspection: Decodable {
        enum State: String, Decodable { case new, legacy, configured }
        let state: State
        let message: String
    }

    @objc private func connect(_ item: NSMenuItem) {
        guard !busy, let key = item.representedObject as? String else { return }
        run(key, option:item.tag == 1 ? "--print" : "--check")
    }

    private func confirm(_ key: String, reply: String) {
        guard let info = try? JSONDecoder().decode(Inspection.self,from:Data(reply.utf8)) else {
            notice(L("未能检查客户端配置","Could not check the client's configuration"),L("请重试或使用复制配置。","Try again, or copy the configuration instead."))
            return
        }
        let name = key == "codex" ? "Codex" : "Claude Desktop"
        if info.state == .configured {
            notice(L("\(name) 已接入","\(name) is connected"),info.message)
            return
        }
        let legacy = info.state == .legacy
        let alert = NSAlert()
        alert.messageText = legacy ? L("\(name) 已用旧名称接入","\(name) is connected under the old name") : L("允许 \(name) 使用 deviceuse？","Allow \(name) to use deviceuse?")
        alert.informativeText = info.message + L("\n\n接入后，\(name) 可以通过 MCP 读取设备画面、点击和输入。请只向可信的 AI 会话开放这些工具。","\n\nOnce connected, \(name) can see your device's screen, tap and type through MCP. Only allow this in AI chats you trust.")
        // Keep the old entry by default. Adding a second entry requires an explicit choice.
        alert.addButton(withTitle:legacy ? L("继续使用 ipaduse","Keep Using ipaduse") : L("接入 deviceuse","Connect deviceuse"))
        alert.addButton(withTitle:legacy ? L("新增 deviceuse","Add deviceuse") : L("取消","Cancel"))
        NSApp.activate()
        let choice = alert.runModal()
        guard choice == (legacy ? .alertSecondButtonReturn : .alertFirstButtonReturn) else { return }
        run(key, option:legacy ? "--add-deviceuse" : nil)
    }

    private func run(_ key: String, option: String?) {
        busy = true
        let cli = executable
        DispatchQueue.global(qos:.userInitiated).async {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = cli
            process.arguments = ["setup",key] + [option].compactMap { $0 }
            process.environment = ProcessInfo.processInfo.environment.merging(
                ["DEVICEUSE_LANGUAGE":AppText.chinese ? "zh" : "en"]) { _,new in new }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let ok = process.terminationStatus == 0
                let reply = String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.busy = false
                    guard ok, !reply.isEmpty else {
                        self.notice(L("未能配置客户端","Could not set up the client"), reply.isEmpty ? L("请检查安装位置或使用复制配置。","Check where the client is installed, or copy the configuration instead.") : reply)
                        return
                    }
                    if option == "--check" {
                        self.confirm(key,reply:reply)
                    } else if option == "--print" {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reply,forType:.string)
                        self.notice(L("配置已复制","Configuration copied"),L("把 deviceuse 条目加入客户端配置，保存后重启客户端。已有的 ipaduse 仍可用。同时启用两个名称可能重复加载工具，确认新名称可用后可自行删除旧条目。","Add the deviceuse entry to your client's configuration, save it and restart the client. An existing ipaduse entry still works. Keeping both may load the same tools twice, so you can delete the old entry once the new one works."))
                    } else { self.notice(L("客户端接入","Connect AI Client"),reply) }
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.notice(L("无法打开配置工具","Could not open the setup tool"),error.localizedDescription)
                }
            }
        }
    }
}
