import AppKit

private final class ConsoleDocument: NSView {
    override var isFlipped: Bool { true }
}

// Native button semantics, with a second line for per-device state.
@MainActor private final class SidebarRow: NSButton {
    private let glyph = NSImageView()
    private let heading = NSTextField(labelWithString:"")
    private let badge = NSTextField(labelWithString:"")
    private let detail = NSTextField(labelWithString:"")
    private let indicator = NSImageView()
    private var highlightedRow = false
    var invoke: ((NSButton) -> Void)?

    init(_ label: String, _ symbol: String, tall: Bool = false) {
        super.init(frame:.zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(run)
        wantsLayer = true
        layer?.cornerRadius = 8
        heading.font = .systemFont(ofSize:13,weight:tall ? .medium : .regular)
        detail.font = .systemFont(ofSize:12)
        badge.font = .systemFont(ofSize:11.5,weight:.medium)
        badge.setContentCompressionResistancePriority(.required,for:.horizontal)
        badge.setContentHuggingPriority(.required,for:.horizontal)
        for text in [heading,detail] {
            text.lineBreakMode = .byTruncatingTail
            text.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        }
        let header = NSStackView(views:[heading,NSView(),badge])
        header.alignment = .centerY
        header.spacing = 3
        let stack = NSStackView(views:tall ? [header,detail] : [heading])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        if tall { header.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive = true }
        for view in [glyph,stack,indicator] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant:tall ? 58 : 31),
            glyph.leadingAnchor.constraint(equalTo:leadingAnchor,constant:9),
            glyph.centerYAnchor.constraint(equalTo:centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant:21), glyph.heightAnchor.constraint(equalToConstant:21),
            stack.leadingAnchor.constraint(equalTo:glyph.trailingAnchor,constant:9),
            stack.trailingAnchor.constraint(equalTo:indicator.leadingAnchor,constant:-4),
            stack.centerYAnchor.constraint(equalTo:centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant:14), indicator.heightAnchor.constraint(equalToConstant:14),
            indicator.centerYAnchor.constraint(equalTo:centerYAnchor), indicator.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-9)
        ])
        configure(label,symbol)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    @objc private func run() { invoke?(self) }

    func configure(_ label: String, _ symbol: String, text: String = "", selected: Bool = false,
                   tint: NSColor = .secondaryLabelColor, marker: String? = nil, status: String = "") {
        heading.stringValue = label
        detail.stringValue = text
        detail.textColor = text.hasSuffix("—") ? .secondaryLabelColor : .labelColor
        badge.stringValue = status
        badge.textColor = tint
        glyph.image = NSImage(systemSymbolName:symbol,accessibilityDescription:nil)
        glyph.contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
        indicator.image = marker.flatMap { NSImage(systemSymbolName:$0,accessibilityDescription:nil) }
        indicator.contentTintColor = marker == "record.circle.fill" ? .systemRed : .secondaryLabelColor
        highlightedRow = selected
        paint()
        toolTip = [label,status,text].filter { !$0.isEmpty }.joined(separator:" · ")
        setAccessibilityLabel(toolTip)
        setAccessibilitySelected(selected)
    }
    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = highlightedRow ? NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor : nil
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint() }
}

@MainActor final class ConsoleSidebar: NSVisualEffectView {
    var addDevice: (() -> Void)?
    var choose: ((String?) -> Void)?
    private let column = NSStackView()
    private let rows = NSStackView()
    private let follow = SidebarRow(L("跟随当前设备","Follow Active Device"),"scope")
    private let count = NSTextField(labelWithString:L("设备","Devices"))
    private let macClient = NSTextField(labelWithString:"")
    private let info = NSTextField(labelWithString:L("设备信息","Device Info"))
    private let currentClient = NSTextField(labelWithString:"")
    private let currentMode = NSTextField(labelWithString:"")
    private let currentPhase = NSTextField(labelWithString:"")
    private let lastClient = NSTextField(labelWithString:"")
    private let usb = NSTextField(labelWithString:"")
    private let pair = NSTextField(labelWithString:"")
    private let calibration = NSTextField(labelWithString:"")
    private let dimensions = NSTextField(labelWithString:"")
    private let empty = NSTextField(labelWithString:L("  尚无设备，请先添加","  No devices yet. Add one first."))
    private var deviceRows: [String:SidebarRow] = [:]
    private var devices: [PreviewDevice] = []
    private var activity: PreviewActivity?
    private var selected: String?
    private var current: String?
    private var resolution = ""
    private var recording: String?
    private var recentNames: [String:String] = [:]
    private var expirations: [String:TimeInterval] = [:]

