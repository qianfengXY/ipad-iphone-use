import AppKit
import CoreImage
import Metal
import QuartzCore

// Scale only for the window. Keep the device's RGB space through the filter and
// tag the drawable with it so ColorSync can match whichever screen it is on.
@MainActor final class PreviewRenderer {
    let layer = CAMetalLayer()
    private let queue: MTLCommandQueue
    private let context: CIContext
    private var texture: MTLTexture?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        queue = commands
        context = CIContext(mtlCommandQueue:commands, options:[.cacheIntermediates:false, .workingColorSpace:NSNull()])
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.isOpaque = true
    }

    // The wire has no row padding. Use a GPU blit so odd-width frames don't
    // require a CPU repack to the device's linear texture alignment.
    func upload(_ storage: PreviewStorage, width: Int, height: Int, command: MTLCommandBuffer) -> CIImage? {
        let source = storage.buffer
        guard source.device === queue.device, PreviewPixels.byteCount(width:width,height:height) == source.length else { return nil }
        if texture?.width != width || texture?.height != height {
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
            spec.storageMode = .private
            spec.usage = .shaderRead
            texture = queue.device.makeTexture(descriptor:spec)
        }
        guard let texture, let input = CIImage(mtlTexture:texture,options:[.colorSpace:NSNull()]),
              let copy = command.makeBlitCommandEncoder() else { return nil }
        copy.copy(from:source,sourceOffset:0,sourceBytesPerRow:width*4,sourceBytesPerImage:source.length,
                  sourceSize:MTLSize(width:width,height:height,depth:1),to:texture,
                  destinationSlice:0,destinationLevel:0,destinationOrigin:MTLOrigin())
        copy.endEncoding()
        command.addCompletedHandler { _ in withExtendedLifetime(storage) {} }
        // Match the top-left, opaque BGRX interpretation used by CGImage.
        return input.settingAlphaOne(in:input.extent).oriented(.downMirrored)
    }

    func show(_ image: CGImage, storage: PreviewStorage?, rect: CGRect, scale: CGFloat) -> Bool {
        guard let profile = image.colorSpace, profile.model == .rgb, let command = queue.makeCommandBuffer() else { return false }
        let size = CGSize(width:(rect.width * scale).rounded(), height:(rect.height * scale).rounded())
        guard size.width > 0, size.height > 0, size.width <= 16384, size.height <= 16384 else { return false }
        if layer.frame != rect { layer.frame = rect }
        if layer.drawableSize != size { layer.drawableSize = size }
        if layer.colorspace != profile { layer.colorspace = profile }
        guard let drawable = layer.nextDrawable() else { return false }
        let input = storage.flatMap { upload($0,width:image.width,height:image.height,command:command) }
            ?? CIImage(cgImage:image,options:[.colorSpace:NSNull()])
        let transform = CGAffineTransform(scaleX:size.width / CGFloat(image.width), y:size.height / CGFloat(image.height))
        let output = input.clampedToExtent().transformed(by:transform,highQualityDownsample:true)
        context.render(output,to:drawable.texture,commandBuffer:command,bounds:CGRect(origin:.zero,size:size),colorSpace:profile)
        command.present(drawable)
        command.commit()
        return true
    }
}

// Coordinates are AppKit points (positive Y upwards), independent of USB pixel density.
// Commit on release only. Until the direction is clear no down goes to the device.
private struct EdgeGesture {
    enum Path { case undecided, ordinary, back, up, across, pullDown, swipeLeft }
    let down: NSEvent
    let rect: CGRect
    let start: CGPoint
    let left: Bool
    let bottom: Bool
    let fromMargin: Bool
    private var entry: CGPoint?
    private(set) var swipeReady = false
    var path = Path.undecided
    var lastMotion: TimeInterval
    var anchor: CGPoint
    var action: DirectControl.Navigation?
    var notificationIndicator = false
    static let pause: TimeInterval = 0.32

