// DefaultSettingsManager — the settings a new install starts with, and what "Restore defaults" brings back.
//
// The defaults are Resources/DefaultSettings.json: a snapshot of the settings configured on the
// developer's Mac (15 Dec 2026). They apply on a new install, on the first launch, and when someone
// resets. Saved settings always win: an update only adds keys that don't exist yet, it never resets.

import Foundation

enum DefaultSettingsManager {
    /// The shipped defaults as JSON, for the overlay (R.boot) and Settings.
    static let json: String = {
        if let url = Bundle.main.url(forResource: "DefaultSettings", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "null"   // the overlay then falls back to its own built-in values
    }()

    static var dictionary: [String: Any] {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    /// Before settings change shape (an update), keep a copy of what's saved. Never overwrites an older copy.
    static func backup(stateJSON: String, reason: String) {
        guard !stateJSON.isEmpty,
              let d = stateJSON.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let settings = o["settings"],
              let out = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        let dir = Vault.dir.appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmmss"
        let url = dir.appendingPathComponent("settings-\(reason)-\(f.string(from: Date())).json")
        if !FileManager.default.fileExists(atPath: url.path) { try? out.write(to: url) }
    }
}
