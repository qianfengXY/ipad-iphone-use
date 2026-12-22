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
        let menu = NSMenu(title:"接入 AI 客户端")
        menu.autoenablesItems = false
        func add(_ title: String, _ key: String, copy: Bool = false) {
            let item = menu.addItem(withTitle:title, action:#selector(connect(_:)), keyEquivalent:"")
            item.representedObject = key
            item.tag = copy ? 1 : 0
            item.target = self
            item.isEnabled = !busy
        }
        add("接入 Codex…", "codex")
        add("接入 Claude Desktop…", "claude")
        menu.addItem(.separator())
        add("复制 Codex 配置", "codex", copy:true)
        add("复制通用 MCP 配置（JSON）", "json", copy:true)
        add("复制 Antigravity 配置", "antigravity", copy:true)
        add("复制 DSH（DeepSeek Harness）配置", "dsh", copy:true)
        return menu
    }

    private func notice(_ title: String, _ body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle:"好")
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
            notice("未能检查客户端配置","请重试或使用复制配置。")
            return
        }
        let name = key == "codex" ? "Codex" : "Claude Desktop"
        if info.state == .configured {
            notice("\(name) 已接入",info.message)
            return
        }
        let legacy = info.state == .legacy
        let alert = NSAlert()
        alert.messageText = legacy ? "\(name) 已用旧名称接入" : "允许 \(name) 使用 deviceuse？"
        alert.informativeText = info.message + "\n\n接入后，\(name) 可以通过 MCP 读取设备画面、点击和输入。请只向可信的 AI 会话开放这些工具。"
        // Keep the old entry by default. Adding a second entry requires an explicit choice.
        alert.addButton(withTitle:legacy ? "继续使用 ipaduse" : "接入 deviceuse")
        alert.addButton(withTitle:legacy ? "新增 deviceuse" : "取消")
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
                        self.notice("未能配置客户端", reply.isEmpty ? "请检查安装位置或使用复制配置。" : reply)
                        return
                    }
                    if option == "--check" {
                        self.confirm(key,reply:reply)
                    } else if option == "--print" {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reply,forType:.string)
                        self.notice("配置已复制","把 deviceuse 条目加入客户端配置，保存后重启客户端。已有的 ipaduse 仍可用。同时启用两个名称可能重复加载工具，确认新名称可用后可自行删除旧条目。")
                    } else { self.notice("客户端接入",reply) }
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.notice("无法打开配置工具",error.localizedDescription)
                }
            }
        }
    }
}
