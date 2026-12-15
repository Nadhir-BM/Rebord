// NotesSyncManager — Rebord ↔ Apple Notes and Apple Reminders.
//
// 1. iPhone sync (two-way, nothing to install on the iPhone):
//      writing → Apple Notes, in a "Rebord" folder (one note per sticky)
//      tasks   → Apple Reminders, in a "Rebord · <name>" list per sticky, with real checkboxes
//    iCloud carries both to the iPhone. Changes made there come back here.
// 2. Tagged notes (read-only): any note, in any folder, whose text contains #rebord shows up as a sticky.
//    Rebord never writes to those notes; edit them in Notes and the sticky follows.
//
// What Apple allows: Notes has no public framework, only AppleScript (Automation permission). It exposes each
// note's id, name, HTML body, plain text, modification date and "password protected", but no tags, no pinned
// flag and no change notifications. So Rebord looks for "#rebord" in the text and checks again every 30 s,
// and whenever you press Sync now. Locked notes can't be read and are skipped. Reminders uses EventKit
// (official framework, change notifications included).

import Cocoa
import EventKit

struct TaskSnap: Codable, Equatable {
    var title: String
    var done: Bool
    var due: Double   // ms since 1970, 0 = none
}

struct StickyLink: Codable {
    var calendar: String?
    var note: String?
    var noteSeen: String = ""            // Notes' modification date we already know about
    var noteGone = false                  // the note was deleted in Notes: stop writing it
    var tasks: [String: String] = [:]     // line id → reminder external id
    var snap: [String: TaskSnap] = [:]    // what both sides agreed on last time
}

struct SyncMap: Codable { var stickies: [String: StickyLink] = [:] }

