import AppKit
import AVFoundation
import CoreImage
import Foundation
import Observation
import UniformTypeIdentifiers

let baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Wallspace-Aerials")
let libraryURL = baseDir.appendingPathComponent("library.json")
let sourceDir = baseDir.appendingPathComponent("source")
let metaURL = baseDir.appendingPathComponent("meta.json")
/// Pictures added as wallpapers (kept by the app; the video pipeline does not see them).
let imagesDir = baseDir.appendingPathComponent("images")
let imagesURL = baseDir.appendingPathComponent("images.json")
/// Stills exported for the lock screen when LiveDesk uses its own windows.
let stillsDir = baseDir.appendingPathComponent("stills")
let wallspaceDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Wallspace/Wallpapers")

struct Wallpaper: Codable, Identifiable, Hashable {
    let id: String
    let key: String
    let title: String
    let video: String
    let loop: Double?
    let thumbnail: String
    var origin: String?
    var aerialReady: Bool?
    var proxy: String?
    var desktop30: String?
    /// "image" for a picture; nil for a video.
    var kind: String?
    var url: URL { URL(fileURLWithPath: video) }
    var isImage: Bool { kind == "image" }
    /// The light 720p copy when it exists, otherwise the original.
    var previewURL: URL {
        if let proxy, FileManager.default.fileExists(atPath: proxy) { return URL(fileURLWithPath: proxy) }
        return url
    }
    var isUserVideo: Bool { origin == "user" }
}

struct VideoInfo: Hashable {
    var width = 0
    var height = 0
    var fps = 0.0
    var duration = 0.0
    var bytes: Int64 = 0

    var resolutionLabel: String {
        switch width {
        case 3840...: return "4K"
        case 2560...: return "1440p"
        case 1920...: return "1080p"
        default: return "\(height)p"
        }
    }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case name, duration, size
    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: return "Nome"
        case .duration: return "Durata"
        case .size: return "Dimensione"
        }
    }
}

struct WallpaperCollection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var members: [String] = []
}

enum SidebarItem: Hashable {
    case all, favorites, recent, collection(UUID), display, lockScreen, wallspace, storage
}

enum ApplyTarget: String, CaseIterable, Identifiable {
    case desktop, lockScreen, both
    var id: String { rawValue }
    var label: String {
        switch self {
        case .desktop: return "Scrivania"
        case .lockScreen: return "Blocco"
        case .both: return "Entrambi"
        }
    }
}

/// Core Image pipeline shared by posters and live video.
enum FilterRenderer {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func apply(_ a: Adjustments, to source: CIImage) -> CIImage {
        guard a.affectsImage else { return source }
        let extent = source.extent
        var img = source
        if a.blur > 0.05 {
            img = img.clampedToExtent().applyingGaussianBlur(sigma: a.blur * extent.width / 1000).cropped(to: extent)
        }
        if abs(a.brightness) > 0.001 || abs(a.saturation - 1) > 0.001 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: a.brightness,
                kCIInputSaturationKey: a.saturation,
                kCIInputContrastKey: 1.0,
            ])
        }
        switch a.filter {
        case .none: break
        case .mono: img = img.applyingFilter("CIPhotoEffectMono")
        case .noir: img = img.applyingFilter("CIPhotoEffectNoir")
        case .tonal: img = img.applyingFilter("CIPhotoEffectTonal")
        }
        return img.cropped(to: extent)
    }

    static func render(_ cg: CGImage, _ a: Adjustments) -> CGImage {
        guard a.affectsImage else { return cg }
        let out = apply(a, to: CIImage(cgImage: cg))
        return context.createCGImage(out, from: out.extent) ?? cg
    }
}

