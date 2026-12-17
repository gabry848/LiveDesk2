import AppKit
import AVFoundation
import IOKit.ps

let wallpaperStore = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")

/// A desktop-level window (above the system wallpaper, below the icons).
/// With the system engine it is a transparent probe that only tells whether
/// the desktop of its screen is covered; the system wallpaper shows through.
final class DesktopWindow: NSWindow {
    let playerView = PlayerLayerView()
    let screenUUID: String
    let isProbe: Bool

    init(screen: NSScreen, probe: Bool) {
        screenUUID = screen.uuid
        isProbe = probe
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        ignoresMouseEvents = true
        isOpaque = !probe
        hasShadow = false
        backgroundColor = probe ? .clear : .black
        isReleasedWhenClosed = false
        contentView = probe ? NSView() : playerView
        setFrame(screen.frame, display: true)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Plays a wallpaper on every screen (one per screen if you choose so) and
/// pauses whenever nobody can see it or the Mac should save energy.
@MainActor
final class DesktopEngine {
    static let shared = DesktopEngine()

    /// What each screen shows: wallpaper + the adjustments it was applied with.
    struct Assignment: Equatable {
        let wallpaper: Wallpaper
        let adjustments: Adjustments
    }

    private var windows: [DesktopWindow] = []
    private var fallback: Assignment?
    private var perScreen: [String: Assignment] = [:]
    private var lock: Assignment?
    private var players: [String: LoopingPlayer] = [:]       // wallpaper id → player
    private var playerSources: [String: URL] = [:]            // wallpaper id → file in use
    private var assignments: [String: Assignment] = [:]      // screen uuid → assignment
    private var observing = false
    private var locked = false
    private var screensAsleep = false
    private var sessionInactive = false
    private var fullscreenScreens: Set<String> = []
    private var resumeWork: DispatchWorkItem?
    private var fullscreenWork: DispatchWorkItem?
    /// Resuming waits for Space swipes / unlock animations to finish, so the
    /// video decoder does not start up in the middle of the animation.
    private let resumeDelay: TimeInterval = 0.8

    var userPaused: Bool {
        get { UserDefaults.standard.bool(forKey: "paused") }
        set { UserDefaults.standard.set(newValue, forKey: "paused"); update(immediate: true) }
    }

    private init() {}

    /// With the system engine the video plays in LiveDesk's wallpaper extension.
    private var systemMode: Bool { SystemWallpaper.isActive }

    /// Sets what every screen shows. `perScreen` maps screen uuid → assignment;
    /// screens missing from it show `fallback`. `lock` is the lock screen
    /// (system engine only; otherwise the lock screen is a native Aerial).
    func show(fallback: Assignment?, perScreen: [String: Assignment] = [:], lock: Assignment? = nil) {
        self.fallback = fallback
        self.perScreen = perScreen
        self.lock = lock
        if windows.isEmpty || windows.count != NSScreen.screens.count || windows.first?.isProbe != systemMode {
            buildWindows()
        }
        var next: [String: Assignment] = [:]
        for w in windows {
            if let a = perScreen[w.screenUUID] ?? fallback { next[w.screenUUID] = a }
        }
        assignments = next
        if systemMode { stopPlayers() } else { rebindPlayers() }
        if !observing { observe() }
        update(immediate: true)
    }

    /// Re-open files (e.g. after the 30 fps setting changed).
    func reloadSources() {
        stopPlayers()
        if !systemMode { rebindPlayers() }
        update()
    }

    /// The engine changed: rebuild the windows for the new mode.
    func engineChanged() {
        stopPlayers()
        buildWindows()
        show(fallback: fallback, perScreen: perScreen, lock: lock)
    }

    private func stopPlayers() {
        for p in players.values { p.stop() }
        players.removeAll()
        playerSources.removeAll()
        for w in windows where !w.isProbe { w.playerView.playerLayer.player = nil }
    }

    var isPlaying: Bool {
        systemMode ? !(lastSystemState?.paused ?? true) : players.values.contains { $0.isPlaying }
    }

    private func sourceURL(for w: Wallpaper) -> URL {
        if Preferences.shared.limit30, let p = w.desktop30, FileManager.default.fileExists(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return w.url
    }

    private func rebindPlayers() {
        let wanted = Dictionary(assignments.values.map { ($0.wallpaper.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Drop players nobody shows any more.
        for id in players.keys where wanted[id] == nil {
            players[id]?.stop()
            players[id] = nil
            playerSources[id] = nil
        }
        for (id, a) in wanted {
            let url = sourceURL(for: a.wallpaper)
            if players[id] == nil || playerSources[id] != url {
                let p = players[id] ?? LoopingPlayer()
                p.onImageChange = { [weak self] in self?.bindWindows() }
                p.load(a.wallpaper, adjustments: a.adjustments, preferProxy: false, source: url, autoplay: false)
                players[id] = p
                playerSources[id] = url
            } else {
                players[id]?.update(a.adjustments)
            }
        }
        bindWindows()
    }

    private func bindWindows() {
        for w in windows where !w.isProbe {
            guard let a = assignments[w.screenUUID], let p = players[a.wallpaper.id] else {
                w.playerView.playerLayer.player = nil
                w.playerView.stillImage = nil
                continue
            }
            if w.playerView.playerLayer.player !== p.player { w.playerView.playerLayer.player = p.player }
            w.playerView.stillImage = p.image
            w.playerView.adjustments = a.adjustments
        }
    }

    private func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        let probe = systemMode
        windows = NSScreen.screens.map { DesktopWindow(screen: $0, probe: probe) }
        for w in windows {
            w.orderFront(nil)
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: w)
        }
    }

    @objc private func occlusionChanged() { update() }

    // MARK: Pausing

    private func globalPauseReason() -> String? {
        let prefs = Preferences.shared
        if userPaused { return "user" }
        // The system engine keeps playing on the lock screen.
        if locked && !systemMode { return "locked" }
        if screensAsleep { return "asleep" }
        if sessionInactive && !systemMode { return "session" }
        if prefs.pauseLowPowerMode && PowerState.lowPowerMode { return "low power mode" }
        if PowerState.onBattery {
            if prefs.pauseOnBattery { return "battery" }
            if prefs.pauseLowBattery, let pct = PowerState.batteryPercent, pct < prefs.lowBatteryThreshold { return "low battery" }
        }
        return nil
    }

    /// Pauses at once; resumes after `resumeDelay` unless `immediate`
    /// (user actions such as Apply or Resume).
    func update(immediate: Bool = false) {
        let prefs = Preferences.shared
        if systemMode {
            publishSystem()
            return
        }
        let globalStop = globalPauseReason() != nil
        var wantsResume = false
        for (id, p) in players {
            let shownOn = windows.filter { assignments[$0.screenUUID]?.wallpaper.id == id }
            let visible = shownOn.contains { w in
                let seen = !prefs.pauseWhenCovered || w.occlusionState.contains(.visible)
                let notFullscreen = !prefs.pauseFullscreen || !fullscreenScreens.contains(w.screenUUID)
                return seen && notFullscreen
            }
            let shouldPlay = !globalStop && visible && !p.isStatic
            if !shouldPlay {
                if p.isPlaying { p.pause() }
            } else if !p.isPlaying {
                if immediate { p.play() } else { wantsResume = true }
            }
        }
        if wantsResume {
            resumeWork?.cancel()
            let work = DispatchWorkItem { MainActor.assumeIsolated { self.update(immediate: true) } }
            resumeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + resumeDelay, execute: work)
        }
    }

    // MARK: System engine

    private var lastSystemState: SystemWallpaperState?

    private func item(_ a: Assignment) -> SystemWallpaperState.Item {
        .init(id: a.wallpaper.id, video: sourceURL(for: a.wallpaper).path, loop: a.wallpaper.loop,
              adjustments: a.adjustments, kind: a.wallpaper.kind)
    }

    /// Tells the wallpaper extension what to show and whether to play.
    /// It resumes after its own short delay, like the window engine.
    private func publishSystem() {
        let prefs = Preferences.shared
        var s = SystemWallpaperState()
        s.desktop = fallback.map(item)
        s.screens = perScreen.mapValues(item)
        s.lock = lock.map(item)
        s.paused = globalPauseReason() != nil
        // The lock screen covers the probe windows but shows the wallpaper,
        // so it keeps playing there. The session flag is set before the
        // lock notification arrives, which avoids a pause while locking.
        let isLocked = locked || Self.sessionIsLocked()
        s.locked = isLocked ? true : nil
        s.hiddenScreens = isLocked ? [] : windows.filter { w in
            (prefs.pauseWhenCovered && !w.occlusionState.contains(.visible))
                || (prefs.pauseFullscreen && fullscreenScreens.contains(w.screenUUID))
        }.map(\.screenUUID).sorted()
        lastSystemState = s
        SystemWallpaper.publish(s)
    }

    private static func sessionIsLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Look for apps in full screen once a Space change has settled; the
    /// window list is read off the main thread.
    private func scheduleFullscreenCheck(after delay: TimeInterval = 0.6) {
        fullscreenWork?.cancel()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        // CGWindow bounds use a top-left origin on the primary screen.
        let screens = NSScreen.screens.map { s -> (String, CGRect) in
            let f = s.frame
            return (s.uuid, CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height))
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let work = DispatchWorkItem {
            DispatchQueue.global(qos: .utility).async {
                let found = Self.fullscreenScreens(screens, excluding: myPID)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard found != self.fullscreenScreens else { return }
                        self.fullscreenScreens = found
                        self.update()
                    }
                }
            }
        }
        fullscreenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Screens whose frontmost window fills them (an app in full screen).
    nonisolated private static func fullscreenScreens(_ screens: [(String, CGRect)], excluding myPID: Int32) -> Set<String> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var found: Set<String> = []
        for (uuid, frame) in screens {
            let covered = list.contains { info in
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      (info[kCGWindowOwnerPID as String] as? Int32) != myPID,
                      let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
                let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                return abs(r.minX - frame.minX) < 1 && abs(r.minY - frame.minY) < 1
                    && abs(r.width - frame.width) < 1 && abs(r.height - frame.height) < 1
            }
            if covered { found.insert(uuid) }
        }
        return found
    }

    private func observe() {
        observing = true
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.locked = true; self.update() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.locked = false; self.update() }
        }
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.screensAsleep = true; self.update() }
        }
        wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.screensAsleep = false; self.update() }
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.sessionInactive = true; self.update() }
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.sessionInactive = false; self.update() }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            wnc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.scheduleFullscreenCheck() }
            }
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.update() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                self.buildWindows()
                LibraryStore.shared.refreshDesktop()
            }
        }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<DesktopEngine>.fromOpaque(ctx).takeUnretainedValue().update() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
        scheduleFullscreenCheck(after: 0)
    }
}

