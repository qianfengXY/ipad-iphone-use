import Darwin
import Foundation
import CoreBluetooth
import IOBluetooth

private final class DeviceEndpoint {
    let device: RegisteredDevice
    let family: InputHost
    let screen: LiveScreen
    let input: HIDClient
    let engine: IPadDaemon
    let calibration: DeviceCalibration
    let profileLock = NSLock()
    private let viewLock = NSLock()
    private var views: [String: (size: [Int], at: Double)] = [:]
    private let holdLock = NSLock()
    private var holdSerial: UInt64 = 0

    // A held button must not outlive the preview that pressed it. The preview repeats the
    // held state at least once a second, so silence means it is gone.
    func watchPointer(_ held: Object?) {
        let serial = holdLock.withLock { () -> UInt64 in
            holdSerial &+= 1
            return holdSerial
        }
        guard var release = held else { return }
        release["buttons"] = 0
        DispatchQueue.global(qos:.userInitiated).asyncAfter(deadline:.now() + 2.5) { [weak self] in
            guard let self, self.holdLock.withLock({ self.holdSerial == serial }) else { return }
            try? self.input.perform(.move,arguments:release)
        }
    }

    // Raw pointer, wheel and key states from the interactive preview. No settling, OCR or
    // screenshots: the caller is watching the live picture.
    func direct(_ fields: Object) throws -> Object {
        func whole(_ name: String) throws -> Int {
            guard let n = fields[name] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let value = Int(exactly:n.doubleValue) else {
                throw ServiceError("invalid_argument","直接操作缺少整数字段 \(name)。")
            }
            return value
        }
        let kind = fields["kind"] as? String ?? ""
        if kind == "key" {
            guard let key = fields["key"] as? String, !key.isEmpty, key.utf8.count <= 40 else {
                throw ServiceError("invalid_argument","直接操作需要按键名称。")
            }
            try input.perform(.key,arguments:["key":key])
            return ["performed":"direct_input","kind":kind]
        }
        guard kind == "pointer" || kind == "scroll" || kind == "navigation" else {
            throw ServiceError("invalid_argument","未知的直接操作类型。")
        }
        return try screen.withDemand {
            let frame = screen.status()
            if frame["state"] as? String == "locked" { throw ServiceError("locked","目标设备已锁定，需要用户解锁。") }
            guard frame["state"] as? String == "ready", let w = frame["width"] as? Int, let h = frame["height"] as? Int else {
                throw ServiceError("capture_unavailable","直接操作需要设备的实时画面。")
            }
            let viewWidth = try whole("viewWidth"), viewHeight = try whole("viewHeight")
            guard viewWidth == w, viewHeight == h else {
                throw ServiceError("screen_changed","设备画面尺寸已变化，请按新画面重新操作。")
            }
            if kind == "navigation" {
                let action = fields["action"] as? String ?? ""
                try engine.navigate(action,width:w,height:h)
                return ["performed":"direct_input","kind":kind,"action":action]
            }
            let x = try whole("x"), y = try whole("y")
            var arguments: Object = ["x":min(max(0,x),w-1),"y":min(max(0,y),h-1),"screenWidth":w,"screenHeight":h]
            if kind == "pointer" {
                let buttons = try whole("buttons")
                guard (0...7).contains(buttons) else { throw ServiceError("invalid_argument","指针按键状态无效。") }
                arguments["buttons"] = buttons
                if family == .iphone, buttons == 1, let previous = fields["dragFrom"] as? Object {
                    arguments["dragFrom"] = previous
                }
                try input.perform(.move,arguments:arguments)
                arguments.removeValue(forKey:"dragFrom")
                watchPointer(buttons == 0 ? nil : arguments)
                return ["performed":"direct_input","kind":kind,"held":buttons != 0]
            } else {
                let dx = try whole("dx"), dy = try whole("dy")
                arguments["dx"] = min(max(-512,dx),512)
                arguments["dy"] = min(max(-512,dy),512)
                try input.perform(.scroll,arguments:arguments)
            }
            return ["performed":"direct_input","kind":kind]
        }
    }