    init() {
        super.init(frame:.zero)
        material = .sidebar
        blendingMode = .withinWindow
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let document = ConsoleDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        column.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        for stack in [column,rows] {
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 2
        }
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo:topAnchor), scroll.bottomAnchor.constraint(equalTo:bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo:leadingAnchor), scroll.trailingAnchor.constraint(equalTo:trailingAnchor),
            document.widthAnchor.constraint(equalTo:clip.widthAnchor),
            document.leadingAnchor.constraint(equalTo:clip.leadingAnchor), document.topAnchor.constraint(equalTo:clip.topAnchor),
            column.leadingAnchor.constraint(equalTo:document.leadingAnchor,constant:10),
            column.trailingAnchor.constraint(equalTo:document.trailingAnchor,constant:-10),
            column.topAnchor.constraint(equalTo:document.topAnchor,constant:12),
            column.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-12)
        ])
        func add(_ v: NSView) {
            column.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo:column.widthAnchor).isActive = true
        }
        func section(_ title: NSTextField, first: Bool = false) {
            if !first {
                let line = NSBox()
                line.boxType = .separator
                column.setCustomSpacing(10,after:column.arrangedSubviews.last!)
                add(line)
                column.setCustomSpacing(8,after:line)
            }
            title.font = .systemFont(ofSize:11,weight:.semibold)
            title.textColor = .secondaryLabelColor
            title.lineBreakMode = .byTruncatingTail
            let group = NSStackView(views:[title,NSView()])
            group.edgeInsets = NSEdgeInsets(top:3,left:9,bottom:4,right:9)
            add(group)
        }
        section(count,first:true)
        follow.invoke = { [weak self] _ in self?.choose?(nil) }
        add(follow)
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize:12)
        rows.addArrangedSubview(empty)
        add(rows)
        macClient.font = .systemFont(ofSize:12,weight:.medium)
        macClient.lineBreakMode = .byTruncatingTail
        add(macClient)
        let addButton = SidebarRow(L("添加设备…","Add Device…"),"plus")
        addButton.invoke = { [weak self] _ in self?.addDevice?() }
        add(addButton)
        section(info)
        for (title,field) in [(L("控制客户端","Client"),currentClient),(L("控制方式","Control"),currentMode),(L("操作状态","Status"),currentPhase),(L("最近操作","Last used by"),lastClient),("USB",usb),(L("蓝牙配对","Bluetooth"),pair),(L("标定","Calibration"),calibration),(L("画面","Screen"),dimensions)] {
            let key = NSTextField(labelWithString:title)
            key.font = .systemFont(ofSize:12)
            key.textColor = .secondaryLabelColor
            field.font = .systemFont(ofSize:12,weight:.medium)
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            key.setContentCompressionResistancePriority(.required,for:.horizontal)
            if field === currentClient { field.font = .systemFont(ofSize:13,weight:.semibold) }
            let line = NSStackView(views:[key,NSView(),field])
            line.edgeInsets = NSEdgeInsets(top:2,left:9,bottom:2,right:9)
            line.alignment = .centerY
            add(line)
        }
        render()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setRecording(device: String?) {
        guard recording != device else { return }
        recording = device
        render()
    }

    func update(devices: [PreviewDevice], selected: String?, current: String?, activity: PreviewActivity?, resolution: String) {
        // The separate recent-action row remains available during self-checks and pauses.
        let now = ProcessInfo.processInfo.systemUptime
        let oldRecent = recentNames
        if let activity {
            for (id,c) in activity.clients where c.phase != "queued" && c.phase != "checking" {
                recentNames[id] = c.displayName
                expirations[id] = now + 20
            }
            expirations = expirations.filter { id, end in end > now && devices.contains(where: { $0.id == id }) }
            recentNames = recentNames.filter { expirations[$0.key] != nil }
        } else {
            recentNames.removeAll()
            expirations.removeAll()
        }
        guard oldRecent != recentNames || self.devices != devices || self.selected != selected || self.current != current ||
            self.activity != activity || self.resolution != resolution else { return }
        if self.devices.map(\.id) != devices.map(\.id) {
            for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
            deviceRows.removeAll()
            if devices.isEmpty { rows.addArrangedSubview(empty) }
            for d in devices {
                let button = SidebarRow(d.name,"ipad",tall:true)
                deviceRows[d.id] = button
                button.invoke = { [weak self] _ in self?.choose?(d.id) }
                rows.addArrangedSubview(button)
                button.widthAnchor.constraint(equalTo:rows.widthAnchor).isActive = true
            }
        }
        self.devices = devices
        self.current = current
        self.selected = selected
        self.activity = activity
        self.resolution = resolution
        render()
    }

    private func render() {
        count.stringValue = L("设备  ·  \(devices.filter { $0.wired == true }.count)/\(devices.count) 已连接","Devices  ·  \(devices.filter { $0.wired == true }.count)/\(devices.count) connected")
        follow.configure(L("跟随当前设备","Follow Active Device"),"scope",selected:selected == nil,marker:selected == nil ? "checkmark" : nil)
        let mac = activity?.displayClient(for:"mac")
        macClient.isHidden = mac == nil
        macClient.stringValue = mac.map { "Mac · " + $0.title } ?? ""
        macClient.toolTip = macClient.stringValue
        let shown = selected ?? current
        for d in devices {
            let client = activity?.displayClient(for:d.id)
            let live = client?.phase == "running"
            let idle = activity == nil ? L("同步中","Syncing") : (activity?.paused == true ? L("控制已暂停","Paused") : L("空闲","Idle"))
            let currentClient = client?.phase == "recent" || client?.phase == "checking" ? nil : client
            let state = client?.status ?? idle
            let detail: String
            if let currentClient {
                let kind = currentClient.phase == "queued" ? L("排队客户端","Queued") : (currentClient.direct ? L("直接操作","Direct Control") : L("控制客户端","Client"))
                detail = kind + "   " + currentClient.displayName
            } else if let recent = recentNames[d.id] {
                detail = L("最近操作   ","Last used by   ") + recent
            } else {
                detail = L("控制客户端   —","Client   —")
            }
            let color: NSColor = live ? .systemTeal : (client?.phase == "queued" ? .systemOrange : .secondaryLabelColor)
            let mark = recording == d.id ? "record.circle.fill" : (shown == d.id ? "eye" : nil)
            let duplicate = devices.filter { $0.name.caseInsensitiveCompare(d.name) == .orderedSame }.count > 1
            let label = d.name + (duplicate ? " · " + String(d.id.suffix(4)) : "")
            let suffix = d.wired == true ? "" : L(" · USB 未连接"," · No USB")
            deviceRows[d.id]?.configure(label,d.type == "iphone" ? "iphone" : "ipad",text:detail+suffix,
                                        selected:selected == d.id,tint:color,marker:mark,status:state)
        }
        let device = devices.first { $0.id == shown }
        info.stringValue = L("设备信息","Device Info") + (device.map { "  ·  " + ($0.type == "iphone" ? "iPhone" : "iPad") } ?? "")
        let client = shown.flatMap { activity?.displayClient(for:$0) }
        let controlling = client?.phase == "running" || client?.phase == "reserved"
        let showName = controlling || client?.phase == "waiting"
        currentClient.stringValue = showName ? (client?.displayName ?? "—") : "—"
        currentClient.toolTip = currentClient.stringValue
        currentClient.textColor = controlling ? .controlAccentColor : .labelColor
        currentMode.stringValue = showName ? (client?.mode ?? "—") : "—"
        let idle = activity == nil ? L("同步中","Syncing") : (activity?.paused == true ? L("控制已暂停","Paused") : L("空闲","Idle"))
        currentPhase.stringValue = client?.status ?? idle
        if device == nil { currentPhase.stringValue = "—" }
        lastClient.stringValue = showName ? "—" : (shown.flatMap { recentNames[$0] } ?? "—")
        lastClient.toolTip = lastClient.stringValue
        usb.stringValue = device?.wired.map { $0 ? L("已连接","Connected") : L("未连接","Not connected") } ?? "—"
        pair.stringValue = device?.paired.map { $0 ? L("已配对","Paired") : L("未配对","Not paired") } ?? L("未确认","Unknown")
        calibration.stringValue = device?.calibrated.map { $0 ? L("已标定","Calibrated") : L("待确认","Needed") } ?? "—"
        dimensions.stringValue = resolution.isEmpty ? "—" : resolution

    }
}