    init?(_ event: NSEvent, at point: CGPoint, in image: CGRect) {
        guard image.width > 0, image.height > 0 else { return nil }
        let band = min(20, max(12, min(image.width, image.height) * 0.05))
        fromMargin = !image.contains(point)
        left = point.x <= image.minX + band && (image.minY...image.maxY).contains(point.y)
        bottom = point.y <= image.minY + band && (image.minX...image.maxX).contains(point.x)
        guard fromMargin || left || bottom else { return nil }
        down = event
        rect = image
        start = point
        anchor = point
        lastMotion = event.timestamp
    }

    // Only count movement inside the device. At a corner, use the edge the
    // cursor crossed to enter the picture, even if it started far away.
    private mutating func enter(at point: CGPoint) {
        let dx = point.x - start.x, dy = point.y - start.y
        let tx = start.x < rect.minX ? (rect.minX - start.x) / dx :
                 start.x >= rect.maxX ? (rect.maxX - start.x) / dx : -1
        let ty = start.y < rect.minY ? (rect.minY - start.y) / dy :
                 start.y >= rect.maxY ? (rect.maxY - start.y) / dy : -1
        let t = max(tx,ty)
        entry = CGPoint(x:start.x + t*dx, y:start.y + t*dy)
        path = tx > ty ? (dx > 0 ? .back : .swipeLeft) : (dy > 0 ? .up : .pullDown)
    }

    mutating func move(to point: CGPoint, at time: TimeInterval) {
        swipeReady = false
        if fromMargin {
            guard rect.contains(point) else { action = nil; return }
            if entry == nil { enter(at:point) }
        }
        let origin = entry ?? start
        let dx = point.x - origin.x, dy = point.y - origin.y
        if path == .undecided {
            guard hypot(dx,dy) > 7 else { return }
            if bottom && dy > abs(dx) * 1.15 { path = .up }
            else if abs(dx) > abs(dy) * 1.15 {
                if left && dx > 0 { path = .back }
                else { path = bottom ? .across : .ordinary }
            } else if !bottom || dy < 0 || hypot(dx,dy) > 22 { path = .ordinary }
        }
        let horizontal = fromMargin ? min(28,rect.width * 0.08) : min(64, max(30, rect.width * 0.12))
        let vertical = fromMargin ? min(32,rect.height * 0.08) : min(60, max(28, rect.height * 0.11))
        switch path {
        case .back where dx >= horizontal && dx > abs(dy):
            action = .back
        case .swipeLeft where -dx >= horizontal && -dx > abs(dy):
            swipeReady = true
        case .pullDown where -dy >= vertical && -dy > abs(dx):
            swipeReady = true
        case .across where abs(dx) >= horizontal && abs(dx) > abs(dy):
            action = dx > 0 ? .previousApp : .nextApp
        case .up where dy >= vertical && dy > abs(dx):
            if action == nil || hypot(point.x - anchor.x, point.y - anchor.y) > 7 {
                anchor = point
                lastMotion = time
            }
            action = time - lastMotion >= Self.pause ? .switcher : .home
        default: action = nil
        }
    }

    func swipe(to point: CGPoint, width: Int, height: Int) -> DirectControl.Event? {
        guard swipeReady, let entry, width > 1, height > 1 else { return nil }
        if path == .pullDown {
            // Avoid the camera cutout. The right corner is a separate system gesture.
            let right = (entry.x - rect.minX) / rect.width >= 0.75
            let x = width * (right ? 88 : 26) / 100
            return .swipe(x:x,y:0,toX:x,toY:height * 65 / 100,duration:220)
        }
        guard path == .swipeLeft else { return nil }
        let y = min(height-1,max(0,Int((rect.maxY-entry.y) / rect.height * CGFloat(height))))
        let x = min(width-1,max(0,Int((point.x-rect.minX) / rect.width * CGFloat(width))))
        return .swipe(x:width-1,y:y,toX:x,toY:y,duration:300)
    }
}

