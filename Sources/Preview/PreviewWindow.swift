import AppKit

// Coalesce backlogged frames before the main thread, keeping at most one image and the newest state.
private final class PreviewInbox {
    private let lock = NSLock()
    private var image: PreviewUpdate?
    private var newest: PreviewUpdate?

    func submit(_ update: PreviewUpdate, deliver: @escaping @MainActor ([PreviewUpdate]) -> Void) {
        let schedule = lock.withLock { () -> Bool in
            let empty = newest == nil
            if image?.packet.epoch != update.packet.epoch { image = nil }
            if update.image != nil { image = update }
            var latest = update
            if latest.packet.devices == nil { latest.packet.devices = newest?.packet.devices }
            newest = latest
            return empty
        }
        if schedule {
            DispatchQueue.main.async {
                let batch = self.lock.withLock { () -> [PreviewUpdate] in
                    defer { self.image = nil; self.newest = nil }
                    guard let newest = self.newest else { return [] }
                    if let image = self.image, newest.image == nil { return [image, newest] }
                    return [newest]
                }
                deliver(batch)
            }
        }
    }
}

private final class PreviewBackground: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

@MainActor final class PreviewWindow: NSObject, NSWindowDelegate, NSMenuDelegate {
    let window: NSWindow
    let canvas = PreviewCanvas()
    let sidebar = ConsoleSidebar()
    private let sidebarToggle = NSButton()
    private var sidebarLeading: NSLayoutConstraint!
    private let controller = NSTextField(labelWithString:"")
    private(set) var activity: PreviewActivity?
    private var resolution = ""
    private var resolutionID: String?
    var onShow: (() -> Void)?
    enum RecordingAction: Equatable {
        case start(String)
        case stop
    }
    var onRecordingAction: ((RecordingAction) -> Void)?
    private let recordButton = NSButton(title:L("录屏","Record"),target:nil,action:nil)
    private var recordingDevice: String?
    private var recorderReady = false
    private var recordingPending = false
    let modes = NSSegmentedControl(labels: [L("仅操作时","Auto"), L("持续实时","Live")], trackingMode: .selectOne, target: nil, action: nil)
    let pin = NSButton(title: L("置顶","Pin"), target: nil, action: nil)
    let directButton = NSButton(title: L("直接操作","Direct Control"), target: nil, action: nil)
    private let backButton = NSButton(title:L("返回","Back"),target:nil,action:nil)
    private let homeButton = NSButton(title: L("主屏幕","Home"), target: nil, action: nil)
    private let switcherButton = NSButton(title:L("多任务","Apps"),target:nil,action:nil)
    private let navigation = NSStackView()
    private var directNote: (text: String, until: Double)?
    var onDirectChange: ((Bool) -> Void)?
    private lazy var directControl = DirectControl(path:path) { [weak self] text in self?.directResult(text) }
    var directEnabled: Bool { directButton.state == .on }
    let stateText = NSTextField(labelWithString: L("连接守护进程…","Connecting to the device service…"))
    private let devicePicker = NSPopUpButton()
    private var deviceID: String?
    private var devices: [PreviewDevice] = []
    private let menuClient = UUID().uuidString
    private var addingDevice = false
    var pairingGuide: (() -> Bool)?
    private weak var pairingName: NSTextField?
    private weak var pairingSource: NSTextField?
    private var progress: NSPanel?
    private let symbol = NSImageView()
    private let statusDot = NSView()
    private let path: String
    private var stream: PreviewStream?
    private var epoch: String?
    private(set) var lastPacket: PreviewPacket?

