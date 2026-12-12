import CoreFoundation
import CoreGraphics
import Foundation

struct PixelRegion {
    let rect: CGRect
    let coordinates: [Int]

    init?(_ raw: Any?) throws {
        guard let raw else { return nil }
        guard let values = raw as? [NSNumber], values.count == 4 else {
            throw ServiceError("invalid_argument", "region 需要四个原图像素坐标。")
        }
        let coords = try values.map { value -> Int in
            guard CFGetTypeID(value) != CFBooleanGetTypeID(), let n = Int(exactly: value.doubleValue), n >= 0 else {
                throw ServiceError("invalid_argument", "region 坐标必须是非负整数。")
            }
            return n
        }
        guard coords[2] > coords[0], coords[3] > coords[1] else {
            throw ServiceError("invalid_argument", "region 的右下角必须位于左上角的右下方。")
        }
        coordinates = coords
        rect = CGRect(x: coords[0], y: coords[1], width: coords[2]-coords[0], height: coords[3]-coords[1])
    }

    func crop(_ source: CGImage) throws -> CGImage {
        guard coordinates[2] <= source.width, coordinates[3] <= source.height,
              let cropped = source.cropping(to: rect) else {
            throw ServiceError("invalid_argument", "region 超出当前截图的原始尺寸。")
        }
        return cropped
    }
}
