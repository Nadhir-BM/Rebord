// GitHubUpdateManager — Rebord updates from its GitHub releases.
//
// Ported from DualStream's UpdateManager (same flow, same states, same installer):
//   check (GitHub Releases API, then version.json as a fallback) → compare versions and builds →
//   notify → download with progress (cancellable) → verify → stage → swap the app atomically → relaunch.
// Rebord adds two checks before anything is installed:
//   • origin: every download must come from github.com / its asset servers, over HTTPS;
//   • integrity: the archive's SHA-256 must match the "<archive>.sha256" file published with the release.
// Then, as in DualStream, the app inside must be Rebord (same bundle id) with an intact code signature.

import AppKit
import Combine
import CryptoKit
import Foundation
import Security
import SwiftUI
import UserNotifications

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(version: String)
    case updateAvailable(version: String, notes: String, downloadUrl: URL?)
    case downloading(progress: Double)
    case verifying
    case readyToRestart(version: String)
    case installing
    case error(message: String)

    var hasUpdateAvailable: Bool {
        switch self { case .updateAvailable, .readyToRestart: return true; default: return false }
    }
}

@MainActor
final class GitHubUpdateManager: NSObject, ObservableObject {
    static let shared = GitHubUpdateManager()

    static let repoOwner = "Nadhir-BM"
    static let repoName = "Rebord"
    nonisolated static let appName = "Rebord"
    nonisolated private static let allowedHosts: Set<String> = ["github.com", "api.github.com", "objects.githubusercontent.com",
                                                    "release-assets.githubusercontent.com", "raw.githubusercontent.com",
                                                    "codeload.github.com"]
    private static let autoCheckKey = "RebordAutoCheckUpdates"
    private static let lastCheckDateKey = "RebordLastUpdateCheckDate"
    private static let dismissedKey = "RebordDismissedUpdate"

    var onChange: () -> Void = {}
    var onAvailable: () -> Void = {}
    var onBeforeTerminateForUpdate: (() -> Void)?

