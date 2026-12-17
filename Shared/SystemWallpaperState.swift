import Foundation

/// What the LiveDesk wallpaper extension shows. The app writes it as JSON next
/// to the library and posts `changedNotification`; the extension (sandboxed,
/// with read-only access to ~/Pictures) reads it.
struct SystemWallpaperState: Codable, Equatable {
    struct Item: Codable, Equatable {
        var id: String
        /// Absolute path of the file to play.
        var video: String
        /// Natural loop end from the library, if the clip has one.
        var loop: Double?
        var adjustments: Adjustments
        /// "image" for a picture; nil for a video.
        var kind: String? = nil

        var isImage: Bool { kind == "image" }
        /// Shown as a still: a picture, or a video frozen on one frame.
        var isStatic: Bool { isImage || adjustments.isStill }
    }

    /// Main desktop choice.
    var desktop: Item?
    /// Display uuid → choice, when screens show different wallpapers.
    var screens: [String: Item] = [:]
    /// Lock screen choice (falls back to the desktop one).
    var lock: Item?
    /// Paused by the user or by an energy rule.
    var paused = false
    /// Display uuids whose desktop is hidden (covered by windows or an app in full screen).
    var hiddenScreens: [String] = []
    /// The screen is locked: the lock screen shows the wallpaper on every
    /// display, whatever covered the desktop before.
    var locked: Bool? = nil

    var isLocked: Bool { locked ?? false }

    static let extensionID = "local.livedesk2.wallpaper"
    static let changedNotification = Notification.Name("local.livedesk2.wallpaper.changed")

    /// The real home folder, also from inside the sandbox.
    static var home: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    static var fileURL: URL { home.appendingPathComponent("Pictures/Wallspace-Aerials/system-wallpaper.json") }

    static func load() -> SystemWallpaperState? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(SystemWallpaperState.self, from: data)
    }

    func item(forScreen uuid: String?, locked: Bool) -> Item? {
        if locked, let lock { return lock }
        if let uuid, let s = screens[uuid] { return s }
        return desktop
    }
}
