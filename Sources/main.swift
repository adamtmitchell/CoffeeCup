// CoffeeCup — a menu bar keep-awake utility, inspired by KeepingYouAwake.
//
// Why this exists: KeepingYouAwake delegates to a child `/usr/bin/caffeinate`
// process. If that child dies or its assertion is dropped by powerd, the app
// keeps showing "active" while the Mac is free to sleep. CoffeeCup instead:
//
//   1. Holds IOPMAssertions in-process (display + system idle sleep).
//   2. Runs a watchdog that asks powerd which assertions this PID actually
//      owns, and re-creates anything that has gone missing.
//   3. Periodically declares user activity, which resets the idle timer the
//      same way real input does (defeats screensaver/lock timers too).
//   4. Re-asserts after wake, screen wake, session switches and display changes.
//   5. Opts out of App Nap so the watchdog timer is never throttled.

import AppKit
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications
import CoreWLAN
import CoreLocation

// MARK: - Logging

final class Log {
    static let shared = Log()
    private let url: URL
    private let queue = DispatchQueue(label: "CoffeeCup.log")
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/CoffeeCup", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("CoffeeCup.log")
        // Keep the log small: truncate when over 1 MB.
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > 1_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    var fileURL: URL { url }

    func write(_ message: String) {
        let line = "\(fmt.string(from: Date())) \(message)\n"
        queue.async { [url] in
            guard let data = line.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}

// MARK: - Notifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "showNotifications") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "showNotifications")
            if newValue { requestAuthorization() }
        }
    }

    func setUp() {
        center.delegate = self
        if enabled { requestAuthorization() }
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert]) { granted, error in
            if let error {
                Log.shared.write("Notification authorization error: \(error.localizedDescription)")
            } else if !granted {
                Log.shared.write("Notifications not allowed (System Settings → Notifications → CoffeeCup)")
            }
        }
    }

    func post(_ title: String, _ body: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // A fresh identifier each time: re-using one turns the post into a silent
        // in-place update whenever the earlier copy hasn't been removed yet.
        // Older ones are cleared only after this one is added, so they don't pile up.
        let id = UUID().uuidString
        let center = center
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
            if let error {
                Log.shared.write("Notification error: \(error.localizedDescription)")
                return
            }
            center.getDeliveredNotifications { delivered in
                let old = delivered.map(\.request.identifier).filter { $0 != id }
                if !old.isEmpty { center.removeDeliveredNotifications(withIdentifiers: old) }
            }
        }
    }

    // Show banners even when CoffeeCup counts as the active app (e.g. right after a menu click).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

// MARK: - Power assertions

final class AwakeEngine {
    private(set) var isActive = false
    private(set) var expiresAt: Date?
    private(set) var lastVerified: Date?
    private(set) var repairCount = 0

    var allowDisplaySleep = UserDefaults.standard.bool(forKey: "allowDisplaySleep") {
        didSet {
            UserDefaults.standard.set(allowDisplaySleep, forKey: "allowDisplaySleep")
            if isActive {
                endProcessActivity()
                beginProcessActivity()
                rebuildAssertions(reason: "display preference changed")
            }
        }
    }

    var onChange: (() -> Void)?
    var onExpire: (() -> Void)?

    private var displayAssertion: IOPMAssertionID = 0
    private var systemAssertion: IOPMAssertionID = 0
    private var activityAssertion: IOPMAssertionID = 0
    private var processActivity: NSObjectProtocol?
    private var watchdog: Timer?
    private var expiryTimer: Timer?

    private let displayName = "CoffeeCup: prevent display sleep"
    private let systemName = "CoffeeCup: prevent system sleep"
    private let activityName = "CoffeeCup: user activity"

    private let watchdogInterval: TimeInterval = 20
    private let pid = ProcessInfo.processInfo.processIdentifier

    // MARK: Public

    func activate(for duration: TimeInterval?) {
        expiryTimer?.invalidate()
        expiryTimer = nil
        if let duration {
            expiresAt = Date().addingTimeInterval(duration)
            let t = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
                self?.expire()
            }
            t.tolerance = 1
            RunLoop.main.add(t, forMode: .common)
            expiryTimer = t
        } else {
            expiresAt = nil
        }

