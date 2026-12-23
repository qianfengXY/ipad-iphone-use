import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers
import VideoToolbox

// A capture ID can be correct while the first frames belong to the other
// attached device. Calibrated dimensions can veto a conflicting frame, never
// select a source or replace the USB and capture ID checks.
struct WiredFrameCheck {
    struct Size: Hashable {
        let short, long: Int
        init(_ width: Int, _ height: Int) {
            short = min(width,height)
            long = max(width,height)
        }
    }

    private let conflicts: Set<Size>

    init(own: Set<Size> = [], others: Set<Size> = []) {
        conflicts = own.isEmpty ? [] : others.subtracting(own)
    }

    static func forSession(target: String, attached: [WiredDevice]) throws -> Self {
        guard attached.count > 1 else { return Self() }
        let plugged = Set(attached.map { wiredUSBIdentity($0.serial) })
        let profiles = DeviceProfiles()
        var own = Set<Size>(), others = Set<Size>()
        for device in try DeviceRegistry().list() where plugged.contains(device.usbID) {
            let profile = try profiles.read(id:device.id, family:device.family)
            let sizes = profile.orientations.values.map { Size($0.width,$0.height) }
            if device.usbID == target { own.formUnion(sizes) }
            else { others.formUnion(sizes) }
        }
        return Self(own:own,others:others)
    }

    func conflicts(width: Int, height: Int) -> Bool {
        conflicts.contains(Size(width,height))
    }
}

// A USB stall may end with several callbacks inside one preview tick. Retain
// one predecessor for at most two 90 Hz ticks. Independent readers identify it by
// sequence, so a slow reader cannot build a queue or consume another's frame.
struct PreviewBurst {
    static let displayBudget = 2 * PreviewClock.period
    struct Frame {
        let pixels: CVPixelBuffer
        let sequence: UInt64
        let capturedAt: TimeInterval
    }
    private var preceding: Frame?
    private var watchingUntil = -Double.infinity

    mutating func watch(through deadline: TimeInterval) {
        watchingUntil = max(watchingUntil, deadline)
    }

    mutating func replacing(_ old: CVPixelBuffer?, sequence: UInt64, capturedAt: TimeInterval,
                            with pixels: CVPixelBuffer, at now: TimeInterval) {
        guard now <= watchingUntil, let old,
              (0...Self.displayBudget).contains(now - capturedAt),
              CVPixelBufferGetWidth(old) == CVPixelBufferGetWidth(pixels),
              CVPixelBufferGetHeight(old) == CVPixelBufferGetHeight(pixels),
              CVPixelBufferGetPixelFormatType(old) == CVPixelBufferGetPixelFormatType(pixels) else {
            preceding = nil
            return
        }
        preceding = Frame(pixels:old, sequence:sequence, capturedAt:capturedAt)
    }

    func next(after sent: UInt64, now: TimeInterval, displayRate: Bool = false) -> Frame? {
        // Passive viewing can recover a fourth closely spaced callback.
        // The direct-control subscriber always keeps the shorter latency limit.
        let budget = displayRate ? Self.displayBudget : PreviewClock.period
        guard let preceding, preceding.sequence == sent &+ 1,
              (0...budget).contains(now - preceding.capturedAt) else { return nil }
        return preceding
    }
}

// Device sound is read only while a recording asks for it.
private final class WiredAudioTap: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let sink: (CMSampleBuffer) -> Void
    init(_ sink: @escaping (CMSampleBuffer) -> Void) { self.sink = sink }
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) { sink(sample) }
}

