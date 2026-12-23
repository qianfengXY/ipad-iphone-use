import AppKit

/// 中文 / English switch on the first setup screen. A change closes the alert so it can be shown again in the new language.
@MainActor final class LanguagePicker: NSObject {
    static let changed = NSApplication.ModalResponse(rawValue:7001)
    let view = NSSegmentedControl(labels:["中文","English"],trackingMode:.selectOne,target:nil,action:nil)

    override init() {
        super.init()
        view.selectedSegment = AppText.chinese ? 0 : 1
        view.setAccessibilityLabel("语言 / Language")
        view.target = self
        view.action = #selector(change)
        view.sizeToFit()
    }
    @objc private func change() {
        let chinese = view.selectedSegment == 0
        guard chinese != AppText.chinese else { return }
        // Picking the Mac's own language again goes back to following the system.
        (chinese == AppLanguage.systemIsChinese ? AppLanguage.system : (chinese ? .chinese : .english)).save()
        AppText.chinese = chinese
        NSApp.stopModal(withCode:Self.changed)
    }
}

@MainActor final class LanguageMenu: NSObject {
    private let reopen: () throws -> Void
    init(reopen: @escaping () throws -> Void) { self.reopen = reopen }

    func makeMenu() -> NSMenu {
        let menu = NSMenu(title:L("语言","Language"))
        menu.autoenablesItems = false
        let saved = AppLanguage.saved()
        for language in AppLanguage.allCases {
            let row = menu.addItem(withTitle:language.title,action:#selector(choose),keyEquivalent:"")
            row.target = self
            row.tag = language.rawValue
            row.state = language == saved ? .on : .off
            if language == .system { menu.addItem(.separator()) }
        }
        return menu
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let language = AppLanguage(rawValue:sender.tag) else { return }
        language.save()
        guard language.showsChinese != AppText.chinese else { return }
        let alert = NSAlert()
        alert.messageText = L("重新打开 App 后切换为英文","Reopen the app to switch to Chinese")
        alert.informativeText = L("现在重新打开会停止并保存正在进行的录屏，并中断正在进行的操作。设备和配对都会保留。",
                                  "Reopening now stops and saves any recording and interrupts anything in progress. Your devices and pairings are kept.")
        alert.addButton(withTitle:L("现在重新打开","Reopen Now"))
        alert.addButton(withTitle:L("稍后","Later"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try reopen() }
        catch {
            let failure = NSAlert()
            failure.messageText = L("请手动退出并重新打开 App","Quit the app and open it again")
            failure.informativeText = error.localizedDescription
            failure.addButton(withTitle:L("好","OK"))
            failure.runModal()
        }
    }
}

enum AppRelaunch {
    /// Wait for this process to finish its cleanup, then open the same copy of the app.
    static func schedule(console: Bool) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath:"/bin/sh")
        helper.arguments = ["-c",#"""
            n=0; while kill -0 "$1" 2>/dev/null && [ $n -lt 300 ]; do sleep 0.2; n=$((n+1)); done
            if [ -n "$3" ]; then exec /usr/bin/open -a "$2" "$3"; else exec /usr/bin/open "$2"; fi
            """#,"reopen",String(getpid()),Bundle.main.bundlePath,
            console ? (Bundle.main.bundleIdentifier ?? "") + "://preview" : ""]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
    }
}
