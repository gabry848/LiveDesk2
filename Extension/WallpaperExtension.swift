import AppKit
import AVFoundation
import CoreImage
import ExtensionFoundation
import Foundation
import ImageIO
import IOSurface
import ObjectiveC
import os
import QuartzCore
import Security

// LiveDesk wallpaper extension.
//
// macOS draws wallpapers in WallpaperAgent. Every wallpaper provider is an
// ExtensionKit extension on the "com.apple.wallpaper" extension point: the
// agent connects over NSXPC with the private WallpaperExtensionKit protocols
// and asks the extension for a remote CAContext, which it hosts inside the
// desktop window. The video is therefore composited by the system as part of
// the wallpaper, like Apple's own Aerials: Space swipes, Mission Control and
// the lock screen move it together with the desktop.
//
// There is no public SDK for this. The protocols and the XPC value classes
// come from the system framework at runtime (dlopen + objc runtime); the
// replies are built by decoding stand-in archives as the system classes, so
// no private memory layout is touched.

// MARK: - Logging

enum Log {
    static let url: URL = {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("LiveDeskWallpaper.log")
    }()
    private static let lock = NSLock()
    /// The same lines in the unified log, readable without access to the
    /// extension's container: `log show --predicate 'subsystem == "local.livedesk2.wallpaper"'`.
    private static let system = Logger(subsystem: "local.livedesk2.wallpaper", category: "extension")

    static func write(_ message: String) {
        system.notice("\(message, privacy: .public)")
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        lock.lock(); defer { lock.unlock() }
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 512_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

// MARK: - Metal usage database

/// macOS 27 Metal records binary archive use in an LMDB database,
/// `<cache dir>/<bundle id>/com.apple.metal/archiveUsage.db`, and keeps a
/// POSIX lock on its `lock.mdb` for as long as the process lives. The video
/// pipeline (AVPlayer) opens it. When WallpaperAgent lets the extension go
/// idle, RunningBoard suspends it, finds the lock and kills it (0xdead10cc),
/// and WallpaperAgent never launches it again: the desktop stays empty.
/// A read-only file in place of the database makes Metal skip it
/// ("mdb_env_open: Not a directory") and carry on; its shader cache is not
/// affected.
enum MetalUsageDatabase {
    static var url: URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count) > 0,
              let id = Bundle.main.bundleIdentifier else { return nil }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("com.apple.metal/archiveUsage.db")
    }

    /// Must run before anything in the process uses Metal: Metal tries to
    /// open the database once, on first use.
    static func block() {
        guard let url else {
            Log.write("Metal usage database: cache folder unknown")
            return
        }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { return }   // already blocked
            do {
                try fm.removeItem(at: url)
            } catch {
                Log.write("Metal usage database: could not remove it: \(error.localizedDescription)")
                return
            }
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o444]) {
            Log.write("Metal usage database blocked at \(url.path)")
        } else {
            Log.write("Metal usage database: could not block it at \(url.path)")
        }
    }
}

// MARK: - XPC values

enum XPCValues {
    /// Reads one of the system's XPC value objects as plain Foundation values
    /// by archiving it and resolving the keyed archive.
    static func read(_ object: Any?) -> [String: Any] {
        guard let object = object as? NSObject else { return [:] }
        let a = NSKeyedArchiver(requiringSecureCoding: false)
        a.encode(object, forKey: "root")
        a.finishEncoding()
        guard let plist = try? PropertyListSerialization.propertyList(from: a.encodedData, format: nil) as? [String: Any],
              let objects = plist["$objects"] as? [Any],
              let top = plist["$top"] as? [String: Any], let root = top["root"] else { return [:] }
        return resolve(root, objects, depth: 0) as? [String: Any] ?? [:]
    }

    /// The first value stored under `key`, at any depth.
    static func find(_ key: String, in value: Any?, depth: Int = 0) -> Any? {
        guard depth < 12 else { return nil }
        if let d = value as? [String: Any] {
            if let v = d[key] { return v }
            for v in d.values { if let f = find(key, in: v, depth: depth + 1) { return f } }
        } else if let a = value as? [Any] {
            for v in a { if let f = find(key, in: v, depth: depth + 1) { return f } }
        }
        return nil
    }

