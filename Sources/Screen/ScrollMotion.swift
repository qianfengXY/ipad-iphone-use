import CoreGraphics
import Foundation

/// Measures viewport travel: content moving up or left produces a positive result.
enum ScrollMotion {
    private struct Match {
        let dx: Double
        let dy: Double
        let x: Double
        let y: Double
    }

    private static func result(_ dx: Int, _ dy: Int, method: String) -> [String: Any] {
        ["moved": dx != 0 || dy != 0, "actualPixels": ["dx": dx, "dy": dy], "measurement": method]
    }

    static func measure(before: CGImage, after: CGImage, x: Int, y: Int,
                        dx: Int, dy: Int) -> [String: Any] {
        let unknown: [String: Any] = ["moved": NSNull(), "actualPixels": NSNull(), "measurement": "inconclusive"]
        guard before.width == after.width, before.height == after.height,
              x >= 0, x < before.width, y >= 0, y < before.height else { return unknown }
        let w = CGFloat(before.width), h = CGFloat(before.height)
        // Limit fixed chrome and adjacent panes while retaining overlap along the scroll axis.
        let left = dx == 0 ? max(0, CGFloat(x) - 0.20*w) : 0.025*w
        let right = dx == 0 ? min(w, CGFloat(x) + 0.20*w) : 0.975*w
        let top = dy == 0 ? max(0.07*h, CGFloat(y) - 0.35*h) : 0.07*h
        let bottom = dy == 0 ? min(0.94*h, CGFloat(y) + 0.35*h) : 0.94*h
        let region = CGRect(x: left, y: top, width: right-left, height: bottom-top).integral
        guard region.width >= 20, region.height >= 20,
              let a = before.cropping(to: region), let b = after.cropping(to: region),
              let first = Gray(a), let second = Gray(b) else { return unknown }
        let difference = first.changes(from: second)
        if difference.still && difference.textured { return result(0, 0, method: "stationary_pixels") }
        // Repeated table cells often have identical texture one or two rows away.
        // In flat-color interfaces use the visible label identities to break that ambiguity.
        if !difference.fewTones, (dx == 0 || dy == 0),
           let displacement = first.translation(to: second, horizontal: dy == 0) {
            return result(dy == 0 ? displacement : 0, dx == 0 ? displacement : 0, method: "matching_patches")
        }

        // Full-width lines survive crop boundaries and remain recognizable after a large sweep.
        guard let old = try? recognizeScreen(before), let new = try? recognizeScreen(after) else { return unknown }
        func labels(_ rows: [[String: Any]]) -> [String: CGRect] {
            var single: [String: CGRect] = [:]
            var duplicates = Set<String>()
            for row in rows {
                guard let text = row["text"] as? String, let x = row["x"] as? Int, let y = row["y"] as? Int,
                      let width = row["width"] as? Int, let height = row["height"] as? Int else { continue }
                let rect = CGRect(x:x, y:y, width:width, height:height)
                guard region.intersects(rect) else { continue }
                let key = String(text.lowercased().filter { $0.isLetter || $0.isNumber })
                guard key.count >= 2 else { continue }
                if single.updateValue(rect, forKey:key) != nil { duplicates.insert(key) }
            }
            for key in duplicates { single.removeValue(forKey:key) }
            return single
        }
        let oldLabels = labels(old), newLabels = labels(new)
        let matches: [Match] = oldLabels.compactMap { key, p in
            guard let q = newLabels[key] else { return nil }
            let vx = p.midX-q.midX, vy = p.midY-q.midY
            guard (dx != 0 || abs(vx) <= 25), (dy != 0 || abs(vy) <= 25) else { return nil }
            return Match(dx:dx == 0 ? 0 : vx, dy:dy == 0 ? 0 : vy, x:p.midX, y:p.midY)
        }
        let moving = matches.filter { max(abs($0.dx), abs($0.dy)) > 9 }
        var best: [Match] = []
        for m in moving {
            let similar = moving.filter { abs($0.dx-m.dx) <= 14 && abs($0.dy-m.dy) <= 14 }
            if similar.count > best.count { best = similar }
        }
        if best.count >= 2, best.count * 2 > moving.count, best.count * 3 >= matches.count,
           let origin = best.first, best.contains(where: { hypot($0.x-origin.x, $0.y-origin.y) >= 30 }) {
            return result(Int(median(best.map(\.dx)).rounded()), Int(median(best.map(\.dy)).rounded()), method:"matching_labels")
        }

        // Animated thumbnails may keep changing at a scroll boundary. Require stationary
        // labels distributed through the content, away from both fixed navigation bars.
        let still = matches.filter { abs($0.dx) <= 6 && abs($0.dy) <= 6 && $0.y > 0.16*h && $0.y < 0.88*h }
        let positions = still.map { dy != 0 ? $0.y : $0.x }
        let span = (positions.max() ?? 0) - (positions.min() ?? 0)
        if difference.changedFraction <= 0.30, still.count >= 4, still.count * 3 >= matches.count * 2,
           span > (dy != 0 ? region.height : region.width) * 0.27 {
            return result(0, 0, method:"stationary_labels")
        }
        return unknown
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(), mid = sorted.count/2
        return sorted.count.isMultiple(of:2) ? (sorted[mid-1]+sorted[mid])/2 : sorted[mid]
    }