final class LiveScreen: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, RecordingSource {
    private static let opening = NSLock()
    private let control = DispatchQueue(label: "local.ipaduse.capture.session")
    private let frames = DispatchQueue(label:"local.ipaduse.capture.frames", qos:.userInitiated)
    private let lock = NSCondition()
    private let logger = Logger(subsystem: "io.github.qianfengxy.ipad-iphone-use.capture", category: "守护进程")
    private var stopping = false
    private var nextAttempt = 0.0
    private var lockHint = false
    private var checkingLock = false
    private var lastLockCheck = -Double.infinity
    private var timer: DispatchSourceTimer?
    // Only the control queue owns the demand count, poll timer and idle deadline.
    private var demands = 0
    private var lastDemandEnd: TimeInterval?
    private var idleClose: DispatchWorkItem?
    // Published together with the frame under the condition lock.
    private var captureCycle = 0
    private var requestedAt = 0.0
    private var firstFrameMs: Int?
    private var lastIdleCloseUptime: TimeInterval?
    private var sessionRunning = false
    private var audioFacts: Object = [:]
    private var audioSink: ((CMSampleBuffer) -> Void)?
    private var audioTap: WiredAudioTap?
    private let sound = DispatchQueue(label:"local.ipaduse.capture.sound")
    private var previousIPadSource: (usb: String, screen: String)?
    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var selectedScreenTag: String?
    private var wiredID: String?
    private var wiredRegistryID: UInt64 = 0
    private var wiredModel: String?
    private var wiredName: String?
    private var presentUSBID: String?
    private var startedAt = 0.0
    private var currentOutput: AVCaptureVideoDataOutput?
    private var frameCheck = WiredFrameCheck()
    private var latest: CVPixelBuffer?
    private var burst = PreviewBurst()
    private var burstSelections: UInt64 = 0
    private var frameTime = 0.0
    private var fingerprint: FrameFingerprint?
    private var stableSince = 0.0
    private var frameSequence: UInt64 = 0
    private var droppedFrames: UInt64 = 0
    private var mediaTime: Double?
    private var state = "starting"
    private var detail = "等待有线 iPad 画面。"
    private var observers: [NSObjectProtocol] = []

    private let pinnedUSB: String?
    private var onDemand: Bool { family == "ipad" || pinnedUSB != nil }
    private let family: String
    private var label: String { family == "iphone" ? "iPhone" : "iPad" }

    init(family: String = "ipad", pinnedUSB: String? = nil) {
        self.pinnedUSB = pinnedUSB
        self.family = family
        super.init()
        if onDemand {
            state = "idle"
            detail = "有线\(label)取帧已关闭，截图或操作时开启。"
        } else {
            detail = "等待有线\(label)画面。"
        }
    }