    @Published private(set) var state: UpdateState = .idle { didSet { onChange(); selfTestStep() } }
    /// Test hook (REBORD_UPDATE_SELFTEST=1): check → download → verify → install → relaunch, with no clicks.
    nonisolated static let selfTest = ProcessInfo.processInfo.environment["REBORD_UPDATE_SELFTEST"] != nil
    private func selfTestStep() {
        guard Self.selfTest else { return }
        switch state {
        case .updateAvailable: DispatchQueue.main.async { self.downloadAndInstall() }
        case .readyToRestart: DispatchQueue.main.async { self.applyUpdateAndRelaunch() }
        default: break
        }
    }
    @Published private(set) var lastChecked: Date? {
        didSet { if let lastChecked { UserDefaults.standard.set(lastChecked, forKey: Self.lastCheckDateKey) } }
    }
    @Published var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey); onChange() }
    }
    private(set) var latestNotes = ""

    private var activeDownloadTask: URLSessionDownloadTask?
    private var downloadObservation: NSKeyValueObservation?
    private var pendingAssetExtension = "zip"
    private var pendingChecksumUrl: URL?
    private var notificationProxy: UpdateNotificationProxy?
    private var stagedUpdateContext: (tempDir: URL, newAppURL: URL, targetAppPath: String)?
    private var periodicTimer: Timer?
    private var isCheckingInProgress = false

    override private init() {
        autoCheckEnabled = UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil ? true : UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        lastChecked = UserDefaults.standard.object(forKey: Self.lastCheckDateKey) as? Date
        super.init()
    }

    /// Called once the app is up (as DualStream does: first check 1.2 s after launch, then every 12 h).
    func start() {
        setupNotifications()
        if Self.selfTest { checkForUpdates(manual: true); return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, self.autoCheckEnabled else { return }
            self.checkForUpdates(manual: false)
        }
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 43200, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.autoCheckEnabled else { return }
                self.checkForUpdates(manual: false)
            }
        }
    }

    // MARK: notifications

    private func setupNotifications() {
        let proxy = UpdateNotificationProxy { [weak self] in Task { @MainActor [weak self] in self?.handleNotificationClick() } }
        notificationProxy = proxy
        let center = UNUserNotificationCenter.current()
        center.delegate = proxy
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func handleNotificationClick() {
        if case .readyToRestart = state { applyUpdateAndRelaunch() } else { onAvailable() }
    }

    private func notify(_ id: String, title: String, subtitle: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.subtitle = subtitle; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { _ in }
    }

    // MARK: versions (DualStream's comparison)

    nonisolated static func normalizeVersionComponents(_ version: String) -> [Int] {
        let cleaned = version.trimmingCharacters(in: CharacterSet(charactersIn: "vV. \t\n"))
            .split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        var parts = cleaned.split(separator: ".").map { Int($0) ?? 0 }
        while parts.count < 3 { parts.append(0) }
        return parts
    }

    nonisolated static func isRemoteVersionNewer(_ remote: String, than local: String) -> Bool {
        let r = normalizeVersionComponents(remote), l = normalizeVersionComponents(local)
        for i in 0..<max(r.count, l.count) {
            let a = i < r.count ? r[i] : 0, b = i < l.count ? l[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    nonisolated static func isSameVersion(_ a: String, _ b: String) -> Bool {
        !isRemoteVersionNewer(a, than: b) && !isRemoteVersionNewer(b, than: a)
    }

    /// A release republished under the same version carries its build in its name: "Rebord v1.1.0 (build 3)".
    nonisolated static func remoteBuild(fromReleaseName name: String?) -> Int? {
        guard let name, let range = name.range(of: #"build\s*(\d+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Int(name[range].filter(\.isNumber))
    }

    nonisolated static func versionLabel(_ version: String, build: Int?) -> String {
        guard let build, build > 0 else { return version }
        return "\(version) (build \(build))"
    }

    var currentAppVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0" }
    var currentAppBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }
    var installedVersionLabel: String { Self.versionLabel(currentAppVersion, build: currentAppBuild) }

    // MARK: check

    func checkForUpdates(manual: Bool) {
        guard !isCheckingInProgress else { return }
        switch state {
        case .checking, .downloading, .verifying, .installing: return
        case .readyToRestart where !manual: return
        default: break
        }
        isCheckingInProgress = true
        if manual { state = .checking }
        Task { await performCheck(manual: manual) }
    }

    static var releasesPageURL: URL { URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")! }

    private func fetchLatestRelease() async throws -> [String: Any] {
        let apiEndpoints = ["https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases/latest",
                            "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases?per_page=1"]
        var lastHttpCode = 0
        for endpoint in apiEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Rebord/\(currentAppVersion) (macOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            for attempt in 1...2 {
                if let (data, response) = try? await URLSession.shared.data(for: request), let http = response as? HTTPURLResponse {
                    lastHttpCode = http.statusCode
                    if http.statusCode == 200 {
                        if let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (d["tag_name"] as? String)?.isEmpty == false { return d }
                        if let a = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], let f = a.first, (f["tag_name"] as? String)?.isEmpty == false { return f }
                    }
                }
                if attempt < 2 { try? await Task.sleep(nanoseconds: 600_000_000) }
            }
        }
        // Fallback (API quota exceeded / blocked): version.json on the repo, with a cache-buster.
        let buster = Int(Date().timeIntervalSince1970)
        for raw in ["https://raw.githubusercontent.com/\(Self.repoOwner)/\(Self.repoName)/main/version.json?t=\(buster)"] {
            guard let url = URL(string: raw) else { continue }
            var r = URLRequest(url: url)
            r.timeoutInterval = 6
            r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if let (data, response) = try? await URLSession.shared.data(for: r), let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (json["tag_name"] as? String)?.isEmpty == false {
                return json
            }
        }
        if lastHttpCode == 404 {
            throw NSError(domain: "Update", code: 404, userInfo: [NSLocalizedDescriptionKey: L("No release has been published yet.")])
        }
        throw NSError(domain: "Update", code: lastHttpCode, userInfo: [NSLocalizedDescriptionKey: lastHttpCode > 0
            ? L("GitHub isn't answering (code %ld).", lastHttpCode)
            : L("Can't reach the server. Check your internet connection.")])
    }

    private func performCheck(manual: Bool) async {
        defer { isCheckingInProgress = false }
        do {
            let json = try await fetchLatestRelease()
            guard let tagName = json["tag_name"] as? String else {
                state = manual ? .error(message: L("No version information found.")) : .idle
                return
            }
            let notes = (json["body"] as? String) ?? ""
            let cleanRemote = tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV. \t\n"))

            var archive: URL?, ext = "zip", checksum: URL?
            let assets = json["assets"] as? [[String: Any]] ?? []
            func url(_ a: [String: Any]) -> URL? { (a["browser_download_url"] as? String).flatMap(URL.init(string:)) }
            for wanted in ["zip", "dmg"] where archive == nil {
                if let a = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".\(wanted)") == true }) {
                    archive = url(a); ext = wanted
                    let name = a["name"] as? String ?? ""
                    checksum = assets.first(where: { ($0["name"] as? String) == name + ".sha256" }).flatMap(url)
                }
            }
            pendingAssetExtension = ext
            pendingChecksumUrl = checksum

            let isNewer = Self.isRemoteVersionNewer(cleanRemote, than: currentAppVersion)
                || (Self.isSameVersion(cleanRemote, currentAppVersion)
                    && (Self.remoteBuild(fromReleaseName: json["name"] as? String) ?? 0) > currentAppBuild)
            lastChecked = Date()
            let label = Self.versionLabel(cleanRemote, build: Self.remoteBuild(fromReleaseName: json["name"] as? String))
            if !notes.isEmpty { latestNotes = notes }

            if isNewer {
                state = .updateAvailable(version: label, notes: notes, downloadUrl: archive ?? (json["html_url"] as? String).flatMap(URL.init(string:)))
                let dismissed = UserDefaults.standard.string(forKey: Self.dismissedKey)
                if manual || dismissed != label { onAvailable() }
                if !manual {
                    notify("rebord.update.available.\(label)", title: L("Rebord — Update available"),
                           subtitle: L("Version %@", label), body: L("A new version of Rebord is available. Click to update."))
                }
            } else {
                state = manual ? .upToDate(version: installedVersionLabel) : .idle
                if manual {
                    let v = installedVersionLabel
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        if case .upToDate(let shown) = self?.state, shown == v { self?.state = .idle }
                    }
                }
            }
        } catch {
            state = manual ? .error(message: error.localizedDescription) : .idle
        }
    }

    func dismissPrompt() {
        if case .updateAvailable(let v, _, _) = state { UserDefaults.standard.set(v, forKey: Self.dismissedKey) }
    }

    // MARK: download

    func downloadAndInstall() {
        guard case .updateAvailable(let version, _, let downloadUrl) = state, let url = downloadUrl else { return }
        let ext = url.pathExtension.isEmpty ? pendingAssetExtension : url.pathExtension.lowercased()
        guard ext == "zip" || ext == "dmg" else { NSWorkspace.shared.open(url); return }
        guard Self.isAllowed(url) else { state = .error(message: L("This download doesn't come from Rebord's GitHub page. Nothing was installed.")); return }
        guard let checksumURL = pendingChecksumUrl else {
            state = .error(message: L("This release has no checksum file, so its integrity can't be checked. Nothing was installed."))
            return
        }
        state = .downloading(progress: 0)
        Task {
            guard let expected = await fetchChecksum(checksumURL) else {
                state = .error(message: L("The checksum of this release couldn't be read. Nothing was installed.")); return
            }
            startDownload(url, ext: ext, version: version, expectedSHA256: expected)
        }
    }

    nonisolated static func isAllowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return allowedHosts.contains(host)
    }

    private func fetchChecksum(_ url: URL) async -> String? {
        guard Self.isAllowed(url),
              let (data, response) = try? await URLSession.shared.data(from: url),
              Self.isAllowed(response.url), (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              let hex = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).first.map(String.init)?.lowercased(),
              hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    private func startDownload(_ url: URL, ext: String, version: String, expectedSHA256: String) {
        var request = URLRequest(url: url)
        request.setValue("Rebord-Updater/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/octet-stream, application/zip, */*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 90
        let session = URLSession(configuration: .default)
        let task = session.downloadTask(with: request) { [weak self] tempUrl, response, error in
            defer { session.finishTasksAndInvalidate() }
            guard let self else { return }
            if let e = error as NSError?, e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled { return }
            let http = (response as? HTTPURLResponse)?.statusCode ?? 0
            func fail(_ m: String) { Task { @MainActor [weak self] in self?.state = .error(message: m) } }
            if let error { fail(L("Download failed: %@", error.localizedDescription)); return }
            guard (200...299).contains(http) else { fail(L("GitHub server error (HTTP %ld).", http)); return }
            guard Self.isAllowed(response?.url) else { fail(L("This download doesn't come from Rebord's GitHub page. Nothing was installed.")); return }
            guard let tempUrl else { fail(L("The downloaded archive is incomplete.")); return }

            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("RebordUpdate-\(UUID().uuidString)")
            let archive = work.appendingPathComponent("update.\(ext)")
            do {
                try fm.createDirectory(at: work, withIntermediateDirectories: true)
                try fm.moveItem(at: tempUrl, to: archive)
            } catch { fail(L("Couldn't prepare the update: %@", error.localizedDescription)); return }

            Task { @MainActor [weak self] in self?.state = .verifying }
            // integrity: the archive must be exactly the one published with the release
            guard let actual = Self.sha256(of: archive), actual == expectedSHA256 else {
                try? fm.removeItem(at: work)
                fail(L("The download doesn't match the published checksum. It was deleted and nothing was installed."))
                return
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.stage(archive: archive, tempDir: work, ext: ext, version: version)
            }
        }
        downloadObservation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(progress: p.fractionCompleted)
            }
        }
        activeDownloadTask = task
        task.resume()
    }

    nonisolated static func sha256(of file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadObservation = nil
        state = .idle
    }

    // MARK: stage & install (DualStream's installer)

    private nonisolated func run(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    private nonisolated func stage(archive: URL, tempDir: URL, ext: String, version: String) async {
        let fm = FileManager.default
        let extracted = tempDir.appendingPathComponent("Extracted")
        do {
            try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
            if ext == "zip" {
                let code = try run("/usr/bin/ditto", ["-x", "-k", archive.path, extracted.path])
                guard code == 0 else { throw NSError(domain: "Update", code: Int(code), userInfo: [NSLocalizedDescriptionKey: L("Couldn't unpack the ZIP archive (code %ld).", Int(code))]) }
            } else {
                let mount = tempDir.appendingPathComponent("MountPoint")
                try fm.createDirectory(at: mount, withIntermediateDirectories: true)
                let code = try run("/usr/bin/hdiutil", ["attach", archive.path, "-mountpoint", mount.path, "-nobrowse", "-readonly", "-quiet"])
                guard code == 0 else { throw NSError(domain: "Update", code: Int(code), userInfo: [NSLocalizedDescriptionKey: L("Couldn't open the disk image (code %ld).", Int(code))]) }
                defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) }
                if let app = findAppBundle(in: mount) {
                    _ = try run("/usr/bin/ditto", [app.path, extracted.appendingPathComponent("\(Self.appName).app").path])
                }
            }
            guard let newApp = findAppBundle(in: extracted) else {
                try? fm.removeItem(at: tempDir)
                await MainActor.run { self.state = .error(message: L("Rebord.app is missing or invalid in the downloaded archive.")) }
                return
            }
            var target = Bundle.main.bundleURL.path
            if target.hasPrefix("/Volumes/") || target.contains("/var/folders/") || !fm.fileExists(atPath: target) {
                target = "/Applications/\(Self.appName).app"
            }
            let finalTarget = target
            await MainActor.run {
                if let old = self.stagedUpdateContext?.tempDir, old != tempDir { try? FileManager.default.removeItem(at: old) }
                self.stagedUpdateContext = (tempDir, newApp, finalTarget)
                self.state = .readyToRestart(version: version)
                self.notify("rebord.update.ready.\(version)", title: L("Rebord — Ready to restart"),
                            subtitle: L("Version %@", version), body: L("The update was downloaded and checked. Click to restart."))
            }
        } catch {
            try? fm.removeItem(at: tempDir)
            await MainActor.run { self.state = .error(message: L("Couldn't unpack the update: %@", error.localizedDescription)) }
        }
    }

    /// An update may only replace Rebord with Rebord: same bundle identifier, an executable,
    /// and a code signature whose seal is intact (a truncated or altered app fails here).
    nonisolated static func isTrustedUpdateBundle(_ appURL: URL, expectedBundleID: String?) -> Bool {
        let fm = FileManager.default
        guard let plist = NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist")),
              let exec = plist["CFBundleExecutable"] as? String, !exec.isEmpty else { return false }
        if let expectedBundleID, plist["CFBundleIdentifier"] as? String != expectedBundleID { return false }
        guard fm.isExecutableFile(atPath: appURL.appendingPathComponent("Contents/MacOS/\(exec)").path) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
    }

    private nonisolated func findAppBundle(in dir: URL) -> URL? {
        let id = Bundle.main.bundleIdentifier
        let direct = dir.appendingPathComponent("\(Self.appName).app")
        if Self.isTrustedUpdateBundle(direct, expectedBundleID: id) { return direct }
        guard let subs = try? FileManager.default.subpathsOfDirectory(atPath: dir.path) else { return nil }
        for sub in subs where sub.hasSuffix(".app") {
            let parts = sub.split(separator: "/")
            if parts.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) { continue }
            if parts.dropLast().contains(where: { $0.hasSuffix(".app") }) { continue }
            let c = dir.appendingPathComponent(sub)
            if Self.isTrustedUpdateBundle(c, expectedBundleID: id) { return c }
        }
        return nil
    }

    private nonisolated static func q(_ v: String) -> String { "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    func applyUpdateAndRelaunch() {
        guard let ctx = stagedUpdateContext else { state = .error(message: L("No update is ready to install.")); return }
        state = .installing
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "app.rebord.mac"
        let script = ctx.tempDir.appendingPathComponent("relaunch.sh")
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Rebord", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let fallback = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/\(Self.appName).app").path
        let dialog = (L("The update couldn't replace Rebord where it is.") + "\\n\\n" + L("The new version is in your Downloads folder: drag it to Applications to replace the old one."))
            .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "'", with: "’")
        let content = """
        #!/bin/bash
        exec > \(Self.q(logDir.appendingPathComponent("updater.log").path)) 2>&1
        set -x
        date
        PID=\(pid)
        NEW_APP=\(Self.q(ctx.newAppURL.path))
        TARGET_APP=\(Self.q(ctx.targetAppPath))
        STAGED_APP="${TARGET_APP%.app}.update-$$.app"
        OLD_APP="${TARGET_APP%.app}.old-$$.app"
        TEMP_DIR=\(Self.q(ctx.tempDir.path))
        BUNDLE_ID=\(Self.q(bundleID))
        FALLBACK=\(Self.q(fallback))
        COUNT=0
        while kill -0 "$PID" 2>/dev/null; do
            sleep 0.2; COUNT=$((COUNT + 1))
            if [ $COUNT -ge 50 ]; then kill -9 "$PID" 2>/dev/null || true; break; fi
        done
        /usr/bin/xattr -cr "$NEW_APP" 2>/dev/null || true
        install_failed() {
            rm -rf "$STAGED_APP" "$FALLBACK"
            /usr/bin/ditto "$NEW_APP" "$FALLBACK"
            /usr/bin/osascript -e 'display dialog "\(dialog)" buttons {"OK"} default button 1 with title "Rebord"' 2>/dev/null || true
            /usr/bin/open -R "$FALLBACK"
            if [ -d "$OLD_APP" ] && [ ! -d "$TARGET_APP" ]; then mv "$OLD_APP" "$TARGET_APP"; fi
            rm -rf "$TEMP_DIR"
            exit 1
        }
        rm -rf "$STAGED_APP"
        /usr/bin/ditto "$NEW_APP" "$STAGED_APP" || install_failed
        /usr/bin/codesign --verify --deep --strict "$STAGED_APP" || install_failed
        if [ -d "$TARGET_APP" ]; then mv "$TARGET_APP" "$OLD_APP" || install_failed; fi
        mv "$STAGED_APP" "$TARGET_APP" || install_failed
        rm -rf "$OLD_APP"
        /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -f -R -trusted "$TARGET_APP" 2>/dev/null || true
        sleep 0.5
        /usr/bin/open -n "$TARGET_APP" || /usr/bin/open "$TARGET_APP"
        rm -rf "$TEMP_DIR"
        echo "Update done"
        """
        do {
            try content.write(to: script, atomically: true, encoding: .utf8)
            _ = try run("/bin/chmod", ["+x", script.path])
            onBeforeTerminateForUpdate?()
            // Double-fork through /bin/sh so the installer outlives Rebord (as in DualStream).
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "/usr/bin/nohup /bin/bash \"$0\" >/dev/null 2>&1 &", script.path]
            try p.run(); p.waitUntilExit()
            NSApp.terminate(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        } catch {
            state = .error(message: L("Couldn't restart: %@", error.localizedDescription))
        }
    }

    /// What Settings shows (it's HTML, so the state goes over as a dictionary).
    var info: [String: Any] {
        var d: [String: Any] = ["installed": installedVersionLabel, "build": currentAppBuild, "auto": autoCheckEnabled]
        if let l = lastChecked { d["lastChecked"] = l.timeIntervalSince1970 * 1000 }
        switch state {
        case .idle: d["state"] = "idle"
        case .checking: d["state"] = "checking"
        case .upToDate(let v): d["state"] = "upToDate"; d["version"] = v
        case .updateAvailable(let v, let n, _): d["state"] = "available"; d["version"] = v; d["notes"] = n
        case .downloading(let p): d["state"] = "downloading"; d["progress"] = p
        case .verifying: d["state"] = "verifying"
        case .readyToRestart(let v): d["state"] = "ready"; d["version"] = v
        case .installing: d["state"] = "installing"
        case .error(let m): d["state"] = "error"; d["message"] = m
        }
        if d["notes"] == nil, !latestNotes.isEmpty { d["notes"] = latestNotes }
        return d
    }
}

