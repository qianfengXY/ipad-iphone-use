import Foundation

// Verify the selected iPad after an input worker was replaced. Never switch targets to run a check.
final class RecoveryCheck {
    private let installation: AppInstallation
    private let lock = NSLock()
    private var generation = UUID()
    private var pair: [Int32] = []
    private var running = false
    private var verified = false
    private var failures = 0
    private var retryAt = 0.0
    init(_ installation: AppInstallation) { self.installation = installation }

    func cancel() { lock.withLock { generation = UUID(); pair = []; verified = false } }

    func schedule(writer: Int32, publisher: Int32) {
        let identity: UUID? = lock.withLock {
            if pair != [writer,publisher] {
                generation = UUID()
                pair = [writer,publisher]
                verified = false
                failures = 0
                retryAt = 0
            }
            guard !verified, !running, ProcessInfo.processInfo.systemUptime >= retryAt else { return nil }
            running = true
            return generation
        }
        guard let identity else { return }
        DispatchQueue.global(qos:.utility).async {
            var passed = false
            do { passed = try self.check(identity,writer:writer,publisher:publisher) }
            catch { /* An occupied, offline or locked device is checked in a later idle interval. */ }
            self.lock.withLock {
                self.running = false
                guard self.generation == identity else { return }
                self.verified = passed
                self.failures = min(6,self.failures+1)
                self.retryAt = ProcessInfo.processInfo.systemUptime + min(300,5 * Double(1 << (self.failures-1)))
            }
        }
    }

    private func check(_ identity: UUID, writer: Int32, publisher: Int32) throws -> Bool {
        func valid() throws {
            guard lock.withLock({ generation == identity }) else { throw AppFailure(L("输入服务已更换","The input service was replaced")) }
        }
        func cmd(_ op: String, _ args: [String:Any] = [:], socket: String = "ipadused.sock") throws -> [String:Any] {
            try valid()
            return try PreviewStream.command(op,args:args,path:socket,timeoutSeconds:30)
        }
        let ctl = try cmd("control_state")
        guard ctl["paused"] as? Bool == false, ctl["draining"] as? Bool != true else { return false }
        let direct = try cmd("status",socket:"direct/ipadused.sock")
        let listener = try cmd("status",socket:"hid/ipadused.sock")
        guard direct["pid"] as? Int32 == writer, listener["pid"] as? Int32 == publisher,
              direct["managedRecovery"] as? Bool == true, let instance = direct["instanceID"] as? String,
              direct["connected"] as? Bool == true || listener["connected"] as? Bool == true else { return false }
        let listing = try cmd("list_devices")
        guard let devices = listing["devices"] as? [[String:Any]], devices.allSatisfy({ !($0["owner"] is String) && $0["checkingInput"] as? Bool != true }),
              let target = devices.first(where:{ $0["active"] as? Bool == true && $0["wired"] as? Bool == true && $0["family"] as? String == "ipad" }),
              let device = target["id"] as? String else { return false }
        // Waiting for an initial USB frame must not reserve the input slot or erase a real
        // client's last action. Only take a short, non-queuing turn once the screen is ready.
        guard try cmd("recording_status")["recording"] as? Bool == false else { return false }
        func firstFrame() throws -> [String:Any] {
            let enabled = setScreenDiscovery(true) == 0
            defer { if enabled { _ = setScreenDiscovery(false) } }
            return try cmd("device_tool",["device":device,"tool":"screenshot","arguments":["region":[0,0,1,1]]])
        }
        let geometry = try firstFrame()
        guard let w = geometry["width"] as? Int, let h = geometry["height"] as? Int, w > 0, h > 0,
              let source = geometry["sourceTag"] as? String,
              try cmd("recording_status")["recording"] as? Bool == false else { return false }
        var envelope: [String:Any] = ["device":device,"clientID":UUID().uuidString,"clientName":"输入恢复检查"]
        let lease = try cmd("begin_device_operation",envelope.merging(["onlyIfActive":true]) { _,new in new })
        guard let token = lease["operationID"] as? String else { return false }
        envelope["operationID"] = token
        defer { _ = try? PreviewStream.command("end_device_operation",args:envelope,path:"ipadused.sock",timeoutSeconds:3) }
        func tool(_ op: String,_ args: [String:Any]) throws -> [String:Any] {
            var request = envelope
            request["tool"] = op
            request["arguments"] = args
            return try cmd("device_tool",request)
        }
        func input() throws -> [String:Any] {
            let state = try tool("status",[:])
            guard state["deviceID"] as? String == device, let info = state["input"] as? [String:Any],
                  info["connected"] as? Bool == true, info["control"] as? Bool == true, info["interrupt"] as? Bool == true,
                  info["pid"] as? Int32 == publisher || (info["pid"] as? Int32 == writer && info["instanceID"] as? String == instance)
            else { throw AppFailure(L("输入会话已改变","The input session changed")) }
            return info
        }
        let initial = try input()
        let currentGeometry = try tool("screenshot",["region":[0,0,1,1]])
        guard currentGeometry["sourceTag"] as? String == source,
              currentGeometry["width"] as? Int == w, currentGeometry["height"] as? Int == h else { return false }
        let work = installation.run.appendingPathComponent("verify-" + identity.uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:work) }
        let points = [[3*w/5,3*h/4],[4*w/5,3*h/4]]
        var files: [String] = []
        for (index,point) in points.enumerated() {
            let current = try input()
            guard current["pid"] as? Int == initial["pid"] as? Int,
                  current["generation"] as? Int == initial["generation"] as? Int else { return false }
            let moved = try tool("move",["x":point[0],"y":point[1],"screenshot":false,"settle":false])
            guard moved["performed"] as? Bool != false, moved["screenChanged"] as? Bool != true else { return false }
            Thread.sleep(forTimeInterval:0.23)
            let shot = try tool("screenshot",["format":"png","scale":1])
            guard shot["deviceID"] as? String == device, shot["sourceTag"] as? String == source,
                  shot["width"] as? Int == w, shot["height"] as? Int == h,
                  shot["imageWidth"] as? Int == w, shot["imageHeight"] as? Int == h,
                  let encoded = shot["data"] as? String, let data = Data(base64Encoded:encoded) else { return false }
            let file = work.appendingPathComponent("\(index).png")
            try data.write(to:file,options:.atomic)
            files.append(file.path)
        }
        let reader = Process(), pipe = Pipe()
        reader.executableURL = installation.bundle.appendingPathComponent("Contents/Helpers/pointer-difference")
        reader.arguments = files + points.flatMap { $0 }.map(String.init)
        reader.standardOutput = pipe
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        reader.waitUntilExit()
        guard reader.terminationStatus == 0,
              let result = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { return false }
        let end = try input()
        guard end["pid"] as? Int == initial["pid"] as? Int, end["generation"] as? Int == initial["generation"] as? Int,
              let firstCount = initial["inputReports"] as? Int, let lastCount = end["inputReports"] as? Int else { return false }
        let passed = lastCount >= firstCount+2 && result["matchesPointerMovement"] as? Bool == true
        let record: [String:Any] = ["at":ISO8601DateFormatter().string(from:Date()),"state":passed ? "verified" : "inconclusive",
            "writerPID":writer,"listenerPID":publisher,"instanceID":instance,"deviceID":device,"inputReports":[firstCount,lastCount],
            "difference":result,"visibleInput":passed]
        try valid()
        try JSONSerialization.data(withJSONObject:record).write(to:installation.run.appendingPathComponent("restart-verification.json"),options:.atomic)
        return passed
    }
}
