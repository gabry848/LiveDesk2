import Foundation

// Shared by the app and the wallpaper extension.

enum FilterStyle: String, Codable, CaseIterable, Identifiable {
    case none, mono, noir, tonal
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Originale"
        case .mono: return "Bianco e nero"
        case .noir: return "Noir"
        case .tonal: return "Tonale"
        }
    }
}

struct Adjustments: Codable, Equatable {
    var filter: FilterStyle = .none
    var brightness: Double = 0      // -0.5 ... 0.5
    var saturation: Double = 1      // 0 ... 2
    var blur: Double = 0            // 0 ... 20 (relative to a 1000 px wide image)
    var speed: Double = 1           // 0.5 ... 2
    var loopStart: Double? = nil
    var loopEnd: Double? = nil
    var zoom: Double = 1            // 1 ... 2
    var focusX: Double = 0.5        // 0 = left, 1 = right
    var focusY: Double = 0.5        // 0 = top, 1 = bottom
    /// Still frame: the time (s) of the frame to show instead of the video.
    var still: Double? = nil

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        filter = try c.decodeIfPresent(FilterStyle.self, forKey: .filter) ?? .none
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1
        blur = try c.decodeIfPresent(Double.self, forKey: .blur) ?? 0
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1
        loopStart = try c.decodeIfPresent(Double.self, forKey: .loopStart)
        loopEnd = try c.decodeIfPresent(Double.self, forKey: .loopEnd)
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1
        focusX = try c.decodeIfPresent(Double.self, forKey: .focusX) ?? 0.5
        focusY = try c.decodeIfPresent(Double.self, forKey: .focusY) ?? 0.5
        still = try c.decodeIfPresent(Double.self, forKey: .still)
    }

    var isStill: Bool { still != nil }

    var affectsImage: Bool {
        filter != .none || abs(brightness) > 0.001 || abs(saturation - 1) > 0.001 || blur > 0.05
    }
    var hasFraming: Bool { zoom > 1.001 }

    /// The lock screen needs its own converted file when anything differs from the original.
    var needsVariant: Bool {
        affectsImage || hasFraming || abs(speed - 1) > 0.001 || loopStart != nil || loopEnd != nil
    }

    var label: String {
        if filter != .none { return filter.label }
        if hasFraming { return "inquadrato" }
        return "personalizzato"
    }

    /// The same look as the live Core Image pipeline, as an ffmpeg filter chain.
    func ffmpegFilter(width: Int, height: Int) -> String {
        var f: [String] = []
        if hasFraming {
            let cw = Int(Double(width) / zoom / 2) * 2
            let ch = Int(Double(height) / zoom / 2) * 2
            let x = Int(Double(width - cw) * focusX)
            let y = Int(Double(height - ch) * focusY)
            f.append("crop=\(cw):\(ch):\(x):\(y),scale=\(width):\(height)")
        }
        if blur > 0.05 { f.append(String(format: "gblur=sigma=%.2f", blur * Double(width) / 1000)) }
        if abs(brightness) > 0.001 || abs(saturation - 1) > 0.001 {
            f.append(String(format: "eq=brightness=%.3f:saturation=%.3f", brightness, saturation))
        }
        switch filter {
        case .none: break
        case .mono: f.append("hue=s=0")
        case .noir: f.append("hue=s=0,eq=contrast=1.35:brightness=-0.04")
        case .tonal: f.append("hue=s=0,eq=contrast=0.85")
        }
        return f.joined(separator: ",")
    }
}