    func viewArguments(_ fields: Object, client: String) -> Object {
        var clean = fields
        clean.removeValue(forKey:"_observedSize")
        let size = viewLock.withLock { views[client]?.size }
        if let size { clean["_observedSize"] = size }
        return clean
    }
    func rememberView(_ result: Object, client: String) {
        guard let w = result["width"] as? Int, let h = result["height"] as? Int, result["data"] != nil || result["ocr"] != nil else { return }
        viewLock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            views = views.filter { now-$0.value.at < 900 }
            if views.count >= 256, let oldest = views.min(by:{ $0.value.at < $1.value.at }) { views[oldest.key] = nil }
            views[client] = ([w,h],now)
        }
    }

    init(_ device: RegisteredDevice, directory: URL, preview: PreviewFeed) throws {
        self.device = device
        family = try InputHost.parse(device.family)
        screen = LiveScreen(family:device.family,pinnedUSB:device.usbID)
        input = HIDClient(directory:directory,hostKey:device.transportKey)
        calibration = DeviceCalibration(directory:directory,device:device)
        engine = IPadDaemon(screen:screen,backend:input,host:family,preview:preview)
        engine.deviceID = device.id
        engine.resolveHomeButton = { [weak self] in
            guard let self else { return nil }
            return try self.profileLock.withLock { try self.calibration.homeButton(self.family,screen:self.screen) }
        }
        engine.calibratedScrollAxes = { [weak self] width,height in
            guard let self else { throw ServiceError("device_removed","设备登记已移除。") }
            return try self.profileLock.withLock { try self.calibration.axes(self.family,screen:self.screen,width:width,height:height) }
        }
    }

    func calibrate(_ capability: DeviceCalibration.Capability?, fields: Object, force: Bool, batch: Bool) throws -> Object {
        var observation: Object
        do {
            observation = try profileLock.withLock {
                try calibration.run(family,screen:screen,input:input,capability:capability,force:force,metadata:fields)
            }
            guard observation["screenChanged"] as? Bool == true else { return observation }
            observation["code"] = "calibration_layout_changed"
            observation["message"] = "已保存标定，原页面已恢复，内容位置发生变化。请根据新截图重新定位。"
        } catch let error as ServiceError where error.code == "calibration_orientation_changed" {
            observation = ["code":error.code,"message":"标定期间方向改变，请根据新画面重试。"]
        }
        observation.merge(try engine.handle(op:"screenshot",args:[:])) { _,new in new }
        observation["screenChanged"] = true
        observation["performed"] = false
        if batch { observation["completed"] = 0; observation["results"] = [Object]() }
        return observation
    }
}

final class DeviceService {
    private let directory: URL
    private let registry: DeviceRegistry
    private let arbiter: DeviceArbiter
    private let mac: MacDevice
    private let primary: HIDClient
    private let links: BluetoothHostLinks
    let preview: PreviewFeed
    private let recorder = DeviceRecorder(support:AppPaths.support)
    private let storageLock = NSLock()
    private var endpoints: [String:DeviceEndpoint] = [:]
    private var lastMigration = -Double.infinity
    private let stateLock = NSLock()
    private var observedHost: String?
    private let routeLock = NSLock()
    private var inspected = false
    private let idleQueue = DispatchQueue(label:"local.ipaduse.host-idle")
    private var idleWork: DispatchWorkItem?
    private var idleGeneration: UInt64 = 0
    private lazy var hosts = HostSwitch(links:links,onActiveChange:{ [unowned self] host in
        stateLock.withLock { observedHost = host?.rawValue }
        let e = host.flatMap { try? endpointForWire($0.rawValue) }
        preview.select(e?.family,screen:e?.screen,deviceID:e?.device.id)
    }) { [unowned self] host in
        let e = try endpointForWire(host.rawValue)
        try e.screen.checkWiredTarget()
        try e.screen.withDemand { _ = try e.screen.scrollFrame() }
    }
    private static let reads: Set<String> = ["status","screenshot","ocr","wait","wait_for_text","wait_until_stable","doctor"]
    private static let tools: Set<String> = reads.union(["configure","move","click","long_press","drag","scroll",
        "type","key","home","app_switcher","open_app","tap_text","batch","paste_image","text_geometry","calibrate","direct_input"])

