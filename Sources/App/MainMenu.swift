import AppKit
import AVFoundation
import CoreBluetooth
import ServiceManagement

@MainActor final class MainMenu: NSObject, NSApplicationDelegate, NSMenuDelegate, @preconcurrency CBCentralManagerDelegate {
    private let install: AppInstallation
    private let workers: AppWorkers
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private let loginItem = LoginItemControl()
    private lazy var clients = ClientMenu(bundle:install.bundle)
    private var connectOnReady = false
    private var retrySetupUntil = 0.0
    private var portable: Bool { Bundle.main.url(forResource:"python313",withExtension:"zip") != nil }
    private var preview: PreviewWindow?
    private let recordings = RecordingMenu()
    private lazy var macControl = MacControlMenu(support:install.support)
    private var central: CBCentralManager?
    private var cameraRequestPending = false
    private var refreshPending = false
    private var wantsPreview = false
    private var paused = false
    private var draining = false
    private var rows: [[String:Any]] = []
    private var connected: Bool?
    private var activity: PreviewActivity?
    private var note: String?
    private var menuOpened = false
    private var menuTimer: Timer?
    private var statusRows = DeviceStatusRows()
    private var pauseItem: NSMenuItem?

    init(installation: AppInstallation) {
        install = installation
        workers = AppWorkers(installation)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        if let image = menuBarImage() { item.button?.image = image }
        else { item.button?.title = "设备" }
        item.button?.toolTip = "iPad & iPhone Use"
        menu.delegate = self
        item.menu = menu
        if portable {
            let volume = try? install.bundle.resourceValues(forKeys:[.volumeIsReadOnlyKey])
            if volume?.volumeIsReadOnly == true || install.bundle.path.contains("/AppTranslocation/") {
                notice("请先将应用拖入「应用程序」","从「应用程序」文件夹打开 iPad & iPhone Use，再接入 AI 客户端。这样弹出安装盘后，客户端仍能找到应用。")
                NSApp.terminate(nil)
                return
            }
        }
        if install.isolated {
            do {
                try install.activate()
                startServices()
            } catch { note = error.localizedDescription }
            render()
            return
        }
        if install.activated {
            if permissionsReady { startServices() }
            else { note = "设备权限尚未就绪" }
        }
        render()
        if portable && (!install.activated || !permissionsReady) {
            DispatchQueue.main.async { [weak self] in self?.enable() }
        }
    }

    private var permissionsReady: Bool {
        CBManager.authorization == .allowedAlways && AVCaptureDevice.authorizationStatus(for:.video) == .authorized
    }

    private func startServices() {
        do {
            try workers.start()
            note = nil
            if preview == nil {
                preview = PreviewWindow(path:"ipadused.sock")
                preview?.onShow = { [weak self] in self?.refresh() }
                preview?.pairingGuide = { [weak self] in
                    guard let self, self.workers.running else { return false }
                    return PairingGuide.begin(installation:self.install)
                }
            }
            recordings.monitor(status:item,preview:preview)
            refresh()
            if wantsPreview { showPreview() }
        } catch { note = error.localizedDescription }
    }

    @objc private func enable() {
        guard !workers.running, central == nil, !cameraRequestPending else { return }
        do {
            guard try !AppInstallation.legacyIsRunning() else {
                throw AppFailure("旧版设备服务仍在运行。请先退出旧服务，保留原配对后再启用。")
            }
            guard !FileManager.default.fileExists(atPath:install.support.appendingPathComponent(".import-pending").path) else {
                throw AppFailure("设备资料尚在导入。请完成导入后再启用。")
            }
        } catch { notice("暂时无法启用",error.localizedDescription); return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "连接你的 iPad 或 iPhone"
        alert.informativeText = "用数据线连接并解锁设备，出现提示时点「信任」。\n\n接下来请允许蓝牙和摄像头权限。蓝牙用于键盘和指针，摄像头权限用于读取 USB 屏幕画面。手机和平板上无需安装应用。\n\n稍后也可以从 Mac 菜单栏继续设置。"
        alert.addButton(withTitle:"启用设备服务")
        alert.addButton(withTitle:"稍后")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch CBManager.authorization {
        case .allowedAlways: requestCamera()
        case .notDetermined:
            note = "等待蓝牙权限"
            central = CBCentralManager(delegate:self,queue:.main,options:[CBCentralManagerOptionShowPowerAlertKey:false])
        default: permissionHelp("蓝牙")
        }
    }

    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard central === manager, CBManager.authorization != .notDetermined else { return }
        central = nil
        if CBManager.authorization == .allowedAlways { requestCamera() }
        else { permissionHelp("蓝牙") }
    }

