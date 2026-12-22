import CoreMediaIO
import Foundation

// Process-local CMIO discovery only. No capture session or media input is opened.
func setScreenDiscovery(_ allowed: Bool) -> OSStatus {
    var address = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var enabled: UInt32 = allowed ? 1 : 0
    return CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                           UInt32(MemoryLayout.size(ofValue: enabled)), &enabled)
}
