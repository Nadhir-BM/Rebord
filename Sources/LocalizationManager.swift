// LocalizationManager — English or French, switched live, remembered across launches.
// Same design as DualStream's Localization.swift (LanguageManager + LocalizationTable + L()), with one
// difference: Rebord's source language is English, so English strings are the keys and
// Resources/fr.lproj/Localizable.strings holds the French. The HTML parts of the app get the same table.

import Foundation

enum AppLanguage: String, CaseIterable {
    case system, english = "en", french = "fr"

    /// The language actually used: `.system` follows macOS (French if the Mac is in French, English otherwise).
    var resolvedCode: String {
        switch self {
        case .english: return "en"
        case .french: return "fr"
        case .system: return (Locale.preferredLanguages.first ?? "en").hasPrefix("fr") ? "fr" : "en"
        }
    }
}

enum LocalizationTable {
    nonisolated(unsafe) private static var bundle: Bundle?
    nonisolated(unsafe) private(set) static var code = "en"
    nonisolated(unsafe) private static var webTable: [String: String] = [:]

    static func setLanguage(code newCode: String) {
        code = newCode
        if newCode != "en", let path = Bundle.main.path(forResource: newCode, ofType: "lproj") {
            bundle = Bundle(path: path)
            let file = URL(fileURLWithPath: path).appendingPathComponent("Localizable.strings")
            webTable = (NSDictionary(contentsOf: file) as? [String: String]) ?? [:]
        } else {
            bundle = nil
            webTable = [:]
        }
    }

    static func lookup(_ key: String) -> String {
        guard let bundle else { return key }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }

    /// The whole table, for the HTML pages (web/i18n.js).
    static var webStringsJSON: String {
        let d = (try? JSONSerialization.data(withJSONObject: webTable)) ?? Data("{}".utf8)
        return String(data: d, encoding: .utf8) ?? "{}"
    }
}

final class LocalizationManager {
    static let shared = LocalizationManager()
    private static let defaultsKey = "RebordAppLanguage"

    private(set) var language: AppLanguage
    var onChange: () -> Void = {}

    private init() {
        // First launch: nothing stored yet, so Rebord follows the Mac's language.
        language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: Self.defaultsKey) ?? "") ?? .system
        LocalizationTable.setLanguage(code: language.resolvedCode)
    }

    var code: String { language.resolvedCode }

    func set(_ raw: String) {
        let lang = AppLanguage(rawValue: raw) ?? .system
        guard lang != language else { return }
        language = lang
        UserDefaults.standard.set(lang.rawValue, forKey: Self.defaultsKey)
        // System parts (permission prompts, the Edit menu) follow AppleLanguages at the next launch.
        if lang == .system { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
        else { UserDefaults.standard.set([lang.rawValue], forKey: "AppleLanguages") }
        LocalizationTable.setLanguage(code: lang.resolvedCode)
        onChange()
    }

    /// JavaScript that hands the current table to a page.
    var webScript: String { "window.i18n && i18n.set(\(LocalizationTable.webStringsJSON), '\(code)')" }
}

/// Translates an English source string into the language chosen in Rebord.
func L(_ key: String) -> String { LocalizationTable.lookup(key) }

/// Translates an English format string (%@, %d…) and fills it in.
func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: LocalizationTable.lookup(key), locale: Locale(identifier: LocalizationTable.code), arguments: args)
}
