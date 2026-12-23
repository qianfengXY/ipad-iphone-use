import AVFoundation
import CryptoKit
import Foundation
import ImageCaptureCore
import IOKit

func wiredSourceTag(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
}

func wiredUSBIdentity(_ serial: String) -> String {
    SHA256.hash(data: Data(normalizedID(serial).utf8)).map { String(format: "%02x", $0) }.joined()
}

func selectedUSBDevice(in mobiles: [WiredDevice], family: String, expected: String?) throws -> WiredDevice {
    guard ["ipad","iphone"].contains(family) else { throw CaptureFailure("未知的有线设备类型。") }
    let sameFamily = mobiles.filter { $0.name.lowercased().hasPrefix(family) }
    let matches = expected.map { hash in sameFamily.filter { wiredUSBIdentity($0.serial) == hash } } ?? sameFamily
    guard matches.count == 1, let device = matches.first, normalizedID(device.serial).count >= 12 else {
        throw CaptureFailure("未找到身份唯一匹配的有线设备。请核对数据线和设备登记。")
    }
    return device
}

// Bind the complete, opaque AVFoundation ID to the physical USB identity.
// Short tags are only for people comparing diagnostic logs.
func wiredScreenIdentity(_ uid: String) -> String {
    SHA256.hash(data: Data(uid.utf8)).map { String(format: "%02x", $0) }.joined()
}

let wiredScreenBindingFile = "wired-screen-sources.json"

func validatedScreenBindings(_ bindings: [String: String]) throws -> [String: String] {
    let hex = Set("0123456789abcdef".utf8)
    let valid = bindings.allSatisfy { usb, screen in
        [usb, screen].allSatisfy { $0.utf8.count == 64 && $0.utf8.allSatisfy(hex.contains) }
    }
    guard valid, Set(bindings.values).count == bindings.count else {
        throw CaptureFailure("有线屏幕绑定包含无效或重复的身份。")
    }
    return bindings
}

func loadWiredScreenBindings() throws -> [String: String] {
    let file = AppPaths.run.appendingPathComponent(wiredScreenBindingFile)
    do {
        return try validatedScreenBindings(JSONDecoder().decode([String: String].self, from: Data(contentsOf: file)))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return [:]
    }
}

func verifiedScreenIndex(for usb: String, among screens: [String], bindings: [String: String]) -> Int? {
    guard let expected = bindings[usb] else { return nil }
    let matches = screens.indices.filter { screens[$0] == expected }
    return matches.count == 1 ? matches[0] : nil
}

// Opaque capture IDs may embed a complete USB serial. A substring shared by two
// attached devices is ambiguous even if only the wrong device has a visible screen.
func screenContainsUniqueUSB(_ sourceID: String, target: String, devices: [WiredDevice]) -> Bool {
    let id = normalizedID(sourceID)
    let serials = devices.map { normalizedID($0.serial) }.filter { $0.count >= 12 && id.contains($0) }
    return serials == [target]
}

func isMobileScreen(_ device: AVCaptureDevice) -> Bool {
    guard device.isConnected, !device.isContinuityCamera, device.hasMediaType(.muxed),
          [0x75736220, 0x6f746872].contains(device.transportType) else { return false }
    return device.modelID == "iOS Device" ||
        device.modelID.range(of: #"^(iPad|iPhone|iPod)[0-9]+,[0-9]+$"#, options: .regularExpression) != nil
}

private struct USBPort: Equatable {
    let location: UInt32
    let product: Int32
}

private struct TetheredCamera {
    let name: String
    let uuid: String
    let port: USBPort
}

// ImageCaptureCore exposes the physical USB port even when AVFoundation uses an opaque screen UUID.
// Browse metadata on the main run loop. Do not open a camera or photo session.
private final class LocalCameras: NSObject, ICDeviceBrowserDelegate {
    // ImageCaptureCore delivers late callbacks. Keep one browser and its delegate alive on the main run loop.
    static let shared = LocalCameras()
    private let browser = ICDeviceBrowser()

    private override init() {
        super.init()
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        guard let local = ICDeviceTypeMask(rawValue: mask) else { return }
        browser.browsedDeviceTypeMask = local
        browser.delegate = self
        browser.start()
    }

    func devices() -> [TetheredCamera] {
        (browser.devices ?? []).filter { $0.usbLocationID != 0 && $0.usbVendorID == 0x05ac }.map {
            TetheredCamera(name: ($0.name ?? "").lowercased(), uuid: normalizedID($0.uuidString ?? ""),
                           port: USBPort(location: UInt32(bitPattern: $0.usbLocationID), product: $0.usbProductID))
        }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {}
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}
}

private func portForUSBSerial(_ serial: String) -> USBPort? {
    let match: [String: Any] = ["IOProviderClass": "IOUSBHostDevice",
                                "IOPropertyMatch": ["idVendor": 0x05ac, "USB Serial Number": serial] as [String: Any]]
    let entry = IOServiceGetMatchingService(kIOMainPortDefault, match as CFDictionary)
    guard entry != 0 else { return nil }
    defer { IOObjectRelease(entry) }
    func number(_ key: String) -> NSNumber? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
    }
    guard let location = number("locationID")?.uint32Value, location != 0,
          let product = number("idProduct")?.int32Value else { return nil }
    return USBPort(location: location, product: product)
}

