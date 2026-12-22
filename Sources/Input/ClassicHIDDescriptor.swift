import Foundation

enum ClassicHIDDescriptor {
// Report 1: keyboard; report 2: relative mouse; report 3: absolute pointer.
    private static let base = Data([
    0x05,0x01, 0x09,0x06, 0xA1,0x01, 0x85,0x01,
    0x05,0x07, 0x19,0xE0, 0x29,0xE7, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x08, 0x81,0x02, 0x75,0x08, 0x95,0x01, 0x81,0x01,
    0x19,0x00, 0x29,0x65, 0x25,0x65, 0x75,0x08, 0x95,0x06, 0x81,0x00,
    0x05,0x08, 0x19,0x01, 0x29,0x05, 0x25,0x01, 0x75,0x01, 0x95,0x05, 0x91,0x02,
    0x75,0x03, 0x95,0x01, 0x91,0x01, 0xC0,
    0x05,0x01, 0x09,0x02, 0xA1,0x01, 0x85,0x02, 0x09,0x01, 0xA1,0x00,
    0x05,0x09, 0x19,0x01, 0x29,0x03, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x03, 0x81,0x02, 0x75,0x05, 0x95,0x01, 0x81,0x01,
    0x05,0x01, 0x09,0x30, 0x09,0x31, 0x15,0x81, 0x25,0x7F,
    0x75,0x08, 0x95,0x02, 0x81,0x06, 0xC0,0xC0,
    0x05,0x01, 0x09,0x02, 0xA1,0x01, 0x85,0x03, 0x09,0x01, 0xA1,0x00,
    0x05,0x09, 0x19,0x01, 0x29,0x03, 0x15,0x00, 0x25,0x01,
    0x75,0x01, 0x95,0x03, 0x81,0x02, 0x75,0x05, 0x95,0x01, 0x81,0x01,
    0x05,0x01, 0x09,0x30, 0x09,0x31, 0x15,0x00, 0x26,0xFF,0x7F,
    0x75,0x10, 0x95,0x02, 0x81,0x02, 0xC0,0xC0
])

    // Report 4 is a two-axis relative wheel. AC Pan is the standard HID Consumer usage for horizontal scrolling.
    static let active = base + Data([
        0x05,0x01, 0x09,0x02, 0xA1,0x01, 0x85,0x04, 0x09,0x01, 0xA1,0x00,
        0x15,0x81, 0x25,0x7F, 0x75,0x08, 0x95,0x01,
        0x09,0x38, 0x81,0x06, 0x05,0x0C, 0x0A,0x38,0x02, 0x81,0x06, 0xC0,0xC0,
        // Report 5 bits: AC Home, Volume Up/Down, Mute, Brightness Up/Down, two constant bits.
        0x05,0x0C, 0x09,0x01, 0xA1,0x01, 0x85,0x05, 0x15,0x00, 0x25,0x01,
        0x75,0x01, 0x95,0x06, 0x0A,0x23,0x02, 0x09,0xE9, 0x09,0xEA, 0x09,0xE2,
        0x09,0x6F, 0x09,0x70, 0x81,0x02, 0x75,0x02, 0x95,0x01, 0x81,0x01, 0xC0
    ])

    static let inputBytes: [UInt8:Int] = [1:8, 2:3, 3:5, 4:2, 5:1]
}

extension ClassicHIDDescriptor {
    static func canWriteHome(publishedBytes: Int?) -> Bool {
        inputBytes[5] == 1 && publishedBytes == active.count
    }

    static func canWriteWheel(publishedBytes: Int?) -> Bool {
        inputBytes[4] == 2 && publishedBytes == active.count
    }

    static func getReport(_ bytes: [UInt8], leds: UInt8) -> [UInt8] {
        guard bytes.count >= 2 else { return [4] }
        let param = bytes[0] & 15, id = bytes[1]
        let limited = param & 8 != 0
        guard !limited || bytes.count == 4 else { return [4] }
        let reply: [UInt8]
        switch param & 3 {
        case 1:
            guard let size = inputBytes[id] else { return [2] }
            reply = [0xa1, id] + [UInt8](repeating: 0, count: size)
        case 2 where id == 1:
            reply = [0xa2, 1, leds]
        default:
            return [2]
        }
        guard limited else { return reply }
        let bufferSize = Int(bytes[2]) | (Int(bytes[3]) << 8)
        return Array(reply.prefix(1 + bufferSize))
    }
}

// The ObjC writer and Swift publisher answer from the same compiled report map.
@_cdecl("IPadHIDGetReport")
func copyHIDGetReport(_ bytes: UnsafePointer<UInt8>, _ count: Int, _ leds: UInt8,
                      _ output: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int {
    let reply = ClassicHIDDescriptor.getReport(Array(UnsafeBufferPointer(start: bytes, count: count)), leds: leds)
    guard reply.count <= capacity else { return 0 }
    output.update(from: reply, count: reply.count)
    return reply.count
}

// Advertise the same report map during manual pairing and normal operation.
extension ClassicHIDDescriptor {
    private static func uuid16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func unsigned(_ value: Int, bytes: Int = 2) -> [String: Any] {
        ["DataElementType": 1, "DataElementSize": bytes, "DataElementValue": value]
    }

    private static func boolean(_ value: Bool) -> [String: Any] {
        ["DataElementType": 5, "DataElementValue": value]
    }

    private static func protocolStack(_ psm: UInt16) -> [[Any]] {
        [[uuid16(0x0100), unsigned(Int(psm))], [uuid16(0x0011)]]
    }

    static func hidService(reconnect: Bool) -> [AnyHashable: Any] {
        let descriptor: [String: Any] = ["DataElementType": 4, "DataElementValue": active]
        return [
            "0001 - ServiceClassIDList": [uuid16(0x1124)],
            "0004 - ProtocolDescriptorList": protocolStack(0x11),
            "0005 - BrowseGroupList": [uuid16(0x1002)],
            "0006 - LanguageBaseAttributeIDList": [unsigned(0x656e), unsigned(106), unsigned(0x0100)],
            "0009 - BluetoothProfileDescriptorList": [[uuid16(0x1124), unsigned(0x0101)] as [Any]],
            "000D - AdditionalProtocolDescriptorLists": [protocolStack(0x13)],
            "0100 - ServiceName": "iPad Use HID",
            "0201 - HIDParserVersion": unsigned(0x0111),
            "0202 - HIDDeviceSubclass": unsigned(0xc0, bytes: 1),
            "0203 - HIDCountryCode": unsigned(0, bytes: 1),
            "0204 - HIDVirtualCable": boolean(true),
            "0205 - HIDReconnectInitiate": boolean(reconnect),
            "0206 - HIDDescriptorList": [[unsigned(0x22, bytes: 1), descriptor]],
            "0207 - HIDLANGIDBaseList": [[unsigned(0x0409), unsigned(0x0100)]],
            "020A - HIDRemoteWake": boolean(false),
            "020D - HIDNormallyConnectable": boolean(true),
            "020E - HIDBootDevice": boolean(false)
        ]
    }
}