    /// The request as one line of JSON, for the log.
    static func describe(_ object: Any?) -> String {
        let plain = read(object)
        guard JSONSerialization.isValidJSONObject(plain),
              let data = try? JSONSerialization.data(withJSONObject: plain, options: [.sortedKeys]) else {
            return String(describing: plain)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func uid(_ value: Any) -> Int? {
        // CFKeyedArchiverUID has no public accessor; it prints "{value = N}".
        let s = String(describing: value)
        guard s.hasPrefix("<CFKeyedArchiverUID"), let r = s.range(of: "value = ") else { return nil }
        return Int(s[r.upperBound...].prefix { $0.isNumber })
    }

    private static func resolve(_ value: Any, _ objects: [Any], depth: Int) -> Any? {
        guard depth < 40 else { return nil }
        if let i = uid(value) {
            guard i > 0, i < objects.count else { return nil }
            return resolve(objects[i], objects, depth: depth + 1)
        }
        if let s = value as? String { return s == "$null" ? nil : s }
        guard let dict = value as? [String: Any] else { return value }
        if let keys = dict["NS.keys"] as? [Any], let values = dict["NS.objects"] as? [Any] {
            var out: [String: Any] = [:]
            for (k, v) in zip(keys, values) {
                if let key = resolve(k, objects, depth: depth + 1) as? String {
                    out[key] = resolve(v, objects, depth: depth + 1)
                }
            }
            return out
        }
        if let values = dict["NS.objects"] as? [Any] {
            return values.compactMap { resolve($0, objects, depth: depth + 1) }
        }
        if let s = dict["NS.string"] { return resolve(s, objects, depth: depth + 1) }
        if let r = dict["NS.relative"] { return resolve(r, objects, depth: depth + 1) }
        var out: [String: Any] = [:]
        for (k, v) in dict where !k.hasPrefix("$") { out[k] = resolve(v, objects, depth: depth + 1) }
        return out
    }

    /// Builds one of the system's XPC value objects by archiving a stand-in
    /// under the system class name and decoding it as the real class.
    static func make(_ className: String, _ values: [String: Any]) -> NSObject? {
        guard let cls = NSClassFromString(className) else { return nil }
        let a = NSKeyedArchiver(requiringSecureCoding: false)
        a.setClassName(className, for: StandIn.self)
        a.encode(StandIn(values), forKey: "root")
        a.finishEncoding()
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: a.encodedData) else { return nil }
        u.requiresSecureCoding = false
        u.setClass(cls, forClassName: className)
        defer { u.finishDecoding() }
        return u.decodeObject(forKey: "root") as? NSObject
    }

    static func remoteContext(_ contextID: UInt32) -> NSObject? {
        make("WallpaperRemoteContextXPC", ["UInt32": NSNumber(value: contextID)])
    }

    /// WallpaperSnapshotXPC holds an IOSurface it decodes with
    /// -decodeXPCObjectForKey:"surface"; a minimal XPC coder hands it one.
    static func snapshot(_ surface: IOSurface) -> NSObject? {
        guard let cls = NSClassFromString("WallpaperSnapshotXPC") as? NSCoding.Type else { return nil }
        let coder = SurfaceCoder(IOSurfaceCreateXPCObject(unsafeBitCast(surface, to: IOSurfaceRef.self)))
        return cls.init(coder: coder) as? NSObject
    }

    /// WallpaperIDXPC wraps {"id": UUID}.
    static func wallpaperID(_ object: NSObject) -> String {
        if let box = read(object)["WallpaperID"] as? [String: Any], let id = box["id"] as? String { return id }
        return "\(object.hash)"
    }
}

final class StandIn: NSObject, NSCoding {
    let values: [String: Any]
    init(_ values: [String: Any]) { self.values = values }
    func encode(with coder: NSCoder) { for (k, v) in values { coder.encode(v, forKey: k) } }
    required init?(coder: NSCoder) { nil }
}

final class SurfaceCoder: NSXPCCoder {
    let surface: xpc_object_t
    init(_ surface: xpc_object_t) {
        self.surface = surface
        super.init()
    }
    override var allowsKeyedCoding: Bool { true }
    override var requiresSecureCoding: Bool { true }
    override func containsValue(forKey key: String) -> Bool { key == "surface" }
    override func decodeXPCObject(ofType type: xpc_type_t, forKey key: String) -> xpc_object_t? {
        key == "surface" ? surface : nil
    }
    @objc(decodeXPCObjectForKey:)
    func decodeAnyXPCObject(forKey key: String) -> xpc_object_t? { key == "surface" ? surface : nil }
}

/// A still of what a surface shows, framed and filtered like the live layer.
enum SnapshotRenderer {
    /// The frame of a video at `time` (about), for an animated surface.
    static func frame(of item: SystemWallpaperState.Item, at time: CMTime) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: item.video)))
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        return try? await generator.image(at: time).image
    }

    static func render(_ frame: CGImage, adjustments a: Adjustments, size: CGSize, scale: CGFloat) -> IOSurface? {
        let W = Int((size.width * scale).rounded()), H = Int((size.height * scale).rounded())
        guard W > 0, H > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: W, height: H)
        let target = VideoStyle.frame(for: a, in: CGRect(origin: .zero, size: size))
        let box = CGRect(x: target.minX * scale, y: target.minY * scale,
                         width: target.width * scale, height: target.height * scale)
        var image = CIImage(cgImage: frame)
        let s = max(box.width / image.extent.width, box.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        image = image.transformed(by: CGAffineTransform(translationX: box.midX - image.extent.midX,
                                                        y: box.midY - image.extent.midY))
        image = image.clampedToExtent()
        for f in VideoStyle.filters(for: a, width: CGFloat(W)) ?? [] {
            f.setValue(image, forKey: kCIInputImageKey)
            image = f.outputImage ?? image
        }
        image = image.cropped(to: bounds)

        guard let surface = IOSurface(properties: [
            .width: W, .height: H, .bytesPerElement: 4, .bytesPerRow: W * 4,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ]) else { return nil }
        CIContext().render(image, to: surface, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return surface
    }
}

