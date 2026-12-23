import Foundation
import CoreGraphics
import CoreVideo
import Darwin

extension PreviewFeed: @unchecked Sendable {}

@main enum ConsoleStreamTests {
    static func testPhoneNotificationCenter() {
        func picture(bar: Bool = true, shortcuts: Int = 2, inverted: Bool = false,
                     landscape: Bool = false, offset: Int = 0) -> CGImage {
            let w = landscape ? 870 : 400, h = landscape ? 400 : 870
            let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                              space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
            func shade(_ value: CGFloat) { c.setFillColor(gray:inverted ? 1-value : value,alpha:1) }
            shade(0.08)
            c.fill(CGRect(x:0,y:0,width:w,height:h))
            if bar {
                shade(1)
                c.fill(CGRect(x:128,y:8,width:144,height:5))
            }
            for x in [75,325].prefix(shortcuts) {
                shade(0.30)
                c.fillEllipse(in:CGRect(x:x-29,y:50+offset,width:58,height:58))
                shade(1)
                c.fill(CGRect(x:x-6,y:69+offset,width:12,height:20))
            }
            return c.makeImage()!
        }
        precondition(PhoneNotificationCenter.isVisible(in:picture()))
        precondition(PhoneNotificationCenter.isVisible(in:picture(inverted:true)))
        precondition(!PhoneNotificationCenter.isVisible(in:picture(bar:false)))
        precondition(!PhoneNotificationCenter.isVisible(in:picture(shortcuts:0)))
        precondition(!PhoneNotificationCenter.isVisible(in:picture(shortcuts:1)))
        precondition(!PhoneNotificationCenter.isVisible(in:picture(landscape:true)))
        precondition(!PhoneNotificationCenter.isVisible(in:picture(offset:50)))
        print("OK: iPhone notification cover, light/dark indicator, ordinary app, missing or shifted shortcuts, landscape")
    }

