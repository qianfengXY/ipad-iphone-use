import Darwin
import Foundation
import ImageIO
import Metal

struct PreviewAction: Decodable {
    let type: String
    let at: Double
    let x, y, toX, toY, dx, dy, screenWidth, screenHeight, length: Int?
    let path: [[Int]]?
}

struct PreviewClient: Decodable, Equatable {
    let name, phase: String
    var direct: Bool { name.hasPrefix(ControlClient.directPrefix) }
    var mode: String { direct ? L("直接操作","Direct Control") : L("工具调用","AI tools") }
    var displayName: String {
        guard direct else { return serviceText(ControlClient.display(name)) }
        let source = name.dropFirst(ControlClient.directPrefix.count).trimmingCharacters(in:CharacterSet(charactersIn:" ·"))
        return source.isEmpty ? L("预览窗口","Console") : source
    }
    var modeTitle: String { phase == "checking" ? status : mode + " · " + title }
    var status: String {
        switch phase {
        case "checking": return L("输入自检中","Checking input")
        case "running": return L("操作中","Working")
        case "queued": return L("排队中","Queued")
        case "reserved", "waiting": return L("等待下一步","Waiting")
        case "recent": return L("刚刚操作","Just used")
        default: return L("已占用","In use")
        }
    }
    var title: String { phase == "checking" ? status : displayName + " · " + status }
}

struct PreviewActivity: Decodable, Equatable {
    let clients: [String:PreviewClient]
    let paused, draining: Bool
    let waiting: [String:String]?

    // The feed keeps real leases separate, so this label never becomes a device owner.
    func displayClient(for id: String) -> PreviewClient? {
        let live = clients[id]
        guard !paused, live == nil || live?.phase == "recent", let name = waiting?[id] else { return live }
        return PreviewClient(name:name,phase:"waiting")
    }
}

struct PreviewDevice: Decodable, Equatable {
    let id, name: String
    let type: String?
    let owner: String?
    let wired, paired, calibrated, active, isDefault: Bool?
}

struct PreviewPacket: Decodable {
    let deviceID, name, owner: String?
    var devices: [PreviewDevice]?
    let activity: PreviewActivity?
    let activeHost, epoch, state: String
    let message: String?
    let sessionRunning: Bool?
    let width, height: Int?
    let sequence: UInt64?
    let capturedAt: Double?
    let action: PreviewAction?
    let data: Data?
    var bgraBytes: Int?
    var iccProfile: Data?
}

struct PreviewUpdate {
    var packet: PreviewPacket
    var image: CGImage?
    var storage: PreviewStorage?
}

// Share the tightly packed socket payload with both Core Graphics and Metal.
// Keep a small free list per subscription. Retained images and GPU commands
// own their leases independently of the next read, including during rotation.
final class PreviewStorage: @unchecked Sendable {
    final class Pool {
        private let device = MTLCreateSystemDefaultDevice()
        private let lock = NSLock()
        private var free: [MTLBuffer] = []
        private var size = 0

        func take(_ count: Int) -> PreviewStorage? {
            let cached = lock.withLock { () -> MTLBuffer? in
                if count != size { free.removeAll(); size = count }
                return free.popLast()
            }
            guard let buffer = cached ?? device?.makeBuffer(length:count,options:.storageModeShared) else { return nil }
            return PreviewStorage(buffer,self)
        }

        fileprivate func recycle(_ buffer: MTLBuffer) {
            lock.withLock {
                if buffer.length == size && free.count < 2 { free.append(buffer) }
            }
        }
    }

    let buffer: MTLBuffer
    private weak var pool: Pool?
    private init(_ buffer: MTLBuffer, _ pool: Pool) { self.buffer = buffer; self.pool = pool }
    deinit { pool?.recycle(buffer) }

    func bytes() -> Data {
        Data(bytesNoCopy:buffer.contents(),count:buffer.length,deallocator:.custom { [self] _,_ in
            withExtendedLifetime(self) {}
        })
    }
}