private final class UpdateNotificationProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let onOpen: @Sendable () -> Void
    init(onOpen: @escaping @Sendable () -> Void) { self.onOpen = onOpen }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) { onOpen(); done() }
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }
}

// MARK: - Release notes (DualStream's parser, plus one section per language)

struct ReleaseNotes: Equatable {
    enum Kind: Equatable { case heading, bullet, paragraph }
    struct Block: Equatable, Identifiable { var id: Int; var kind: Kind; var lead: String?; var text: String }
    var blocks: [Block]

    /// Notes may carry "## English" and "## Français" sections: only the app language's one is kept.
    /// As in DualStream: with an installed build, only the "### Build N" sections newer than it are kept
    /// (all of them when none is newer, so the notes are never empty).
    static func parse(_ markdown: String, language: String, newerThanBuild installed: Int?) -> ReleaseNotes {
        let all = parse(markdown, language: language)
        guard let installed else { return all }
        var keep = true, anyBuild = false, kept: [Block] = []
        for b in all.blocks {
            if b.kind == .heading, let n = buildNumber(inHeading: b.text) { anyBuild = true; keep = n > installed }
            if keep { kept.append(Block(id: kept.count, kind: b.kind, lead: b.lead, text: b.text)) }
        }
        return anyBuild && !kept.isEmpty ? ReleaseNotes(blocks: kept) : all
    }

