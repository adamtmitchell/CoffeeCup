// In-app updater for apps published as GitHub releases, modelled on Halo Battery's:
// ask the GitHub API for the latest release, compare versions, download the zip,
// verify it against the SHA-256 digest GitHub publishes for the asset, check the
// unpacked app, then swap it in after quitting and relaunch.
//
// Configured from Info.plist so the file can be shared between apps:
//   UpdateRepository  "owner/name" of a public GitHub repository
//   UpdateAssetName   the release asset holding the zipped .app
// For testing, the defaults key "updateFeedURL" overrides the API URL
// (plain http is only accepted for localhost).

import AppKit
import CryptoKit

struct UpdateInfo {
    let version: String
    let notes: String
    let downloadURL: URL
    let sha256: String
    let pageURL: URL
}

enum UpdateError: LocalizedError {
    case network(String)
    case noAsset(String)
    case noDigest
    case digestMismatch
    case invalidApp(String)
    case notWritable(String)

    var errorDescription: String? {
        switch self {
        case .network(let m): return "Couldn't reach GitHub: \(m)"
        case .noAsset(let name): return "The latest release has no \(name) to download."
        case .noDigest: return "GitHub didn't provide a checksum for the download, so it can't be verified."
        case .digestMismatch: return "The download didn't match its checksum, so it wasn't installed."
        case .invalidApp(let m): return "The downloaded app failed checks: \(m)"
        case .notWritable(let path): return "CoffeeCup can't replace itself in \(path). Install the update manually."
        }
    }
}

final class Updater: @unchecked Sendable { // state is only touched on the main thread
    static let shared = Updater()

    enum State: Equatable { case idle, checking, installing }
    private(set) var state = State.idle
    private(set) var available: UpdateInfo?
    /// Called on the main thread whenever state or available changes.
    var onChange: (() -> Void)?
    /// Called on the main thread just before quitting to install.
    var onWillRelaunch: (() -> Void)?

    private let defaults = UserDefaults.standard
    private let info = Bundle.main.infoDictionary ?? [:]
    private var timer: Timer?
    private let checkInterval: TimeInterval = 24 * 3600
    private let maxDownloadBytes = 100 * 1024 * 1024

    var appName: String { info["CFBundleName"] as? String ?? "App" }
    var currentVersion: String { info["CFBundleShortVersionString"] as? String ?? "0" }
    private var repository: String { info["UpdateRepository"] as? String ?? "" }
    private var assetName: String { info["UpdateAssetName"] as? String ?? "\(appName).zip" }
    var releasesPage: URL { URL(string: "https://github.com/\(repository)/releases/latest")! }

    var autoCheck: Bool {
        get { defaults.object(forKey: "autoCheckUpdates") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoCheckUpdates"); if newValue { checkIfDue() } }
    }

    var autoInstall: Bool {
        get { defaults.bool(forKey: "autoInstallUpdates") }
        set { defaults.set(newValue, forKey: "autoInstallUpdates"); if newValue { checkIfDue(force: true) } }
    }

    private var feedURL: URL? {
        if let override = defaults.string(forKey: "updateFeedURL"), let url = URL(string: override) {
            return url
        }
        return URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
    }

    // MARK: Scheduling

    func start() {
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.checkIfDue() }
        t.tolerance = 300
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // Give launch a moment to settle before going to the network.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkIfDue() }
    }

    private func checkIfDue(force: Bool = false) {
        guard autoCheck, state == .idle else { return }
        let last = defaults.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard force || Date().timeIntervalSince(last) >= checkInterval
                || defaults.string(forKey: "updateFeedURL") != nil else { return }
        check(userInitiated: false)
    }

    // MARK: Checking

    func check(userInitiated: Bool) {
        guard state == .idle else { return }
        setState(.checking)
        Task {
            let result: Result<UpdateInfo?, Error>
            do { result = .success(try await fetchLatest()) } catch { result = .failure(error) }
            DispatchQueue.main.async { self.finishCheck(result, userInitiated: userInitiated) }
        }
    }

