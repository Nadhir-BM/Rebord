// MyLaunchLink — shares one sticky with the "Quick Note" widget of MyLaunch.
//
// The widget keeps its text in MyLaunch's preferences (me.myLaunch, MyLaunchWidgetQuickNoteText) and
// redraws when that value changes, so both apps see each other's edits at once and MyLaunch needs no
// change. Only the sticky you pick is shared (nothing by default): that copy is not encrypted.

import AppKit

final class MyLaunchLink: NSObject {
    static let bundleID = "me.myLaunch"
    static let key = "MyLaunchWidgetQuickNoteText"

    /// The widget's text changed (or was read again): (text, rejected write?). nil text = never set.
    var onText: ((String?, Bool) -> Void)?
    private let defaults = UserDefaults(suiteName: MyLaunchLink.bundleID)
    private var watching = false

    var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) != nil }
    var text: String? { defaults?.string(forKey: Self.key) }

    func start() {
        guard !watching, let defaults else { return }
        watching = true
        defaults.addObserver(self, forKeyPath: Self.key, options: [], context: nil)
    }

    /// Writes the sticky's text, unless the widget changed since we last read it (`was`): then nothing is
    /// overwritten and the widget's text goes back to the sticky to be merged.
    func write(_ new: String, was: String) {
        guard installed, let defaults else { return }
        let now = text ?? ""
        if now == new { onText?(now, false); return }
        guard now == was else { onText?(now, true); return }
        defaults.set(new, forKey: Self.key)
        onText?(new, false)   // confirms the write, before any later change
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        DispatchQueue.main.async { [weak self] in guard let self else { return }; self.onText?(self.text, false) }
    }

    deinit { if watching { defaults?.removeObserver(self, forKeyPath: Self.key) } }
}
