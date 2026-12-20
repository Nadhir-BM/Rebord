// Rebord — sticky notes that live on the edge of your Mac screen.
// Native shell: one transparent overlay panel above every app (tabs, names, note card),
// rendered by a WKWebView. The panel lets clicks fall through everywhere except on the UI.

import Cocoa
import WebKit
import Carbon.HIToolbox
import Speech
import AVFoundation
import CryptoKit
import Security
import ServiceManagement

// MARK: - Encrypted storage (AES-GCM, key in a private file only you can read)

enum Vault {
    static let service = "app.rebord.notes"
    static let account = "encryption-key"

    static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Rebord", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var file: URL { dir.appendingPathComponent("notes.sealed") }

    static var keyFile: URL { dir.appendingPathComponent("key") }
    static var cached: SymmetricKey?

    /// 256-bit key in ~/Library/Application Support/Rebord/key, readable only by your user (0600).
    /// (A Keychain key would ask for your password after every rebuild of an unsigned app.)
    static func key() -> SymmetricKey {
        if let cached { return cached }
        if let d = try? Data(contentsOf: keyFile), d.count == 32 {
            cached = SymmetricKey(data: d); return cached!
        }
        // notes sealed with a key we no longer have are kept aside, never deleted
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("notes-\(Int(Date().timeIntervalSince1970)).unreadable"))
        }
        let k = SymmetricKey(size: .bits256)
        let raw = k.withUnsafeBytes { Data($0) }
        FileManager.default.createFile(atPath: keyFile.path, contents: raw, attributes: [.posixPermissions: 0o600])
        cached = k
        return k
    }

    static func save(_ json: String) {
        guard let data = json.data(using: .utf8) else { return }
        do {
            let box = try AES.GCM.seal(data, using: key())
            if let c = box.combined { try c.write(to: file, options: .atomic) }
        } catch { NSLog("Rebord save failed: \(error)") }
    }

    static func load() -> String? {
        guard let c = try? Data(contentsOf: file),
              let box = try? AES.GCM.SealedBox(combined: c),
              let d = try? AES.GCM.open(box, using: key()) else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

// MARK: - Global hot keys (Carbon)

final class HotKeys {
    static let shared = HotKeys()
    var refs: [UInt32: EventHotKeyRef] = [:]
    var onPress: ((UInt32) -> Void)?
    var onRelease: ((UInt32) -> Void)?

    init() {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let kind = GetEventKind(event)
            DispatchQueue.main.async {
                if kind == UInt32(kEventHotKeyPressed) { HotKeys.shared.onPress?(hk.id) }
                else { HotKeys.shared.onRelease?(hk.id) }
            }
            return noErr
        }, 2, &specs, nil, nil)
    }

    func set(id: UInt32, keyCode: UInt32, carbonMods: UInt32) {
        if let r = refs[id] { UnregisterEventHotKey(r); refs[id] = nil }
        guard keyCode != UInt32.max else { return }
        var ref: EventHotKeyRef?
        let hid = EventHotKeyID(signature: OSType(0x5242_4F44), id: id) // 'RBOD'
        let st = RegisterEventHotKey(keyCode, carbonMods, hid, GetApplicationEventTarget(), 0, &ref)
        debugLog("register hotkey \(id) key=\(keyCode) mods=\(carbonMods) status=\(st)")
        if st == noErr, let ref { refs[id] = ref }
    }
}

func carbonMods(_ f: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if f.contains(.command) { m |= UInt32(cmdKey) }
    if f.contains(.option) { m |= UInt32(optionKey) }
    if f.contains(.control) { m |= UInt32(controlKey) }
    if f.contains(.shift) { m |= UInt32(shiftKey) }
    return m
}

func shortcutLabel(keyCode: UInt16, flags: NSEvent.ModifierFlags, chars: String?) -> String {
    var s = ""
    if flags.contains(.control) { s += "⌃" }
    if flags.contains(.option) { s += "⌥" }
    if flags.contains(.shift) { s += "⇧" }
    if flags.contains(.command) { s += "⌘" }
    let special: [UInt16: String] = [49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 53: "⎋", 123: "←", 124: "→", 125: "↓", 126: "↑"]
    if let sp = special[keyCode] { s += sp } else { s += (chars ?? "?").uppercased() }
    return s
}

// MARK: - Dictation (on-device speech to text)

final class Dictation {
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    var locale: String = ""
    var running: Bool { engine != nil }