    private func startMonitoring(requested: TimeInterval) {
        guard !stopping, timer == nil else { return }
        nextAttempt = 0
        lastLockCheck = -Double.infinity
        lock.withLock {
            state = "starting"
            detail = "等待有线\(label)首帧。"
            requestedAt = requested
            firstFrameMs = nil
            captureCycle += 1
        }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in self?.control.async { self?.refresh() } }
        }
        let poll = DispatchSource.makeTimerSource(queue: control)
        poll.schedule(deadline: .now(), repeating: 2)
        poll.setEventHandler { [weak self] in self?.refresh() }
        timer = poll
        poll.resume()
    }

    func start() {
        let now = ProcessInfo.processInfo.systemUptime
        control.sync {
            startMonitoring(requested: now)
            if onDemand && demands == 0 {
                lastDemandEnd = now
                scheduleIdleClose()
            }
        }
    }

    func setAudioSink(_ sink: ((CMSampleBuffer) -> Void)?) {
        control.sync {
            audioSink = sink
            guard let session else { return }
            if sink == nil {
                // Stop listening without changing the running session. Reconfiguring it
                // as a recording ends left the next session waiting for its first frame.
                for case let output as AVCaptureAudioDataOutput in session.outputs {
                    output.setSampleBufferDelegate(nil,queue:nil)
                }
                audioTap = nil
            } else { attachAudio(to:session) }
        }
    }

    // Runs on the control queue. The device sends its sound whenever the screen is
    // open, so this only decides whether this Mac reads it.
    private func attachAudio(to session: AVCaptureSession) {
        guard let audioSink, AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else { return }
        let tap = WiredAudioTap(audioSink)
        // An output left by an earlier recording in this session is used again.
        if let output = session.outputs.first(where: { $0 is AVCaptureAudioDataOutput }) as? AVCaptureAudioDataOutput {
            output.setSampleBufferDelegate(tap,queue:sound)
            audioTap = tap
            return
        }
        session.beginConfiguration()
        for port in session.inputs.flatMap({ $0.ports }) where port.mediaType == .audio { port.isEnabled = true }
        let output = AVCaptureAudioDataOutput()
        if session.canAddOutput(output) {
            output.setSampleBufferDelegate(tap,queue:sound)
            session.addOutput(output)
            audioTap = tap
        }
        session.commitConfiguration()
    }

    func beginDemand() {
        guard onDemand else { return }
        let requested = ProcessInfo.processInfo.systemUptime
        control.sync {
            demands += 1
            lastDemandEnd = nil
            idleClose?.cancel()
            idleClose = nil
            startMonitoring(requested: requested)
        }
    }

    func endDemand() {
        guard onDemand else { return }
        control.sync {
            demands -= 1
            if demands == 0 {
                lastDemandEnd = ProcessInfo.processInfo.systemUptime
                scheduleIdleClose()
            }
        }
    }

    func withDemand<T>(_ operation: () throws -> T) throws -> T {
        guard onDemand else { return try operation() }
        try checkWiredTarget()
        beginDemand()
        defer { endDemand() }
        try waitForFirstFrame(seconds: 28)
        return try operation()
    }

    func updateIdleInterval() {
        control.sync { scheduleIdleClose() }
    }

    private func scheduleIdleClose() {
        idleClose?.cancel()
        idleClose = nil
        guard demands == 0, let end = lastDemandEnd, timer != nil, !stopping else { return }
        let deadline = end + Double(RuntimeSettings.shared.current["ipadCaptureIdleSeconds"]!)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.lastDemandEnd == end, self.demands == 0, self.timer != nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= end + Double(RuntimeSettings.shared.current["ipadCaptureIdleSeconds"]!) else {
                self.scheduleIdleClose()
                return
            }
            self.timer?.cancel()
            self.timer = nil
            self.lastDemandEnd = nil
            self.idleClose = nil
            self.clear("closing", "正在停止视频并释放输入和输出。")
            self.lock.withLock {
                self.lastIdleCloseUptime = ProcessInfo.processInfo.systemUptime
                self.state = "idle"
                self.detail = "有线\(self.label)取帧已关闭，截图或操作时开启。"
                self.lock.broadcast()
            }
            self.logger.info("空闲取帧会话已释放。")
        }
        idleClose = work
        control.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    func stop() {
        control.sync {
            stopping = true
            idleClose?.cancel()
            idleClose = nil
            timer?.cancel()
            timer = nil
            clear("stopping", "正在释放有线采集会话。")
        }
    }

    private func clear(_ code: String, _ message: String) {
        lock.lock()
        currentOutput = nil
        mediaTime = nil
        lockHint = false
        latest = nil
        burst = PreviewBurst()
        fingerprint = nil
        stableSince = 0
        wiredID = nil
        selectedScreenTag = nil
        state = code
        detail = message
        lock.broadcast()
        lock.unlock()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let session {
            session.stopRunning()
            let running = session.isRunning
            for case let output as AVCaptureVideoDataOutput in session.outputs {
                output.setSampleBufferDelegate(nil, queue: nil)
            }
            for case let output as AVCaptureAudioDataOutput in session.outputs {
                output.setSampleBufferDelegate(nil, queue: nil)
            }
            audioTap = nil
            lock.withLock { sessionRunning = running; audioFacts = [:] }
        }
        session = nil
        device = nil
    }

    private func lockedScreen(_ pixels: CVPixelBuffer) -> Bool? {
        var image: CGImage?
        let rc = VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        return rc == noErr ? image.flatMap { try? ScreenLockHint.detected(in: $0) } : nil
    }

    private func sampleLockHint(now: TimeInterval) {
        guard !checkingLock, now-lastLockCheck >= (lock.withLock { lockHint } ? 2 : 8) else { return }
        let snapshot = lock.withLock { (latest, currentOutput, frameTime) }
        guard let pixels=snapshot.0, let output=snapshot.1, now-snapshot.2 < 2 else { return }
        checkingLock = true
        lastLockCheck = now
        DispatchQueue.global(qos:.utility).async {
            let detected = self.lockedScreen(pixels)
            self.control.async {
                self.checkingLock = false
                self.lock.withLock {
                    if self.currentOutput === output, let detected { self.lockHint = detected }
                }
            }
        }
    }

    private func refresh() {
        guard !stopping, timer != nil, ProcessInfo.processInfo.systemUptime >= nextAttempt else { return }
        let access = AVCaptureDevice.authorizationStatus(for: .video)
        guard access == .authorized else {
            clear("camera_permission", "摄像头权限\(cameraStatus(access))。")
            return
        }
        let began = ProcessInfo.processInfo.systemUptime
        do {
            let devices = try WiredDevice.connected()
            let target: WiredDevice
            do { target = try selectedUSBDevice(in:devices,family:family,expected:pinnedUSB) }
            catch {
                lock.withLock { presentUSBID = nil }
                clear("usb_unavailable",error.localizedDescription)
                return
            }
            lock.withLock { presentUSBID = target.serial }
            let now = ProcessInfo.processInfo.systemUptime
            if let session, device?.isConnected == true, device?.isSuspended == false,
               session.isRunning, wiredID == target.serial, wiredRegistryID == target.registryID {
                let receiving = lock.withLock { latest != nil && now - frameTime <= 20 }
                if receiving { sampleLockHint(now:now); return }
                if now - startedAt < 20 { return }
            }
            clear("starting", "正在连接有线\(label)。如画面未就绪，请确认\(label)已解锁。")
            let selected: AVCaptureDevice
            if family == "iphone" || pinnedUSB != nil {
                selected = try findWiredScreen(family: family, expectedUSB: pinnedUSB) { event, fields in
                    if let reason = fields["依据"] as? String, let tag = fields["采集标识摘要"] as? String {
                        self.logger.info("\(event, privacy: .public)：\(tag, privacy: .public)，\(reason, privacy: .public)。")
                    }
                }
            } else if let previousIPadSource, previousIPadSource.usb == wiredUSBIdentity(target.serial) {
                selected = try findWiredScreen(family: family, expectedUSB: previousIPadSource.usb,
                    verifiedSources: [previousIPadSource.usb: previousIPadSource.screen]) { _, _ in }
            } else {
                selected = try findWiredIPad { self.logger.debug("\($0, privacy: .private)") }
            }
            guard !selected.isSuspended else {
                throw CaptureFailure("有线\(label)屏幕采集已挂起，请确认设备已解锁。")
            }
            // Serialize the actual session opens through the first frame. USB
            // discovery, running sessions and their delegate queues stay independent.
            let check = try WiredFrameCheck.forSession(target:wiredUSBIdentity(target.serial), attached:devices)
            Self.opening.lock()
            defer { Self.opening.unlock() }
            let newSession = AVCaptureSession()
            let output = AVCaptureVideoDataOutput()
            try configureWiredCapture(newSession, device: selected, output: output, delegate: self, queue: frames)
            let audio = family == "ipad" ? disableWiredAudioReception(newSession) : [:]
            if audioSink != nil { attachAudio(to:newSession) }
            if family == "ipad" {
                previousIPadSource = (wiredUSBIdentity(target.serial), wiredScreenIdentity(selected.uniqueID))
            }
            session = newSession
            device = selected
            startedAt = ProcessInfo.processInfo.systemUptime
            lock.withLock {
                wiredID = target.serial
                wiredRegistryID = target.registryID
                wiredName = selected.localizedName
                wiredModel = selected.modelID == "iOS Device" ? nil : selected.modelID
                selectedScreenTag = wiredSourceTag(normalizedID(selected.uniqueID))
                frameCheck = check
                currentOutput = output
                audioFacts = audio
            }
            for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: newSession, queue: nil) {
                    [weak self, weak newSession] _ in
                    self?.control.async { [weak self, weak newSession] in
                        guard let self, let newSession, self.session === newSession else { return }
                        self.clear("capture_interrupted", "有线采集被中断，等待设备恢复。")
                    }
                })
            }
            newSession.startRunning()
            let running = newSession.isRunning
            lock.lock()
            sessionRunning = running
            if devices.count > 1 && running {
                let deadline = Date().addingTimeInterval(2)
                while currentOutput === output && latest == nil && lock.wait(until:deadline) {}
            }
            lock.unlock()
        } catch {
            // Framework error descriptions can contain hardware identifiers. Publish only our
            // own diagnostic copy or the framework's error domain and integer code.
            let failure = error as NSError
            var message = (error as? CaptureFailure)?.message ??
                "有线采集失败（\(failure.domain) \(failure.code)），请核对 USB 连接、授权和设备状态。"
            logger.error("有线采集重试。\(message, privacy: .public)")
            // Identity and cable errors come back at once. Only a full search says anything about the service.
            if error is CaptureFailure, ProcessInfo.processInfo.systemUptime - began >= 14, DiscoveryRecovery.shared.recover() { message = DiscoveryRecovery.message }
            clear("capture_unavailable", message)
            nextAttempt = ProcessInfo.processInfo.systemUptime + 4
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sample), let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let pts = sample.presentationTimeStamp.seconds
        let (active, first, check) = lock.withLock { (currentOutput === output, latest == nil, frameCheck) }
        guard active else { return }
        if check.conflicts(width:CVPixelBufferGetWidth(pixels), height:CVPixelBufferGetHeight(pixels)) {
            let reason = "有线\(label)收到另一台已登记设备的画面尺寸，已停止使用该画面，正在重新连接。"
            lock.withLock {
                guard currentOutput === output else { return }
                currentOutput = nil
                latest = nil
                burst = PreviewBurst()
                fingerprint = nil
                state = "capture_unavailable"
                detail = reason
                lock.broadcast()
            }
            control.async { [weak self] in
                guard let self, self.session?.outputs.contains(where:{ $0 === output }) == true else { return }
                self.logger.error("\(reason, privacy: .public)")
                self.clear("capture_unavailable",reason)
                self.nextAttempt = ProcessInfo.processInfo.systemUptime + 4
            }
            return
        }
        let initialLockHint = onDemand && first ? lockedScreen(pixels) : nil
        let signature = FrameFingerprint(pixels)
        let config = RuntimeSettings.shared.current
        lock.withLock {
            guard currentOutput === output else { return }
            if let signature {
                if fingerprint?.matches(signature, delta:config["lumaDelta"]!, permille:config["changedPermille"]!) != true {
                    fingerprint = signature
                    stableSince = now
                }
            } else {
                fingerprint = nil
                stableSince = now
            }
            if firstFrameMs == nil {
                firstFrameMs = Int(((now - requestedAt) * 1000).rounded())
            }
            if let initialLockHint { lockHint = initialLockHint }
            burst.replacing(latest, sequence:frameSequence, capturedAt:frameTime, with:pixels, at:now)
            latest = pixels
            frameSequence &+= 1
            frameTime = now
            mediaTime = pts.isFinite ? pts : nil
            state = "ready"
            detail = "已收到有线\(label)视频帧。"
            lock.broadcast()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        lock.withLock {
            guard currentOutput === output else { return }
            // Release the extra buffer immediately if the producer is under pressure.
            burst = PreviewBurst()
            droppedFrames &+= 1
        }
    }

    // Sampling these counters never starts a session or requests an extra frame.
    // A drop here means AVFoundation notified this output, not a gap on the wire.
    var previewTiming: Object? {
        lock.withLock {
            guard sessionRunning, let latest, let presentUSBID, presentUSBID == wiredID else { return nil }
            var timing: Object = ["sequence":frameSequence, "capturedAt":frameTime, "dropped":droppedFrames,
                                  "pixelFormat":CVPixelBufferGetPixelFormatType(latest)]
            timing["mediaTime"] = mediaTime
            timing["burstSelections"] = burstSelections
            return timing
        }
    }

    var currentFingerprint: FrameFingerprint? {
        lock.withLock { ProcessInfo.processInfo.systemUptime - frameTime < 2 ? fingerprint : nil }
    }

    func waitUntilStable(minMs: Int, maxMs: Int) -> Object {
        let start = ProcessInfo.processInfo.systemUptime
        let gap = Double(RuntimeSettings.shared.current["frameGapMs"]!) / 1000
        let minimum = start + Double(minMs) / 1000
        let deadline = start + Double(maxMs) / 1000
        lock.lock()
        defer { lock.unlock() }
        let initialSequence = frameSequence
        var firstFreshTime: Double?
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if frameSequence != initialSequence && firstFreshTime == nil { firstFreshTime = frameTime }
            let still = firstFreshTime.map { fingerprint != nil && frameTime - max($0, stableSince) >= gap } ?? false
            let stable = still && now >= minimum && state == "ready"
            if stable || now >= deadline || (state != "starting" && state != "ready") {
                return ["settledMs": Int(((now - start) * 1000).rounded()), "stable": stable]
            }
            let wake = now < minimum ? min(minimum, deadline) : deadline
            _ = lock.wait(until: Date(timeIntervalSinceNow: max(0, wake-now)))
        }
    }

    private func current(stamped: Bool = false, previewAfter: UInt64? = nil, displayRate: Bool = false) -> (CVPixelBuffer?, Object) {
        return lock.withLock {
            var info: Object = ["state": state, "message": detail]
            if onDemand {
                info["captureCycle"] = captureCycle
                info["sessionRunning"] = sessionRunning
                info["firstFrameMs"] = firstFrameMs
                info["lastIdleCloseUptime"] = lastIdleCloseUptime
                if !audioFacts.isEmpty { info["audio"] = audioFacts }
            }
            if stamped { info["sessionRunning"] = sessionRunning }
            if let latest {
                guard let presentUSBID, wiredID == presentUSBID else {
                    return (nil, ["state": "starting", "message": "USB 设备已更换，等待新画面。"])
                }
                let now = ProcessInfo.processInfo.systemUptime
                guard now - frameTime <= 20 else {
                    return (nil, ["state": "no_recent_frame", "message": "20 秒内没有新视频帧，请确认\(label)已解锁。"])
                }
                let w = CVPixelBufferGetWidth(latest), h = CVPixelBufferGetHeight(latest)
                if lockHint { info["state"] = "locked"; info["message"] = "\(label)已锁定，需要用户解锁。" }
                info["width"] = w
                info["height"] = h
                // A burst can arrive while the reader is still copying or
                // writing this image, before it starts waiting for the next.
                if previewAfter != nil && sessionRunning && !lockHint && state == "ready" {
                    burst.watch(through:now + 1 / Double(PreviewClock.rates.lowerBound))
                }
                if let previewAfter, !lockHint, state == "ready", sessionRunning,
                   let frame = burst.next(after:previewAfter, now:now, displayRate:displayRate) {
                    burstSelections &+= 1
                    info["sequence"] = frame.sequence
                    info["capturedAt"] = frame.capturedAt
                    return (frame.pixels, info)
                }
                if stamped {
                    info["sequence"] = frameSequence
                    info["capturedAt"] = frameTime
                }
                info["orientation"] = w >= h ? "landscape" : "portrait"
                info["sourceTag"] = selectedScreenTag
                info["frameAgeMs"] = Int((ProcessInfo.processInfo.systemUptime - frameTime) * 1000)
            }
            return (latest, info)
        }
    }

    func calibrationUSB() -> (hash: String, registryID: UInt64, model: String?, name: String?)? {
        lock.withLock {
            guard let wiredID, let presentUSBID, wiredID == presentUSBID else { return nil }
            return (wiredUSBIdentity(wiredID), wiredRegistryID, wiredModel, wiredName)
        }
    }

    func status() -> Object {
        var info = current().1
        guard info["state"] as? String == "idle" else { return info }
        // Inspect permissions and the physical USB tree without opting into screen capture.
        let access = AVCaptureDevice.authorizationStatus(for: .video)
        if access == .denied || access == .restricted {
            info["state"] = "camera_permission"
            info["message"] = "摄像头权限\(cameraStatus(access))。"
        } else if (try? selectedUSBDevice(in:WiredDevice.connected(),family:family,expected:pinnedUSB)) == nil {
            info["state"] = "usb_unavailable"
            info["message"] = "USB 上没有与登记身份匹配的\(label)，取帧保持关闭。"
        }
        return info
    }

    func checkWiredTarget() throws {
        guard let pinnedUSB else { return }
        let target = try selectedUSBDevice(in:WiredDevice.connected(),family:family,expected:pinnedUSB)
        let actual = lock.withLock { wiredID == nil ? nil : wiredRegistryID }
        if let actual, actual != target.registryID {
            throw ServiceError("usb_attachment_changed","USB 连接已更换，正在等待新采集会话，已停止使用旧帧。")
        }
    }

    func waitForFirstFrame(seconds: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(seconds)
        lock.lock()
        defer { lock.unlock() }
        while latest == nil && state == "starting" && lock.wait(until: deadline) {}
        guard latest != nil, state == "ready" else {
            let code = onDemand && state != "starting" ? state : "capture_unavailable"
            throw ServiceError(code, "等待\(label)首帧失败。\(detail)")
        }
    }

    func scrollFrame() throws -> (image: CGImage, sequence: UInt64, capturedAt: Double, source: String) {
        let (buffer, info) = current(stamped: true)
        guard info["state"] as? String == "ready", let buffer,
              let source = info["sourceTag"] as? String, let sequence = info["sequence"] as? UInt64,
              let capturedAt = info["capturedAt"] as? Double else {
            throw ServiceError(info["state"] as? String ?? "capture_unavailable",
                               info["message"] as? String ?? "需要可识别的有线画面才能测量滚动。")
        }
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image else {
            throw ServiceError("image_error", "滚动测量帧解码失败。")
        }
        return (image, sequence, capturedAt, source)
    }

    func read(format: String, scale: Double, ocr: Bool, includeImage: Bool, region: PixelRegion? = nil,
              fast: Bool = false, compact: Bool = false) throws -> Object {
        var (pixels, info) = current()
        if pixels == nil, info["state"] as? String == "starting" {
            let end = Date().addingTimeInterval(28)
            lock.lock()
            while state == "starting" && latest == nil && lock.wait(until: end) {}
            lock.unlock()
            (pixels, info) = current()
        }
        guard let pixels else {
            throw ServiceError(info["state"] as? String ?? "capture_unavailable",
                               info["message"] as? String ?? "当前没有可用视频帧。")
        }
        var source: CGImage?
        let rc = VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &source)
        guard rc == noErr, let source else { throw ServiceError("image_error", "视频帧解码失败，代码 \(rc)。") }
        var result = info
        let image = try region?.crop(source) ?? source
        if let region { result["region"] = region.coordinates }
        if ocr {
            let boxes = try recognizeScreen(image, fast: fast, origin: region?.rect.origin ?? .zero)
            if compact {
                result["ocr"] = boxes.map { box -> Object in
                    let x = box["x"] as! Int, y = box["y"] as! Int
                    return ["text": box["text"] as! String, "x": x + (box["width"] as! Int)/2,
                            "y": y + (box["height"] as! Int)/2]
                }
            } else { result["ocr"] = boxes }
        }
        guard includeImage else { return result }
        result.merge(try encoded(image, format: format, scale: region == nil ? scale : 1)) { _, new in new }
        return result
    }

    func recordingFrame() throws -> (CVPixelBuffer, UInt64) {
        let (pixels,info) = current(stamped:true)
        guard let pixels, info["state"] as? String == "ready",
              info["sessionRunning"] as? Bool == true, let sequence = info["sequence"] as? UInt64 else {
            throw ServiceError("recording_source","屏幕已锁定或设备画面不可用。")
        }
        return (pixels,sequence)
    }

    // Only the preview sender waits. Capture already broadcasts on every new
    // sequence. Recheck under the same lock so an early arrival isn't missed.
    func waitForPreviewFrame(after sequence: UInt64, within window: ClosedRange<TimeInterval>, clock: PreviewClock) {
        lock.lock()
        burst.watch(through:window.upperBound)
        while state == "ready", sessionRunning, frameSequence == sequence {
            let remaining = window.upperBound - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            _ = lock.wait(until:Date(timeIntervalSinceNow:remaining))
        }
        let fresh = state == "ready" && sessionRunning && frameSequence != sequence
        lock.unlock()
        // Keep the capture callback free to publish during the rate limit.
        if fresh { clock.wait(until:window.lowerBound) }
    }

    // This read never starts acquisition, enumerates USB, waits for a frame or touches the idle deadline.
    func previewSample(after sequence: UInt64?, native: Bool, interactive: Bool, displayRate: Bool, storage: inout Data) throws -> (Object, PreviewPixels?) {
        let (pixels, info) = current(stamped:true, previewAfter:interactive && native ? sequence : nil, displayRate:displayRate)
        var sample = info.filter { ["state","message","sessionRunning","sequence","capturedAt","width","height"].contains($0.key) }
        guard let pixels, info["sessionRunning"] as? Bool == true,
              let current = info["sequence"] as? UInt64, current != sequence else { return (sample,nil) }
        if native, let frame = PreviewPixels(bgra:pixels,storage:&storage) {
            return (sample,frame)
        }
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr, let image else {
            throw ServiceError("image_error", "无法读取当前预览帧。")
        }
        if native {
            guard let frame = PreviewPixels(copying:image) else {
                throw ServiceError("image_error", "无法读取原分辨率预览帧。")
            }
            return (sample,frame)
        }
        // Existing JSON-only subscribers expect the compact JPEG inside the line.
        let scale = min(1, 960 / Double(max(image.width, image.height)))
        sample.merge(try encoded(image, format:"jpeg", scale:scale, jpegQuality:0.7)) { _, new in new }
        return (sample,nil)
    }

    private func encoded(_ source: CGImage, format: String, scale: Double, jpegQuality: Double = 0.95) throws -> Object {
        var image = source
        if scale != 1 {
            let w = max(1, Int((Double(source.width) * scale).rounded()))
            let h = max(1, Int((Double(source.height) * scale).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw ServiceError("image_error", "无法分配缩放图像。")
            }
            ctx.interpolationQuality = .high
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let resized = ctx.makeImage() else { throw ServiceError("image_error", "图像缩放失败。") }
            image = resized
        }
        let data = NSMutableData()
        let isPNG = format == "png"
        let type = isPNG ? UTType.png : UTType.jpeg
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ServiceError("image_error", "无法创建图像编码器。")
        }
        let options = isPNG ? nil : [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        guard CGImageDestinationFinalize(dest) else { throw ServiceError("image_error", "图像编码失败。") }
        return ["imageWidth": image.width, "imageHeight": image.height, "mimeType": isPNG ? "image/png" : "image/jpeg",
                "data": (data as Data).base64EncodedString()]
    }
}