    static func buildNumber(inHeading title: String) -> Int? {
        guard let r = title.range(of: #"(?i)\bbuild\s+(\d+)"#, options: .regularExpression) else { return nil }
        return Int(title[r].filter(\.isNumber))
    }

    static func parse(_ markdown: String, language: String) -> ReleaseNotes {
        let lines = markdown.components(separatedBy: .newlines)
        let langHeads = ["english": "en", "français": "fr", "francais": "fr"]
        var section: String? = nil, hasSections = false
        var picked: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#"), let code = langHeads[clean(String(line.drop { $0 == "#" })).lowercased()] {
                section = code; hasSections = true; continue
            }
            if !hasSections || section == language { picked.append(line) }
        }
        if hasSections && picked.allSatisfy(\.isEmpty) { return parse(markdown.replacingOccurrences(of: "## Français", with: "").replacingOccurrences(of: "## English", with: ""), language: "") }
        var blocks: [Block] = []
        for line in picked where !line.isEmpty && line != "---" {
            if line.hasPrefix("#") {
                blocks.append(Block(id: blocks.count, kind: .heading, lead: nil, text: clean(String(line.drop { $0 == "#" }))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                let (lead, rest) = splitLead(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                blocks.append(Block(id: blocks.count, kind: .bullet, lead: lead, text: rest))
            } else {
                blocks.append(Block(id: blocks.count, kind: .paragraph, lead: nil, text: clean(line)))
            }
        }
        return ReleaseNotes(blocks: blocks)
    }

    static func splitLead(_ body: String) -> (String?, String) {
        guard body.hasPrefix("**"), let end = body.range(of: "**", range: body.index(body.startIndex, offsetBy: 2)..<body.endIndex) else { return (nil, clean(body)) }
        let lead = String(body[body.index(body.startIndex, offsetBy: 2)..<end.lowerBound])
        var rest = String(body[end.upperBound...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix(":") { rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return (clean(lead), clean(rest))
    }

    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        for m in ["**", "__", "`"] { t = t.replacingOccurrences(of: m, with: "") }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
