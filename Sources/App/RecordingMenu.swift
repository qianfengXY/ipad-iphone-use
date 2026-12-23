import AppKit
import AVFoundation

@MainActor final class RecordingMenu: NSObject {
    private var state: [String:Any] = [:]
    private var busy = false
    private var polling = false
    private var generation = 0
    private var timer: Timer?
    private var observed = false
    private var starting = false
    private weak var status: NSStatusItem?
    private weak var preview: PreviewWindow?
    private var recording: Bool { state["recording"] as? Bool == true }
    private var hideTop: Bool { state["hideTop"] as? Bool ?? false }
    private var deviceAudio: Bool { state["deviceAudio"] as? Bool ?? false }
    private var folder: String? { state["directory"] as? String }
    private var elapsed: String {
        let n = Int(state["seconds"] as? Double ?? 0)
        return String(format:"%02d:%02d",n/60,n%60)
    }
    var title: String { recording ? L("停止录屏  ","Stop Recording  ") + elapsed : L("录屏","Record") }

    func monitor(status: NSStatusItem, preview: PreviewWindow?) {
        self.status = status
        self.preview = preview
        preview?.onRecordingAction = { [weak self] action in
            guard let self, !self.busy else { return }
            switch action {
            case .start(let id): self.send("recording_start",["device":id])
            case .stop: self.stop()
            }
        }
        timer?.invalidate()
        let clock = Timer(timeInterval:1,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(clock,forMode:.common)
        timer = clock
        poll()
    }

    func shutdown() {
        timer?.invalidate()
        // A command-line recording also belongs to this instance of the capture service.
        if timer != nil { _ = try? PreviewStream.command("recording_stop",args:[:],path:"ipadused.sock",timeoutSeconds:15) }
    }

    private func poll() {
        guard !polling, !busy else { return }
        polling = true
        let token = generation
        DispatchQueue.global(qos:.utility).async {
            let value = try? PreviewStream.command("recording_status",args:[:],path:"ipadused.sock",timeoutSeconds:3)
            DispatchQueue.main.async {
                self.polling = false
                guard token == self.generation, let value else { return }
                let ended = self.recording && value["recording"] as? Bool == false
                self.update(value)
                if ended, let warning = value["warning"] as? String { self.message(L("录屏已结束","Recording ended"),serviceText(warning)) }
            }
        }
    }

    private func refreshToolbar() {
        preview?.updateRecording(device:recording ? state["device"] as? String : nil,
                                 elapsed:elapsed,cropped:hideTop,ready:observed,busy:busy,starting:starting)
    }

    private func update(_ value: [String:Any]) {
        let changed = !observed || recording != (value["recording"] as? Bool == true)
        observed = true
        state = value
        refreshToolbar()
        guard let item = status else { return }
        if changed {
            item.length = recording ? NSStatusItem.variableLength : NSStatusItem.squareLength
            item.button?.image = recording ? NSImage(systemSymbolName:"record.circle.fill",accessibilityDescription:L("录屏中","Recording")) : menuBarImage()
            item.button?.imagePosition = recording ? .imageLeading : .imageOnly
            item.button?.contentTintColor = recording ? .systemRed : nil
        }
        item.button?.title = recording ? " " + elapsed : ""
        item.button?.toolTip = recording ? L("设备录屏中 · ","Recording device · ") + elapsed : "iPad & iPhone Use"
    }

    func menu(devices: [[String:Any]]) -> NSMenu {
        let menu = NSMenu(title:L("录屏","Record"))
        menu.autoenablesItems = false
        @discardableResult func add(_ title: String, _ action: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
            let row = menu.addItem(withTitle:title,action:action,keyEquivalent:"")
            row.target = self
            row.isEnabled = action != nil && enabled && !busy
            return row
        }
        if recording {
            let id = state["device"] as? String
            let name = devices.first { $0["id"] as? String == id }?["name"] as? String
            let format = state["lossless"] as? Bool == true ? L("无损 MOV","Lossless MOV") : L("高清 MP4","HD MP4")
            add((name ?? L("设备","Device")) + " · " + elapsed + " · " + format + L(" · 无声"," · No Sound"))
            add(L("停止并保存","Stop and Save"),#selector(stop))
        } else {
            let connected = devices.filter { $0["wired"] as? Bool == true }
            if connected.isEmpty { add(L("请先连接并解锁设备","Connect and unlock a device first")) }
            let originals = NSMenu(title:L("无损录屏","Lossless Recording"))
            for d in connected {
                guard let id = d["id"] as? String else { continue }
                let name = d["name"] as? String ?? L("设备","Device")
                let same = connected.filter { $0["name"] as? String == name }.count > 1
                let label = name + (same ? " · " + id : "")
                add(L("开始录屏 · ","Start Recording · ") + label,#selector(start(_:))).representedObject = id
                let row = originals.addItem(withTitle:label,action:#selector(startLossless(_:)),keyEquivalent:"")
                row.target = self
                row.representedObject = id
            }
            if !originals.items.isEmpty {
                let row = add(L("无损录屏 · MOV","Lossless Recording · MOV"))
                row.submenu = originals
                row.isEnabled = !busy
                row.toolTip = L("按原始像素录制，仅本次生效。每分钟可能占用数十 GB。","Records the original pixels, for this recording only. Can use tens of GB per minute.")
                originals.insertItem(withTitle:L("每分钟可能占用数十 GB","Can use tens of GB per minute"),action:nil,keyEquivalent:"",at:0)
                originals.insertItem(.separator(),at:1)
            }
            if let warning = state["warning"] as? String { add(warning) }
        }
        menu.addItem(.separator())
        let privacy = add(L("裁掉画面顶部 12%","Crop Top 12% of Screen"),#selector(crop),enabled:!recording)
        privacy.state = hideTop ? .on : .off
        privacy.toolTip = L("默认录制完整设备屏幕。开启此项会裁掉顶部工具栏，仍可能录到通知。","The full screen is recorded by default. This crops the top bar, but notifications may still be recorded.")
        let sound = add(L("录制设备声音","Record Device Audio"),#selector(toggleSound),enabled:!recording)
        let allowed = AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        sound.state = deviceAudio ? (allowed ? .on : .mixed) : .off
        if deviceAudio && !allowed { sound.title = L("录制设备声音 · 需要重新授权","Record Device Audio · Permission Needed") }
        sound.toolTip = L("把 iPad 或 iPhone 播放的声音一并录进视频。取画面期间设备自己的扬声器不出声，这是系统行为。","Includes the sound your iPad or iPhone is playing. macOS silences the device's own speaker while its screen is being captured.")
        if let folder {
            let url = URL(fileURLWithPath:folder)
            let disk = url.pathComponents.dropFirst(2).first
            let hint = folder.hasPrefix("/Volumes/") ? (disk ?? L("外置磁盘","External Disk")) + " / " : ""
            add(L("保存到 · ","Save to · ") + hint + url.lastPathComponent).toolTip = folder
        }
        add(L("选择录屏保存位置…","Choose Where to Save…"),#selector(choose),enabled:!recording)
        add(L("打开录屏文件夹","Open Recordings Folder"),#selector(openFolder),enabled:folder != nil)
        if !recording, state["file"] != nil { add(L("在访达中显示上次录屏","Show Last Recording in Finder"),#selector(reveal)) }
        return menu
    }

    private func message(_ title: String, _ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func send(_ op: String, _ args: [String:Any]) {
        guard !busy else { return }
        generation += 1
        busy = true
        starting = op == "recording_start"
        refreshToolbar()
        DispatchQueue.global(qos:.userInitiated).async {
            // A cold hardware encoder can take longer than USB discovery alone.
            let timeout = op == "recording_start" ? 120 : 28
            let result = Result { try PreviewStream.command(op,args:args,path:"ipadused.sock",timeoutSeconds:timeout) }
            DispatchQueue.main.async {
                self.busy = false
                self.starting = false
                switch result {
                case .success(let value): self.update(value)
                case .failure(let error):
                    self.update(self.state)
                    self.message(L("录屏操作未完成","Recording could not be completed"),error.localizedDescription)
                    self.poll()
                }
            }
        }
    }

    @objc private func start(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        send("recording_start",["device":id])
    }
    @objc private func startLossless(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        send("recording_start",["device":id,"lossless":true])
    }
    @objc private func stop() { send("recording_stop",[:]) }
    @objc private func crop() { send("recording_configure",["hideTop":!hideTop]) }
    @objc private func toggleSound() {
        let allowed = AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        guard !deviceAudio || !allowed else { send("recording_configure",["deviceAudio":false]); return }
        // macOS files reading a connected device's sound under the microphone permission.
        switch AVCaptureDevice.authorizationStatus(for:.audio) {
        case .authorized: send("recording_configure",["deviceAudio":true])
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.audio) { allowed in
                DispatchQueue.main.async { if allowed { self.send("recording_configure",["deviceAudio":true]) } }
            }
        default:
            let alert = NSAlert()
            alert.messageText = L("需要允许读取设备声音","Allow access to device audio")
            alert.informativeText = L("请在「系统设置 › 隐私与安全性 › 麦克风」中允许 iPad & iPhone Use，然后再打开此选项。应用只读取所连设备的声音，不使用 Mac 的麦克风。","Allow iPad & iPhone Use in System Settings › Privacy & Security › Microphone, then turn this option on again. The app only reads sound from the connected device. It does not use the Mac's microphone.")
            alert.runModal()
        }
    }
    @objc private func choose() {
        let panel = NSOpenPanel()
        panel.title = L("选择录屏保存位置","Choose where to save recordings")
        panel.prompt = L("选为录屏目录","Choose")
        panel.message = L("新录屏将保存在此文件夹。录屏时请保持磁盘连接。","New recordings are saved in this folder. Keep the disk connected while recording.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let folder { panel.directoryURL = URL(fileURLWithPath:folder,isDirectory:true) }
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { send("recording_configure",["directory":url.path]) }
    }
    @objc private func openFolder() {
        guard let folder else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath:folder,isDirectory:true)) {
            message(L("无法打开录屏文件夹","Could not open the recordings folder"),L("请检查磁盘是否已连接，或重新选择保存位置。","Check that the disk is connected, or choose another location."))
        }
    }
    @objc private func reveal() {
        guard let file = state["file"] as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:file)])
    }
}
