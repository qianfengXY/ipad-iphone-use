import Foundation
import CoreGraphics

/// Apart from the disposable Safari tab, calibration uses only hardware-keyboard shortcuts.
final class CalibrationScreen {
    let screen: LiveScreen
    let input: InputBackend
    let host: InputHost
    let width: Int, height: Int
    let source: String
    private let gridToken = UInt16.random(in:1...UInt16.max)
    private var gridDiagnostic = "尚未识别标定页面"

    init(screen: LiveScreen, input: InputBackend, host: InputHost) throws {
        self.screen = screen; self.input = input; self.host = host
        let frame = try screen.scrollFrame()
        width = frame.image.width; height = frame.image.height; source = frame.source
    }

    func fail(_ message: String) -> ServiceError {
        ServiceError("calibration_required", message + " 请使用 deviceuse calibrate \(host.rawValue) 重验。")
    }

    private func stampedFrame() throws -> (image: CGImage, sequence: UInt64, capturedAt: Double, source: String) {
        let frame = try screen.scrollFrame()
        guard frame.source == source, frame.image.width == width, frame.image.height == height else {
            throw ServiceError("calibration_orientation_changed", "标定期间尺寸或画面来源变化，已停止。请在方向稳定后重试。")
        }
        return frame
    }

    private func frame() throws -> CGImage { try stampedFrame().image }

    func words() throws -> [ScreenWord] {
        try recognizeScreen(frame()).compactMap(ScreenWord.init)
    }

    private func key(_ key: String) throws {
        _ = try frame()
        try input.perform(.key, arguments:["key":key])
        _ = screen.waitUntilStable(minMs:250,maxMs:1000)
    }

    private func type(_ ascii: String) throws {
        _ = try frame()
        try input.perform(.type,arguments:["text":ascii])
        _ = screen.waitUntilStable(minMs:300,maxMs:1100)
    }

    private func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func samePage(_ old: [ScreenWord], _ new: [ScreenWord]) -> Bool {
        let relevant = old.filter { $0.centerY > height/15 && $0.centerY < height*19/20 && normalized($0.text).count >= 2 }
        let matches = relevant.filter { a in new.contains { b in
            normalized(a.text) == normalized(b.text) && abs(a.centerX-b.centerX) < width/22 && abs(a.centerY-b.centerY) < height/22
        } }
        // Browser tabs and system status can remain identical across unrelated foreground pages.
        let body = relevant.filter { $0.centerY > height/6 && $0.centerY < height*7/8 }
        let matchedBody = matches.filter { $0.centerY > height/6 && $0.centerY < height*7/8 }
        return !body.isEmpty && matchedBody.count >= min(2,body.count) &&
            matchedBody.count * 2 >= body.count && matches.count >= min(3,relevant.count)
    }

    enum Restoration { case unchanged, shifted, unknown }

    static func restoredLayout(_ old: [ScreenWord], _ new: [ScreenWord], width: Int, height: Int) -> Restoration {
        func label(_ value: ScreenWord) -> String { value.text.lowercased().filter { $0.isLetter || $0.isNumber } }
        // A toolbar and a tab strip are shared by unrelated pages. Compare unique body landmarks.
        let body = old.filter { $0.centerY > height/6 && $0.centerY < height*19/20 && label($0).count >= 2 }
        let visible = new.filter { $0.centerY > height/6 && $0.centerY < height*19/20 && label($0).count >= 2 }
        let prior = Dictionary(grouping:body,by:label), current = Dictionary(grouping:visible,by:label)
        var matches = [(x:Int,y:Int,oldX:Int,oldY:Int)]()
        for (key, group) in prior {
            guard group.count == 1, let row = group.first, let candidates = current[key], candidates.count == 1 else { continue }
            let hit = candidates[0]
            matches.append((hit.centerX-row.centerX,hit.centerY-row.centerY,row.centerX,row.centerY))
        }
        guard !matches.isEmpty else { return .unknown }
        let noise = max(3,min(6,min(width,height)/300))
        if matches.count == body.count, matches.count == visible.count, matches.allSatisfy({ abs($0.x) <= noise && abs($0.y) <= noise }) {
            return .unchanged
        }
        // Cropping may remove a row. Such a partial match can only request a fresh screenshot.
        let xs = matches.map(\.oldX), ys = matches.map(\.oldY)
        guard matches.count >= 4,
              matches.count*5 >= min(body.count,visible.count)*4,
              matches.count*5 >= max(body.count,visible.count)*3,
              xs.max()!-xs.min()! > width/12, ys.max()!-ys.min()! > height/12 else { return .unknown }
        let dx = matches.map(\.x).sorted()[matches.count/2]
        let dy = matches.map(\.y).sorted()[matches.count/2]
        guard abs(dx) <= width/4, abs(dy) <= height/4,
              matches.allSatisfy({ abs($0.x-dx) <= max(6,width/175) && abs($0.y-dy) <= max(6,height/150) }) else {
            return .unknown
        }
        return .shifted
    }

