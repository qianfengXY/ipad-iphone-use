import Darwin
import Foundation

struct RegisteredDevice: Codable, Equatable {
    let id: String
    var name: String
    let family: String
    let address: String
    let usbID: String
    let bluetoothName: String
    fileprivate var legacy: Bool

    fileprivate var wire: String?

    var transportKey: String { wire ?? (legacy ? family : id) }
}

struct DeviceRegistry {
    private struct Records: Codable, Equatable {
        var version = 1
        var devices: [RegisteredDevice] = []
        var defaults: [String:String] = [:]
        // Leave the migration marker when a user removes an imported device.
        var migrated: [String:String] = [:]
    }

    private struct LegacyPeer: Codable {
        let name: String
        let address: String
        let usbID: String?
        let family: String?
    }

    let root: URL
    private let profiles: DeviceProfiles
    private var file: URL { root.appendingPathComponent("registry.json") }
    private let fs = FileManager.default

    init(root: URL? = nil) {
        let chosen: URL? = root ?? AppPaths.support
        let store = root.map { DeviceProfiles(root:$0.appendingPathComponent("devices")) } ?? DeviceProfiles()
        self.profiles = store
        self.root = chosen ?? store.root.deletingLastPathComponent()
    }

    static func bluetoothAddress(_ value: String) throws -> String {
        let canonical = value.uppercased().replacingOccurrences(of:"-",with:":")
        guard canonical.range(of:#"^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$"#,options:.regularExpression) != nil,
              canonical != "00:00:00:00:00:00", canonical != "FF:FF:FF:FF:FF:FF" else {
            throw ServiceError("invalid_peer","蓝牙地址格式错误。")
        }
        return canonical
    }

    static func verifiedPeer(named name: String, paired: [(name: String, address: String)], address: String?) throws -> (name: String, address: String) {
        // IOBluetooth may list one bonded radio more than once (cached and live objects): one address is one device.
        var seen = Set<String>()
        var matches: [(name: String, address: String)] = []
        for peer in paired where peer.name.caseInsensitiveCompare(name) == .orderedSame {
            let canonical = try bluetoothAddress(peer.address)
            if seen.insert(canonical).inserted { matches.append((peer.name, canonical)) }
        }
        guard matches.count == 1, let hit = matches.first else {
            throw ServiceError("paired_device_ambiguous","没有唯一同名系统配对；请核对配对，或将同名设备改为不同名称。")
        }
        let found = try bluetoothAddress(hit.address)
        if let address, try bluetoothAddress(address) != found {
            throw ServiceError("paired_device_ambiguous","给出的地址与该名称的系统配对不一致。")
        }
        return (hit.name,found)
    }

    private func display(_ name: String) throws -> String {
        let text = name.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !text.isEmpty, text.count <= 160, !text.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) }) else {
            throw ServiceError("invalid_device_name","请输入有效的设备名称。")
        }
        return text
    }

    private func isDeviceID(_ name: String) -> Bool {
        name.utf8.count == 24 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func customDisplay(_ name: String) throws -> String {
        let text = try display(name), selector = text.lowercased()
        guard !["ipad","iphone","mac"].contains(selector), !isDeviceID(selector) else {
            throw ServiceError("invalid_device_name","显示名与设备选择器冲突。请使用 iPad、iPhone、Mac 和 24 位十六进制 ID 以外的名称。")
        }
        return text
    }

    private func load() throws -> Records {
        do {
            let records = try JSONDecoder().decode(Records.self,from:Data(contentsOf:file))
            guard records.version == 1 else { throw ServiceError("device_registry_version","此版本不能读取当前登记表。") }
            var addresses = Set<String>(), pins = Set<String>(), ids = Set<String>(), legacy = Set<String>()
            for d in records.devices {
                let id = try DeviceProfile.identity(address:d.address,usbHash:d.usbID)
                guard d.id == id, try Self.bluetoothAddress(d.address) == d.address,
                      ["ipad","iphone"].contains(d.family), try display(d.name) == d.name,
                      try display(d.bluetoothName) == d.bluetoothName, d.usbID == d.usbID.lowercased(),
                      ids.insert(id).inserted, addresses.insert(d.address).inserted, pins.insert(d.usbID).inserted,
                      (d.wire == nil || d.legacy),
                      !d.legacy || (["ipad","iphone"].contains(d.transportKey) && legacy.insert(d.transportKey).inserted && records.migrated[d.transportKey] == d.id) else {
                    throw ServiceError("device_registry_invalid","设备登记表中的身份不完整或重复。")
                }
            }
            for (family,id) in records.defaults where !records.devices.contains(where: { $0.family == family && $0.id == id }) {
                throw ServiceError("device_registry_invalid","默认设备未在对应类型中登记。")
            }
            return records
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile { return Records() }
        catch is DecodingError { throw ServiceError("device_registry_invalid","设备登记表无法解码，已保留原文件。") }
    }

    // Readers see either the complete prior file or the complete replacement. All writers,
    // including other helper processes, re-read the latest revision under the same flock.
    private func change<T>(_ update: (inout Records) throws -> T) throws -> T {
        try fs.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let fd = open(root.appendingPathComponent("registry.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ServiceError("device_registry_lock","无法打开设备登记锁。") }
        defer { close(fd) }
        guard flock(fd,LOCK_EX) == 0 else { throw ServiceError("device_registry_lock","无法锁定设备登记表。") }
        var records = try load()
        let before = records
        let result = try update(&records)
        if before != records {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
            let temp = root.appendingPathComponent(".registry-" + UUID().uuidString)
            defer { try? fs.removeItem(at:temp) }
            guard fs.createFile(atPath:temp.path,contents:try encoder.encode(records),attributes:[.posixPermissions:0o600]) else {
                throw ServiceError("device_registry_write","无法写入设备登记表。")
            }
            guard Darwin.rename(temp.path,file.path) == 0 else { throw ServiceError("device_registry_write","设备登记写入失败。") }
        }
        return result
    }

    private func resolve(_ selector: String, in records: Records) throws -> RegisteredDevice {
        let query = selector.trimmingCharacters(in:.whitespacesAndNewlines)
        let alias = query.lowercased()
        if ["ipad","iphone"].contains(alias) {
            let family = records.devices.filter { $0.family == alias }
            if family.count == 1 { return family[0] }
            if let hit = family.first(where:{ $0.id == records.defaults[alias] }) { return hit }
        } else if isDeviceID(alias) {
            if let exact = records.devices.first(where:{ $0.id == alias }) { return exact }
        } else {
            let matches = records.devices.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { throw ServiceError("ambiguous_device","多台设备同名。请用 list_devices 中的 ID，或为设备改名。") }
        }
        throw ServiceError("device_not_registered","未找到登记设备。请先查看 list_devices。")
    }

    func legacyMigrationRecorded(for family: String) throws -> Bool { try load().migrated[family] != nil }
    func permitsLegacyTransport(_ wire: String) throws -> Bool {
        guard ["ipad","iphone"].contains(wire) else { return false }
        let records = try load()
        guard let original = records.migrated[wire] else { return true }
        return records.devices.contains { $0.id == original && $0.transportKey == wire }
    }

    func list() throws -> [RegisteredDevice] { try load().devices }
    func resolve(_ selector: String) throws -> RegisteredDevice { try resolve(selector,in:load()) }
    func defaultID(for family: String) throws -> String? { try load().defaults[family] }

    private func insert(_ r: inout Records, family: String, bluetoothName: String, address: String, usbID: String,
                        name: String?, wire: String? = nil) throws -> RegisteredDevice {
        guard ["ipad","iphone"].contains(family) else { throw ServiceError("invalid_device","设备类型须为 ipad 或 iphone。") }
        let peer = try display(bluetoothName), label = try name.map(customDisplay) ?? peer
        let address = try Self.bluetoothAddress(address), usb = usbID.lowercased()
        let id = try DeviceProfile.identity(address:address,usbHash:usb)
        // A removed binding can only be activated by explicitly registering the same pair again.
        let route = wire ?? r.migrated.first(where:{ $0.value == id })?.key
        if let route {
            guard (r.migrated[route] == nil || r.migrated[route] == id),
                  !r.migrated.contains(where:{ $0.value == id && $0.key != route }),
                  !r.devices.contains(where:{ $0.transportKey == route && $0.id != id }) else {
                throw ServiceError("device_identity_conflict","原主机通道绑定与此设备不一致。")
            }
            r.migrated[route] = id
        }
        if let index = r.devices.firstIndex(where:{ $0.id == id }) {
            guard r.devices[index].family == family else { throw ServiceError("device_identity_conflict","该身份已登记为另一类型。") }
            if let route {
                r.devices[index].legacy = true
                r.devices[index].wire = route
            }
            return r.devices[index]
        }
        guard !r.devices.contains(where:{ $0.address == address || $0.usbID == usb }) else {
            throw ServiceError("device_identity_conflict","此蓝牙或 USB 身份与另一登记冲突，原记录已保留。")
        }
        let device = RegisteredDevice(id:id,name:label,family:family,address:address,usbID:usb,bluetoothName:peer,
                                      legacy:route != nil,wire:route)
        r.devices.append(device)
        if r.defaults[family] == nil { r.defaults[family] = id }
        return device
    }

    private func readPeer(_ file: URL) throws -> LegacyPeer? {
        do { return try JSONDecoder().decode(LegacyPeer.self,from:Data(contentsOf:file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    // Make a complete private file visible in one exclusive rename. Existing bindings
    // (including files created by an older publisher outside our lock) always win.
    private func publishFirstPeer(_ device: RegisteredDevice, directory: URL) throws {
        try fs.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let temp = directory.appendingPathComponent(".first-peer-" + UUID().uuidString)
        let target = directory.appendingPathComponent("peer.json")
        let fd = open(temp.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw ServiceError("device_registry_write","无法创建首次输入绑定。") }
        defer { try? fs.removeItem(at:temp) }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        let peer = LegacyPeer(name:device.bluetoothName,address:device.address,usbID:device.usbID,family:device.family)
        try handle.write(contentsOf:JSONEncoder().encode(peer))
        try handle.synchronize()
        try handle.close()
        guard renamex_np(temp.path,target.path,UInt32(RENAME_EXCL)) == 0 else {
            throw ServiceError("device_registry_write","首次绑定未发布。请重新读取现有登记后重试。")
        }
    }

    @discardableResult func register(family: String, bluetoothName: String, address: String,
                                     usbID: String, name: String? = nil, bootstrapDirectory: URL? = nil) throws -> RegisteredDevice {
        try change { r in
            guard let directory = bootstrapDirectory else {
                return try insert(&r,family:family,bluetoothName:bluetoothName,address:address,usbID:usbID,name:name)
            }
            let primary = try readPeer(directory.appendingPathComponent("peer.json"))
            var wire: String?
            if let primary {
                if try Self.bluetoothAddress(primary.address) == Self.bluetoothAddress(address) {
                    guard (primary.family ?? "ipad") == family,
                          primary.usbID.map({ $0.lowercased() == usbID.lowercased() }) ??
                            (primary.name.caseInsensitiveCompare(bluetoothName) == .orderedSame) else {
                        throw ServiceError("device_identity_conflict","已建立的主机绑定与设备身份不符。")
                    }
                    wire = "ipad"
                }
            } else {
                wire = "ipad"
            }
            let d = try insert(&r,family:family,bluetoothName:bluetoothName,address:address,usbID:usbID,name:name,wire:wire)
            // If registry persistence is interrupted after publication, retrying registration
            // or normal migration imports this immutable record and converges on the same ID.
            if primary == nil { try publishFirstPeer(d,directory:directory) }
            return d
        }
    }

    func setDefault(_ selector: String) throws {
        try change { r in let d = try resolve(selector,in:r); r.defaults[d.family] = d.id }
    }

    func rename(_ selector: String, to name: String) throws {
        let label = try customDisplay(name)
        try change { r in
            let d = try resolve(selector,in:r)
            guard let index = r.devices.firstIndex(where:{ $0.id == d.id }) else { return }
            r.devices[index].name = label
        }
    }

    func remove(_ selector: String) throws {
        try change { r in
            let d = try resolve(selector,in:r)
            // If deleting the profile fails, the registry and the system bond remain intact.
            let profile = profiles.root.appendingPathComponent(d.id + ".json")
            do { try fs.removeItem(at:profile) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
            r.devices.removeAll { $0.id == d.id }
            if r.defaults[d.family] == d.id { r.defaults[d.family] = r.devices.first { $0.family == d.family }?.id }
        }
    }

    func migrate(directory: URL, verifiedIPad: (name: String, usbID: String)? = nil, candidateIPadUSB: [String] = []) throws {
        let initial = try load()
        if initial.migrated["ipad"] != nil && initial.migrated["iphone"] != nil { return }
        try change { r in
            for (wire,path) in [("ipad","peer.json"),("iphone","iphone-peer.json")] where r.migrated[wire] == nil {
                guard let peer = try readPeer(directory.appendingPathComponent(path)) else { continue }
                let family = peer.family ?? wire
                var usb = peer.usbID
                if usb == nil && family == "ipad" {
                    let matches = try Set(candidateIPadUSB).filter { candidate in
                        let id = try DeviceProfile.identity(address:peer.address,usbHash:candidate)
                        let file = profiles.root.appendingPathComponent(id + ".json")
                        return fs.fileExists(atPath:file.path) && (try? profiles.read(id:id,family:family)) != nil
                    }
                    if matches.count == 1 { usb = matches.first }
                    else if matches.isEmpty, let verifiedIPad, verifiedIPad.name.caseInsensitiveCompare(peer.name) == .orderedSame {
                        usb = verifiedIPad.usbID
                    }
                }
                guard let usb else { continue }
                _ = try insert(&r,family:family,bluetoothName:peer.name,address:peer.address,usbID:usb,name:nil,wire:wire)
            }
        }
    }
}