final class PreviewCanvas: NSView {
    private(set) var image: CGImage?
    // Retain the tagged original for resize, hit testing and the AppKit fallback.
    // AppKit also draws the margins, placeholder and annotated frames.
    private var renderer: PreviewRenderer?
    private var storage: PreviewStorage?
    private var nativeImage = false
    private var phoneImage = false
    private var sourceSize = CGSize.zero
    private(set) var action: PreviewAction?
    private(set) var stamp: (sequence: UInt64, capturedAt: Double)?
    var didDraw: (() -> Void)?

    override var isOpaque: Bool { true }
    // Set while direct control is on. Without it the canvas stays a picture and ignores input.
    var direct: ((DirectControl.Event, NSEvent) -> Void)? {
        didSet {
            if direct == nil {
                restoreMouseCoalescing()
                cancelGesture()
                buttons = 0
                wheel = .zero
                didLeaveImage = false
                showPointer()
            }
            if (oldValue == nil) != (direct == nil) {
                needsDisplay = true
                present()
            }
        }
    }

    // The device draws its own pointer, which trails the Mac's by the capture delay. Seeing
    // both at once shows that delay as a gap between them, so while the device pointer is
    // following, the Mac pointer is hidden over the device picture.
    var followAvailable = true {
        didSet { if !followAvailable { showPointer() } }
    }
    // Off by default: plain movement stays on the Mac, drawn by the Mac at full refresh rate,
    // and nothing is sent to the device until a press, drag, scroll or key. The device pointer
    // then jumps to where the press lands. Seen through the capture stream, a device pointer
    // that follows every movement always trails and stutters; this avoids showing that.
    var followHover = false
    private var pointerHidden = false

    private func hidePointer() {
        guard !pointerHidden, direct != nil, followAvailable, window?.isKeyWindow == true else { return }
        pointerHidden = true
        NSCursor.hide()
    }

    func showPointer() {
        guard pointerHidden else { return }
        pointerHidden = false
        NSCursor.unhide()
    }

    private var edge: EdgeGesture?
    private var delayedPress: DispatchWorkItem?
    var gestureHint: String? {
        guard let edge else { return nil }
        if edge.swipeReady {
            return edge.path == .pullDown ? L("松开从屏幕顶部下拉","Release to pull down from the top") : L("松开从右边缘向左滑动","Release to swipe left from the right edge")
        }
        if edge.fromMargin && edge.path == .undecided { return L("拖入设备画面，松开执行","Drag onto the screen, then release") }
        if edge.notificationIndicator && (edge.action == .home || edge.action == .switcher) {
            return L("松开收起通知中心","Release to close Notification Center")
        }
        switch edge.action {
        case .back: return L("松开返回上一页","Release to go back")
        case .home where ProcessInfo.processInfo.systemUptime - edge.lastMotion < EdgeGesture.pause:
            return L("松开回主屏幕 · 停住可打开多任务","Release for Home · Hold for App Switcher")
        case .home, .switcher: return L("松开打开多任务","Release to open the App Switcher")
        case .previousApp, .nextApp: return L("松开切换最近使用的 App","Release to switch to a recent app")
        case nil: return edge.path == .undecided ? nil : L("继续滑动，或松开取消","Keep dragging, or release to cancel")
        }
    }
    private var buttons = 0
    private var wheel = CGPoint.zero
    private var tracking: NSTrackingArea?
    private var didLeaveImage = false
    var directLeft: (() -> Void)?

    // AppKit can merge a 120 Hz drag into 60 events/s before DirectControl
    // gets to choose the newest position for each 90 Hz send slot. The
    // switch affects this whole app, so only change it for an active gesture
    // and its follow-up hover in the key window.
    private var changedMouseCoalescing = false

    private func beginPointerMotion() {
        guard !changedMouseCoalescing, window?.isKeyWindow == true,
              NSEvent.isMouseCoalescingEnabled else { return }
        NSEvent.isMouseCoalescingEnabled = false
        changedMouseCoalescing = true
    }

    func restoreMouseCoalescing() {
        guard changedMouseCoalescing else { return }
        changedMouseCoalescing = false
        NSEvent.isMouseCoalescingEnabled = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { restoreMouseCoalescing(); showPointer() }
        super.viewWillMove(toWindow:newWindow)
    }