    func start(onText: @escaping (String, Bool) -> Void, onState: @escaping (String) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else { onState("denied"); return }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    DispatchQueue.main.async {
                        guard ok else { onState("denied"); return }
                        self.begin(onText: onText, onState: onState)
                    }
                }
            }
        }
    }

    private func begin(onText: @escaping (String, Bool) -> Void, onState: @escaping (String) -> Void) {
        stop()
        let loc = locale.isEmpty ? Locale.current : Locale(identifier: locale)
        guard let rec = SFSpeechRecognizer(locale: loc) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              rec.isAvailable else { onState("unavailable"); return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        req.addsPunctuation = true
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let fmt = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in req.append(buf) }
        do { eng.prepare(); try eng.start() } catch { onState("unavailable"); return }
        engine = eng; request = req
        onState("live")
        task = rec.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                if let r = result { onText(r.bestTranscription.formattedString, r.isFinal) }
                if error != nil || (result?.isFinal ?? false) {
                    self?.stop(); onState("idle")
                }
            }
        }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        request?.endAudio()
        engine = nil; request = nil
        task?.finish(); task = nil
    }
}

// MARK: - Windows

/// ⌘C, ⌘V, ⌘X, ⌘A, ⌘Z work even though the app is never in front and has no menu bar.
func editShortcut(_ e: NSEvent, from sender: Any) -> Bool {
    guard e.type == .keyDown else { return false }
    let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
    guard f == .command || f == [.command, .shift], let ch = e.charactersIgnoringModifiers?.lowercased() else { return false }
    var sel: Selector?
    switch ch {
    case "x": sel = #selector(NSText.cut(_:))
    case "c": sel = #selector(NSText.copy(_:))
    case "v": sel = #selector(NSText.paste(_:))
    case "a": sel = #selector(NSText.selectAll(_:))
    case "z": sel = f.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
    default: break
    }
    if let sel { return NSApp.sendAction(sel, to: nil, from: sender) }
    return false
}

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        if editShortcut(e, from: self) { return true }
        return super.performKeyEquivalent(with: e)
    }
}

final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if f == .command, e.charactersIgnoringModifiers == "w" { performClose(nil); return true }
        if editShortcut(e, from: self) { return true }
        return super.performKeyEquivalent(with: e)
    }
}

final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

let imageReplies = ImageReplyHandler()
let imageScheme = ImageSchemeHandler()

func makeWebView(handler: WKScriptMessageHandler, page: String) -> WKWebView {
    let cfg = WKWebViewConfiguration()
    cfg.userContentController.add(WeakHandler(handler), name: "app")
    cfg.userContentController.addScriptMessageHandler(imageReplies, contentWorld: .page, name: "img")
    cfg.setURLSchemeHandler(imageScheme, forURLScheme: "rebord-img")
    cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
    let wv = WKWebView(frame: .zero, configuration: cfg)
    wv.setValue(false, forKey: "drawsBackground")
    if let res = Bundle.main.resourceURL {
        let url = res.appendingPathComponent("web/\(page)")
        wv.loadFileURL(url, allowingReadAccessTo: res.appendingPathComponent("web"))
    }
    return wv
}

func jsString(_ s: String) -> String {
    let d = try! JSONSerialization.data(withJSONObject: [s])
    let a = String(data: d, encoding: .utf8)!
    return String(a.dropFirst().dropLast())
}

// MARK: - App