        isActive = true
        rebuildAssertions(reason: "activated (\(duration.map { "\(Int($0))s" } ?? "indefinite"))")

        beginProcessActivity()
        startWatchdog()
        onChange?()
    }

    func deactivate() {
        isActive = false
        expiresAt = nil
        expiryTimer?.invalidate()
        expiryTimer = nil
        watchdog?.invalidate()
        watchdog = nil
        releaseAll()
        endProcessActivity()
        Log.shared.write("Deactivated")
        onChange?()
    }

    private func expire() {
        guard isActive else { return }
        Log.shared.write("Timer expired")
        deactivate()
        onExpire?()
    }

    // Opting out of App Nap keeps our timers firing on schedule; these
    // options also create their own idle-sleep assertions as a backup.
    private func beginProcessActivity() {
        guard processActivity == nil else { return }
        var opts: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled]
        if !allowDisplaySleep { opts.insert(.idleDisplaySleepDisabled) }
        processActivity = ProcessInfo.processInfo.beginActivity(
            options: opts, reason: "CoffeeCup is keeping the Mac awake")
    }

    private func endProcessActivity() {
        if let a = processActivity {
            ProcessInfo.processInfo.endActivity(a)
            processActivity = nil
        }
    }

    /// Called on wake / session / display events: drop and re-create everything.
    func reassert(reason: String) {
        guard isActive else { return }
        if let expiresAt, expiresAt <= Date() {
            expire()
            return
        }
        rebuildAssertions(reason: reason)
        // Restart the watchdog: a timer may have been stalled across sleep.
        startWatchdog()
    }

    // MARK: Assertions

    private func rebuildAssertions(reason: String) {
        releaseAll()
        if !allowDisplaySleep {
            displayAssertion = create(kIOPMAssertPreventUserIdleDisplaySleep, displayName)
        }
        systemAssertion = create(kIOPMAssertPreventUserIdleSystemSleep, systemName)
        declareUserActivity()
        lastVerified = Date()
        Log.shared.write("Assertions created: \(reason)")
        onChange?()
    }

    private func create(_ type: String, _ name: String) -> IOPMAssertionID {
        var id: IOPMAssertionID = 0
        let r = IOPMAssertionCreateWithName(type as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            name as CFString, &id)
        if r != kIOReturnSuccess {
            Log.shared.write("ERROR creating \(type): 0x\(String(r, radix: 16))")
            return 0
        }
        return id
    }

    private func declareUserActivity() {
        // Re-using the same ID refreshes the existing declaration.
        let r = IOPMAssertionDeclareUserActivity(activityName as CFString,
                                                 kIOPMUserActiveLocal, &activityAssertion)
        if r != kIOReturnSuccess {
            Log.shared.write("ERROR declaring user activity: 0x\(String(r, radix: 16))")
        }
    }

    private func releaseAll() {
        for id in [displayAssertion, systemAssertion, activityAssertion] where id != 0 {
            IOPMAssertionRelease(id)
        }
        displayAssertion = 0
        systemAssertion = 0
        activityAssertion = 0
    }

    // MARK: Watchdog

    private func startWatchdog() {
        watchdog?.invalidate()
        let t = Timer(timeInterval: watchdogInterval, repeats: true) { [weak self] _ in
            self?.verify()
        }
        t.tolerance = 2
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    /// Asks powerd which assertions this process really owns. If any of ours
    /// are missing (released, timed out, or powerd restarted), rebuild them.
    private func verify() {
        guard isActive else { return }
        if let expiresAt, expiresAt <= Date() {
            expire()
            return
        }

        let owned = ownedAssertionNames()
        var missing: [String] = []
        if !allowDisplaySleep && !owned.contains(displayName) { missing.append("display") }
        if !owned.contains(systemName) { missing.append("system") }

        if missing.isEmpty {
            declareUserActivity()
            lastVerified = Date()
            onChange?()
        } else {
            repairCount += 1
            Log.shared.write("Watchdog: missing \(missing.joined(separator: ", ")) — repairing (#\(repairCount))")
            rebuildAssertions(reason: "watchdog repair")
        }
    }

    private func ownedAssertionNames() -> Set<String> {
        var dictRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dictRef) == kIOReturnSuccess,
              let dict = dictRef?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            // If we can't query, assume the worst and let the caller repair.
            return []
        }
        let mine = dict.first { $0.key.int32Value == pid }?.value ?? []
        return Set(mine.compactMap { $0[kIOPMAssertionNameKey as String] as? String })
    }
}

