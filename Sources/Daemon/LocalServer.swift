import Darwin
import Foundation

typealias Object = [String: Any]

struct ServiceError: LocalizedError {
    let code: String
    let message: String
    let details: Object
    init(_ code: String, _ message: String, details: Object = [:]) {
        self.code = code; self.message = message; self.details = details
    }
    var errorDescription: String? { message }
}

private func socketError(_ operation: String) -> ServiceError {
    ServiceError("socket_error", "\(operation)失败，系统错误号 \(errno)。")
}

final class LocalServer {
    private let listener: Int32
    private let lock: Int32
    private let path: String

    init(directory: URL) throws {
        let fs = FileManager.default
        try fs.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        path = directory.appendingPathComponent("ipadused.sock").path
        let bytes = Array(try AppPaths.socketName(path).utf8) + [UInt8(0)]
        var address = sockaddr_un()
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw ServiceError("socket_path", "运行目录路径过长，无法建立本地连接。")
        }
        let lockPath = directory.appendingPathComponent("ipadused.lock").path
        let gate = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard gate >= 0 else { throw socketError("打开守护进程锁") }
        guard flock(gate, LOCK_EX | LOCK_NB) == 0 else {
            close(gate)
            throw ServiceError("daemon_running", "设备服务已在运行。")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(gate); throw socketError("创建 socket") }
        do {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == geteuid() else {
                    throw ServiceError("socket_path", "socket 路径已被其他文件占用。")
                }
                guard unlink(path) == 0 else { throw socketError("清理旧 socket") }
            } else if errno != ENOENT { throw socketError("检查 socket 路径") }
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let rc = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw socketError("绑定 socket") }
            guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
                _ = unlink(path)
                throw socketError("监听 socket")
            }
        } catch {
            close(fd); close(gate)
            throw error
        }
        listener = fd
        lock = gate
    }

    deinit { unlink(path); close(listener); close(lock) }

    func start(preview: ((Int32, Object) throws -> Void)? = nil,
               identify: ((Int32, Object) -> Object)? = nil, _ handler: @escaping (String, Object) throws -> Object) {
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let client = accept(self.listener, nil, nil)
                guard client >= 0 else {
                    if errno == EINTR { continue }
                    break
                }
                var uid: uid_t = 0
                var gid: gid_t = 0
                guard getpeereid(client, &uid, &gid) == 0, uid == geteuid() else { close(client); continue }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { close(client) }
                    var timeout = timeval(tv_sec: 10, tv_usec: 0)
                    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    var one: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    var shutdown = false
                    let reply: Object
                    do {
                        let req = try self.readRequest(client)
                        guard let op = req["op"] as? String, let args = req["args"] as? Object else {
                            throw ServiceError("invalid_request", "请求需要 op 字符串和 args 对象。")
                        }
                        if op == "preview_stream", let preview {
                            try preview(client, args)
                            return
                        }
                        reply = ["ok": true, "result": try handler(op, identify?(client,args) ?? args)]
                        shutdown = op == "shutdown"
                    } catch {
                        let typed = error as? ServiceError
                        var info = typed?.details ?? [:]
                        info["code"] = typed?.code ?? "operation_failed"
                        info["message"] = error.localizedDescription
                        reply = ["ok": false, "error": info]
                    }
                    _ = Self.write(reply, to: client)
                    if shutdown {
                        unlink(self.path)
                        exit(0)
                    }
                }
            }
        }
    }

    static func write(_ object: Object, to fd: Int32) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return false }
        data.append(10)
        return write(data, to:fd)
    }

    static func write(_ data: Data, to fd: Int32) -> Bool {
        return data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return false }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.send(fd, start.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    private func readRequest(_ client: Int32) throws -> Object {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while data.count <= 1024 * 1024 {
            let n = Darwin.read(client, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            let part = chunk.prefix(n)
            if let end = part.firstIndex(of: 0x0a) {
                data.append(contentsOf: part[..<end])
                guard data.count <= 1024 * 1024,
                      let req = try? JSONSerialization.jsonObject(with: data) as? Object else { break }
                return req
            }
            data.append(contentsOf: part)
        }
        throw ServiceError("invalid_request", "需要一行完整的 JSON 请求，最大 1 MiB。")
    }
}
