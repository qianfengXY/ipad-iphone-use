import CoreGraphics
import Foundation
import ImageIO

// Match the same pair of cursor silhouettes at several display-relative scales.
struct CursorWindow {
    static let grid = 104
    static let anchor = 40
    let span: Int
    var inset: Int { native(Self.anchor) }
    func native(_ sample: Int) -> Int {
        Int((Double(span) * Double(sample) / Double(Self.grid)).rounded())
    }
}

func patch(_ image: CGImage, at point: [Int], window: CursorWindow) -> [UInt8]? {
    let side = CursorWindow.grid
    let rect = CGRect(x: point[0] - window.inset, y: point[1] - window.inset, width: window.span, height: window.span)
    guard CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(rect),
          let crop = image.cropping(to: rect) else { return nil }
    var pixels = [UInt8](repeating: 0, count: side * side)
    return pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.interpolationQuality = .medium
        context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
        return true
    } ? pixels : nil
}

func load(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

struct Spot: Encodable {
    let expected: [Int]
    let bounds: [Int]
    let changedPixels: Int
    let cursorSized: Bool
}

func changes(_ first: CGImage, _ second: CGImage, at point: [Int], window: CursorWindow) -> (Spot, Set<Int>)? {
    guard let a = patch(first, at: point, window:window), let b = patch(second, at: point, window:window) else { return nil }
    let mask = Set(a.indices.filter { abs(Int(a[$0]) - Int(b[$0])) >= 40 })
    return (spot(mask, at:point, window:window), mask)
}

func spot(_ mask: Set<Int>, at point: [Int], window: CursorWindow) -> Spot {
    let x=mask.map { $0 % CursorWindow.grid }, y=mask.map { $0 / CursorWindow.grid }
    guard let l=x.min(), let r=x.max(), let t=y.min(), let btm=y.max() else {
        return Spot(expected:point, bounds:[], changedPixels:0, cursorSized:false)
    }
    let bounds = [point[0] - window.inset + window.native(l), point[1] - window.inset + window.native(t),
                  point[0] - window.inset + window.native(r), point[1] - window.inset + window.native(btm)]
    let sized = (12...54).contains(r-l+1) && (12...56).contains(btm-t+1)
        && (100...1700).contains(mask.count) && (-34...12).contains(l-40) && (-34...12).contains(t-40)
    return Spot(expected:point, bounds:bounds, changedPixels:mask.count, cursorSized:sized)
}

// Widget highlights and the pointer can change in the same patch. Isolate spatially
// disconnected components and still require matching, cursor-sized shapes at both targets.
func cursorComponents(_ mask: Set<Int>, at point: [Int], window: CursorWindow) -> [Set<Int>] {
    var unseen=mask, candidates:[Set<Int>]=[]
    while let seed=unseen.popFirst() {
        var queue=[seed], component:Set<Int>=[seed]
        while let index=queue.popLast() {
            let x=index % CursorWindow.grid, y=index / CursorWindow.grid
            for yy in max(0,y-1)...min(CursorWindow.grid-1,y+1) {
                for xx in max(0,x-1)...min(CursorWindow.grid-1,x+1) {
                    let neighbor=yy*CursorWindow.grid+xx
                    if unseen.remove(neighbor) != nil {
                        queue.append(neighbor)
                        component.insert(neighbor)
                    }
                }
            }
        }
        if component.count>=100 && spot(component,at:point,window:window).cursorSized { candidates.append(component) }
    }
    return candidates
}

struct Result: Encodable {
    let windowPixels: Int
    let spots: [Spot]
    let translatedMaskIoU: Double
    let componentMaskIoU: Double
    let matchesPointerMovement: Bool
}
// Integer rounding can shift a correctly delivered pointer by one native pixel.
func translatedOverlap(_ first: Set<Int>, _ second: Set<Int>) -> Double {
    var best = 0.0
    for dx in -2...2 {
        for dy in -2...2 {
            let shifted = Set(second.map { $0 + dx + dy*CursorWindow.grid })
            best = max(best, Double(first.intersection(shifted).count) / Double(max(1, first.union(shifted).count)))
        }
    }
    return best
}
func compare(_ a: CGImage, _ b: CGImage, first: [Int], second: [Int], window: CursorWindow) -> Result? {
    guard let (s1,m1) = changes(a,b,at:first,window:window),
          let (s2,m2) = changes(a,b,at:second,window:window) else { return nil }
    let overlap = translatedOverlap(m1,m2)
    let whole = s1.cursorSized && s2.cursorSized && overlap >= 0.55
    var components = 0.0
    if !whole {
        let candidates = cursorComponents(m2,at:second,window:window)
        for left in cursorComponents(m1,at:first,window:window) {
            for right in candidates { components = max(components,translatedOverlap(left,right)) }
        }
    }
    return Result(windowPixels:window.span, spots:[s1,s2],translatedMaskIoU:overlap,componentMaskIoU:components,
                  matchesPointerMovement:whole || components >= 0.85)
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 6, let a = load(args[0]), let b = load(args[1]), a.width == b.width, a.height == b.height,
      let x1 = Int(args[2]), let y1 = Int(args[3]), let x2 = Int(args[4]), let y2 = Int(args[5]),
      (0..<a.width).contains(x1), (0..<a.width).contains(x2),
      (0..<a.height).contains(y1), (0..<a.height).contains(y2) else {
    FileHandle.standardError.write(Data("原图尺寸或目标坐标无效。\n".utf8))
    exit(1)
}
let shortEdge = min(a.width,a.height)
var result: Result?
for divisor in [16, 32, 8] {
    let span = max(12, shortEdge / divisor)
    // Independently compare two disjoint native regions. Identical or overlapping command
    // locations provide no evidence that one cursor travelled between them.
    guard max(abs(x2-x1),abs(y2-y1)) >= span else { continue }
    guard let check = compare(a,b,first:[x1,y1],second:[x2,y2],window:CursorWindow(span:span)) else { continue }
    if result == nil { result = check }
    if check.matchesPointerMovement { result = check; break }
}
guard let result else {
    FileHandle.standardError.write(Data("两处指针比较区域超出画面或彼此重叠。\n".utf8))
    exit(1)
}
FileHandle.standardOutput.write(try JSONEncoder().encode(result))
