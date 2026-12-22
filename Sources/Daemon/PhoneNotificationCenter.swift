import CoreGraphics
import Foundation

// Notification Center and an ordinary app can both show the Home indicator.
// Check the two round shortcuts as well. No notification text is needed.
enum PhoneNotificationCenter {
    static func isVisible(in image: CGImage) -> Bool {
        let width = 400, rows = 120
        let ratio = Double(image.height) / Double(image.width)
        guard (1.95...2.35).contains(ratio) else { return false }
        let height = image.width * rows / width
        guard height > 0,
              let strip = image.cropping(to:CGRect(x:0,y:image.height-height,width:image.width,height:height)),
              let context = CGContext(data:nil,width:width,height:rows,bitsPerComponent:8,bytesPerRow:width,
                                      space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return false }
        context.interpolationQuality = .medium
        context.draw(strip,in:CGRect(x:0,y:0,width:width,height:rows))
        let pixels = data.assumingMemoryBound(to:UInt8.self)
        // Normalized coordinates, measured up from the bottom edge.
        func value(_ x: Int, _ y: Int) -> Int { Int(pixels[(rows-1-y)*width+x]) }
        func indicator(_ y: Int) -> Bool {
            let center = value(200,y)
            guard center >= 205 || center <= 50 else { return false }
            for x in stride(from:145,through:255,by:10) {
                guard abs(value(x,y)-center) <= 22,
                      abs(value(x,y-6)-center) >= 45, abs(value(x,y+6)-center) >= 45 else { return false }
            }
            return abs(value(104,y)-center) >= 45 && abs(value(296,y)-center) >= 45
        }
        guard (8...14).contains(where:indicator) else { return false }

        // Look for a glyph inside each disk and a circular boundary. The icons
        // are customizable, so don't depend on the flashlight/camera artwork.
        func shortcut(_ x: Int) -> Bool {
            var low = 255, high = 0
            for y in stride(from:64,through:94,by:2) {
                for i in stride(from:x-15,through:x+15,by:2) {
                    let p = value(i,y)
                    low = min(low,p)
                    high = max(high,p)
                }
            }
            guard high-low >= 75 else { return false }
            for cy in stride(from:74,through:84,by:2) {
                for cx in stride(from:x-5,through:x+5,by:2) {
                    var edges = 0
                    for (dx,dy) in directions {
                        let inside = value(cx+dx*24/100,cy+dy*24/100)
                        let outside = value(cx+dx*35/100,cy+dy*35/100)
                        if abs(inside-outside) >= 9 { edges += 1 }
                    }
                    if edges >= 13 { return true }
                }
            }
            return false
        }
        return shortcut(75) && shortcut(325)
    }

    private static let directions = (0..<16).map { i -> (Int,Int) in
        let a = Double(i) * .pi / 8
        return (Int((100*cos(a)).rounded()),Int((100*sin(a)).rounded()))
    }
}