// Read-only metadata, matched by USB port rather than by the order of either inventory.
func wiredBluetoothName(_ usb: WiredDevice) -> String? {
    guard let port = portForUSBSerial(usb.serial) else { return nil }
    let matches = onImageCaptureQueue { LocalCameras.shared.devices() }.filter { $0.port == port }
    return matches.count == 1 && !matches[0].name.isEmpty ? matches[0].name : nil
}

// A previously unseen screen needs affirmative identity evidence. If both inventories are
// partial, an absent same-named peer could explain the only visible source; use a pin or UUID.
func uniqueWiredScreenIndex(target: String, localNames: [String], screenNames: [String], attachedCount: Int) -> Int? {
    guard !target.isEmpty, localNames.filter({ $0 == target }).count == 1,
          screenNames.count <= attachedCount,
          localNames.filter({ !$0.isEmpty }).count == attachedCount || screenNames.count == attachedCount else { return nil }
    let matches = screenNames.indices.filter { screenNames[$0] == target }
    return matches.count == 1 ? matches[0] : nil
}

private func physicalScreen(_ candidates: [AVCaptureDevice], local: [TetheredCamera],
                            targetPort: USBPort?, ports: [USBPort?]) -> (AVCaptureDevice, String)? {
    guard let targetPort else { return nil }
    let atPort = local.filter { $0.port == targetPort }
    guard atPort.count == 1, let target = atPort.first else { return nil }
    let uuidMatches = candidates.filter { !target.uuid.isEmpty && normalizedID($0.uniqueID) == target.uuid }
    if !uuidMatches.isEmpty {
        return uuidMatches.count == 1 ? (uuidMatches[0], "目标 USB 端口与屏幕 UUID 对应") : nil
    }
    let names = ports.compactMap { port -> String? in
        guard let port else { return nil }
        let cameras = local.filter { $0.port == port }
        return cameras.count == 1 ? cameras[0].name : nil
    }
    let mobile = candidates.filter(isMobileScreen)
    guard let index = uniqueWiredScreenIndex(target: target.name, localNames: names,
            screenNames: mobile.map { $0.localizedName.lowercased() }, attachedCount: ports.count) else { return nil }
    return (mobile[index], "目标 USB 端口的相机名称与唯一有线屏幕对应")
}

private func onImageCaptureQueue<T>(_ action: () -> T) -> T {
    if Thread.isMainThread { return action() }
    return DispatchQueue.main.sync(execute: action)
}