// MARK: - Wi-Fi

/// Tracks the current Wi-Fi network name and the list of networks that should
/// turn CoffeeCup on. macOS only reveals network names to apps that have
/// Location Services permission, so without it `currentSSID` stays nil.
final class WiFiMonitor: NSObject, CWEventDelegate, CLLocationManagerDelegate {
    private let client = CWWiFiClient.shared()
    private let location = CLLocationManager()
    private var pollTimer: Timer?

    private(set) var currentSSID: String?
    /// Called on the main thread with the previous and new network names.
    var onNetworkChange: ((String?, String?) -> Void)?
    var onAuthorizationChange: (() -> Void)?

    var trustedNetworks: [String] {
        get { UserDefaults.standard.stringArray(forKey: "trustedNetworks") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "trustedNetworks") }
    }

    var isAuthorized: Bool {
        let s = location.authorizationStatus
        return s == .authorizedAlways
    }

    var isDenied: Bool {
        let s = location.authorizationStatus
        return s == .denied || s == .restricted
    }

    func isTrusted(_ ssid: String?) -> Bool {
        guard let ssid else { return false }
        return trustedNetworks.contains(ssid)
    }

    func start() {
        location.delegate = self
        client.delegate = self
        do {
            try client.startMonitoringEvent(with: .ssidDidChange)
            try client.startMonitoringEvent(with: .linkDidChange)
        } catch {
            Log.shared.write("Wi-Fi event monitoring unavailable: \(error.localizedDescription)")
        }
        // Belt and braces: Wi-Fi events aren't always delivered (e.g. across sleep).
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
        Log.shared.write("Location authorization at launch: \(location.authorizationStatus.rawValue)")
        if !trustedNetworks.isEmpty { requestAuthorization() }
        refresh()
    }

    func requestAuthorization() {
        if location.authorizationStatus == .notDetermined {
            location.requestAlwaysAuthorization()
        }
    }

    func refresh() {
        let ssid = isAuthorized ? client.interface()?.ssid() : nil
        guard ssid != currentSSID else { return }
        let old = currentSSID
        currentSSID = ssid
        Log.shared.write("Wi-Fi: \(old ?? "none") → \(ssid ?? "none")")
        onNetworkChange?(old, ssid)
    }

    // CWEventDelegate callbacks arrive on a background queue.
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        DispatchQueue.main.async { self.refresh() }
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        DispatchQueue.main.async { self.refresh() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Log.shared.write("Location authorization: \(manager.authorizationStatus.rawValue)")
        refresh()
        onAuthorizationChange?()
    }
}