/// Stills (pictures and frozen video frames), decoded once and shared by
/// every surface that shows them.
@MainActor
final class Stills {
    static let shared = Stills()
    private var cache: [String: CGImage] = [:]
    private var waiting: [String: [(CGImage?) -> Void]] = [:]

    static func key(_ item: SystemWallpaperState.Item) -> String {
        item.isImage ? item.video : "\(item.video)|\(item.adjustments.still ?? 0)"
    }

    func cached(_ item: SystemWallpaperState.Item) -> CGImage? { cache[Self.key(item)] }

    func load(_ item: SystemWallpaperState.Item, then done: @escaping (CGImage?) -> Void) {
        let key = Self.key(item)
        if let cg = cache[key] { done(cg); return }
        if waiting[key] != nil { waiting[key]?.append(done); return }
        waiting[key] = [done]
        let url = URL(fileURLWithPath: item.video)
        let isImage = item.isImage
        let time = item.adjustments.still ?? 0
        Task {
            let cg: CGImage? = isImage
                ? await Task.detached(priority: .userInitiated) { Self.decode(url) }.value
                : await Self.frame(url, at: time)
            if let cg { self.cache[key] = cg } else { Log.write("could not read still \(url.lastPathComponent)") }
            let callbacks = self.waiting.removeValue(forKey: key) ?? []
            callbacks.forEach { $0(cg) }
        }
    }

    func prune(keeping keys: Set<String>) {
        for k in cache.keys where !keys.contains(k) { cache[k] = nil }
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 7680,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    private static func frame(_ url: URL, at t: Double) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
    }
}