final class NotesSyncManager {
    let store = EKEventStore()
    var enabled = false
    var map = SyncMap()
    var js: (String) -> Void = { _ in }
    var onStatus: () -> Void = {}
    var status: [String: String] = ["notes": "off", "reminders": "off", "tagged": "off"]
    /// The last time a round trip with Notes / Reminders finished without an error (shown in Settings).
    var lastSync: Date? {
        get { UserDefaults.standard.object(forKey: "RebordLastSync") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "RebordLastSync") }
    }
    var lastError = ""
    var syncing = false
    var taggedOn = false
    var taggedCount = 0
    var tag = "rebord"
    private var lastTaggedSig = ""
    private var taggedBusy = false
    var notSyncing: Set<String> = []       // stickies whose note holds photos, tables…
    var lastItems: [[String: Any]] = []
    private let q = DispatchQueue(label: "rebord.notes")
    private var poll: Timer?
    private var remindersOK = false
    private var changeWork: DispatchWorkItem?
    private var notesBusy = false
    /// How often Rebord fetches what changed on the iPhone (Settings → iPhone sync). 0 = only with Sync now.
    private(set) var interval: TimeInterval = 30

    static let folder = "Rebord"
    var mapFile: URL { Vault.dir.appendingPathComponent("sync.json") }

    init() {
        if let d = try? Data(contentsOf: mapFile), let m = try? JSONDecoder().decode(SyncMap.self, from: d) { map = m }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            guard let self, self.interval > 0 else { return }   // "Manually": wait for Sync now
            self.changeWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.pullReminders() }
            self.changeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
        }
    }

    func saveMap() {
        if let d = try? JSONEncoder().encode(map) { try? d.write(to: mapFile, options: .atomic) }
    }

    func setStatus(_ k: String, _ v: String) {
        if status[k] != v { status[k] = v; onStatus() }
    }

    /// Everything Settings shows: per-side state, last sync, the error, tagged notes found.
    var statusInfo: [String: Any] {
        var d: [String: Any] = status
        d["syncing"] = syncing
        d["lastError"] = lastError
        d["taggedCount"] = taggedCount
        if let l = lastSync { d["lastSync"] = l.timeIntervalSince1970 * 1000 }
        return d
    }

    private func markOK() { lastSync = Date(); lastError = ""; onStatus() }
    private func markError(_ e: String) { lastError = e; onStatus() }

    /// "Sync now": pull from Notes and Reminders, then push everything from the Mac.
    func syncNow() {
        guard enabled || taggedOn else { return }
        syncing = true; onStatus()
        pullNotes(); pullReminders(); pullTagged(force: true)
        js("R.syncNow()")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            self.syncing = false
            if self.lastError.isEmpty { self.markOK() } else { self.onStatus() }
        }
    }

    // MARK: on / off

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        poll?.invalidate(); poll = nil
        if !on { setStatus("notes", "off"); setStatus("reminders", "off"); return }
        setStatus("notes", "asking"); setStatus("reminders", "asking")
        store.requestFullAccessToReminders { [weak self] ok, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.remindersOK = ok
                self.setStatus("reminders", ok ? "ok" : "denied")
                self.js("R.syncNow()")
            }
        }
        // the first script asks for permission to use Notes
        q.async { [weak self] in
            let r = NotesSyncManager.osa(NotesSyncManager.probeScript, [])
            DispatchQueue.main.async {
                guard let self else { return }
                self.setStatus("notes", r.ok ? "ok" : (r.err.contains("-1743") ? "denied" : "error"))
                if r.ok { self.pullNotes() }
            }
        }
        startPolling()
    }

    func setInterval(_ seconds: TimeInterval) {
        let s = max(0, seconds)
        guard s != interval else { return }
        interval = s
        poll?.invalidate(); poll = nil
        if enabled || taggedOn { startPolling() }
    }

    private func startPolling() {
        guard poll == nil, interval > 0 else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.pullNotes(); self?.pullReminders(); self?.pullTagged(force: false)
        }
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }

    func setTagged(_ on: Bool, tag newTag: String) {
        let t = newTag.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).lowercased()
        let changed = on != taggedOn || (t.isEmpty ? "rebord" : t) != tag
        taggedOn = on; tag = t.isEmpty ? "rebord" : t
        guard changed else { return }
        lastTaggedSig = ""
        if on { setStatus("tagged", "asking"); startPolling(); pullTagged(force: true) }
        else {
            setStatus("tagged", "off"); taggedCount = 0
            js("R.notesTagged([])")
            if !enabled { poll?.invalidate(); poll = nil }
        }
    }

    // MARK: Tagged notes (read-only)

    func pullTagged(force: Bool) {
        guard taggedOn, !taggedBusy else { return }
        taggedBusy = true
        let tag = self.tag
        q.async { [weak self] in
            let r = NotesSyncManager.osa(NotesSyncManager.taggedScript, ["#" + tag, NotesSyncManager.folder])
            DispatchQueue.main.async {
                guard let self else { return }
                self.taggedBusy = false
                guard r.ok else {
                    let denied = r.err.contains("-1743")
                    self.setStatus("tagged", denied ? "denied" : "error")
                    self.markError(denied ? "notes-denied" : r.err.trimmingCharacters(in: .whitespacesAndNewlines))
                    return
                }
                var notes: [[String: Any]] = []
                for rec in r.out.components(separatedBy: "\u{1E}") where !rec.isEmpty {
                    let f = rec.components(separatedBy: "\u{1F}")
                    guard f.count >= 4 else { continue }
                    notes.append(["note": f[0], "mod": f[1], "name": f[2], "body": f[3...].joined(separator: "\u{1F}")])
                }
                self.taggedCount = notes.count
                self.setStatus("tagged", "ok")
                let sig = notes.map { "\($0["note"] ?? "")|\($0["mod"] ?? "")" }.sorted().joined(separator: ",")
                if force || sig != self.lastTaggedSig {
                    self.lastTaggedSig = sig
                    if let d = try? JSONSerialization.data(withJSONObject: notes), let s = String(data: d, encoding: .utf8) {
                        self.js("R.notesTagged(\(s))")
                    }
                }
                self.markOK()
            }
        }
    }

    /// Opens a note in Notes (the official `show` command).
    func show(note id: String) {
        q.async { _ = NotesSyncManager.osa(NotesSyncManager.showScript, [id]) }
    }

    // MARK: Mac → iPhone

    /// items: [{id, name, color, notes (html), tasks: [{lid, text, done, at}]}]
    func push(_ items: [[String: Any]]) {
        lastItems = items
        guard enabled else { return }
        if remindersOK { for it in items { pushReminders(it) } }
        if status["notes"] == "ok" { pushNotes(items) }
    }

    private func color(_ hex: String) -> CGColor {
        var v: UInt64 = 0
        Scanner(string: hex.replacingOccurrences(of: "#", with: "")).scanHexInt64(&v)
        return CGColor(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    private func calendar(for id: String, name: String, hex: String) -> EKCalendar? {
        var link = map.stickies[id] ?? StickyLink()
        let title = "Rebord · " + name
        if let cid = link.calendar, let cal = store.calendar(withIdentifier: cid) {
            if cal.title != title || cal.cgColor != color(hex) {
                cal.title = title; cal.cgColor = color(hex)
                try? store.saveCalendar(cal, commit: true)
            }
            return cal
        }
        let cal = EKCalendar(for: .reminder, eventStore: store)
        cal.title = title
        cal.cgColor = color(hex)
        let icloud = store.sources.first { $0.sourceType == .calDAV && $0.title.lowercased().contains("icloud") }
        guard let src = icloud ?? store.defaultCalendarForNewReminders()?.source else { return nil }
        cal.source = src
        do { try store.saveCalendar(cal, commit: true) } catch { markError(error.localizedDescription); return nil }
        link.calendar = cal.calendarIdentifier
        map.stickies[id] = link
        saveMap()
        return cal
    }

    private var inFlight: Set<String> = []
    private var pending: [String: [String: Any]] = [:]

    private func pushReminders(_ it: [String: Any]) {
        guard let id = it["id"] as? String, let name = it["name"] as? String else { return }
        if inFlight.contains(id) { pending[id] = it; return }   // one push per sticky at a time
        inFlight.insert(id)
        let tasks = it["tasks"] as? [[String: Any]] ?? []
        guard let cal = calendar(for: id, name: name, hex: it["color"] as? String ?? "#F0B43C") else { inFlight.remove(id); setStatus("reminders", "error"); return }
        store.fetchReminders(matching: store.predicateForReminders(in: [cal])) { [weak self] found in
            DispatchQueue.main.async {
                guard let self else { return }
                var link = self.map.stickies[id] ?? StickyLink()
                let byExt = Dictionary((found ?? []).compactMap { r in r.calendarItemExternalIdentifier.map { ($0, r) } }, uniquingKeysWith: { a, _ in a })
                var keep = Set<String>()
                var created: [(String, EKReminder)] = []
                for t in tasks {
                    guard let lid = t["lid"] as? String else { continue }
                    keep.insert(lid)
                    let want = TaskSnap(title: t["text"] as? String ?? "", done: t["done"] as? Bool ?? false, due: t["at"] as? Double ?? 0)
                    var r = link.tasks[lid].flatMap { byExt[$0] }
                    if r != nil && link.snap[lid] == want { continue }
                    if r == nil { r = EKReminder(eventStore: self.store); r!.calendar = cal; created.append((lid, r!)) }
                    self.apply(want, to: r!)
                    do { try self.store.save(r!, commit: false) } catch { NSLog("Rebord: reminder \(error)") }
                    link.snap[lid] = want
                }
                for (lid, ext) in link.tasks where !keep.contains(lid) {
                    if let r = byExt[ext] { try? self.store.remove(r, commit: false) }
                    link.tasks[lid] = nil; link.snap[lid] = nil
                }
                try? self.store.commit()
                for (lid, r) in created { if let ext = r.calendarItemExternalIdentifier { link.tasks[lid] = ext } }
                self.map.stickies[id] = link
                self.saveMap()
                self.setStatus("reminders", "ok")
                self.markOK()
                self.inFlight.remove(id)
                if let next = self.pending.removeValue(forKey: id) { self.pushReminders(next) }
            }
        }
    }

    private func apply(_ s: TaskSnap, to r: EKReminder) {
        r.title = s.title
        r.isCompleted = s.done
        r.alarms?.forEach { r.removeAlarm($0) }
        if s.due > 0 {
            let d = Date(timeIntervalSince1970: s.due / 1000)
            r.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: d)
            r.addAlarm(EKAlarm(absoluteDate: d))
        } else {
            r.dueDateComponents = nil
        }
    }

    private func snap(of r: EKReminder) -> TaskSnap {
        var due: Double = 0
        if let c = r.dueDateComponents, let d = Calendar.current.date(from: c) { due = (d.timeIntervalSince1970 * 1000).rounded() }
        return TaskSnap(title: r.title ?? "", done: r.isCompleted, due: due)
    }

    private func pushNotes(_ items: [[String: Any]]) {
        var jobs: [(String, String, String)] = []     // sticky id, note id, body
        for it in items {
            guard let id = it["id"] as? String, let body = it["notes"] as? String else { continue }
            let link = map.stickies[id] ?? StickyLink()
            if link.noteGone || notSyncing.contains(id) { continue }
            if (it["notesSig"] as? String) == lastNoteSig[id] { continue }
            lastNoteSig[id] = it["notesSig"] as? String
            jobs.append((id, link.note ?? "", body))
        }
        guard !jobs.isEmpty else { return }
        q.async { [weak self] in
            for (sid, nid, body) in jobs {
                let r = NotesSyncManager.osa(NotesSyncManager.writeScript, [NotesSyncManager.folder, nid, body])
                DispatchQueue.main.async {
                    guard let self else { return }
                    if !r.ok {
                        let denied = r.err.contains("-1743")
                        self.setStatus("notes", denied ? "denied" : "error"); self.lastNoteSig[sid] = nil
                        self.markError(denied ? "notes-denied" : r.err.trimmingCharacters(in: .whitespacesAndNewlines)); return
                    }
                    if r.out == "ATTACH" { self.notSyncing.insert(sid); self.onStatus(); return }
                    let parts = r.out.components(separatedBy: "\u{1F}")
                    guard parts.count == 2 else { return }
                    var link = self.map.stickies[sid] ?? StickyLink()
                    link.note = parts[0]; link.noteSeen = parts[1]
                    self.map.stickies[sid] = link
                    self.saveMap()
                    self.setStatus("notes", "ok")
                    self.markOK()
                }
            }
        }
    }
    private var lastNoteSig: [String: String] = [:]

    // MARK: iPhone → Mac

    func pullReminders() {
        guard enabled, remindersOK else { return }
        for (sid, link) in map.stickies {
            guard let cid = link.calendar, let cal = store.calendar(withIdentifier: cid) else { continue }
            store.fetchReminders(matching: store.predicateForReminders(in: [cal])) { [weak self] found in
                DispatchQueue.main.async {
                    guard let self, var link = self.map.stickies[sid] else { return }
                    let all = found ?? []
                    let byExt = Dictionary(all.compactMap { r in r.calendarItemExternalIdentifier.map { ($0, r) } }, uniquingKeysWith: { a, _ in a })
                    var changed: [[String: Any]] = [], removed: [String] = []
                    for (lid, ext) in link.tasks {
                        if let r = byExt[ext] {
                            let s = self.snap(of: r)
                            if s != link.snap[lid] { link.snap[lid] = s; changed.append(["lid": lid, "text": s.title, "done": s.done, "at": s.due]) }
                        } else {
                            removed.append(lid); link.tasks[lid] = nil; link.snap[lid] = nil
                        }
                    }
                    let known = Set(link.tasks.values)
                    for r in all {
                        guard let ext = r.calendarItemExternalIdentifier, !known.contains(ext) else { continue }
                        let lid = "r" + UUID().uuidString.prefix(8).lowercased()
                        let s = self.snap(of: r)
                        link.tasks[lid] = ext; link.snap[lid] = s
                        changed.append(["lid": lid, "text": s.title, "done": s.done, "at": s.due, "new": true])
                    }
                    self.map.stickies[sid] = link
                    if !changed.isEmpty || !removed.isEmpty {
                        self.saveMap()
                        self.send(["id": sid, "tasks": changed, "removed": removed])
                    }
                }
            }
        }
    }

    func pullNotes() {
        guard enabled, status["notes"] == "ok", !notesBusy else { return }
        notesBusy = true
        q.async { [weak self] in
            let r = NotesSyncManager.osa(NotesSyncManager.readScript, [NotesSyncManager.folder])
            DispatchQueue.main.async {
                guard let self else { return }
                self.notesBusy = false
                guard r.ok else {
                    let denied = r.err.contains("-1743")
                    self.setStatus("notes", denied ? "denied" : "error")
                    self.markError(denied ? "notes-denied" : r.err.trimmingCharacters(in: .whitespacesAndNewlines))
                    return
                }
                var seen = Set<String>()
                for rec in r.out.components(separatedBy: "\u{1E}") where !rec.isEmpty {
                    let f = rec.components(separatedBy: "\u{1F}")
                    guard f.count >= 5 else { continue }
                    let (nid, mod, name, attach, body) = (f[0], f[1], f[2], f[3], f[4...].joined(separator: "\u{1F}"))
                    seen.insert(nid)
                    if let (sid, link) = self.map.stickies.first(where: { $0.value.note == nid }) {
                        if attach != "0" { if self.notSyncing.insert(sid).inserted { self.onStatus() }; continue }
                        if self.notSyncing.remove(sid) != nil { self.onStatus() }
                        if mod > link.noteSeen {
                            var l = link; l.noteSeen = mod
                            self.map.stickies[sid] = l
                            self.saveMap()
                            self.send(["id": sid, "notes": body])
                        }
                    } else if attach == "0" {
                        // a note written in the Rebord folder on the iPhone becomes a new sticky
                        let sid = "n" + UUID().uuidString.prefix(10).lowercased()
                        var l = StickyLink(); l.note = nid; l.noteSeen = mod
                        self.map.stickies[sid] = l
                        self.saveMap()
                        self.send(["id": sid, "create": true, "name": name, "notes": body])
                    }
                }
                // notes deleted in Notes: don't bring them back
                for (sid, link) in self.map.stickies {
                    if let nid = link.note, !seen.contains(nid), !link.noteGone {
                        var l = link; l.noteGone = true; self.map.stickies[sid] = l; self.saveMap()
                    }
                }
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) {
            js("R.syncPull(\(s))")
        }
    }

    /// Mac-side version wins (typed in the last seconds): forget what we know so the next push rewrites it.
    func forget(_ sid: String) {
        lastNoteSig[sid] = nil
        if var l = map.stickies[sid] { l.snap = [:]; map.stickies[sid] = l; saveMap() }
    }

    // MARK: AppleScript (Notes)

    static func osa(_ script: String, _ args: [String]) -> (ok: Bool, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script] + args
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e
        do { try p.run() } catch { return (false, "", "\(error)") }
        let out = o.fileHandleForReading.readDataToEndOfFile()
        let err = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var s = String(data: out, encoding: .utf8) ?? ""
        if s.hasSuffix("\n") { s.removeLast() }
        return (p.terminationStatus == 0, s, String(data: err, encoding: .utf8) ?? "")
    }

    static let accountPart = """
        if exists account "iCloud" then
            set acc to account "iCloud"
        else
            set acc to default account
        end if
    """

    static let probeScript = """
    tell application "Notes"
    \(accountPart)
        return name of acc
    end tell
    """

    static let writeScript = """
    on run argv
        set folderName to item 1 of argv
        set noteId to item 2 of argv
        set theBody to item 3 of argv
        tell application "Notes"
    \(accountPart)
            if not (exists folder folderName of acc) then make new folder at acc with properties {name:folderName}
            set f to folder folderName of acc
            set n to missing value
            if noteId is not "" then
                try
                    set n to note id noteId
                end try
            end if
            if n is missing value then
                set n to make new note at f with properties {body:theBody}
            else
                if (count of attachments of n) > 0 then return "ATTACH"
                set body of n to theBody
            end if
            return (id of n) & (character id 31) & ((modification date of n) as «class isot» as string)
        end tell
    end run
    """

    /// Every readable note whose text contains the tag, in every account, except the Rebord folder
    /// (those already sync both ways). Password-protected notes are skipped: their text can't be read.
    static let taggedScript = """
    on run argv
        set theTag to item 1 of argv
        set skipFolder to item 2 of argv
        set out to ""
        tell application "Notes"
            repeat with acc in accounts
                try
                    set found to (every note of acc whose plaintext contains theTag)
                on error
                    set found to {}
                end try
                repeat with n in found
                    set skip to false
                    try
                        if password protected of n then set skip to true
                    end try
                    try
                        if (name of (container of n)) is skipFolder then set skip to true
                    end try
                    if not skip then
                        set out to out & (id of n) & (character id 31) & ((modification date of n) as «class isot» as string) & (character id 31) & (name of n) & (character id 31) & (body of n) & (character id 30)
                    end if
                end repeat
            end repeat
        end tell
        return out
    end run
    """

    static let showScript = """
    on run argv
        tell application "Notes"
            show note id (item 1 of argv)
            activate
        end tell
    end run
    """

    static let readScript = """
    on run argv
        set folderName to item 1 of argv
        set out to ""
        tell application "Notes"
    \(accountPart)
            if not (exists folder folderName of acc) then return ""
            repeat with n in notes of folder folderName of acc
                set out to out & (id of n) & (character id 31) & ((modification date of n) as «class isot» as string) & (character id 31) & (name of n) & (character id 31) & ((count of attachments of n) as string) & (character id 31) & (body of n) & (character id 30)
            end repeat
        end tell
        return out
    end run
    """
}
