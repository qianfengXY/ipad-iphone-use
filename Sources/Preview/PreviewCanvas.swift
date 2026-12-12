import AppKit

final class PreviewCanvas: NSView {
    private(set) var image: CGImage?
    private var sourceSize = CGSize.zero
    private(set) var action: PreviewAction?
    private(set) var stamp: (sequence: UInt64, capturedAt: Double)?
    var didDraw: (() -> Void)?

    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { false }

    func update(_ change: PreviewUpdate) {
        if let image = change.image, let width = change.packet.width, let height = change.packet.height {
            self.image = image
            sourceSize = CGSize(width: width, height: height)
            if let seq = change.packet.sequence, let at = change.packet.capturedAt { stamp = (seq, at) }
        }
        let redraw = change.image != nil || action != nil || change.packet.action != nil
        action = change.packet.action
        if redraw { needsDisplay = true }
    }

    func clear() {
        image = nil
        sourceSize = .zero
        action = nil
        stamp = nil
        needsDisplay = true
    }

    var imageRect: CGRect {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return .zero }
        let scale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
        let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func point(_ x: Int, _ y: Int, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + CGFloat(x) / sourceSize.width * rect.width,
                y: rect.maxY - CGFloat(y) / sourceSize.height * rect.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.095, alpha: 1)
        background.setFill()
        bounds.intersection(dirtyRect).fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else {
            let text = NSAttributedString(string: "等待设备画面", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                                   .foregroundColor: NSColor(white: 0.72, alpha: 1)])
            text.draw(at: CGPoint(x: bounds.midX - text.size().width/2, y: bounds.midY - text.size().height/2))
            return
        }
        let rect = imageRect
        context.interpolationQuality = .medium
        context.draw(image, in: rect)
        if let action {
            let age = ProcessInfo.processInfo.systemUptime - action.at
            if (0..<1).contains(age),
               action.screenWidth.map({ CGFloat($0) == sourceSize.width }) ?? true,
               action.screenHeight.map({ CGFloat($0) == sourceSize.height }) ?? true {
                context.saveGState()
                context.clip(to: rect)
                context.setAlpha(min(1, (1 - age) / 0.55))
                draw(action, in: rect)
                context.restoreGState()
            }
        }
        didDraw?()
    }

    private func draw(_ item: PreviewAction, in rect: CGRect) {
        let ink = NSColor(srgbRed: 0.12, green: 0.86, blue: 0.80, alpha: 1)
        if let x = item.x, let y = item.y {
            var last = point(x, y, in: rect)
            let path = NSBezierPath()
            path.move(to: last)
            if item.type == "scroll", let dx = item.dx, let dy = item.dy, dx != 0 || dy != 0 {
                // AppKit's Y axis points up. Leave the origin ring on the hovered row.
                let distance = hypot(CGFloat(dx), CGFloat(dy))
                let ux = CGFloat(dx) / distance, uy = -CGFloat(dy) / distance
                let tip = CGPoint(x: last.x + 30 * ux, y: last.y + 30 * uy)
                path.line(to: tip)
                path.line(to: CGPoint(x: tip.x - 7 * ux - 5 * uy, y: tip.y - 7 * uy + 5 * ux))
                path.move(to: tip)
                path.line(to: CGPoint(x: tip.x - 7 * ux + 5 * uy, y: tip.y - 7 * uy - 5 * ux))
            } else if let tx = item.toX, let ty = item.toY {
                for pair in item.path ?? [] where pair.count == 2 { path.line(to: point(pair[0], pair[1], in: rect)) }
                last = point(tx, ty, in: rect)
                path.line(to: last)
            }
            if path.elementCount > 1 {
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = 5
                NSColor.black.withAlphaComponent(0.72).setStroke()
                path.stroke()
                path.lineWidth = 2.5
                ink.setStroke()
                path.stroke()
            }
            let ring = NSBezierPath(ovalIn: CGRect(x: last.x - 9, y: last.y - 9, width: 18, height: 18))
            ink.withAlphaComponent(0.36).setFill()
            ring.fill()
            ring.lineWidth = 4
            NSColor.black.withAlphaComponent(0.75).setStroke()
            ring.stroke()
            ring.lineWidth = 2
            ink.setStroke()
            ring.stroke()
            return
        }
        let labels = ["key":"按键", "home":"主屏幕", "app_switcher":"App 切换器", "open_app":"打开 App"]
        guard let label = item.type == "type" ? item.length.map({ "输入 \($0) 个字符" }) : labels[item.type] else { return }
        let text = NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                                 .foregroundColor: NSColor.white])
        let pill = CGRect(x: rect.minX + 12, y: rect.minY + 12, width: text.size().width + 20, height: text.size().height + 12)
        NSColor(white: 0.1, alpha: 0.87).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
        text.draw(at: CGPoint(x: pill.minX + 10, y: pill.minY + 6))
    }
}