    init(path: String) {
        self.path = path
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 706),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = L("iPad & iPhone Use · 控制台","iPad & iPhone Use · Console")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 824, height: 385)
        window.delegate = self
        modes.selectedSegment = 0
        modes.target = self
        modes.action = #selector(modeChanged)
        modes.toolTip = L("仅操作时：操作结束后自动暂停。持续实时：一直显示画面。","Auto: pauses when activity stops. Live: always shows the screen.")
        modes.setAccessibilityLabel(L("预览模式","Preview mode"))
        pin.setButtonType(.toggle)
        pin.bezelStyle = .rounded
        pin.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        pin.imagePosition = .imageLeading
        pin.toolTip = L("让预览窗口保持在其他窗口上方","Keep this window on top of others")
        pin.target = self
        pin.action = #selector(pinChanged)
        directButton.setButtonType(.toggle)
        directButton.bezelStyle = .rounded
        directButton.image = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: nil)
        directButton.imagePosition = .imageLeading
        directButton.toolTip = L("开启后，在画面上点按、拖动、滚动和按键都会直接发到设备。供你自己或能操作 Mac 的 AI 使用。","When on, clicks, drags, scrolling and typing on the picture go straight to the device. For you, or for an AI that can use your Mac.")
        directButton.target = self
        directButton.action = #selector(directChanged)
        directButton.setContentCompressionResistancePriority(.required, for:.horizontal)
        navigation.spacing = 4
        for (button, icon, hint) in [
            (backButton,"chevron.backward",L("返回上一页 · 从画面左边缘向右拖动，需 App 支持 ⌘[","Back · Drag right from the left edge. The app must support ⌘[")),
            (homeButton,"house",L("回到主屏幕 · 从画面底边向上拖动后松开","Home · Drag up from the bottom edge and release")),
            (switcherButton,"rectangle.stack",L("多任务 · 从底边上拖，停住再松开。沿底边左右拖动可切换 App","App Switcher · Drag up from the bottom edge, hold, then release. Drag along the bottom edge to switch apps"))
        ] {
            button.bezelStyle = .rounded
            button.image = NSImage(systemSymbolName:icon,accessibilityDescription:nil)
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel(button.title)
            button.setContentCompressionResistancePriority(.required,for:.horizontal)
            button.toolTip = hint
            button.target = self
            button.action = #selector(navigate(_:))
            button.isEnabled = false
            navigation.addArrangedSubview(button)
        }
        navigation.isHidden = true
        devicePicker.addItem(withTitle:L("跟随当前设备","Follow Active Device"))
        devicePicker.target = self
        devicePicker.action = #selector(pickerChanged)
        devicePicker.setAccessibilityLabel(L("预览设备","Preview device"))
        devicePicker.setContentCompressionResistancePriority(.defaultLow, for:.horizontal)
        symbol.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)
        symbol.contentTintColor = .secondaryLabelColor
        stateText.font = .systemFont(ofSize: 12)
        stateText.textColor = .secondaryLabelColor
        stateText.lineBreakMode = .byTruncatingTail
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
        let spacer = NSView()
        sidebarToggle.image = NSImage(systemSymbolName:"sidebar.left",accessibilityDescription:L("切换侧边栏","Toggle sidebar"))
        sidebarToggle.bezelStyle = .rounded
        sidebarToggle.target = self
        sidebarToggle.action = #selector(toggleSidebar)
        sidebarToggle.toolTip = L("显示或隐藏控制台侧边栏","Show or hide the sidebar")
        sidebar.choose = { [weak self] id in self?.choose(id) }
        sidebar.addDevice = { [weak self] in self?.addDevice() }
        recordButton.bezelStyle = .rounded
        recordButton.imagePosition = .imageLeading
        recordButton.target = self
        recordButton.action = #selector(recordPressed)
        recordButton.setContentCompressionResistancePriority(.required,for:.horizontal)
        updateRecording(device:nil,elapsed:"",cropped:false,ready:false,busy:false)
        let bar = NSStackView(views: [sidebarToggle, symbol, devicePicker, spacer, navigation, directButton, modes, recordButton, pin])
        bar.spacing = 10
        bar.alignment = .centerY
        controller.font = .systemFont(ofSize:12,weight:.medium)
        controller.lineBreakMode = .byTruncatingTail
        controller.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        stateText.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let footer = NSStackView(views: [statusDot, stateText, NSView(), controller])
        footer.spacing = 8
        footer.alignment = .centerY
        canvas.clipsToBounds = true
        let root = PreviewBackground()
        window.contentView = root
        let divider = NSBox()
        divider.boxType = .separator
        root.clipsToBounds = true
        for view in [bar, canvas, footer, sidebar, divider] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        sidebarLeading = sidebar.leadingAnchor.constraint(equalTo:root.leadingAnchor)
        NSLayoutConstraint.activate([
            sidebarLeading, sidebar.widthAnchor.constraint(equalToConstant:254),
            sidebar.topAnchor.constraint(equalTo:root.topAnchor),sidebar.bottomAnchor.constraint(equalTo:root.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo:sidebar.trailingAnchor),divider.topAnchor.constraint(equalTo:root.topAnchor),
            divider.bottomAnchor.constraint(equalTo:root.bottomAnchor),divider.widthAnchor.constraint(equalToConstant:1),
            bar.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 12), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -15),
            bar.topAnchor.constraint(equalTo: root.topAnchor), bar.heightAnchor.constraint(equalToConstant: 46),
            symbol.widthAnchor.constraint(equalToConstant: 21), symbol.heightAnchor.constraint(equalToConstant: 21),
            canvas.topAnchor.constraint(equalTo: bar.bottomAnchor), canvas.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor), canvas.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 15), footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor), footer.heightAnchor.constraint(equalToConstant: 30),
            statusDot.widthAnchor.constraint(equalToConstant: 7), statusDot.heightAnchor.constraint(equalToConstant: 7)
        ])
        window.center()
    }

    // Resolve the device that supplied this preview, never an unrelated default device.
    private var recordingTarget: String? {
        let id = deviceID ?? lastPacket?.deviceID
        guard let id, devices.contains(where: { $0.id == id && $0.wired == true }) else { return nil }
        return id
    }

    private func syncRecordButton() {
        let enabled = recorderReady && !recordingPending && (recordingDevice != nil || recordingTarget != nil)
        if recordButton.isEnabled != enabled { recordButton.isEnabled = enabled }
    }

    @objc private func recordPressed() {
        guard recordButton.isEnabled else { return }
        if recordingDevice != nil { onRecordingAction?(.stop) }
        else if let id = recordingTarget { onRecordingAction?(.start(id)) }
    }

    func updateRecording(device: String?, elapsed: String, cropped: Bool, ready: Bool, busy: Bool, starting: Bool = false) {
        recordingDevice = device
        recorderReady = ready
        recordingPending = busy
        let active = device != nil
        let label = starting ? L("准备录屏…","Preparing…") : (active ? L("停止 ","Stop ") + elapsed : (cropped ? L("录屏 · 裁切","Record · Cropped") : L("录屏","Record")))
        recordButton.title = label
        recordButton.image = NSImage(systemSymbolName:active ? "stop.fill" : "record.circle",accessibilityDescription:nil)
        recordButton.contentTintColor = .systemRed
        recordButton.setAccessibilityLabel(starting ? label : active ? L("停止并保存录屏","Stop and save recording") : (cropped ? L("录屏，裁掉顶部","Record, top cropped") : L("录屏","Record")))
        if starting {
            recordButton.toolTip = L("正在连接设备并准备编码。看到计时后再开始操作。","Connecting to the device and preparing. Wait for the timer before you start.")
        } else if active {
            let family = devices.first(where: { $0.id == device })?.type
            let name = family == "ipad" ? "iPad" : (family == "iphone" ? "iPhone" : L("原设备","the original device"))
            recordButton.toolTip = L("停止并保存 ","Stop and save the recording of ") + name + L(" 录屏。切换预览不会更换录屏设备。",". Switching the preview does not change which device is recorded.")
        } else {
            recordButton.toolTip = cropped
                ? L("录制当前设备，裁掉顶部 12%。可在菜单栏「录屏」中关闭裁切。","Records the current device with the top 12% cropped. Turn cropping off in the menu bar under Record.")
                : L("录制当前设备的完整屏幕，包含状态栏和工具栏。录制前请注意隐藏通知。","Records the current device's full screen, including the status bar. Hide notifications before you start.")
        }
        sidebar.setRecording(device:device)
        syncRecordButton()
        layoutNavigation()
    }

    @objc func toggleSidebar() {
        let hidden = !sidebar.isHidden
        sidebar.isHidden = hidden
        sidebarLeading.constant = hidden ? -255 : 0
        window.contentMinSize = hidden ? NSSize(width:570,height:275) : NSSize(width:824,height:385)
        if !hidden && (window.frame.width < 824 || window.frame.height < 413) {
            var size = window.contentLayoutRect.size
            size.width = max(size.width,824)
            size.height = max(size.height,385)
            window.setContentSize(size)
        }
        layoutNavigation()
    }

    func show() {
        onShow?()
        window.makeKeyAndOrderFront(nil)
        if stream == nil { subscribe() }
    }

    @objc func pinChanged() { window.level = pin.state == .on ? .floating : .normal }

    @objc private func directChanged() { setDirect(directButton.state == .on) }

    // Direct control needs the continuous picture, so it holds the preview in that mode.
    func setDirect(_ on: Bool) {
        directButton.state = on ? .on : .off
        // Tint the button while input goes to the device, like the selected preview mode.
        directButton.bezelColor = on ? .controlAccentColor : nil
        // A pushed toggle draws its title in the accent colour, which vanishes on that
        // fill. Keep the title and symbol as they are when the button is off.
        let title = NSAttributedString(string:directButton.title,attributes:[
            .foregroundColor:NSColor.labelColor, .font:directButton.font ?? NSFont.systemFont(ofSize:NSFont.systemFontSize)])
        directButton.attributedTitle = title
        directButton.attributedAlternateTitle = title
        directButton.contentTintColor = on ? .labelColor : nil
        navigation.isHidden = !on
        modes.isHidden = on
        modes.isEnabled = !on
        layoutNavigation()
        syncNavigation()
        directNote = nil
        if on {
            canvas.direct = { [weak self] event, origin in self?.forward(event, origin) }
            canvas.directLeft = { [weak self] in self?.directControl.release() }
            canvas.followAvailable = true
            directControl.follow = { [weak self] available in self?.canvas.followAvailable = available }
            modes.selectedSegment = 1
            window.makeFirstResponder(canvas)
            showDirectState()
        } else {
            canvas.direct = nil
            directControl.stop()
        }
        if stream != nil { subscribe() }
        onDirectChange?(on)
    }

    func windowDidResize(_ notification: Notification) { layoutNavigation() }

    private func layoutNavigation() {
        let width = window.contentLayoutRect.width - (sidebar.isHidden ? 0 : 255)
        let compact = width < (recordingDevice == nil ? 750 : 810)
        symbol.isHidden = directEnabled && width < 650
        for button in [backButton,homeButton,switcherButton] {
            button.imagePosition = compact && button.image != nil ? .imageOnly : .imageLeading
        }
        // English titles are wider, so the pin keeps only its symbol in a narrow window.
        pin.imagePosition = (directEnabled || !AppText.chinese) && compact ? .imageOnly : .imageLeading
    }

    private var canNavigate: Bool {
        directEnabled && lastPacket?.state == "ready" && lastPacket?.sessionRunning == true &&
        lastPacket?.deviceID != nil && canvas.pixelSize != nil && activity?.paused != true
    }

    private func syncNavigation() {
        let enabled = canNavigate
        if !enabled { canvas.cancelGesture() }
        for button in [backButton,homeButton,switcherButton] where button.isEnabled != enabled {
            button.isEnabled = enabled
        }
    }

    @objc private func navigate(_ sender: NSButton) {
        guard canNavigate else { return }
        window.makeFirstResponder(canvas)
        let action: DirectControl.Navigation = sender === backButton ? .back : (sender === homeButton ? .home : .switcher)
        forward(.navigate(action), nil)
    }

    // Events posted by another program carry its process ID. Hardware input carries none.
    private func sourceName(_ event: NSEvent?) -> String {
        let pid = pid_t(event?.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? 0)
        guard pid > 0, pid != getpid() else { return L("本机鼠标键盘","Mac mouse and keyboard") }
        let name = NSRunningApplication(processIdentifier:pid)?.localizedName ?? L("其他程序","Another app")
        return String(name.prefix(24))
    }

    private func forward(_ event: DirectControl.Event, _ origin: NSEvent?) {
        guard directEnabled, let id = lastPacket?.deviceID, let size = canvas.pixelSize else { return }
        switch event {
        case .navigate, .swipe: guard canNavigate else { return }
        default: break
        }
        directControl.submit(event, to:DirectControl.Target(device:id, width:size.width, height:size.height,
                                                            source:sourceName(origin)))
    }

    private func directResult(_ text: String?) {
        directNote = text.map { (serviceText($0), ProcessInfo.processInfo.systemUptime + 4) }
        if directEnabled { showDirectState() }
    }

    private func showDirectState() {
        if let note = directNote, note.until > ProcessInfo.processInfo.systemUptime {
            display(L("直接操作 · ","Direct Control · ") + note.text, color: .systemRed)
        } else if activity?.paused == true { display(L("控制已暂停","Paused"),color:.systemOrange) }
        else { display(canvas.gestureHint ?? L("从黑边拖入 · 左侧返回 · 右侧左滑 · 顶部下拉 · 底部回主屏幕，停住看多任务","Drag in from an edge · Left: Back · Right: swipe left · Top: pull down · Bottom: Home (hold: apps)"),color:.systemTeal) }
    }
    @objc func modeChanged() { subscribe() }

    private func subscribe() {
        stop()
        let connection = PreviewStream()
        stream = connection
        let live = modes.selectedSegment == 1
        if live { display(L("持续取画面期间设备扬声器无声","Device speaker is silent while live"), color: .systemOrange) }
        let inbox = PreviewInbox()
        connection.start(path:path, continuous:live, device:deviceID, displayRate:live && !directEnabled,
                         update: { [weak self, weak connection] update in
            inbox.submit(update) { [weak self, weak connection] batch in
                guard let self, let connection, self.stream === connection else { return }
                for change in batch { self.apply(change) }
            }
        }, offline: { [weak self, weak connection] reason in
            DispatchQueue.main.async {
                guard let self, let connection, self.stream === connection else { return }
                self.epoch = nil
                self.lastPacket = nil
                self.activity = nil
                self.resolution = ""
                self.syncConsole()
                self.canvas.clear()
                self.syncNavigation()
                self.identify(nil)
                self.display(reason, color: .systemOrange)
            }
        })
    }

    private func display(_ text: String, color: NSColor) {
        if stateText.stringValue != text { stateText.stringValue = text; stateText.toolTip = text }
        if statusDot.layer?.backgroundColor != color.cgColor { statusDot.layer?.backgroundColor = color.cgColor }
    }

    private func identify(_ host: String?) {

        symbol.image = NSImage(systemSymbolName: host == "iphone" ? "iphone" : (host == "ipad" ? "ipad" : "rectangle.on.rectangle"),
                               accessibilityDescription: nil)
    }

    private func syncConsole() {
        syncRecordButton()
        let id = deviceID ?? lastPacket?.deviceID ?? devices.first(where:{ $0.active == true })?.id
        let client = id.flatMap { activity?.displayClient(for:$0) }
        let label = client.map { $0.phase == "recent" ? L("最近操作 · ","Last used by ") + $0.displayName : $0.title } ?? (activity == nil ? L("正在连接…","Connecting…") : (activity?.paused == true ? L("控制已暂停","Paused") : L("当前空闲","Idle")))
        if controller.stringValue != label {
            controller.stringValue = label
            controller.toolTip = label
            controller.textColor = client?.phase == "running" ? .systemTeal : .secondaryLabelColor
        }
        sidebar.update(devices:devices,selected:deviceID,current:id,activity:activity,
                       resolution:resolutionID == id ? resolution : "")
    }

    func apply(_ change: PreviewUpdate) {
        let p = change.packet
        if let rows = p.devices { setDevices(rows) }
        activity = p.activity
        if resolutionID != p.deviceID { resolutionID = p.deviceID; resolution = "" }
        if let w = p.width, let h = p.height { resolution = "\(w) × \(h)" }
        if epoch != p.epoch || lastPacket?.deviceID != p.deviceID {
            directNote = nil
            canvas.clear()
            identify(p.activeHost)
            epoch = p.epoch
        }
        lastPacket = p
        syncConsole()
        canvas.update(change)
        syncNavigation()
        switch p.state {
        case "ready" where directEnabled: showDirectState()
        case "switching": display(L("正在切换目标设备…","Switching device…"), color: .systemOrange)
        case "idle" where modes.selectedSegment == 0 && p.sessionRunning == false:
            display(L("已暂停 · 设备声音已恢复","Paused · Device sound is back on"), color: .secondaryLabelColor)
        case "ready" where p.sessionRunning == true:
            if modes.selectedSegment == 1 { display(L("持续取画面期间设备扬声器无声","Device speaker is silent while live"), color: .systemOrange) }
            else { display(L("实时 · 操作结束后自动暂停","Live · Pauses when activity stops"), color: .systemTeal) }
        default:
            let text = p.state == "idle" ? L("等待首帧…","Waiting for the first frame…") : (p.message.map(serviceText) ?? L("等待设备画面…","Waiting for the device's screen…"))
            display(modes.selectedSegment == 1 ? L("持续取画面期间设备扬声器无声 · ","Device speaker is silent while live · ") + text : text, color: .systemOrange)
        }
    }

    func setDevicesFromMenu(_ rows: [[String:Any]]) {
        guard let data = try? JSONSerialization.data(withJSONObject:rows), let devices = try? JSONDecoder().decode([PreviewDevice].self,from:data) else { return }
        setDevices(devices)
        syncConsole()
    }

    private func setDevices(_ rows: [PreviewDevice]) {
        if devices != rows {
            devices = rows
            devicePicker.removeAllItems()
            devicePicker.addItem(withTitle:L("跟随当前设备","Follow Active Device"))
            for row in rows {
                devicePicker.addItem(withTitle:deviceLabel(row))
                devicePicker.lastItem?.representedObject = row.id
            }
            if let id = deviceID {
                if !rows.contains(where: { $0.id == id }) {
                    devicePicker.addItem(withTitle:L("已移除设备","Removed device"))
                    devicePicker.lastItem?.representedObject = id
                }
                devicePicker.selectItem(at: devicePicker.indexOfItem(withRepresentedObject:id))
            }
        }
    }

    private func choose(_ id: String?) {
        NSApp.activate()
        deviceID = id
        let index = id.map { devicePicker.indexOfItem(withRepresentedObject:$0) } ?? 0
        if index >= 0 { devicePicker.selectItem(at:index) }
        canvas.clear()
        epoch = nil
        lastPacket = nil
        syncNavigation()
        syncConsole()
        window.makeKeyAndOrderFront(nil)
        subscribe()
    }

    private func deviceLabel(_ device: PreviewDevice) -> String {
        let duplicates = devices.filter { $0.name.caseInsensitiveCompare(device.name) == .orderedSame }
        return duplicates.count > 1 ? device.name + " · " + String(device.id.suffix(4)) : device.name
    }

    @objc private func pickerChanged() { choose(devicePicker.selectedItem?.representedObject as? String) }
    @objc private func selectItem(_ item: NSMenuItem) { choose(item.representedObject as? String) }

    func makeDeviceMenu() -> NSMenu {
        let menu = NSMenu(title:L("设备","Devices"))
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let follow = menu.addItem(withTitle:L("跟随当前设备","Follow Active Device"),action:#selector(selectItem(_:)),keyEquivalent:"")
        follow.target = self
        follow.state = deviceID == nil ? .on : .off
        for row in devices {
            let client = activity?.displayClient(for:row.id)?.title ?? (activity == nil ? row.owner.map(serviceText) : nil)
            let label = deviceLabel(row) + " · " + (client ?? L("空闲","Idle"))
            let item = menu.addItem(withTitle:label,action:#selector(selectItem(_:)),keyEquivalent:"")
            item.target = self
            item.representedObject = row.id
            item.state = row.id == deviceID ? .on : .off
        }
        menu.addItem(.separator())
        let add = menu.addItem(withTitle:L("添加设备…","Add Device…"),action:#selector(addDevice),keyEquivalent:"")
        add.target = addingDevice ? nil : self
        add.isEnabled = !addingDevice
    }

    private func command(_ op: String, _ fields: [String:Any], startInput: Bool = false, failureHint: String? = nil, success: @escaping @MainActor ([String:Any]) -> Void) {
        let path = self.path
        let args = fields.merging(["clientID":menuClient,"clientName":"设备菜单"]) { _,new in new }
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                if startInput { try PreviewStream.startRegisteredInput() }
                let result = try PreviewStream.command(op,args:args,path:path)
                DispatchQueue.main.async { success(result) }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finishAdding()
                    let alert = NSAlert()
                    alert.messageText = L("添加设备","Add Device")
                    alert.informativeText = [error.localizedDescription, failureHint].compactMap { $0 }.joined(separator:"\n")
                    alert.runModal()
                }
            }
        }
    }

    @objc private func selectedCandidate(_ sender: NSPopUpButton) {
        let row = sender.selectedItem?.representedObject as? [String:String] ?? [:]
        pairingName?.stringValue = row["suggestedName"] ?? ""
        showSuggestionSource(row["suggestedSource"])
    }

    /// A name taken from the system pairing was not read from the wired device: the user checks it.
    static func suggestionNote(_ source: String?) -> String {
        source == "bluetooth_pairing" ? L("此名称来自系统蓝牙配对记录（这台 Mac 唯一配对的手机），不是从设备画面读到的。请核对它是否就是插着线的这部。","This name comes from the Mac's Bluetooth pairings (the only phone paired with this Mac), not from the device's screen. Check that it is the phone you have plugged in.") : ""
    }

    private func showSuggestionSource(_ source: String?) {
        let note = Self.suggestionNote(source)
        pairingSource?.stringValue = note
        pairingSource?.isHidden = note.isEmpty
    }

    private func finishAdding() {
        progress?.orderOut(nil)
        progress = nil
        addingDevice = false
    }

    private func showRegistrationProgress() {
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:390,height:80),
                            styleMask:[.titled],backing:.buffered,defer:false)
        panel.title = L("正在连接并标定","Connecting and Calibrating")
        let spinner = NSProgressIndicator(frame:NSRect(x:24,y:27,width:26,height:26))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        let text = NSTextField(labelWithString:L("请保持设备解锁，标定期间会短暂打开 Safari。","Keep it unlocked. Safari will open briefly."))
        text.frame = NSRect(x:66,y:29,width:315,height:22)
        panel.contentView?.addSubview(spinner)
        panel.contentView?.addSubview(text)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        progress = panel
    }

    @objc func addDevice() {
        guard !addingDevice else { return }
        addingDevice = true
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = L("连接要添加的设备","Connect the device you want to add")
        alert.informativeText = L("用数据线连接并解锁设备，按提示点「信任」。若使用 iPhone，请在「设置 → 辅助功能 → 触控」打开「辅助触控」。\n\n首次使用请先配对蓝牙。已与这台 Mac 配对的设备可以直接继续。","Connect the device with a data cable, unlock it and tap Trust if asked. On iPhone, also turn on Settings → Accessibility → Touch → AssistiveTouch.\n\nIf this is the first time, pair over Bluetooth first. If the device is already paired with this Mac, you can continue.")
        if pairingGuide != nil { alert.addButton(withTitle:L("开始配对","Start Pairing")) }
        alert.addButton(withTitle:L("已配对，继续","Already Paired, Continue"))
        alert.addButton(withTitle:L("取消","Cancel"))
        let button = alert.runModal()
        if let guide = pairingGuide {
            if button == .alertFirstButtonReturn {
                guard guide() else { finishAdding(); return }
            } else if button != .alertSecondButtonReturn { finishAdding(); return }
        } else if button != .alertFirstButtonReturn { finishAdding(); return }
        command("pair_candidates",[:]) { [weak self] result in
            guard let self else { return }
            let rows = result["devices"] as? [[String:String]] ?? []
            guard !rows.isEmpty else {
                self.addingDevice = false
                let empty = NSAlert()
                empty.messageText = L("未发现可登记的有线设备","No connected device found")
                empty.informativeText = L("请检查数据线与“信任”后再试。","Check the cable, make sure you tapped Trust, and try again.")
                empty.runModal()
                return
            }
            let choice = NSAlert()
            choice.messageText = L("登记已配对设备","Register a paired device")
            choice.informativeText = L("核对设备名称。不一致时请填入「设置 → 通用 → 关于本机」里的名称。标定会短暂打开 Safari，请保持设备解锁。","Check the device name. If it's different, enter the name shown in Settings → General → About. Calibration opens Safari briefly, so keep the device unlocked.")
            let pick = NSPopUpButton()
            for (index,row) in rows.enumerated() {
                let suggestion = row["suggestedName"] ?? ""
                let label = suggestion.isEmpty ? row["name"] ?? L("设备","Device") : suggestion
                pick.addItem(withTitle:"\(index+1). " + label)
                pick.lastItem?.representedObject = row
            }
            let name = NSTextField(string:rows[0]["suggestedName"] ?? "")
            self.pairingName = name
            let source = NSTextField(wrappingLabelWithString:"")
            source.font = .systemFont(ofSize:NSFont.smallSystemFontSize)
            source.textColor = .secondaryLabelColor
            source.preferredMaxLayoutWidth = 310
            self.pairingSource = source
            self.showSuggestionSource(rows[0]["suggestedSource"])
            pick.target = self
            pick.action = #selector(self.selectedCandidate(_:))
            name.placeholderString = L("设备名称","Device name")
            let controls = NSStackView(views:rows.count > 1 ? [pick,name,source] : [name,source])
            controls.orientation = .vertical
            controls.alignment = .leading
            controls.frame.size = NSSize(width:320,height:source.isHidden ? 62 : 104)
            name.widthAnchor.constraint(equalToConstant:310).isActive = true
            choice.accessoryView = controls
            choice.addButton(withTitle:L("登记并标定","Register and Calibrate"))
            choice.addButton(withTitle:L("取消","Cancel"))
            choice.window.initialFirstResponder = name
            while true {
                guard choice.runModal() == .alertFirstButtonReturn,
                      rows.indices.contains(pick.indexOfSelectedItem) else { self.finishAdding(); return }
                if !name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { break }
                choice.informativeText = L("请填写「设置 → 通用 → 关于本机」里的设备名称。","Enter the device name shown in Settings → General → About.")
            }
            self.showRegistrationProgress()
            let row = rows[pick.indexOfSelectedItem]
            self.command("register_paired_device", ["family":row["family"] ?? "", "usbID":row["usbID"] ?? "", "name":name.stringValue]) { result in
                guard let id = result["id"] as? String else { self.finishAdding(); return }
                self.command("device_tool", ["device":id, "tool":"calibrate", "arguments":["only":"all"]],
                             startInput:result["bootstrap"] as? Bool == true,
                             failureHint:L("设备已登记。请检查蓝牙连接并保持设备解锁，再从菜单栏选择「添加设备… → 已配对，继续」重新标定。","The device is registered. Check its Bluetooth connection and keep it unlocked, then choose Add Device… → Already Paired, Continue from the menu bar to calibrate again.")) { _ in
                    self.finishAdding()
                    self.choose(id)
                    if self.pairingGuide != nil {
                        let done = NSAlert()
                        done.messageText = L("设备已就绪","Your device is ready")
                        done.informativeText = L("现在可以在菜单栏选择「接入 AI 客户端」，连接 Codex 或 Claude Desktop。","Now choose Connect AI Client from the menu bar to connect Codex or Claude Desktop.")
                        done.addButton(withTitle:L("好","OK"))
                        done.runModal()
                    }
                }
            }
        }
    }

    func stop() { stream?.cancel(); stream = nil }
    func windowDidResignKey(_ notification: Notification) {
        canvas.restoreMouseCoalescing()
        canvas.cancelGesture()
        canvas.showPointer()
        if directEnabled { directControl.release() }
    }
    func windowWillClose(_ notification: Notification) {
        stop()
        if directEnabled { setDirect(false) }
        lastPacket = nil
        activity = nil
        resolution = ""
        epoch = nil
        canvas.clear()
        syncConsole()
        modes.selectedSegment = 0
    }
}