/// Filters for the remote layer. WindowServer renders remote layer trees and
/// cannot run Core Image filters there (the layer turns black), so the
/// extension uses Core Animation's built-in filters: one colour matrix for
/// brightness, saturation and the black-and-white looks (the same maths as the
/// ffmpeg export), plus a Gaussian blur.
enum RemoteFilters {
    static func make(_ a: Adjustments, width: CGFloat) -> [NSObject]? {
        guard let cls = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let sel = NSSelectorFromString("filterWithType:")
        func filter(_ type: String) -> NSObject? {
            (cls as AnyObject).perform(sel, with: type)?.takeUnretainedValue() as? NSObject
        }
        var out: [NSObject] = []
        let r = VideoStyle.blurRadius(a, width: width)
        if a.blur > 0.05, let f = filter("gaussianBlur") {
            f.setValue(r, forKey: "inputRadius")
            out.append(f)
        }
        var saturation = a.saturation, contrast = 1.0, brightness = a.brightness
        switch a.filter {
        case .none: break
        case .mono: saturation = 0
        case .noir: saturation = 0; contrast = 1.35; brightness -= 0.04
        case .tonal: saturation = 0; contrast = 0.85
        }
        if abs(saturation - 1) > 0.001 || abs(contrast - 1) > 0.001 || abs(brightness) > 0.001,
           let f = filter("colorMatrix") {
            var m = colorMatrix(saturation: saturation, contrast: contrast, brightness: brightness)
            let value = NSValue(bytes: &m, objCType: "{CAColorMatrix=ffffffffffffffffffff}")
            f.setValue(value, forKey: "inputColorMatrix")
            out.append(f)
        }
        return out.isEmpty ? nil : out
    }

    /// Row-major 4×5 matrix (RGBA rows, last column = offset).
    private static func colorMatrix(saturation s: Double, contrast c: Double, brightness b: Double) -> [Float] {
        let lr = 0.2126, lg = 0.7152, lb = 0.0722
        let sat: [[Double]] = [
            [lr * (1 - s) + s, lg * (1 - s), lb * (1 - s)],
            [lr * (1 - s), lg * (1 - s) + s, lb * (1 - s)],
            [lr * (1 - s), lg * (1 - s), lb * (1 - s) + s],
        ]
        let offset = 0.5 * (1 - c) + b
        var m: [Float] = []
        for row in sat {
            m += row.map { Float($0 * c) } + [0, Float(offset)]
        }
        m += [0, 0, 0, 1, 0]
        return m
    }
}

/// The parts of a creation/update request LiveDesk uses.
struct SurfaceInfo {
    var displayID: CGDirectDisplayID?
    var size: CGSize?
    var scale: CGFloat?
    /// "default" (desktop), "locked" or "idle" (screen saver).
    var mode: String?
    /// "active" or "suspended".
    var activity: String?
    var isPreview = false

    init(_ request: NSObject) {
        let root = XPCValues.read(request)
        let codable = root["codable"] as? [String: Any] ?? root
        if let d = codable["destination"] as? [String: Any] {
            if let id = d["directDisplayID"] as? NSNumber { displayID = id.uint32Value }
            if let s = d["size"] as? [NSNumber], s.count == 2 {
                size = CGSize(width: s[0].doubleValue, height: s[1].doubleValue)
            }
            if let f = d["scaleFactor"] as? NSNumber { scale = CGFloat(f.doubleValue) }
        }
        mode = Self.enumCase(codable["presentationMode"] ?? XPCValues.find("presentationMode", in: root))
        activity = Self.enumCase(codable["activityState"] ?? XPCValues.find("activityState", in: root))
        isPreview = ((codable["isPreview"] ?? XPCValues.find("isPreview", in: root)) as? NSNumber)?.boolValue ?? false
    }

    /// A Swift enum encoded by Codable: `{"locked": {}}`, or a bare string.
    private static func enumCase(_ value: Any?) -> String? {
        if let d = value as? [String: Any] { return d.keys.first }
        return value as? String
    }

    mutating func merge(_ other: SurfaceInfo) {
        if let v = other.displayID { displayID = v }
        if let v = other.size { size = v }
        if let v = other.scale { scale = v }
        if let v = other.mode { mode = v }
        if let v = other.activity { activity = v }
    }

    var summary: String {
        "display \(displayID.map(String.init) ?? "?") \(Int(size?.width ?? 0))x\(Int(size?.height ?? 0)) "
            + "mode \(mode ?? "?") activity \(activity ?? "?")\(isPreview ? " preview" : "")"
    }
}

// MARK: - Playback

/// One looping player, shared by every surface that shows the same clip.
@MainActor
final class Feed {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?

