import CryptoKit
import Darwin
import Foundation

final class DeviceCalibration {
    enum Capability: String { case spotlight, scroll, hardware, all }

    private let directory: URL
    private let device: RegisteredDevice?
    private let store: DeviceProfiles
    private static let bootTag: String = {
        var bytes = [CChar](repeating:0,count:80), size = bytes.count
        return sysctlbyname("kern.bootsessionuuid",&bytes,&size,nil,0) == 0
            ? String(cString:bytes) : UUID().uuidString
    }()
    private var sessionProfiles: [String:DeviceProfile] = [:]

    init(directory: URL, store: DeviceProfiles = DeviceProfiles(), device: RegisteredDevice? = nil) {
        self.device = device
        self.directory = directory
        self.store = store
    }

    private static func attachmentToken(registryID: UInt64) -> String {
        SHA256.hash(data:Data("\(bootTag):\(registryID)".utf8)).prefix(10).map{String(format:"%02x",$0)}.joined()
    }

    // The list operation already has a USB snapshot. It must not acquire capture or input.
    static func attachmentMatches(profile: DeviceProfile, device: RegisteredDevice, wired: [WiredDevice]) -> Bool {
        guard profile.id == device.id, profile.family == device.family,
              let usb = try? selectedUSBDevice(in:wired,family:device.family,expected:device.usbID),
              usb.registryID != 0 else { return false }
        return profile.attachmentToken == attachmentToken(registryID:usb.registryID)
    }

    private func identification(_ host: InputHost, _ screen: LiveScreen) throws -> (id: String, attachment: String, model: String?) {
        guard let usb = screen.calibrationUSB(), usb.registryID != 0, usb.name?.isEmpty == false else { throw ServiceError("device_identity_unavailable","尚未验证目标设备的 USB 画面身份。") }
        return try identification(host,usb)
    }

    private func identification(_ host: InputHost, _ usb: (hash: String, registryID: UInt64, model: String?, name: String?)) throws -> (id: String, attachment: String, model: String?) {
        let id: String
        if let device {
            guard device.family == host.rawValue, device.usbID == usb.hash else {
                throw ServiceError("device_identity_mismatch","当前 USB 屏幕与设备登记不一致。")
            }
            id = device.id
        } else {
            id = try legacyID(host,usbHash:usb.hash,captureName:usb.name)
        }
        let token = Self.attachmentToken(registryID:usb.registryID)
        return (id,token,usb.model)
    }

    private func legacyID(_ host: InputHost, usbHash: String, captureName: String?) throws -> String {
        let name = host == .ipad ? "peer.json" : "iphone-peer.json"
        guard let data = try? Data(contentsOf:directory.appendingPathComponent(name)),
              let peer = try? JSONSerialization.jsonObject(with:data) as? Object,
              let address = peer["address"] as? String else {
            throw ServiceError("device_identity_unavailable","尚未取得该设备既有的蓝牙登记。")
        }
        if host == .iphone && (peer["usbID"] as? String) != usbHash {
            throw ServiceError("device_identity_mismatch","手机本次有线取帧与蓝牙绑定不是同一台设备。")
        }
        if host == .ipad, let captureName {
            // Older iPad registrations predate USB pins. Verify their registered name against the
            // actual capture peer before combining its USB identity and Bluetooth address.
            let match = (peer["name"] as? String).map { normalizedID($0) == normalizedID(captureName) } ?? false
            guard (peer["usbID"] as? String).map({ $0 == usbHash }) ?? match else {
                throw ServiceError("device_identity_mismatch","iPad 有线画面的设备名或 USB 登记与蓝牙记录不符，已停止标定。")
            }
        }
        return try DeviceProfile.identity(address:address,usbHash:usbHash)
    }

    // An inactive phone/iPad must not gain a Bluetooth lease merely because someone ran doctor.
    func inactiveDoctor(_ host: InputHost) throws -> Object {
        let attached = try WiredDevice.connected()
        guard let usb = try? selectedUSBDevice(in:attached,family:host.rawValue,expected:device?.usbID) else {
            return ["device":host.rawValue,"active":false,"calibrated":false,"coverage":"当前 USB 上没有唯一匹配的设备，无法核对档案。"]
        }
        let info = try identification(host,(wiredUSBIdentity(usb.serial),usb.registryID,nil,nil))
        let profile = try store.read(id:info.id,family:host.rawValue)
        let sameAttachment = profile.attachmentToken == info.attachment
        return ["device":host.rawValue,"active":false,"deviceID":info.id,"calibrated":NSNull(),
                "storedOrientations":sameAttachment ? Array(profile.orientations.keys).sorted() : [],
                "model":profile.model as Any? ?? NSNull(),"systemVersion":profile.systemVersion as Any? ?? NSNull(),
                "hasHomeButton":profile.knownHomeButton as Any? ?? NSNull(),
                "appSwitcherRoute":AppSwitcherRoute(hasHomeButton:profile.knownHomeButton).rawValue,
                "coverage":"已核对非活动设备的 USB 与档案，未读取方向。"]
    }

