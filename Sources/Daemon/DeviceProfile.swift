import CryptoKit
import Foundation

struct CalibratedAxis: Codable {
    let pixelsPerTick: Double
    let minimumTicks: Int
    var object: Object { ["pixelsPerTick":pixelsPerTick, "minimumTicks":minimumTicks] }
}

struct OrientationProfile: Codable {
    let width: Int
    let height: Int
    var spotlightField: [Int]?
    var scroll: [String:CalibratedAxis]?
    var calibratedAt: String
    var key: String { Self.key(width,height) }
    static func key(_ width: Int, _ height: Int) -> String { width >= height ? "landscape" : "portrait" }
}

struct DeviceProfile: Codable {
    var id: String
    var family: String
    var model: String?
    var systemVersion: String?
    var metadataSource: String?
    var hasHomeButton: Bool?
    var orientations: [String:OrientationProfile]
    var calibratedAt: String?
    var attachmentToken: String?

    var knownHomeButton: Bool? {
        if let hasHomeButton { return hasHomeButton }
        // These two exact hardware identifiers are documented in this project's device records.
        // Family names and display dimensions alone do not identify the hardware controls.
        switch model {
        case "iPad17,1", "iPhone17,1": return false
        default: return nil
        }
    }

    static func identity(address: String, usbHash: String) throws -> String {
        let addr = address.lowercased().filter { !":-".contains($0) }
        guard addr.utf8.count == 12, addr.allSatisfy(\.isHexDigit),
              usbHash.utf8.count == 64, usbHash.allSatisfy(\.isHexDigit) else {
            throw ServiceError("device_identity_unavailable", "蓝牙或 USB 身份不足，无法选取设备档案。")
        }
        let bytes = Data(("ipaduse-device-v1\n" + addr + "\n" + usbHash.lowercased()).utf8)
        return SHA256.hash(data: bytes).prefix(12).map { String(format:"%02x",$0) }.joined()
    }

    mutating func updateVersion(_ new: String, source: String) throws {
        guard new.range(of:#"^[0-9]{1,3}(\.[0-9]{1,3}){1,3}$"#, options:.regularExpression) != nil else {
            throw ServiceError("invalid_argument","系统版本需要主次版本号，例如 27.2。")
        }
        if systemVersion?.split(separator:".").first != new.split(separator:".").first {
            orientations.removeAll()
            calibratedAt = nil
        }
        systemVersion = new
        metadataSource = source
    }

    func orientation(width: Int, height: Int) -> OrientationProfile? {
        let value = orientations[OrientationProfile.key(width,height)]
        return value?.width == width && value?.height == height ? value : nil
    }
}

struct DeviceProfiles {
    // Shared by all helpers; a future distribution identity may override this once at build time.
    static let applicationID = "local.ipaduse"
    let root: URL

    init(root: URL? = nil) {
        self.root = root ?? AppPaths.support.appendingPathComponent("devices")
    }

    private func url(for id: String) throws -> URL {
        guard id.utf8.count == 24, id.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }) else { throw ServiceError("device_profile_mismatch","无效的设备档案标识。") }
        return root.appendingPathComponent(id+".json")
    }

    func read(id: String, family: String) throws -> DeviceProfile {
        let url = try url(for:id)
        guard FileManager.default.fileExists(atPath:url.path) else {
            return DeviceProfile(id:id,family:family,orientations:[:])
        }
        let profile = try JSONDecoder().decode(DeviceProfile.self, from:Data(contentsOf:url))
        guard profile.id == id, profile.family == family else {
            throw ServiceError("device_profile_mismatch", "档案与当前接线设备不符，请重新标定。")
        }
        return profile
    }

    func write(_ value: DeviceProfile) throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let url = try url(for:value.id)
        var fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as! Object
        for key in ["hasHomeButton","model","systemVersion","metadataSource","calibratedAt"] where fields[key] == nil {
            fields[key] = NSNull()
        }
        try JSONSerialization.data(withJSONObject:fields,options:[.prettyPrinted,.sortedKeys]).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
}
