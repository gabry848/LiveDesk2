import AppKit

/// Playing inside the system wallpaper, like Apple's Aerials and Wallspace.
///
/// LiveDesk ships a wallpaper extension (`LiveDeskWallpaper.appex`).
/// When it is the wallpaper provider, macOS's WallpaperAgent hosts its video
/// inside the desktop itself, so Space swipes, Mission Control and the lock
/// screen move it with the desktop. The app only tells the extension what to
/// show through `SystemWallpaperState`.
@MainActor
enum SystemWallpaper {
    static let providerID = SystemWallpaperState.extensionID

    static var extensionURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Extensions/LiveDeskWallpaper.appex")
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: extensionURL.path) }

    /// The system engine is on and available.
    static var isActive: Bool { Preferences.shared.systemEngine && isInstalled }

    private static var published: SystemWallpaperState?

    /// Writes the state for the extension and tells it to reload.
    static func publish(_ state: SystemWallpaperState) {
        guard state != published else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state),
              (try? data.write(to: SystemWallpaperState.fileURL, options: .atomic)) != nil else { return }
        published = state
        DistributedNotificationCenter.default().postNotificationName(
            SystemWallpaperState.changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
        // A dead extension would never see the change.
        ExtensionWatchdog.shared.poke()
    }

    /// Makes the LiveDesk extension the wallpaper of every screen and Space.
    /// Restarts WallpaperAgent only when something had to change.
    static func select() {
        guard NativeWallpaper.currentProvider() != providerID || NativeWallpaper.hasOtherProviders(than: providerID) else { return }
        let config = (try? PropertyListSerialization.data(fromPropertyList: ["id": "livedesk"], format: .binary, options: 0)) ?? Data()
        NativeWallpaper.setChoice(provider: providerID, configuration: config)
    }
}