    static func testPhoneCards() {
        // Synthetic grayscale controls only. Never keep screenshots from a user's phone.
        func picture(leading: Int, trailing: Int, icon: Bool, toolbar: Bool = false, landscape: Bool = false) -> CGImage {
            let w = landscape ? 522 : 240, h = landscape ? 240 : 522
            let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                              space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)!
            func box(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ white: CGFloat) {
                c.setFillColor(gray:white,alpha:1)
                c.fill(CGRect(x:x,y:h-y-height,width:width,height:height))
            }
            box(0,0,w,h,0.4)
            box(leading,76,trailing-leading,358,1)
            if icon { box(leading+13,58,12,12,0.9) }
            if toolbar { box(10,14,48,9,1) }
            return c.makeImage()!
        }
        for (left,right) in [(54,183),(38,202)] {
            let image = picture(leading:left,trailing:right,icon:true)
            guard let cards = PhoneAppCards.detect(image) else { fatalError("No phone card in fixture") }
            let loc = cards.selection(width:1206,height:2622)
            precondition((560...630).contains(loc.x) && (720...910).contains(loc.y))
            precondition(PhoneAppCards.detect(picture(leading:left,trailing:right,icon:false)) == nil)
            precondition(PhoneAppCards.detect(picture(leading:left,trailing:right,icon:true,toolbar:true)) == nil)
            precondition(PhoneAppCards.detect(picture(leading:left,trailing:right,icon:true,landscape:true)) == nil)
        }
        precondition(PhoneAppCards.detect(picture(leading:5,trailing:232,icon:true)) == nil)
        print("OK: phone switcher, SpringBoard, missing icon, ordinary app chrome, rotation and shifted card")
    }

    static func testNavigation() throws {
        for (w,h) in [(2420,1668),(1668,2420),(1206,2622),(2622,1206)] {
            for right in [false,true] {
                let args = try IPadDaemon.appSwipe(width:w,height:h,right:right)
                let x = args["x"] as! Int, end = args["toX"] as! Int, y = args["y"] as! Int
                precondition((0..<w).contains(x) && (0..<w).contains(end) && ((end > x) == right))
                precondition(y == args["toY"] as? Int && y > h * 97 / 100 && y < h)
            }
        }
        precondition((try? AppSwitcherRoute(hasHomeButton:nil).requireGesture()) == nil)
        precondition((try? AppSwitcherRoute(hasHomeButton:true).requireGesture()) == nil)
        try AppSwitcherRoute(hasHomeButton:false).requireGesture()
        var packets: [[UInt8]] = []
        try performHIDAction(.doubleHome,["targetHost":"iphone"],caps:false,timing:.standard) { packets.append($0) }
        precondition(packets == [[0xa1,5,1],[0xa1,5,0],[0xa1,5,1],[0xa1,5,0]])
        packets.removeAll()
        do {
            try performHIDAction(.doubleHome,["targetHost":"ipad"],caps:false,timing:.standard) { packets.append($0) }
            fatalError("phone-only report on wrong host")
        } catch { precondition(packets.isEmpty) }
        do {
            try DeviceService.validate("double_home",[:],host:.iphone)
            fatalError("internal action exposed as tool")
        } catch {}
        print("OK: recent app directions, hardware checks, paired consumer Home reports, private action")
    }

    static func testPadNavigation() throws {
        precondition(ClassicHIDDescriptor.canWriteHome(publishedBytes:ClassicHIDDescriptor.active.count))
        precondition(!ClassicHIDDescriptor.canWriteHome(publishedBytes:nil))
        precondition(!ClassicHIDDescriptor.canWriteHome(publishedBytes:ClassicHIDDescriptor.active.count-1))
        let home: [[UInt8]] = [[0xa1,5,1],[0xa1,5,0]]
        let quick = InputTiming(downMs:0,upMs:0,clickMs:0)
        for (name,expected) in [("home",home),("switcher",home + home)] {
            var sent: [[UInt8]] = []
            try performHIDAction(.padNavigation,["targetHost":"ipad","action":name],caps:false,timing:quick) { sent.append($0) }
            precondition(sent == expected)
        }
        var interrupted: [[UInt8]] = []
        do {
            try performHIDAction(.padNavigation,["targetHost":"ipad","action":"switcher"],caps:false,timing:quick) {
                interrupted.append($0)
                if interrupted.count == 2 { throw ServiceError("input_interrupted","fixture") }
            }
            fatalError("Expected failed release")
        } catch {
            // Re-send only the neutral state on this link. Never send a second press.
            precondition(interrupted == home + [home[1]])
        }
        for (device,name) in [("iphone","home"),("iphone","switcher"),("ipad","back"),("","home")] {
            do {
                try performHIDAction(.padNavigation,["targetHost":device,"action":name],caps:false,timing:quick) { _ in
                    fatalError("Unexpected Home report")
                }
                fatalError("Missing target/action check")
            } catch {}
        }
        for host in [InputHost.ipad,.iphone] {
            do {
                try DeviceService.validate(InputAction.padNavigation.rawValue,[:],host:host)
                fatalError("Internal iPad navigation exposed as tool")
            } catch {}
        }
        precondition(InputAction.padNavigation.directOnly && InputAction.doubleHome.directOnly)
        final class Link: InputBackend {
            var status: Object { [:] }
            var failure: String?
            var calls = 0
            func perform(_ action: InputAction, arguments: Object) throws {
                precondition(action == .padNavigation && arguments["action"] as? String == "switcher")
                calls += 1
                if let failure { throw ServiceError(failure,"fixture") }
            }
        }
        let link = Link()
        let sent = try IPadDaemon.sendPadSwitcher(via:link)
        precondition(sent)
        for code in ["unknown_op","home_report_unavailable"] {
            link.failure = code
            let sent = try IPadDaemon.sendPadSwitcher(via:link)
            precondition(!sent)
        }
        for code in ["input_response","unsupported_action","input_interrupted","input_not_sent"] {
            link.failure = code
            do {
                _ = try IPadDaemon.sendPadSwitcher(via:link)
                fatalError("Unsafe fallback")
            } catch let error as ServiceError { precondition(error.code == code) }
        }
        precondition(link.calls == 7)
        print("OK: iPad Home reports, pre-write fallback only, no repeat, no iPhone or tool access")
    }

    static func testDirectPadHome() throws {
        // Exercise the same navigation entry point as the button and edge
        // gesture. An idle test screen supplies no evidence for a second key.
        final class Link: InputBackend {
            var status: Object { [:] }
            var actions: [InputAction] = []
            var reports: [[UInt8]] = []
            var interrupted = false
            func perform(_ action: InputAction, arguments: Object) throws {
                actions.append(action)
                if interrupted { throw ServiceError("input_interrupted","fixture") }
                try performHIDAction(action,arguments,caps:false,timing:.standard) { reports.append($0) }
            }
        }
        let display = LiveScreen(), link = Link()
        let engine = IPadDaemon(screen:display,backend:link,host:.ipad,preview:PreviewFeed(ipad:display))
        try engine.navigate("home",width:2420,height:1668)
        let shortcut = try KeyStroke.chord("cmd+h")
        precondition(link.actions == [.home] && link.reports == [shortcut.pressed,KeyStroke.released])
        link.interrupted = true
        do {
            try engine.navigate("home",width:1668,height:2420)
            fatalError("Expected interrupted Home")
        } catch let error as ServiceError { precondition(error.code == "input_interrupted") }
        precondition(link.actions == [.home,.home] && link.reports.count == 2)
        print("OK: direct iPad Home sends Cmd-H once, no consumer Home or retry on interruption")
        func word(_ text: String, _ y: Int) -> ScreenWord { ScreenWord(["text":text,"x":50,"y":y,"width":200,"height":40])! }
        precondition(IPadDaemon.phoneSpotlight([word("Top Hit",232)],height:2622))
        precondition(IPadDaemon.phoneSpotlight([word("Siri 建议",232)],height:2622))
        precondition(!IPadDaemon.phoneSpotlight([word("Siri Suggestions",900),word("Settings",232)],height:2622))
        print("OK: iPhone Home tells Spotlight from Safari suggestions and widgets")
    }

    static func testPhoneDrag() throws {
        let screen: Object = ["screenWidth":1206,"screenHeight":2622,"targetHost":"iphone"]
        func reports(_ action: InputAction, _ fields: Object) throws -> [[UInt8]] {
            var result = [[UInt8]]()
            try performHIDAction(action,screen.merging(fields) { _, new in new },caps:false,timing:.standard) {
                result.append($0)
            }
            return result
        }
        func x(_ packet: [UInt8]) -> Int { Int(packet[3]) + 256 * Int(packet[4]) }
        func checkDrag(_ packets: [[UInt8]], _ start: Int, _ end: Int) {
            precondition(packets.allSatisfy { $0.count == 7 && $0[0] == 0xa1 && $0[1] == 3 })
            precondition(packets[0][2] == 0 && packets.suffix(2).allSatisfy { $0[2] == 0 })
            precondition(packets.last == packets[packets.count-2])
            precondition(packets.dropFirst().dropLast(2).allSatisfy { $0[2] == 1 })
            precondition(x(packets[0]) == Int((Double(start)*32767/1205).rounded()))
            precondition(x(packets.last!) == Int((Double(end)*32767/1205).rounded()))
            precondition(zip(packets,packets.dropFirst()).allSatisfy { a,b in
                (x(b)-x(a)) * (end-start) >= 0 && a.suffix(2) == b.suffix(2)
            })
        }
        func swipe(_ a: Int, _ b: Int) -> Object {
            ["x":a,"y":2060,"toX":b,"toY":2060,"duration":300]
        }
        for (a,b) in [(977,218),(218,977)] {
            let phone = try reports(.drag,swipe(a,b))
            checkDrag(phone,a,b)
            precondition(phone.count >= 24)
            // First motion on an iPhone must not skip a large part of the swipe.
            for (u,v) in zip(phone.dropFirst(),phone.dropFirst(2)).prefix(10) {
                precondition(abs(x(u)-x(v)) <= 520)
            }
        }
        var args = swipe(977,218)
        args["targetHost"] = "ipad"
        let pad = try reports(.drag,args)
        checkDrag(pad,977,218)
        precondition(pad.count == 12)
        var pointer: Object = ["x":377,"y":2060,"buttons":1,"dragFrom":["x":218,"y":2060]]
        let live = try reports(.move,pointer)
        precondition(live.count > 1 && live.allSatisfy { $0[2] == 1 })
        pointer["dragFrom"] = ["x":218,"y":2060,"press":true] as Object
        let combined = try reports(.move,pointer)
        let down = try reports(.move,["x":218,"y":2060,"buttons":1])
        precondition(combined == down + live)
        var partial = [[UInt8]]()
        do {
            try performHIDAction(.move,screen.merging(pointer) { _,v in v },caps:false,timing:.standard) { packet in
                if partial.count == 3 && packet[2] == 1 { throw ServiceError("input_write","fixture") }
                partial.append(packet)
            }
            fatalError("Expected an interrupted combined press")
        } catch {
            precondition(partial.map { $0[2] } == [1,1,1,0])
            precondition(partial[2].suffix(4) == partial[3].suffix(4))
        }
        pointer["buttons"] = 0
        let up = try reports(.move,pointer)
        precondition(up.count == 1 && up[0][2] == 0 && x(up[0]) == x(live.last!))
        pointer["buttons"] = 1
        pointer["targetHost"] = "ipad"
        let ordinary = try reports(.move,pointer)
        precondition(ordinary == [live.last!])
        var releases = [[UInt8]]()
        try releaseHIDReports(lastAbsolute:live.last) { releases.append($0) }
        precondition(releases == [KeyStroke.released,[0xa1,2,0,0,0],up[0]])
        var interrupted = [[UInt8]]()
        do {
            try performHIDAction(.drag,screen.merging(swipe(977,218)) { _,v in v },caps:false,timing:.standard) { packet in
                if interrupted.count == 4 && packet[2] == 1 { throw ServiceError("input_write","fixture") }
                interrupted.append(packet)
            }
            fatalError("Expected an interrupted swipe")
        } catch {
            precondition(interrupted.map { $0[2] } == [0,1,1,1,0])
            precondition(interrupted[3].suffix(4) == interrupted[4].suffix(4))
        }
        print("OK: iPhone swipes, held pointer, neutral reports, interrupted write and unchanged iPad path")
    }

    static func testWheelNotch() throws {
        for dy in [-18,18] {
            var reports: [[UInt8]] = []
            try performHIDAction(.scroll,["screenWidth":2420,"screenHeight":1668,"x":1540,"y":1060,
                                          "dx":0,"dy":dy],caps:false,timing:.standard) { reports.append($0) }
            let half: [UInt8] = [0xa1,4,UInt8(bitPattern:Int8(-dy / 2)),0]
            precondition(reports.count == 3 && reports[0].starts(with:[0xa1,3,0]))
            precondition(reports[1] == half && reports[2] == half)
        }
        print("OK: first wheel notch in either direction positions the pointer and sends both half-deltas")
    }

    static func testPreviewRate() throws {
        let arbiter = DeviceArbiter()
        func rates(_ host: InputHost = .ipad, id: String? = "pad", native: Bool = true, mode: String = "live",
                   display: Bool = false) -> ClosedRange<Int> {
            PreviewFeed.frameRates(native:native,mode:mode,host:host,id:id,activity:arbiter.previewActivity(),displayRate:display)
        }
        let normal = 12...12, direct = 60...90
        precondition(rates() == normal)
        precondition(rates(display:true) == direct && rates(.iphone,id:"phone",display:true) == direct)
        precondition(rates(.iphone,id:"phone",native:false,display:true) == normal)
        precondition(rates(.iphone,id:"phone",mode:"activity",display:true) == normal)
        precondition(rates(native:false,display:true) == normal && rates(mode:"activity",display:true) == normal)
        let preview = try DeviceCaller(["clientID":"preview","clientName":"直接操作","_directControl":true])
        let turn = try arbiter.acquire("pad",caller:preview)
        precondition(rates() == direct && rates(.iphone,id:"phone") == normal && rates(id:"other") == normal)
        precondition(rates(native:false) == normal && rates(mode:"activity") == normal && rates(id:nil) == normal)
        arbiter.finish(turn,keep:true)
        precondition(rates() == direct)
        arbiter.finish(turn)
        precondition(rates() == normal)
        let phone = try arbiter.acquire("phone",caller:preview)
        precondition(rates(.iphone,id:"phone") == direct && rates() == normal)
        arbiter.finish(phone,keep:true)
        precondition(rates(.iphone,id:"phone") == direct && rates(.iphone,id:"other") == normal)
        arbiter.finish(phone)
        precondition(rates(.iphone,id:"phone") == normal)
        let displayOnly = try DeviceCaller(["clientID":"tool","clientName":"直接操作"])
        let tool = try arbiter.acquire("pad",caller:displayOnly)
        precondition(rates() == normal)
        arbiter.finish(tool,retainLease:false)
        let paused = try arbiter.acquire("pad",caller:preview)
        _ = try arbiter.setPaused(true)
        precondition(rates() == normal && rates(display:true) == normal)
        precondition(rates(.iphone,id:"phone",display:true) == normal)
        arbiter.finish(paused)
        let frame = PreviewFeed.nextInteractiveSample(after:10, sentImage:true)
        precondition(frame.lowerBound == 10 + 1.0/90 && frame.upperBound == 10 + 1.0/60)
        precondition(frame.contains(10 + 1.0/75) && !frame.contains(10 + 1.0/120))
        // No send slot is consumed by a heartbeat. A late source frame can wake us immediately.
        let idle = PreviewFeed.nextInteractiveSample(after:frame.upperBound, sentImage:false)
        precondition(idle.lowerBound == frame.upperBound && idle.upperBound == frame.upperBound + 1.0/60)
        let late = PreviewFeed.nextInteractiveSample(after:frame.lowerBound + 0.001, sentImage:true, scheduled:frame.lowerBound)
        precondition(late.lowerBound == frame.lowerBound + 1.0/90)
        let stalled = PreviewFeed.nextInteractiveSample(after:11, sentImage:true, scheduled:frame.lowerBound)
        precondition(stalled.lowerBound == 11 + 1.0/90)
        let clock = PreviewClock()
        for duration in [0.001, -0.001, 0.002, 0.005] {
            let due = ProcessInfo.processInfo.systemUptime + duration
            clock.wait(until:due)
            precondition(ProcessInfo.processInfo.systemUptime >= due)
        }
        print("OK: 60–90 Hz iPad and iPhone live and direct, separate leases, 12 Hz on release or pause")
    }

    static func testNativeBuffers() {
        func make(_ w: Int, _ h: Int, _ type: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attrs = [kCVPixelBufferBytesPerRowAlignmentKey:128] as CFDictionary
            precondition(CVPixelBufferCreate(nil,w,h,type,attrs,&buffer) == kCVReturnSuccess)
            return buffer!
        }
        var storage = Data()
        let yuv = make(8,6,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        precondition(PreviewPixels(bgra:yuv,storage:&storage) == nil)
        let plain = make(5,3)
        precondition(PreviewPixels(bgra:plain,storage:&storage) == nil)
        // A 45 ms gap followed by three rapid callbacks used to lose the
        // middle frame at the next 90 Hz tick. Don't delay a reader already
        // behind by more than one frame, or mix formats across rotation.
        var burst = PreviewBurst()
        let middle = make(5,3), last = make(5,3)
        burst.replacing(middle,sequence:42,capturedAt:1.003,with:last,at:1.006)
        precondition(burst.next(after:41,now:1.010) == nil)
        burst.watch(through:1.017)
        burst.replacing(middle,sequence:42,capturedAt:1.003,with:last,at:1.006)
        let a = burst.next(after:41,now:1 + 1.0/90)
        precondition(a?.pixels === middle && a?.sequence == 42 && a?.capturedAt == 1.003)
        precondition(burst.next(after:41,now:1.012)?.pixels === middle)
        precondition(burst.next(after:40,now:1.012) == nil && burst.next(after:42,now:1.012) == nil)
        precondition(burst.next(after:41,now:1.015) == nil)
        precondition(burst.next(after:41,now:1.024,displayRate:true)?.pixels === middle)
        precondition(burst.next(after:41,now:1.026,displayRate:true) == nil)
        precondition(burst.next(after:40,now:1.019,displayRate:true) == nil)
        burst.replacing(last,sequence:43,capturedAt:1.006,with:plain,at:1.009)
        precondition(burst.next(after:41,now:1.010) == nil && burst.next(after:42,now:1.010)?.pixels === last)
        burst.replacing(plain,sequence:44,capturedAt:1.009,with:make(3,5),at:1.012)
        precondition(burst.next(after:43,now:1.013) == nil)
        burst.replacing(make(8,6),sequence:45,capturedAt:1.012,with:yuv,at:1.014)
        precondition(burst.next(after:44,now:1.015) == nil)
        burst.replacing(middle,sequence:46,capturedAt:1.016,with:last,at:1.019)
        precondition(burst.next(after:45,now:1.020) == nil)
        burst.watch(through:2.025)
        burst.replacing(middle,sequence:47,capturedAt:2,with:last,at:2.017)
        precondition(burst.next(after:46,now:2.019,displayRate:true)?.sequence == 47)
        precondition(burst.next(after:46,now:2.019) == nil)
        print("OK: one fresh burst frame, direct/display deadlines, independent readers, rotation and expiry")
        for (width,height) in [(5,3),(2420,1668),(1668,2420),(1206,2622),(2622,1206)] {
            let px = make(width,height)
            let stride = CVPixelBufferGetBytesPerRow(px)
            precondition(stride > width * 4)
            var retained: PreviewPixels?
            for (index,name) in [CGColorSpace.displayP3,CGColorSpace.sRGB].enumerated() {
                let space = CGColorSpace(name:name)!
                CVBufferSetAttachment(px,kCVImageBufferCGColorSpaceKey,space,.shouldPropagate)
                precondition(CVPixelBufferLockBaseAddress(px,[]) == kCVReturnSuccess)
                let base = CVPixelBufferGetBaseAddress(px)!
                memset(base,0xde,height*stride)
                var expected = Data(count:width*height*4)
                expected.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    for row in 0..<height {
                        let line = raw.baseAddress!.advanced(by:row*width*4)
                        memset(line,(Int32(row)+Int32(index))%213,width*4)
                        line.storeBytes(of:UInt32(0xff0a2211),as:UInt32.self)
                        line.storeBytes(of:UInt32(0xff812233),toByteOffset:(width-1)*4,as:UInt32.self)
                        memcpy(base.advanced(by:row*stride),line,width*4)
                    }
                }
                CVPixelBufferUnlockBaseAddress(px,[])
                let copy = PreviewPixels(bgra:px,storage:&storage)!
                precondition(copy.bytes == expected && copy.profile == space.copyICCData() as Data?)
                if let retained {
                    precondition(retained.bytes[4] == 0 && copy.bytes[4] == 1)
                    precondition(retained.profile != copy.profile)
                }
                retained = copy
            }
        }
        print("OK: exact iPad/iPhone BGRA, padding, rotation, profile changes, retained frames and format fallback")
    }

    static func testPixels() {
        func pipe() -> (Int32,Int32) {
            var pair = [Int32](repeating:-1,count:2)
            precondition(socketpair(AF_UNIX,SOCK_STREAM,0,&pair) == 0)
            return (pair[0],pair[1])
        }
        let space = CGColorSpace(name:CGColorSpace.displayP3)!
        for (width,height) in [(3,2),(2420,1668),(1206,2622)] {
            // Embedded newlines and distinct edge pixels exercise binary framing,
            // channel order, orientation, and frames larger than the old JSON cap.
            var data = Data(count:width*height*4)
            data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words = raw.bindMemory(to:UInt32.self)
                words.initialize(repeating:0xff0a7812)
                for row in 0..<height {
                    words[row*width] = 0xff003000 + UInt32(row)
                    words[(row+1)*width-1] = 0xff8300ab + UInt32(row)
                }
            }
            let source = PreviewPixels.image(width:width,height:height,bytes:data,profile:space.copyICCData() as Data?)!
            let frame = PreviewPixels(copying:source)!
            precondition(frame.bytes == data)
            let (rx,tx) = pipe()
            DispatchQueue.global().async {
                defer { close(tx) }
                let header: Object = ["activeHost":"ipad","epoch":"A","state":"ready","width":width,"height":height]
                precondition(PreviewFeed.write(header,pixels:frame,to:tx))
                precondition(PreviewFeed.write(header,pixels:nil,to:tx))
            }
            var count = 0
            _ = PreviewStream.receive(from:rx,native:true,pooled:true) { update in
                if count == 0 {
                    let image = update.image!
                    precondition(image.width == width && image.height == height && update.packet.data == nil)
                    precondition((image.dataProvider?.data as Data?) == data && update.packet.iccProfile == frame.profile)
                } else { precondition(update.image == nil && update.packet.bgraBytes == nil) }
                count += 1
            }
            close(rx)
            precondition(count == 2)
        }
        precondition(PreviewPixels.byteCount(width:Int.max,height:2) == nil)
        precondition(PreviewPixels.byteCount(width:8192,height:8192) == nil)
        for size in [-1,15,16,Int.max] {
            let (rx,tx) = pipe()
            precondition(LocalServer.write(["activeHost":"ipad","epoch":"B","state":"ready","width":2,"height":2,
                                             "bgraBytes":size],to:tx))
            precondition(LocalServer.write(Data(repeating:10,count:15),to:tx))
            close(tx)
            _ = PreviewStream.receive(from:rx,native:true) { _ in fatalError("Unexpected malformed frame") }
            close(rx)
        }
        let (rx,tx) = pipe()
        precondition(LocalServer.write(["ok":false,"error":["code":"preview_mode"]],to:tx))
        close(tx)
        let fallback = PreviewStream.receive(from:rx,native:true) { _ in fatalError("Expected version fallback") }
        close(rx)
        precondition(fallback == nil)
        print("OK: native BGRA socket frames, profile, both device sizes, truncated payloads, legacy negotiation")
    }

    static func testFrameIdentity() {
        typealias Size = WiredFrameCheck.Size
        let pad = Size(2420,1668), phone = Size(1206,2622)
        let check = WiredFrameCheck(own:[pad], others:[phone])
        precondition(!check.conflicts(width:1668,height:2420))
        precondition(!check.conflicts(width:2048,height:1536))
        precondition(check.conflicts(width:1206,height:2622))
        precondition(check.conflicts(width:2622,height:1206))
        precondition(WiredFrameCheck(own:[phone],others:[pad]).conflicts(width:2420,height:1668))
        precondition(!WiredFrameCheck(own:[pad],others:[pad]).conflicts(width:2420,height:1668))
        precondition(!WiredFrameCheck(others:[phone]).conflicts(width:1206,height:2622))
        print("OK: reject other registered frame sizes without identifying devices by size")
    }

    static func testDiscoveryRecovery() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("restarts-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:file) }
        var now = 1000.0, restarts = 0
        func process() -> DiscoveryRecovery {
            let next = DiscoveryRecovery(file:file) { now }
            next.restart = { restarts += 1 }
            return next
        }
        precondition(!DiscoveryRecovery(file:file) { now }.recover())
        let healthy = process()
        healthy.noteScreen()
        precondition(!healthy.recover() && restarts == 0)
        let stuck = process()
        precondition(stuck.recover() && stuck.recover() && restarts == 1)
        for expected in 2...3 { now += 30; precondition(process().recover() && restarts == expected) }
        now += 30
        precondition(!process().recover() && restarts == 3)
        now += 600
        precondition(process().recover() && restarts == 4)
        now = 5
        precondition(process().recover() && restarts == 5)
        print("OK: restart a capture service that never saw a screen, at most three times in ten minutes")
    }

    static func main() throws {
        setenv("DEVICEUSE_LANGUAGE","zh",1)
        try testDiscoveryRecovery()
        testFrameIdentity()
        testPhoneCards()
        testPhoneNotificationCenter()
        try testNavigation()
        try testPadNavigation()
        try testDirectPadHome()
        try testPhoneDrag()
        try testWheelNotch()
        try testPreviewRate()
        testNativeBuffers()
        testPixels()
        // Use a private socket pair and an idle screen. This never starts a capture or sends input.
        let controls = DeviceArbiter(idleSeconds:0.3)
        let display = LiveScreen()
        let feed = PreviewFeed(ipad:display)
        feed.select(.ipad,screen:display,deviceID:"testpad")
        precondition(feed.status["capture"] == nil && feed.status["liveImages"] as? UInt64 == 0)
        precondition(display.previewTiming == nil)
        feed.devicesForPreview = {
            ["devices":[["name":"iPad","id":"testpad","type":"ipad","paired":true,"wired":true] as Object]]
        }
        feed.activityForPreview = { controls.previewActivity() }
        var sockets = [Int32](repeating:-1,count:2)
        precondition(socketpair(AF_UNIX,SOCK_STREAM,0,&sockets) == 0)
        let from = sockets[0], to = sockets[1]
        var timeout = timeval(tv_sec:3,tv_usec:0)
        setsockopt(from,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
        let stopped = DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            try! feed.stream(to:to,args:["mode":"activity"])
            close(to)
            stopped.signal()
        }
        func packet() throws -> PreviewPacket {
            var data = Data()
            var byte: UInt8 = 0
            repeat {
                precondition(read(from,&byte,1) == 1)
                data.append(byte)
            } while byte != 10 && data.count < 4096
            let packet = try JSONDecoder().decode(PreviewPacket.self,from:data)
            precondition(packet.data == nil && packet.deviceID == "testpad" && packet.sessionRunning != true)
            return packet
        }
        let first = try packet()
        precondition(first.activity?.clients.isEmpty == true && first.devices?.count == 1)
        let start = ProcessInfo.processInfo.systemUptime
        let client = try DeviceCaller(["clientName":"codex-mcp-client","clientID":"test-client"])
        let turn = try controls.acquire("testpad",caller:client)
        let busy = try packet()
        let latency = ProcessInfo.processInfo.systemUptime - start
        precondition(busy.activity?.clients["testpad"]?.title == "Codex · 操作中" && busy.devices == nil)
        controls.finish(turn)
        let held = try packet()
        precondition(held.activity?.clients["testpad"]?.phase == "recent")
        var idle = held
        for _ in 0..<10 {
            idle = try packet()
            if idle.activity?.clients.isEmpty == true { break }
        }
        precondition(idle.activity?.clients.isEmpty == true && idle.owner == nil)
        precondition(idle.activity?.displayClient(for:"testpad")?.title == "Codex · 等待下一步")
        precondition(controls.ownership("testpad").isEmpty)
        let internalCaller = try DeviceCaller(["clientID":"app-check","clientName":"输入恢复检查","_inputCheck":true])
        let check = try controls.acquire("testpad",caller:internalCaller)
        let checking = try packet()
        precondition(checking.owner == nil && checking.activity?.clients["testpad"]?.phase == "checking")
        controls.finish(check)
        let released = try packet()
        precondition(released.owner == nil && released.activity?.clients.isEmpty == true)
        _ = try controls.setPaused(true)
        let paused = try packet()
        precondition(paused.activity?.paused == true && paused.activity?.displayClient(for:"testpad") == nil)
        close(from)
        precondition(stopped.wait(timeout:.now()+3) == .success)
        try MacDeviceTests.run()
        print("OK: preview socket, new owner before USB refresh, recent, idle, pause. Sample delay (ms)", Int(latency*1000))
    }
}