    /// Coarse block matching uses distinct texture, not just a change in brightness.
    private struct Gray {
        let pixels: [UInt8]
        let width: Int
        let height: Int
        let nativeWidth: Int
        let nativeHeight: Int

        init?(_ image: CGImage) {
            nativeWidth = image.width
            nativeHeight = image.height
            let scale = min(1, 420 / Double(max(image.width,image.height)))
            let w = max(1, Int((Double(image.width)*scale).rounded()))
            let h = max(1, Int((Double(image.height)*scale).rounded()))
            guard w >= 10, h >= 10 else { return nil }
            width = w; height = h
            var buffer = [UInt8](repeating:0, count:w*h)
            let ok = buffer.withUnsafeMutableBytes { bytes -> Bool in
                guard let ctx = CGContext(data:bytes.baseAddress, width:w, height:h, bitsPerComponent:8,
                                          bytesPerRow:w, space:CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(image, in:CGRect(x:0,y:0,width:w,height:h))
                return true
            }
            guard ok else { return nil }
            pixels = buffer
        }

        func changes(from other: Gray) -> (still: Bool, textured: Bool, fewTones: Bool, changedFraction: Double) {
            var edges = 0, changed = 0
            var tones = Array(repeating: 0, count: 32)
            var changeTiles = Set<Int>(), edgeTiles = Set<Int>()
            for y in 1..<height {
                for x in 1..<width {
                    let i = y*width+x, p = Int(pixels[i])
                    tones[p / 8] += 1
                    let tile = (y*10/height)*10 + x*10/width
                    if abs(p - Int(other.pixels[i])) > 15 { changed += 1; changeTiles.insert(tile) }
                    if max(abs(p-Int(pixels[i-1])), abs(p-Int(pixels[i-width]))) > 15 {
                        edges += 1
                        edgeTiles.insert(tile)
                    }
                }
            }
            return (changed == 0 || (changed*200 < pixels.count && changeTiles.count <= 8),
                    edges > 45 && edgeTiles.count >= 4,
                    tones.sorted(by: >).prefix(3).reduce(0, +) > (height-1)*(width-1)*3/4,
                    Double(changed)/Double((height-1)*(width-1)))
        }

        func translation(to other: Gray, horizontal: Bool) -> Int? {
            let axis = horizontal ? width : height
            let stride = horizontal ? 1 : width
            let radius = 4, limit = Int(Double(axis)*0.78)
            guard limit > 6 else { return nil }
            var votes: [(delta:Int,x:Int,y:Int)] = []
            for y in Swift.stride(from:radius, to:height-radius, by:max(7,height/15)) {
                for x in Swift.stride(from:radius, to:width-radius, by:max(7,width/12)) {
                    let position = horizontal ? x : y
                    let offsets = Swift.stride(from:-radius, through:radius, by:2).flatMap { v in
                        Swift.stride(from:-radius, through:radius, by:2).map { u in (y+v)*width+x+u }
                    }
                    let sample = offsets.map { Int(pixels[$0]) }
                    guard sample.max()! - sample.min()! >= 42 else { continue }
                    let lo = max(-limit, radius-position), hi = min(limit, axis-radius-1-position)
                    var costs = [Int](); costs.reserveCapacity(hi-lo+1)
                    for shift in lo...hi {
                        var cost = 0
                        for i in offsets.indices { cost += abs(sample[i] - Int(other.pixels[offsets[i]+shift*stride])) }
                        costs.append(cost)
                    }
                    guard let best = costs.indices.min(by:{ costs[$0] < costs[$1] }), costs[best] <= 12*sample.count else { continue }
                    let rival = costs.indices.filter { abs($0-best) > 3 }.map { costs[$0] }.min() ?? Int.max
                    guard rival > costs[best]+5*sample.count else { continue }
                    votes.append((-(lo+best),x,y))
                }
            }
            var best: [(delta:Int,x:Int,y:Int)] = []
            for vote in votes where abs(vote.delta) > 1 {
                let cluster = votes.filter { abs(vote.delta-$0.delta) <= 2 }
                if cluster.count > best.count { best = cluster }
            }
            guard best.count >= 4, best.count*2 > votes.count, let q = best.first,
                  best.contains(where:{ abs($0.x-q.x) > width/4 || abs($0.y-q.y) > height/5 }) else { return nil }
            let native = horizontal ? nativeWidth : nativeHeight
            return Int((ScrollMotion.median(best.map { Double($0.delta) }) * Double(native) / Double(axis)).rounded())
        }
    }
}
