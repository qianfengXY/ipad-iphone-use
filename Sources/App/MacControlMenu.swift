import AppKit
import ApplicationServices

/// Policy changes are local UI actions. The worker can read the files but never grants tools access.
@MainActor final class MacControlMenu: NSObject {
    private let settings: MacControlSettings
    private let socket = "ipadused.sock"
    private var current: NSMenu?
    private let help = L("""
        打开后，已接入的客户端可以读取 Mac 窗口。只有勾选的应用允许操作。
        请在「系统设置 → 隐私与安全性」中为「iPad & iPhone Use」开启以下权限。
        「屏幕与系统录音」用于窗口截图和文字识别。
        「辅助功能」用于读取界面元素和后台输入。
        """, """
        When on, connected clients can see this Mac's windows. Only the apps you check can be controlled.
        Allow iPad & iPhone Use in System Settings → Privacy & Security for the two permissions below.
        Screen & System Audio Recording is used for window screenshots and text recognition.
        Accessibility is used to read interface elements and send input in the background.
        """)
    init(support: URL) { settings = MacControlSettings(support:support) }

    @discardableResult private func item(_ menu: NSMenu, _ title: String, _ selector: Selector? = nil) -> NSMenuItem {
        let entry = menu.addItem(withTitle:title,action:selector,keyEquivalent:"")
        entry.target = self
        entry.isEnabled = selector != nil
        return entry
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        current = menu
        let on = settings.enabled
        item(menu,L("启用 Mac 控制","Enable Mac Control"),#selector(toggle)).state = on ? .on : .off
        guard on else {
            item(menu,L("关闭时，客户端无法读取或操作 Mac","When off, clients cannot see or control this Mac"))
            return menu
        }
        let screen = CGPreflightScreenCaptureAccess()
        let access = AXIsProcessTrusted()
        item(menu,screen ? L("屏幕与系统录音 · 已允许","Screen & System Audio Recording · Allowed") : L("设置屏幕与系统录音权限…","Allow Screen & System Audio Recording…"),#selector(screenPermission))
        item(menu,access ? L("辅助功能 · 已允许","Accessibility · Allowed") : L("设置辅助功能权限…","Allow Accessibility…"),#selector(accessibilityPermission))
        menu.addItem(.separator())
        item(menu,L("允许后台操作 · 未勾选的应用只读","Allow Background Control · Unchecked Apps Are View Only"))
        if screen {
            item(menu,L("正在读取窗口…","Loading windows…")).tag = 101
            let menuID = ObjectIdentifier(menu)
            let path = socket
            DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                let response = try? PreviewStream.command("mac_apps",args:[:],path:path,timeoutSeconds:8)
                var apps: [String:String] = [:]
                for row in response?["windows"] as? [[String:Any]] ?? [] {
                    guard let bundle = row["bundle"] as? String, !bundle.isEmpty else { continue }
                    apps[bundle] = row["app"] as? String ?? bundle
                }
                let snapshot = apps
                DispatchQueue.main.async {
                    guard let self, let menu = self.current, ObjectIdentifier(menu) == menuID,
                          let loading = menu.item(withTag:101), self.settings.enabled else { return }
                    menu.removeItem(loading)
                    if response == nil { self.item(menu,L("读取失败，请核对权限并重新打开菜单","Could not load. Check permissions and reopen this menu")) }
                    self.populate(menu,apps:snapshot)
                }
            }
        } else {
            item(menu,L("允许屏幕录制后可查看当前窗口","Allow screen recording to see current windows"))
            populate(menu,apps:[:])
        }
        return menu
    }

    private func populate(_ menu: NSMenu, apps: [String:String]) {
        let grants = MacControlSettings.allowed(at:settings.policy)
        for (id,name) in apps.sorted(by:{ $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
            let denied = MacControlSettings.refused(id)
            let entry = item(menu,denied ? name + L(" · 始终只读"," · Always View Only") : name,denied ? nil : #selector(changeGrant(_:)))
            entry.representedObject = id
            entry.toolTip = id
            entry.state = grants.contains(id) ? .on : .off
        }
        let absent = grants.subtracting(apps.keys)
        if !absent.isEmpty {
            menu.addItem(.separator())
            item(menu,L("暂无窗口 · 可取消授权","No Windows · Uncheck to Remove Access"))
            for id in absent.sorted() {
                let entry = item(menu,id,#selector(changeGrant(_:)))
                entry.representedObject = id
                entry.state = .on
            }
        } else if apps.isEmpty {
            item(menu,L("未授权任何应用","No apps allowed"))
        }
    }

    @objc private func toggle() {
        let next = !settings.enabled
        if next {
            let prompt = NSAlert()
            prompt.messageText = L("启用 Mac 控制？","Enable Mac Control?")
            prompt.informativeText = help
            prompt.addButton(withTitle:L("启用","Enable"))
            prompt.addButton(withTitle:L("取消","Cancel"))
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try settings.setEnabled(next)
            current = nil
            let path = socket
            DispatchQueue.global(qos:.utility).async {
                _ = try? PreviewStream.command("mac_control_state",args:[:],path:path,timeoutSeconds:3)
            }
        } catch { showError(error) }
    }

    @objc private func changeGrant(_ sender: NSMenuItem) {
        guard settings.enabled, let bundle = sender.representedObject as? String else { return }
        do { try settings.setAllowed(bundle,sender.state != .on) }
        catch { showError(error) }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = L("无法保存 Mac 控制设置","Could not save Mac Control settings")
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc private func screenPermission() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        openPrivacy("ScreenCapture")
    }
    @objc private func accessibilityPermission() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        openPrivacy("Accessibility")
    }
    private func openPrivacy(_ pane: String) {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}