    var pixelSize: (width: Int, height: Int)? {
        sourceSize.width > 1 && sourceSize.height > 1 ? (Int(sourceSize.width), Int(sourceSize.height)) : nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { direct == nil ? nil : super.hitTest(point) }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { direct != nil }
    // A click on the preview counts even when another window was in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { direct != nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect:.zero, options:[.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner:self, userInfo:nil)
        addTrackingArea(area)
        tracking = area
    }

    // Device pixels with the origin at the top left, as in screenshots.
    private func pixel(_ event: NSEvent, clamp: Bool) -> (x: Int, y: Int, inside: Bool)? {
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let spot = convert(event.locationInWindow, from:nil)
        let inside = rect.contains(spot)
        guard clamp || inside else { return nil }
        let x = Int(((spot.x - rect.minX) / rect.width * sourceSize.width).rounded(.down))
        let y = Int(((rect.maxY - spot.y) / rect.height * sourceSize.height).rounded(.down))
        return (min(max(0, x), Int(sourceSize.width) - 1), min(max(0, y), Int(sourceSize.height) - 1), inside)
    }

    // The tracking area includes the margins around the aspect-fitted picture.
    private func leaveImage() {
        guard direct != nil, buttons == 0, !didLeaveImage else { return }
        didLeaveImage = true
        restoreMouseCoalescing()
        directLeft?()
    }

    private func press(_ event: NSEvent, mask: Int, down: Bool) {
        guard let direct else { return }
        if down {
            guard let spot = pixel(event, clamp:false) else { return }
            window?.makeFirstResponder(self)
            beginPointerMotion()
            didLeaveImage = false
            buttons |= mask
            if followHover { hidePointer() }
            direct(.pointer(x:spot.x, y:spot.y, buttons:buttons, hover:false), event)
        } else {
            guard buttons & mask != 0, let spot = pixel(event, clamp:true) else { return }
            buttons &= ~mask
            direct(.pointer(x:spot.x, y:spot.y, buttons:buttons, hover:false), event)
            // Deliver the clamped button-up before releasing a drag that ended outside.
            // After a drag the Mac pointer comes back where the mouse is.
            if !followHover || !spot.inside { showPointer() }
            if !spot.inside { leaveImage() }
        }
    }

    private func track(_ event: NSEvent) {
        guard let direct, buttons != 0, let spot = pixel(event, clamp:true) else { return }
        // Past the edge the device pointer stops at the border, so show where the mouse is.
        if spot.inside { hidePointer() } else { showPointer() }
        direct(.pointer(x:spot.x, y:spot.y, buttons:buttons, hover:false), event)
    }

    func cancelGesture() {
        delayedPress?.cancel()
        delayedPress = nil
        edge = nil
    }