func debugLog(_ s: String) {
    guard ProcessInfo.processInfo.environment["REBORD_DEBUG"] != nil || FileManager.default.fileExists(atPath: Vault.dir.appendingPathComponent("debug").path) else { return }
    let url = Vault.dir.appendingPathComponent("debug.log")
    let line = "\(Date()) \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate {
    static var shared: AppDelegate!

    var panel: OverlayPanel!
    var web: WKWebView!
    var settingsWindow: NSWindow?
    var settingsWeb: WKWebView?
    var status: NSStatusItem!

    var stateJSON = ""
    var settings: [String: Any] = [:]
    var rects: [CGRect] = []
    var capture = false
    var lastPointer = CGPoint(x: -1, y: -1)
    var lastButtons = -1
    var ready = false
    var hiddenAll = false
    var timer: Timer?
    var saveWork: DispatchWorkItem?
    let dictation = Dictation()
    let phone = NotesSyncManager()
    let myLaunch = MyLaunchLink()
    let widgets = MyLaunchWidgets()
    private var widgetJSON: String?    // the last copy of the notes made for the widgets
    let updates = GitHubUpdateManager.shared
    let updateWindow = UpdateWindowController()
    let onboarding = OnboardingManager()
    var recordMonitor: Any?
    var voiceHeld = false

    func applicationDidFinishLaunching(_ n: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory)
        debugLog("launched")
        stateJSON = Vault.load() ?? ""
        let snapshot = stateJSON
        DispatchQueue.global(qos: .background).async { ImageStore.collectGarbage(referencedIn: snapshot) }
        // the photo picker needs Rebord in front; afterwards the keyboard goes back to the note
        imageReplies.beforePicker = { NSApp.activate(ignoringOtherApps: true) }
        imageReplies.afterPicker = { [weak self] in self?.panel.makeKeyAndOrderFront(nil) }
        debugLog("state \(stateJSON.count) bytes")
        readSettings()
        buildPanel()
        buildStatusItem()
        phone.js = { [weak self] code in self?.js(code) }
        myLaunch.onText = { [weak self] text, rejected in self?.sendMyLaunch(text, rejected: rejected) }
        widgets.onActions = { [weak self] in self?.runWidgetActions($0) }
        LocalizationManager.shared.onChange = { [weak self] in self?.languageChanged() }
        updates.onChange = { [weak self] in self?.pushStateToSettings() }
        updates.onAvailable = { [weak self] in guard let self else { return }; self.updateWindow.show(self.updates) }
        updates.onBeforeTerminateForUpdate = { [weak self] in
            guard let self else { return }
            self.saveWork?.cancel()
            if !self.stateJSON.isEmpty { Vault.save(self.stateJSON) }
        }
        updates.start()
        if ProcessInfo.processInfo.environment["REBORD_NOTES_IMAGE_PROBE"] != nil { NotesSyncManager.imageProbe() }
        if let t = ProcessInfo.processInfo.environment["REBORD_OPEN_SETTINGS_AFTER"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.showSettings(section: "general") }
        }
        onboarding.prepare = { [weak self] kind in self?.js("R.command({type:'tour',step:'\(kind.rawValue)'})") }
        onboarding.hasMyLaunch = { [weak self] in self?.myLaunch.installed ?? false }
        onboarding.openMyLaunch = { [weak self] in self?.openMyLaunch(note: nil) }
        onboarding.onClose = { [weak self] in self?.js("R.command({type:'tour',step:'end'})") }
        phone.onStatus = { [weak self] in
            guard let self else { return }
            self.pushStateToSettings()
            let err = self.phone.lastError.isEmpty ? "" : "1"
            self.js("R.syncStatus({syncing:\(self.phone.syncing), error:'\(err)'})")
        }
        HotKeys.shared.onPress = { [weak self] id in self?.hotKeyDown(id) }
        HotKeys.shared.onRelease = { [weak self] id in self?.hotKeyUp(id) }
        applyNativeSettings()

        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.js("R.outsideClick()")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.placePanel() }
        timer = Timer(timeInterval: 1.0 / 90.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: overlay

    func buildPanel() {
        panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.acceptsMouseMovedEvents = true
        panel.isReleasedWhenClosed = false
        web = makeWebView(handler: self, page: "overlay.html")
        web.navigationDelegate = self
        panel.contentView = web
        placePanel()
        panel.orderFrontRegardless()
    }

    var targetScreen: NSScreen {
        let idx = settings["screen"] as? Int ?? 0
        let all = NSScreen.screens
        if idx > 0 && idx < all.count { return all[idx] }
        return NSScreen.screens.first ?? NSScreen.main!
    }

    func placePanel() {
        let s = targetScreen
        panel.setFrame(s.frame, display: true)
        let f = s.frame, v = s.visibleFrame
        let insets = ["top": f.maxY - v.maxY, "bottom": v.minY - f.minY, "left": v.minX - f.minX, "right": f.maxX - v.maxX]
        if let d = try? JSONSerialization.data(withJSONObject: insets), let str = String(data: d, encoding: .utf8) {
            js("R.insets(\(str))")
        }
    }

    func tick() {
        guard ready else { return }
        let loc = NSEvent.mouseLocation
        let f = panel.frame
        let p = CGPoint(x: (loc.x - f.minX).rounded(), y: (f.maxY - loc.y).rounded())
        let buttons = NSEvent.pressedMouseButtons
        let inside = capture || rects.contains { $0.insetBy(dx: -1, dy: -1).contains(p) }
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if p != lastPointer || buttons != lastButtons {
            lastPointer = p; lastButtons = buttons
            js("R.pointer(\(Int(p.x)),\(Int(p.y)),\(buttons))")
        }
    }

    func js(_ code: String) {
        guard ready || code.hasPrefix("R.boot") else { return }
        web?.evaluateJavaScript(code, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === web {
            ready = true
            debugLog("overlay ready")
            if !onboarding.isDone {   // first launch: the tour, once the tabs are on screen
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.showTutorial() }
            }
            let st = stateJSON.isEmpty ? "null" : stateJSON
            web.evaluateJavaScript(LocalizationManager.shared.webScript, completionHandler: nil)
            web.evaluateJavaScript("R.boot(\(st), \(DefaultSettingsManager.json))", completionHandler: nil)
            sendMyLaunch(myLaunch.text, rejected: false)   // what was written in the widget while Rebord was closed
            myLaunch.start()
            widgets.start()
            watchMyLaunch()
            placePanel()
        } else if webView === settingsWeb {
            webView.evaluateJavaScript(LocalizationManager.shared.webScript, completionHandler: nil)
            pushStateToSettings()
        }
    }

    // MARK: messages

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let body = m.body as? [String: Any], let type = body["type"] as? String else { return }
        let fromSettings = m.webView === settingsWeb
        switch type {
        case "rects":
            let arr = body["rects"] as? [[Double]] ?? []
            rects = arr.compactMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
            capture = body["capture"] as? Bool ?? false
        case "focus":
            debugLog("focus \(body["on"] ?? "")")
            if body["on"] as? Bool == true {
                panel.makeKeyAndOrderFront(nil)
                panel.makeFirstResponder(web)
            } else if panel.isKeyWindow {
                // hand the keyboard back to the app that was in front
                panel.orderOut(nil); panel.orderFrontRegardless()
            }
        case "save":
            if let s = body["state"] as? String {
                stateJSON = s
                readSettings()
                applyNativeSettings()
                saveWork?.cancel()
                let w = DispatchWorkItem { Vault.save(s) }
                saveWork = w
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4, execute: w)
                if !fromSettings { pushStateToSettings() }
            }
        case "openURL":
            if var s = body["url"] as? String {
                if !s.contains("://") { s = "https://" + s }
                if let u = URL(string: s) { NSWorkspace.shared.open(u) }
            }
        case "dictate":
            if body["on"] as? Bool == true { startDictation() } else { dictation.stop(); js("R.dictation(null,'idle')") }
        case "openSettings":
            showSettings(section: body["section"] as? String ?? "general")
        case "settingsCmd":
            // a command from the Settings window for the overlay (open a note, restore, change settings, …)
            if let cmd = body["cmd"] { forward(cmd) }
        case "recordShortcut":
            recordShortcut(id: body["id"] as? String ?? "")
        case "screens":
            pushStateToSettings()
        case "log":
            debugLog("js: " + (body["msg"] as? String ?? ""))
        case "syncPush":
            phone.push(body["items"] as? [[String: Any]] ?? [])
        case "syncSeen":
            if let id = body["id"] as? String, let n = body["notes"] as? String { phone.seen(id, notes: n) }
        case "myLaunchWrite":
            if let t = body["text"] as? String { myLaunch.write(t, was: body["was"] as? String ?? "") }
        case "widgetNotes":
            widgetJSON = body["json"] as? String
            widgets.publish(myLaunch.installed ? widgetJSON : nil)
        case "openMyLaunch":
            openMyLaunch(note: body["note"] as? String)
        case "syncForget":
            if let id = body["id"] as? String { phone.forget(id) }
        case "tourRects":
            var r: [String: CGRect] = [:]
            for (k, v) in body["rects"] as? [String: [Double]] ?? [:] where v.count == 4 {
                r[k] = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            }
            onboarding.model.rects = r
        case "tutorial":
            settingsWindow?.orderOut(nil)
            showTutorial()
        case "updateCheck":
            updates.checkForUpdates(manual: true)
        case "updateDownload":
            updateWindow.show(updates); updates.downloadAndInstall()
        case "updateShow":
            updateWindow.show(updates)
        case "updateCancel":
            updates.cancelDownload()
        case "updateInstall":
            updates.applyUpdateAndRelaunch()
        case "updateAuto":
            updates.autoCheckEnabled = body["on"] as? Bool ?? true
        case "syncNow":
            phone.syncNow()
        case "showNote":
            if let id = body["note"] as? String { phone.show(note: id) }
        case "syncOpen":
            let app = (body["app"] as? String) == "reminders" ? "Reminders" : "Notes"
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/\(app).app"))
        case "haptic":
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case "quit":
            NSApp.terminate(nil)
        case "hideAll":
            toggleHideAll()
        case "openAtLogin":
            setLogin(body["on"] as? Bool ?? false)
        default: break
        }
    }

    func openMyLaunch(note: String?) {
        if myLaunch.installed { forward(["type": "widgetActions", "actions": [["op": "link"]]]) }
        settingsWindow?.orderOut(nil)
        myLaunch.openGallery(note: note)
    }

    /// MyLaunch installed while Rebord was running: its widgets get the notes without any click.
    func watchMyLaunch() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.ready,
                  (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == MyLaunchLink.bundleID else { return }
            self.sendMyLaunch(self.myLaunch.text, rejected: false)
            self.widgets.publish(self.widgetJSON)
            self.pushStateToSettings()
        }
    }

    func sendMyLaunch(_ text: String?, rejected: Bool) {
        js("R.myLaunch(\(myLaunch.installed), \(text.map(jsString) ?? "null"), \(rejected))")
    }

    /// Ticks, new tasks and "open this note" coming from MyLaunch's widgets.
    func runWidgetActions(_ actions: [[String: Any]]) {
        if hiddenAll, actions.contains(where: { ["open", "new"].contains($0["op"] as? String ?? "") }) { toggleHideAll() }
        forward(["type": "widgetActions", "actions": actions])
    }

    func forward(_ cmd: Any) {
        if let d = try? JSONSerialization.data(withJSONObject: cmd), let s = String(data: d, encoding: .utf8) {
            js("R.command(\(s))")
        }
    }

    // MARK: settings that the native side needs

    func readSettings() {
        // a new install has nothing saved yet: start from the shipped defaults
        guard let d = stateJSON.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let s = o["settings"] as? [String: Any] else { settings = DefaultSettingsManager.dictionary; return }
        settings = DefaultSettingsManager.dictionary.merging(s) { _, saved in saved }
    }

    var lastScreen = -1
    var lastShortcuts = ""
    func applyNativeSettings() {
        panel?.sharingType = (settings["hideFromCapture"] as? Bool ?? false) ? .none : .readOnly
        dictation.locale = settings["voiceLang"] as? String ?? ""
        LocalizationManager.shared.set(settings["lang"] as? String ?? "system")
        phone.setInterval((settings["syncInterval"] as? Double) ?? 30)
        status?.isVisible = settings["menuBar"] as? Bool ?? true
        phone.setEnabled((settings["sync"] as? [String: Any])?["on"] as? Bool ?? false)
        let tagged = settings["tagged"] as? [String: Any]
        phone.setTagged(tagged?["on"] as? Bool ?? false, tag: tagged?["tag"] as? String ?? "rebord")
        let scr = settings["screen"] as? Int ?? 0
        if scr != lastScreen { lastScreen = scr; if panel != nil { placePanel() } }
        let sc = settings["shortcuts"] as? [String: [String: Any]] ?? [:]
        let sig = sc.keys.sorted().map { k in "\(k):\(sc[k]?["key"] ?? "")/\(sc[k]?["mods"] ?? "")" }.joined(separator: ",")
        if sig != lastShortcuts {
            lastShortcuts = sig
            let defaults: [String: (UInt32, UInt32, UInt32)] = [
                "open": (1, UInt32(kVK_ANSI_N), UInt32(controlKey | optionKey)),
                "hide": (2, UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey)),
                "voice": (3, UInt32(kVK_Space), UInt32(controlKey | optionKey))]
            for (name, def) in defaults {
                if let v = sc[name], let k = v["key"] as? Int, let m = v["mods"] as? Int {
                    HotKeys.shared.set(id: def.0, keyCode: k < 0 ? UInt32.max : UInt32(k), carbonMods: UInt32(m))
                } else {
                    HotKeys.shared.set(id: def.0, keyCode: def.1, carbonMods: def.2)
                }
            }
        }
    }

    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { NSLog("Rebord login item: \(error)") }
    }

    // MARK: hot keys

    func hotKeyDown(_ id: UInt32) {
        debugLog("hotkey \(id) ready=\(ready)")
        switch id {
        case 1: if hiddenAll { toggleHideAll() }; js("R.command({type:'toggleLast'})")
        case 2: toggleHideAll()
        case 3:
            voiceHeld = true
            if hiddenAll { toggleHideAll() }
            js("R.command({type:'voiceStart'})")
        default: break
        }
    }

    func hotKeyUp(_ id: UInt32) {
        if id == 3 && voiceHeld {
            voiceHeld = false
            dictation.stop()
            js("R.dictation(null,'idle')")
        }
    }

    func toggleHideAll() {
        hiddenAll.toggle()
        js("R.command({type:'hideAll',on:\(hiddenAll)})")
        if hiddenAll { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        status.menu?.item(withTag: 7)?.title = hiddenAll ? L("Show everything") : L("Hide everything")
    }

    func startDictation() {
        dictation.start(onText: { [weak self] text, final in
            self?.js("R.dictation(\(jsString(text)),'\(final ? "final" : "partial")')")
        }, onState: { [weak self] st in
            self?.js("R.dictation(null,'\(st)')")
        })
    }

    // MARK: shortcut recorder (Settings → Shortcuts)

    func recordShortcut(id: String) {
        if let m = recordMonitor { NSEvent.removeMonitor(m) }
        HotKeys.shared.refs.values.forEach { UnregisterEventHotKey($0) }
        HotKeys.shared.refs = [:]
        lastShortcuts = ""
        recordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if e.keyCode == 53 && flags.isEmpty { // Esc cancels
                self.finishRecording(id: id, payload: nil); return nil
            }
            if e.keyCode == 51 && flags.isEmpty { // Delete clears
                self.finishRecording(id: id, payload: ["key": -1, "mods": 0, "label": "None"]); return nil
            }
            guard !flags.subtracting(.shift).isEmpty else { NSSound.beep(); return nil }
            let label = shortcutLabel(keyCode: e.keyCode, flags: flags, chars: e.charactersIgnoringModifiers)
            self.finishRecording(id: id, payload: ["key": Int(e.keyCode), "mods": Int(carbonMods(flags)), "label": label])
            return nil
        }
    }

    func finishRecording(id: String, payload: [String: Any]?) {
        if let m = recordMonitor { NSEvent.removeMonitor(m); recordMonitor = nil }
        if let p = payload {
            forward(["type": "setShortcut", "id": id, "value": p])
        } else {
            applyNativeSettings()
            settingsWeb?.evaluateJavaScript("S.recorded(null)", completionHandler: nil)
        }
    }

    // MARK: settings window

    func showSettings(section: String) {
        if settingsWindow == nil {
            let w = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Rebord"
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 720, height: 460)
            w.backgroundColor = NSColor(red: 0.13, green: 0.14, blue: 0.15, alpha: 1)
            w.appearance = NSAppearance(named: .darkAqua)
            w.delegate = self
            let wv = makeWebView(handler: self, page: "settings.html")
            wv.navigationDelegate = self
            w.contentView = wv
            settingsWindow = w; settingsWeb = wv
        }
        if let w = settingsWindow, !w.isVisible { centerOnActiveScreen(w) }
        settingsWeb?.evaluateJavaScript("window.S && S.go(\(jsString(section)))", completionHandler: nil)
        pendingSection = section
        NSApp.setActivationPolicy(.regular)
        // Opened from a note (⚙︎ → Settings) Rebord isn't the app in front, and macOS may refuse to bring it
        // forward: the window would open behind. So it's put in front anyway, then made key once Rebord is active.
        NSApp.activate()
        settingsWindow?.orderFrontRegardless()
        settingsWindow?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let w = self?.settingsWindow, w.isVisible else { return }
            NSApp.activate()
            w.orderFrontRegardless()
            w.makeKey()
        }
        sendStateToSettings()   // it was closed: bring it up to date
    }
    var pendingSection = "general"

    /// Centres the window on the screen the pointer is on (where you clicked), inside its usable area
    /// (no menu bar, no Dock), shrinking it if that screen is smaller than the window.
    func centerOnActiveScreen(_ w: NSWindow) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { w.center(); return }
        let vis = screen.visibleFrame
        var size = w.frame.size
        size.width = max(min(size.width, vis.width - 40), min(w.minSize.width, vis.width))
        size.height = max(min(size.height, vis.height - 40), min(w.minSize.height, vis.height))
        let origin = NSPoint(x: (vis.midX - size.width / 2).rounded(), y: (vis.midY - size.height / 2).rounded())
        w.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    func windowWillClose(_ n: Notification) {
        if (n.object as? NSWindow) === settingsWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Many changes can arrive at once (a sync reports each step): send Settings one update for them all,
    /// and nothing while the window is closed.
    private var settingsPushPending = false
    func pushStateToSettings() {
        guard settingsWeb != nil, settingsWindow?.isVisible == true else { return }
        guard !settingsPushPending else { return }
        settingsPushPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.settingsPushPending = false
            self?.sendStateToSettings()
        }
    }

    private func sendStateToSettings() {
        guard let sw = settingsWeb else { return }
        let screens = NSScreen.screens.enumerated().map { i, s in
            i == 0 ? "\(s.localizedName) (main)" : s.localizedName
        }
        let langs = SFSpeechRecognizer.supportedLocales().map { $0.identifier }.sorted()
        let extra: [String: Any] = ["screens": screens, "langs": langs, "version": "1.0",
                                    "login": SMAppService.mainApp.status == .enabled, "section": pendingSection,
                                    "sync": phone.statusInfo, "update": updates.info, "notSyncing": Array(phone.notSyncing),
                                    "myLaunch": myLaunch.installed]
        let ex = (try? JSONSerialization.data(withJSONObject: extra)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let st = stateJSON.isEmpty ? "null" : stateJSON
        sw.evaluateJavaScript("window.S && S.state(\(st), \(ex))", completionHandler: nil)
    }

    // MARK: menu bar

    func buildStatusItem() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = status.button {
            let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
                NSColor.black.setStroke()
                let card = NSBezierPath(roundedRect: NSRect(x: 2.5, y: 3.5, width: 10, height: 11), xRadius: 2.5, yRadius: 2.5)
                card.lineWidth = 1.4; card.stroke()
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(x: 14.5, y: 10, width: 2.5, height: 5), xRadius: 1, yRadius: 1).fill()
                NSBezierPath(roundedRect: NSRect(x: 14.5, y: 3, width: 2.5, height: 5), xRadius: 1, yRadius: 1).fill()
                return true
            }
            img.isTemplate = true
            b.image = img
        }
        buildMenu()
    }

    func buildMenu() {
        let menu = NSMenu()
        func item(_ t: String, _ sel: Selector, _ key: String = "", tag: Int = 0) {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: key); i.target = self; i.tag = tag; menu.addItem(i)
        }
        item(L("New sticky"), #selector(menuNew))
        item(L("Search notes…"), #selector(menuSearch))
        item(hiddenAll ? L("Show everything") : L("Hide everything"), #selector(menuHide), tag: 7)
        menu.addItem(.separator())
        item(L("Settings…"), #selector(menuSettings), ",")
        item(L("How to use Rebord"), #selector(menuHelp))
        item(L("Show the tutorial"), #selector(menuTutorial))
        item(L("Check for updates…"), #selector(menuUpdates))
        menu.addItem(.separator())
        item(L("Quit Rebord"), #selector(menuQuit), "q")
        status.menu = menu
    }

    func languageChanged() {
        web?.evaluateJavaScript(LocalizationManager.shared.webScript, completionHandler: nil)
        settingsWeb?.evaluateJavaScript(LocalizationManager.shared.webScript, completionHandler: nil)
        buildMenu()
    }

    @objc func menuNew() { if hiddenAll { toggleHideAll() }; js("R.command({type:'newSticky'})") }
    @objc func menuSearch() { showSettings(section: "search") }
    @objc func menuHide() { toggleHideAll() }
    @objc func menuSettings() { showSettings(section: "general") }
    @objc func menuHelp() { showSettings(section: "help") }
    @objc func menuQuit() { NSApp.terminate(nil) }
    func showTutorial() {
        if hiddenAll { toggleHideAll() }
        onboarding.show(on: panel.frame)
    }
    @objc func menuTutorial() { showTutorial() }
    @objc func menuUpdates() { showSettings(section: "updates"); updates.checkForUpdates(manual: true) }

    /// Opening Rebord again (from Applications, Spotlight, the Dock) shows Settings: the way back when
    /// the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(section: "general")
        return false
    }

    func applicationWillTerminate(_ n: Notification) {
        saveWork?.cancel()
        if !stateJSON.isEmpty { Vault.save(stateJSON) }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
