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
import ImageIO
import CryptoKit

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
    var images: Int? = nil                // (build ≤ 7) photos sent as files: attachments known to be Rebord's
    var sig: String? = nil                // fingerprint of what Rebord last wrote: unchanged → no rewrite
    var imgs: [String: String]? = nil     // photo in the note (fingerprint of its data) → Rebord image id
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
    private func markError(_ e: String) { debugLog("sync error: \(e)"); lastError = e; onStatus() }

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
                debugLog("tagged read ok, \(r.out.count) chars")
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
        debugLog("push \(items.count) items: " + items.map { "\($0["name"] ?? "")(\(($0["tasks"] as? [Any])?.count ?? 0) tasks)" }.joined(separator: ", ") + " ax=\(NotesChecklist.trusted) enabled=\(enabled) reminders=\(remindersOK) notes=\(status["notes"] ?? "")")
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
                debugLog("reminders \(name): list=\(cal.title) source=\(cal.source.title) found=\((found ?? []).count) created=\(created.count) tasks=\(tasks.count)")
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
        var jobs: [(sid: String, nid: String, body: String, seen: String, extra: Int, ids: [String], sig: String, checks: [NotesChecklist.Item])] = []
        for it in items {
            guard let id = it["id"] as? String, let body = it["notes"] as? String else { continue }
            let link = map.stickies[id] ?? StickyLink()
            if link.noteGone || notSyncing.contains(id) { continue }
            if (it["notesSig"] as? String) == lastNoteSig[id] { continue }
            lastNoteSig[id] = it["notesSig"] as? String
            let sig = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
            if link.note != nil && link.sig == sig { continue }   // Notes already has exactly this
            var (text, ids) = Self.splitImages(body)
            let checks = Self.taskItems(&text, native: NotesChecklist.trusted)
            if !checks.isEmpty && !NotesChecklist.trusted && !askedAX { askedAX = true; NotesChecklist.requestPermission() }
            jobs.append((id, link.note ?? "", text, link.noteSeen, link.imgs == nil ? (link.images ?? 0) : 0, ids, sig, checks))
        }
        guard !jobs.isEmpty else { return }
        q.async { [weak self] in
            for j in jobs {
                // each photo goes in as a real image attachment (a data: URL would only show as "File")
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rebord-" + UUID().uuidString)
                try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var paths: [String] = []
                for (i, iid) in j.ids.enumerated() {
                    guard let d = ImageStore.load(iid), let jpeg = NotesSyncManager.jpegForNotes(d) else { continue }
                    let u = tmp.appendingPathComponent("photo-\(i + 1).jpg")
                    if (try? jpeg.write(to: u)) != nil { paths.append(u.path) } else { paths.append("") }
                }
                var r = NotesSyncManager.osa(NotesSyncManager.writeScript, [NotesSyncManager.folder, j.nid, j.body, j.seen, String(j.extra)] + paths.filter { !$0.isEmpty })
                try? FileManager.default.removeItem(at: tmp)
                // tasks become real checklist items, ticked as on the Mac; Notes' date moves, so read it again
                if r.ok, !j.checks.isEmpty, NotesChecklist.trusted, let nid = r.out.components(separatedBy: "\u{1F}").first, nid.hasPrefix("x-coredata") {
                    let done = NotesChecklist.apply(noteId: nid, items: j.checks)
                    let m = NotesSyncManager.osa(NotesSyncManager.infoScript, [nid])
                    debugLog("notes checklist \(j.sid): applied=\(done)")
                    if m.ok, !m.out.isEmpty {
                        var p = r.out.components(separatedBy: "\u{1F}"); if p.count >= 2 { p[1] = m.out; r = (r.ok, p.joined(separator: "\u{1F}"), r.err) }
                    }
                }
                debugLog("notes write \(j.sid) note=\(j.nid.isEmpty ? "new" : "existing") photos=\(paths.count) ok=\(r.ok) err=\(r.err.prefix(200))")
                DispatchQueue.main.async {
                    guard let self else { return }
                    if !r.ok {
                        let denied = r.err.contains("-1743")
                        self.setStatus("notes", denied ? "denied" : "error"); self.lastNoteSig[j.sid] = nil
                        self.markError(denied ? "notes-denied" : r.err.trimmingCharacters(in: .whitespacesAndNewlines)); return
                    }
                    if r.out == "ATTACH" { self.lastNoteSig[j.sid] = nil; self.notSyncing.insert(j.sid); self.onStatus(); return }
                    if r.out == "CHANGED" {
                        // edited in Notes since we last read it: bring that in first, nothing is overwritten
                        self.lastNoteSig[j.sid] = nil; self.pullNotes(); return
                    }
                    let parts = r.out.components(separatedBy: "\u{1F}")
                    guard parts.count >= 3 else { return }
                    var link = self.map.stickies[j.sid] ?? StickyLink()
                    link.note = parts[0]; link.noteSeen = parts[1]; link.images = nil
                    // learn how Notes stores each photo, so reading the note back maps it to the same image
                    var known: [String: String] = [:]
                    for (k, h) in Self.imageTags(in: parts[2...].joined(separator: "\u{1F}")).map({ $0.hash }).enumerated() where k < j.ids.count { known[h] = j.ids[k] }
                    link.imgs = known; link.sig = j.sig
                    self.map.stickies[j.sid] = link
                    self.saveMap()
                    self.setStatus("notes", "ok")
                    self.markOK()
                }
            }
        }
    }
    private var lastNoteSig: [String: String] = [:]
    private var askedAX = false

    /// Task lines from the overlay (<span data-task="0|1">text</span>): plain lines that Accessibility then
    /// turns into checklist items, or ☐ / ☑ lines when Rebord may not drive Notes.
    static func taskItems(_ body: inout String, native: Bool) -> [NotesChecklist.Item] {
        guard let re = try? NSRegularExpression(pattern: #"<span data-task="([01])">(.*?)</span>"#) else { return [] }
        var items: [NotesChecklist.Item] = []
        for m in re.matches(in: body, range: NSRange(body.startIndex..., in: body)).reversed() {
            guard let r = Range(m.range, in: body), let dr = Range(m.range(at: 1), in: body), let tr = Range(m.range(at: 2), in: body) else { continue }
            let done = body[dr] == "1", html = String(body[tr])
            let plain = (try? NSAttributedString(data: Data(html.utf8), options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil).string) ?? html
            items.insert(.init(text: plain.trimmingCharacters(in: .whitespacesAndNewlines), done: done), at: 0)
            body.replaceSubrange(r, with: native ? html : (done ? "☑ " : "☐ ") + html)
        }
        return items
    }

    static let infoScript = """
    on run argv
        tell application "Notes" to return ((modification date of note id (item 1 of argv)) as «class isot» as string)
    end run
    """

    /// Takes the photos (<img data-rebord="id">) out of the HTML sent to Notes: they go in as attachments.
    static func splitImages(_ body: String) -> (String, [String]) {
        guard let re = try? NSRegularExpression(pattern: #"<div><img data-rebord="([0-9a-f-]+)"></div>|<img data-rebord="([0-9a-f-]+)">"#) else { return (body, []) }
        var ids: [String] = [], out = body
        for m in re.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            for g in 1...2 { if let r = Range(m.range(at: g), in: body) { ids.append(String(body[r])) } }
        }
        out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        return (out, ids)
    }

    /// The photos in a note's HTML as Notes gives it: where each sits, its data and a fingerprint of it.
    static func imageTags(in html: String) -> [(range: Range<String.Index>, data: Data, hash: String)] {
        guard let re = try? NSRegularExpression(pattern: #"<img[^>]*?src="data:image/[a-z+.-]+;base64,([A-Za-z0-9+/=\s]+)"[^>]*>"#) else { return [] }
        return re.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m in
            guard let r = Range(m.range, in: html), let br = Range(m.range(at: 1), in: html),
                  let d = Data(base64Encoded: String(html[br]), options: .ignoreUnknownCharacters) else { return nil }
            return (r, d, SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined())
        }
    }

    /// Notes' photos become Rebord images (each saved once, then found again by its fingerprint).
    func importImages(_ html: String, sid: String) -> String {
        var link = map.stickies[sid] ?? StickyLink()
        var known = link.imgs ?? [:], out = html
        for t in Self.imageTags(in: html).reversed() {
            var id = known[t.hash]
            if id == nil || ImageStore.load(id!) == nil, let saved = ImageStore.save(t.data) { id = saved.id; known[t.hash] = saved.id }
            guard let id else { continue }
            var w = 0, h = 0
            if let src = CGImageSourceCreateWithData(t.data as CFData, nil),
               let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                w = p[kCGImagePropertyPixelWidth] as? Int ?? 0; h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
            }
            out.replaceSubrange(t.range, with: "<img data-rebord=\"\(id)\" width=\"\(w)\" height=\"\(h)\">")
        }
        link.imgs = known
        map.stickies[sid] = link
        saveMap()
        return out
    }

    static func jpegForNotes(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                                                    kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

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
                debugLog("notes read: \(r.out.components(separatedBy: "\u{1E}").filter { !$0.isEmpty }.count) notes")
                var seen = Set<String>()
                for rec in r.out.components(separatedBy: "\u{1E}") where !rec.isEmpty {
                    let f = rec.components(separatedBy: "\u{1F}")
                    guard f.count >= 5 else { continue }
                    let (nid, mod, name, attach, body) = (f[0], f[1], f[2], f[3], f[4...].joined(separator: "\u{1F}"))
                    seen.insert(nid)
                    if let (sid, link) = self.map.stickies.first(where: { $0.value.note == nid }) {
                        // attachments that aren't photos (PDF, drawing, table…) can't be carried: leave that note alone
                        let photos = Self.imageTags(in: body).count, extra = link.imgs == nil ? (link.images ?? 0) : 0
                        if (Int(attach) ?? 0) > photos + extra { if self.notSyncing.insert(sid).inserted { self.onStatus() }; continue }
                        if self.notSyncing.remove(sid) != nil { self.onStatus() }
                        if mod > link.noteSeen {
                            if extra > 0 { continue }   // still holds old "File" photos: the next push replaces them
                            let html = self.importImages(body, sid: sid)
                            var l = self.map.stickies[sid] ?? link; l.noteSeen = mod; l.sig = nil
                            self.map.stickies[sid] = l
                            self.saveMap()
                            self.lastNoteSig[sid] = nil
                            if NotesChecklist.trusted {
                                // the checklist's ticks aren't in the HTML: read them from Notes itself
                                self.q.async {
                                    let items = NotesChecklist.read(noteId: nid) ?? []
                                    DispatchQueue.main.async {
                                        self.send(["id": sid, "notes": html, "checks": items.map { ["text": $0.text, "done": $0.done] }])
                                    }
                                }
                            } else {
                                self.send(["id": sid, "notes": html])
                            }
                        }
                    } else if (Int(attach) ?? 0) == Self.imageTags(in: body).count {
                        // a note written in the Rebord folder on the iPhone becomes a new sticky
                        let sid = "n" + UUID().uuidString.prefix(10).lowercased()
                        var l = StickyLink(); l.note = nid; l.noteSeen = mod
                        self.map.stickies[sid] = l
                        self.saveMap()
                        self.send(["id": sid, "create": true, "name": name, "notes": self.importImages(body, sid: sid)])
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

    /// The sticky now matches what Notes holds (it was just read from there): no need to write it back.
    func seen(_ sid: String, notes: String) {
        guard var l = map.stickies[sid] else { return }
        l.sig = SHA256.hash(data: Data(notes.utf8)).map { String(format: "%02x", $0) }.joined()
        map.stickies[sid] = l; saveMap()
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

    /// Test hook (REBORD_NOTES_IMAGE_PROBE=1): how Notes takes an image given in a note's HTML.
    /// Creates a note in a "Rebord-test" folder, reads it back, then deletes the note and the folder.
    static func imageProbe() {
        DispatchQueue.global().async {
            // a 64×40 purple PNG
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.systemPurple.setFill(); NSRect(x: 0, y: 0, width: 64, height: 40).fill()
            let b64 = rep.representation(using: .png, properties: [:])!.base64EncodedString()
            let body = "<div><h1>Probe</h1></div><div>before</div><div><img src=\"data:image/png;base64,\(b64)\"></div><div>after</div>"
            let script = """
            on run argv
                tell application "Notes"
                    set acc to account "iCloud"
                    if not (exists folder "Rebord-test" of acc) then make new folder at acc with properties {name:"Rebord-test"}
                    set f to folder "Rebord-test" of acc
                    set n to make new note at f with properties {body:(item 1 of argv)}
                    delay 1
                    set c1 to count of attachments of n
                    set b to body of n
                    set body of n to (item 1 of argv)
                    delay 1
                    set c2 to count of attachments of n
                    set b2 to body of n
                    delete n
                    delete f
                    return (c1 as string) & (character id 31) & (c2 as string) & (character id 31) & b & (character id 31) & b2
                end tell
            end run
            """
            let r = osa(script, [body])
            let f = r.out.components(separatedBy: "\u{1F}")
            debugLog("PROBE ok=\(r.ok) err=\(r.err.prefix(200))")
            if f.count == 4 {
                func short(_ s: String) -> String { s.replacingOccurrences(of: #"base64,[A-Za-z0-9+/=]{40,}"#, with: "base64,<…\(s.count)>", options: .regularExpression) }
                debugLog("PROBE attachments after create=\(f[0]) after rewrite=\(f[1])")
                debugLog("PROBE body1: \(short(f[2]).prefix(600))")
                debugLog("PROBE body2: \(short(f[3]).prefix(600))")
            }
        }
    }

    static let probeScript = """
    tell application "Notes"
    \(accountPart)
        return name of acc
    end tell
    """

    /// argv: folder, note id, HTML (without photos), modification date last seen, attachments known to be
    /// Rebord's old "File" photos, then one JPEG path per photo. Replies id ␟ date ␟ HTML as Notes stores it,
    /// or CHANGED (edited in Notes since: read it first), or ATTACH (holds attachments Rebord can't carry).
    static let writeScript = """
    on run argv
        set folderName to item 1 of argv
        set noteId to item 2 of argv
        set theBody to item 3 of argv
        set seen to item 4 of argv
        set extra to (item 5 of argv) as integer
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
                if seen is not "" and ((modification date of n) as «class isot» as string) > seen then return "CHANGED"
                set AppleScript's text item delimiters to "<img"
                set photoCount to (count of text items of (body of n as string)) - 1
                set AppleScript's text item delimiters to ""
                if (count of attachments of n) > (photoCount + extra) then return "ATTACH"
                set body of n to theBody
            end if
            repeat with i from 6 to (count of argv)
                set nBefore to count of attachments of n
                make new attachment at n with data (POSIX file (item i of argv))
                -- Notes adds the same photo twice: keep one
                repeat while (count of attachments of n) > (nBefore + 1)
                    delete attachment (count of attachments of n) of n
                end repeat
            end repeat
            return (id of n) & (character id 31) & ((modification date of n) as «class isot» as string) & (character id 31) & (body of n)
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
