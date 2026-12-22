import Foundation

// Run inside the stream test's private support directory. No screen APIs or input are needed.
enum MacDeviceTests {
    private static func reject(_ expected: String, _ operation: () throws -> Void) throws {
        do {
            try operation()
            fatalError("expected " + expected)
        } catch let error as ServiceError { precondition(error.code == expected, error.code) }
    }

    static func run() throws {
        let settings = MacControlSettings(support:AppPaths.support)
        let arbiter = DeviceArbiter(quantumSeconds:0)
        let endpoint = MacDevice(support:AppPaths.support,arbiter:arbiter)
        let a = try DeviceCaller(["clientID":"a","clientName":"Claude"])
        let b = try DeviceCaller(["clientID":"b","clientName":"Codex"])
        precondition(endpoint.row == nil)
        for name in ["list_apps","mac_elements","screenshot","key","type","open_app","batch","status","move","calibrate"] {
            try reject("mac_control_disabled") { _ = try endpoint.handle(name,[:],caller:a) }
        }
        try settings.setEnabled(true)
        precondition(endpoint.row?["family"] as? String == "mac" && endpoint.row?["id"] as? String == "mac")
        try settings.setAllowed("com.apple.TextEdit",true)
        try settings.setAllowed("com.apple.Terminal",true)
        precondition(MacControlSettings.allowed(at:settings.policy) == ["com.apple.TextEdit"])
        try settings.setAllowed("com.apple.TextEdit",false)
        precondition(MacControlSettings.allowed(at:settings.policy).isEmpty)
        try Data(#"{"allowed":["com.apple.Terminal","com.apple.Passwords","com.apple.keychainaccess","com.apple.systempreferences"]}"#.utf8)
            .write(to:settings.policy,options:.atomic)
        precondition(MacControlSettings.allowed(at:settings.policy).isEmpty)
        try reject("mac_app_refused") {
            _ = try endpoint.handle("key",["app":"com.apple.Terminal","key":"cmd+b"],caller:a)
        }
        for name in ["move","drag","long_press","home","app_switcher","paste_image","calibrate"] {
            try reject(["move","drag","long_press"].contains(name) ? "needs_foreground":"unsupported_on_mac") {
                _ = try endpoint.handle(name,[:],caller:b)
            }
        }
        let pad = try arbiter.acquire("ipad",caller:a,deadline:0)
        let mac = try arbiter.acquire("mac",caller:b,deadline:0)
        let clients = arbiter.previewActivity()["clients"] as! [String:Object]
        precondition(clients["mac"]?["name"] as? String == "Codex" && clients["ipad"]?["phase"] as? String == "running")
        precondition(endpoint.row?["owner"] as? String == "Codex")
        try reject("device_busy") { _ = try endpoint.handle("key",[:],caller:a) }
        let wait: Object = ["actions":[["op":"wait","args":["ms":1]] as Object]]
        _ = try endpoint.handle("batch",wait,caller:a)
        arbiter.finish(pad,retainLease:false)
        precondition(arbiter.withIdleSlot({}))
        _ = try arbiter.setPaused(true)
        precondition(arbiter.controlState()["draining"] as? Bool == true)
        try reject("control_paused") { _ = try endpoint.handle("type",[:],caller:a) }
        try reject("control_draining") { _ = try arbiter.setPaused(false) }
        arbiter.finish(mac)
        _ = try endpoint.handle("batch",wait,caller:a)
        precondition(arbiter.ownership("mac").isEmpty)
        _ = try arbiter.setPaused(false)
        try settings.setEnabled(false)
        precondition(endpoint.row == nil)
        print("OK: Mac off, policy, fixed refusals, unsupported tools, simultaneous HID + Mac, contention, reads, pause")
    }
}
