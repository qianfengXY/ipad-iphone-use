import CoreFoundation
import Foundation

enum InputAction: String, CaseIterable {
    case move, click, longPress = "long_press", drag, scroll, type, key, home
    case appSwitcher = "app_switcher", openApp = "open_app"
    // Private direct-preview actions, never accepted as a tool or a batch step.
    case doubleHome = "double_home"
    case padNavigation = "ipad_navigation"

    var directOnly: Bool { self == .doubleHome || self == .padNavigation }
}

enum AppSwitcherRoute: String {
    case homeIndicator = "home_indicator"
    case physicalButton = "physical_home_button"
    case unknown = "home_button_unknown"

    init(hasHomeButton: Bool?) {
        switch hasHomeButton {
        case true: self = .physicalButton
        case false: self = .homeIndicator
        default: self = .unknown
        }
    }

    func requireGesture() throws {
        switch self {
        case .homeIndicator: return
        case .physicalButton:
            throw ServiceError("app_switcher_unsupported", "这台设备有实体主屏幕按键。可用 key cmd+tab 切换到最近的 App；要显示 App 卡片，请在设备上连按两次主屏幕按键。")
        case .unknown:
            throw ServiceError("home_button_unknown", "尚未确认这台设备是否有实体主屏幕按键。请用 calibrate <设备> --only hardware --home-button yes 或 no 登记。")
        }
    }
}

protocol InputBackend {
    var status: Object { get }
    func prepareForInput() throws
    func perform(_ action: InputAction, arguments: Object) throws
}

extension InputBackend {
    func prepareForInput() throws {}
}

struct ScrollDelta {
    static let limit = 4096
    let dx: Int
    let dy: Int

    init(_ fields: Object) throws {
        func axis(_ name: String) throws -> Int {
            guard let value = fields[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  let ticks = Int(exactly: value.doubleValue), (-Self.limit...Self.limit).contains(ticks) else {
                throw ServiceError("invalid_argument", "滚动量 \(name) 需要 -\(Self.limit) 至 \(Self.limit) 的整数刻度。")
            }
            return ticks
        }
        dx = try axis("dx")
        dy = try axis("dy")
    }
}
