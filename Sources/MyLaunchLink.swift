// MyLaunchLink — shares one sticky with the "Quick Note" widget of MyLaunch.
//
// The widget keeps its text in MyLaunch's preferences (me.myLaunch, MyLaunchWidgetQuickNoteText) and
// redraws when that value changes, so both apps see each other's edits at once and MyLaunch needs no
// change. Only the sticky you pick is shared (nothing by default): that copy is not encrypted.

import AppKit
import CryptoKit

final class MyLaunchLink: NSObject {
    static let bundleID = "me.myLaunch"
    static let key = "MyLaunchWidgetQuickNoteText"

    /// The widget's text changed (or was read again): (text, rejected write?). nil text = never set.
    var onText: ((String?, Bool) -> Void)?
    private let defaults = UserDefaults(suiteName: MyLaunchLink.bundleID)
    private var watching = false

    var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) != nil }
    static let downloadURL = URL(string: "https://github.com/Nadhir-BM/LaunchPad-Releases/releases/latest")!

    /// Opens MyLaunch's widget gallery on Rebord, with this note ready to be picked; its download page if
    /// MyLaunch isn't here. A version too old to know the link simply opens.
    func openGallery(note: String?) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else {
            NSWorkspace.shared.open(Self.downloadURL); return
        }
        var link = URLComponents()
        link.scheme = "mylaunch"
        link.host = "rebord"
        if let note { link.queryItems = [URLQueryItem(name: "note", value: note)] }
        let schemes = (Bundle(url: app)?.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? [])
            .flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let config = NSWorkspace.OpenConfiguration()
        if let url = link.url, schemes.contains("mylaunch") {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config)
        } else {
            NSWorkspace.shared.openApplication(at: app, configuration: config)
        }
    }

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

/// Feeds MyLaunch's Rebord widgets (one note, every task, all the notes).
///
/// Rebord stays the only owner of the notes. It leaves a copy for the widgets in mylaunch.sealed, locked with
/// the same key as the notes, and MyLaunch asks for changes (tick, add, open) with small sealed files in
/// mylaunch-inbox. The system notifications only say "look again": they never carry any text.
final class MyLaunchWidgets {
    static let changed = Notification.Name("app.rebord.widgets.changed")
    static let request = Notification.Name("app.rebord.widgets.request")

    /// What a widget asked for, oldest first.
    var onActions: (([[String: Any]]) -> Void)?
    private let queue = DispatchQueue(label: "app.rebord.widgets", qos: .utility)
    private var last: String?          // only used on `queue`
    private let file = Vault.dir.appendingPathComponent("mylaunch.sealed")
    private let inbox = Vault.dir.appendingPathComponent("mylaunch-inbox", isDirectory: true)

    func start() {
        DistributedNotificationCenter.default().addObserver(forName: Self.request, object: nil, queue: .main) { [weak self] _ in self?.readInbox() }
        readInbox()
    }

    /// nil: nothing is shared any more.
    func publish(_ json: String?) {
        let key = Vault.key()
        queue.async { [self] in
            let there = FileManager.default.fileExists(atPath: file.path)
            guard let json, let data = json.data(using: .utf8) else {
                last = nil
                if there { try? FileManager.default.removeItem(at: file); tell() }
                return
            }
            guard json != last || !there, let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
            do {
                try sealed.write(to: file, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                last = json
                tell()
            } catch { NSLog("Rebord: widgets not written: \(error)") }
        }
    }

    private func tell() {
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func readInbox() {
        let key = Vault.key()
        queue.async { [self] in
            let files = ((try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "sealed" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            var actions: [[String: Any]] = []
            for f in files {
                // a file we can't open wasn't written by MyLaunch: ignored
                if let c = try? Data(contentsOf: f), let box = try? AES.GCM.SealedBox(combined: c), let d = try? AES.GCM.open(box, using: key),
                   let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { actions.append(o) }
                try? FileManager.default.removeItem(at: f)
            }
            if !actions.isEmpty { DispatchQueue.main.async { self.onActions?(actions) } }
        }
    }
}
