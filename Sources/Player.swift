import AppKit
import AVFoundation
import CoreImage
import ImageIO
import Observation
import SwiftUI

/// A muted, seamlessly looping player, which also shows stills: a video
/// frozen on one frame (`Adjustments.still`) or a picture from the library.
///
/// Previews inside the app play the light 720p copy (`preferProxy`); only the
/// desktop and the full-screen preview decode the original 4K file. Filters are
/// not baked into frames: they are Core Animation layer filters applied by
/// `PlayerLayerView` at composite time, which costs far less than a
/// per-frame Core Image video composition.
@MainActor
@Observable
final class LoopingPlayer {
    let player = AVQueuePlayer()
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored private(set) var loadedID: String?
    @ObservationIgnored private var loaded: (wallpaper: Wallpaper, preferProxy: Bool, source: URL?)?
    @ObservationIgnored private var still: Double?
    @ObservationIgnored private var imageTask: Task<Void, Never>?
    /// The picture shown for an image wallpaper.
    private(set) var image: CGImage?
    /// Called when `image` changes (for AppKit owners).
    @ObservationIgnored var onImageChange: (() -> Void)?
    /// A still: nothing to play.
    private(set) var isStatic = false

    init() {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
    }

    func load(_ w: Wallpaper, adjustments a: Adjustments, preferProxy: Bool = true, source: URL? = nil,
              autoplay: Bool = true) {
        loadedID = w.id
        loaded = (w, preferProxy, source)
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        imageTask?.cancel()
        still = nil

        if w.isImage {
            isStatic = true
            loadImage(w.url, maxPixels: preferProxy ? 2560 : 7680)
            return
        }
        setImage(nil)

        let url = source ?? (preferProxy ? w.previewURL : w.url)
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        if let t = a.still {
            // One frame, exactly, and no playback.
            isStatic = true
            still = t
            player.insert(item, after: nil)
            player.pause()
            seek(to: t)
            return
        }
        isStatic = false
        let start = a.loopStart ?? 0
        if let end = a.loopEnd ?? w.loop, end > start {
            let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    end: CMTime(seconds: end, preferredTimescale: 600))
            looper = AVPlayerLooper(player: player, templateItem: item, timeRange: range)
        } else {
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        player.defaultRate = Float(a.speed)
        if autoplay { player.play() }
    }

    func update(_ a: Adjustments) {
        guard let loaded, !loaded.wallpaper.isImage else { return }
        if (a.still != nil) != (still != nil) {
            // Switching between video and still frame.
            load(loaded.wallpaper, adjustments: a, preferProxy: loaded.preferProxy, source: loaded.source)
            return
        }
        if let t = a.still {
            if t != still { still = t; seek(to: t) }
            return
        }
        player.defaultRate = Float(a.speed)
        if player.rate != 0 { player.rate = Float(a.speed) }
    }

    private func seek(to t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func loadImage(_ url: URL, maxPixels: Int) {
        imageTask = Task { [weak self] in
            let cg = await Task.detached(priority: .userInitiated) { ImageLoader.load(url, maxPixels: maxPixels) }.value
            guard !Task.isCancelled else { return }
            self?.setImage(cg)
        }
    }

    private func setImage(_ cg: CGImage?) {
        guard cg !== image else { return }
        image = cg
        onImageChange?()
    }

    var isPlaying: Bool { player.rate != 0 }
    func play() { if !isStatic { player.play() } }
    func pause() { player.pause() }

    func stop() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        imageTask?.cancel()
        setImage(nil)
        loadedID = nil
        loaded = nil
    }
}

/// Decodes a picture, downsampled to at most `maxPixels` on its long side.
enum ImageLoader {
    nonisolated static func load(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    nonisolated static func size(_ url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let o = props[kCGImagePropertyOrientation] as? Int ?? 1
        return o >= 5 ? (h, w) : (w, h)
    }
}

final class PlayerLayerView: NSView {
    /// Carries framing and filters; holds the video and the still picture.
    private let content = CALayer()
    let playerLayer = AVPlayerLayer()
    private let imageLayer = CALayer()

    var adjustments = Adjustments() {
        didSet {
            if adjustments.zoom != oldValue.zoom || adjustments.focusX != oldValue.focusX
                || adjustments.focusY != oldValue.focusY || adjustments.blur != oldValue.blur {
                needsLayout = true
            }
            applyFilters()
        }
    }

    /// A picture shown instead of the video.
    var stillImage: CGImage? {
        didSet {
            guard stillImage !== oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = stillImage
            imageLayer.isHidden = stillImage == nil
            playerLayer.isHidden = stillImage != nil
            CATransaction.commit()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer = CALayer()
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspectFill
        // The video always fills the view: no blending with what is behind it.
        playerLayer.isOpaque = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        imageLayer.isHidden = true
        layer?.isOpaque = true
        content.addSublayer(playerLayer)
        content.addSublayer(imageLayer)
        layer?.addSublayer(content)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = VideoStyle.frame(for: adjustments, in: bounds)
        playerLayer.frame = content.bounds
        imageLayer.frame = content.bounds
        CATransaction.commit()
        applyFilters()
    }

    private func applyFilters() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.filters = VideoStyle.filters(for: adjustments, width: bounds.width)
        CATransaction.commit()
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var adjustments = Adjustments()
    var image: CGImage? = nil

    init(player: AVPlayer, adjustments: Adjustments = Adjustments(), image: CGImage? = nil) {
        self.player = player
        self.adjustments = adjustments
        self.image = image
    }

    /// Video, still frame or picture, whatever `source` holds.
    init(_ source: LoopingPlayer, adjustments: Adjustments = Adjustments()) {
        self.init(player: source.player, adjustments: adjustments, image: source.image)
    }

    func makeNSView(context: Context) -> PlayerLayerView {
        let v = PlayerLayerView()
        v.playerLayer.player = player
        v.adjustments = adjustments
        v.stillImage = image
        return v
    }

    func updateNSView(_ v: PlayerLayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        if v.adjustments != adjustments { v.adjustments = adjustments }
        if v.stillImage !== image { v.stillImage = image }
    }
}
