import CoreGraphics
import Foundation

/// A self-locating row of base-four cells. Only the calibration page emits the current session token.
enum CalibrationReadout {
    // Sentinels bookend 10 bytes: magic, 16-bit session token, 24-bit X and Y, and CRC-8/ATM.
    static let palette = [0x2025cc, 0xebd823, 0x24d1df, 0x42b529, 0xe72324, 0xec21cf]
    private static let cells = 42

    static func decode(_ image: CGImage, token: UInt16) -> [Int]? {
        let scale = min(1, 620.0 / Double(image.width), 900.0 / Double(image.height))
        let width = max(1,Int(Double(image.width)*scale)), height = max(1,Int(Double(image.height)*scale))
        guard width >= cells*2, let space = CGColorSpace(name:CGColorSpace.sRGB),
              let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                      space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data?.assumingMemoryBound(to:UInt8.self) else { return nil }
        context.interpolationQuality = .none
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))

        func near(_ p: UnsafePointer<UInt8>, _ color: Int) -> Bool {
            abs(Int(p[0]) - (color >> 16)) <= 48 && abs(Int(p[1]) - (color >> 8 & 255)) <= 48 &&
                abs(Int(p[2]) - (color & 255)) <= 48
        }
        func payload(_ row: UnsafePointer<UInt8>, start: Double, pitch: Double) -> [Int]? {
            var data = [Int](repeating:0,count:10)
            for cell in 1..<(cells-1) {
                let x = Int((start+Double(cell)*pitch).rounded())
                guard (0..<width).contains(x), let digit = (0..<4).first(where:{ near(row+4*x,palette[$0]) }) else { return nil }
                let index = (cell-1)/4
                data[index] = data[index]*4 + digit
            }
            guard data[0] == 0x49, (data[1]<<8 | data[2]) == Int(token) else { return nil }
            var crc = 0
            for byte in data.dropLast() {
                crc ^= byte
                for _ in 0..<8 { crc = ((crc<<1) ^ ((crc & 128 != 0) ? 7 : 0)) & 255 }
            }
            guard crc == data.last else { return nil }
            return [data[3]<<16 | data[4]<<8 | data[5], data[6]<<16 | data[7]<<8 | data[8]]
        }
        for y in stride(from:0,to:height,by:2) {
            let row = UnsafePointer(bytes + 4*y*width)
            var x = 0, header: Range<Int>?
            while x < width {
                let pixel = row+4*x
                if near(pixel,palette[4]) {
                    let begin = x
                    repeat { x += 1 } while x < width && near(row+4*x,palette[4])
                    if x-begin >= 2 { header = begin..<x }
                } else if let left = header, near(pixel,palette[5]) {
                    let begin = x
                    repeat { x += 1 } while x < width && near(row+4*x,palette[5])
                    let start = Double(left.lowerBound+left.upperBound-1)/2
                    let end = Double(begin+x-1)/2
                    let pitch = (end-start)/Double(cells-1)
                    guard pitch >= 2, abs(Double(left.count)-pitch) <= max(2,pitch*0.35),
                          abs(Double(x-begin)-pitch) <= max(2,pitch*0.35) else { continue }
                    if let position = payload(row,start:start,pitch:pitch) { return position }
                } else { x += 1 }
            }
        }
        return nil
    }

    static func script(token: UInt16) -> String {
        let colors = palette.map { "'#" + String(format:"%06x",$0) + "'" }.joined(separator:",")
        return """
        const colors=[\(colors)],token=\(token),g=strip.getContext('2d');
        function draw(x,y){let b=[73,token>>8,token&255,(x>>16)&255,(x>>8)&255,x&255,(y>>16)&255,(y>>8)&255,y&255],c=0;
        for(let v of b){c^=v;for(let i=0;i<8;i++)c=((c<<1)^((c&128)?7:0))&255}b.push(c);
        function cell(i,n){g.fillStyle=colors[n];g.fillRect(i,0,1,1)}cell(0,4);let i=1;
        for(let v of b)for(let k of [6,4,2,0])cell(i++,(v>>k)&3);cell(i,5)}
        """
    }
}
