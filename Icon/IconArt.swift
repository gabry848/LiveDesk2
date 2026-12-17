// Renders LiveDesk's app icon (1024×1024 PNG) with SwiftUI.
// Layout follows the macOS icon grid: an 824 pt rounded-square body with
// continuous corners, centred on a 1024 canvas.
//
// Build & run: xcrun swiftc -parse-as-library -o /tmp/iconart IconArt.swift && /tmp/iconart out.png
import AppKit
import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// A rounded play triangle.
struct PlayGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p.strokedPath(StrokeStyle(lineWidth: r.width * 0.28, lineJoin: .round)).union(p)
    }
}

/// Soft rolling hills across the bottom of the screen pane.
struct Hills: Shape {
    var base: CGFloat      // 0...1 from the top
    var amplitude: CGFloat // fraction of height
    var phase: CGFloat

    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        let steps = 80
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let y = r.minY + r.height * (base + amplitude * sin((t * 1.6 + phase) * .pi))
            p.addLine(to: CGPoint(x: r.minX + t * r.width, y: y))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct ScreenPane: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 64, style: .continuous)
        ZStack {
            LinearGradient(colors: [Color(hex: 0x4D7CFF), Color(hex: 0x8E55FF), Color(hex: 0xFF77A9)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            // Moon glow, top right.
            RadialGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                           center: UnitPoint(x: 0.78, y: 0.22), startRadius: 0, endRadius: 170)
            Hills(base: 0.70, amplitude: 0.07, phase: 0.15)
                .fill(Color(hex: 0x2A1B5C, opacity: 0.75))
            Hills(base: 0.80, amplitude: 0.06, phase: 0.95)
                .fill(Color(hex: 0x120C2E))
            // Glass play button.
            Circle()
                .fill(.white.opacity(0.20))
                .overlay(Circle().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0.25)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 4))
                .frame(width: 156, height: 156)
                .overlay(PlayGlyph().fill(.white).frame(width: 46, height: 54).offset(x: 6))
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            // Specular gloss on the upper half.
            LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0)], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.55))
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(
            LinearGradient(colors: [.white.opacity(0.75), .white.opacity(0.15)], startPoint: .top, endPoint: .bottom),
            lineWidth: 5))
    }
}

struct IconArt: View {
    var body: some View {
        let body = RoundedRectangle(cornerRadius: 185, style: .continuous)
        ZStack {
            // Body: night-blue glass.
            body
                .fill(LinearGradient(colors: [Color(hex: 0x27378F), Color(hex: 0x0B0D22)], startPoint: .top, endPoint: .bottom))
                .overlay(
                    RadialGradient(colors: [Color(hex: 0x7C95FF, opacity: 0.55), .clear],
                                   center: UnitPoint(x: 0.5, y: 0), startRadius: 0, endRadius: 560)
                        .clipShape(body))
                .overlay(body.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.40), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 4))
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.35), radius: 22, y: 14)

            // Back pane: frosted glass.
            RoundedRectangle(cornerRadius: 60, style: .continuous)
                .fill(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.07)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 60, style: .continuous).strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.10)], startPoint: .top, endPoint: .bottom),
                    lineWidth: 4))
                .frame(width: 520, height: 344)
                .offset(x: 66, y: -92)

            // Front pane: the live wallpaper.
            ScreenPane()
                .frame(width: 560, height: 370)
                .offset(x: -34, y: 58)
                .shadow(color: .black.opacity(0.45), radius: 30, y: 20)
        }
        .frame(width: 1024, height: 1024)
    }
}

@main
struct Render {
    @MainActor static func main() {
        let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
        let renderer = ImageRenderer(content: IconArt())
        renderer.scale = 1
        guard let cg = renderer.cgImage else { fatalError("render failed") }
        let rep = NSBitmapImageRep(cgImage: cg)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
        print("wrote \(out) \(cg.width)x\(cg.height)")
    }
}