    init(_ item: SystemWallpaperState.Item) {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.automaticallyWaitsToMinimizeStalling = false
        let template = AVPlayerItem(asset: AVURLAsset(url: URL(fileURLWithPath: item.video)))
        let a = item.adjustments
        let start = a.loopStart ?? 0
        if let end = a.loopEnd ?? item.loop, end > start {
            let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    end: CMTime(seconds: end, preferredTimescale: 600))
            looper = AVPlayerLooper(player: player, templateItem: template, timeRange: range)
        } else {
            looper = AVPlayerLooper(player: player, templateItem: template)
        }
        player.defaultRate = Float(a.speed)
    }

    static func key(_ item: SystemWallpaperState.Item) -> String {
        let a = item.adjustments
        return "\(item.video)|\(a.speed)|\(a.loopStart ?? -1)|\(a.loopEnd ?? item.loop ?? -1)"
    }

    var isPlaying: Bool { player.rate != 0 }
    func play() { player.play() }
    func pause() { player.pause() }

    func stop() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }
}

/// One wallpaper surface: a remote CAContext whose layer tree WallpaperAgent hosts.
@MainActor
final class Surface {
    let context: NSObject
    let contextID: UInt32
    let root = CALayer()
    /// Holds the video; carries framing and filters.
    let content = CALayer()
    let video = AVPlayerLayer()
    /// Shows pictures and frozen frames.
    let still = CALayer()
    var info: SurfaceInfo
    var item: SystemWallpaperState.Item?
    var feedKey: String?
    var stillKey: String?

    init?(info: SurfaceInfo) {
        guard let cls = NSClassFromString("CAContext"),
              let made = (cls as AnyObject).perform(NSSelectorFromString("remoteContextWithOptions:"), with: NSDictionary()),
              let ctx = made.takeUnretainedValue() as? NSObject else { return nil }
        context = ctx
        self.info = info
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.backgroundColor = CGColor(gray: 0, alpha: 1)
        root.isOpaque = true
        root.masksToBounds = true
        video.videoGravity = .resizeAspectFill
        video.isOpaque = true
        still.contentsGravity = .resizeAspectFill
        still.masksToBounds = true
        still.isHidden = true
        content.addSublayer(video)
        content.addSublayer(still)
        root.addSublayer(content)
        ctx.setValue(root, forKey: "layer")
        CATransaction.commit()
        contextID = (ctx.value(forKey: "contextId") as? NSNumber)?.uint32Value ?? 0
        guard contextID != 0 else { return nil }
        layout()
    }

    var screenUUID: String? {
        guard let id = info.displayID, let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String
    }

    var isLocked: Bool { info.mode == "locked" }

    func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = info.size ?? NSScreen.screens.first?.frame.size ?? CGSize(width: 1920, height: 1080)
        root.frame = CGRect(origin: .zero, size: size)
        root.contentsScale = info.scale ?? 2
        let a = item?.adjustments ?? Adjustments()
        content.frame = VideoStyle.frame(for: a, in: root.bounds)
        video.frame = content.bounds
        still.frame = content.bounds
        content.setValue(RemoteFilters.make(a, width: root.bounds.width), forKey: "filters")
        CATransaction.commit()
    }

    /// A video (`player`) or a still (`image`); a still that is not decoded
    /// yet keeps the previous picture until it arrives.
    func show(_ item: SystemWallpaperState.Item?, player: AVPlayer?, image: CGImage? = nil) {
        self.item = item
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video.player !== player { video.player = player }
        let isStatic = item?.isStatic ?? false
        if let image { still.contents = image }
        if !isStatic { still.contents = nil }
        still.isHidden = !isStatic
        video.isHidden = isStatic
        CATransaction.commit()
        layout()
        CATransaction.flush()
    }

    func tearDown() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.player = nil
        root.sublayers = nil
        context.setValue(nil, forKey: "layer")
        CATransaction.commit()
        CATransaction.flush()
    }
}

/// Owns the surfaces, maps them to what LiveDesk wants on each screen and
/// decides what plays.
@MainActor
final class Controller {
    static let shared = Controller()

