// NotesChecklist — real Apple Notes checklists (round checkboxes) for a sticky's tasks.
//
// Notes' AppleScript only takes HTML, and no HTML becomes a checklist; reading a note back loses
// whether its items are ticked. So, with the user's Accessibility permission, Rebord does it the way a
// person would: it shows the note in Notes, selects each task line, presses Format ▸ Checklist, and
// ticks the boxes that should be ticked. Reading works the same way: each checkbox in the note's text
// is found with its line and its state. Notes isn't brought to the front and gets no keystrokes;
// the app the user is in stays in front.
//
// Without the permission, nothing here runs and the sync keeps writing ☐ / ☑ lines.

import Cocoa
import ApplicationServices

enum NotesChecklist {
    struct Item: Equatable { var text: String; var done: Bool }

    static var trusted: Bool { AXIsProcessTrusted() }

    /// Asks macOS for the Accessibility permission (once: the system shows its own prompt).
    static func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Makes the lines whose text is in `items` a checklist in the note, ticked as each item says.
    /// Returns false if it couldn't (no permission, Notes not answering, lines not found).
    @discardableResult
    static func apply(noteId: String, items: [Item]) -> Bool {
        guard trusted, !items.isEmpty, let area = showNote(noteId) else { debugLog("checklist: Notes' text not found"); return false }
        let app = area.app
        // 1. each task line that isn't a checklist item yet becomes one
        var boxes = checkboxes(in: area.el)
        debugLog("checklist: \(items.count) tasks, \(boxes.count) boxes already")
        // lines still to convert, grouped in blocks of consecutive lines: one press per block
        var ranges: [NSRange] = []
        for it in items where !boxes.contains(where: { norm($0.text) == norm(it.text) }) {
            if let r = lineRange(of: it.text, in: area.el) { ranges.append(r) }
            else { debugLog("checklist line not found: '\(it.text.prefix(30))'") }
        }
        var blocks: [NSRange] = []
        for r in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = blocks.last, NSMaxRange(last) + 1 >= r.location {
                blocks[blocks.count - 1] = NSRange(location: last.location, length: NSMaxRange(r) - last.location)
            } else { blocks.append(r) }
        }
        // from the end, so earlier ranges stay valid
        for r in blocks.reversed() {
            var cf = CFRange(location: r.location, length: r.length)
            guard let v = AXValueCreate(.cfRange, &cf) else { continue }
            AXUIElementSetAttributeValue(area.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let sel = AXUIElementSetAttributeValue(area.el, kAXSelectedTextRangeAttribute as CFString, v)
            usleep(80_000)
            let pressed = pressChecklistButton(area.window) || pressChecklistMenu(app)
            debugLog("checklist block at \(r.location)+\(r.length) select=\(sel.rawValue) pressed=\(pressed)")
            usleep(200_000)
        }
        // 2. ticks
        boxes = checkboxes(in: area.el)
        debugLog("checklist: \(boxes.count) boxes after")
        var wanted = items
        for b in boxes {
            guard let k = wanted.firstIndex(where: { norm($0.text) == norm(b.text) }) else { continue }
            let want = wanted.remove(at: k).done
            if b.done != want { AXUIElementPerformAction(b.el, kAXPressAction as CFString); usleep(60_000) }
        }
        // leave no selection behind
        var end = CFRange(location: 0, length: 0)
        if let v = AXValueCreate(.cfRange, &end) { AXUIElementSetAttributeValue(area.el, kAXSelectedTextRangeAttribute as CFString, v) }
        return true
    }

    /// The checklist items of the note, in order, with their state. nil if they can't be read.
    static func read(noteId: String) -> [Item]? {
        guard trusted, let area = showNote(noteId) else { return nil }
        return checkboxes(in: area.el).map { Item(text: $0.text, done: $0.done) }
    }

    // MARK: - Notes' window

    private static func showNote(_ noteId: String) -> (app: AXUIElement, window: AXUIElement, el: AXUIElement)? {
        let front = NSWorkspace.shared.frontmostApplication
        let script = """
        on run argv
            tell application "Notes" to show note id (item 1 of argv)
        end run
        """
        _ = NotesSyncManager.osa(script, [noteId])
        // `show` may bring Notes forward: give the front back to the app the user was in
        if let front, front.bundleIdentifier != "com.apple.Notes" {
            DispatchQueue.main.sync { _ = front.activate() }
        }
        guard let notes = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").first else { return nil }
        let app = AXUIElementCreateApplication(notes.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 3)
        for _ in 0..<20 {
            usleep(100_000)
            if let w: AXUIElement = attr(app, kAXMainWindowAttribute) ?? (attr(app, kAXWindowsAttribute) as [AXUIElement]?)?.first,
               let ta = find(w, role: kAXTextAreaRole, depth: 8) { return (app, w, ta) }
        }
        return nil
    }