// MARK: - Menu bar UI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let engine = AwakeEngine()
    private let wifi = WiFiMonitor()
    private var statusItem: NSStatusItem!
    /// The trusted network that turned CoffeeCup on; nil when it was turned on by hand.
    private var autoNetwork: String?
    private var pendingAutoOff: DispatchWorkItem?
    /// How long to wait after leaving a trusted network before turning off, so a
    /// brief drop (roaming between access points, waking from sleep) doesn't flip it.
    private let autoOffGrace: TimeInterval = 60

    private let durations: [(String, TimeInterval?)] = [
        ("Indefinitely", nil),
        ("15 Minutes", 15 * 60),
        ("30 Minutes", 30 * 60),
        ("1 Hour", 3600),
        ("2 Hours", 2 * 3600),
        ("4 Hours", 4 * 3600),
        ("8 Hours", 8 * 3600),
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        engine.onChange = { [weak self] in self?.refreshIcon() }
        engine.onExpire = { [weak self] in
            self?.clearAutoState()
            Notifier.shared.post("CoffeeCup timer ended", "Your Mac can sleep normally again.")
        }
        Notifier.shared.setUp()
        observeSystemEvents()

        Log.shared.write("Launched, pid \(ProcessInfo.processInfo.processIdentifier), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        if UserDefaults.standard.object(forKey: "activateOnLaunch") as? Bool ?? true {
            engine.activate(for: nil)
        }

        // After a self-update, come back in the state the user left it in.
        if UserDefaults.standard.bool(forKey: "resumeActiveAfterUpdate") {
            UserDefaults.standard.removeObject(forKey: "resumeActiveAfterUpdate")
            if !engine.isActive { engine.activate(for: nil) }
        }

        wifi.onNetworkChange = { [weak self] old, new in self?.networkChanged(from: old, to: new) }
        wifi.onAuthorizationChange = { [weak self] in self?.refreshIcon() }
        wifi.start()

        Updater.shared.onChange = { [weak self] in self?.refreshIcon() }
        Updater.shared.onWillRelaunch = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(self.engine.isActive && self.engine.expiresAt == nil,
                                      forKey: "resumeActiveAfterUpdate")
        }
        Updater.shared.start()
        refreshIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.deactivate()
    }

    // MARK: Events

    private func observeSystemEvents() {
        let ws = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, String)] = [
            (NSWorkspace.didWakeNotification, "system wake"),
            (NSWorkspace.screensDidWakeNotification, "screens wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session active"),
        ]
        for (name, label) in events {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Log.shared.write("Event: \(label)")
                // Small delay: powerd is still settling immediately after wake.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    self?.engine.reassert(reason: label)
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.engine.reassert(reason: "display configuration changed")
        }
    }

    // MARK: Status item

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRight = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if isRight {
            showMenu()
        } else {
            toggle()
        }
    }

    // MARK: Wi-Fi auto-activation

    private func networkChanged(from old: String?, to new: String?) {
        if let new, wifi.isTrusted(new) {
            pendingAutoOff?.cancel()
            pendingAutoOff = nil
            if autoNetwork != nil {
                autoNetwork = new // moved between trusted networks: stay on
                refreshIcon()
                return
            }
            // Already on by hand (or from launch): leave it alone.
            guard !engine.isActive else { return }
            engine.activate(for: nil)
            autoNetwork = new
            refreshIcon()
            Notifier.shared.post("CoffeeCup is on", "Connected to “\(new)”. Your Mac will stay awake while you're on this network.")
        } else if let network = autoNetwork, pendingAutoOff == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingAutoOff = nil
                guard self.autoNetwork != nil, !self.wifi.isTrusted(self.wifi.currentSSID) else { return }
                Log.shared.write("Left trusted network \(network); turning off")
                self.autoNetwork = nil
                self.engine.deactivate()
                Notifier.shared.post("CoffeeCup is off", "Left “\(network)”. Your Mac can sleep normally again.")
            }
            pendingAutoOff = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoOffGrace, execute: work)
        }
    }

    /// Any manual on/off or timer takes over from Wi-Fi-based activation.
    private func clearAutoState() {
        autoNetwork = nil
        pendingAutoOff?.cancel()
        pendingAutoOff = nil
    }

    // Launch-time activation and quitting stay silent; only user actions notify.
    private func activate(for duration: TimeInterval?, label: String) {
        clearAutoState()
        engine.activate(for: duration)
        if let duration {
            let f = DateFormatter()
            f.timeStyle = .short
            let until = f.string(from: Date().addingTimeInterval(duration))
            Notifier.shared.post("CoffeeCup is on", "Your Mac will stay awake for \(label.lowercased()) (until \(until)).")
        } else {
            Notifier.shared.post("CoffeeCup is on", "Your Mac will stay awake until you turn it off.")
        }
    }

    private func deactivate() {
        clearAutoState()
        engine.deactivate()
        Notifier.shared.post("CoffeeCup is off", "Your Mac can sleep normally again.")
    }

    private func showMenu() {
        let menu = buildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let name = engine.isActive ? "cup.and.saucer.fill" : "cup.and.saucer"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: engine.isActive ? "Awake" : "Idle")
        img?.isTemplate = true
        button.image = img
        button.toolTip = statusLine()
    }

    private func statusLine() -> String {
        guard engine.isActive else { return "CoffeeCup: inactive" }
        var s = "Keeping awake"
        if let e = engine.expiresAt {
            let mins = max(0, Int(e.timeIntervalSinceNow / 60))
            s += mins >= 60 ? " — \(mins / 60)h \(mins % 60)m left" : " — \(mins)m left"
        } else if let autoNetwork {
            s += " — on “\(autoNetwork)”"
        } else {
            s += " — indefinitely"
        }
        return s
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let status = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        if engine.isActive, let v = engine.lastVerified {
            let f = DateFormatter()
            f.timeStyle = .medium
            var detail = "Verified with powerd at \(f.string(from: v))"
            if engine.repairCount > 0 { detail += " · \(engine.repairCount) repair(s)" }
            let item = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        if let update = Updater.shared.available, Updater.shared.state == .idle {
            let install = NSMenuItem(title: "Install Update (\(update.version))…",
                                     action: #selector(installUpdate), keyEquivalent: "")
            install.target = self
            menu.addItem(install)
        }

        menu.addItem(.separator())

        let toggle = NSMenuItem(title: engine.isActive ? "Deactivate" : "Activate",
                                action: #selector(toggle), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)

        let durationItem = NSMenuItem(title: "Activate for Duration", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (i, (title, _)) in durations.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(activateDuration(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            sub.addItem(item)
        }
        durationItem.submenu = sub
        menu.addItem(durationItem)
        menu.addItem(wifiMenuItem())

        menu.addItem(.separator())

        let displaySleep = NSMenuItem(title: "Allow Display Sleep",
                                      action: #selector(toggleDisplaySleep), keyEquivalent: "")
        displaySleep.target = self
        displaySleep.state = engine.allowDisplaySleep ? .on : .off
        menu.addItem(displaySleep)

        let notify = NSMenuItem(title: "Show Notifications",
                                action: #selector(toggleNotifications), keyEquivalent: "")
        notify.target = self
        notify.state = Notifier.shared.enabled ? .on : .off
        menu.addItem(notify)

        let onLaunch = NSMenuItem(title: "Activate on Launch",
                                  action: #selector(toggleActivateOnLaunch), keyEquivalent: "")
        onLaunch.target = self
        onLaunch.state = (UserDefaults.standard.object(forKey: "activateOnLaunch") as? Bool ?? true) ? .on : .off
        menu.addItem(onLaunch)

        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())

        let about = NSMenuItem(title: "About CoffeeCup", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let updater = Updater.shared
        let checkTitle: String
        switch updater.state {
        case .idle: checkTitle = "Check for Updates… (version \(updater.currentVersion))"
        case .checking: checkTitle = "Checking for Updates…"
        case .installing: checkTitle = "Installing Update…"
        }
        let check = NSMenuItem(title: checkTitle, action: updater.state == .idle ? #selector(checkForUpdates) : nil,
                               keyEquivalent: "")
        check.target = self
        menu.addItem(check)

        let updatesItem = NSMenuItem(title: "Update Settings", action: nil, keyEquivalent: "")
        let updatesMenu = NSMenu()
        let autoCheck = NSMenuItem(title: "Check Automatically", action: #selector(toggleAutoCheck), keyEquivalent: "")
        autoCheck.target = self
        autoCheck.state = updater.autoCheck ? .on : .off
        updatesMenu.addItem(autoCheck)
        let autoInstall = NSMenuItem(title: "Install Automatically", action: #selector(toggleAutoInstall), keyEquivalent: "")
        autoInstall.target = self
        autoInstall.state = updater.autoInstall ? .on : .off
        updatesMenu.addItem(autoInstall)
        updatesItem.submenu = updatesMenu
        menu.addItem(updatesItem)

        let logItem = NSMenuItem(title: "Show Log", action: #selector(showLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        let quit = NSMenuItem(title: "Quit CoffeeCup", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    private func wifiMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Auto-Activate on Wi-Fi", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        if !wifi.isAuthorized {
            let allow = NSMenuItem(title: wifi.isDenied ? "Allow Location Access in System Settings…" : "Allow Location Access…",
                                   action: #selector(allowLocation), keyEquivalent: "")
            allow.target = self
            sub.addItem(allow)
            let note = NSMenuItem(title: "macOS only shares Wi-Fi names with apps allowed Location access",
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            sub.addItem(note)
            sub.addItem(.separator())
        }

        if let ssid = wifi.currentSSID, !wifi.isTrusted(ssid) {
            let add = NSMenuItem(title: "Add “\(ssid)”", action: #selector(addCurrentNetwork), keyEquivalent: "")
            add.target = self
            sub.addItem(add)
        }
        let byName = NSMenuItem(title: "Add Network by Name…", action: #selector(addNetworkByName), keyEquivalent: "")
        byName.target = self
        sub.addItem(byName)

        let networks = wifi.trustedNetworks
        if !networks.isEmpty {
            sub.addItem(.separator())
            let header = NSMenuItem(title: "Turns on at (click to remove):", action: nil, keyEquivalent: "")
            header.isEnabled = false
            sub.addItem(header)
            for (i, name) in networks.enumerated() {
                let n = NSMenuItem(title: name, action: #selector(removeNetwork(_:)), keyEquivalent: "")
                n.target = self
                n.tag = i
                n.state = name == wifi.currentSSID ? .on : .off // tick = connected now
                sub.addItem(n)
            }
        }

        item.submenu = sub
        return item
    }

    @objc private func allowLocation() {
        if wifi.isDenied {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                NSWorkspace.shared.open(url)
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            wifi.requestAuthorization()
        }
    }

    @objc private func addCurrentNetwork() {
        guard let ssid = wifi.currentSSID else { return }
        addTrustedNetwork(ssid)
    }

    @objc private func addNetworkByName() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Add Wi-Fi Network"
        alert.informativeText = "CoffeeCup will turn on whenever you join this network. Names are case-sensitive."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Network name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        addTrustedNetwork(name)
    }

    private func addTrustedNetwork(_ name: String) {
        if !wifi.trustedNetworks.contains(name) {
            wifi.trustedNetworks.append(name)
            Log.shared.write("Added trusted network \(name)")
        }
        wifi.requestAuthorization()
        // If we're on it right now, act as though we just joined.
        if name == wifi.currentSSID { networkChanged(from: nil, to: name) }
    }

    @objc private func removeNetwork(_ sender: NSMenuItem) {
        var networks = wifi.trustedNetworks
        guard networks.indices.contains(sender.tag) else { return }
        let name = networks.remove(at: sender.tag)
        wifi.trustedNetworks = networks
        Log.shared.write("Removed trusted network \(name)")
        // If this network turned CoffeeCup on, it stays on until turned off by hand.
        if autoNetwork == name { clearAutoState(); refreshIcon() }
    }

    @objc private func toggle() {
        engine.isActive ? deactivate() : activate(for: nil, label: "Indefinitely")
    }

    @objc private func activateDuration(_ sender: NSMenuItem) {
        let (label, duration) = durations[sender.tag]
        activate(for: duration, label: label)
    }

    @objc private func toggleNotifications() {
        Notifier.shared.enabled.toggle()
    }

    @objc private func toggleDisplaySleep() {
        engine.allowDisplaySleep.toggle()
    }

    @objc private func toggleActivateOnLaunch() {
        let current = UserDefaults.standard.object(forKey: "activateOnLaunch") as? Bool ?? true
        UserDefaults.standard.set(!current, forKey: "activateOnLaunch")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            Log.shared.write("Login item error: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Couldn't change login item"
            alert.informativeText = "\(error.localizedDescription)\n\nMake sure CoffeeCup.app is in /Applications."
            alert.runModal()
        }
    }

    @objc private func showAbout() {
        // Menu bar apps are never frontmost, so bring the panel forward explicitly.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string: "Keeps your Mac awake, and checks every 20 seconds that it still is.\ngithub.com/adamtmitchell/CoffeeCup")
        ])
    }

    @objc private func checkForUpdates() {
        Updater.shared.check(userInitiated: true)
    }

    @objc private func installUpdate() {
        Updater.shared.installAvailable()
    }

    @objc private func toggleAutoCheck() {
        Updater.shared.autoCheck.toggle()
    }

    @objc private func toggleAutoInstall() {
        Updater.shared.autoInstall.toggle()
    }

    @objc private func showLog() {
        NSWorkspace.shared.open(Log.shared.fileURL)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
