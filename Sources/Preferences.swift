import AppKit
import IOKit.ps
import Observation
import ServiceManagement

enum RotationSource: Codable, Hashable {
    case all, favorites, collection(UUID)
}

enum ScheduleMode: String, Codable, CaseIterable, Identifiable {
    case none, timeOfDay, appearance
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Nessuno"
        case .timeOfDay: return "Ora del giorno"
        case .appearance: return "Aspetto chiaro/scuro"
        }
    }
}

/// Every user setting, persisted in UserDefaults. Playback settings notify the
/// desktop engine; the rest are read where they are used.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()
    @ObservationIgnored private let d = UserDefaults.standard
    /// Optional settings start as nil, so loading them in init counts as a
    /// change: side effects wait until init is done.
    @ObservationIgnored private var ready = false

    // General
    var showInDock: Bool { didSet { d.set(showInDock, forKey: "showInDock"); if ready { applyActivationPolicy() } } }

    // Playback
    var pauseWhenCovered: Bool { didSet { d.set(pauseWhenCovered, forKey: "pauseWhenCovered"); engineUpdate() } }
    var pauseFullscreen: Bool { didSet { d.set(pauseFullscreen, forKey: "pauseFullscreen"); engineUpdate() } }
    var pauseOnBattery: Bool { didSet { d.set(pauseOnBattery, forKey: "pauseOnBattery"); engineUpdate() } }
    var pauseLowBattery: Bool { didSet { d.set(pauseLowBattery, forKey: "pauseLowBattery"); engineUpdate() } }
    var lowBatteryThreshold: Int { didSet { d.set(lowBatteryThreshold, forKey: "lowBatteryThreshold"); engineUpdate() } }
    var pauseLowPowerMode: Bool { didSet { d.set(pauseLowPowerMode, forKey: "pauseLowPowerMode"); engineUpdate() } }
    var limit30: Bool { didSet { d.set(limit30, forKey: "limit30"); if ready { LibraryStore.shared.limit30Changed() } } }
    /// Play inside the system wallpaper (LiveDesk's wallpaper extension)
    /// instead of LiveDesk's own desktop windows.
    var systemEngine: Bool { didSet { d.set(systemEngine, forKey: "systemEngine"); if ready { LibraryStore.shared.engineChanged() } } }

    // Screens
    var sameOnAllScreens: Bool { didSet { d.set(sameOnAllScreens, forKey: "sameOnAllScreens"); if ready { LibraryStore.shared.refreshDesktop() } } }

    // Rotation
    var rotationSource: RotationSource { didSet { save(rotationSource, "rotationSource") } }
    var rotationShuffle: Bool { didSet { d.set(rotationShuffle, forKey: "rotationShuffle") } }

    // Schedule
    var scheduleMode: ScheduleMode {
        didSet {
            d.set(scheduleMode.rawValue, forKey: "scheduleMode")
            guard ready else { return }
            LibraryStore.shared.scheduleRotation()
            LibraryStore.shared.checkSchedule()
        }
    }
    var dayWallpaper: String? { didSet { d.set(dayWallpaper, forKey: "dayWallpaper"); scheduleChanged() } }
    var nightWallpaper: String? { didSet { d.set(nightWallpaper, forKey: "nightWallpaper"); scheduleChanged() } }
    var dayStartHour: Int { didSet { d.set(dayStartHour, forKey: "dayStartHour"); scheduleChanged() } }
    var nightStartHour: Int { didSet { d.set(nightStartHour, forKey: "nightStartHour"); scheduleChanged() } }
    var lightWallpaper: String? { didSet { d.set(lightWallpaper, forKey: "lightWallpaper"); scheduleChanged() } }
    var darkWallpaper: String? { didSet { d.set(darkWallpaper, forKey: "darkWallpaper"); scheduleChanged() } }

    private init() {
        showInDock = d.object(forKey: "showInDock") as? Bool ?? true
        pauseWhenCovered = d.object(forKey: "pauseWhenCovered") as? Bool ?? true
        pauseFullscreen = d.object(forKey: "pauseFullscreen") as? Bool ?? true
        pauseOnBattery = d.bool(forKey: "pauseOnBattery")
        pauseLowBattery = d.object(forKey: "pauseLowBattery") as? Bool ?? true
        lowBatteryThreshold = d.object(forKey: "lowBatteryThreshold") as? Int ?? 20
        pauseLowPowerMode = d.object(forKey: "pauseLowPowerMode") as? Bool ?? true
        limit30 = d.bool(forKey: "limit30")
        systemEngine = d.object(forKey: "systemEngine") as? Bool ?? true
        sameOnAllScreens = d.object(forKey: "sameOnAllScreens") as? Bool ?? true
        rotationSource = Self.load(RotationSource.self, "rotationSource") ?? .all
        rotationShuffle = d.bool(forKey: "rotationShuffle")
        scheduleMode = ScheduleMode(rawValue: d.string(forKey: "scheduleMode") ?? "") ?? .none
        dayWallpaper = d.string(forKey: "dayWallpaper")
        nightWallpaper = d.string(forKey: "nightWallpaper")
        dayStartHour = d.object(forKey: "dayStartHour") as? Int ?? 7
        nightStartHour = d.object(forKey: "nightStartHour") as? Int ?? 20
        lightWallpaper = d.string(forKey: "lightWallpaper")
        darkWallpaper = d.string(forKey: "darkWallpaper")
        ready = true
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        d.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func engineUpdate() { if ready { DesktopEngine.shared.update() } }
    private func scheduleChanged() { if ready { LibraryStore.shared.checkSchedule() } }

    func applyActivationPolicy() {
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    // MARK: Login item (System Settings › General › Login Items)

    var launchAtLogin: Bool {
        get {
            _ = loginRevision
            return SMAppService.mainApp.status == .enabled
        }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginError = nil
            } catch {
                loginError = error.localizedDescription
            }
            loginRevision += 1
        }
    }
    var loginNeedsApproval: Bool {
        _ = loginRevision
        return SMAppService.mainApp.status == .requiresApproval
    }
    var loginError: String?
    private var loginRevision = 0

    /// LiveDesk 1 used a LaunchAgent; move it to the native login item once.
    func migrateLegacyLoginItem() {
        let legacy = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/local.livedesk.plist")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return }
        launchAtLogin = true
        if launchAtLogin {
            try? FileManager.default.trashItem(at: legacy, resultingItemURL: nil)
        }
    }
}

// MARK: - System state helpers

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// Stable across reboots and reconnections.
    var uuid: String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return "\(displayID)" }
        return CFUUIDCreateString(nil, u) as String
    }
}

enum PowerState {
    static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    /// Battery charge 0...100, nil on Macs without a battery.
    static var batteryPercent: Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return cur * 100 / max
        }
        return nil
    }

    static var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
}
