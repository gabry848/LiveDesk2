// LiveDesk — plays a video wallpaper on the desktop (behind the icons) and,
// optionally, sets the same clip as the native macOS Aerial wallpaper so the
// lock screen shows it too. Menu bar only (LSUIElement).
//
// Library: ~/Pictures/Wallspace-Aerials/library.json (written by install_aerials.py)
import AppKit
import AVFoundation
import IOKit.ps

let home = FileManager.default.homeDirectoryForCurrentUser
let baseDir = home.appendingPathComponent("Pictures/Wallspace-Aerials")
let libraryURL = baseDir.appendingPathComponent("library.json")
let installScript = baseDir.appendingPathComponent("install_aerials.py")
let wallpaperStore = home.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
let launchAgentURL = home.appendingPathComponent("Library/LaunchAgents/local.livedesk.plist")
let logURL = home.appendingPathComponent("Library/Logs/LiveDesk.log")

func log(_ msg: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

struct Wallpaper: Codable {
    let id: String
    let key: String
    let title: String
    let video: String
    let loop: Double?
    let thumbnail: String
}

final class DesktopWindow: NSWindow {
    init(screen: NSScreen, player: AVPlayer) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        ignoresMouseEvents = true
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        contentView = view
        setFrame(screen.frame, display: true)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class App: NSObject, NSApplicationDelegate {
    let defaults = UserDefaults.standard
    let player = AVQueuePlayer()
    var looper: AVPlayerLooper?
    var windows: [DesktopWindow] = []
    var statusItem: NSStatusItem!
    var library: [Wallpaper] = []
    var current: Wallpaper?
    var importing = false

    // Pause reasons
    var userPaused: Bool { get { defaults.bool(forKey: "paused") } set { defaults.set(newValue, forKey: "paused") } }
    var pauseWhenCovered: Bool { get { defaults.object(forKey: "pauseWhenCovered") as? Bool ?? true } set { defaults.set(newValue, forKey: "pauseWhenCovered") } }
    var pauseOnBattery: Bool { get { defaults.bool(forKey: "pauseOnBattery") } set { defaults.set(newValue, forKey: "pauseOnBattery") } }
    var applyToLockScreen: Bool { get { defaults.object(forKey: "applyToLockScreen") as? Bool ?? true } set { defaults.set(newValue, forKey: "applyToLockScreen") } }
    var locked = false
    var screensAsleep = false
    var sessionInactive = false

    func applicationDidFinishLaunching(_ note: Notification) {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false  // never keep the screen awake
        player.automaticallyWaitsToMinimizeStalling = false

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "play.rectangle.on.rectangle", accessibilityDescription: "LiveDesk")

        loadLibrary()
        buildWindows()
        let startID = defaults.string(forKey: "selected") ?? currentNativeAssetID()
        if let w = library.first(where: { $0.id == startID }) ?? library.first { play(w) }
        buildMenu()
        observe()
        updatePlayback()
        log("started, \(library.count) wallpapers")
    }

    // MARK: Library

    func loadLibrary() {
        guard let data = try? Data(contentsOf: libraryURL),
              let items = try? JSONDecoder().decode([Wallpaper].self, from: data) else {
            library = []
            log("library not found at \(libraryURL.path)")
            return
        }
        library = items.filter { FileManager.default.fileExists(atPath: $0.video) }
    }

    func currentNativeAssetID() -> String? {
        guard let data = try? Data(contentsOf: wallpaperStore),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let all = root["AllSpacesAndDisplays"] as? [String: Any],
              let desk = all["Desktop"] as? [String: Any],
              let content = desk["Content"] as? [String: Any],
              let choice = (content["Choices"] as? [[String: Any]])?.first,
              let cfg = choice["Configuration"] as? Data,
              let dict = try? PropertyListSerialization.propertyList(from: cfg, format: nil) as? [String: Any]
        else { return nil }
        return dict["assetID"] as? String
    }

    // MARK: Playback

    func play(_ w: Wallpaper) {
        current = w
        defaults.set(w.id, forKey: "selected")
        looper?.disableLooping()
        player.removeAllItems()
        let item = AVPlayerItem(url: URL(fileURLWithPath: w.video))
        if let loop = w.loop {
            looper = AVPlayerLooper(player: player, templateItem: item,
                                    timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: loop, preferredTimescale: 600)))
        } else {
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        log("selected \(w.title)")
        updatePlayback()
    }

    func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    func desktopVisible() -> Bool {
        windows.contains { $0.occlusionState.contains(.visible) }
    }

    func updatePlayback() {
        var reasons: [String] = []
        if userPaused { reasons.append("user") }
        if locked { reasons.append("locked") }
        if screensAsleep { reasons.append("screens asleep") }
        if sessionInactive { reasons.append("session inactive") }
        if pauseWhenCovered && !desktopVisible() { reasons.append("covered") }
        if pauseOnBattery && onBattery() { reasons.append("battery") }
        let shouldPlay = reasons.isEmpty && current != nil
        if shouldPlay, player.rate == 0 {
            player.play(); log("play")
        } else if !shouldPlay, player.rate != 0 {
            player.pause(); log("pause (\(reasons.joined(separator: ", ")))")
        }
    }

    // MARK: Windows

    func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = NSScreen.screens.map { DesktopWindow(screen: $0, player: player) }
        for w in windows {
            w.orderFront(nil)
            NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: w)
        }
    }

    @objc func occlusionChanged() { updatePlayback() }

    // MARK: Observers

    func observe() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.locked = true; self?.updatePlayback()
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.locked = false; self?.updatePlayback()
        }
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true; self?.updatePlayback()
        }
        wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = false; self?.updatePlayback()
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionInactive = true; self?.updatePlayback()
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionInactive = false; self?.updatePlayback()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.buildWindows(); self?.updatePlayback()
        }
        // Power source changes (AC <-> battery).
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<App>.fromOpaque(ctx).takeUnretainedValue().updatePlayback()
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }

    // MARK: Lock screen (native Aerial wallpaper)

    func setNativeWallpaper(_ id: String) {
        do {
            var format = PropertyListSerialization.PropertyListFormat.binary
            let data = try Data(contentsOf: wallpaperStore)
            guard let root = try PropertyListSerialization.propertyList(
                from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary
            else { return }
            let config = try PropertyListSerialization.data(fromPropertyList: ["assetID": id], format: .binary, options: 0)
            func patch(_ section: Any?) {
                guard let s = section as? NSMutableDictionary,
                      let desk = s["Desktop"] as? NSMutableDictionary,
                      let content = desk["Content"] as? NSMutableDictionary else { return }
                content["Choices"] = NSMutableArray(array: [NSMutableDictionary(dictionary: [
                    "Provider": "com.apple.wallpaper.choice.aerials",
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
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            p.arguments = ["WallpaperAgent"]
            try p.run()
            log("lock screen set to \(id)")
        } catch {
            log("lock screen update failed: \(error)")
        }
    }

    // MARK: Menu

    func buildMenu() {
        let menu = NSMenu()
        let header = NSMenuItem(title: "LiveDesk", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if library.isEmpty {
            let empty = NSMenuItem(title: "Nessuno sfondo: usa “Importa da Wallspace”", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for (i, w) in library.enumerated() {
            let item = NSMenuItem(title: w.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = (w.id == current?.id) ? .on : .off
            if let img = NSImage(contentsOfFile: w.thumbnail) {
                img.size = NSSize(width: 64, height: 39)
                item.image = img
            }
            menu.addItem(item)
        }
        menu.addItem(.separator())

        func toggle(_ title: String, _ on: Bool, _ sel: Selector) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        toggle("In pausa", userPaused, #selector(togglePause))
        toggle("Imposta anche il blocco schermo", applyToLockScreen, #selector(toggleLockScreen))
        toggle("Pausa quando la scrivania è coperta", pauseWhenCovered, #selector(toggleCovered))
        toggle("Pausa a batteria", pauseOnBattery, #selector(toggleBattery))
        toggle("Avvia al login", FileManager.default.fileExists(atPath: launchAgentURL.path), #selector(toggleLogin))
        menu.addItem(.separator())

        let imp = NSMenuItem(title: importing ? "Importazione in corso…" : "Importa nuovi sfondi da Wallspace",
                             action: importing ? nil : #selector(importFromWallspace), keyEquivalent: "")
        imp.target = self
        imp.isEnabled = !importing
        menu.addItem(imp)
        let folder = NSMenuItem(title: "Apri cartella sfondi", action: #selector(openFolder), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Esci", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc func choose(_ sender: NSMenuItem) {
        let w = library[sender.tag]
        play(w)
        if applyToLockScreen { setNativeWallpaper(w.id) }
        buildMenu()
    }

    @objc func togglePause() { userPaused.toggle(); updatePlayback(); buildMenu() }
    @objc func toggleLockScreen() { applyToLockScreen.toggle(); buildMenu() }
    @objc func toggleCovered() { pauseWhenCovered.toggle(); updatePlayback(); buildMenu() }
    @objc func toggleBattery() { pauseOnBattery.toggle(); updatePlayback(); buildMenu() }

    @objc func toggleLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: launchAgentURL.path) {
            try? fm.removeItem(at: launchAgentURL)
        } else {
            let plist: [String: Any] = [
                "Label": "local.livedesk",
                "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
            ]
            try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: launchAgentURL)
            }
        }
        buildMenu()
    }

    @objc func importFromWallspace() {
        importing = true
        buildMenu()
        let p = Process()
        let brewPython = "/opt/homebrew/bin/python3"
        p.executableURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: brewPython) ? brewPython : "/usr/bin/python3")
        p.arguments = ["-I", installScript.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                self.importing = false
                self.loadLibrary()
                self.buildMenu()
                log("import finished with status \(proc.terminationStatus)")
            }
        }
        do { try p.run(); log("import started") } catch {
            importing = false; buildMenu(); log("import failed to start: \(error)")
        }
    }

    @objc func openFolder() { NSWorkspace.shared.open(baseDir) }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
