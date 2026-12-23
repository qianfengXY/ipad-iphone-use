import Foundation

/// Follow the Mac's language unless the user picks one. The choice is stored where macOS keeps
/// its own per-app language, so System Settings and the app always agree.
enum AppLanguage: Int, CaseIterable {
    case system, chinese, english
    private static let key = "AppleLanguages"

    /// Chinese when the first preferred language is Chinese. Anything else, or nothing, is English.
    static func isChinese(_ languages: [String]?) -> Bool {
        languages?.first?.lowercased().hasPrefix("zh") == true
    }
    static func saved(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> Self {
        guard let domain, let languages = defaults.persistentDomain(forName:domain)?[key] as? [String], !languages.isEmpty else { return .system }
        return isChinese(languages) ? .chinese : .english
    }
    func save(in defaults: UserDefaults = .standard) {
        switch self {
        case .system: defaults.removeObject(forKey:Self.key)
        case .chinese: defaults.set(["zh-Hans"],forKey:Self.key)
        case .english: defaults.set(["en"],forKey:Self.key)
        }
    }
    static var systemIsChinese: Bool {
        isChinese(UserDefaults.standard.persistentDomain(forName:UserDefaults.globalDomain)?[key] as? [String])
    }
    var showsChinese: Bool { self == .system ? Self.systemIsChinese : self == .chinese }
    var title: String {
        switch self {
        case .system: return L("跟随系统","Same as Mac")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
}

/// Client names and other text sent between our processes stay as they are.
enum AppText {
    /// Set once at launch. Only the first setup screen changes it, before any window exists.
    static var chinese: Bool = {
        if let forced = ProcessInfo.processInfo.environment["DEVICEUSE_LANGUAGE"] { return AppLanguage.isChinese([forced]) }
        return AppLanguage.isChinese(Locale.preferredLanguages)
    }()
}

func L(_ zh: String, _ en: String) -> String { AppText.chinese ? zh : en }

/// Messages from the background services are written in Chinese. Translate the ones a person
/// can meet in the app, and show anything else unchanged so no detail is lost.
func serviceText(_ text: String) -> String { AppText.chinese ? text : ServiceText.english(text) }