    private var state = SystemWallpaperState.load() ?? SystemWallpaperState()
    private var surfaces: [String: Surface] = [:]
    private var feeds: [String: Feed] = [:]
    private var resumeWork: DispatchWorkItem?
    /// Resuming waits for Space swipes and unlock animations to settle.
    private let resumeDelay: TimeInterval = 0.6

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: SystemWallpaperState.changedNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Controller.shared.reloadState() }
        }
    }

    func reloadState() {
        guard let next = SystemWallpaperState.load(), next != state else { return }
        let onlyPlayback = next.desktop == state.desktop && next.screens == state.screens && next.lock == state.lock
            && (next.isLocked == state.isLocked || next.lock == nil)
        if next.isLocked != state.isLocked { Log.write(next.isLocked ? "screen locked" : "screen unlocked") }
        state = next
        if onlyPlayback { updatePlayback() } else { bind() }
    }

    func acquire(_ id: String, info: SurfaceInfo) -> UInt32? {
        surfaces.removeValue(forKey: id)?.tearDown()
        guard let s = Surface(info: info) else {
            Log.write("acquire \(id): CAContext creation failed")
            return nil
        }
        surfaces[id] = s
        Log.write("acquire \(id.prefix(8)) \(info.summary) → context \(s.contextID)")
        bind()
        return s.contextID
    }

    func update(_ id: String, info: SurfaceInfo) {
        guard let s = surfaces[id] else { return }
        let before = s.info
        s.info.merge(info)
        Log.write("update \(id.prefix(8)) \(s.info.summary)")
        if before.size != s.info.size || before.scale != s.info.scale { s.layout() }
        if before.mode != s.info.mode || before.displayID != s.info.displayID {
            bind()
        } else {
            updatePlayback()
        }
    }

    func snapshot(_ id: String) async -> NSObject? {
        guard let s = surfaces[id], let item = s.item else { return nil }
        let frame: CGImage?
        if item.isStatic {
            frame = await withCheckedContinuation { c in Stills.shared.load(item) { c.resume(returning: $0) } }
        } else {
            let time = s.feedKey.flatMap { feeds[$0]?.player.currentTime() } ?? .zero
            frame = await SnapshotRenderer.frame(of: item, at: time)
        }
        let size = s.info.size ?? s.root.bounds.size
        guard let frame,
              let surface = SnapshotRenderer.render(frame, adjustments: item.adjustments, size: size, scale: s.info.scale ?? 2)
        else { return nil }
        return XPCValues.snapshot(surface)
    }

    func invalidate(_ id: String) {
        Log.write("invalidate \(id.prefix(8))")
        surfaces.removeValue(forKey: id)?.tearDown()
        bind()
    }

    /// Points every surface at its clip, sharing one player per clip; stills
    /// need no player at all.
    private func bind() {
        var wanted: [String: SystemWallpaperState.Item] = [:]
        var stillKeys: Set<String> = []
        for s in surfaces.values {
            guard let item = state.item(forScreen: s.screenUUID, locked: isLocked(s)) else { continue }
            if item.isStatic { stillKeys.insert(Stills.key(item)) } else { wanted[Feed.key(item)] = item }
        }
        for (key, feed) in feeds where wanted[key] == nil {
            feed.stop()
            feeds[key] = nil
        }
        for (key, item) in wanted where feeds[key] == nil {
            feeds[key] = Feed(item)
        }
        Stills.shared.prune(keeping: stillKeys)
        for s in surfaces.values {
            let item = state.item(forScreen: s.screenUUID, locked: isLocked(s))
            if let item, item.isStatic {
                let key = Stills.key(item)
                s.feedKey = nil
                s.stillKey = key
                s.show(item, player: nil, image: Stills.shared.cached(item))
                Stills.shared.load(item) { [weak s] image in
                    guard let s, s.stillKey == key, let image else { return }
                    s.show(item, player: nil, image: image)
                }
            } else {
                let key = item.map(Feed.key)
                s.feedKey = key
                s.stillKey = nil
                s.show(item, player: key.flatMap { feeds[$0]?.player })
            }
        }
        updatePlayback(immediate: true)
    }

    /// The agent's presentation mode, or LiveDesk's own lock flag, which
    /// the app reads from the session.
    private func isLocked(_ s: Surface) -> Bool { s.isLocked || state.isLocked }

    private func isVisible(_ s: Surface) -> Bool {
        if s.info.activity == "suspended" { return false }
        // The lock screen shows the wallpaper on every display.
        if s.info.isPreview || isLocked(s) { return true }
        guard let uuid = s.screenUUID else { return true }
        return !state.hiddenScreens.contains(uuid)
    }

    /// Pauses at once; resumes after `resumeDelay` unless `immediate`.
    private func updatePlayback(immediate: Bool = false) {
        var wantsResume = false
        for (key, feed) in feeds {
            let shouldPlay = !state.paused && surfaces.values.contains { $0.feedKey == key && isVisible($0) }
            if !shouldPlay {
                if feed.isPlaying {
                    feed.pause()
                    Log.write("pause \(URL(fileURLWithPath: key.components(separatedBy: "|")[0]).lastPathComponent)")
                }
            } else if !feed.isPlaying {
                if immediate { feed.play() } else { wantsResume = true }
            }
        }
        if wantsResume {
            resumeWork?.cancel()
            let work = DispatchWorkItem { MainActor.assumeIsolated { Controller.shared.updatePlayback(immediate: true) } }
            Log.write("resume in \(resumeDelay)s")
            resumeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + resumeDelay, execute: work)
        }
    }
}

