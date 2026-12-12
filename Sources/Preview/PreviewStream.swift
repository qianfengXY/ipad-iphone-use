import Darwin
import Foundation
import ImageIO

struct PreviewAction: Decodable {
    let type: String
    let at: Double
    let x, y, toX, toY, dx, dy, screenWidth, screenHeight, length: Int?
    let path: [[Int]]?
}

struct PreviewDevice: Decodable, Equatable {
    let id, name: String
    let type: String?
    let owner: String?
}

struct PreviewPacket: Decodable {
    let deviceID, name, owner: String?
    var devices: [PreviewDevice]?
    let activeHost, epoch, state: String
    let message: String?
    let sessionRunning: Bool?
    let width, height: Int?
    let sequence: UInt64?
    let capturedAt: Double?
    let action: PreviewAction?
    let data: Data?
}

struct PreviewUpdate {
    var packet: PreviewPacket
    var image: CGImage?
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

    func start(path: String, continuous: Bool, device: String? = nil, update: @escaping (PreviewUpdate) -> Void, offline: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            while !self.lock.withLock({ self.cancelled }) {
                let reason = self.read(path: path, continuous: continuous, device: device, update: update)
                if self.lock.withLock({ self.cancelled }) { break }
                offline(reason)
                _ = self.retry.wait(timeout: .now() + 1)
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
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ipaduse")
        worker.executableURL = FileManager.default.isExecutableFile(atPath:embedded.path) ? embedded : root.appendingPathComponent("ipaduse")
        worker.arguments = ["start","--wait-input"]
        worker.standardInput = FileHandle.nullDevice
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        try worker.run()
        worker.waitUntilExit()
        if worker.terminationStatus != 0 {
            throw NSError(domain:"iPadUsePreview", code:2,
                          userInfo:[NSLocalizedDescriptionKey:"输入服务启动失败。可在终端运行 ipaduse start --wait-input 查看详情。"])
        }
    }

    static func command(_ op: String, args: [String:Any], path: String, timeoutSeconds: Int? = nil) throws -> [String:Any] {
        func failed(_ text: String) -> NSError { NSError(domain:"iPadUsePreview",code:1,userInfo:[NSLocalizedDescriptionKey:text]) }
        let fd = socket(AF_UNIX,SOCK_STREAM,0)
        guard fd >= 0 else { throw failed("无法打开本地连接。") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: timeoutSeconds ?? (op == "device_tool" ? 310 : 90), tv_usec:0)
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        guard connect(fd,path:path), send(["op":op,"args":args],fd:fd) else { throw failed("未连接本地守护进程。") }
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
                throw failed((row?["error"] as? [String:Any])?["message"] as? String ?? "守护进程未能完成请求。")
            }
            line.append(contentsOf:slice)
        }
        throw failed("未收到完整的守护进程响应。")
    }

    private func read(path: String, continuous: Bool, device: String?, update: (PreviewUpdate) -> Void) -> String {
        let unavailable = "守护进程未连接，正在重试"
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return unavailable }
        defer { lock.withLock { fd = -1; close(socketFD) } }
        guard lock.withLock({ if cancelled { return false }; fd = socketFD; return true }) else { return unavailable }
        guard Self.connect(socketFD, path: path) else { return unavailable }
        var fields = ["mode":continuous ? "live" : "activity"]
        fields["device"] = device
        guard Self.send(["op":"preview_stream", "args":fields], fd:socketFD) else { return unavailable }
        let decoder = JSONDecoder()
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
                guard line.count <= 4 * 1024 * 1024 else { return "预览响应过大" }
                if end == slice.endIndex { break }
                guard let packet = try? decoder.decode(PreviewPacket.self, from: line) else {
                    return "守护进程未提供预览流，请更新取帧服务"
                }
                let image = packet.data.flatMap {
                    CGImageSourceCreateWithData($0 as CFData, nil).flatMap {
                        CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                    }
                }
                update(PreviewUpdate(packet: packet, image: image))
                line.removeAll(keepingCapacity: true)
                slice = slice[(end + 1)...]
            }
        }
    }
}
