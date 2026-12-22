import CoreVideo
import Foundation

// Sample a fixed grid directly in the video buffer. Small codec noise is common even on a still screen.
struct FrameFingerprint {
    private let width: Int
    private let height: Int
    private let samples: [UInt8]

    init?(_ buffer: CVPixelBuffer) {
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let bgra = type == kCVPixelFormatType_32BGRA
        let luma = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard width > 0, height > 0, bgra || luma,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = bgra ? CVPixelBufferGetBaseAddress(buffer) : CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        guard let pixels = base?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = bgra ? CVPixelBufferGetBytesPerRow(buffer) : CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let columns = min(width, 64), rows = min(height, 44)
        var values = [UInt8]()
        values.reserveCapacity(columns * rows)
        for y in 0..<rows {
            let line = pixels.advanced(by: ((2*y + 1) * height / (2*rows)) * stride)
            for x in 0..<columns {
                let column = (2*x + 1) * width / (2*columns)
                if bgra {
                    let p = line.advanced(by: 4 * column)
                    values.append(UInt8((Int(p[0]) + 2*Int(p[1]) + Int(p[2])) / 4))
                } else {
                    values.append(line[column])
                }
            }
        }
        samples = values
    }

    // Nearly black all over, as a sleeping lock screen is.
    var isDark: Bool { !samples.isEmpty && samples.reduce(0) { $0 + Int($1) } / samples.count < 24 }

    func matches(_ other: FrameFingerprint, delta: Int, permille: Int) -> Bool {
        guard width == other.width, height == other.height else { return false }
        var changed = 0
        for i in samples.indices where abs(Int(samples[i]) - Int(other.samples[i])) > delta {
            changed += 1
            if changed > samples.count * permille / 1000 { return false }
        }
        return true
    }
}
