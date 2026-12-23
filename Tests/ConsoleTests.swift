import AppKit
import CoreImage
import Foundation
// Test harness shares this lock-protected arbiter across two simulated clients.
extension DeviceArbiter: @unchecked Sendable {}

@main enum ConsoleTests {
    static func activity(_ arbiter: DeviceArbiter) throws -> PreviewActivity {
        let bytes = try JSONSerialization.data(withJSONObject:arbiter.previewActivity())
        let result = try JSONDecoder().decode(PreviewActivity.self,from:bytes)
        precondition(!String(decoding:bytes,as:UTF8.self).contains("private-session"))
        return result
    }

    static func checkDirectYield(preview: DeviceCaller, tool: DeviceCaller) throws {
        let device = "ipad"
        let other = try DeviceCaller(["clientID":"private-session-other","clientName":"Claude Desktop"])
        let uptime = { ProcessInfo.processInfo.systemUptime }
        func reserve(_ arbiter: DeviceArbiter, held: Bool) throws -> DeviceArbiter.Turn {
            let turn = try arbiter.acquire(device,caller:preview)
            arbiter.finish(turn,keep:true)
            let input = try arbiter.continueTurn(turn.id,device:device,caller:preview)
            arbiter.noteDirect(device,held:held)
            arbiter.finish(input,keep:true)
            let reserved = try activity(arbiter)
            precondition(reserved.clients[device] == PreviewClient(name:preview.name,phase:"reserved"))
            return turn
        }
        func expectBusy(_ arbiter: DeviceArbiter, _ caller: DeviceCaller) throws {
            do {
                _ = try arbiter.acquire(device,caller:caller,deadline:0)
                fatalError("Unexpected takeover by \(caller.name)")
            } catch let e as ServiceError { precondition(e.code == "device_busy") }
        }

        var clock = 0.0
        let arbiter = DeviceArbiter(uptime:{ clock })
        let direct = try reserve(arbiter,held:false)
        clock = 0.3
        let start = uptime()
        let takeover = try arbiter.acquire(device,caller:tool,deadline:0)
        let delay = uptime() - start
        precondition(delay < 0.05, "Idle preview made the caller wait")
        do {
            _ = try arbiter.continueTurn(direct.id,device:device,caller:preview)
            fatalError("Yielded preview token still works")
        } catch let e as ServiceError { precondition(e.code == "operation_expired") }
        let transfer = try activity(arbiter)
        let running = PreviewClient(name:tool.name,phase:"running")
        precondition(transfer.clients[device] == running && transfer.displayClient(for:device) == running)
        print("OK: direct takeover at 300 ms, waited \(Int(delay*1000)) ms, expired old token, \(tool.name) running")

        // A tool retains exclusive access both during its call and for four seconds afterwards.
        try expectBusy(arbiter,other)
        arbiter.finish(takeover)
        clock += 3.99
        try expectBusy(arbiter,other)
        clock += 0.02
        arbiter.finish(try arbiter.acquire(device,caller:other,deadline:0))
        print("OK: tool contention while running and at 3.99 s, takeover at 4.01 s")

        clock = 0
        let drag = DeviceArbiter(uptime:{ clock })
        _ = try reserve(drag,held:true)
        clock = 0.5
        try expectBusy(drag,tool)
        clock = 3
        try expectBusy(drag,tool)
        clock = 3.01
        drag.finish(try drag.acquire(device,caller:tool,deadline:0))
        print("OK: held pointer protected through 3 s, takeover after 3.01 s without renewal")

        // Let the actual condition wait run against a monotonic clock, not a frozen test clock.
        let timed = DeviceArbiter(uptime:uptime)
        let began = uptime()
        _ = try reserve(timed,held:false)
        Thread.sleep(forTimeInterval:0.09)
        let requested = uptime()
        let accepted = try timed.acquire(device,caller:tool,deadline:0)
        let granted = uptime()
        timed.finish(accepted)
        print("Direct timing (ms): request \(Int((requested-began)*1000)), wait \(Int((granted-requested)*1000)), grant \(Int((granted-began)*1000))")
        precondition(requested-began < 0.3 && granted-requested >= 0.15 && (0.3...0.55).contains(granted-began))

        // Inspect the same snapshot as the running owner, before the tool finishes.
        // A device shows one controller. Once the tool has it, the yielded preview session is
        // history, cleared like any other client's when a new owner takes over.
        guard transfer.waiting?[device] == nil, transfer.clients[device] == running else {
            print("FAIL: after takeover expected only the tool as owner, got waiting \(String(describing:transfer.waiting?[device])), owner \(running.modeTitle)")
            exit(EXIT_FAILURE)
        }
        print("OK: after takeover the device shows only the new owner")
    }

