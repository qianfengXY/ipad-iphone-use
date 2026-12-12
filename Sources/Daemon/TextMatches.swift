import Foundation

// Vision boxes are in native screenshot pixels. Group overlapping baselines before ordering left-to-right.
struct ScreenWord {
    let text: String
    let x: Int, y: Int, width: Int, height: Int

    init?(_ raw: Object) {
        guard let text = raw["text"] as? String, let x = raw["x"] as? Int, let y = raw["y"] as? Int,
              let width = raw["width"] as? Int, let height = raw["height"] as? Int else { return nil }
        self.text = text; self.x = x; self.y = y; self.width = width; self.height = height
    }

    var centerX: Int { x + width/2 }
    var centerY: Int { y + height/2 }
    var object: Object { ["text": text, "x": x, "y": y, "width": width, "height": height,
                          "centerX": centerX, "centerY": centerY] }

    static func inReadingOrder(_ values: [ScreenWord]) -> [ScreenWord] {
        let sorted = values.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        var result: [ScreenWord] = [], row: [ScreenWord] = []
        for item in sorted {
            if let first = row.first, abs(item.centerY-first.centerY) > max(4, min(first.height, item.height)/2) {
                result += row.sorted { $0.x < $1.x }
                row.removeAll(keepingCapacity: true)
            }
            row.append(item)
        }
        return result + row.sorted { $0.x < $1.x }
    }
}

func normalizedScreenText(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
}