// Owns one read-only subscription. Shutting down the socket wakes a blocked read on mode change or window close.
final class PreviewStream {
    private let lock = NSLock()
    private let retry = DispatchSemaphore(value: 0)
    private var fd: Int32 = -1
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        }
        retry.signal()
    }

    func start(path: String, continuous: Bool, device: String? = nil, displayRate: Bool = false,
               update: @escaping (PreviewUpdate) -> Void, offline: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var native = true
            var requestRate = continuous && displayRate
            while !self.lock.withLock({ self.cancelled }) {
                guard let reason = self.read(path:path, continuous:continuous, device:device, native:native,
                                             displayRate:requestRate, update:update) else {
                    // Try plain BGRA before falling back to legacy JPEG.
                    if requestRate { requestRate = false } else { native = false }
                    continue
                }
                if self.lock.withLock({ self.cancelled }) { break }
                offline(reason)
                _ = self.retry.wait(timeout: .now() + 1)
                native = true
                requestRate = continuous && displayRate
            }
        }
    }

    private static func connect(_ socketFD: Int32, path: String) -> Bool {
        var addr = sockaddr_un()
        let pathBytes = Array(path.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { return false }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(socketFD, &uid, &gid) == 0, uid == geteuid() else { return false }
        var one: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return true
    }

    private static func send(_ request: [String:Any], fd socketFD: Int32) -> Bool {
        guard var bytes = try? JSONSerialization.data(withJSONObject: request) else { return false }
        bytes.append(10)
        let sent = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var done = 0
            while done < raw.count {
                let n = Darwin.send(socketFD, base.advanced(by: done), raw.count - done, MSG_NOSIGNAL)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
        return sent
    }

    // Registration is a finite request started only by the user's Add Device menu. The
    // streaming connection never carries input or changes the selected Bluetooth host.
    static func startRegisteredInput() throws {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let worker = Process()
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/deviceuse")
        worker.executableURL = FileManager.default.isExecutableFile(atPath:embedded.path) ? embedded : root.appendingPathComponent("deviceuse")
        worker.arguments = ["start","--wait-input"]
        worker.standardInput = FileHandle.nullDevice
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        try worker.run()
        worker.waitUntilExit()
        if worker.terminationStatus != 0 {
            throw NSError(domain:"iPadUsePreview", code:2,
                          userInfo:[NSLocalizedDescriptionKey:L("输入服务启动失败。可在终端运行 deviceuse start --wait-input 查看详情。","The input service did not start. For details, run deviceuse start --wait-input in Terminal.")])
        }
    }

    static func command(_ op: String, args: [String:Any], path: String, timeoutSeconds: Int? = nil) throws -> [String:Any] {
        func failed(_ text: String) -> NSError { NSError(domain:"iPadUsePreview",code:1,userInfo:[NSLocalizedDescriptionKey:text]) }
        let fd = socket(AF_UNIX,SOCK_STREAM,0)
        guard fd >= 0 else { throw failed(L("无法打开本地连接。","Could not open a local connection.")) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: timeoutSeconds ?? (op == "device_tool" ? 310 : 90), tv_usec:0)
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        guard connect(fd,path:path), send(["op":op,"args":args],fd:fd) else { throw failed(L("未连接本地守护进程。","Not connected to the device service.")) }
        var line = Data(), bytes = [UInt8](repeating:0,count:32768)
        while line.count < 64*1024*1024 {
            let count = Darwin.read(fd,&bytes,bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let slice = bytes[..<count]
            if let end = slice.firstIndex(of:10) {
                line.append(contentsOf:slice[..<end])
                let row = try JSONSerialization.jsonObject(with:line) as? [String:Any]
                if row?["ok"] as? Bool == true, let result = row?["result"] as? [String:Any] { return result }
                let error = row?["error"] as? [String:Any]
                throw NSError(domain:"iPadUsePreview",code:1,userInfo:[
                    NSLocalizedDescriptionKey:(error?["message"] as? String).map(serviceText) ?? L("守护进程未能完成请求。","The device service could not complete the request."),
                    "serviceCode":error?["code"] as? String ?? ""
                ])
            }
            line.append(contentsOf:slice)
        }
        throw failed(L("未收到完整的守护进程响应。","The device service sent an incomplete response."))
    }

    private func read(path: String, continuous: Bool, device: String?, native: Bool, displayRate: Bool,
                      update: (PreviewUpdate) -> Void) -> String? {
        let unavailable = L("守护进程未连接，正在重试","Device service not connected. Retrying…")
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return unavailable }
        defer { lock.withLock { fd = -1; close(socketFD) } }
        guard lock.withLock({ if cancelled { return false }; fd = socketFD; return true }) else { return unavailable }
        guard Self.connect(socketFD, path: path) else { return unavailable }
        var fields = ["mode":continuous ? "live" : "activity"]
        fields["device"] = device
        if native { fields["format"] = PreviewPixels.format }
        if displayRate { fields["cadence"] = "display" }
        guard Self.send(["op":"preview_stream", "args":fields], fd:socketFD) else { return unavailable }
        return Self.receive(from:socketFD, native:native, pooled:continuous && native, update:update)
    }

    static func receive(from socketFD: Int32, native: Bool, pooled: Bool = false, update: (PreviewUpdate) -> Void) -> String? {
        let unavailable = L("守护进程未连接，正在重试","Device service not connected. Retrying…")
        let decoder = JSONDecoder()
        lazy var pool = PreviewStorage.Pool()
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            let n = Darwin.read(socketFD, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return unavailable }
            var slice = buffer[..<n]
            while !slice.isEmpty {
                let end = slice.firstIndex(of: 10) ?? slice.endIndex
                line.append(contentsOf: slice[..<end])
                guard line.count <= 4 * 1024 * 1024 else { return L("预览响应过大","The preview response is too large") }
                if end == slice.endIndex { break }
                guard let packet = try? decoder.decode(PreviewPacket.self, from: line) else {
                    if native, let reply = try? JSONSerialization.jsonObject(with:line) as? [String:Any],
                       (reply["error"] as? [String:Any])?["code"] as? String == "preview_mode" { return nil }
                    return L("守护进程未提供预览流，请更新取帧服务","The device service has no preview. Update the app.")
                }
                line.removeAll(keepingCapacity: true)
                slice = slice[(end + 1)...]
                let image: CGImage?
                var storage: PreviewStorage?
                if let count = packet.bgraBytes {
                    guard native, packet.data == nil, let w = packet.width, let h = packet.height,
                          PreviewPixels.byteCount(width:w, height:h) == count else { return L("预览帧大小无效","Invalid preview frame size") }
                    // The header read can also contain pixels or the next packet.
                    // Stop at the exact frame boundary, even if a pixel contains LF.
                    let prefix = min(slice.count,count)
                    if pooled && (packet.activeHost == "ipad" || packet.activeHost == "iphone") {
                        storage = pool.take(count)
                    }
                    var pixels = storage?.bytes() ?? Data(count:count)
                    let complete = pixels.withUnsafeMutableBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return false }
                        if let lease = storage, base != lease.buffer.contents() { storage = nil }
                        raw.copyBytes(from:slice.prefix(prefix))
                        var offset = prefix
                        while offset < count {
                            let n = Darwin.read(socketFD,base.advanced(by:offset),count-offset)
                            if n < 0 && errno == EINTR { continue }
                            guard n > 0 else { return false }
                            offset += n
                        }
                        return true
                    }
                    guard complete else { return unavailable }
                    slice = slice.dropFirst(prefix)
                    guard let decoded = PreviewPixels.image(width:w,height:h,bytes:pixels,profile:packet.iccProfile)
                    else { return L("无法显示原分辨率预览帧","Could not show the full-resolution preview") }
                    image = decoded
                } else {
                    image = packet.data.flatMap {
                        CGImageSourceCreateWithData($0 as CFData, nil).flatMap {
                            CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                        }
                    }
                }
                update(PreviewUpdate(packet: packet, image: image, storage:storage))
            }
        }
    }
}