/// The system wallpaper choice in WallpaperAgent's store (what System
/// Settings › Wallpaper shows): a native Aerial for the lock screen, or the
/// LiveDesk extension.
enum NativeWallpaper {
    private static func readStore() -> [String: Any]? {
        guard let data = try? Data(contentsOf: wallpaperStore) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private static func mainChoice() -> [String: Any]? {
        guard let root = readStore(),
              let all = root["AllSpacesAndDisplays"] as? [String: Any],
              let desk = all["Desktop"] as? [String: Any],
              let content = desk["Content"] as? [String: Any] else { return nil }
        return (content["Choices"] as? [[String: Any]])?.first
    }

    static func currentProvider() -> String? { mainChoice()?["Provider"] as? String }

    static func currentAssetID() -> String? {
        guard let choice = mainChoice(), choice["Provider"] as? String == "com.apple.wallpaper.choice.aerials",
              let cfg = choice["Configuration"] as? Data,
              let dict = try? PropertyListSerialization.propertyList(from: cfg, format: nil) as? [String: Any]
        else { return nil }
        return dict["assetID"] as? String
    }

    /// True when a screen or Space has its own choice from another provider.
    static func hasOtherProviders(than provider: String) -> Bool {
        guard let root = readStore() else { return false }
        for key in ["Displays", "Spaces"] {
            for case let section as [String: Any] in (root[key] as? [String: Any])?.values.map({ $0 }) ?? [] {
                if let desk = section["Desktop"] as? [String: Any],
                   let content = desk["Content"] as? [String: Any],
                   let choice = (content["Choices"] as? [[String: Any]])?.first,
                   choice["Provider"] as? String != provider {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    static func set(assetID id: String) -> Bool {
        guard let config = try? PropertyListSerialization.data(fromPropertyList: ["assetID": id], format: .binary, options: 0)
        else { return false }
        return setChoice(provider: "com.apple.wallpaper.choice.aerials", configuration: config)
    }

    /// A picture on the lock screen (macOS's own image wallpaper).
    @discardableResult
    static func set(imageFile url: URL) -> Bool {
        let config: [String: Any] = ["type": "imageFile", "url": ["relative": url.absoluteString]]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: config, format: .binary, options: 0)
        else { return false }
        return setChoice(provider: "com.apple.wallpaper.choice.image", configuration: data)
    }

    /// Puts one choice on every screen and Space, then restarts WallpaperAgent
    /// so it reads the store again.
    @discardableResult
    static func setChoice(provider: String, configuration config: Data) -> Bool {
        do {
            var format = PropertyListSerialization.PropertyListFormat.binary
            let data = try Data(contentsOf: wallpaperStore)
            guard let root = try PropertyListSerialization.propertyList(
                from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary
            else { return false }
            func patch(_ section: Any?) {
                guard let s = section as? NSMutableDictionary,
                      let desk = s["Desktop"] as? NSMutableDictionary,
                      let content = desk["Content"] as? NSMutableDictionary else { return }
                content["Choices"] = NSMutableArray(array: [NSMutableDictionary(dictionary: [
                    "Provider": provider,
                    "Files": NSMutableArray(),
                    "Configuration": config,
                ])])
                desk["LastSet"] = Date()
            }
            patch(root["AllSpacesAndDisplays"])
            patch(root["SystemDefault"])
            for key in ["Displays", "Spaces"] {
                (root[key] as? NSDictionary)?.allValues.forEach(patch)
            }
            let out = try PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0)
            try out.write(to: wallpaperStore, options: .atomic)
            return restartAgent()
        } catch {
            return false
        }
    }

    /// launchd starts WallpaperAgent again at once; it reads the store and
    /// relaunches the wallpaper extensions it needs.
    @discardableResult
    static func restartAgent() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        p.arguments = ["WallpaperAgent"]
        return (try? p.run()) != nil
    }
}