    private func ordinaryPress() {
        guard let gesture = edge else { return }
        cancelGesture()
        if gesture.rect == imageRect && gesture.rect.contains(gesture.start) {
            press(gesture.down, mask:1, down:true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard direct != nil else { return }
        cancelGesture()
        guard buttons == 0, var gesture = EdgeGesture(event, at:convert(event.locationInWindow,from:nil), in:imageRect)
        else { press(event,mask:1,down:true); return }
        window?.makeFirstResponder(self)
        didLeaveImage = false
        // An edge gesture is drawn by the Mac, not followed by the device pointer.
        showPointer()
        // Grabbing the Home indicator on the cover can take longer than the
        // ordinary long-press delay. Reserve only that part of the bottom edge.
        if phoneImage, gesture.bottom,
           abs(gesture.start.x - gesture.rect.midX) <= gesture.rect.width * 0.20,
           let image, PhoneNotificationCenter.isVisible(in:image) {
            gesture.notificationIndicator = true
        }
        edge = gesture
        if gesture.fromMargin || gesture.notificationIndicator { return }
        // A stationary press belongs to the app. Don't wait for mouse-up to start a long press.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.edge?.down === event, self.edge?.path == .undecided else { return }
            self.ordinaryPress()
        }
        delayedPress = work
        DispatchQueue.main.asyncAfter(deadline:.now() + 0.20,execute:work)
    }

    private func advanceGesture(_ event: NSEvent, ending: Bool) -> Bool {
        guard var gesture = edge else { return false }
        guard imageRect == gesture.rect else { cancelGesture(); return true }
        let point = convert(event.locationInWindow,from:nil)
        gesture.move(to:point,at:event.timestamp)
        edge = gesture
        if gesture.fromMargin && !imageRect.contains(point) {
            if ending { cancelGesture() }
            return true
        }
        if gesture.path == .ordinary || (ending && gesture.path == .undecided) {
            ordinaryPress()
            return false
        }
        if ending {
            cancelGesture()
            if let action = gesture.action { direct?(.navigate(action),event) }
            else if let size = pixelSize, let swipe = gesture.swipe(to:point,width:size.width,height:size.height) {
                direct?(swipe,event)
            }
            if !imageRect.contains(point) { leaveImage() }
        }
        return true
    }

    override func mouseUp(with event: NSEvent) {
        if !advanceGesture(event, ending:true) { press(event,mask:1,down:false) }
    }
    override func rightMouseDown(with event: NSEvent) { ordinaryPress(); press(event, mask:2, down:true) }
    override func rightMouseUp(with event: NSEvent) { press(event, mask:2, down:false) }
    override func mouseDragged(with event: NSEvent) {
        if !advanceGesture(event, ending:false) { track(event) }
    }
    override func rightMouseDragged(with event: NSEvent) { track(event) }

    override func mouseMoved(with event: NSEvent) {
        guard let direct, buttons == 0, edge == nil else { return }
        guard let spot = pixel(event, clamp:false) else { showPointer(); leaveImage(); return }
        guard followHover else { didLeaveImage = false; return }
        // Only the window being worked in follows plain movement.
        guard window?.isKeyWindow == true else { showPointer(); return }
        didLeaveImage = false
        hidePointer()
        direct(.pointer(x:spot.x, y:spot.y, buttons:0, hover:true), event)
    }

    override func mouseExited(with event: NSEvent) {
        showPointer()
        leaveImage()
    }

    override func scrollWheel(with event: NSEvent) {
        guard let direct, edge == nil, let spot = pixel(event, clamp:false) else { return }
        beginPointerMotion()
        didLeaveImage = false
        let precise = event.hasPreciseScrollingDeltas
        // A wheel notch needs two HID reports on the iPad. Trackpad events arrive in bursts.
        wheel.x += event.scrollingDeltaX * (precise ? 0.25 : 3)
        wheel.y += event.scrollingDeltaY * (precise ? 0.0625 : 18)
        let dx = Int(wheel.x.rounded(.towardZero)), dy = Int(wheel.y.rounded(.towardZero))
        guard dx != 0 || dy != 0 else { return }
        wheel.x -= CGFloat(dx)
        wheel.y -= CGFloat(dy)
        // The HID sender already reverses the vertical wheel axis.
        direct(.scroll(x:spot.x, y:spot.y, dx:-dx, dy:dy), event)
    }

    override func keyDown(with event: NSEvent) {
        guard let direct else { super.keyDown(with:event); return }
        if let name = Self.keyName(event) {
            didLeaveImage = false
            direct(.key(name), event)
        }
    }

    // Names follow the service's key grammar, for example cmd+shift+z, return or A.
    static func keyName(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if flags.contains(.command) { parts.append("cmd") }
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("alt") }
        let named: [UInt16:String] = [36:"return", 76:"enter", 48:"tab", 49:"space", 51:"backspace", 53:"escape",
            117:"delete", 123:"left", 124:"right", 125:"down", 126:"up", 115:"home", 119:"end", 116:"pageup", 121:"pagedown"]
        if let key = named[event.keyCode] {
            if flags.contains(.shift) { parts.append("shift") }
            return (parts + [key]).joined(separator:"+")
        }
        guard let text = event.charactersIgnoringModifiers, text.utf8.count == 1, let byte = text.utf8.first,
              (0x21...0x7e).contains(byte) else { return nil }
        if parts.isEmpty { return text }
        guard text != "+" else { return nil }
        let lower = text.lowercased()
        if flags.contains(.shift), lower != text { parts.append("shift") }
        return (parts + [lower]).joined(separator:"+")
    }