    private func current(_ host: InputHost, _ screen: LiveScreen) throws -> DeviceProfile {
        let info = try identification(host,screen)
        if let cached = sessionProfiles[info.id], cached.attachmentToken == info.attachment { return cached }
        var profile = try store.read(id:info.id,family:host.rawValue)
        if profile.attachmentToken != info.attachment {
            // A system upgrade restarts the USB device. Even when Settings is not open, never trust
            // geometry from a previous attachment as a measurement on the new system.
            profile.orientations.removeAll()
            profile.calibratedAt = nil
            if profile.systemVersion != nil { profile.metadataSource = "previous_attachment" }
            profile.attachmentToken = info.attachment
        }
        if let model = info.model { profile.model = model }
        sessionProfiles[profile.id] = profile
        return profile
    }

    func homeButton(_ host: InputHost, screen: LiveScreen) throws -> Bool? {
        try current(host,screen).knownHomeButton
    }

    func axes(_ host: InputHost, screen: LiveScreen, width: Int, height: Int) throws -> Object {
        let p = try current(host,screen)
        guard let value = p.orientation(width:width,height:height)?.scroll else {
            throw ServiceError("calibration_required","当前方向无有效滚动标定，请执行 deviceuse calibrate \(host.rawValue) --only scroll。")
        }
        return value.mapValues(\.object)
    }

    func run(_ host: InputHost, screen: LiveScreen, input: InputBackend,
             capability: Capability?, force: Bool = false, metadata: Object = [:]) throws -> Object {
        try screen.withDemand {
            var profile = try current(host,screen)
            let ui = try CalibrationScreen(screen:screen,input:input,host:host)
            var layoutChanged = false
            let original = profile.orientation(width:ui.width,height:ui.height)
            let missing = original == nil ||
                (capability != .scroll && original?.spotlightField == nil) ||
                (capability != .spotlight && original?.scroll == nil)
            if capability == .hardware {
                guard metadata["hasHomeButton"] is Bool || metadata["systemVersion"] is String else {
                    throw ServiceError("invalid_argument","硬件登记需要 --home-button yes/no 或 --system-version。")
                }
                if let version = metadata["systemVersion"] as? String { try profile.updateVersion(version, source:"user") }
                if let button = metadata["hasHomeButton"] as? Bool { profile.hasHomeButton = button }
                try persist(profile)
            } else if capability != nil && (force || missing) {
                let visible = try ui.visibleSystemMetadata()
                if let version = visible.version { try profile.updateVersion(version, source:"settings_about") }
                if let model = visible.model { profile.model = model }
                if let explicit = metadata["systemVersion"] as? String { try profile.updateVersion(explicit, source:"user") }
                if let button = metadata["hasHomeButton"] as? Bool { profile.hasHomeButton = button }
                let now = ISO8601DateFormatter().string(from:Date())
                var orientation = profile.orientation(width:ui.width,height:ui.height) ??
                    OrientationProfile(width:ui.width,height:ui.height,calibratedAt:now)
                if capability != .scroll && (force || orientation.spotlightField == nil) {
                    orientation.spotlightField = try ui.spotlight()
                    orientation.calibratedAt = now
                    profile.orientations[orientation.key] = orientation
                    profile.calibratedAt = now
                    try persist(profile)
                }
                if capability != .spotlight && (force || orientation.scroll == nil) {
                    let measurement = try ui.scrollAxes()
                    orientation.scroll = measurement.axes
                    layoutChanged = measurement.screenChanged
                    orientation.calibratedAt = now
                    profile.orientations[orientation.key] = orientation
                    profile.calibratedAt = now
                    try persist(profile)
                }
            }
            let value = profile.orientation(width:ui.width,height:ui.height)
            let fullyCalibrated = value?.spotlightField != nil && value?.scroll != nil
            let coverage = fullyCalibrated ? "当前设备和屏幕方向已标定。" : "请先为当前设备和屏幕方向完成标定。"
            return ["screenChanged":layoutChanged, "deviceID":profile.id, "width":ui.width, "height":ui.height,
                    "orientation":OrientationProfile.key(ui.width,ui.height),"sourceTag":ui.source,
                    "spotlightField":value?.spotlightField as Any? ?? NSNull(),
                    "scroll":value?.scroll?.mapValues(\.object) as Any? ?? NSNull(),
                    "calibrated":fullyCalibrated, "calibratedAt":value?.calibratedAt as Any? ?? NSNull(),
                    "hasHomeButton":profile.knownHomeButton as Any? ?? NSNull(),
                    "appSwitcherRoute":AppSwitcherRoute(hasHomeButton:profile.knownHomeButton).rawValue,
                    "systemVersion":profile.systemVersion as Any? ?? NSNull(),
                    "metadataSource":profile.metadataSource as Any? ?? NSNull(),
                    "model":profile.model as Any? ?? NSNull(),
                    "coverage":coverage,
                    "nextStep":fullyCalibrated ? "几何标定已就绪。" : "执行 deviceuse calibrate \(host.rawValue)；可在设置的关于本机页读取版本，或用 --system-version 与 --home-button 补充已核对的元数据。"]
        }
    }

    private func persist(_ profile: DeviceProfile) throws {
        try store.write(profile)
        sessionProfiles[profile.id] = profile
    }
}
