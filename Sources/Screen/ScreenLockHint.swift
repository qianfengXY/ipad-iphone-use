import CoreGraphics
import Foundation

// Only an explicit system unlock instruction near the bottom of the USB image is positive evidence.
enum ScreenLockHint {
    static func matches(_ text: String) -> Bool {
        let line = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        return ["向上轻扫以解锁", "向上滑动以解锁", "上滑解锁", "轻按主屏幕按钮以解锁", "按下主屏幕按钮以解锁",
                "swipeuptounlock", "presshometounlock"].contains(line)
    }

    static func detected(in image: CGImage) throws -> Bool {
        let w=image.width, h=image.height
        guard let bottom=image.cropping(to:CGRect(x:w/5,y:4*h/5,width:3*w/5,height:h-4*h/5)) else { return false }
        return try recognizeScreen(bottom).contains {
            guard let label=$0["text"] as? String, let confidence=$0["confidence"] as? NSNumber,
                  confidence.doubleValue >= 0.75 else { return false }
            return matches(label)
        }
    }
}
