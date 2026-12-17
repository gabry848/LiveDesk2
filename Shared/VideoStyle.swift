import CoreImage
import QuartzCore

/// Framing and filters for a video layer, shared by the app (desktop windows,
/// previews) and the wallpaper extension. Filters are Core Animation layer
/// filters, applied at composite time instead of per decoded frame.
enum VideoStyle {
    /// Blur radius in points, proportional to the width like in the export.
    static func blurRadius(_ a: Adjustments, width: CGFloat) -> CGFloat {
        CGFloat(a.blur) * width / 1000
    }

    /// Frame of the video layer inside a container of the given bounds.
    static func frame(for a: Adjustments, in bounds: CGRect) -> CGRect {
        let W = bounds.width, H = bounds.height
        let w = W * a.zoom, h = H * a.zoom
        // Layer coordinates start at the bottom left; focusY counts from the top.
        let frame = CGRect(x: -(w - W) * a.focusX, y: -(h - H) * (1 - a.focusY), width: w, height: h)
        // A blurred layer fades at its edges: let it overflow and clip it.
        let r = blurRadius(a, width: W)
        return frame.insetBy(dx: -r * 2, dy: -r * 2)
    }

    static func filters(for a: Adjustments, width: CGFloat) -> [CIFilter]? {
        var filters: [CIFilter] = []
        if a.blur > 0.05, let f = CIFilter(name: "CIGaussianBlur") {
            f.setValue(blurRadius(a, width: width), forKey: kCIInputRadiusKey)
            filters.append(f)
        }
        if abs(a.brightness) > 0.001 || abs(a.saturation - 1) > 0.001, let f = CIFilter(name: "CIColorControls") {
            f.setValue(a.brightness, forKey: kCIInputBrightnessKey)
            f.setValue(a.saturation, forKey: kCIInputSaturationKey)
            f.setValue(1.0, forKey: kCIInputContrastKey)
            filters.append(f)
        }
        let effect: String? = switch a.filter {
        case .none: nil
        case .mono: "CIPhotoEffectMono"
        case .noir: "CIPhotoEffectNoir"
        case .tonal: "CIPhotoEffectTonal"
        }
        if let effect, let f = CIFilter(name: effect) { filters.append(f) }
        return filters.isEmpty ? nil : filters
    }

    /// Lays out and filters `video` inside `container` without animations.
    static func apply(_ a: Adjustments, video: CALayer, in container: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = frame(for: a, in: container)
        video.filters = filters(for: a, width: container.width)
        CATransaction.commit()
    }
}
