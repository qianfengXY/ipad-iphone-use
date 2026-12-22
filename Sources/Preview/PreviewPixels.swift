import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

// A native preview packet is one JSON line followed by tightly packed, opaque
// BGRA pixels. The profile travels with the frame so a device change is atomic.
struct PreviewPixels {
    static let format = "bgra8"
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    let bytes: Data
    let profile: Data?

    static func byteCount(width: Int, height: Int) -> Int? {
        guard (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 16 * 1024 * 1024 else { return nil }
        return width * height * 4
    }

    // The wired output normally already has the wire format. Copy exactly the
    // visible columns into storage owned by this subscriber, never camera padding.
    // Missing color information and other formats use the VideoToolbox path.
    init?(bgra buffer: CVPixelBuffer, storage: inout Data) {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              !CVPixelBufferIsPlanar(buffer), let count = Self.byteCount(width:width, height:height),
              let space = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue(), space.model == .rgb,
              let icc = space.copyICCData(), CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard stride >= width * 4, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        var src = vImage_Buffer(data:base, height:vImagePixelCount(height), width:vImagePixelCount(width), rowBytes:stride)
        if storage.count != count { storage = Data(count:count) }
        let copied = storage.withUnsafeMutableBytes { raw -> Bool in
            var dst = vImage_Buffer(data:raw.baseAddress, height:src.height, width:src.width, rowBytes:width * 4)
            return vImageCopyBuffer(&src, &dst, 4, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard copied else { return nil }
        bytes = storage
        profile = icc as Data
    }

    init?(copying image: CGImage) {
        let w = image.width, h = image.height
        guard let count = Self.byteCount(width:w, height:h),
              let space = image.colorSpace, space.model == .rgb else { return nil }
        // Copy only visible pixels. A capture buffer can have padding at the end
        // of every row and must be returned to the camera before socket I/O.
        var data = Data(count:count)
        let copied = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data:raw.baseAddress, width:w, height:h, bitsPerComponent:8,
                                      bytesPerRow:w * 4, space:space, bitmapInfo:Self.bitmapInfo) else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(image, in:CGRect(x:0, y:0, width:w, height:h))
            return true
        }
        guard copied else { return nil }
        bytes = data
        profile = space.copyICCData() as Data?
    }

    static func image(width: Int, height: Int, bytes: Data, profile: Data?) -> CGImage? {
        guard byteCount(width:width, height:height) == bytes.count,
              let provider = CGDataProvider(data:bytes as CFData) else { return nil }
        let space = profile.flatMap { CGColorSpace(iccData:$0 as CFData) } ?? CGColorSpaceCreateDeviceRGB()
        guard space.model == .rgb else { return nil }
        return CGImage(width:width, height:height, bitsPerComponent:8, bitsPerPixel:32,
                       bytesPerRow:width * 4, space:space, bitmapInfo:CGBitmapInfo(rawValue:bitmapInfo),
                       provider:provider, decode:nil, shouldInterpolate:true, intent:.defaultIntent)
    }
}