    private func finishCheck(_ result: Result<UpdateInfo?, Error>, userInitiated: Bool) {
        setState(.idle)
        switch result {
        case .failure(let error):
            Log.shared.write("Update check failed: \(error.localizedDescription)")
            if userInitiated { showError(error) }
        case .success(nil):
            defaults.set(Date(), forKey: "lastUpdateCheck")
            available = nil
            onChange?()
            Log.shared.write("Update check: \(currentVersion) is the latest")
            if userInitiated {
                alert("You're up to date", "\(appName) \(currentVersion) is the latest version.")
            }
        case .success(let update?):
            defaults.set(Date(), forKey: "lastUpdateCheck")
            available = update
            onChange?()
            Log.shared.write("Update available: \(update.version)")
            if userInitiated {
                offerInstall(update)
            } else if autoInstall {
                install(update, userInitiated: false)
            } else if defaults.string(forKey: "notifiedUpdateVersion") != update.version {
                defaults.set(update.version, forKey: "notifiedUpdateVersion")
                Notifier.shared.post("\(appName) \(update.version) is available",
                                     "Right-click the cup and choose Install Update.")
            }
        }
    }

    private func fetchLatest() async throws -> UpdateInfo? {
        guard let url = feedURL else { throw UpdateError.network("no repository configured") }
        try requireSecure(url)
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("\(appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await URLSession.shared.data(for: req) }
        catch { throw UpdateError.network(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            throw UpdateError.network("unexpected response")
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard Self.isNewer(version, than: currentVersion) else { return nil }

        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == assetName }),
              let link = asset["browser_download_url"] as? String, let download = URL(string: link) else {
            throw UpdateError.noAsset(assetName)
        }
        guard let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else {
            throw UpdateError.noDigest
        }
        let page = (json["html_url"] as? String).flatMap(URL.init(string:)) ?? releasesPage
        return UpdateInfo(version: version, notes: json["body"] as? String ?? "",
                          downloadURL: download, sha256: String(digest.dropFirst(7)).lowercased(),
                          pageURL: page)
    }

    /// Numeric, component-wise comparison: 1.10 > 1.9, 1.2 == 1.2.0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    private func requireSecure(_ url: URL) throws {
        let local = url.host == "127.0.0.1" || url.host == "localhost"
        guard url.scheme == "https" || (local && url.scheme == "http") else {
            throw UpdateError.network("refusing insecure URL \(url)")
        }
    }

    // MARK: Installing

    func installAvailable() {
        if let update = available { install(update, userInitiated: true) } else { check(userInitiated: true) }
    }

    private func install(_ update: UpdateInfo, userInitiated: Bool) {
        guard state == .idle else { return }
        setState(.installing)
        Log.shared.write("Installing update \(update.version)")
        Task {
            do {
                let newApp = try await downloadAndVerify(update)
                DispatchQueue.main.async { self.relaunch(into: newApp) }
            } catch {
                DispatchQueue.main.async {
                    self.setState(.idle)
                    Log.shared.write("Update install failed: \(error.localizedDescription)")
                    if userInitiated {
                        self.showError(error)
                    } else {
                        Notifier.shared.post("\(self.appName) couldn't update itself",
                                             "Right-click the cup and choose Install Update to try again.")
                    }
                }
            }
        }
    }

