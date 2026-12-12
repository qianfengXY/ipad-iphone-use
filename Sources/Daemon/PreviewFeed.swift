import Darwin
import Foundation

// This lock is independent of the device operation gate, including during long batches.
final class PreviewFeed {
    private let lock = NSLock()
    private var host: InputHost? = .ipad
    private var screen: LiveScreen?
    private var epoch = UUID().uuidString
    private var action: Object?
    private var selectedID: String?
    var devicesForPreview: (() throws -> Object)?
    var sourceForPreview: ((String) throws -> (id: String, name: String, family: InputHost, screen: LiveScreen))?
    private var viewers = ["activity": 0, "live": 0]

    var status: Object {
        lock.withLock { ["version": 1, "activeHost": host?.rawValue ?? "switching", "viewers": viewers] }
    }

    init(ipad: LiveScreen) { screen = ipad }

    func select(_ next: InputHost?, screen newScreen: LiveScreen?, deviceID: String? = nil) {
        lock.withLock {
            guard host != next || screen !== newScreen || selectedID != deviceID else { return }
            selectedID = deviceID
            host = next
            screen = newScreen
            epoch = UUID().uuidString
            action = nil
        }
    }

    func clearAction() { lock.withLock { action = nil } }

    func record(_ sender: InputHost, _ kind: InputAction, _ fields: Object, deviceID: String? = nil) {
        guard RuntimeSettings.shared.current["previewActions"] == 1 else { return }
        var event: Object = ["type": kind.rawValue, "at": ProcessInfo.processInfo.systemUptime]
        for field in ["x", "y", "toX", "toY", "screenWidth", "screenHeight"] {
            if let n = fields[field] as? Int { event[field] = n }
        }
        if kind == .scroll {
            guard let dx = fields["dx"] as? Int, let dy = fields["dy"] as? Int, dx != 0 || dy != 0 else { return }
            event["dx"] = dx
            event["dy"] = dy
        }
        if kind == .drag, let path = fields["path"] as? [Object], !path.isEmpty {
            let count = min(path.count, 64)
            event["path"] = (0..<count).compactMap { index -> [Int]? in
                let point = path[index * (path.count - 1) / max(1, count - 1)]
                guard let x = point["x"] as? Int, let y = point["y"] as? Int else { return nil }
                return [x, y]
            }
        }
        if kind == .type { event["length"] = fields["length"] as? Int ?? (fields["text"] as? String)?.count }
        lock.withLock { if host == sender && selectedID == deviceID { action = event } }
    }

    func stream(to fd: Int32, args: Object) throws {
        let pin = args["device"] as? String
        guard let mode = args["mode"] as? String, ["activity", "live"].contains(mode),
              Set(args.keys).isSubset(of:["mode","device"]), args["device"] == nil || pin?.isEmpty == false else {
            throw ServiceError("preview_mode", "预览模式需为 activity 或 live。")
        }
        lock.withLock { viewers[mode, default: 0] += 1 }
        defer { lock.withLock { viewers[mode, default: 0] -= 1 } }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var peer = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var held: LiveScreen?
        defer { held?.endDemand() }
        var lastEpoch = ""
        var sequence: UInt64?
        var menuRows: [Object] = []
        var refreshAt = 0.0
        var pinned: (id: String, name: String, family: InputHost, screen: LiveScreen)?
        var resolvedID: String?, pinnedError: String?
        var pinEpoch = UUID().uuidString
        while true {
            let start = ProcessInfo.processInfo.systemUptime
            let refresh = start >= refreshAt
            if refresh {
                refreshAt = start + 2
                menuRows = (try? devicesForPreview?()["devices"] as? [Object]) ?? []
                if let pin {
                    let previous = pinned
                    do {
                        guard let lookup = sourceForPreview else { throw ServiceError("preview_unavailable","此版本尚未支持按设备预览。") }
                        pinned = try lookup(resolvedID ?? pin)
                        resolvedID = pinned?.id
                        pinnedError = nil
                    } catch {
                        pinned = nil
                        pinnedError = error.localizedDescription
                    }
                    if previous?.screen !== pinned?.screen || previous?.id != pinned?.id { pinEpoch = UUID().uuidString }
                }
            }
            let active = lock.withLock { (host, screen, selectedID, epoch) }
            let (target,source,id,version) = pin == nil ? active : (pinned?.family,pinned?.screen,resolvedID,pinEpoch)
            if lastEpoch != version {
                held?.endDemand()
                held = nil
                if mode == "live", let source {
                    source.beginDemand()
                    held = source
                }
                lastEpoch = version
                sequence = nil
            }
            var packet: Object
            do { packet = try source?.previewSample(after: sequence) ?? ["state":"switching"] }
            catch { packet = ["state":"image_error", "message":error.localizedDescription] }
            packet["activeHost"] = target?.rawValue ?? "switching"
            packet["epoch"] = version
            if let id {
                packet["deviceID"] = id
                if let row = menuRows.first(where:{ $0["id"] as? String == id }) {
                    packet["name"] = row["name"]
                    packet["owner"] = row["owner"]
                } else { packet["name"] = pinned?.name }
            }
            if refresh { packet["devices"] = menuRows }
            if let pinnedError { packet["state"] = "unavailable"; packet["message"] = pinnedError }
            let enabled = RuntimeSettings.shared.current["previewActions"] == 1
            let valid = lock.withLock { () -> Bool in
                guard pin != nil || epoch == version else { return false }
                if enabled, host == target, selectedID == id, let action, let at = action["at"] as? Double, ProcessInfo.processInfo.systemUptime - at < 1 {
                    packet["action"] = action
                }
                return true
            }
            if valid {
                if packet["data"] != nil { sequence = packet["sequence"] as? UInt64 }
                guard LocalServer.write(packet, to: fd) else { return }
            }
            // Readability after the subscription means EOF or an unexpected second request, both end the lease.
            let remaining = 1.0 / 12 - (ProcessInfo.processInfo.systemUptime - start)
            let rc = poll(&peer, 1, Int32(max(0, remaining * 1000).rounded(.up)))
            if rc > 0 || (rc < 0 && errno != EINTR) { return }
        }
    }
}