// ImageCaptureCore delivers discovery callbacks on the main run loop.
func findWiredScreen(family: String, expectedUSB: String? = nil, verifiedSources: [String: String]? = nil, event logEvent: (String, [String: Any]) -> Void) throws -> AVCaptureDevice {
    let usb = try WiredDevice.connected()
    let familyName = family == "iphone" ? "iPhone" : "iPad"
    let target = try selectedUSBDevice(in:usb,family:family,expected:expectedUSB)
    let soleFamilyMember = usb.filter { $0.name.lowercased().hasPrefix(family) }.count == 1
    let serial = normalizedID(target.serial)
    let usbID = wiredUSBIdentity(serial)
    guard expectedUSB == nil || usbID == expectedUSB else { throw CaptureFailure("目标的有线身份已改变。") }
    let bindings = try verifiedSources.map(validatedScreenBindings) ?? loadWiredScreenBindings()
    lazy var ports = usb.map { portForUSBSerial($0.serial) }
    lazy var targetPort = portForUSBSerial(target.serial)
    func checked(_ device: AVCaptureDevice, reason: String, requiresSole: Bool = false, stableInventory: Bool = false) throws -> AVCaptureDevice {
        let current = try WiredDevice.connected()
        let live = try selectedUSBDevice(in:current,family:family,expected:requiresSole ? nil : usbID)
        guard (!stableInventory || Set(current.map(\.registryID)) == Set(usb.map(\.registryID))),
              normalizedID(live.serial) == serial, live.registryID == target.registryID, device.isConnected,
              !device.uniqueID.isEmpty else { throw CaptureFailure("选源期间目标 USB 设备或屏幕发生变化。") }
        logEvent("选定有线\(familyName)", ["USB标识摘要": wiredSourceTag(serial),
              "采集标识摘要": wiredSourceTag(normalizedID(device.uniqueID)), "依据":reason])
        return device
    }
    logEvent("有线设备", ["设备": usb.map { ["产品": $0.name, "USB标识摘要": wiredSourceTag(normalizedID($0.serial))] }])
    try enableScreenDevices()   // The CMIO screen-device opt-in is per process.
    let end = ProcessInfo.processInfo.systemUptime + 16
    var previous: [String]?
    var lastPhysical: [String]?
    // A newly started helper can see an empty discovery list while CoreMediaIO
    // registers the USB sources. Keep a main-run-loop observer alive during retry.
    // The pinned identity remains mandatory regardless of the discovery path.
    var observer: AVCaptureDevice.DiscoverySession?
    var visible = 0
    var matching = 0
    repeat {
        var all = externalCaptureDevices()
        if let observer {
            let observed = onImageCaptureQueue { observer.devices.filter { $0.isConnected && !$0.isContinuityCamera } }
            let fresh = Set(all.map(\.uniqueID))
            all += observed.filter { !fresh.contains($0.uniqueID) }
        }
        let candidates = all.filter { $0.hasMediaType(.muxed) }
        if !candidates.isEmpty { DiscoveryRecovery.shared.noteScreen() }
        let ids = all.map { $0.uniqueID }.sorted()
        if ids != previous {
            logEvent("枚举外部来源", ["来源": all.map { device -> [String: Any] in
                let label = device.localizedName.lowercased()
                return ["标识摘要": wiredSourceTag(normalizedID(device.uniqueID)), "型号": device.modelID,
                        "名称类别": label.contains("iphone") ? "iPhone" : label.contains("ipad") ? "iPad" : "其他",
                        "名称摘要": wiredSourceTag(label), "复合媒体": device.hasMediaType(.muxed),
                        "传输类型": device.transportType, "其他进程使用中": device.isInUseByAnotherApplication]
            }])
            previous = ids
        }
        if bindings[usbID] != nil {
            let mobile = candidates.filter(isMobileScreen)
            let digests = mobile.map { wiredScreenIdentity($0.uniqueID) }
            if let index = verifiedScreenIndex(for: usbID, among: digests, bindings: bindings) {
                return try checked(mobile[index], reason: "当前 USB 身份与已实测的完整屏幕标识匹配")
            }
            visible = mobile.count
            matching = digests.filter { $0 == bindings[usbID] }.count
            if observer == nil {
                observer = onImageCaptureQueue {
                    AVCaptureDevice.DiscoverySession(deviceTypes:[.external],mediaType:.muxed,position:.unspecified)
                }
                try enableScreenDevices()
            }
            // A pending pin must never fall through to a different screen.
        } else {
            let reserved = Set(bindings.values)
            let available = candidates.filter { isMobileScreen($0) && !$0.uniqueID.isEmpty && !reserved.contains(wiredScreenIdentity($0.uniqueID)) }
            let exact = available.filter { screenContainsUniqueUSB($0.uniqueID,target:serial,devices:usb) }
            let usbModel = available.filter {
                $0.transportType == 0x75736220 &&
                    $0.modelID.range(of: "^\(familyName)[0-9]+,[0-9]+$", options: .regularExpression) != nil
            }
            // Registered targets require a pin, a full serial match, or a physical port proof.
            let matches = exact.isEmpty && expectedUSB == nil && soleFamilyMember ? usbModel : exact
            guard matches.count <= 1 else { throw CaptureFailure("有多个符合身份条件的\(familyName)来源。") }
            if let device = matches.first {
                return try checked(device, reason: exact.isEmpty ? "USB 传输及目标硬件型号" : "采集标识含完整 USB 序列号", requiresSole:exact.isEmpty,stableInventory:true)
            }
            if !available.isEmpty {
                let local = onImageCaptureQueue { LocalCameras.shared.devices() }
                let tags = local.map { "\($0.port):\($0.uuid):\($0.name)" }.sorted()
                if tags != lastPhysical {
                    logEvent("本地 USB 相机元数据", ["目标端口": targetPort?.location ?? 0,
                        "设备": local.map { ["端口": $0.port.location, "USB产品ID": $0.port.product,
                                           "名称摘要": wiredSourceTag($0.name), "UUID摘要": wiredSourceTag($0.uuid)] as [String: Any] }])
                    lastPhysical = tags
                }
                if let (device, reason) = physicalScreen(candidates.filter(isMobileScreen), local: local, targetPort: targetPort, ports: ports),
                   !reserved.contains(wiredScreenIdentity(device.uniqueID)) {
                    return try checked(device, reason: reason,stableInventory:true)
                }
            }
        }
        if Thread.isMainThread { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25)) }
        else { Thread.sleep(forTimeInterval: 0.25) }
    } while ProcessInfo.processInfo.systemUptime < end
    if bindings[usbID] != nil {
        throw CaptureFailure("USB 已连接。发现 \(visible) 个移动设备画面源，匹配已登记 \(familyName) 的有 \(matching) 个。请解锁该设备并重新连接数据线。")
    }
    throw CaptureFailure("USB 上有\(familyName)，但尚未找到可唯一对应的屏幕源。")
}
