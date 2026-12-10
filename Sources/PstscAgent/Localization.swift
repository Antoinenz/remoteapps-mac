import Foundation

/// Looks up an interface string in Resources/Localizable.xcstrings (compiled into the app's
/// *.lproj folders by scripts/build-app.sh). The key is the English text, so a missing
/// translation, or a run without the app bundle (`swift run`), shows English.
/// Strings with placeholders use String(format:) syntax, e.g. L("Connecting… %d%%", percent).
/// scripts/check-localization.py fails the build if a key is missing from the catalog.
func L(_ english: String, _ arguments: CVarArg...) -> String {
    let text = Bundle.main.localizedString(forKey: english, value: english, table: nil)
    return arguments.isEmpty ? text : String(format: text, arguments: arguments)
}

enum UILanguage {
    /// The localization the system picked for this app, e.g. "en" or "zh-Hans".
    static var current: String { Bundle.main.preferredLocalizations.first ?? "en" }
}
