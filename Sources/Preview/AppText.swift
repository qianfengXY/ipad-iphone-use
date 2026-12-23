import Foundation

/// Chinese when the user's preferred language is Chinese, English for everyone else.
/// Client names and other text sent between our processes stay as they are.
enum AppText {
    static let chinese: Bool = {
        let forced = ProcessInfo.processInfo.environment["DEVICEUSE_LANGUAGE"]
        return (forced ?? Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
    }()
}

func L(_ zh: String, _ en: String) -> String { AppText.chinese ? zh : en }

/// Messages from the background services are written in Chinese. Translate the ones a person
/// can meet in the app, and show anything else unchanged so no detail is lost.
func serviceText(_ text: String) -> String { AppText.chinese ? text : ServiceText.english(text) }