    func update(_ change: PreviewUpdate) {
        if change.packet.state != "ready" {
            restoreMouseCoalescing()
            cancelGesture()
            showPointer()
        }
        if let image = change.image, let width = change.packet.width, let height = change.packet.height {
            if sourceSize != CGSize(width:width,height:height) { cancelGesture() }
            self.image = image
            phoneImage = change.packet.activeHost == "iphone"
            storage = change.storage
            sourceSize = CGSize(width: width, height: height)
            nativeImage = (change.packet.activeHost == "ipad" || change.packet.activeHost == "iphone") &&
                change.packet.bgraBytes != nil &&
                image.width == width && image.height == height
            if let seq = change.packet.sequence, let at = change.packet.capturedAt { stamp = (seq, at) }
        }
        let redraw = change.image != nil || action != nil || change.packet.action != nil
        action = change.packet.action
        if redraw { present() }
    }

    private func present() {
        if nativeImage, action == nil, let image, let window {
            if !wantsLayer { wantsLayer = true }
            if renderer == nil { renderer = PreviewRenderer() }
            if let layer, let renderer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                defer { CATransaction.commit() }
                if renderer.layer.superlayer !== layer {
                    layer.addSublayer(renderer.layer)
                    needsDisplay = true
                }
                if renderer.show(image,storage:storage,rect:imageRect,scale:window.backingScaleFactor) { return }
            }
        }
        renderer?.layer.removeFromSuperlayer()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if let layer = renderer?.layer, layer.superlayer != nil, layer.frame != imageRect { present() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if renderer?.layer.superlayer != nil { present() }
    }

    func clear() {
        restoreMouseCoalescing()
        cancelGesture()
        image = nil
        storage = nil
        nativeImage = false
        phoneImage = false
        sourceSize = .zero
        showPointer()
        action = nil
        stamp = nil
        buttons = 0
        didLeaveImage = false
        present()
        renderer = nil
    }

    // The black band that edge gestures start from. Its width does not follow the
    // window size. An upright phone leaves room at the sides, so they are wider.
    private var grabBand: CGSize {
        guard direct != nil else { return .zero }
        let height = min(40,bounds.height * 0.09)
        let upright = sourceSize.height > sourceSize.width * 1.3
        return CGSize(width:upright ? min(64,bounds.width * 0.15) : min(40,bounds.width * 0.09), height:height)
    }

