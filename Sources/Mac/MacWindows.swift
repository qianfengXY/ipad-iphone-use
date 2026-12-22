import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One ordinary application window on this Mac. `frame` uses global display points with a top-left origin.
struct MacWindow {
    let id: CGWindowID
    let pid: pid_t
    let app: String
    let bundle: String
    let title: String
    let frame: CGRect
    let onScreen: Bool

    var summary: Object {
        ["window": Int(id), "app": app, "bundle": bundle, "title": title, "onScreen": onScreen,
         "widthPoints": Int(frame.width), "heightPoints": Int(frame.height)]
    }
}

/// Carries one ScreenCaptureKit callback result back to a synchronous caller.
private final class Handoff<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var result: Result<Value, Error>?

    func finish(_ value: Result<Value, Error>) {
        lock.withLock { result = value }
        done.signal()
    }

    func wait(seconds: Double) throws -> Value {
        guard done.wait(timeout: .now() + seconds) == .success, let value = lock.withLock({ result }) else {
            throw ServiceError("mac_capture_timeout", "读取 Mac 窗口超时，请确认屏幕未锁定后重试。")
        }
        return try value.get()
    }
}

enum MacScreen {
    private static func denied(_ error: Error?) -> ServiceError {
        ServiceError("screen_recording_denied",
                     "无法读取 Mac 窗口。请在「系统设置 → 隐私与安全性 → 屏幕与系统录音」允许 iPad & iPhone Use。",
                     details: ["reason": error.map { String(describing: $0) } ?? ""])
    }

    static func content() throws -> SCShareableContent {
        // A process that never touched the window server aborts inside ScreenCaptureKit; this call connects it.
        _ = CGMainDisplayID()
        let box = Handoff<SCShareableContent>()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            if let content { box.finish(.success(content)) } else { box.finish(.failure(denied(error))) }
        }
        return try box.wait(seconds: 6)
    }

    static func windows(in content: SCShareableContent) -> [MacWindow] {
        content.windows.compactMap { window in
            guard let owner = window.owningApplication, window.windowLayer == 0,
                  window.frame.width >= 80, window.frame.height >= 60 else { return nil }
            return MacWindow(id: window.windowID, pid: owner.processID, app: owner.applicationName,
                             bundle: owner.bundleIdentifier, title: window.title ?? "",
                             frame: window.frame, onScreen: window.isOnScreen)
        }
    }

    /// Captures one window even when other windows cover it. Returns the image and pixels per point.
    static func image(of window: MacWindow, in content: SCShareableContent) throws -> (image: CGImage, scale: CGFloat) {
        guard let source = content.windows.first(where: { $0.windowID == window.id }) else {
            throw ServiceError("mac_window_gone", "目标窗口已关闭。")
        }
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let scale = max(1, CGFloat(filter.pointPixelScale))
        let setup = SCStreamConfiguration()
        setup.width = max(1, Int((source.frame.width * scale).rounded()))
        setup.height = max(1, Int((source.frame.height * scale).rounded()))
        setup.showsCursor = false
        setup.ignoreShadowsSingleWindow = true
        let box = Handoff<CGImage>()
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: setup) { image, error in
            if let image { box.finish(.success(image)) } else { box.finish(.failure(denied(error))) }
        }
        return (try box.wait(seconds: 6), scale)
    }

    static func encode(_ image: CGImage, scale: Double, png: Bool) throws -> (data: Data, width: Int, height: Int) {
        var output = image
        if scale < 1 {
            let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw ServiceError("mac_encode_failed", "无法缩放窗口图像。")
            }
            canvas.interpolationQuality = .high
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = canvas.makeImage() else { throw ServiceError("mac_encode_failed", "无法缩放窗口图像。") }
            output = scaled
        }
        let data = NSMutableData()
        let kind = (png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let sink = CGImageDestinationCreateWithData(data, kind, 1, nil) else {
            throw ServiceError("mac_encode_failed", "无法编码窗口图像。")
        }
        CGImageDestinationAddImage(sink, output, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(sink) else { throw ServiceError("mac_encode_failed", "无法编码窗口图像。") }
        return (data as Data, output.width, output.height)
    }
}
