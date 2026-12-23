import AppKit
import Foundation

@main enum EnglishConsoleTests {
    static func hasChinese(_ text: String) -> Bool { text.range(of:#"[\u3400-\u9FFF]"#,options:.regularExpression) != nil }

    @MainActor static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    @MainActor static func texts(_ root: NSView) -> [String] {
        views(root).flatMap { view -> [String] in
            var found = [view.toolTip ?? "", view.accessibilityLabel() ?? ""]
            if let field = view as? NSTextField { found.append(field.stringValue) }
            if let button = view as? NSButton { found.append(button.title) }
            if let picker = view as? NSPopUpButton { found += picker.itemTitles }
            if let modes = view as? NSSegmentedControl {
                found += (0..<modes.segmentCount).map { modes.label(forSegment:$0) ?? "" }
            }
            return found
        }
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        precondition(!AppText.chinese && L("中文","English") == "English")
        precondition(serviceText("已收到有线iPad视频帧。") == "Receiving the iPad screen.")
        precondition(serviceText("设备正由「Codex」操作。") == "The device is being used by Codex.")
        precondition(serviceText("USB 已连接。发现 0 个移动设备画面源，匹配已登记 iPad 的有 0 个。请解锁该设备并重新连接数据线。").hasPrefix("Connected by USB"))
        precondition(serviceText("等待iPhone首帧失败。画面服务没有响应，正在自动重新启动。请稍等几秒再试。").hasPrefix("The screen service"))
        precondition(serviceText("something else") == "something else")
        precondition(PreviewClient(name:"终端 4481",phase:"running").title == "Terminal · Working")
        precondition(PreviewClient(name:"直接操作 · Mac mouse and keyboard",phase:"running").modeTitle ==
                     "Direct Control · Mac mouse and keyboard · Working")

        for (languages,chinese) in [(["zh-Hans-CN","en"],true),(["zh-Hant-TW"],true),(["en-CN","zh-Hans"],false),(["fr-FR"],false),([],false)] {
            precondition(AppLanguage.isChinese(languages) == chinese,"\(languages)")
        }
        precondition(!AppLanguage.isChinese(nil))
        let suite = "deviceuse.language-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        for language in AppLanguage.allCases + [.system] {
            language.save(in:defaults)
            precondition(AppLanguage.saved(in:defaults,domain:suite) == language)
        }
        defaults.removePersistentDomain(forName:suite)

        let view = PreviewWindow(path:"test-no-socket")
        let window = view.window
        let root = window.contentView!
        let output = URL(fileURLWithPath:CommandLine.arguments[1])
        func apply(_ clients: [String:Any]) throws {
            let packet: [String:Any] = [
                "devices":[["id":"ipad","type":"ipad","name":"My iPad","paired":true,"wired":true,"active":true,"calibrated":true],
                           ["id":"iphone","type":"iphone","name":"My iPhone","paired":false,"wired":false,"active":false,"calibrated":false]],
                "deviceID":"ipad","activeHost":"ipad","epoch":"test","state":"ready","width":2420,"height":1668,
                "sessionRunning":true,"activity":["clients":clients,"paused":false,"draining":false]]
            let data = try JSONSerialization.data(withJSONObject:packet)
            view.apply(PreviewUpdate(packet:try JSONDecoder().decode(PreviewPacket.self,from:data),image:nil))
        }
        func check(_ name: String) throws {
            window.layoutIfNeeded()
            root.layoutSubtreeIfNeeded()
            let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds)!
            root.cacheDisplay(in:root.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to:output.appendingPathComponent("english-"+name+".png"))
            for text in texts(root) { precondition(!hasChinese(text),name + ": " + text) }
            for button in views(root).compactMap({ $0 as? NSButton }) where !button.isHiddenOrHasHiddenAncestor && !(button is NSPopUpButton) && !button.title.isEmpty {
                precondition(button.frame.width + 1 >= button.intrinsicContentSize.width,name + ": clipped " + button.title)
                let place = button.convert(button.bounds,to:root)
                precondition(place.maxX <= root.bounds.maxX + 1,name + ": outside " + button.title)
            }
            print(name,root.bounds.size)
        }
        for (name,width) in [("minimum",824.0),("default",1050.0),("wide",1240.0)] {
            window.setContentSize(NSSize(width:width,height:706))
            view.updateRecording(device:nil,elapsed:"",cropped:false,ready:true,busy:false)
            try apply(["ipad":["name":"claude-ai","phase":"running"],"iphone":["name":"codex","phase":"queued"]])
            try check(name)
            precondition(root.bounds.width <= width + 1,name + ": English titles widened the window")
            view.setDirect(true)
            view.updateRecording(device:"ipad",elapsed:"00:12",cropped:false,ready:true,busy:false)
            try check(name + "-direct-recording")
            view.setDirect(false)
        }
        print("OK: English console has no Chinese text and no clipped buttons")
    }
}