@MainActor
@Observable
final class LibraryStore {
    static let shared = LibraryStore()
    @ObservationIgnored var openMainWindow: (() -> Void)?
    var wallpapers: [Wallpaper] = []
    var info: [String: VideoInfo] = [:]
    var posters: [String: CGImage] = [:]
    var filteredPosters: [String: CGImage] = [:]
    var favorites: Set<String> = []
    var names: [String: String] = [:]
    var adjustments: [String: Adjustments] = [:]
    var collections: [WallpaperCollection] = []
    var recent: [String] = []
    var search = ""
    var sort: SortOrder = .name
    var sidebar: SidebarItem? = .all
    var selection: String?
    var inspectorOpen = false
    var desktopID: String?
    var lockID: String?
    /// Screen uuid → wallpaper id, used when screens show different wallpapers.
    var screenWallpapers: [String: String] = [:]
    /// Adjustments each wallpaper had when it was applied to the desktop.
    var appliedAdjustments: [String: Adjustments] = [:]
    /// Adjustments the lock screen wallpaper was applied with.
    var lockAdjustments: Adjustments?
    var toast: String?
    var autoImport: Bool { didSet { defaults.set(autoImport, forKey: "autoImport") } }
    /// Wallpapers picked from the menu bar also go on the lock screen.
    var syncLock: Bool { didSet { defaults.set(syncLock, forKey: "syncLock") } }
    var rotationEnabled: Bool { didSet { defaults.set(rotationEnabled, forKey: "rotation"); scheduleRotation() } }
    var rotationMinutes: Int { didSet { defaults.set(rotationMinutes, forKey: "rotationMinutes"); scheduleRotation() } }
    var paused: Bool { didSet { DesktopEngine.shared.userPaused = paused } }
    let converter = Converter()

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var rotationTimer: Timer?
    @ObservationIgnored private var scheduleTimer: Timer?
    @ObservationIgnored private var pendingDesktop30: Set<String> = []

    var currentID: String? { desktopID }

