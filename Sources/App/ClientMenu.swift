import AppKit
import Foundation

/// Client configuration is independent from Bluetooth and never runs during launch.
@MainActor final class ClientMenu: NSObject {
    private let executable: URL
    private var busy = false
    init(bundle: URL) {
        executable = bundle.appendingPathComponent("Contents/MacOS/ipaduse")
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
        add("复制 DeepSeek Harness 配置", "dsh", copy:true)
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

    @objc private func connect(_ item: NSMenuItem) {
        guard !busy, let key = item.representedObject as? String else { return }
        let copy = item.tag == 1
        if !copy {
            let name = key == "codex" ? "Codex" : "Claude Desktop"
            let confirm = NSAlert()
            confirm.messageText = "允许 \(name) 使用设备工具？"
            confirm.informativeText = "接入后，\(name) 可以通过 MCP 读取设备画面、点击和输入。请只向可信的 AI 会话开放这些工具。\n\n应用会在当前用户的配置中添加 ipaduse。修改前会备份原文件，已有同名配置将保留。"
            confirm.addButton(withTitle:"接入")
            confirm.addButton(withTitle:"取消")
            NSApp.activate()
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
        }
        busy = true
        let cli = executable
        DispatchQueue.global(qos:.userInitiated).async {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = cli
            process.arguments = ["setup",key] + (copy ? ["--print"] : [])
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
                    if copy {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reply,forType:.string)
                        self.notice("配置已复制","把 ipaduse 条目加入客户端现有的 MCP 配置，保存后重启客户端。")
                    } else { self.notice("已接入",reply) }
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
