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
    let modes = NSSegmentedControl(labels: ["仅操作时", "持续实时"], trackingMode: .selectOne, target: nil, action: nil)
    let pin = NSButton(title: "置顶", target: nil, action: nil)
    let stateText = NSTextField(labelWithString: "连接守护进程…")
    private let devicePicker = NSPopUpButton()
    private var deviceID: String?
    private var devices: [PreviewDevice] = []
    private let menuClient = UUID().uuidString
    private var addingDevice = false
    var pairingGuide: (() -> Bool)?
    private weak var pairingName: NSTextField?
    private var progress: NSPanel?
    private let symbol = NSImageView()
    private let statusDot = NSView()
    private let path: String
    private var stream: PreviewStream?
    private var epoch: String?
    private(set) var lastPacket: PreviewPacket?

    init(path: String) {
        self.path = path
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 590),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "iPad & iPhone Use · 预览"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 410, height: 275)
        window.delegate = self
        modes.selectedSegment = 0
        modes.target = self
        modes.action = #selector(modeChanged)
        modes.setAccessibilityLabel("预览模式")
        pin.setButtonType(.toggle)
        pin.bezelStyle = .rounded
        pin.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        pin.imagePosition = .imageLeading
        pin.toolTip = "让预览窗口保持在其他窗口上方"
        pin.target = self
        pin.action = #selector(pinChanged)
        devicePicker.addItem(withTitle:"跟随当前设备")
        devicePicker.target = self
        devicePicker.action = #selector(pickerChanged)
        devicePicker.setAccessibilityLabel("预览设备")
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
        let bar = NSStackView(views: [symbol, devicePicker, spacer, modes, pin])
        bar.spacing = 10
        bar.alignment = .centerY
        let footer = NSStackView(views: [statusDot, stateText])
        footer.spacing = 8
        footer.alignment = .centerY
        canvas.clipsToBounds = true
        let root = PreviewBackground()
        window.contentView = root
        for view in [bar, canvas, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 15), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -15),
            bar.topAnchor.constraint(equalTo: root.topAnchor), bar.heightAnchor.constraint(equalToConstant: 46),
            symbol.widthAnchor.constraint(equalToConstant: 21), symbol.heightAnchor.constraint(equalToConstant: 21),
            canvas.topAnchor.constraint(equalTo: bar.bottomAnchor), canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor), canvas.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 15), footer.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor), footer.heightAnchor.constraint(equalToConstant: 30),
            statusDot.widthAnchor.constraint(equalToConstant: 7), statusDot.heightAnchor.constraint(equalToConstant: 7)
        ])
        window.center()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        if stream == nil { subscribe() }
    }

    @objc func pinChanged() { window.level = pin.state == .on ? .floating : .normal }
    @objc func modeChanged() { subscribe() }

    private func subscribe() {
        stop()
        let connection = PreviewStream()
        stream = connection
        let live = modes.selectedSegment == 1
        if live { display("持续取画面期间设备扬声器无声", color: .systemOrange) }
        let inbox = PreviewInbox()
        connection.start(path: path, continuous: live, device:deviceID, update: { [weak self, weak connection] update in
            inbox.submit(update) { [weak self, weak connection] batch in
                guard let self, let connection, self.stream === connection else { return }
                for change in batch { self.apply(change) }
            }
        }, offline: { [weak self, weak connection] reason in
            DispatchQueue.main.async {
                guard let self, let connection, self.stream === connection else { return }
                self.epoch = nil
                self.lastPacket = nil
                self.canvas.clear()
                self.identify(nil)
                self.display(reason, color: .systemOrange)
            }
        })
    }

    private func display(_ text: String, color: NSColor) {
        if stateText.stringValue != text { stateText.stringValue = text; stateText.toolTip = text }
        statusDot.layer?.backgroundColor = color.cgColor
    }

    private func identify(_ host: String?) {

        symbol.image = NSImage(systemSymbolName: host == "iphone" ? "iphone" : (host == "ipad" ? "ipad" : "rectangle.on.rectangle"),
                               accessibilityDescription: nil)
    }

    private func apply(_ change: PreviewUpdate) {
        let p = change.packet
        if let rows = p.devices { setDevices(rows) }
        window.title = [p.name ?? (p.activeHost == "ipad" ? "iPad" : (p.activeHost == "iphone" ? "iPhone" : "设备")), "预览",
                        p.owner.map { "操作中 · " + $0 }].compactMap { $0 }.joined(separator:" · ")
        if epoch != p.epoch {
            canvas.clear()
            identify(p.activeHost)
            epoch = p.epoch
        }
        lastPacket = p
        canvas.update(change)
        switch p.state {
        case "switching": display("正在切换目标设备…", color: .systemOrange)
        case "idle" where modes.selectedSegment == 0 && p.sessionRunning == false:
            display("已暂停 · 设备声音已恢复", color: .secondaryLabelColor)
        case "ready" where p.sessionRunning == true:
            if modes.selectedSegment == 1 { display("持续取画面期间设备扬声器无声", color: .systemOrange) }
            else { display("实时 · 操作结束后自动暂停", color: .systemTeal) }
        default:
            let text = p.state == "idle" ? "等待首帧…" : (p.message ?? "等待设备画面…")
            display(modes.selectedSegment == 1 ? "持续取画面期间设备扬声器无声 · " + text : text, color: .systemOrange)
        }
    }

    func setDevicesFromMenu(_ rows: [[String:Any]]) {
        guard let data = try? JSONSerialization.data(withJSONObject:rows), let devices = try? JSONDecoder().decode([PreviewDevice].self,from:data) else { return }
        setDevices(devices)
    }

    private func setDevices(_ rows: [PreviewDevice]) {
        if devices != rows {
            devices = rows
            devicePicker.removeAllItems()
            devicePicker.addItem(withTitle:"跟随当前设备")
            for row in rows {
                devicePicker.addItem(withTitle:deviceLabel(row))
                devicePicker.lastItem?.representedObject = row.id
            }
            if let id = deviceID {
                if !rows.contains(where: { $0.id == id }) {
                    devicePicker.addItem(withTitle:"已移除设备")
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
        window.makeKeyAndOrderFront(nil)
        subscribe()
    }

    private func deviceLabel(_ device: PreviewDevice) -> String {
        let duplicates = devices.filter { $0.name.caseInsensitiveCompare(device.name) == .orderedSame }
        return duplicates.count > 1 ? device.name + " · " + device.id : device.name
    }

    @objc private func pickerChanged() { choose(devicePicker.selectedItem?.representedObject as? String) }
    @objc private func selectItem(_ item: NSMenuItem) { choose(item.representedObject as? String) }

    func makeDeviceMenu() -> NSMenu {
        let menu = NSMenu(title:"设备")
        menu.delegate = self
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let follow = menu.addItem(withTitle:"跟随当前设备",action:#selector(selectItem(_:)),keyEquivalent:"")
        follow.target = self
        follow.state = deviceID == nil ? .on : .off
        for row in devices {
            let label = deviceLabel(row) + (row.owner.map { " · " + $0 } ?? " · 空闲")
            let item = menu.addItem(withTitle:label,action:#selector(selectItem(_:)),keyEquivalent:"")
            item.target = self
            item.representedObject = row.id
            item.state = row.id == deviceID ? .on : .off
        }
        menu.addItem(.separator())
        let add = menu.addItem(withTitle:"添加设备…",action:#selector(addDevice),keyEquivalent:"")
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
                    alert.messageText = "添加设备"
                    alert.informativeText = [error.localizedDescription, failureHint].compactMap { $0 }.joined(separator:"\n")
                    alert.runModal()
                }
            }
        }
    }

    @objc private func selectedCandidate(_ sender: NSPopUpButton) {
        pairingName?.stringValue = sender.selectedItem?.representedObject as? String ?? ""
    }

    private func finishAdding() {
        progress?.orderOut(nil)
        progress = nil
        addingDevice = false
    }

    private func showRegistrationProgress() {
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:390,height:80),
                            styleMask:[.titled],backing:.buffered,defer:false)
        panel.title = "正在连接并标定"
        let spinner = NSProgressIndicator(frame:NSRect(x:24,y:27,width:26,height:26))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        let text = NSTextField(labelWithString:"请保持设备解锁，标定期间会短暂打开 Safari。")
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
        alert.messageText = "连接要添加的设备"
        alert.informativeText = "用数据线连接并解锁设备，按提示点「信任」。若使用 iPhone，请在「设置 → 辅助功能 → 触控」打开「辅助触控」。\n\n首次使用请先配对蓝牙。已与这台 Mac 配对的设备可以直接继续。"
        if pairingGuide != nil { alert.addButton(withTitle:"开始配对") }
        alert.addButton(withTitle:"已配对，继续")
        alert.addButton(withTitle:"取消")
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
                empty.messageText = "未发现可登记的有线设备"
                empty.informativeText = "请检查数据线与“信任”后再试。"
                empty.runModal()
                return
            }
            let choice = NSAlert()
            choice.messageText = "登记已配对设备"
            choice.informativeText = "核对设备名称。不一致时请填入「设置 → 通用 → 关于本机」里的名称。标定会短暂打开 Safari，请保持设备解锁。"
            let pick = NSPopUpButton()
            for (index,row) in rows.enumerated() {
                let suggestion = row["suggestedName"] ?? ""
                let label = suggestion.isEmpty ? row["name"] ?? "设备" : suggestion
                pick.addItem(withTitle:"\(index+1). " + label)
                pick.lastItem?.representedObject = suggestion
            }
            let name = NSTextField(string:rows[0]["suggestedName"] ?? "")
            self.pairingName = name
            pick.target = self
            pick.action = #selector(self.selectedCandidate(_:))
            name.placeholderString = "设备名称"
            let controls = NSStackView(views:rows.count > 1 ? [pick,name] : [name])
            controls.orientation = .vertical
            controls.alignment = .leading
            controls.frame.size = NSSize(width:320,height:62)
            name.widthAnchor.constraint(equalToConstant:310).isActive = true
            choice.accessoryView = controls
            choice.addButton(withTitle:"登记并标定")
            choice.addButton(withTitle:"取消")
            choice.window.initialFirstResponder = name
            while true {
                guard choice.runModal() == .alertFirstButtonReturn,
                      rows.indices.contains(pick.indexOfSelectedItem) else { self.finishAdding(); return }
                if !name.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { break }
                choice.informativeText = "请填写「设置 → 通用 → 关于本机」里的设备名称。"
            }
            self.showRegistrationProgress()
            let row = rows[pick.indexOfSelectedItem]
            self.command("register_paired_device", ["family":row["family"] ?? "", "usbID":row["usbID"] ?? "", "name":name.stringValue]) { result in
                guard let id = result["id"] as? String else { self.finishAdding(); return }
                self.command("device_tool", ["device":id, "tool":"calibrate", "arguments":["only":"all"]],
                             startInput:result["bootstrap"] as? Bool == true,
                             failureHint:"设备已登记。请检查蓝牙连接并保持设备解锁，再从菜单栏选择「添加设备… → 已配对，继续」重新标定。") { _ in
                    self.finishAdding()
                    self.choose(id)
                    if self.pairingGuide != nil {
                        let done = NSAlert()
                        done.messageText = "设备已就绪"
                        done.informativeText = "现在可以在菜单栏选择「接入 AI 客户端」，连接 Codex 或 Claude Desktop。"
                        done.addButton(withTitle:"好")
                        done.runModal()
                    }
                }
            }
        }
    }

    func stop() { stream?.cancel(); stream = nil }
    func windowWillClose(_ notification: Notification) {
        stop()
        modes.selectedSegment = 0
    }
}