    private func restoration(_ previous: [ScreenWord], _ current: [ScreenWord]) -> Restoration {
        Self.restoredLayout(previous,current,width:width,height:height)
    }

    private func waitForRestoration(_ previous: [ScreenWord]) throws -> (rows: [ScreenWord], layout: Restoration) {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var rows = [ScreenWord](), last = Restoration.unknown
        var recognizedAt = 0.0
        repeat {
            rows = try words()
            let layout = restoration(previous,rows)
            let now = ProcessInfo.processInfo.systemUptime
            if layout != .unknown && layout == last && now-recognizedAt >= 0.18 { return (rows,layout) }
            if layout != last { recognizedAt = now }
            last = layout
            if now < deadline { Thread.sleep(forTimeInterval:min(0.1,deadline-now)) }
        } while ProcessInfo.processInfo.systemUptime < deadline
        // A single positive sighting near the deadline never authorizes old coordinates.
        return (rows,last == .unknown ? .unknown : .shifted)
    }

    private func heading(_ rows: [ScreenWord]) -> Bool {
        rows.contains { ["最佳搜索结果","最佳匹配","siri建议","sirisuggestions","tophit"].contains(normalized($0.text)) }
    }

    private func searchBox(_ rows: [ScreenWord], prior: [ScreenWord] = []) -> ScreenWord? {
        rows.filter { r in
            let t = normalized(r.text)
            let location = host == .iphone ? (r.centerY > height*2/3 || r.centerY < height/3) : r.centerX > width/8 && r.centerX < width*7/8
            let label = t == "search" || t == "qsearch" || t.hasSuffix("搜索") || t.hasSuffix("搜尋") || t.hasSuffix("搜素")
            return location && label && !prior.contains { abs($0.centerY-r.centerY) < 12 && abs($0.centerX-r.centerX) < 12 && normalized($0.text) == t }
        }.min(by: { $0.text.count < $1.text.count })
    }

    private func region(_ label: ScreenWord) -> [Int] {
        // OCR can merge a word behind the search field into the same line. Use its right edge in that case.
        let center = label.text.count > 7 ? label.x+label.width : label.centerX
        let halfHeight = max(height/55,label.height)
        return [max(0,center-width/8), max(0,label.centerY-halfHeight),
                min(width,center+width*3/4), min(height,label.centerY+halfHeight+1)]
    }

    func spotlight() throws -> [Int] {
        let original = try words()
        if heading(original), let empty = searchBox(original) { return region(empty) }
        // A foreground input field can contain the user's draft. Never replace an existing query.
        try key("cmd+space")
        let opened = try words()
        // Cmd-Space may have closed an already open Spotlight. Put it back before inspecting its field.
        if (heading(original) && !heading(opened)) ||
            (searchBox(original) != nil && !heading(opened) && searchBox(opened) == nil) {
            try key("cmd+space")
            let restored = try words()
            guard let box = searchBox(restored), samePage(original,restored) else {
                throw fail("聚焦搜索已有查询，无法验证空搜索框；请清空该框后重试。")
            }
            return region(box)
        }
        guard heading(opened) || searchBox(opened,prior:original) != nil else {
            throw fail("未确认聚焦面板，未向搜索框输入。")
        }
        let box = searchBox(opened,prior:original)
        try key("escape")
        let restored = try words()
        guard let field = box, samePage(original,restored) else {
            throw fail("未确认搜索框或原画面已恢复。")
        }
        return region(field)
    }