    /// The toolbar's Checklist button: unlike the menu, it works while Notes is in the background.
    private static func pressChecklistButton(_ window: AXUIElement) -> Bool {
        guard let tb = find(window, role: kAXToolbarRole, depth: 2) else { return false }
        var found: AXUIElement?
        func walk(_ el: AXUIElement, _ d: Int) {
            if found != nil || d < 0 { return }
            if (attr(el, kAXRoleAttribute) as String?) == kAXButtonRole as String {
                let names = [attr(el, kAXTitleAttribute) as String?, attr(el, kAXDescriptionAttribute) as String?, attr(el, kAXHelpAttribute) as String?].compactMap { $0 }
                if names.contains(where: { ["Liste de pointage", "Checklist"].contains($0) }) { found = el; return }
            }
            for k in (attr(el, kAXChildrenAttribute) as [AXUIElement]?) ?? [] { walk(k, d - 1) }
        }
        walk(tb, 5)
        guard let b = found else { return false }
        return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
    }

    @discardableResult
    private static func pressChecklistMenu(_ app: AXUIElement) -> Bool {
        guard let bar: AXUIElement = attr(app, kAXMenuBarAttribute),
              let tops: [AXUIElement] = attr(bar, kAXChildrenAttribute) else { return false }
        for top in tops {
            guard let t: String = attr(top, kAXTitleAttribute), ["Format", "Formatting"].contains(t),
                  let menus: [AXUIElement] = attr(top, kAXChildrenAttribute), let menu = menus.first,
                  let entries: [AXUIElement] = attr(menu, kAXChildrenAttribute) else { continue }
            for e in entries {
                let title: String = attr(e, kAXTitleAttribute) ?? ""
                if ["Liste de pointage", "Checklist"].contains(title) { return AXUIElementPerformAction(e, kAXPressAction as CFString) == .success }
            }
        }
        return false
    }

    // MARK: - Lines and checkboxes

    private struct Box { let el: AXUIElement; let text: String; let done: Bool }

    private static func checkboxes(in area: AXUIElement) -> [Box] {
        guard let kids: [AXUIElement] = attr(area, kAXChildrenAttribute) else { return [] }
        let text = (attr(area, kAXValueAttribute) as String?) ?? ""
        let ns = text as NSString
        return kids.compactMap { el in
            guard (attr(el, kAXRoleAttribute) as String?) == kAXCheckBoxRole as String,
                  let pos: AXValue = attr(el, kAXPositionAttribute), let size: AXValue = attr(el, kAXSizeAttribute) else { return nil }
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(pos, .cgPoint, &p); AXValueGetValue(size, .cgSize, &s)
            // the character just right of the box is on its line
            var pt = CGPoint(x: p.x + s.width + 12, y: p.y + s.height / 2)
            guard let pv = AXValueCreate(.cgPoint, &pt) else { return nil }
            var out: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(area, kAXRangeForPositionParameterizedAttribute as CFString, pv, &out) == .success,
                  let rv = out, CFGetTypeID(rv) == AXValueGetTypeID() else { return nil }
            var r = CFRange(); AXValueGetValue(rv as! AXValue, .cfRange, &r)
            guard r.location >= 0, r.location <= ns.length else { return nil }
            let line = ns.substring(with: ns.lineRange(for: NSRange(location: min(r.location, max(ns.length - 1, 0)), length: 0)))
            let value = (attr(el, kAXValueAttribute) as NSNumber?)?.intValue ?? 0
            return Box(el: el, text: line.trimmingCharacters(in: .whitespacesAndNewlines), done: value != 0)
        }
    }

    private static func lineRange(of text: String, in area: AXUIElement) -> NSRange? {
        guard let value: String = attr(area, kAXValueAttribute) else { return nil }
        let ns = value as NSString
        var loc = 0
        for line in value.components(separatedBy: "\n") {
            let len = (line as NSString).length
            if norm(line) == norm(text) { return NSRange(location: loc, length: len) }
            loc += len + 1
        }
        _ = ns
        return nil
    }

    static func norm(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            .lowercased()
    }

    // MARK: - AX helpers

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private static func find(_ el: AXUIElement, role: String, depth: Int) -> AXUIElement? {
        if (attr(el, kAXRoleAttribute) as String?) == role { return el }
        guard depth > 0, let kids: [AXUIElement] = attr(el, kAXChildrenAttribute) else { return nil }
        for k in kids { if let f = find(k, role: role, depth: depth - 1) { return f } }
        return nil
    }
}
