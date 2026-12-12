import Foundation

struct HostBinding: Codable, Equatable {
    let name: String
    let address: String
    let usbID: String?
    let family: String?

    init(name: String, address: String, usbID: String? = nil, family: String? = nil) throws {
        let hex = address.uppercased().replacingOccurrences(of: "-", with: ":")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              hex.range(of: #"^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$"#, options: .regularExpression) != nil,
              hex != "00:00:00:00:00:00", hex != "FF:FF:FF:FF:FF:FF" else {
            throw ServiceError("invalid_peer", "请输入 iPhone 系统显示的完整名称及六字节蓝牙地址。")
        }
        if let usbID, usbID.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) == nil {
            throw ServiceError("usb_identity", "登记的 USB 身份格式无效。")
        }
        if let family, !["iphone","ipad"].contains(family) { throw ServiceError("invalid_device","未知的设备类型。") }
        self.family = family
        self.usbID = usbID
        self.name = name
        self.address = hex
    }

    static func read(_ file: URL) throws -> Self {
        let decoded = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        return try Self(name: decoded.name, address: decoded.address, usbID: decoded.usbID, family: decoded.family)
    }
}

// The original iPad file is read-only. Only a fully written, separate phone binding can be published.
struct HostBindings {
    let ipad: HostBinding
    let ipadFile: URL
    let phoneFile: URL
    let original: Data

    init(directory: URL, original: Data) throws {
        ipadFile = directory.appendingPathComponent("peer.json")
        phoneFile = directory.appendingPathComponent("iphone-peer.json")
        self.original = original
        ipad = try HostBinding.read(ipadFile)
        try checkOriginal()
    }

    func checkOriginal() throws {
        guard try Data(contentsOf: ipadFile) == original else {
            throw ServiceError("ipad_bond", "主设备登记已变更，请重新启用服务。")
        }
    }
}