    init(screen: LiveScreen, directory: URL) {
        self.directory = directory
        let displaySeconds = ProcessInfo.processInfo.environment["DEVICEUSE_PREVIEW_SECONDS"]
            .flatMap(Int.init).flatMap { (0...3600).contains($0) ? $0 : nil } ?? 120
        arbiter = DeviceArbiter(pauseMarker:directory.appendingPathComponent("control-paused"),
                                displaySeconds:Double(displaySeconds))
        mac = MacDevice(support:AppPaths.support,arbiter:arbiter)
        registry = DeviceRegistry()
        primary = HIDClient(directory:directory)
        links = BluetoothHostLinks(client:primary)
        preview = PreviewFeed(ipad:screen)
        // A family-only source must never be exposed as the currently selected registered device.
        preview.select(nil,screen:nil)
        preview.devicesForPreview = { [unowned self] in try self.listDevices() }
        preview.activityForPreview = { [weak self] in self?.arbiter.previewActivity() ?? [:] }
        preview.sourceForPreview = { [unowned self] selector in
            let d = try self.resolve(selector)
            let e = try self.endpoint(d)
            return (d.id,d.name,e.family,e.screen)
        }
    }

    private var activeWire: String? { stateLock.withLock { observedHost } }

    private func refreshRegistry() throws {
        try storageLock.withLock {
            let time = ProcessInfo.processInfo.systemUptime
            if time-lastMigration > 2 {
                try migrateConnectedLegacy(directory:directory,registry:registry)
                lastMigration = time
            }
        }
    }
    private func resolve(_ selector: String) throws -> RegisteredDevice {
        if MacDevice.matches(selector) { throw ServiceError("unsupported_on_mac","此功能只用于移动设备。") }
        try refreshRegistry()
        return try registry.resolve(selector)
    }
    private func endpoint(_ device: RegisteredDevice) throws -> DeviceEndpoint {
        try storageLock.withLock {
            guard try registry.resolve(device.id).transportKey == device.transportKey else {
                throw ServiceError("device_identity_changed","设备登记已更改，请重新选择。")
            }
            if let found = endpoints[device.id], found.device.transportKey == device.transportKey { return found }
            let e = try DeviceEndpoint(device,directory:directory,preview:preview)
            e.engine.beforeBatchStep = { [arbiter] in try arbiter.checkControl() }
            endpoints[device.id] = e
            return e
        }
    }
    private func endpointForWire(_ key: String) throws -> DeviceEndpoint {
        guard let d = try registry.list().first(where:{ $0.transportKey == key }) else {
            throw ServiceError("device_not_found","输入端的设备尚未登记。")
        }
        return try endpoint(d)
    }
    private func pairedPeers(bootstrap: Bool = false) throws -> [(name:String,address:String)] {
        guard CBManager.authorization == .allowedAlways else {
            throw ServiceError("bluetooth_permission","请在主应用内完成蓝牙授权。")
        }
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return paired.compactMap { device in
            guard device.isPaired(), let name = device.name, let address = device.addressString else { return nil }
            return (name,address)
        }
    }
    /// When the screen cannot name the wired device, the system pairing can: exactly one paired
    /// phone (by its Bluetooth class) is the iPhone on the cable. iPads report no class, so they still need the name.
    private func onlyPairedName(family: String) -> String? {
        guard family == "iphone", CBManager.authorization == .allowedAlways else { return nil }
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        var phones: [String:String] = [:]
        for device in paired where device.isPaired() && device.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorPhone) {
            guard let name = device.name, !name.isEmpty, let address = device.addressString,
                  let canonical = try? DeviceRegistry.bluetoothAddress(address) else { continue }
            phones[canonical] = name
        }
        return phones.count == 1 ? phones.values.first : nil
    }
    private let inventoryLock = NSLock()
    private var inventoryCache: (readAt: Double, addresses: Set<String>)?
    private func pairedAddressesForDisplay() -> (addresses: Set<String>?, status: String) {
        inventoryLock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if let cached = inventoryCache, now - cached.readAt < 3 { return (cached.addresses,"system") }
            do {
                let addresses = Set(try pairedPeers().map { normalizedID($0.address) })
                inventoryCache = (now,addresses)
                return (addresses,"system")
            } catch let error as ServiceError {
                let reason = error.details["authorization"] as? String
                return (nil,[error.code,reason].compactMap { $0 }.joined(separator:"/"))
            } catch { return (nil,"inventory_io_error") }
        }
    }
    private func listDevices() throws -> Object {
        try refreshRegistry()
        let devices = try registry.list()
        let usb = try WiredDevice.connected()
        let wired = Set(usb.filter { normalizedID($0.serial).count >= 12 }.map { wiredUSBIdentity($0.serial) })
        let inventory = pairedAddressesForDisplay()
        let peers = inventory.addresses
        let active = activeWire
        let rows: [Object] = try devices.map { d in
            let paired: Bool?
            if let peers { paired = peers.contains(normalizedID(d.address)) }
            else if active == d.transportKey {
                paired = (try? primary.writerCommand("host_status",["host":d.transportKey]))?["bonded"] as? Bool
            } else { paired = nil }
            let profile = try DeviceProfiles().read(id:d.id,family:d.family)
            let saved = profile.orientations.values.contains { $0.scroll != nil && $0.spotlightField != nil }
            let current = DeviceCalibration.attachmentMatches(profile:profile,device:d,wired:usb)
            let lease = arbiter.ownership(d.id)
            return ["id":d.id,"name":d.name,"family":d.family,"type":d.family,"active":active == d.transportKey,
                    "wired":wired.contains(d.usbID),"paired":paired as Any? ?? NSNull(),
                    "isDefault":try registry.defaultID(for:d.family) == d.id,
                    "calibrated":current && saved,"hasSavedCalibration":saved,"calibrationScope":"attached_device_with_saved_orientation",
                    "pairingSource":peers != nil ? "system" : (paired != nil ? "active_peer" : "unverified"),
                    "checkingInput":lease["checkingInput"] ?? false,
                    "owner":lease["owner"] ?? NSNull(),"ownerIdleMs":lease["retryAfterMs"] ?? 0]
        }
        return ["devices":rows,"activeDevice":devices.first(where:{ $0.transportKey == active })?.id as Any? ?? NSNull(),
                "mode":"time_sliced","pairingInventory":inventory.status,"parallelHID":"pending_hardware_experiment"]
    }
    // The hardware writer has an independent supervisor and can restart while this process stays up.
    private func inspectWriter() throws {
        let writer = try primary.writerCommand("status",[:])
        guard let key = writer["activeHost"] as? String, let quiet = writer["quiet"] as? Bool else {
            throw ServiceError("host_busy","写入端尚未确认当前主机。")
        }
        if key == "none", quiet {
            if !hosts.isParked { hosts.confirmNoActiveHost() }
            stateLock.withLock { observedHost = "none" }
        } else if let wire = InputHost(rawValue:key) {
            let held = key == "ipad" && primary.primaryStatus()["hostHeld"] as? Bool == true
            if quiet || held { hosts.requireRecovery(from:wire) }
            else if !inspected || activeWire != key { hosts.observeActive(wire) }
        } else { throw ServiceError("host_busy","写入端的当前主机身份不明。") }
        inspected = true
    }
    private func select(_ e: DeviceEndpoint, verify: Bool = false, onlyIfActive: Bool = false) throws -> Int {
        try e.screen.checkWiredTarget()
        return try routeLock.withLock {
            do { try inspectWriter() }
            catch {
                let listener = primary.primaryStatus()
                guard !onlyIfActive, e.device.transportKey == "ipad", activeWire == "ipad", listener["connected"] as? Bool == true,
                      listener["hostHeld"] as? Bool == false else { throw error }
            }
            guard let target = InputHost(rawValue:e.device.transportKey) else { throw ServiceError("invalid_device","登记的输入目标无效。") }
            let same = hosts.active == target
            if onlyIfActive {
                guard same, activeWire == e.device.transportKey else {
                    throw ServiceError("host_busy","目标设备当前未持有输入路由。")
                }
                return 0
            }
            let start = ProcessInfo.processInfo.systemUptime
            if hosts.active == nil && !hosts.isParked && target != .ipad { try hosts.select(.ipad) }
            try hosts.select(target)
            if same && verify { try links.check(target); try links.verify(target) }
            return same ? 0 : Int((ProcessInfo.processInfo.systemUptime-start)*1000)
        }
    }
    private func scheduleReturn(after seconds: Int? = nil) {
        let delay = seconds ?? RuntimeSettings.shared.current["iphoneIdleSeconds"] ?? 30
        routeLock.withLock {
            idleWork?.cancel()
            idleGeneration &+= 1
            let serial = idleGeneration
            let work = DispatchWorkItem { [weak self] in self?.returnWhenIdle(serial) }
            idleWork = work
            idleQueue.asyncAfter(deadline:.now() + .seconds(delay),execute:work)
        }
    }
    private func returnWhenIdle(_ serial: UInt64) {
        var retry = false
        let ran = arbiter.withIdleSlot {
            guard routeLock.withLock({ idleGeneration == serial }) else { return }
            do {
                try refreshRegistry()
                let target: RegisteredDevice
                if activeWire == nil, !routeLock.withLock({ hosts.isParked }) { target = try endpointForWire("ipad").device }
                else if let id = try registry.defaultID(for:"ipad") { target = try registry.resolve(id) }
                else { target = try registry.resolve("iphone") }
                guard target.transportKey != activeWire else { return }
                let e = try endpoint(target)
                // An unplugged idle destination leaves the current host intact.
                guard (try? e.screen.checkWiredTarget()) != nil else { return }
                _ = try select(e)
            } catch { retry = activeWire == nil && !routeLock.withLock({ hosts.isParked }) }
        }
        if (!ran || retry) && arbiter.controlState()["paused"] as? Bool != true { scheduleReturn(after:2) }
    }
    func restoreOnStartup() {
        idleQueue.async { [weak self] in
            guard let self else { return }
            try? refreshRegistry()
            routeLock.withLock { try? self.inspectWriter() }
            if !routeLock.withLock({ self.inspected }) {
                idleQueue.asyncAfter(deadline:.now()+3) { [weak self] in self?.restoreOnStartup() }
            } else if activeWire != "ipad" { scheduleReturn(after:1) }
        }
    }
    private func snapshot() -> Object {
        let direct = try? primary.writerCommand("host_status",["host":"ipad"])
        let listener = primary.primaryStatus()
        var pad = primary.status
        pad["bonded"] = direct?["bonded"]
        let phone = HIDClient(directory:directory,forPhone:true).status
        return ["activeHost":activeWire ?? "recovering","lastSwitch":routeSummary(),"ipad":pad,"iphone":phone,
                "hostSwitchVersion":1,"workersReady":direct?["hostSwitchVersion"] as? Int == 1 && listener["hostSwitchVersion"] as? Int == 1,
                "reportDescriptorBytes":listener["reportDescriptorBytes"] as Any? ?? NSNull(),
                "writerReportDescriptorBytes":direct?["writerReportDescriptorBytes"] as Any? ?? NSNull(),
                "iphoneCapture":storageLock.withLock { endpoints.values.first(where:{ $0.device.transportKey == "iphone" })?.screen.status() } ?? ["state":"closed"]]
    }
    private func routeSummary() -> String {
        if routeLock.try() { defer { routeLock.unlock() }; return hosts.last }
        return "切换中"
    }

    static func validate(_ op: String, _ args: Object, host: InputHost) throws {
        guard tools.contains(op) else { throw ServiceError("unknown_op","未知设备工具。") }
        if op == "scroll" { _ = try PixelScroll(args,host:host) }
        if op == "batch" {
            guard let steps = args["actions"] as? [Object], steps.count <= 128 else { throw ServiceError("invalid_argument","批次需要至多 128 个动作。") }
            for s in steps {
                guard let name = s["op"] as? String, let fields = s["args"] as? Object,
                     !["batch","configure","doctor","text_geometry","calibrate","direct_input"].contains(name), s["device"] == nil, fields["device"] == nil else {
                    throw ServiceError("mixed_devices","批次只能针对一个设备。")
                }
                try validate(name,fields,host:host)
            }
        }
        let method = args["method"] as? String ?? "auto"
        if op == "paste_image" || (op == "type" && (!(args["text"] as? String ?? "").utf8.allSatisfy { $0 < 128 } || !["auto","keyboard"].contains(method))) {
            throw ServiceError("client_text_required","请通过 deviceuse 或 MCP 调用中文输入或图片粘贴。")
        }
    }

    private func perform(_ op: String, _ fields: Object, on e: DeviceEndpoint) throws -> Object {
        if op == "select_host" { return snapshot() }
        if op == "direct_input" {
            let result = try e.direct(fields)
            arbiter.noteDirect(e.device.id,held:result["held"] as? Bool)
            return result
        }
        if op == "doctor", activeWire != e.device.transportKey {
            return try e.profileLock.withLock { try e.calibration.inactiveDoctor(e.family) }
        }
        if ["text_geometry","calibrate","doctor"].contains(op) {
            var capability: DeviceCalibration.Capability? = op == "text_geometry" ? .spotlight : nil
            if op == "calibrate" {
                guard let wanted = DeviceCalibration.Capability(rawValue:fields["only"] as? String ?? "all") else {
                    throw ServiceError("invalid_argument","only 需要 spotlight、scroll、hardware 或 all。")
                }
                capability = wanted
            }
            return try e.calibrate(capability,fields:fields,force:op=="calibrate",batch:false)
        }
        if op == "scroll" || (op == "batch" && (fields["actions"] as? [Object])?.contains { $0["op"] as? String == "scroll" } == true) {
            let observation = try e.calibrate(.scroll,fields:[:],force:false,batch:op=="batch")
            if observation["screenChanged"] as? Bool == true { return observation }
        }
        var result = try e.engine.handle(op:op,args:fields)
        if op == "configure" {
            if fields["previewActions"] as? Int == 0 { preview.clearAction() }
            if fields["ipadCaptureIdleSeconds"] != nil {
                let open = storageLock.withLock { Array(endpoints.values) }
                open.forEach { $0.screen.updateIdleInterval() }
            }
        }
        if op == "status", e.profileLock.try() {
            defer { e.profileLock.unlock() }
            result["appSwitcherRoute"] = AppSwitcherRoute(hasHomeButton:try? e.calibration.homeButton(e.family,screen:e.screen)).rawValue
        }
        return result
    }

    private func manage(_ op: String, _ args: Object) throws -> Object {
        var result: Object = [:]
        guard try arbiter.withIdleSlot({
            let selector = args["device"] as? String ?? "ipad"
            switch op {
            case "register_paired_device":
                guard let name = args["name"] as? String, let family = args["family"] as? String else {
                    throw ServiceError("invalid_argument","登记需要设备类型和蓝牙设置中显示的设备名。")
                }
                let needsAnchor = !FileManager.default.fileExists(atPath:directory.appendingPathComponent("peer.json").path)
                let d = try registerPairedDevice(registry:registry,family:family,bluetoothName:name,displayName:args["displayName"] as? String,
                                                 usbID:args["usbID"] as? String,paired:pairedPeers(bootstrap:needsAnchor),bootstrapDirectory:directory)
                result = ["id":d.id,"name":d.name,"family":d.family,"bootstrap":needsAnchor]
            case "rename_device":
                guard let name = args["name"] as? String else { throw ServiceError("invalid_argument","需要新的设备名称。") }
                try registry.rename(selector,to:name)
            case "remove_device":
                guard args["confirm"] as? Bool == true else { throw ServiceError("confirmation_required","请确认移除本应用中的设备登记与档案。") }
                let d = try registry.resolve(selector)
                if arbiter.ownership(d.id)["checkingInput"] as? Bool == true {
                    throw ServiceError("device_busy","设备正在检查输入连接，请稍后再试。")
                }
                if let owner = arbiter.ownership(d.id)["owner"] { throw ServiceError("device_busy","设备正由「\(owner)」操作。",details:arbiter.ownership(d.id)) }
                try routeLock.withLock {
                    try inspectWriter()
                    guard inspected, hosts.active != nil || hosts.isParked else {
                        throw ServiceError("host_busy","正在核对输入通道，请稍后移除。")
                    }
                }
                if d.transportKey == activeWire {
                    let remaining = try registry.list().filter { $0.id != d.id }
                    let wired = Set(try WiredDevice.connected().map { wiredUSBIdentity($0.serial) })
                    if let next = remaining.first(where:{ wired.contains($0.usbID) }) { _ = try select(endpoint(next)) }
                    else if let target = InputHost(rawValue:d.transportKey) {
                        try routeLock.withLock {
                            try hosts.parkForRemoval(target)
                            stateLock.withLock { observedHost = "none" }
                        }
                    }
                }
                let removed = try storageLock.withLock {
                    try registry.remove(d.id)
                    return endpoints.removeValue(forKey:d.id)
                }
                removed?.screen.stop()
                if d.transportKey == activeWire { preview.select(nil,screen:nil) }
            default:
                guard Set(args.keys).isSubset(of:["defaultDevice","device"]), args["defaultDevice"] is String || args["defaultDevice"] as? Bool == true else {
                    throw ServiceError("invalid_argument","请单独指定要设为默认项的设备。")
                }
                let target = args["defaultDevice"] as? String ?? selector
                try registry.setDefault(target)
                result["defaultDevice"] = try registry.resolve(target).id
            }
        }) else { throw ServiceError("device_busy","已有设备操作进行中，请在其结束后重试。") }
        return result
    }

    func handle(op outer: String, args raw: Object) throws -> Object {
        // Dispatch before mobile validation, text workflows, host selection or frame demand.
        let wrapped = outer == "device_tool"
        let arguments = wrapped ? raw["arguments"] as? Object : raw
        let operation = wrapped ? raw["tool"] as? String : outer
        let selectors = [raw["device"], arguments?["device"]].compactMap { $0 }
        if selectors.contains(where: { MacDevice.matches($0 as? String ?? "") }) ||
            operation == "mac_apps" || operation == "mac_elements" {
            guard let op = operation, var args = arguments,
                  selectors.allSatisfy({ MacDevice.matches($0 as? String ?? "") }), raw["operationID"] == nil else {
                throw ServiceError("mixed_devices","Mac 操作不能包含其他设备或蓝牙操作会话。")
            }
            for key in ["device","clientID","clientName","_inputCheck","_directControl","operationID"] { args.removeValue(forKey:key) }
            return try mac.handle(op,args,caller:DeviceCaller(raw))
        }
        if outer == "mac_control_state" { return mac.status() }
        if outer == "control_state" { return arbiter.controlState() }
        if outer == "control_activity" { return arbiter.previewActivity() }
        if outer == "control_pause" { return try arbiter.setPaused(true) }
        if outer == "control_resume" {
            let state = try arbiter.setPaused(false)
            scheduleReturn()
            return state
        }
        if outer == "preview_status" { return preview.status }
        if outer == "recording_status" { return try recorder.status() }
        if outer == "recording_stop" { return try recorder.stop() }
        if outer == "recording_configure" {
            guard raw["directory"] is String || raw["hideTop"] is Bool || raw["deviceAudio"] is Bool else {
                throw ServiceError("recording_settings","请选择录屏文件夹或顶部裁切选项。")
            }
            return try recorder.configure(folder:raw["directory"] as? String,hideTop:raw["hideTop"] as? Bool,
                                          deviceAudio:raw["deviceAudio"] as? Bool)
        }
        if outer == "recording_start" {
            guard let selector = raw["device"] as? String, !selector.isEmpty else {
                throw ServiceError("recording_device","请选择要录制的设备。")
            }
            let endpoint = try endpoint(resolve(selector))
            try endpoint.screen.checkWiredTarget()
            return try recorder.start(source:endpoint.screen,device:endpoint.device.id,family:endpoint.family.rawValue,
                                      lossless:raw["lossless"] as? Bool ?? false)
        }
        if outer == "host_state" { return snapshot() }
        if outer == "list_devices" {
            var result = try listDevices()
            if let row = mac.row { result["devices"] = (result["devices"] as? [Object] ?? []) + [row] }
            return result
        }
        if outer == "pair_candidates" {
            let rows = try WiredDevice.connected().filter { device in
                let name = device.name.lowercased()
                return (name.hasPrefix("ipad") || name.hasPrefix("iphone")) && normalizedID(device.serial).count >= 12
            }.map { device -> [String:String] in
                let family = device.name.lowercased().hasPrefix("ipad") ? "ipad" : "iphone"
                // The screen names the wired device itself; the pairing only names the one phone paired with this Mac,
                // which may be another phone than the one on the cable. Say which, so the user checks the latter.
                let fromScreen = wiredBluetoothName(device)
                let fromPairing = fromScreen == nil ? onlyPairedName(family:family) : nil
                var row = ["family":family, "name":device.name, "usbID":wiredUSBIdentity(device.serial),
                           "suggestedName":fromScreen ?? fromPairing ?? ""]
                if fromScreen != nil { row["suggestedSource"] = "screen" }
                else if fromPairing != nil { row["suggestedSource"] = "bluetooth_pairing" }
                return row
            }
            return ["devices":rows]
        }
        if outer == "shutdown" {
            guard try arbiter.withIdleSlot(whilePaused:true,{
                if arbiter.controlState()["paused"] as? Bool != true, activeWire != "ipad", let e = try? endpointForWire("ipad") { _ = try select(e) }
                let all = storageLock.withLock { Array(endpoints.values) }
                _ = try recorder.stop()
                all.forEach { $0.screen.stop() }
            }) else { throw ServiceError("device_busy","设备正在操作中，稍后再关闭服务。") }
            return ["stopping":true,"pid":getpid()]
        }
        guard let op = operation, var fields = arguments else { throw ServiceError("invalid_argument","设备请求格式无效。") }
        let selector = (raw["device"] ?? fields["device"] ?? "ipad")
        guard let text = selector as? String, !text.isEmpty else { throw ServiceError("invalid_device","请选择设备名称、ID 或类型。") }
        for key in ["device","clientID","clientName","operationID","_observedSize","_inputCheck","_directControl"] { fields.removeValue(forKey:key) }
        if !Self.reads.contains(op) && op != "end_device_operation" { try arbiter.checkControl() }
        if ["rename_device","remove_device","register_paired_device"].contains(op) || (op == "configure" && fields["defaultDevice"] != nil) {
            try refreshRegistry()
            return try manage(op,fields.merging(["device":text]) { _,v in v })
        }
        let d = try resolve(text)
        let e = try endpoint(d)
        let caller = try DeviceCaller(raw)
        let token = raw["operationID"] as? String
        if let embedded = (raw["arguments"] as? Object)?["device"] as? String, try resolve(embedded).id != d.id {
            throw ServiceError("mixed_devices","子请求与外层的设备不同。")
        }
        if op == "end_device_operation" {
            guard let token else { throw ServiceError("invalid_argument","缺少操作会话。") }
            let turn = try arbiter.continueTurn(token,device:d.id,caller:caller)
            arbiter.finish(turn)
            scheduleReturn()
            return ["ended":true]
        }
        if op == "preview_typed" {
            guard let count = fields["length"] as? Int, count >= 0 else { throw ServiceError("invalid_argument","需要字符数。") }
            preview.record(e.family,.type,["length":count],deviceID:d.id)
            return [:]
        }
        let acquiring = op == "begin_device_operation"
        let verification = acquiring && raw["onlyIfActive"] as? Bool == true
        if acquiring, !caller.keepsLease || token != nil { throw ServiceError("invalid_client","新操作需要独立客户端标识。") }
        if !acquiring && op != "select_host" { try Self.validate(op,fields,host:e.family) }
        let read = Self.reads.contains(op)
        var turn: DeviceArbiter.Turn?
        var keep = token != nil
        var selected = false
        defer { if let turn { arbiter.finish(turn,keep:keep,retainLease:selected); if !keep { scheduleReturn() } } }
        if let token { turn = try arbiter.continueTurn(token,device:d.id,caller:caller) }
        else if !read { turn = try arbiter.acquire(d.id,caller:caller,deadline:verification ? 0 : 90) }
        if turn != nil {
            guard try registry.resolve(d.id).transportKey == d.transportKey else { throw ServiceError("device_identity_changed","目标登记发生变化。") }
            if token != nil && !read { try e.screen.checkWiredTarget() }
        }
        let switchMs: Int
        if read || token != nil || op == "configure" { switchMs = 0 }
        else { switchMs = try select(e,verify:op=="select_host",onlyIfActive:verification) }
        if switchMs > 0, let turn { arbiter.didSwitch(turn) }
        selected = true
        var result: Object
        if acquiring, let turn {
            keep = true
            result = ["operationID":turn.id]
        } else {
            let observed = ["move","click","long_press","drag","scroll","tap_text","wait_for_text","batch"].contains(op)
            var args = observed ? e.viewArguments(fields,client:caller.id) : fields
            if op == "drag", caller.isDirectControl {
                // Preview frames arrive over a separate stream, not the tool's
                // screenshot history. Validate against the frame the user saw.
                guard let w = args.removeValue(forKey:"viewWidth") as? Int,
                      let h = args.removeValue(forKey:"viewHeight") as? Int, w > 1, h > 1 else {
                    throw ServiceError("invalid_argument","边缘滑动需要预览画面尺寸。")
                }
                args["_observedSize"] = [w,h]
            }
            result = try perform(op,args,on:e)
            e.rememberView(result,client:caller.id)
        }
        result["device"] = e.family.rawValue
        result["family"] = e.family.rawValue
        result["deviceID"] = d.id
        result["activeHost"] = activeWire ?? "recovering"
        result["hostSwitchVersion"] = 1
        result["queueMs"] = token == nil ? turn?.queueMs ?? 0 : 0
        result["switchMs"] = switchMs
        return result
    }
}