// MARK: - XPC

@MainActor
enum Runtime {
    static func load() {
        Log.write("extension started (pid \(getpid()))")
        MetalUsageDatabase.block()
        let path = "/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework/WallpaperExtensionKit"
        if dlopen(path, RTLD_NOW) == nil {
            Log.write("WallpaperExtensionKit not available: \(String(cString: dlerror()))")
        }
        _ = Controller.shared
    }

    nonisolated static func accept(_ connection: NSXPCConnection) -> Bool {
        guard let exported = objc_getProtocol("WallpaperExtensionKit.WallpaperExtensionXPCProtocol"),
              let remote = objc_getProtocol("WallpaperExtensionKit.WallpaperExtensionProxyXPCProtocol"),
              NSClassFromString("WallpaperRemoteContextXPC") != nil else {
            Log.write("this macOS version does not have the expected wallpaper protocol")
            return false
        }
        // Only Apple's own processes (WallpaperAgent) may drive the extension.
        // The extension point already requires a private host entitlement;
        // this is a second check. (setCodeSigningRequirement crashes on these
        // BoardServices-backed connections, so the caller is checked by pid.)
        if isAppleProcess(connection.processIdentifier) == false {
            Log.write("rejected connection from pid \(connection.processIdentifier)")
            return false
        }
        class_addProtocol(WallpaperHandler.self, exported)
        connection.exportedInterface = NSXPCInterface(with: exported)
        connection.exportedObject = WallpaperHandler()
        connection.remoteObjectInterface = NSXPCInterface(with: remote)
        connection.resume()
        return true
    }
}

/// nil when the signature cannot be read.
private func isAppleProcess(_ pid: pid_t) -> Bool? {
    var code: SecCode?
    let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
    guard pid > 0, SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return nil }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return nil }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}

/// Implements WallpaperExtensionKit.WallpaperExtensionXPCProtocol.
final class WallpaperHandler: NSObject, @unchecked Sendable {
    @objc(acquireWithId:request:reply:)
    func acquire(_ id: NSObject, request: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) {
        let key = XPCValues.wallpaperID(id)
        let info = SurfaceInfo(request)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let cid = Controller.shared.acquire(key, info: info), let ctx = XPCValues.remoteContext(cid) else {
                    reply(nil, NSError(domain: "LiveDesk", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video surface"]))
                    return
                }
                reply(ctx, nil)
            }
        }
    }