    func visibleSystemMetadata() throws -> (version: String?, model: String?) {
        let rows = try words()
        let tokens = Set(rows.map { normalized($0.text) })
        guard !tokens.isDisjoint(with:["about","关于本机","關於本機"]),
              !tokens.isDisjoint(with:["modelname","型号名称","型號名稱","modelnumber","型号号码","型號號碼"]) else { return (nil,nil) }
        func value(for names: Set<String>) -> String? {
            guard let label = rows.first(where:{ names.contains(normalized($0.text)) }) else { return nil }
            return rows.filter { $0.x > label.x+label.width && abs($0.centerY-label.centerY) < max(label.height, $0.height) }
                .min(by: { $0.x < $1.x })?.text.trimmingCharacters(in:.whitespaces)
        }
        let version = value(for:["iosversion","ipadosversion","softwareversion","ios版本","ipados版本","软件版本","軟體版本"])
        let model = value(for:["modelname","型号名称","型號名稱"])
        return (version?.range(of:#"[0-9]{1,3}(\.[0-9]{1,3}){1,2}"#,options:.regularExpression).map { String(version![$0]) },model)
    }

    private func calibrationTab(_ rows: [ScreenWord]) -> Bool {
        let address = rows.contains { row in
            (row.centerY < height/7 || row.centerY > height*7/8) &&
                normalized(row.text).hasPrefix("data:")
        }
        return address && rows.contains { normalized($0.text).contains("ipugrid") }
    }

    private func hasAddressPrompt(_ rows: [ScreenWord]) -> Bool {
        rows.contains { row in
            let text = normalized(row.text)
            return ["搜索或输入网站","搜索或輸入網站","searchorenterwebsitename","searchorenterwebsite"].contains { text.contains($0) }
        }
    }

    private func startPage(_ rows: [ScreenWord]) -> Bool {
        let labels = ["favorites","startpage","privacyreport","个人收藏","起始页","隐私报告","經常瀏覽","隱私權報告"]
        let matches = rows.filter { r in labels.contains(where:{ normalized(r.text).contains($0) }) }
        return (hasAddressPrompt(rows) && !matches.isEmpty) || Set(matches.map { normalized($0.text) }).count >= 2
    }

    private func hasWebAddress(_ rows: [ScreenWord]) -> Bool {
        rows.contains { row in
            let t = row.text.lowercased().trimmingCharacters(in:.whitespaces)
            return (row.centerY < height/7 || row.centerY > height*7/8) &&
                (t.range(of:#"^(https?://|[a-z0-9-]+\.(com|org|net|cn|edu)(/|$))"#,options:.regularExpression) != nil
                    // A blank local page shows only the scheme in Safari's address field ("data:").
                    || t == "data:" || t == "data：")
        }
    }

    private func openSafari(from original: [ScreenWord]) throws -> ScreenWord {
        try key("cmd+space")
        let rows = try words()
        guard let field = searchBox(rows,prior:original) else {
            if heading(rows) { try key("escape") }
            throw fail("当前聚焦并非已确认的空搜索框，已保留原查询。请在 Safari 的空白页或标定表格上重试。")
        }
        try type("safari")
        let matches = try words()
        let topHeadings = ["最佳搜索结果","最佳匹配","tophit","tophits"]
        let headers = matches.filter { topHeadings.contains(normalized($0.text)) }
        let named = matches.filter { row in
            ["safari","safari浏览器","safari瀏覽器"].contains(normalized(row.text)) &&
                headers.contains { title in row.centerY > title.centerY && row.centerY-title.centerY < height/4 &&
                    abs(row.centerX-title.centerX) < width/3 } &&
                !regionsOverlap(row,field)
        }
        // On iPhone the web suggestion "safari" is listed shortly below the Top Hit and lies
        // inside the same band. Only the uppermost line belongs to the application result.
        let uppermost = named.map(\.centerY).min()
        let candidates = named.filter { row in uppermost.map { row.centerY - $0 <= row.height } ?? false }
        guard candidates.count == 1 else {
            if heading(matches) { try clearSafariQuery(field,in:matches); try key("escape") }
            throw fail("未能唯一定位 Safari 的 App 搜索结果。")
        }
        // Only the exact, OCR-confirmed application result is actionable. No Enter in a search field.
        let hit = candidates[0]
        _ = try frame()
        try input.perform(.click,arguments:["x":hit.centerX,"y":hit.centerY,"screenWidth":width,"screenHeight":height])
        _ = screen.waitUntilStable(minMs:350,maxMs:1400)
        return field
    }

    private func clearSafariQuery(_ field: ScreenWord, in rows: [ScreenWord]) throws {
        guard rows.contains(where:{ row in
            let text = normalized(row.text)
            // Spotlight appends an inline completion to the typed query ("safari — Open").
            return regionsOverlap(row,field) && (text.hasPrefix("safari") || text.hasPrefix("qsafari"))
        }) else {
            if let empty = searchBox(rows), regionsOverlap(empty,field) { return }
            throw fail("无法确认工具输入的 Safari 查询，已保留当前内容。")
        }
        try key("cmd+a")
        try key("backspace")
        guard let empty = searchBox(try words()), regionsOverlap(empty,field) else {
            throw fail("尚未确认临时聚焦查询已清空。")
        }
    }

    private func regionsOverlap(_ row: ScreenWord, _ other: ScreenWord?) -> Bool {
        guard let other else { return false }
        return abs(row.centerY-other.centerY) < max(row.height,other.height)*2
    }

    // Reading a coordinate from our own locally generated page avoids mistaking browser chrome for scroll.
    private var html: String {
        """
        <meta name=viewport content="width=device-width,initial-scale=1,viewport-fit=cover"><style>*{margin:0}main{width:1200vw;height:1200vh;background:repeating-linear-gradient(35deg,#aac 0 10px,#f4f5fe 10px 80px)}b,canvas{position:fixed;left:7vw}b{top:36vh;font:bold 6vmin Menlo,monospace;background:white;color:black;padding:12px}canvas{top:26vh;width:86vw;height:5vh;image-rendering:pixelated;pointer-events:none}</style><main></main><b id=m></b><canvas id=strip width=42 height=1></canvas><script>
        \(CalibrationReadout.script(token:gridToken))
        function mark(){let x=Math.round(scrollX*devicePixelRatio),y=Math.round(scrollY*devicePixelRatio);m.innerHTML='IPU GRID<br>X '+x+'<br>Y '+y;draw(x,y)}onscroll=mark;onload=()=>{scrollTo(innerWidth*4,innerHeight*4);mark()}</script>
        """
    }

    static func coordinateReadout(_ rows: [ScreenWord]) -> [Int]? {
        let labels = rows.map { $0.text.uppercased().folding(options:.widthInsensitive,locale:nil) }
        let headline = labels.joined(separator:" ").filter(\.isLetter)
        guard headline.contains("IPUGRID") || headline.contains("PUGRID") else { return nil }
        func coordinate(_ axis: String) -> Int? {
            for (row,text) in zip(rows,labels) {
                if let range = text.range(of:"(?:^|[^A-Z0-9])" + axis + #"\s*[:=]?\s*([0-9]{1,8})(?![0-9])"#,
                                          options:.regularExpression) {
                    let digits = text[range].drop(while:{ !$0.isNumber }).prefix(while:\.isNumber)
                    if let value = Int(digits) { return value }
                }
                guard text.trimmingCharacters(in:.whitespacesAndNewlines) == axis else { continue }
                // Vision may split "Y 5616" into a letter and an independent same-baseline number.
                let candidates = rows.filter { other in
                    let number = other.text.trimmingCharacters(in:.whitespacesAndNewlines)
                    return other.x >= row.x+row.width && other.x-(row.x+row.width) < max(row.height,other.height)*3 &&
                        abs(other.centerY-row.centerY) <= max(row.height,other.height)/2 &&
                        number.range(of:#"^[0-9]{1,8}$"#,options:.regularExpression) != nil
                }
                if candidates.count == 1 { return Int(candidates[0].text.trimmingCharacters(in:.whitespacesAndNewlines)) }
            }
            return nil
        }
        guard let x = coordinate("X"), let y = coordinate("Y") else { return nil }
        return [x,y]
    }

    private func offsetSample() throws -> (coordinates: [Int]?, capturedAt: Double) {
        let frame = try stampedFrame()
        if let coordinates = CalibrationReadout.decode(frame.image,token:gridToken) { return (coordinates,frame.capturedAt) }
        let rows = try recognizeScreen(frame.image).compactMap(ScreenWord.init)
        if let coordinates = Self.coordinateReadout(rows) { return (coordinates,frame.capturedAt) }
        let texts = normalized(rows.map(\.text).joined(separator:" "))
        gridDiagnostic = texts.contains("pugrid") ? "已读到页面标识，彩条或 OCR 坐标尚未完整" : "未读到页面标识（画面有 \(rows.count) 个文字区）"
        return (nil,frame.capturedAt)
    }

    private func offsets(wait: Double = 1.5) throws -> [Int]? {
        let end = ProcessInfo.processInfo.systemUptime + wait
        repeat {
            if let coordinates = try offsetSample().coordinates { return coordinates }
            Thread.sleep(forTimeInterval:0.1)
        } while ProcessInfo.processInfo.systemUptime < end
        return nil
    }

    private func waitForGridToStop() throws {
        let end = ProcessInfo.processInfo.systemUptime + 4
        var last: [Int]?, at = 0.0
        repeat {
            let (sample,capturedAt) = try offsetSample()
            let now = ProcessInfo.processInfo.systemUptime
            if sample != nil && last == sample && capturedAt-at >= 0.18 { return }
            if sample != last { at = capturedAt; last = sample }
            if now < end { Thread.sleep(forTimeInterval:min(0.19,end-now)) }
        } while ProcessInfo.processInfo.systemUptime < end
        throw fail("未确认本地标定页滚动已停止，已暂缓关闭标签。")
    }

    private func measureAxis(_ index: Int) throws -> CalibratedAxis {
        func move(_ ticks: Int) throws -> Int {
            guard let before = try offsets() else { throw fail("标定页或偏移读数不可见。\(gridDiagnostic)。") }
            try input.perform(.scroll,arguments:["x":width/2,"y":height*2/3,"screenWidth":width,"screenHeight":height,
                                                "dx":index == 0 ? ticks : 0, "dy":index == 1 ? ticks : 0])
            _ = screen.waitUntilStable(minMs:650,maxMs:1800)
            guard let after = try offsets() else { throw fail("滚动后未取得同一标定页的读数。\(gridDiagnostic)。") }
            return after[index]-before[index]
        }
        func pair(_ n: Int) throws -> [Int] { let a = try move(-n); let b = try move(n); return [a,-b] }
        var lo = 0, hi = 16
        var measurement = try pair(hi)
        while min(measurement[0],measurement[1]) < 8 && hi < 64 {
            lo = hi; hi *= 2; measurement = try pair(hi)
        }
        guard measurement.min()! >= 8 else { throw fail("标定页未观察到可靠的双向位移。") }
        while hi-lo>1 {
            let middle = (lo+hi)/2
            if try pair(middle).min()! >= 8 { hi = middle } else { lo = middle }
        }
        // Right at the threshold a phone occasionally ignores a single pulse. Raise the minimum
        // until two repeat measurements both move, instead of abandoning the whole calibration.
        var confirmed = try pair(hi).min()! >= 8
        var raised = 0
        while !confirmed && raised < 4 && hi < 64 {
            hi += 1
            raised += 1
            let first = try pair(hi).min()! >= 8
            let second = try pair(hi).min()! >= 8
            confirmed = first && second
        }
        guard confirmed else { throw fail("最小有效滚动量复测不一致。") }
        let reference = max(48,hi)
        let distance = try pair(reference)
        guard distance.min()! >= 8 else { throw fail("滚动比例复测不一致。") }
        return CalibratedAxis(pixelsPerTick:Double(distance[0]+distance[1])/Double(reference*2),minimumTicks:hi)
    }

    func scrollAxes() throws -> (axes: [String: CalibratedAxis], screenChanged: Bool) {
        let original = try words()
        guard !heading(original) else { throw fail("当前聚焦有未完成的查询，请结束查询后重试滚动标定。") }
        let alreadySafari = calibrationTab(original) || startPage(original)
        let openedFrom = alreadySafari ? nil : try openSafari(from:original)
        let priorTab = try words()
        guard alreadySafari || calibrationTab(priorTab) || startPage(priorTab) || hasWebAddress(priorTab) else {
            if !samePage(original,priorTab) { try key("cmd+tab") }
            throw fail("未能验证 Safari 窗口，未新建标签。")
        }
        try key("cmd+t")
        let blank = try words()
        guard startPage(blank) else { throw fail("未确认 Safari 新建空白标签页，已停止。") }
        var restorationStarted = false
        func restore() throws -> Bool {
            restorationStarted = true
            try key("cmd+w")
            var (current,layout) = try waitForRestoration(priorTab)
            guard layout != .unknown else { throw fail("尚未确认原 Safari 标签已恢复。") }
            if alreadySafari {
                let callerLayout = restoration(original,current)
                if callerLayout == .unknown || layout == .unchanged { layout = callerLayout }
            } else {
                if restoration(original,current) == .unknown { try key("cmd+tab") }
                (current,layout) = try waitForRestoration(original)
            }
            guard layout != .unknown else { throw fail("尚未确认原 App 画面已恢复。") }
            if let openedFrom {
                try key("cmd+space")
                let overlay = try words()
                guard heading(overlay) || searchBox(overlay,prior:current) != nil else {
                    throw fail("无法核实标定用聚焦查询，未作编辑。")
                }
                try clearSafariQuery(openedFrom,in:overlay)
                try key("escape")
                layout = try waitForRestoration(original).layout
                guard layout != .unknown else { throw fail("尚未确认已回到原 App。") }
            }
            return layout == .shifted
        }
        do {
            try key("cmd+l")
            let focus = try words()
            guard startPage(focus) || hasAddressPrompt(focus) else {
                throw fail("未确认空白页的地址输入框。")
            }
            try type("data:text/html;base64,")
            guard try words().contains(where:{ $0.text.lowercased().contains("data:text/html") }) else {
                throw fail("未确认本地 data 地址前缀。")
            }
            try type(Data(html.utf8).base64EncodedString())
            // Move only the text caret. Confirm a local address in browser chrome, then navigate.
            try key("cmd+left")
            guard try words().contains(where:{ row in
                let t = row.text.lowercased().folding(options:.widthInsensitive,locale:nil).replacingOccurrences(of:" ",with:"")
                return (row.centerY < height/7 || row.centerY > height*5/6) && t.contains("data:text/html;base64,")
            }) else { throw fail("未能在地址栏确认本地 data 地址，没有提交。") }
            try key("return")
            guard try offsets(wait:5) != nil else { throw fail("未能核实专用标定页。\(gridDiagnostic)。") }
            let y = try measureAxis(1)
            var result = ["y":y]
            if host == .ipad { result["x"] = try measureAxis(0) }
            try waitForGridToStop()
            return (result,try restore())
        } catch let measurementError {
            // Close only a tab whose identity is positively known, never a newly selected user tab.
            if !restorationStarted, let image = try? frame() {
                let coded = CalibrationReadout.decode(image,token:gridToken) != nil
                let current = coded ? [] : ((try? recognizeScreen(image).compactMap(ScreenWord.init)) ?? [])
                let ownGrid = coded || current.contains { normalized($0.text).contains("ipugrid") }
                let ownAddress = current.contains { $0.text.lowercased().contains("data:text/html;base64") }
                if ownGrid || ownAddress || startPage(current) && samePage(blank,current) {
                    do {
                        if ownGrid { try waitForGridToStop() } else { try key("escape") }
                        _ = try restore()
                    } catch {
                        let original = measurementError as? ServiceError
                        throw ServiceError(original?.code ?? "calibration_required",
                                           measurementError.localizedDescription + "；恢复时另遇：" + error.localizedDescription)
                    }
                }
            }
            throw measurementError
        }
    }
}
