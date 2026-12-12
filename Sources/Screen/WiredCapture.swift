import AVFoundation
import CoreMediaIO
import Darwin
import Foundation
import IOKit

struct CaptureFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct WiredDevice {
    let name: String
    let serial: String
    var registryID: UInt64 = 0

    static func connected() throws -> [WiredDevice] {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator
        )
        guard status == KERN_SUCCESS else { throw CaptureFailure("读取 USB 设备树失败，代码 \(status)。") }
        defer { IOObjectRelease(iterator) }
        var devices: [WiredDevice] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue()
            }
            guard (property("idVendor") as? NSNumber)?.intValue == 0x05ac,
                  let name = property("USB Product Name") as? String,
                  ["ipad", "iphone", "ipod"].contains(where: name.lowercased().hasPrefix) else { continue }
            var id: UInt64 = 0
            _ = IORegistryEntryGetRegistryEntryID(entry, &id)
            devices.append(WiredDevice(name:name,serial:property("USB Serial Number") as? String ?? "",registryID:id))
        }
        return devices
    }
}

func normalizedID(_ value: String) -> String {
    value.lowercased().filter { $0.isLetter || $0.isNumber }
}

func externalCaptureDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: nil, position: .unspecified)
        .devices.filter { $0.isConnected && !$0.isContinuityCamera }
}

func enableScreenDevices() throws {
    var address = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var enabled: UInt32 = 1
    let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                           UInt32(MemoryLayout.size(ofValue: enabled)), &enabled)
    guard status == noErr else { throw CaptureFailure("CoreMediaIO 启用本进程的屏幕采集设备失败，OSStatus \(status)。") }
}

func cameraStatus(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "尚未决定（notDetermined）"
    case .authorized: return "已允许（authorized）"
    case .denied: return "被拒绝（denied）"
    case .restricted: return "受限制（restricted）"
    @unknown default: return "未知值 \(status.rawValue)"
    }
}

// launchd may throttle iOSScreenCaptureAssistant for ten seconds across client restarts.
// A premature first CMIO discovery can leave that client with a failed Mach port.
private func spaceCaptureStarts() {
    let dir = AppPaths.run
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
    let path = dir.appendingPathComponent("cmio-start").path
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { return }
    var previous = 0.0
    let bytes = MemoryLayout<Double>.size
    if pread(fd, &previous, bytes, 0) == bytes {
        let elapsed = ProcessInfo.processInfo.systemUptime - previous
        if (0..<12).contains(elapsed) { Thread.sleep(forTimeInterval: 12 - elapsed) }
    }
    var now = ProcessInfo.processInfo.systemUptime
    _ = pwrite(fd, &now, bytes, 0)
}

func findWiredIPad(note: (String) -> Void) throws -> AVCaptureDevice {
    let mobile = try WiredDevice.connected()
    let ipads = mobile.filter { $0.name.lowercased().hasPrefix("ipad") }
    guard ipads.count == 1 else { throw CaptureFailure("USB 树中检测到 \(ipads.count) 台 iPad，无法唯一选择。") }
    let bindings = try loadWiredScreenBindings()
    if mobile.count > 1 || !bindings.isEmpty {
        return try findWiredScreen(family: "ipad", verifiedSources: bindings) { event, _ in note(event) }
    }
    let serial = normalizedID(ipads[0].serial)
    spaceCaptureStarts()
    let before = Set(externalCaptureDevices().map(\.uniqueID))
    try enableScreenDevices()
    note("CoreMediaIO 已启用有线屏幕设备，USB 树中有一台 iPad。")
    let end = ProcessInfo.processInfo.systemUptime + 15
    var lastDescription: [String]?
    repeat {
        let devices = externalCaptureDevices()
        let descriptions = devices.map { device in
            "\(device.localizedName)（型号 \(device.modelID)，复合媒体 \(device.hasMediaType(.muxed))）"
        }.sorted()
        if descriptions != lastDescription {
            note("外置采集设备：\(descriptions.isEmpty ? "暂无" : descriptions.joined(separator: "、"))。")
            lastDescription = descriptions
        }
        let exact = devices.filter { serial.count >= 12 && normalizedID($0.uniqueID).contains(serial) }
        let matches = exact.isEmpty ? devices.filter { device in
            guard mobile.count == 1, device.hasMediaType(.muxed) else { return false }
            let label = "\(device.localizedName) \(device.modelID)".lowercased()
            return !before.contains(device.uniqueID) || label.contains("ipad")
        } : exact
        guard matches.count <= 1 else { throw CaptureFailure("有多个匹配的采集源，无法唯一选择有线 iPad。") }
        if let device = matches.first {
            note("已选有线 iPad 来源：\(device.localizedName)，型号 \(device.modelID)。")
            return device
        }
        Thread.sleep(forTimeInterval: 0.35)
    } while ProcessInfo.processInfo.systemUptime < end
    throw CaptureFailure("15 秒内未发现可与 USB iPad 对应的采集源。")
}

func configureWiredCapture(_ session: AVCaptureSession, device: AVCaptureDevice,
                           output: AVCaptureVideoDataOutput, delegate: AVCaptureVideoDataOutputSampleBufferDelegate,
                           queue: DispatchQueue) throws {
    let input = try AVCaptureDeviceInput(device: device)
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    guard session.canAddInput(input) else { throw CaptureFailure("会话无法接入所选有线设备。") }
    session.addInput(input)
    func area(_ format: AVCaptureDevice.Format) -> Int64 {
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return Int64(size.width) * Int64(size.height)
    }
    if let best = device.formats.max(by: { area($0) < area($1) }),
       area(best) > area(device.activeFormat) {
        try device.lockForConfiguration()
        device.activeFormat = best
        device.unlockForConfiguration()
    }
    guard session.canAddOutput(output) else { throw CaptureFailure("会话无法接入视频帧输出。") }
    output.alwaysDiscardsLateVideoFrames = true
    output.setSampleBufferDelegate(delegate, queue: queue)
    session.addOutput(output)
    if output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) {
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }
}

// These controls belong only to this capture session. A muxed/video port must stay
// enabled for frames to arrive, even on devices that supply no separate audio port.
func disableWiredAudioReception(_ session: AVCaptureSession) -> [String: Any] {
    session.beginConfiguration()
    let ports = session.inputs.flatMap { $0.ports }
    let audioPorts = ports.filter { $0.mediaType == .audio }
    for port in audioPorts { port.isEnabled = false }
    let audioLinks = session.connections.filter { link in
        !link.inputPorts.isEmpty && link.inputPorts.allSatisfy { $0.mediaType == .audio }
    }
    for link in audioLinks { link.isEnabled = false }
    let channels = session.connections.flatMap { $0.audioChannels }
    for channel in channels {
        channel.volume = 0
        channel.isEnabled = false
    }
    session.commitConfiguration()
    return ["inputPortTypes": ports.map { $0.mediaType.rawValue },
            "audioInputPorts": audioPorts.count, "enabledAudioInputPorts": audioPorts.filter(\.isEnabled).count,
            "enabledAudioConnections": audioLinks.filter(\.isEnabled).count, "audioChannels": channels.count,
            "audibleChannels": channels.filter { $0.isEnabled && $0.volume > 0 }.count,
            "audioOutputs": session.outputs.filter { $0 is AVCaptureAudioDataOutput || $0 is AVCaptureAudioPreviewOutput }.count,
            "videoOutputs": session.outputs.filter { $0 is AVCaptureVideoDataOutput }.count]
}
