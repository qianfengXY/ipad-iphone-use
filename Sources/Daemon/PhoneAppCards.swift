import CoreGraphics
import Foundation

// An iPhone pointer can't swipe the Home indicator like an iPad pointer. In the
// portrait switcher the previous app is centered, with the current app on the
// right. Starting on SpringBoard gives one full-width card instead. Only select
// a card after recognizing the switcher chrome, never by a blind delayed tap.
struct PhoneAppCards: Equatable {
    let left: Int
    let right: Int
    let top: Int
    let bottom: Int
    private static let columns = 240

    static func detect(_ image: CGImage) -> PhoneAppCards? {
        let w = columns, h = image.height * w / image.width
        guard (390...550).contains(h),
              let context = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                                      space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .medium
        context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let pixels = data.assumingMemoryBound(to:UInt8.self)
        func contrast(_ x: Int, _ y: Int, stride: Int) -> Int {
            let i = y*w+x
            return abs(Int(pixels[i-stride])-Int(pixels[i+stride]))
        }
        // The status bar and bottom toolbar are replaced by blurred wallpaper.
        for rows in [2..<h*8/100,h*90/100..<(h-2)] {
            var sharp = 0
            for y in rows {
                for x in 2..<(w-2) where contrast(x,y,stride:1) > 20 || contrast(x,y,stride:w) > 20 {
                    sharp += 1
                }
            }
            guard sharp < 40 else { return nil }
        }
        // Find the actual seams, allowing for small pixel and scale differences.
        func peak(_ range: ClosedRange<Int>, across: Bool) -> (position: Int, hits: Int) {
            var best = (position:0,hits:0)
            for n in range {
                var hits = 0
                for i in 0..<60 {
                    let delta = across ? contrast(80+i*80/60,n,stride:w) : contrast(n,h*(20+i)/100,stride:1)
                    if delta >= 14 { hits += 1 }
                }
                if hits > best.hits { best = (n,hits) }
            }
            return best
        }
        let top = peak(h*14/100...h*16/100,across:true)
        let bottom = peak(h*81/100...h*85/100,across:true)
        guard max(top.hits,bottom.hits) >= 40 else { return nil }
        for (leftBand,rightBand) in [(51...58,179...187),(35...41,198...205)] {
            let left = peak(leftBand,across:false), right = peak(rightBand,across:false)
            guard min(left.hits,right.hits) >= 20, max(left.hits,right.hits) >= 42 else { continue }
            // Small application icon above the card, separated from its leading edge.
            var iconEdges = 0
            for y in (h*14/100-16)..<(h*14/100) {
                for x in (left.position+9)...(left.position+26) where contrast(x,y,stride:1) > 22 {
                    iconEdges += 1
                }
            }
            guard iconEdges >= 14 else { continue }
            return PhoneAppCards(left:left.position,right:right.position,
                                 top:top.hits >= 40 ? top.position : bottom.position-h*68/100,
                                 bottom:bottom.hits >= 40 ? bottom.position : top.position+h*68/100)
        }
        return nil
    }

    func selection(width: Int, height: Int) -> (x: Int, y: Int) {
        let h = height * Self.columns / width
        return ((left+right)*width/(2*Self.columns),(top+(bottom-top)/4)*height/h)
    }
}