    private func requestCamera() {
        if AVCaptureDevice.authorizationStatus(for:.video) == .authorized { finishEnable(); return }
        guard AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined else { permissionHelp("摄像头"); return }
        cameraRequestPending = true
        note = "等待摄像头权限"
        AVCaptureDevice.requestAccess(for:.video) { allowed in
            DispatchQueue.main.async {
                self.cameraRequestPending = false
                if allowed { self.finishEnable() } else { self.permissionHelp("摄像头") }
            }
        }
    }

    private func finishEnable() {
        do {
            guard try !AppInstallation.legacyIsRunning() else { throw AppFailure("旧版设备服务仍在运行。") }
            try install.activate()
            connectOnReady = portable
            retrySetupUntil = ProcessInfo.processInfo.systemUptime + 20
            startServices()
            if let note { notice("服务未启动",note) }
        } catch { notice("启用失败",error.localizedDescription) }
    }

    private func permissionHelp(_ name: String) {
        note = "等待" + name + "权限"
        notice("请允许" + name + "权限","在“系统设置 → 隐私与安全性 → " + name + "”中允许 iPad & iPhone Use，然后再次选择“启用设备服务”。")
    }

    private func notice(_ title: String, _ detail: String) {
        let message = NSAlert()
        message.messageText = title
        message.informativeText = detail
        message.addButton(withTitle:"好")
        NSApp.activate()
        message.runModal()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String:Any]] ?? []
        let known = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        guard urls.contains(where:{ url in
            guard let scheme = url.scheme, known.contains(scheme) else { return false }
            return url.host == "preview" && url.path.isEmpty && url.query == nil && url.fragment == nil && url.user == nil && url.password == nil && url.port == nil
        }) else { return }
        showPreview()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if workers.running { showPreview() } else { item?.button?.performClick(nil) }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        menuTimer?.invalidate()
        preview?.stop()
        recordings.shutdown()
        workers.stop()
    }
    @objc private func addDevice() {
        connectOnReady = false
        preview?.addDevice()
    }
    @objc private func toggleDirect() {
        guard workers.running, let preview else { return }
        let on = !preview.directEnabled
        if on { showPreview() }
        preview.setDirect(on)
    }
    @objc private func showPreview() {
        wantsPreview = true
        guard workers.running, let preview else { return }
        wantsPreview = false
        NSApp.activate()
        preview.show()
    }

    private var statusTitles: [String] {
        guard workers.running else { return [note ?? workers.message] }
        var titles: [String] = []
        if let active = rows.first(where:{ $0["active"] as? Bool == true }) {
            let name = active["name"] as? String ?? "设备"
            let usb = active["wired"] as? Bool == true ? "USB 已连接" : "USB 未连接"
            let hid = connected.map { $0 ? "输入已连接" : "输入未连接" } ?? "正在核对输入连接"
            titles.append("当前设备 · " + name)
            titles.append(usb + " · " + hid)
        } else { titles.append(note ?? workers.message) }
        // Use the preview's current activity on first open, before the menu query completes.
        let latest = preview?.activity ?? activity
        for row in rows {
            let client = (row["id"] as? String).flatMap { latest?.displayClient(for:$0) }
            let state = client?.modeTitle ?? (latest == nil ? row["owner"] as? String : nil) ?? "空闲"
            titles.append((row["name"] as? String ?? "设备") + " · " + state)
        }
        return titles
    }

    private var pauseTitle: String { draining ? "正在暂停…" : (paused ? "恢复控制" : "暂停控制") }

    // Leave the actions and submenus intact while tracking.
    private func updateVisibleStatus() {
        guard menuOpened, menu.highlightedItem?.submenu == nil else { return }
        statusRows.update(statusTitles,in:menu)
        if let pauseItem {
            if pauseItem.title != pauseTitle { pauseItem.title = pauseTitle }
            let enabled = !draining
            if pauseItem.isEnabled != enabled { pauseItem.isEnabled = enabled }
        }
    }

    @discardableResult private func action(_ title: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
        let row = menu.addItem(withTitle:title,action:action,keyEquivalent:"")
        row.target = self
        row.isEnabled = enabled
        return row
    }

    private func render() {
        guard !menuOpened else { return }
        menu.removeAllItems()
        menu.autoenablesItems = false
        statusRows = DeviceStatusRows()
        statusRows.update(statusTitles,in:menu)
        pauseItem = nil
        if workers.running {
            menu.addItem(.separator())
            let mac = menu.addItem(withTitle:"Mac 控制",action:nil,keyEquivalent:"")
            mac.image = NSImage(systemSymbolName:"desktopcomputer",accessibilityDescription:nil)
            mac.submenu = macControl.makeMenu()
            mac.isEnabled = true
            if !install.isolated { action("添加设备…",#selector(addDevice)) }
            // Direct control is switched on the console's own toolbar.
            action("控制台",#selector(showPreview))
            if let preview {
                let devices = menu.addItem(withTitle:"设备",action:nil,keyEquivalent:"")
                devices.submenu = preview.makeDeviceMenu()
                devices.isEnabled = true
            }
            let recording = menu.addItem(withTitle:recordings.title,action:nil,keyEquivalent:"")
            recording.image = NSImage(systemSymbolName:"record.circle",accessibilityDescription:nil)
            recording.submenu = recordings.menu(devices:rows.filter { $0["family"] as? String != "mac" })
            recording.isEnabled = true
            pauseItem = action(pauseTitle,#selector(togglePause),enabled:!draining)
        } else {
            action("启用设备服务…",#selector(enable),enabled:central == nil && !cameraRequestPending)
        }
        menu.addItem(.separator())
        if portable && !install.isolated {
            let setup = menu.addItem(withTitle:"接入 AI 客户端",action:nil,keyEquivalent:"")
            setup.submenu = clients.makeMenu()
            setup.isEnabled = true
            menu.addItem(.separator())
        }
        let login = loginItem.status()
        action("登录时启动",#selector(toggleLogin)).state = login == .enabled ? .on : (login == .requiresApproval ? .mixed : .off)
        if login == .requiresApproval { action("打开登录项设置…",#selector(openLoginSettings)) }
        action("退出",#selector(quit)).keyEquivalent = "q"
    }

    func menuNeedsUpdate(_ menu: NSMenu) { render() }
    func menuWillOpen(_ menu: NSMenu) {
        menuOpened = true
        refresh()
        menuTimer?.invalidate()
        let timer = Timer(timeInterval:2,repeats:true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer,forMode:.common)
        menuTimer = timer
    }
    func menuDidClose(_ menu: NSMenu) { menuOpened = false; menuTimer?.invalidate(); menuTimer = nil }

    private func refresh() {
        guard workers.running, !refreshPending else { return }
        refreshPending = true
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                let ctl = try PreviewStream.command("control_state",args:[:],path:"ipadused.sock",timeoutSeconds:2)
                let result = try PreviewStream.command("list_devices",args:[:],path:"ipadused.sock",timeoutSeconds:4)
                let rows = result["devices"] as? [[String:Any]] ?? []
                let live = (try? PreviewStream.command("control_activity",args:[:],path:"ipadused.sock",timeoutSeconds:2))
                    .flatMap { try? JSONSerialization.data(withJSONObject:$0) }
                    .flatMap { try? JSONDecoder().decode(PreviewActivity.self,from:$0) }
                var connected: Bool?
                if let active = rows.first(where:{ $0["active"] as? Bool == true && $0["wired"] as? Bool == true }), let id = active["id"] as? String {
                    let result = try? PreviewStream.command("device_tool",args:["device":id,"tool":"status","arguments":[:]],path:"ipadused.sock",timeoutSeconds:2)
                    connected = (result?["input"] as? [String:Any])?["connected"] as? Bool
                }
                let writable = connected
                DispatchQueue.main.async {
                    self.refreshPending = false
                    self.rows = rows
                    self.activity = live
                    self.connected = writable
                    self.paused = ctl["paused"] as? Bool == true
                    self.draining = ctl["draining"] as? Bool == true
                    let mobile = rows.filter { $0["family"] as? String != "mac" }
                    self.preview?.setDevicesFromMenu(mobile)
                    if self.connectOnReady {
                        self.connectOnReady = false
                        if mobile.isEmpty { self.preview?.addDevice() }
                        else { self.showPreview() }
                    }
                    self.note = nil
                    self.updateVisibleStatus()
                }
            } catch {
                DispatchQueue.main.async {
                    self.refreshPending = false
                    self.connected = nil
                    self.activity = nil
                    self.rows = []
                    self.note = "等待设备服务"
                    if self.connectOnReady {
                        if ProcessInfo.processInfo.systemUptime < self.retrySetupUntil {
                            DispatchQueue.main.asyncAfter(deadline:.now() + 0.5) { [weak self] in self?.refresh() }
                        } else {
                            self.connectOnReady = false
                            self.notice("服务还没有就绪","请稍后在菜单栏中选择「添加设备…」。")
                        }
                    }
                    self.updateVisibleStatus()
                }
            }
        }
    }
    @objc private func togglePause() {
        let op = paused ? "control_resume" : "control_pause"
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                _ = try PreviewStream.command(op,args:[:],path:"ipadused.sock",timeoutSeconds:5)
                DispatchQueue.main.async { self.refresh() }
            } catch { DispatchQueue.main.async { self.notice("控制状态未确认",error.localizedDescription) } }
        }
    }
    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }
    @objc private func toggleLogin() {
        do {
            try loginItem.toggle()
            render()
        } catch { notice("登录项未能更新",error.localizedDescription) }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
