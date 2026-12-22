import Darwin
import Foundation

// This lock is independent of the device operation gate, including during long batches.
final class PreviewFeed {
    private static let interactiveRates = PreviewClock.rates
    private static let normalRates = 12...12
    private static let interactiveBuffer: Int32 = 256 * 1024
    private let lock = NSLock()
    private var host: InputHost? = .ipad
    private var screen: LiveScreen?
    private var epoch = UUID().uuidString
    private var action: Object?
    private var selectedID: String?
    var devicesForPreview: (() throws -> Object)?
    var activityForPreview: (() -> Object)?
    var sourceForPreview: ((String) throws -> (id: String, name: String, family: InputHost, screen: LiveScreen))?
    private var viewers = ["activity": 0, "live": 0]
    private var liveImages: UInt64 = 0
    private var lastSentAt = 0.0

    var status: Object {
        let (source, snapshot) = lock.withLock { () -> (LiveScreen?, Object) in
            (screen, ["version":1, "activeHost":host?.rawValue ?? "switching", "viewers":viewers,
                      "liveImages":liveImages, "lastSentAt":lastSentAt])
        }
        var result = snapshot
        result["capture"] = source?.previewTiming
        return result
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

    static func write(_ packet: Object, pixels: PreviewPixels?, to fd: Int32) -> Bool {
        guard let pixels else { return LocalServer.write(packet,to:fd) }
        var header = packet
        header["bgraBytes"] = pixels.bytes.count
        header["iccProfile"] = pixels.profile?.base64EncodedString()
        return LocalServer.write(header,to:fd) && LocalServer.write(pixels.bytes,to:fd)
    }

    // Explicit live viewing can follow touch input on the device itself. Automatic
    // direct viewing still follows the actual turn, never a past activity label.
    static func frameRates(native: Bool, mode: String, host: InputHost?, id: String?, activity: Object?,
                           displayRate: Bool = false) -> ClosedRange<Int> {
        guard native, mode == "live", host == .ipad || host == .iphone, let id,
              activity?["paused"] as? Bool == false else { return normalRates }
        if displayRate { return interactiveRates }
        guard let clients = activity?["clients"] as? Object, let row = clients[id] as? Object,
              row["direct"] as? Bool == true, let phase = row["phase"] as? String,
              phase == "running" || phase == "reserved" else { return normalRates }
        return interactiveRates
    }

    static func nextInteractiveSample(after start: TimeInterval, sentImage: Bool,
                                      scheduled: TimeInterval? = nil) -> ClosedRange<TimeInterval> {
        // Keep the 90 Hz clock anchored through small timer overruns. A slow
        // source or blocked writer starts a fresh period, with no catch-up burst.
        let anchor = scheduled.flatMap { (0...0.0015).contains(start - $0) ? $0 : nil } ?? start
        let earliest = sentImage ? anchor + PreviewClock.period : start
        return earliest...(start + 1 / Double(interactiveRates.lowerBound))
    }

    func stream(to fd: Int32, args: Object) throws {
        let pin = args["device"] as? String
        let native = args["format"] as? String == PreviewPixels.format
        let displayRate = args["cadence"] as? String == "display"
        guard let mode = args["mode"] as? String, ["activity", "live"].contains(mode),
              Set(args.keys).isSubset(of:["mode","device","format","cadence"]), args["format"] == nil || native,
              args["cadence"] == nil || (displayRate && native && mode == "live"),
              args["device"] == nil || pin?.isEmpty == false else {
            throw ServiceError("preview_mode", "预览模式需为 activity 或 live。")
        }
        lock.withLock { viewers[mode, default: 0] += 1 }
        defer { lock.withLock { viewers[mode, default: 0] -= 1 } }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // A full iPad image is ~16 MB. A modest send buffer avoids thousands
        // of wakeups per frame without queueing even a single complete image.
        var originalBuffer: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        let canTune = native && mode == "live" &&
            getsockopt(fd,SOL_SOCKET,SO_SNDBUF,&originalBuffer,&length) == 0 &&
            originalBuffer > 0 && originalBuffer < Self.interactiveBuffer
        var boosted = false
        var peer = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var held: LiveScreen?
        defer { held?.endDemand() }
        var lastEpoch = ""
        var sequence: UInt64?
        var storage = Data()
        var scheduled: TimeInterval?
        lazy var clock = PreviewClock()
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
                storage = Data()
                scheduled = nil
            }
            var packet: Object
            var pixels: PreviewPixels?
            // Rate and frame selection must use the same lease snapshot.
            let activity = activityForPreview?()
            let rates = Self.frameRates(native:native,mode:mode,host:target,id:id,activity:activity,displayRate:displayRate)
            let interactive = rates == Self.interactiveRates
            let sampledAt = ProcessInfo.processInfo.systemUptime
            do {
                (packet,pixels) = try source?.previewSample(after:sequence,native:native,interactive:interactive,
                                                           displayRate:displayRate,storage:&storage) ?? (["state":"switching"],nil)
            }
            catch { packet = ["state":"image_error", "message":error.localizedDescription] }
            if packet["sessionRunning"] as? Bool != true { storage = Data() }
            packet["activeHost"] = target?.rawValue ?? "switching"
            packet["epoch"] = version
            packet["activity"] = activity
            let clients = activity?["clients"] as? Object
            if let id {
                packet["deviceID"] = id
                if let row = menuRows.first(where:{ $0["id"] as? String == id }) {
                    packet["name"] = row["name"]
                    if let client = clients?[id] as? Object, client["phase"] as? String != "checking" { packet["owner"] = client["name"] }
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
            if canTune && boosted != interactive {
                var size = interactive ? Self.interactiveBuffer : originalBuffer
                // Optional tuning. A system limit must not interrupt the stream.
                if setsockopt(fd,SOL_SOCKET,SO_SNDBUF,&size,length) == 0 { boosted = interactive }
            }
            if valid {
                if pixels != nil || packet["data"] != nil { sequence = packet["sequence"] as? UInt64 }
                guard Self.write(packet,pixels:pixels,to:fd) else { return }
                // Count actual complete native images across live subscriptions, excluding heartbeats.
                if mode == "live", pixels != nil {
                    lock.withLock {
                        liveImages &+= 1
                        lastSentAt = ProcessInfo.processInfo.systemUptime
                    }
                }
            }
            // Pace image reads, including the time spent copying and writing. A
            // status-only tick must not delay the next genuine frame by another slot.
            var timeoutMs: Int32 = 0
            if interactive, valid, let source, let sequence, packet["state"] as? String == "ready" {
                let window = Self.nextInteractiveSample(after:sampledAt, sentImage:pixels != nil, scheduled:scheduled)
                scheduled = pixels == nil ? nil : window.lowerBound
                source.waitForPreviewFrame(after:sequence, within:window, clock:clock)
            } else {
                scheduled = nil
                let remaining = 1 / Double(rates.lowerBound) - (ProcessInfo.processInfo.systemUptime - start)
                timeoutMs = Int32(max(0, remaining * 1000).rounded(.up))
            }
            // Readability after the subscription means EOF or an unexpected second request, both end the lease.
            let rc = poll(&peer, 1, timeoutMs)
            if rc > 0 || (rc < 0 && errno != EINTR) { return }
        }
    }
}