    @MainActor static func checkMetalUpload() {
        guard let renderer = PreviewRenderer(), let queue = renderer.layer.device?.makeCommandQueue() else { return }
        let context = CIContext(mtlCommandQueue:queue,options:[.cacheIntermediates:false,.workingColorSpace:NSNull()])
        let pool = PreviewStorage.Pool()
        let space = CGColorSpace(name:CGColorSpace.displayP3)!
        var retained: CGImage?
        for (index, size) in [(2420,9),(2420,9),(1206,11),(11,1206)].enumerated() {
            let (w,h) = size, count = w*h*4
            let lease = pool.take(count)!
            var bytes = lease.bytes()
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                precondition(raw.baseAddress == lease.buffer.contents())
                for i in 0..<(w*h) {
                    raw[4*i] = UInt8(i % 251)
                    raw[4*i+1] = UInt8((i/w) % 253)
                    raw[4*i+2] = UInt8(index*32)
                    raw[4*i+3] = UInt8(i % 256)
                }
            }
            let image = PreviewPixels.image(width:w,height:h,bytes:bytes,profile:space.copyICCData() as Data?)!
            if index == 0 { retained = image }
            let command = queue.makeCommandBuffer()!
            precondition(renderer.upload(lease,width:w+1,height:h,command:command) == nil)
            let upload = renderer.upload(lease,width:w,height:h,command:command)!
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed)
            func render(_ input: CIImage) -> Data {
                var result = Data(count:count)
                result.withUnsafeMutableBytes { raw in
                    context.render(input,toBitmap:raw.baseAddress!,rowBytes:w*4,bounds:input.extent,format:.BGRA8,colorSpace:space)
                }
                return result
            }
            let expected = render(CIImage(cgImage:image,options:[.colorSpace:NSNull()]))
            precondition(render(upload) == expected)
            precondition((retained!.dataProvider!.data! as Data)[2] == 0)
        }
        print("OK: packed Metal rows match Core Graphics for rotation, ignored alpha, P3 and retained images")
    }

    @MainActor static func checkNativeRendering() throws {
        let canvas = PreviewCanvas(frame:NSRect(x:0,y:0,width:360,height:320))
        let window = NSWindow(contentRect:canvas.frame,styleMask:.borderless,backing:.buffered,defer:false)
        window.contentView = canvas
        let profile = CGColorSpace(name:CGColorSpace.displayP3)!.copyICCData() as Data?
        let action = try JSONDecoder().decode(PreviewAction.self,from:Data(#"{"type":"tap","at":0,"x":2,"y":3}"#.utf8))
        func update(_ host: String, _ w: Int, _ h: Int, _ seq: UInt64, mark: Bool = false, heartbeat: Bool = false,
                    native: Bool = true) {
            let bytes = Data(repeating:0xff,count:w*h*4)
            let image = heartbeat ? nil : PreviewPixels.image(width:w,height:h,bytes:bytes,profile:profile)
            let packet = PreviewPacket(deviceID:host,name:nil,owner:nil,activity:nil,activeHost:host,epoch:host,
                                       state:"ready",message:nil,sessionRunning:true,width:w,height:h,
                                       sequence:seq,capturedAt:Double(seq),action:mark ? action : nil,data:nil,
                                       bgraBytes:heartbeat || !native ? nil : bytes.count,iccProfile:profile)
            canvas.update(PreviewUpdate(packet:packet,image:image))
        }
        func pictures() -> [CAMetalLayer] { canvas.layer?.sublayers?.compactMap { $0 as? CAMetalLayer } ?? [] }
        update("ipad",240,160,1)
        let accelerated = !pictures().isEmpty
        precondition(canvas.image?.width == 240 && canvas.stamp?.sequence == 1)
        if accelerated {
            precondition(pictures().count == 1 && pictures()[0].frame == canvas.imageRect)
            precondition(pictures()[0].colorspace == canvas.image?.colorSpace)
        }
        update("ipad",240,160,1,mark:true,heartbeat:true)
        precondition(pictures().isEmpty && canvas.action != nil && canvas.image?.width == 240)
        update("ipad",240,160,1,heartbeat:true)
        precondition(canvas.action == nil && canvas.stamp?.sequence == 1)
        update("ipad",160,240,2)
        precondition(canvas.image?.height == 240 && canvas.stamp?.sequence == 2)
        if let picture = pictures().first { precondition(picture.frame == canvas.imageRect) }
        canvas.clear()
        update("iphone",120,260,3)
        precondition(canvas.pixelSize?.width == 120 && canvas.pixelSize?.height == 260)
        if accelerated {
            precondition(pictures().count == 1 && pictures()[0].frame == canvas.imageRect)
            precondition(pictures()[0].colorspace == canvas.image?.colorSpace)
        }
        update("iphone",120,260,3,mark:true,heartbeat:true)
        precondition(pictures().isEmpty && canvas.action != nil)
        update("iphone",260,120,4)
        precondition(canvas.pixelSize?.width == 260 && canvas.image?.height == 120)
        if let picture = pictures().first { precondition(picture.frame == canvas.imageRect) }
        update("iphone",120,260,5,native:false)
        precondition(pictures().isEmpty && canvas.image?.width == 120)
        canvas.clear()
        precondition(canvas.image == nil && canvas.stamp == nil && pictures().isEmpty)
        print("OK: iPad/iPhone rendering, overlays, heartbeat, rotation, legacy fallback and clear. Metal: \(accelerated)")
    }

    // Test focus transitions without activating a real window.
    private final class PointerWindow: NSWindow {
        var focused = true
        override var isKeyWindow: Bool { focused }
    }

    @MainActor static func checkCanvasMargins() {
        // Count the real AppKit calls in this test process without hiding the user's cursor.
        var hidden = false
        var pairs = 0
        func observe(_ selector: Selector, _ next: Bool) -> () -> Void {
            let method = class_getClassMethod(NSCursor.self,selector)!
            let record: @convention(block) (AnyObject) -> Void = { _ in
                precondition(hidden != next, "Unpaired NSCursor hide/unhide")
                hidden = next
                if !next { pairs += 1 }
            }
            let replacement = imp_implementationWithBlock(record)
            let original = method_setImplementation(method,replacement)
            return {
                method_setImplementation(method,original)
                imp_removeBlock(replacement)
            }
        }
        let undoHide = observe(#selector(NSCursor.hide),true)
        let undoUnhide = observe(#selector(NSCursor.unhide),false)
        defer { undoUnhide(); undoHide() }
        let originalCoalescing = NSEvent.isMouseCoalescingEnabled
        defer { NSEvent.isMouseCoalescingEnabled = originalCoalescing }
        let canvas = PreviewCanvas(frame:NSRect(x:0,y:0,width:795,height:630))
        let window = PointerWindow(contentRect:canvas.frame,styleMask:.borderless,backing:.buffered,defer:false)
        window.contentView = canvas
        let image = CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ t: Double = 0) -> NSEvent {
            NSEvent.mouseEvent(with:type,location:canvas.convert(point,to:nil),modifierFlags:[],timestamp:t,
                               windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:0)!
        }
        let center = CGPoint(x:canvas.bounds.midX,y:canvas.bounds.midY)
        for (id,width,height,margins) in [
            ("ipad",2420,1668,[CGPoint(x:center.x,y:20),CGPoint(x:center.x,y:610)]),
            ("iphone",1206,2622,[CGPoint(x:205,y:center.y),CGPoint(x:590,y:center.y)])
        ] {
            let packet = PreviewPacket(deviceID:id,name:id,owner:nil,activity:nil,activeHost:id,epoch:id,
                                       state:"ready",message:nil,sessionRunning:true,width:width,height:height,
                                       sequence:nil,capturedAt:nil,action:nil,data:nil)
            canvas.update(PreviewUpdate(packet:packet,image:image))
            let before = pairs
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            precondition(canvas.direct == nil && !hidden && pairs == before)
            var events: [String] = []
            canvas.directLeft = { events.append("left") }
            canvas.direct = { input, _ in
                if case let .navigate(action) = input { events.append(action.rawValue); return }
                if case let .swipe(x,y,tx,ty,ms) = input {
                    if y == 0 && x == tx {
                        precondition(ty == height * 65 / 100 && ms == 220)
                        events.append(x == width * 26 / 100 ? "top" : "topRight")
                    } else {
                        precondition(x == width-1 && abs(y-height/2)<=1 && ty==y &&
                                     abs(tx-width/2)<=1 && ms==300)
                        events.append("nativeLeft")
                    }
                    return
                }
                guard case let .pointer(x,y,buttons,hover) = input else { fatalError("Unexpected input") }
                precondition((0..<width).contains(x) && (0..<height).contains(y))
                events.append(hover ? "hover" : "buttons=\(buttons)")
            }
            // Default mode keeps hover local, including after the first click.
            precondition(!canvas.followHover && !canvas.imageRect.isEmpty)
            for point in [center,CGPoint(x:center.x+10,y:center.y),center] {
                canvas.mouseMoved(with:mouse(.mouseMoved,point))
            }
            precondition(events.isEmpty && !hidden && pairs == before)
            canvas.mouseDown(with:mouse(.leftMouseDown,center))
            precondition(!hidden)
            canvas.mouseUp(with:mouse(.leftMouseUp,center))
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            precondition(events == ["buttons=1","buttons=0"] && !hidden && pairs == before)
            events.removeAll()
            canvas.mouseDown(with:mouse(.leftMouseDown,center))
            canvas.mouseDragged(with:mouse(.leftMouseDragged,center))
            canvas.mouseDragged(with:mouse(.leftMouseDragged,center))
            precondition(hidden)
            canvas.mouseDragged(with:mouse(.leftMouseDragged,margins[0]))
            precondition(!hidden && pairs == before+1)
            canvas.mouseDragged(with:mouse(.leftMouseDragged,center))
            precondition(hidden)
            canvas.mouseUp(with:mouse(.leftMouseUp,center))
            precondition(!hidden && pairs == before+2 && events.last == "buttons=0")
            canvas.mouseMoved(with:mouse(.mouseMoved,margins[0]))
            precondition(events.last == "left")
            print("OK: \(id) default hover sends nothing, click stays visible, drag hides only inside until release")

            // The opt-in path still supports continuous pointer tracking.
            events.removeAll()
            canvas.followHover = true
            func enter() {
                let mark = pairs
                for _ in 0..<2 { canvas.mouseMoved(with:mouse(.mouseMoved,center)) }
                precondition(hidden && pairs == mark)
            }
            func checkRestore(_ leave: () -> Void) {
                enter()
                let mark = pairs
                leave()
                precondition(!hidden && pairs == mark + 1)
                canvas.showPointer()
            }
            let enabled = canvas.direct
            window.focused = false
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            precondition(events.isEmpty && !hidden)
            window.focused = true
            checkRestore { canvas.followAvailable = false }
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            precondition(!hidden && events.last == "hover")
            canvas.followAvailable = true
            checkRestore { canvas.mouseExited(with:mouse(.mouseMoved,center)) }
            checkRestore { canvas.direct = nil }
            canvas.direct = enabled
            checkRestore { canvas.clear() }
            canvas.update(PreviewUpdate(packet:packet,image:image))
            let stopped = PreviewPacket(deviceID:id,name:id,owner:nil,activity:nil,activeHost:id,epoch:id,
                                        state:"idle",message:nil,sessionRunning:false,width:nil,height:nil,
                                        sequence:nil,capturedAt:nil,action:nil,data:nil)
            checkRestore { canvas.update(PreviewUpdate(packet:stopped,image:nil)) }
            canvas.update(PreviewUpdate(packet:packet,image:image))
            checkRestore { canvas.removeFromSuperview() }
            window.contentView = canvas
            events.removeAll()
            func clickCenter() {
                canvas.mouseDown(with:mouse(.leftMouseDown,center))
                canvas.mouseUp(with:mouse(.leftMouseUp,center))
            }
            NSEvent.isMouseCoalescingEnabled = true
            window.focused = false
            clickCenter()
            precondition(NSEvent.isMouseCoalescingEnabled)
            window.focused = true
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            precondition(NSEvent.isMouseCoalescingEnabled)
            clickCenter()
            precondition(!NSEvent.isMouseCoalescingEnabled)
            precondition(hidden)
            window.focused = false
            canvas.restoreMouseCoalescing()
            canvas.showPointer()
            precondition(!hidden && NSEvent.isMouseCoalescingEnabled)
            window.focused = true
            NSEvent.isMouseCoalescingEnabled = false
            clickCenter()
            canvas.mouseMoved(with:mouse(.mouseMoved,margins[0]))
            precondition(!NSEvent.isMouseCoalescingEnabled)
            NSEvent.isMouseCoalescingEnabled = true
            for margin in margins {
                precondition(canvas.bounds.contains(margin) && !canvas.imageRect.contains(margin))
                events.removeAll()
                canvas.mouseMoved(with:mouse(.mouseMoved,center))
                canvas.mouseDown(with:mouse(.leftMouseDown,center))
                canvas.mouseUp(with:mouse(.leftMouseUp,center))
                canvas.mouseMoved(with:mouse(.mouseMoved,margin))
                canvas.mouseMoved(with:mouse(.mouseMoved,margin))
                precondition(!hidden)
                guard events == ["hover","buttons=1","buttons=0","left"] else {
                    print("FAIL: \(id) entering margin \(margin) should release once, got \(events)")
                    exit(EXIT_FAILURE)
                }
                events.removeAll()
                canvas.mouseDown(with:mouse(.leftMouseDown,center))
                precondition(hidden)
                canvas.mouseDragged(with:mouse(.leftMouseDragged,margin))
                precondition(!hidden)
                canvas.mouseMoved(with:mouse(.mouseMoved,margin))
                precondition(!NSEvent.isMouseCoalescingEnabled)
                precondition(events == ["buttons=1","buttons=1"])
                canvas.mouseUp(with:mouse(.leftMouseUp,margin))
                precondition(NSEvent.isMouseCoalescingEnabled)
                precondition(events == ["buttons=1","buttons=1","buttons=0","left"])
            }
            // Releasing only one of two buttons outside must keep the other button held.
            events.removeAll()
            canvas.mouseDown(with:mouse(.leftMouseDown,center))
            canvas.rightMouseDown(with:mouse(.rightMouseDown,center))
            canvas.mouseUp(with:mouse(.leftMouseUp,margins[0]))
            precondition(events == ["buttons=1","buttons=3","buttons=2"])
            canvas.rightMouseUp(with:mouse(.rightMouseUp,margins[0]))
            precondition(events.suffix(2) == ["buttons=0","left"])
            let rect = canvas.imageRect
            let left = CGPoint(x:rect.minX+6,y:center.y), bottom = CGPoint(x:center.x,y:rect.minY+6)
            let right = CGPoint(x:center.x+100,y:bottom.y), previous = CGPoint(x:center.x-100,y:bottom.y)
            let up = CGPoint(x:bottom.x,y:bottom.y+128)
            func swipe(_ start: CGPoint, _ drag: CGPoint, to end: CGPoint? = nil, pause: Double = 0, expect: [String]) {
                events.removeAll()
                canvas.mouseDown(with:mouse(.leftMouseDown,start,1))
                canvas.mouseDragged(with:mouse(.leftMouseDragged,drag,1.12))
                canvas.mouseUp(with:mouse(.leftMouseUp,end ?? drag,1.14+pause))
                precondition(events == expect,"\(id) \(start) -> \(drag): \(events) vs \(expect)")
            }
            enter()
            swipe(left,center,expect:["back"])
            precondition(!hidden)
            swipe(bottom,up,expect:["home"])
            swipe(bottom,up,to:CGPoint(x:up.x+2,y:up.y+1),pause:0.40,expect:["switcher"])
            swipe(bottom,up,to:center,pause:0.45,expect:["home"]) // moving slowly is not a pause
            swipe(bottom,right,expect:["previousApp"])
            swipe(bottom,previous,expect:["nextApp"])
            swipe(bottom,up,to:bottom,expect:[])
            swipe(left,CGPoint(x:left.x+20,y:left.y),expect:[])
            swipe(left,left,expect:["buttons=1","buttons=0"])
            swipe(left,CGPoint(x:left.x,y:left.y+40),expect:["buttons=1","buttons=1","buttons=0"])
            swipe(center,up,expect:["buttons=1","buttons=1","buttons=0"])
            let margin = id == "ipad" ? CGPoint(x:center.x,y:rect.minY-5) : CGPoint(x:rect.minX-5,y:center.y)
            swipe(margin,margin,expect:[])
            swipe(margin,center,expect:[id == "ipad" ? "home" : "back"])
            let outsideLeft = CGPoint(x:4,y:center.y), outsideRight = CGPoint(x:canvas.bounds.maxX-4,y:center.y)
            let above = CGPoint(x:center.x,y:canvas.bounds.maxY-6), below = CGPoint(x:center.x,y:6)
            let control = CGPoint(x:rect.maxX-rect.width*0.1,y:above.y)
            for p in [outsideLeft,outsideRight,above,below,control] {
                precondition(canvas.bounds.contains(p) && !rect.contains(p))
                swipe(p,p,expect:[])
                swipe(p,center,to:p,expect:[])
            }
            swipe(outsideLeft,center,expect:["back"])
            swipe(outsideRight,center,expect:["nativeLeft"])
            swipe(above,center,expect:["top"])
            swipe(control,CGPoint(x:control.x,y:center.y),expect:["topRight"])
            swipe(below,center,expect:["home"])
            swipe(below,center,pause:0.5,expect:["switcher"])
            swipe(outsideRight,CGPoint(x:rect.maxX-4,y:center.y),expect:[])
            events.removeAll()
            canvas.mouseDown(with:mouse(.leftMouseDown,below,1))
            RunLoop.current.run(until:Date().addingTimeInterval(0.37))
            precondition(events.isEmpty)
            canvas.mouseDragged(with:mouse(.leftMouseDragged,center,1.58))
            canvas.mouseUp(with:mouse(.leftMouseUp,center,1.60))
            precondition(events == ["home"])
            print("OK: \(id) all four margins, long grab, both top zones, return to margin and short entry")
            events.removeAll()
            canvas.mouseDown(with:mouse(.leftMouseDown,bottom))
            canvas.mouseDragged(with:mouse(.leftMouseDragged,up))
            canvas.cancelGesture()
            canvas.mouseUp(with:mouse(.leftMouseUp,up))
            canvas.mouseDown(with:mouse(.leftMouseDown,left))
            canvas.clear()
            canvas.update(PreviewUpdate(packet:packet,image:image))
            canvas.mouseUp(with:mouse(.leftMouseUp,center))
            precondition(events.isEmpty)
            canvas.mouseDown(with:mouse(.leftMouseDown,bottom))
            RunLoop.current.run(until:Date().addingTimeInterval(0.28))
            precondition(events == ["buttons=1"])
            canvas.mouseUp(with:mouse(.leftMouseUp,bottom))
            precondition(events == ["buttons=1","buttons=0"])
            // A grab on the notification indicator must survive the 200 ms
            // timer. Use the same pixels with the iPad packet to test routing.
            let cover = CGContext(data:nil,width:400,height:870,bitsPerComponent:8,bytesPerRow:0,
                                  space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
            cover.setFillColor(gray:0.08,alpha:1)
            cover.fill(CGRect(x:0,y:0,width:400,height:870))
            cover.setFillColor(gray:1,alpha:1)
            cover.fill(CGRect(x:128,y:8,width:144,height:5))
            let ordinary = cover.makeImage()!
            for x in [75,325] {
                cover.setFillColor(gray:0.3,alpha:1)
                cover.fillEllipse(in:CGRect(x:x-29,y:50,width:58,height:58))
                cover.setFillColor(gray:1,alpha:1)
                cover.fill(CGRect(x:x-6,y:69,width:12,height:20))
            }
            let notification = cover.makeImage()!
            let side = CGPoint(x:rect.minX+rect.width*0.15,y:bottom.y)
            func hold(_ picture: CGImage, _ point: CGPoint, reserved: Bool) {
                canvas.update(PreviewUpdate(packet:packet,image:picture))
                events.removeAll()
                canvas.mouseDown(with:mouse(.leftMouseDown,point,1))
                RunLoop.current.run(until:Date().addingTimeInterval(0.32))
                precondition(events == (reserved ? [] : ["buttons=1"]))
            }
            hold(ordinary,bottom,reserved:false)
            canvas.mouseUp(with:mouse(.leftMouseUp,bottom))
            precondition(events == ["buttons=1","buttons=0"])
            hold(notification,side,reserved:false)
            canvas.mouseUp(with:mouse(.leftMouseUp,side))
            precondition(events == ["buttons=1","buttons=0"])
            hold(notification,bottom,reserved:id == "iphone")
            if id == "iphone" {
                canvas.mouseDragged(with:mouse(.leftMouseDragged,up,1.61))
                precondition(canvas.gestureHint == "松开收起通知中心" && events.isEmpty)
                canvas.mouseUp(with:mouse(.leftMouseUp,up,1.64))
                precondition(events == ["home"] && !hidden)
                swipe(bottom,up,pause:0.44,expect:["switcher"])
                swipe(bottom,up,to:bottom,expect:[])
                swipe(bottom,bottom,expect:["buttons=1","buttons=0"])
                hold(notification,bottom,reserved:true)
                canvas.cancelGesture()
                canvas.mouseUp(with:mouse(.leftMouseUp,up))
                precondition(events.isEmpty)
            } else {
                canvas.mouseUp(with:mouse(.leftMouseUp,bottom))
                precondition(events == ["buttons=1","buttons=0"])
            }
            print("OK: \(id) notification indicator pre-hold, ordinary home bar, side press and cancellation")
            canvas.update(PreviewUpdate(packet:packet,image:image))
            canvas.mouseDown(with:mouse(.leftMouseDown,bottom))
            canvas.direct = nil
            precondition(NSEvent.isMouseCoalescingEnabled)
            events.removeAll()
            canvas.mouseUp(with:mouse(.leftMouseUp,up))
            canvas.mouseMoved(with:mouse(.mouseMoved,center))
            canvas.mouseMoved(with:mouse(.mouseMoved,margins[0]))
            precondition(events.isEmpty)
            canvas.followHover = false
            precondition(!hidden && pairs > before)
            print("OK: \(id) \(pairs-before) paired cursor hides/restores, follow refusal, detach, clear and inactive frame")
            print("OK: \(id) mouse coalescing during direct drag, hover, focus loss, exit and disable")
            print("OK: \(id) back, home, app switcher, recent apps, cancellation and edge taps/holds")
            print("OK: \(id) picture margins, re-entry, drag protection, release after button up, disabled preview")
        }
    }

    // Use the real sender and arbiter with an isolated socket and a counting input sink.
    @MainActor static func checkHoverDelivery() throws {
        let dir = AppPaths.run.appendingPathComponent("hover")
        let server = try LocalServer(directory:dir)
        let arbiter = DeviceArbiter()
        let device = "test-hover"
        let lock = NSLock()
        var begins = 0, reports = 0
        server.start { op, args in
            precondition(args["device"] as? String == device)
            var envelope = args
            envelope["_directControl"] = true
            let caller = try DeviceCaller(envelope)
            if op == "begin_device_operation" {
                lock.withLock { begins += 1 }
                let turn = try arbiter.acquire(device,caller:caller,deadline:0)
                arbiter.finish(turn,keep:true)
                return ["operationID":turn.id]
            }
            let turn = try arbiter.continueTurn(args["operationID"] as! String,device:device,caller:caller)
            if op == "end_device_operation" {
                arbiter.finish(turn)
                return [:]
            }
            let fields = args["arguments"] as! Object
            precondition(op == "device_tool" && args["tool"] as? String == "direct_input")
            precondition(fields["kind"] as? String == "pointer" && fields["buttons"] as? Int == 0)
            arbiter.noteDirect(device,held:false)
            arbiter.finish(turn,keep:true)
            lock.withLock { reports += 1 }
            return [:]
        }

        var messages: [String] = [], follows: [Bool] = []
        let sender = DirectControl(path:"hover/ipadused.sock") { if let text = $0 { messages.append(text) } }
        sender.follow = { follows.append($0) }
        let target = DirectControl.Target(device:device,width:1206,height:2622,source:"test")
        func move() { sender.submit(.pointer(x:600,y:900,buttons:0,hover:true),to:target) }
        func waitFor(_ condition: () -> Bool) {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.main.run(until:Date().addingTimeInterval(0.005))
            }
            precondition(condition(), "Hover test timed out")
        }

        move()
        waitFor { follows == [true] && lock.withLock { reports == 1 } }
        let active = try activity(arbiter)
        precondition(active.clients[device]?.phase == "reserved" && active.clients[device]?.direct == true)
        let tool = try DeviceCaller(["clientID":"tool","clientName":"Codex"])
        let turn = try arbiter.acquire(device,caller:tool)
        move() // The first request uses the yielded token. Its retry must respect the new owner.
        waitFor { follows == [true,false] }
        for _ in 0..<3 {
            RunLoop.main.run(until:Date().addingTimeInterval(0.18))
            move()
        }
        RunLoop.main.run(until:Date().addingTimeInterval(0.22))
        precondition(lock.withLock { begins == 2 && reports == 1 })
        precondition(follows == [true,false] && messages.isEmpty)
        move()
        waitFor { follows == [true,false,false] }
        precondition(lock.withLock { begins == 3 && reports == 1 })
        precondition(messages.isEmpty && arbiter.ownership(device)["owner"] as? String == tool.name)
        print("OK: first hover reserves and sends, tool takes over, busy hover stays silent with no reports or retries during backoff")

        sender.submit(.pointer(x:600,y:900,buttons:1,hover:false),to:target)
        waitFor { messages.count == 1 && follows.last == false }
        precondition(lock.withLock { begins == 4 && reports == 1 })
        arbiter.finish(turn,retainLease:false)
        RunLoop.main.run(until:Date().addingTimeInterval(0.76))
        move()
        waitFor { follows.last == true && lock.withLock { reports == 2 } }
        sender.release()
        waitFor { arbiter.ownership(device).isEmpty }
        precondition(messages.count == 1 && follows == [true,false,false,false,true])
        print("OK: busy click still reports, hover recovers after backoff, leaving releases the reservation")
    }

    @MainActor static func checkNavigationDelivery() throws {
        let dir = AppPaths.run, fs = FileManager.default
        let original = fs.currentDirectoryPath
        try fs.createDirectory(at:dir,withIntermediateDirectories:true)
        precondition(fs.changeCurrentDirectoryPath(dir.path))
        defer { precondition(fs.changeCurrentDirectoryPath(original)) }
        try checkHoverDelivery()
        let server = try LocalServer(directory:dir)
        let lock = NSLock()
        var turns = 0
        var received: [String] = []
        let ended = DispatchSemaphore(value:0)
        let positioning = DispatchSemaphore(value:0), queued = DispatchSemaphore(value:0)
        var pointerRequests: [Object] = []
        var swipes: [Object] = []
        var subscriptions: [String] = []
        server.start(preview: { fd, args in
            precondition(args["mode"] as? String == "live" && args["format"] as? String == PreviewPixels.format)
            let rate = args["cadence"] as? String
            lock.withLock { subscriptions.append(rate ?? "plain") }
            if rate != nil { throw ServiceError("preview_mode","旧版仅支持原图") }
            let header: Object = ["activeHost":"ipad","epoch":"test","state":"ready","width":1,"height":1,"bgraBytes":4]
            precondition(LocalServer.write(header,to:fd) && LocalServer.write(Data([5,4,3,255]),to:fd))
        }) { op, args in
            try lock.withLock {
                precondition(args["device"] as? String == "test-phone")
                switch op {
                case "begin_device_operation":
                    turns += 1
                    return ["operationID":String(turns),"family":"iphone"]
                case "device_tool":
                    let fields = args["arguments"] as! Object
                    if args["tool"] as? String == "drag" {
                        precondition(args["operationID"] != nil && fields["screenshot"] as? Bool == false &&
                                     fields["settle"] as? Bool == false && fields["viewWidth"] as? Int == 1206 &&
                                     fields["viewHeight"] as? Int == 2622)
                        swipes.append(fields)
                        return [:]
                    }
                    if fields["kind"] as? String == "pointer" {
                        pointerRequests.append(fields)
                        if pointerRequests.count == 1 {
                            positioning.signal()
                            precondition(queued.wait(timeout:.now()+2) == .success)
                        }
                        return [:]
                    }
                    precondition(args["tool"] as? String == "direct_input" && fields["kind"] as? String == "navigation")
                    precondition(fields["viewWidth"] as? Int == 1206 && fields["viewHeight"] as? Int == 2622)
                    let name = fields["action"] as! String
                    if turns == 1 && name == "home" { throw ServiceError("operation_expired","已交还") }
                    received.append(name)
                    if name == "back" { throw ServiceError("input_interrupted","结果未确认") }
                    return [:]
                case "end_device_operation":
                    ended.signal()
                    return [:]
                default: fatalError("unexpected \(op)")
                }
            }
        }
        let sender = DirectControl(path:"ipadused.sock") { _ in }
        let target = DirectControl.Target(device:"test-phone",width:1206,height:2622,source:"test")
        for action in [DirectControl.Navigation.previousApp,.home,.switcher,.nextApp,.back] {
            sender.submit(.navigate(action),to:target)
        }
        precondition(ended.wait(timeout:.now()+3) == .success)
        lock.withLock {
            precondition(turns == 2 && received == ["previousApp","home","switcher","nextApp","back"])
        }
        print("OK: ordered navigation, resume after handoff, no duplicate Back on ambiguous input error")
        let drag = DirectControl(path:"ipadused.sock") { _ in fatalError("Unexpected drag error") }
        drag.submit(.pointer(x:977,y:2060,buttons:1,hover:false),to:target)
        precondition(positioning.wait(timeout:.now()+2) == .success)
        drag.submit(.pointer(x:916,y:2060,buttons:1,hover:false),to:target)
        drag.submit(.pointer(x:802,y:2060,buttons:1,hover:false),to:target)
        drag.submit(.pointer(x:802,y:2060,buttons:0,hover:false),to:target)
        drag.release()
        queued.signal()
        precondition(ended.wait(timeout:.now()+3) == .success)
        lock.withLock {
            precondition(pointerRequests.compactMap { $0["buttons"] as? Int } == [0,1,0,0])
            precondition(pointerRequests.compactMap { $0["x"] as? Int } == [977,802,802,802])
            let from = pointerRequests[1]["dragFrom"] as? Object
            precondition(from?["x"] as? Int == 977 && from?["press"] as? Bool == true)
            precondition(pointerRequests.suffix(2).allSatisfy { $0["dragFrom"] == nil })
        }
        print("OK: coalesced iPhone swipe preserves press location, newest held point and both releases")
        drag.submit(.swipe(x:313,y:0,toX:313,toY:1704,duration:220),to:target)
        drag.submit(.swipe(x:1205,y:1311,toX:603,toY:1311,duration:300),to:target)
        drag.release()
        precondition(ended.wait(timeout:.now()+3) == .success)
        lock.withLock {
            precondition(swipes.compactMap { $0["x"] as? Int } == [313,1205] &&
                         swipes.compactMap { $0["toX"] as? Int } == [313,603] &&
                         swipes.compactMap { $0["duration"] as? Int } == [220,300])
        }
        print("OK: native edge strokes in one device turn, ordered and bound to the preview size")
        let viewer = PreviewStream(), ready = DispatchSemaphore(value:0)
        viewer.start(path:"ipadused.sock",continuous:true,displayRate:true,update:{ update in
            precondition(update.image?.width == 1 && update.packet.data == nil)
            viewer.cancel()
            ready.signal()
        },offline:{ _ in fatalError("Lost native fallback") })
        precondition(ready.wait(timeout:.now()+3) == .success)
        lock.withLock { precondition(subscriptions == ["display","plain"]) }
        print("OK: live view negotiates display cadence then plain BGRA before legacy JPEG")
    }

    static func checkPointerTiming() {
        for buttons in [0, 1, 2, 4] {
            let tick = DirectControl.SendTiming(buttons:buttons, started:5, finished:5.005)
            precondition(tick.nextStart(buttons:buttons) == 5 + 1.0/90)
            precondition(tick.nextStart(buttons:buttons ^ 1) == 5.005 + 0.011)
            precondition(tick.nextStart(buttons:nil) == 5.005 + 0.011)
            let slow = DirectControl.SendTiming(buttons:buttons, started:5, finished:5.025)
            precondition(slow.nextStart(buttons:buttons) == 5.025)
        }
        let key = DirectControl.SendTiming(buttons:nil, started:5, finished:5.08)
        precondition(key.nextStart(buttons:nil) == 5.08 + 0.011)
        precondition(key.nextStart(buttons:0) == 5.08 + 0.011)
        print("OK: timed pointer movement, delayed replies and preserved state transitions")
    }

    @MainActor static func main() throws {
        setenv("DEVICEUSE_LANGUAGE","zh",1)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        checkMetalUpload()
        try checkNativeRendering()
        checkCanvasMargins()
        try checkNavigationDelivery()
        checkPointerTiming()
        for (reported,expected) in [
            ("codex-mcp-client","Codex"), ("codex_cli_rs","Codex"),
            ("claude-ai","Claude"), ("claude-code","Claude Code"), ("Claude Desktop","Claude Desktop"),
            ("remote-tools-bridge","Claude Desktop"),
            ("google-antigravity","Antigravity"), ("com.google.antigravity","Antigravity"),
            ("DeepSeek Harness","DSH"), ("@deepseek-ai/dsh-mcp-client","DSH"), ("com.deepseek.dsh","DSH"),
            ("Cursor","Cursor"), ("终端 4481","终端"), ("MCP 客户端","未识别客户端"),
            ("/Users/private/key","未识别客户端"), ("private@example.com","未识别客户端")
        ] {
            precondition(ControlClient.display(reported) == expected,reported)
        }
        precondition(ControlClient.display("mcp-client",title:"Antigravity") == "Antigravity")
        precondition(ControlClient.display("终端",hint:"Codex") == "Codex")
        precondition(ControlClient.display("MCP 客户端",hint:"Codex") { "DSH" } == "DSH")
        precondition(ControlClient.display("claude-code",hint:"Codex") { "DSH" } == "Claude Code")
        let labeled = ControlClient.identify(-1,["clientID":"test","clientName":"mcp-client",
                                              "clientTitle":"deepseek harness","clientHint":"Codex"])
        precondition(labeled["clientName"] as? String=="DSH" && labeled["clientID"] as? String=="test")
        precondition(labeled["clientTitle"] == nil && labeled["clientHint"] == nil)
        print("OK: client source labels, aliases, title, process, terminal hint and privacy")
        let external = ControlClient.identify(-1,["clientID":"other","clientName":"输入恢复检查","_inputCheck":true])
        precondition(external["_inputCheck"] == nil && external["clientName"] as? String == "未识别客户端")
        let direct = PreviewClient(name:"直接操作 · ChatGPT",phase:"running")
        precondition(direct.direct && direct.displayName == "ChatGPT" && direct.mode == "直接操作")
        precondition(direct.modeTitle == "直接操作 · ChatGPT · 操作中")
        precondition(PreviewClient(name:"codex-mcp-client",phase:"running").modeTitle == "工具调用 · Codex · 操作中")
        let spoofed = ControlClient.identify(-1,["clientID":"x","clientName":"直接操作 · 伪造","_directControl":true])
        precondition(spoofed["clientName"] as? String == "未识别客户端")
        precondition(spoofed["_directControl"] == nil)
        let forgedTool = ControlClient.identify(-1,["clientID":"other","clientName":"Codex","_directControl":true])
        precondition(forgedTool["_directControl"] == nil)
        for (code, flags, text, expected) in [
            (UInt16(4), NSEvent.ModifierFlags.shift, "H", "H"),
            (0, .command, "a", "cmd+a"), (51, [], "\u{7f}", "backspace")
        ] {
            guard let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,
                timestamp:0,windowNumber:0,context:nil,characters:text,charactersIgnoringModifiers:text,
                isARepeat:false,keyCode:code) else { fatalError("Cannot construct key event") }
            precondition(PreviewCanvas.keyName(event) == expected,expected)
        }
        print("OK: direct control labels, untrusted prefix and key names")
        let statusMenu = NSMenu()
        statusMenu.autoenablesItems = false
        var statusRows = DeviceStatusRows()
        let offline = ["服务已启动","iPhone · 空闲","iPad · 空闲"]
        statusRows.update(offline,in:statusMenu)
        let divider = NSMenuItem.separator()
        statusMenu.addItem(divider)
        let action = statusMenu.addItem(withTitle:"设备",action:nil,keyEquivalent:"")
        let submenu = NSMenu()
        action.submenu = submenu
        let online = ["当前设备 · iPad","USB 已连接 · 输入已连接","iPhone · 空闲","iPad · " + direct.modeTitle]
        for titles in [online, offline, ["等待设备服务"], online, online] {
            statusRows.update(titles,in:statusMenu)
            let rows = statusMenu.items.prefix(titles.count)
            precondition(rows.map(\.title) == titles && rows.allSatisfy { !$0.isEnabled })
            precondition(statusMenu.items.count == titles.count+2 && statusMenu.items[titles.count] === divider)
            precondition(statusMenu.items.last === action && action.submenu === submenu)
        }
        print("OK: menu status grows and shrinks on connection changes without replacing the device submenu")
        let checks = DeviceArbiter(idleSeconds:5,transactionSeconds:2,quantumSeconds:0)
        let internalCaller = try DeviceCaller(["clientID":"check","clientName":"输入恢复检查","_inputCheck":true])
        let testTurn = try checks.acquire("ipad",caller:internalCaller)
        let verifying = try activity(checks)
        precondition(verifying.clients["ipad"]?.title == "输入自检中")
        precondition(checks.ownership("ipad")["owner"] == nil && checks.ownership("ipad")["checkingInput"] as? Bool == true)
        checks.finish(testTurn,keep:true)
        let holding = try activity(checks)
        precondition(holding.clients["ipad"]?.phase == "checking")
        checks.finish(try checks.continueTurn(testTurn.id,device:"ipad",caller:internalCaller))
        let checked = try activity(checks)
        precondition(checked.clients.isEmpty && checks.ownership("ipad").isEmpty)
        let manual = try checks.acquire("ipad",caller:DeviceCaller(["clientID":"next","clientName":"Codex"]),deadline:0)
        checks.finish(manual)
        print("OK: verified app recovery separate from owners, no lingering lease, prompt handoff")
        // With no competing request the preview keeps its reservation until it explicitly ends.
        var directClock = 0.0
        let handoff = DeviceArbiter(uptime:{ directClock })
        let previewCaller = try DeviceCaller(["clientID":"private-session-preview","clientName":"直接操作 · ChatGPT",
                                              "_directControl":true])
        let toolCaller = try DeviceCaller(forgedTool)
        let burst = try handoff.acquire("ipad",caller:previewCaller)
        handoff.noteDirect("ipad",held:false)
        handoff.finish(burst,keep:true)
        directClock = 2.3
        let beforeIdle = try activity(handoff)
        precondition(beforeIdle.clients["ipad"] == PreviewClient(name:previewCaller.name,phase:"reserved"))
        directClock = 2.4
        handoff.finish(try handoff.continueTurn(burst.id,device:"ipad",caller:previewCaller))
        let completed = try activity(handoff)
        precondition(handoff.ownership("ipad").isEmpty && completed.clients["ipad"] == nil)
        precondition(completed.displayClient(for:"ipad")?.modeTitle == "直接操作 · ChatGPT · 等待下一步")
        directClock = 3
        let nextTool = try handoff.acquire("ipad",caller:toolCaller,deadline:0)
        let transferred = try activity(handoff)
        precondition(transferred.displayClient(for:"ipad")?.modeTitle == "工具调用 · Codex · 操作中")
        handoff.finish(nextTool,keep:true)
        handoff.finish(try handoff.continueTurn(nextTool.id,device:"ipad",caller:toolCaller))
        precondition(handoff.ownership("ipad")["idleTimeoutMs"] as? Int == 4000)
        print("OK: direct input releases on end, display history stays, tool transactions retain their lease")
        let arbiter = DeviceArbiter(idleSeconds:0.75,transactionSeconds:1,quantumSeconds:0)
        let a = try DeviceCaller(["clientName":"codex-mcp-client","clientID":"private-session-A"])
        let b = try DeviceCaller(["clientName":"Claude Desktop","clientID":"private-session-B"])
        let turn = try arbiter.acquire("ipad",caller:a)
        let released = DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            let queued = try! arbiter.acquire("iphone",caller:b,deadline:3)
            arbiter.finish(queued,retainLease:false)
            released.signal()
        }
        for _ in 0..<60 {
            if try activity(arbiter).clients["iphone"]?.phase == "queued" { break }
            Thread.sleep(forTimeInterval:0.01)
        }
        let both = try activity(arbiter)
        precondition(both.clients["ipad"]?.title == "Codex · 操作中")
        precondition(both.clients["iphone"]?.title == "Claude Desktop · 排队中")
        arbiter.finish(turn,keep:true)
        let reserved = try activity(arbiter)
        precondition(reserved.clients["ipad"]?.phase == "reserved")
        arbiter.finish(try arbiter.continueTurn(turn.id,device:"ipad",caller:a))
        precondition(released.wait(timeout:.now()+2) == .success)
        let recent = try activity(arbiter)
        precondition(recent.clients["ipad"]?.phase == "recent" && recent.clients["iphone"] == nil)
        Thread.sleep(forTimeInterval:0.8)
        let idle = try activity(arbiter)
        precondition(idle.clients.isEmpty)
        let more = try arbiter.acquire("iphone",caller:b)
        _ = try arbiter.setPaused(true)
        let draining = try activity(arbiter)
        precondition(draining.paused && draining.draining)
        arbiter.finish(more)
        let paused = try activity(arbiter)
        precondition(paused.paused && paused.clients.isEmpty && !paused.draining)
        print("OK: running, queued, reserved, recent, expiry, pause, no session identifiers")

        let view = PreviewWindow(path:"test-no-socket")
        let window = view.window
        let root = window.contentView!
        let arguments = CommandLine.arguments
        var image: CGImage?
        if arguments.count > 2 {
            let url = URL(fileURLWithPath:arguments[2])
            let source = CGImageSourceCreateWithURL(url as CFURL,nil)!
            image = CGImageSourceCreateImageAtIndex(source,0,nil)!
        }
        func apply(_ activity: PreviewActivity, id: String = "ipad") throws {
            let devices: [Object] = [
                ["id":"ipad","type":"ipad","name":"iPad","paired":true,"wired":true,"active":true,"calibrated":true],
                ["id":"iphone","type":"iphone","name":"iPhone","paired":true,"wired":true,"active":false,"calibrated":true]
            ]
            let values: Object = ["devices":devices,"deviceID":id,"activeHost":id,"epoch":"test","state":"ready",
                                  "width":image?.width ?? 2420,"height":image?.height ?? 1668,"sessionRunning":true]
            let data = try JSONSerialization.data(withJSONObject:values)
            let base = try JSONDecoder().decode(PreviewPacket.self,from:data)
            let packet = PreviewPacket(deviceID:id,name:id,owner:nil,devices:base.devices,activity:activity,
                                       activeHost:id,epoch:id,state:"ready",message:nil,sessionRunning:true,
                                       width:base.width,height:base.height,sequence:nil,capturedAt:nil,action:nil,data:nil)
            view.apply(PreviewUpdate(packet:packet,image:image))
        }
        func draw(_ name: String) throws {
            window.layoutIfNeeded()
            root.layoutSubtreeIfNeeded()
            let rect = root.bounds
            let bmp = root.bitmapImageRepForCachingDisplay(in:rect)!
            root.cacheDisplay(in:rect,to:bmp)
            let output = URL(fileURLWithPath:arguments[1]).appendingPathComponent(name+".png")
            try bmp.representation(using:.png,properties:[:])!.write(to:output)
            print(name,rect.size,view.canvas.frame.size)
            precondition(view.canvas.frame.width > 490)
        }
        try apply(both)
        func labels(_ view: NSView) -> [String] {
            let value = (view as? NSTextField).map { [$0.stringValue] } ?? []
            return value + view.subviews.flatMap(labels)
        }
        let busyLabels = labels(view.sidebar)
        precondition(busyLabels.contains("Codex") && busyLabels.contains("操作中") &&
                     busyLabels.contains(where: { $0.contains("Claude Desktop") }))
        precondition(!busyLabels.contains("应用") && !busyLabels.contains("控制与录屏"))
        let record = descendants(root).compactMap { $0 as? NSButton }.first { $0.title == "录屏" }!
        precondition(!record.isEnabled && !record.isDescendant(of:view.sidebar))
        var actions: [PreviewWindow.RecordingAction] = []
        view.onRecordingAction = { actions.append($0) }
        view.updateRecording(device:nil,elapsed:"",cropped:false,ready:true,busy:false)
        precondition(record.isEnabled && record.title == "录屏")
        try draw("console")
        // Advance a monotonic clock, including writes too brief for the preview to sample.
        var clock = 100.0
        let sessions = DeviceArbiter(uptime:{ clock })
        let claude = try DeviceCaller(ControlClient.identify(-1,["clientID":"private-session-C",
                                                           "clientName":"remote-tools-bridge"]))
        func expectWaiting() throws {
            try apply(activity(sessions))
            let text = labels(view.sidebar)
            precondition(text.contains("Claude Desktop") && text.contains("控制客户端   Claude Desktop"))
            precondition(text.contains("等待下一步") && labels(root).contains("Claude Desktop · 等待下一步"))
        }
        sessions.finish(try sessions.acquire("ipad",caller:claude))
        try expectWaiting()
        precondition(sessions.ownership("ipad")["idleTimeoutMs"] as? Int == 4000)
        clock += 3
        do {
            _ = try sessions.acquire("ipad",caller:a,deadline:0)
            fatalError("Lease lost early")
        } catch let e as ServiceError { precondition(e.code == "device_busy") }
        clock += 17
        precondition(sessions.ownership("ipad").isEmpty)
        try expectWaiting()
        let middle = try activity(sessions)
        precondition(middle.clients.isEmpty && middle.displayClient(for:"iphone") == nil)
        try draw("waiting")
        clock += 20
        try expectWaiting()
        sessions.finish(try sessions.acquire("ipad",caller:claude,deadline:0))
        clock += 4
        try expectWaiting()
        let takeover = try sessions.acquire("ipad",caller:a,deadline:0)
        try apply(activity(sessions))
        let changed = labels(view.sidebar)
        precondition(changed.contains("Codex") && changed.contains("控制客户端   Codex") &&
                     changed.contains("操作中") && !changed.contains("Claude Desktop"))
        sessions.finish(takeover)
        clock += 119
        let waiting = try activity(sessions)
        precondition(waiting.displayClient(for:"ipad")?.title == "Codex · 等待下一步")
        clock += 1
        let expired = try activity(sessions)
        try apply(expired)
        precondition(expired.displayClient(for:"ipad") == nil && labels(view.sidebar).contains("控制客户端   —"))
        let short = DeviceArbiter(displaySeconds:8,uptime:{ clock })
        short.finish(try short.acquire("ipad",caller:claude))
        clock += 5
        short.finish(try short.acquire("ipad",caller:internalCaller))
        let afterRecovery = try activity(short)
        precondition(afterRecovery.displayClient(for:"ipad")?.displayName == "Claude Desktop")
        clock += 3
        let timedOut = try activity(short)
        precondition(timedOut.displayClient(for:"ipad") == nil)
        short.finish(try short.acquire("ipad",caller:claude))
        _ = try short.setPaused(true)
        _ = try short.setPaused(false)
        let resumed = try activity(short)
        precondition(resumed.displayClient(for:"ipad") == nil)
        print("OK: 40 s between writes, 4 s lease, immediate handoff, 120 s display, expiry, self-check and pause")
        try apply(both)
        try apply(verifying)
        let checkLabels = labels(view.sidebar)
        precondition(checkLabels.contains("输入自检中") && checkLabels.contains("最近操作   Codex"))
        precondition(!checkLabels.contains(where: { $0.contains("输入恢复检查") || $0.contains("未识别客户端") }))
        try draw("input-check")
        try apply(checked)
        let afterCheck = labels(view.sidebar)
        precondition(afterCheck.contains("最近操作   Codex") && !afterCheck.contains("输入自检中"))
        try draw("after-check")
        for (id,source) in [("Codex","codex-mcp-client"),("Claude","claude-code"),
                            ("Antigravity","google-antigravity"),("DSH","@deepseek-ai/dsh-mcp-client")] {
            let other = DeviceArbiter(idleSeconds:1,transactionSeconds:3,quantumSeconds:0)
            let caller = try DeviceCaller(ControlClient.identify(-1,["clientName":source,"clientID":"test-"+id]))
            let active = try other.acquire("ipad",caller:caller)
            try apply(activity(other))
            let display = id == "Claude" ? "Claude Code" : id
            precondition(labels(view.sidebar).contains(display))
            precondition(labels(view.sidebar).contains("控制客户端   " + display))
            precondition(labels(root).contains(display + " · 操作中"))
            try draw("client-" + id)
            other.finish(active)
        }
        try apply(both)
        record.performClick(nil)
        precondition(actions == [.start("ipad")])
        view.updateRecording(device:nil,elapsed:"",cropped:false,ready:true,busy:true,starting:true)
        precondition(record.title == "准备录屏…" && !record.isEnabled)
        view.updateRecording(device:nil,elapsed:"",cropped:false,ready:true,busy:true)
        precondition(!record.isEnabled)
        view.updateRecording(device:"ipad",elapsed:"00:12",cropped:false,ready:true,busy:false)
        window.setContentSize(NSSize(width:824,height:410))
        try apply(paused,id:"iphone")
        try draw("small")
        precondition(record.isEnabled && record.title == "停止 00:12")
        record.performClick(nil)
        precondition(actions == [.start("ipad"),.stop])
        view.updateRecording(device:nil,elapsed:"",cropped:true,ready:true,busy:false)
        precondition(record.title.contains("裁切"))
        record.performClick(nil)
        precondition(actions.last == .start("iphone"))
        view.updateRecording(device:nil,elapsed:"",cropped:false,ready:true,busy:false)
        print("OK: toolbar start, busy, status, stop after switching, explicit crop, iPhone start")
        func descendants(_ node: NSView) -> [NSView] {
            node.subviews + node.subviews.flatMap(descendants)
        }
        let controls = descendants(view.sidebar)
        let buttons = controls.compactMap { $0 as? NSButton }
        let scroll = controls.compactMap { $0 as? NSScrollView }.first!
        func button(_ label: String) -> NSButton {
            guard let button = buttons.first(where:{ $0.toolTip?.hasPrefix(label) == true }) else {
                fatalError("Missing: "+label)
            }
            return button
        }
        var added = false
        var chosen: [String] = []
        view.sidebar.addDevice = { added = true }
        view.sidebar.choose = { id in chosen.append(id ?? "follow") }
        button("iPad").performClick(nil)
        button("iPhone").performClick(nil)
        button("跟随当前设备").performClick(nil)
        precondition(chosen == ["ipad","iphone","follow"])
        button("添加设备").performClick(nil)
        precondition(added)
        precondition(!buttons.contains { $0.toolTip?.contains("录屏") == true || $0.toolTip?.contains("退出应用") == true })
        if let bottom = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == "画面" }) {
            bottom.scrollToVisible(bottom.bounds)
            window.layoutIfNeeded()
            precondition(bottom.visibleRect.height > 1)
        }
        scroll.contentView.scroll(to:.zero)
        print("OK: toggling devices, follow mode, scroll, add device, client label and menu-only controls")
        view.toggleSidebar()
        try apply(idle)
        try draw("hidden")
        let wide = view.canvas.frame.width
        view.toggleSidebar()
        try apply(recent)
        let last = labels(view.sidebar)
        precondition(last.contains("等待下一步") && last.contains("Codex"))
        view.updateRecording(device:"ipad",elapsed:"00:21",cropped:false,ready:true,busy:false)
        window.appearance = NSAppearance(named:.darkAqua)
        window.setContentSize(NSSize(width:824,height:674))
        try draw("dark")
        precondition(wide > view.canvas.frame.width + 240)
        if image == nil {
            image = CGContext(data:nil,width:1206,height:2622,bitsPerComponent:8,bytesPerRow:0,
                              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()
        }
        try apply(idle,id:"iphone")
        view.setDirect(true)
        try draw("nav-compact")
        let nav = descendants(root).compactMap { $0 as? NSButton }.filter { ["返回","主屏幕","多任务"].contains($0.title) }
        precondition(nav.count == 3 && view.modes.isHidden && nav.allSatisfy { $0.isEnabled })
        precondition(nav.allSatisfy { !$0.isHiddenOrHasHiddenAncestor && $0.imagePosition == .imageOnly && $0.frame.width >= 28 })
        window.setContentSize(NSSize(width:1120,height:706))
        try apply(idle,id:"iphone")
        try draw("nav-wide")
        precondition(nav.allSatisfy { $0.imagePosition == .imageLeading && $0.frame.width > 45 })
        try apply(paused)
        precondition(nav.allSatisfy { !$0.isEnabled })
        view.setDirect(false)
        precondition(!view.modes.isHidden && view.modes.isEnabled && view.canvas.direct == nil)
        print("OK: console, compact, hidden sidebar and dark appearance")
        try checkDirectYield(preview:previewCaller,tool:toolCaller)
    }
}