    @objc(updateWithId:request:reply:)
    func update(_ id: NSObject, request: NSObject, reply: @escaping (NSError?) -> Void) {
        let key = XPCValues.wallpaperID(id)
        let info = SurfaceInfo(request)
        Self.logRequest(request)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { Controller.shared.update(key, info: info) }
            reply(nil)
        }
    }

    private static let requestLog = NSLock()
    nonisolated(unsafe) private static var loggedRequests: Set<String> = []

    /// Logs each distinct update request once.
    private static func logRequest(_ request: NSObject) {
        let text = XPCValues.describe(request)
        requestLog.lock(); defer { requestLog.unlock() }
        guard loggedRequests.count < 40, loggedRequests.insert(text).inserted else { return }
        Log.write("update request \(text.prefix(1500))")
    }

    @objc(invalidateWithId:reply:)
    func invalidate(_ id: NSObject, reply: @escaping (NSError?) -> Void) {
        let key = XPCValues.wallpaperID(id)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { Controller.shared.invalidate(key) }
            reply(nil)
        }
    }

    /// A still of the current frame (the agent exports it, e.g. for the login window).
    @objc(snapshotWithId:reply:)
    func snapshot(_ id: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) {
        let key = XPCValues.wallpaperID(id)
        Task { @MainActor in
            let snap = await Controller.shared.snapshot(key)
            Log.write("snapshot \(key.prefix(8)) → \(snap == nil ? "none" : "ok")")
            reply(snap, nil)
        }
    }

    /// LiveDesk is managed from its own app, not from System Settings.
    @objc(provideSettingsViewModelsWithContentTypes:reply:)
    func provideSettingsViewModels(_ types: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) {
        reply(nil, NSError(domain: "LiveDesk", code: 10, userInfo: [NSLocalizedDescriptionKey: "Managed in LiveDesk"]))
    }

    @objc(selectedChoicesDidChangeFor:reply:)
    func selectedChoicesDidChange(_ ids: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(handleNotificationWithNamed:reply:)
    func handleNotification(_ name: NSString, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(isChoiceDownloadedWith:reply:)
    func isChoiceDownloaded(_ choice: NSObject, reply: @escaping (NSNumber?, NSError?) -> Void) {
        reply(NSNumber(value: true), nil)
    }

    @objc(canSkipShuffledContentWithId:reply:)
    func canSkipShuffledContent(_ id: NSObject, reply: @escaping (Bool, NSError?) -> Void) { reply(false, nil) }

    @objc(skipShuffledContentWithId:reply:)
    func skipShuffledContent(_ id: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(migrateSelectedChoiceFor:reply:)
    func migrateSelectedChoice(_ choice: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) { reply(choice, nil) }

    @objc(migrateFrom:to:reply:)
    func migrate(_ from: NSObject, to: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(addChoiceRequestWithChoiceRequest:onBehalfOfProcess:reply:)
    func addChoiceRequest(_ request: NSObject, process: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) {
        reply(nil, NSError(domain: "LiveDesk", code: 11, userInfo: [NSLocalizedDescriptionKey: "Add wallpapers in LiveDesk"]))
    }

    @objc(removeChoiceRequestWithChoiceRequest:reply:)
    func removeChoiceRequest(_ request: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(downloadWithChoiceID:reply:)
    func download(_ choice: NSObject, reply: @escaping (NSError?) -> Void) -> Progress {
        reply(nil)
        return Progress(totalUnitCount: 0)
    }

    @objc(cancelDownloadFor:reply:) func cancelDownload(_ c: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }
    @objc(pauseDownloadFor:reply:) func pauseDownload(_ c: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }
    @objc(resumeDownloadFor:reply:) func resumeDownload(_ c: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }
    @objc(removeDownloadFor:reply:) func removeDownload(_ c: NSObject, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(invokeContextMenuActionWithMenuItemID:groupItemID:reply:)
    func invokeContextMenuAction(_ item: NSString, group: NSString, reply: @escaping (NSError?) -> Void) { reply(nil) }

    @objc(handleDebugRequestFor:reply:)
    func handleDebugRequest(_ request: NSObject, reply: @escaping (NSObject?, NSError?) -> Void) {
        reply(nil, NSError(domain: "LiveDesk", code: 12))
    }
}

// MARK: - Entry point (linked with -e _NSExtensionMain)

@main
struct LiveDeskWallpaperExtension: AppExtension {
    init() { Runtime.load() }

    var configuration: ConnectionHandler {
        ConnectionHandler(onConnection: { Runtime.accept($0) })
    }
}