    private func downloadAndVerify(_ update: UpdateInfo) async throws -> URL {
        try requireSecure(update.downloadURL)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("\(appName)-update-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let tmp: URL, response: URLResponse
        do { (tmp, response) = try await URLSession.shared.download(from: update.downloadURL) }
        catch { throw UpdateError.network(error.localizedDescription) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.network("download returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let zip = work.appendingPathComponent(assetName)
        try fm.moveItem(at: tmp, to: zip)

        let size = (try fm.attributesOfItem(atPath: zip.path)[.size] as? Int) ?? 0
        guard size > 0, size <= maxDownloadBytes else { throw UpdateError.invalidApp("unexpected size \(size)") }

        let hash = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        guard hash == update.sha256 else { throw UpdateError.digestMismatch }

        let unpacked = work.appendingPathComponent("unpacked")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        let app = unpacked.appendingPathComponent(Bundle.main.bundleURL.lastPathComponent)
        guard let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else {
            throw UpdateError.invalidApp("no \(Bundle.main.bundleURL.lastPathComponent) in the zip")
        }
        guard plist["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else {
            throw UpdateError.invalidApp("bundle identifier doesn't match")
        }
        guard plist["CFBundleShortVersionString"] as? String == update.version else {
            throw UpdateError.invalidApp("version inside the zip doesn't match the release")
        }
        do { try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) }
        catch { throw UpdateError.invalidApp("code signature is invalid") }
        try requireSameSigner(app)
        Log.shared.write("Update \(update.version) downloaded and verified")
        return app
    }

    /// When this copy is signed with a certificate, the update must satisfy our own
    /// designated requirement, i.e. be signed with the same certificate. Ad-hoc
    /// builds have nothing stable to compare, so for them this check is skipped.
    private func requireSameSigner(_ app: URL) throws {
        var me: SecCode?, myStatic: SecStaticCode?, req: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &myStatic) == errSecSuccess, let myStatic,
              SecCodeCopyDesignatedRequirement(myStatic, [], &req) == errSecSuccess, let req,
              SecRequirementCopyString(req, [], &text) == errSecSuccess,
              let text = text as String?, text.contains("certificate") else {
            Log.shared.write("Running copy is ad hoc signed; skipping same-signer check")
            return
        }
        var candidate: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &candidate) == errSecSuccess, let candidate else {
            throw UpdateError.invalidApp("couldn't read the new app's signature")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(candidate, flags, req) == errSecSuccess else {
            throw UpdateError.invalidApp("it isn't signed with the same certificate as this copy")
        }
    }

    /// Hands over to a small script that waits for us to quit, swaps the bundles
    /// (restoring the old one if that fails), and relaunches.
    private func relaunch(into newApp: URL) {
        let current = Bundle.main.bundleURL
        let parent = current.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent) else {
            setState(.idle)
            showError(UpdateError.notWritable(parent))
            return
        }
        let backup = current.deletingLastPathComponent()
            .appendingPathComponent(".\(current.lastPathComponent).previous-\(UUID().uuidString)")
        // Launching straight after the old process exits can fail with -600 while
        // macOS is still tearing it down, so pause and retry the relaunch.
        let script = """
        relaunch() { sleep 1; for i in 1 2 3 4 5 6 7 8 9 10; do open "$2" && return; sleep 1; done; }
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        mv "$2" "$4" || { relaunch "$@"; exit 1; }
        if mv "$3" "$2"; then rm -rf "$4"; else mv "$4" "$2"; fi
        xattr -dr com.apple.quarantine "$2" 2>/dev/null
        relaunch "$@"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "updater",
                       String(ProcessInfo.processInfo.processIdentifier),
                       current.path, newApp.path, backup.path]
        do {
            try p.run()
        } catch {
            setState(.idle)
            showError(error)
            return
        }
        Log.shared.write("Quitting to finish update")
        onWillRelaunch?()
        NSApp.terminate(nil)
    }

    // MARK: Helpers

    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError.invalidApp("\((tool as NSString).lastPathComponent) failed")
        }
    }

    private func setState(_ s: State) {
        state = s
        onChange?()
    }

    private func offerInstall(_ update: UpdateInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "\(appName) \(update.version) is available"
        var text = "You have version \(currentVersion)."
        let notes = update.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { text += "\n\n" + (notes.count > 600 ? String(notes.prefix(600)) + "…" : notes) }
        a.informativeText = text
        a.addButton(withTitle: "Install and Relaunch")
        a.addButton(withTitle: "Later")
        a.addButton(withTitle: "Release Notes")
        switch a.runModal() {
        case .alertFirstButtonReturn: install(update, userInitiated: true)
        case .alertThirdButtonReturn: NSWorkspace.shared.open(update.pageURL)
        default: break
        }
    }

    private func showError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Update problem"
        a.informativeText = error.localizedDescription
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Open Releases Page")
        if a.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(releasesPage) }
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