    init() {
        let d = UserDefaults.standard
        autoImport = d.object(forKey: "autoImport") as? Bool ?? true
        syncLock = d.object(forKey: "syncLock") as? Bool ?? true
        rotationEnabled = d.bool(forKey: "rotation")
        rotationMinutes = (d.object(forKey: "rotationMinutes") as? Int) ?? 30
        paused = d.bool(forKey: "paused")
        loadLibraryFile()
        favorites = Set(defaults.stringArray(forKey: "favorites") ?? [])
        names = defaults.dictionary(forKey: "names") as? [String: String] ?? [:]
        recent = defaults.stringArray(forKey: "recent") ?? []
        if let data = defaults.data(forKey: "adjustments"),
           let adj = try? JSONDecoder().decode([String: Adjustments].self, from: data) {
            adjustments = adj
        }
        if let data = defaults.data(forKey: "collections"),
           let cols = try? JSONDecoder().decode([WallpaperCollection].self, from: data) {
            collections = cols
        }
        // First launch after LiveDesk 1: keep showing what it was showing.
        desktopID = defaults.string(forKey: "desktopID")
            ?? UserDefaults(suiteName: "local.livedesk")?.string(forKey: "selected")
        lockID = defaults.string(forKey: "lockID") ?? desktopID
        screenWallpapers = defaults.dictionary(forKey: "screenWallpapers") as? [String: String] ?? [:]
        if let data = defaults.data(forKey: "appliedAdjustments"),
           let map = try? JSONDecoder().decode([String: Adjustments].self, from: data) {
            appliedAdjustments = map
        } else if let id = desktopID, let data = defaults.data(forKey: "desktopAdjustments"),
                  let a = try? JSONDecoder().decode(Adjustments.self, from: data) {
            appliedAdjustments[id] = a   // from the first LiveDesk 2 builds
        }
        if let data = defaults.data(forKey: "lockAdjustments") {
            lockAdjustments = try? JSONDecoder().decode(Adjustments.self, from: data)
        }
        if let id = ProcessInfo.processInfo.environment["LIVEDESK_SELECT"] {
            selection = id
            inspectorOpen = true
        }
        watcher = FolderWatcher(url: wallspaceDir) { [weak self] in self?.wallspaceFolderChanged() }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.prepareEngine()
            self.refreshDesktop()
            self.scheduleRotation()
            self.startScheduleWatch()
        }
    }

    // MARK: Desktop (all screens)

    func applied(_ id: String) -> Adjustments { appliedAdjustments[id] ?? adjustments(for: id) }

    /// Push the current choice for every screen to the engine.
    func refreshDesktop() {
        let fallback = wallpaper(desktopID).map { DesktopEngine.Assignment(wallpaper: $0, adjustments: applied($0.id)) }
        var perScreen: [String: DesktopEngine.Assignment] = [:]
        if !Preferences.shared.sameOnAllScreens {
            for (uuid, id) in screenWallpapers {
                if let w = wallpaper(id) { perScreen[uuid] = .init(wallpaper: w, adjustments: applied(id)) }
            }
        }
        let lock = wallpaper(lockID).map {
            DesktopEngine.Assignment(wallpaper: $0, adjustments: lockAdjustments ?? applied($0.id))
        }
        DesktopEngine.shared.show(fallback: fallback, perScreen: perScreen, lock: lock)
        ensureDesktop30()
    }

    // MARK: Engine (system wallpaper or LiveDesk windows)

    /// At launch: with the system engine, make sure the LiveDesk extension is
    /// the system wallpaper, and keep it running.
    private func prepareEngine() {
        if SystemWallpaper.isActive { SystemWallpaper.select() }
        ExtensionWatchdog.shared.start()
    }

    func engineChanged() {
        if SystemWallpaper.isActive {
            SystemWallpaper.select()
        } else if let w = wallpaper(lockID) {
            // Back to the window engine: the lock screen is a native Aerial again.
            applyLockScreen(w, lockAdjustments ?? applied(w.id))
        }
        DesktopEngine.shared.engineChanged()
        refreshDesktop()
    }

    /// Wallpaper on a given screen (uuid), or the main one.
    func wallpaperOnScreen(_ uuid: String) -> Wallpaper? {
        if !Preferences.shared.sameOnAllScreens, let id = screenWallpapers[uuid], let w = wallpaper(id) { return w }
        return wallpaper(desktopID)
    }

    func setScreen(_ uuid: String, to w: Wallpaper?) {
        screenWallpapers[uuid] = w?.id
        defaults.set(screenWallpapers, forKey: "screenWallpapers")
        if let w { saveApplied(w.id, adjustments(for: w.id)) }
        refreshDesktop()
    }

    private func saveApplied(_ id: String, _ a: Adjustments) {
        appliedAdjustments[id] = a
        defaults.set(try? JSONEncoder().encode(appliedAdjustments), forKey: "appliedAdjustments")
    }

    // MARK: 30 fps desktop copies

    func limit30Changed() {
        ensureDesktop30()
        DesktopEngine.shared.reloadSources()
    }

    private func ensureDesktop30() {
        guard Preferences.shared.limit30 else { return }
        let shown = Set([desktopID].compactMap { $0 } + Array(screenWallpapers.values))
        for id in shown {
            guard let w = wallpaper(id), w.desktop30 == nil, !pendingDesktop30.contains(w.key),
                  (info[id]?.fps ?? 60) > 30.5 else { continue }
            pendingDesktop30.insert(w.key)
            converter.makeDesktop30(key: w.key, title: name(w)) { [weak self] _ in
                guard let self else { return }
                self.pendingDesktop30.remove(w.key)
                self.reloadLibrary()
                DesktopEngine.shared.reloadSources()
                self.refreshDesktop()
            }
        }
    }

    // MARK: Schedule (time of day / appearance)

    private func startScheduleWatch() {
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSchedule() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .init("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            // The new appearance is applied a moment after the notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.checkSchedule() }
            }
        }
        checkSchedule()
    }

    var scheduledWallpaperID: String? {
        let p = Preferences.shared
        switch p.scheduleMode {
        case .none:
            return nil
        case .timeOfDay:
            let hour = Calendar.current.component(.hour, from: Date())
            let isDay = p.dayStartHour <= p.nightStartHour
                ? (hour >= p.dayStartHour && hour < p.nightStartHour)
                : !(hour >= p.nightStartHour && hour < p.dayStartHour)
            return isDay ? p.dayWallpaper : p.nightWallpaper
        case .appearance:
            let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return dark ? p.darkWallpaper : p.lightWallpaper
        }
    }

    func checkSchedule() {
        guard let id = scheduledWallpaperID, id != desktopID, let w = wallpaper(id) else { return }
        quickApply(w, rotating: true)
    }

    // MARK: Menu bar helpers

    /// Up to eight wallpapers for the menu bar: in use, favourites, recent, then the rest.
    var panelItems: [Wallpaper] {
        var ids: [String] = []
        for id in [desktopID].compactMap({ $0 }) + Array(favorites).sorted() + recent + wallpapers.map(\.id)
            where !ids.contains(id) && wallpaper(id) != nil {
            ids.append(id)
        }
        return ids.prefix(8).compactMap { wallpaper($0) }
    }

    /// A pick from the menu bar or the rotation: desktop, plus the lock screen when in sync.
    func quickApply(_ w: Wallpaper, rotating: Bool = false) {
        let needsWork = adjustments(for: w.id).needsVariant && !SystemWallpaper.isActive
        if syncLock && !(rotating && needsWork) {
            apply(w, to: .both)
        } else {
            apply(w, to: .desktop)
        }
    }

    /// Wallpapers the rotation and the next/previous buttons go through.
    var rotationList: [Wallpaper] {
        var list = wallpapers
        switch Preferences.shared.rotationSource {
        case .all: break
        case .favorites: list = list.filter { favorites.contains($0.id) }
        case .collection(let cid):
            let members = Set(collection(cid)?.members ?? [])
            list = list.filter { members.contains($0.id) }
        }
        if list.isEmpty { list = wallpapers }
        return list.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    func step(_ delta: Int, shuffle: Bool = false) {
        let list = rotationList
        guard !list.isEmpty else { return }
        if shuffle, list.count > 1 {
            let others = list.filter { $0.id != desktopID }
            if let pick = others.randomElement() { quickApply(pick, rotating: true) }
            return
        }
        let i = list.firstIndex { $0.id == desktopID } ?? -1
        let next = list[((i + delta) % list.count + list.count) % list.count]
        quickApply(next, rotating: true)
    }

    func scheduleRotation() {
        rotationTimer?.invalidate()
        rotationTimer = nil
        guard rotationEnabled, Preferences.shared.scheduleMode == .none else { return }
        rotationTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(1, rotationMinutes) * 60), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step(1, shuffle: Preferences.shared.rotationShuffle) }
        }
    }

    // MARK: Derived

    func name(_ w: Wallpaper) -> String { names[w.id] ?? w.title }
    func wallpaper(_ id: String?) -> Wallpaper? { wallpapers.first { $0.id == id } }
    var selected: Wallpaper? { wallpaper(selection) }
    var current: Wallpaper? { wallpaper(currentID) }
    func poster(_ id: String) -> CGImage? { filteredPosters[id] ?? posters[id] }
    func adjustments(for id: String) -> Adjustments { adjustments[id] ?? Adjustments() }
    func collection(_ id: UUID) -> WallpaperCollection? { collections.first { $0.id == id } }

    var visible: [Wallpaper] {
        var list = wallpapers
        switch sidebar ?? .all {
        case .favorites: list = list.filter { favorites.contains($0.id) }
        case .recent: list = recent.compactMap { id in wallpapers.first { $0.id == id } }
        case .collection(let cid):
            let members = Set(collection(cid)?.members ?? [])
            list = list.filter { members.contains($0.id) }
        default: break
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { name($0).localizedCaseInsensitiveContains(q) } }
        if sidebar != .recent {
            switch sort {
            case .name: list.sort { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
            case .duration: list.sort { (info[$0.id]?.duration ?? 0) < (info[$1.id]?.duration ?? 0) }
            case .size: list.sort { (info[$0.id]?.bytes ?? 0) > (info[$1.id]?.bytes ?? 0) }
            }
        }
        return list
    }

    func effectiveDuration(_ w: Wallpaper) -> Double {
        if w.isImage { return 0 }
        let a = adjustments(for: w.id)
        let start = a.loopStart ?? 0
        let end = a.loopEnd ?? w.loop ?? info[w.id]?.duration ?? 0
        return max(0, end - start) / a.speed
    }

    // MARK: Applying

    var canApply: Bool { true }

    var appliedDesktopAdjustments: Adjustments? { desktopID.map { applied($0) } }

    /// `screen`: a screen uuid when screens show different wallpapers; nil = the main choice.
    func apply(_ w: Wallpaper, to target: ApplyTarget, screen: String? = nil) {
        let a = adjustments(for: w.id)
        if target != .lockScreen {
            saveApplied(w.id, a)
            if let screen, !Preferences.shared.sameOnAllScreens {
                screenWallpapers[screen] = w.id
                defaults.set(screenWallpapers, forKey: "screenWallpapers")
            } else {
                desktopID = w.id
                defaults.set(w.id, forKey: "desktopID")
            }
            refreshDesktop()
        }
        if target != .desktop {
            lockAdjustments = a
            defaults.set(try? JSONEncoder().encode(a), forKey: "lockAdjustments")
            applyLockScreen(w, a)
        }
        recent.removeAll { $0 == w.id }
        recent.insert(w.id, at: 0)
        recent = Array(recent.prefix(12))
        defaults.set(recent, forKey: "recent")
        let converting = a.needsVariant && !a.isStill && !w.isImage && !SystemWallpaper.isActive
        switch target {
        case .desktop: showToast("“\(name(w))” è sulla scrivania")
        case .lockScreen: showToast(converting ? "Preparo “\(name(w))” per il blocco schermo…" : "“\(name(w))” è sul blocco schermo")
        case .both: showToast(converting ? "Scrivania pronta, blocco schermo in preparazione…" : "“\(name(w))” è sulla scrivania e sul blocco schermo")
        }
    }

    private func applyLockScreen(_ w: Wallpaper, _ a: Adjustments) {
        lockID = w.id
        defaults.set(w.id, forKey: "lockID")
        // The system engine plays the lock screen itself, filters included.
        if SystemWallpaper.isActive {
            refreshDesktop()
            return
        }
        // A still goes on the lock screen as a picture, with its look baked in.
        if w.isImage || a.isStill {
            Task { @MainActor in
                guard let url = await StillExporter.export(w, a) else {
                    self.showToast("Non sono riuscito a preparare il blocco schermo")
                    return
                }
                NativeWallpaper.set(imageFile: url)
            }
            return
        }
        if !a.needsVariant {
            if w.aerialReady == false {
                converter.importAll { [weak self] in
                    self?.reloadLibrary()
                    NativeWallpaper.set(assetID: w.id)
                }
            } else {
                NativeWallpaper.set(assetID: w.id)
            }
            return
        }
        let vi = info[w.id]
        let start = a.loopStart ?? 0
        let end = a.loopEnd ?? w.loop
        converter.makeVariant(
            key: w.key, title: name(w),
            filter: a.ffmpegFilter(width: vi?.width ?? 3840, height: vi?.height ?? 2160),
            start: start > 0.01 ? start : nil,
            length: end.map { $0 - start },
            speed: a.speed, label: a.label
        ) { [weak self] id in
            guard let self, let id else {
                self?.showToast("Non sono riuscito a preparare il blocco schermo")
                return
            }
            NativeWallpaper.set(assetID: id)
            self.showToast("“\(self.name(w))” è pronto sul blocco schermo")
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self.toast = nil
        }
    }

    // MARK: Edits

    func toggleFavorite(_ id: String) {
        if favorites.contains(id) { favorites.remove(id) } else { favorites.insert(id) }
        defaults.set(Array(favorites), forKey: "favorites")
    }

    func rename(_ id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == wallpaper(id)?.title { names[id] = nil } else { names[id] = trimmed }
        defaults.set(names, forKey: "names")
    }

    func setAdjustments(_ a: Adjustments, for id: String) {
        let old = adjustments(for: id)
        adjustments[id] = a
        if let data = try? JSONEncoder().encode(adjustments) { defaults.set(data, forKey: "adjustments") }
        if old.filter != a.filter || old.brightness != a.brightness || old.saturation != a.saturation || old.blur != a.blur {
            refreshFilteredPoster(id)
        }
        if old.still != a.still { refreshPosterFrame(id) }
    }

    @ObservationIgnored private var posterTask: Task<Void, Never>?

    /// The poster of a still shows the chosen frame (debounced while dragging).
    private func refreshPosterFrame(_ id: String) {
        guard let w = wallpaper(id), !w.isImage else { return }
        posterTask?.cancel()
        posterTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let d = info[id]?.duration ?? 0
            let t = adjustments(for: id).still ?? min(3, max(0, d / 4))
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: w.previewURL))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1280, height: 720)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            guard let r = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)),
                  !Task.isCancelled else { return }
            posters[id] = r.image
            refreshFilteredPoster(id)
        }
    }

    func refreshFilteredPoster(_ id: String) {
        guard let cg = posters[id] else { return }
        let a = adjustments(for: id)
        filteredPosters[id] = a.affectsImage ? FilterRenderer.render(cg, a) : nil
    }

    // MARK: Collections

    private func saveCollections() {
        defaults.set(try? JSONEncoder().encode(collections), forKey: "collections")
    }

    @discardableResult
    func newCollection(named name: String, with ids: [String] = []) -> UUID {
        let c = WallpaperCollection(name: name, members: ids)
        collections.append(c)
        saveCollections()
        return c.id
    }

    func renameCollection(_ id: UUID, to name: String) {
        guard let i = collections.firstIndex(where: { $0.id == id }), !name.isEmpty else { return }
        collections[i].name = name
        saveCollections()
    }

    func deleteCollection(_ id: UUID) {
        collections.removeAll { $0.id == id }
        if sidebar == .collection(id) { sidebar = .all }
        saveCollections()
    }

    func toggle(_ wallpaperID: String, in id: UUID) {
        guard let i = collections.firstIndex(where: { $0.id == id }) else { return }
        if let j = collections[i].members.firstIndex(of: wallpaperID) {
            collections[i].members.remove(at: j)
        } else {
            collections[i].members.append(wallpaperID)
        }
        saveCollections()
    }

    // MARK: Library file, import, removal

    private func loadLibraryFile() {
        var list: [Wallpaper] = []
        if let data = try? Data(contentsOf: libraryURL),
           let items = try? JSONDecoder().decode([Wallpaper].self, from: data) {
            list = items
        }
        list += loadImages()
        wallpapers = list.filter { FileManager.default.fileExists(atPath: $0.video) }
    }

    private func loadImages() -> [Wallpaper] {
        guard let data = try? Data(contentsOf: imagesURL) else { return [] }
        return (try? JSONDecoder().decode([Wallpaper].self, from: data)) ?? []
    }

    private func saveImages(_ list: [Wallpaper]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(list) { try? data.write(to: imagesURL, options: .atomic) }
    }

    func reloadLibrary() {
        let before = Set(wallpapers.map(\.id))
        loadLibraryFile()
        let added = wallpapers.filter { !before.contains($0.id) }
        if !added.isEmpty { Task { await load(only: added) } }
    }

    func importNow() {
        converter.importAll { [weak self] in self?.reloadLibrary() }
    }

    /// Videos and pictures added by hand.
    func addFiles(_ urls: [URL]) {
        let images = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
        addImages(images)
        addVideos(urls.filter { !images.contains($0) })
    }

    /// Pictures: copied into the library as still wallpapers, ready at once.
    private func addImages(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        var list = loadImages()
        var added: [Wallpaper] = []
        for url in urls {
            let key = "image-" + UUID().uuidString.prefix(8).lowercased()
            let dest = imagesDir.appendingPathComponent("\(key).\(url.pathExtension.lowercased())")
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                let w = Wallpaper(id: UUID().uuidString, key: key, title: url.deletingPathExtension().lastPathComponent,
                                  video: dest.path, loop: nil, thumbnail: dest.path, origin: "user", kind: "image")
                list.append(w)
                added.append(w)
            } catch {
                showToast("Non riesco a copiare “\(url.lastPathComponent)”")
            }
        }
        guard !added.isEmpty else { return }
        saveImages(list)
        reloadLibrary()
        showToast(added.count == 1 ? "Immagine aggiunta" : "\(added.count) immagini aggiunte")
    }

    /// Videos added by hand: copied into the library, then converted.
    private func addVideos(_ urls: [URL]) {
        var meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: metaURL))) as? [String: Any] ?? [:]
        var added = 0
        for url in urls where ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
            let key = "user-" + UUID().uuidString.prefix(8).lowercased()
            let dest = sourceDir.appendingPathComponent("\(key).\(url.pathExtension.lowercased())")
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                meta[key] = ["title": url.deletingPathExtension().lastPathComponent, "origin": "user"]
                added += 1
            } catch {
                showToast("Non riesco a copiare “\(url.lastPathComponent)”")
            }
        }
        guard added > 0 else { return }
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? data.write(to: metaURL, options: .atomic)
        }
        showToast(added == 1 ? "Video aggiunto: lo preparo" : "\(added) video aggiunti: li preparo")
        importNow()
    }

    func remove(_ w: Wallpaper) {
        if w.isImage {
            try? FileManager.default.trashItem(at: w.url, resultingItemURL: nil)
            saveImages(loadImages().filter { $0.id != w.id })
            forget(w)
            return
        }
        converter.remove(key: w.key) { [weak self] in self?.forget(w) }
    }

    private func forget(_ w: Wallpaper) {
        if selection == w.id { selection = nil; inspectorOpen = false }
        favorites.remove(w.id)
        defaults.set(Array(favorites), forKey: "favorites")
        for i in collections.indices { collections[i].members.removeAll { $0 == w.id } }
        saveCollections()
        reloadLibrary()
        showToast("“\(name(w))” è nel Cestino")
    }

    private func wallspaceFolderChanged() {
        guard autoImport, !converter.isBusy else { return }
        let known = Set(wallpapers.map(\.key))
        let ignored = Set((try? JSONSerialization.jsonObject(with: Data(contentsOf: baseDir.appendingPathComponent("ignored.json")))) as? [String] ?? [])
        let files = (try? FileManager.default.contentsOfDirectory(at: wallspaceDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let fresh = files.filter { $0.pathExtension == "mp4" && !known.contains($0.deletingPathExtension().lastPathComponent)
            && !ignored.contains($0.deletingPathExtension().lastPathComponent) }
        guard !fresh.isEmpty else { return }
        // Wait until Wallspace has finished writing the files.
        let sizes = fresh.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            let now = fresh.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
            guard now == sizes, !converter.isBusy else { return }
            showToast(fresh.count == 1 ? "Nuovo sfondo da Wallspace: lo importo" : "\(fresh.count) nuovi sfondi da Wallspace: li importo")
            importNow()
        }
    }

    // MARK: Metadata and posters

    func load() async { await load(only: wallpapers) }

    func load(only list: [Wallpaper]) async {
        for w in list {
            if w.isImage {
                var vi = VideoInfo()
                if let (width, height) = ImageLoader.size(w.url) { vi.width = width; vi.height = height }
                if let size = (try? FileManager.default.attributesOfItem(atPath: w.video))?[.size] as? NSNumber {
                    vi.bytes = size.int64Value
                }
                info[w.id] = vi
                let url = w.url
                if let cg = await Task.detached(priority: .utility, operation: { ImageLoader.load(url, maxPixels: 1280) }).value {
                    posters[w.id] = cg
                    refreshFilteredPoster(w.id)
                }
                continue
            }
            let asset = AVURLAsset(url: w.url)
            var vi = VideoInfo()
            if let d = try? await asset.load(.duration) { vi.duration = d.seconds }
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                if let size = try? await track.load(.naturalSize) { vi.width = Int(size.width); vi.height = Int(size.height) }
                if let fps = try? await track.load(.nominalFrameRate) { vi.fps = Double(fps) }
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: w.video),
               let size = attrs[.size] as? NSNumber { vi.bytes = size.int64Value }
            info[w.id] = vi

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1280, height: 720)
            let t = adjustments(for: w.id).still ?? min(3, max(0, vi.duration / 4))
            if let result = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) {
                posters[w.id] = result.image
                refreshFilteredPoster(w.id)
            }
        }
    }
}