    var imageRect: CGRect {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return .zero }
        // Reserve the grab band on every side. Source pixels and crop stay unchanged.
        // Keep a gap outside the band so its outline never sits on the window edge.
        let band = grabBand
        let gap: CGFloat = direct == nil ? 0 : min(12,min(bounds.width,bounds.height) * 0.03)
        let available = bounds.insetBy(dx:band.width + gap,dy:band.height + gap)
        let scale = min(available.width / sourceSize.width, available.height / sourceSize.height)
        let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func point(_ x: Int, _ y: Int, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + CGFloat(x) / sourceSize.width * rect.width,
                y: rect.maxY - CGFloat(y) / sourceSize.height * rect.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.095, alpha: 1)
        background.setFill()
        bounds.intersection(dirtyRect).fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else {
            let text = NSAttributedString(string: L("等待设备画面","Waiting for the device's screen"), attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                                   .foregroundColor: NSColor(white: 0.72, alpha: 1)])
            text.draw(at: CGPoint(x: bounds.midX - text.size().width/2, y: bounds.midY - text.size().height/2))
            return
        }
        let rect = imageRect
        if direct != nil {
            let band = grabBand
            let frame = rect.insetBy(dx:-band.width,dy:-band.height)
            NSColor(srgbRed:0.043,green:0.051,blue:0.063,alpha:1).setFill()
            NSBezierPath(roundedRect:frame,xRadius:14,yRadius:14).fill()
            // Same teal as the action marks, so the band reads as part of the controls.
            let outline = NSBezierPath(roundedRect:frame.insetBy(dx:0.75,dy:0.75),xRadius:14,yRadius:14)
            outline.lineWidth = 1.5
            NSColor(srgbRed:0.12,green:0.86,blue:0.80,alpha:1).setStroke()
            outline.stroke()
        }
        if renderer?.layer.superlayer != nil, NSGraphicsContext.current?.isDrawingToScreen == true { return }
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        if let action {
            let age = ProcessInfo.processInfo.systemUptime - action.at
            if (0..<1).contains(age),
               action.screenWidth.map({ CGFloat($0) == sourceSize.width }) ?? true,
               action.screenHeight.map({ CGFloat($0) == sourceSize.height }) ?? true {
                context.saveGState()
                context.clip(to: rect)
                context.setAlpha(min(1, (1 - age) / 0.55))
                draw(action, in: rect)
                context.restoreGState()
            }
        }
        didDraw?()
    }

    private func draw(_ item: PreviewAction, in rect: CGRect) {
        let ink = NSColor(srgbRed: 0.12, green: 0.86, blue: 0.80, alpha: 1)
        if let x = item.x, let y = item.y {
            var last = point(x, y, in: rect)
            let path = NSBezierPath()
            path.move(to: last)
            if item.type == "scroll", let dx = item.dx, let dy = item.dy, dx != 0 || dy != 0 {
                // AppKit's Y axis points up. Leave the origin ring on the hovered row.
                let distance = hypot(CGFloat(dx), CGFloat(dy))
                let ux = CGFloat(dx) / distance, uy = -CGFloat(dy) / distance
                let tip = CGPoint(x: last.x + 30 * ux, y: last.y + 30 * uy)
                path.line(to: tip)
                path.line(to: CGPoint(x: tip.x - 7 * ux - 5 * uy, y: tip.y - 7 * uy + 5 * ux))
                path.move(to: tip)
                path.line(to: CGPoint(x: tip.x - 7 * ux + 5 * uy, y: tip.y - 7 * uy - 5 * ux))
            } else if let tx = item.toX, let ty = item.toY {
                for pair in item.path ?? [] where pair.count == 2 { path.line(to: point(pair[0], pair[1], in: rect)) }
                last = point(tx, ty, in: rect)
                path.line(to: last)
            }
            if path.elementCount > 1 {
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = 5
                NSColor.black.withAlphaComponent(0.72).setStroke()
                path.stroke()
                path.lineWidth = 2.5
                ink.setStroke()
                path.stroke()
            }
            let ring = NSBezierPath(ovalIn: CGRect(x: last.x - 9, y: last.y - 9, width: 18, height: 18))
            ink.withAlphaComponent(0.36).setFill()
            ring.fill()
            ring.lineWidth = 4
            NSColor.black.withAlphaComponent(0.75).setStroke()
            ring.stroke()
            ring.lineWidth = 2
            ink.setStroke()
            ring.stroke()
            return
        }
        let labels = ["key":L("按键","Key"), "home":L("主屏幕","Home"), "app_switcher":L("App 切换器","App Switcher"), "open_app":L("打开 App","Open App")]
        guard let label = item.type == "type" ? item.length.map({ L("输入 \($0) 个字符","Type \($0) characters") }) : labels[item.type] else { return }
        let text = NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                                 .foregroundColor: NSColor.white])
        let pill = CGRect(x: rect.minX + 12, y: rect.minY + 12, width: text.size().width + 20, height: text.size().height + 12)
        NSColor(white: 0.1, alpha: 0.87).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
        text.draw(at: CGPoint(x: pill.minX + 10, y: pill.minY + 6))
    }
}
