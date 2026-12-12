import CoreFoundation
import Foundation

struct PixelScroll {
    let dx: Int
    let dy: Int

    init(_ fields: Object, host: InputHost) throws {
        func axis(_ name: String) throws -> Int {
            guard let value = fields[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  let pixels = Int(exactly: value.doubleValue), (-32768...32768).contains(pixels) else {
                throw ServiceError("invalid_argument", "滚动量 \(name) 须为 −32768 至 32768 之间的原生像素整数。")
            }
            return pixels
        }
        dx = try axis("dx")
        dy = try axis("dy")
        if host == .iphone && dx != 0 {
            throw ServiceError("horizontal_scroll_unsupported", "iPhone 横向滚轮可能触发页面导航。此次请求未发送。")
        }
    }

    private struct Axis: Decodable {
        let pixelsPerTick: Double
        let minimumTicks: Int

        func convert(_ pixels: Int) throws -> (ticks: Int, promoted: Bool) {
            guard pixelsPerTick.isFinite, pixelsPerTick > 0, (1...ScrollDelta.limit).contains(minimumTicks) else {
                throw ServiceError("scroll_calibration", "滚动标定中的像素/格或最小格数无效。")
            }
            let requested = Double(abs(pixels)) / pixelsPerTick
            let rounded = requested.rounded()
            guard rounded <= Double(ScrollDelta.limit) else {
                throw ServiceError("invalid_argument", "换算后的滚轮量超过单次发送上限，请分次滚动。")
            }
            let count = max(minimumTicks, Int(rounded))
            // The internal HID worker uses the original signed tick convention.
            return (pixels > 0 ? -count : count, requested < Double(minimumTicks))
        }
    }

    func convert(host: InputHost, calibrationURL: URL?, measuredAxes: Object? = nil) throws -> (x: Int, y: Int, promoted: Bool, minimumY: Double) {
        if dx == 0 && dy == 0 { return (0, 0, false, 0) }
        let runtime = AppPaths.run.appendingPathComponent("scroll-calibration.json")
        let resource: URL? = AppPaths.resources.appendingPathComponent("scroll-calibration.json")
        let axes: [String: Axis]
        if let measuredAxes {
            let data = try JSONSerialization.data(withJSONObject: measuredAxes)
            axes = try JSONDecoder().decode([String: Axis].self, from: data)
        } else {
            guard let url = calibrationURL ?? (FileManager.default.fileExists(atPath: runtime.path) ? runtime : resource) else {
                throw ServiceError("scroll_calibration", "缺少滚动标定。请在此设备上运行 calibrate。")
            }
            do {
                let data = try Data(contentsOf: url)
                let profiles = try JSONDecoder().decode([String: [String: Axis]].self, from: data)
                axes = profiles[host.rawValue] ?? [:]
            } catch {
                throw ServiceError("scroll_calibration", "无法读取滚动标定文件，请检查文件格式和权限。")
            }
        }
        func convertAxis(_ pixels: Int, name: String) throws -> (ticks: Int, promoted: Bool) {
            if pixels == 0 { return (0, false) }
            guard let axis = axes[name] else {
                throw ServiceError("scroll_calibration", "缺少 \(host.rawValue) 的 \(name) 轴标定。")
            }
            return try axis.convert(pixels)
        }
        let x = try convertAxis(dx, name: "x")
        let y = try convertAxis(dy, name: "y")
        return (x.ticks, y.ticks, x.promoted || y.promoted, axes["y"].map { $0.pixelsPerTick * Double($0.minimumTicks) } ?? 0)
    }

    // A minimum pulse may be larger than the remaining distance. Only continue when it can
    // improve a measured undershoot, never after an overshoot, no motion or unknown motion.
    func correction(after travel: Int, minimumY: Double) -> Int? {
        let remaining = dy - travel
        guard dx == 0, travel != 0, dy.signum() == travel.signum(), remaining.signum() == dy.signum(),
              Double(abs(remaining)) >= max(0.55 * minimumY, 0.12 * Double(abs(dy)))
                || Double(abs(remaining)) >= 0.3 * Double(abs(dy)) else { return nil }
        return remaining
    }
}