/// Renders a still (picture or video frame) with framing and filters into a
/// file, for the lock screen when LiveDesk uses its own windows.
enum StillExporter {
    static func export(_ w: Wallpaper, _ a: Adjustments) async -> URL? {
        let source = w.url
        let isImage = w.isImage
        let id = w.id
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            var frame: CGImage?
            if isImage {
                frame = ImageLoader.load(source, maxPixels: 7680)
            } else {
                let gen = AVAssetImageGenerator(asset: AVURLAsset(url: source))
                gen.appliesPreferredTrackTransform = true
                gen.requestedTimeToleranceBefore = .zero
                gen.requestedTimeToleranceAfter = .zero
                frame = try? await gen.image(at: CMTime(seconds: a.still ?? 0, preferredTimescale: 600)).image
            }
            guard let frame else { return nil }
            var img = CIImage(cgImage: frame)
            let W = img.extent.width, H = img.extent.height
            if a.hasFraming {
                let cw = W / a.zoom, ch = H / a.zoom
                let x = (W - cw) * a.focusX, yTop = (H - ch) * a.focusY
                img = img.cropped(to: CGRect(x: x, y: H - yTop - ch, width: cw, height: ch))
                    .transformed(by: CGAffineTransform(translationX: -x, y: -(H - yTop - ch)))
                    .transformed(by: CGAffineTransform(scaleX: a.zoom, y: a.zoom))
            }
            img = FilterRenderer.apply(a, to: img)
            try? FileManager.default.createDirectory(at: stillsDir, withIntermediateDirectories: true)
            let url = stillsDir.appendingPathComponent("\(id)-\(Int(Date().timeIntervalSince1970)).jpg")
            // Older exports of this wallpaper are no longer used.
            for old in (try? FileManager.default.contentsOfDirectory(at: stillsDir, includingPropertiesForKeys: nil)) ?? []
                where old.lastPathComponent.hasPrefix(id) {
                try? FileManager.default.trashItem(at: old, resultingItemURL: nil)
            }
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  (try? FilterRenderer.context.writeJPEGRepresentation(of: img, to: url, colorSpace: space,
                                                                       options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])) != nil
            else { return nil }
            return url
        }.value
    }
}

/// Calls back (debounced) when a folder's contents change.
final class FolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    init?(url: URL, onChange: @escaping @MainActor () -> Void) {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
        src.setEventHandler { [weak self] in
            self?.pending?.cancel()
            let item = DispatchWorkItem { MainActor.assumeIsolated { onChange() } }
            self?.pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    deinit { source?.cancel() }
}

extension Double {
    var durationLabel: String {
        String(format: "%.1f s", self).replacingOccurrences(of: ".", with: ",")
    }
    var clockLabel: String {
        let m = Int(self) / 60
        let s = self - Double(m * 60)
        return String(format: "%d:%04.1f", m, s).replacingOccurrences(of: ".", with: ",")
    }
}

extension Int64 {
    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}
