import AVFoundation
import SwiftUI

/// The details panel: a floating sheet of Liquid Glass inset from the window
/// edges, with concentric corners, like the sidebar on the other side.
struct FloatingInspector: View {
    let wallpaper: Wallpaper
    static let radius: CGFloat = 26

    var body: some View {
        InspectorContent(wallpaper: wallpaper)
            .id(wallpaper.id)
            .frame(width: 344)
            .frame(maxHeight: .infinity)
            .containerShape(.rect(cornerRadius: Self.radius))
            .glassEffect(.regular, in: .rect(cornerRadius: Self.radius))
            .padding(.trailing, 10)
            .padding(.top, 4)
            .padding(.bottom, 10)
    }
}

struct InspectorContent: View {
    @Environment(LibraryStore.self) private var store
    let wallpaper: Wallpaper
    /// Set inside the full-screen preview: the panel drives that preview's
    /// player and has no small preview or apply bar of its own.
    var presentation: Presentation? = nil

    struct Presentation {
        let player: LoopingPlayer
        let close: () -> Void
    }

    @State private var ownPlayer = LoopingPlayer()
    private var player: LoopingPlayer { presentation?.player ?? ownPlayer }
    @State private var playing = true
    @State private var name = ""
    @State private var editingName = false
    @FocusState private var nameFocused: Bool
    @State private var target: ApplyTarget = .both
    @State private var screenTarget: String?
    @State private var swatches: [FilterStyle: CGImage] = [:]
    @State private var frames: [CGImage] = []
    @State private var trimStart = 0.0
    @State private var trimEnd = 0.0
    /// The frame picked last, so switching back to "Fermo immagine" keeps it.
    @State private var lastStill = 0.0

    private var adj: Adjustments { store.adjustments(for: wallpaper.id) }
    private var info: VideoInfo? { store.info[wallpaper.id] }
    private var duration: Double { info?.duration ?? 0 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if presentation == nil { preview }
                header
                details
                if presentation == nil { applySection }
                if !wallpaper.isImage { motionSection }
                filterSection
                adjustSection
                framingSection
                if !wallpaper.isImage && !adj.isStill { loopSection }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .bottom) {
            if presentation == nil { actionBar }
        }
        .onAppear(perform: setup)
        .onDisappear { if presentation == nil { ownPlayer.stop() } }
        .task(id: wallpaper.id) { await loadFrames() }
    }

    // MARK: Sections

    private var preview: some View {
        PlayerView(player, adjustments: adj)
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(.black)
            .clipShape(.rect(cornerRadius: FloatingInspector.radius - 12, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Button {
                    store.inspectorOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(8)
                .help("Chiudi i dettagli")
                .keyboardShortcut(.cancelAction)
            }
            .overlay(alignment: .bottomTrailing) {
                if !player.isStatic {
                    Button {
                        playing.toggle()
                        playing ? player.play() : player.pause()
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(10)
                }
            }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if editingName {
                TextField("Nome", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.weight(.semibold))
                    .focused($nameFocused)
                    .onSubmit { store.rename(wallpaper.id, to: name); editingName = false }
                    .onExitCommand { name = store.name(wallpaper); editingName = false }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(store.name(wallpaper))
                        .font(.title2.weight(.bold))
                        .lineLimit(2)
                    Button {
                        name = store.name(wallpaper)
                        editingName = true
                        nameFocused = true
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Rinomina")
                    if let presentation {
                        Spacer()
                        Button(action: presentation.close) {
                            Image(systemName: "xmark").fontWeight(.semibold)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .help("Chiudi il pannello")
                    }
                }
            }
            if store.names[wallpaper.id] != nil {
                Text("Nome originale: \(wallpaper.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var details: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            row("Risoluzione", info.map { "\($0.width) × \($0.height)" } ?? "—")
            if wallpaper.isImage {
                row("Dimensione", info.map { $0.bytes.sizeLabel } ?? "—")
                row("Origine", "Immagine tua")
            } else {
                row("Frequenza", info.map { "\(Int($0.fps.rounded())) fps" } ?? "—")
                row("Durata", duration > 0 ? duration.durationLabel : "—")
                row("Loop", adj.isStill ? "Fermo immagine" : store.effectiveDuration(wallpaper).durationLabel)
                row("Dimensione", info.map { $0.bytes.sizeLabel } ?? "—")
                row("Origine", wallpaper.isUserVideo ? "Video tuo" : "Wallspace")
            }
        }
        .font(.callout)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var applySection: some View {
        section("Usa come sfondo") {
            Picker("Dove", selection: $target) {
                ForEach(ApplyTarget.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if !Preferences.shared.sameOnAllScreens, NSScreen.screens.count > 1, target != .lockScreen {
                Picker("Schermo", selection: $screenTarget) {
                    Text("Principale").tag(String?.none)
                    ForEach(NSScreen.screens, id: \.uuid) { s in
                        Text(s.localizedName).tag(Optional(s.uuid))
                    }
                }
            }
            if let job = store.converter.job("variant-\(wallpaper.key)"), job.state == .running || job.state == .queued {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preparo la versione per il blocco schermo…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ProgressView(value: job.fraction).controlSize(.small)
                }
            } else if adj.needsVariant, !adj.isStill, !wallpaper.isImage, target != .desktop, !SystemWallpaper.isActive {
                Text("Filtri, inquadratura e loop verranno inclusi anche nel blocco schermo (circa un minuto).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var framingSection: some View {
        section("Inquadratura", trailing: {
            Button("Centra") {
                var a = adj
                a.zoom = 1
                a.focusX = 0.5
                a.focusY = 0.5
                apply(a)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(!adj.hasFraming && adj.focusX == 0.5 && adj.focusY == 0.5)
        }) {
            slider("Zoom", value: binding(\.zoom), range: 1...2,
                   label: "\(Int((adj.zoom * 100).rounded()))%")
            if adj.hasFraming {
                FramingPad(image: store.poster(wallpaper.id), zoom: adj.zoom,
                           focusX: binding(\.focusX), focusY: binding(\.focusY))
                Text("Trascina il riquadro sulla parte da tenere in vista.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                FullScreenPreview.shared.show(wallpaper, store: store, target: target)
            } label: {
                Label("Anteprima", systemImage: "arrow.up.left.and.arrow.down.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .help("Guarda lo sfondo a schermo intero con le tue regolazioni")
            Button {
                store.apply(wallpaper, to: target, screen: screenTarget)
            } label: {
                Text("Applica").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(!store.canApply)
            .help(store.canApply ? "Usa questo sfondo" : "Disponibile nella versione completa")
        }
        .controlSize(.large)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var filterSection: some View {
        section("Filtro") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: FilterStyle.allCases.count),
                      spacing: 8) {
                ForEach(FilterStyle.allCases) { f in
                    Button {
                        var a = adj
                        a.filter = f
                        apply(a)
                    } label: {
                        VStack(spacing: 6) {
                            Color.clear
                                .aspectRatio(1.45, contentMode: .fit)
                                .overlay {
                                    if let cg = swatches[f] {
                                        Image(decorative: cg, scale: 1).resizable().scaledToFill()
                                    } else {
                                        Rectangle().fill(.quaternary)
                                    }
                                }
                                .clipShape(.rect(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(adj.filter == f ? Color.accentColor : .clear, lineWidth: 2.5)
                            }
                            Text(f.label)
                                .font(.caption2)
                                .foregroundStyle(adj.filter == f ? .primary : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var adjustSection: some View {
        section("Regolazioni", trailing: {
            Button("Ripristina") {
                var a = Adjustments()
                a.loopStart = adj.loopStart
                a.loopEnd = adj.loopEnd
                a.still = adj.still
                apply(a)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(!adj.affectsImage && adj.speed == 1)
        }) {
            slider("Luminosità", value: binding(\.brightness), range: -0.5...0.5,
                   label: "\(Int((adj.brightness * 200).rounded()))")
            slider("Saturazione", value: binding(\.saturation), range: 0...2,
                   label: "\(Int((adj.saturation * 100).rounded()))%")
            slider("Sfocatura", value: binding(\.blur), range: 0...20,
                   label: String(format: "%.0f", adj.blur))
            if !wallpaper.isImage && !adj.isStill {
                slider("Velocità", value: binding(\.speed), range: 0.5...2,
                       label: String(format: "%.2g×", adj.speed).replacingOccurrences(of: ".", with: ","))
            }
        }
    }

    private var motionSection: some View {
        section("Movimento") {
            Picker("Movimento", selection: Binding(get: { adj.isStill }, set: { still in
                var a = adj
                a.still = still ? lastStill : nil
                apply(a)
            })) {
                Text("Animato").tag(false)
                Text("Fermo immagine").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let t = adj.still, duration > 0 {
                FramePicker(frames: frames, duration: duration, time: Binding(get: { t }, set: { v in
                    var a = adj
                    a.still = v
                    lastStill = v
                    apply(a)
                }))
                HStack {
                    Text("Fotogramma a \(t.clockLabel)").monospacedDigit()
                    Spacer()
                    Button("Frame iniziale") {
                        var a = adj
                        a.still = 0
                        lastStill = 0
                        apply(a)
                    }
                    .buttonStyle(.borderless)
                    .disabled(t == 0)
                }
                .font(.caption)
                Text("Sulla scrivania resta questa immagine ferma: nessun video da decodificare.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var loopSection: some View {
        section("Loop", trailing: {
            Button("Intero") {
                trimStart = 0
                trimEnd = wallpaper.loop ?? duration
                var a = adj
                a.loopStart = nil
                a.loopEnd = nil
                store.setAdjustments(a, for: wallpaper.id)
                reloadPlayer(a)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(adj.loopStart == nil && adj.loopEnd == nil)
        }) {
            if duration > 0 {
                TrimmerView(frames: frames, duration: duration, start: $trimStart, end: $trimEnd) {
                    var a = adj
                    let full = trimStart <= 0.05 && trimEnd >= duration - 0.05
                    a.loopStart = full ? nil : trimStart
                    a.loopEnd = full ? nil : trimEnd
                    store.setAdjustments(a, for: wallpaper.id)
                    reloadPlayer(a)
                }
                HStack {
                    Text(trimStart.clockLabel)
                    Spacer()
                    Text("\((trimEnd - trimStart).durationLabel) di loop").foregroundStyle(.secondary)
                    Spacer()
                    Text(trimEnd.clockLabel)
                }
                .font(.caption.monospacedDigit())
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    // MARK: Helpers

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        section(title, trailing: { EmptyView() }, content: content)
    }

    private func section<Trailing: View, Content: View>(_ title: String,
                                                         @ViewBuilder trailing: () -> Trailing,
                                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            content()
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, label: String) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 82, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.small)
            Text(label)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
        .font(.callout)
    }

    private func binding(_ kp: WritableKeyPath<Adjustments, Double>) -> Binding<Double> {
        Binding(get: { adj[keyPath: kp] }, set: { v in
            var a = adj
            a[keyPath: kp] = v
            apply(a)
        })
    }

    /// The loop changed: reopen the clip (the full-screen preview plays the original).
    private func reloadPlayer(_ a: Adjustments) {
        player.load(wallpaper, adjustments: a, preferProxy: presentation == nil, autoplay: playing)
    }

    private func apply(_ a: Adjustments) {
        let old = adj
        store.setAdjustments(a, for: wallpaper.id)
        player.update(a)
        if old.filter != a.filter || old.brightness != a.brightness || old.saturation != a.saturation || old.blur != a.blur {
            refreshSwatches()
        }
    }

    private func setup() {
        name = store.name(wallpaper)
        lastStill = adj.still ?? 0
        if presentation == nil { ownPlayer.load(wallpaper, adjustments: adj) }
        refreshSwatches()
    }

    private func refreshSwatches() {
        guard let cg = store.posters[wallpaper.id] else { return }
        var out: [FilterStyle: CGImage] = [:]
        for f in FilterStyle.allCases {
            var a = adj
            a.filter = f
            out[f] = FilterRenderer.render(cg, a)
        }
        swatches = out
    }

    private func loadFrames() async {
        // Wait for metadata (duration) and the poster from the store.
        while store.info[wallpaper.id] == nil { try? await Task.sleep(for: .milliseconds(150)) }
        refreshSwatches()
        guard !wallpaper.isImage else { return }
        let d = duration
        trimStart = adj.loopStart ?? 0
        trimEnd = adj.loopEnd ?? wallpaper.loop ?? d
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: wallpaper.url))
        gen.maximumSize = CGSize(width: 200, height: 120)
        gen.appliesPreferredTrackTransform = true
        var out: [CGImage] = []
        for i in 0..<8 {
            let t = CMTime(seconds: d * (Double(i) + 0.5) / 8, preferredTimescale: 600)
            if let r = try? await gen.image(at: t) { out.append(r.image) }
        }
        frames = out
    }
}

// MARK: - Trimmer (QuickTime-style)

struct TrimmerView: View {
    let frames: [CGImage]
    let duration: Double
    @Binding var start: Double
    @Binding var end: Double
    var onCommit: () -> Void

    private let height: CGFloat = 46
    private let handle: CGFloat = 14
    private let minLength = 0.5
    @State private var moveOrigin: (start: Double, end: Double)?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x0 = w * start / duration
            let x1 = w * end / duration
            let toTime = { (x: CGFloat) in Double(x / w) * duration }
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(frames.enumerated()), id: \.offset) { _, cg in
                        Image(decorative: cg, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: w / CGFloat(max(frames.count, 1)), height: height)
                            .clipped()
                    }
                }
                .frame(width: w, height: height, alignment: .leading)
                .background(.quaternary)
                .allowsHitTesting(false)

                Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, x0), height: height)
                    .allowsHitTesting(false)
                Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, w - x1), height: height).offset(x: x1)
                    .allowsHitTesting(false)

                // Drag the yellow window itself to move the loop, keeping its length.
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.yellow, lineWidth: 3)
                    .background(Color.white.opacity(0.001))
                    .frame(width: max(handle * 2, x1 - x0), height: height)
                    .offset(x: x0)
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("trimmer"))
                        .onChanged { g in
                            let origin = moveOrigin ?? (start, end)
                            moveOrigin = origin
                            let length = origin.end - origin.start
                            let shift = toTime(g.translation.width)
                            let s = min(max(0, origin.start + shift), duration - length)
                            start = s
                            end = s + length
                        }
                        .onEnded { _ in moveOrigin = nil; onCommit() })

                grip(at: x0)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trimmer"))
                        .onChanged { g in start = min(max(0, toTime(g.location.x)), end - minLength) }
                        .onEnded { _ in onCommit() })
                grip(at: x1 - handle)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trimmer"))
                        .onChanged { g in end = max(min(duration, toTime(g.location.x)), start + minLength) }
                        .onEnded { _ in onCommit() })
            }
            .coordinateSpace(.named("trimmer"))
            .clipShape(.rect(cornerRadius: 7, style: .continuous))
        }
        .frame(height: height)
    }

    private func grip(at x: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(.yellow)
            .frame(width: handle, height: height)
            .overlay(Capsule().fill(.black.opacity(0.45)).frame(width: 2.5, height: 16))
            .offset(x: x)
            .contentShape(.rect)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
    }
}

// MARK: - Frame picker

/// A strip of frames with a playhead: drag it to choose the still frame.
struct FramePicker: View {
    let frames: [CGImage]
    let duration: Double
    @Binding var time: Double

    private let height: CGFloat = 46

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = w * time / max(duration, 0.01)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(frames.enumerated()), id: \.offset) { _, cg in
                        Image(decorative: cg, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: w / CGFloat(max(frames.count, 1)), height: height)
                            .clipped()
                    }
                }
                .frame(width: w, height: height, alignment: .leading)
                .background(.quaternary)

                RoundedRectangle(cornerRadius: 2.5)
                    .fill(.white)
                    .frame(width: 5, height: height)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .offset(x: min(max(0, x - 2.5), w - 5))
                    .allowsHitTesting(false)
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                // Stop just short of the end, where there may be no frame.
                time = min(max(0, Double(g.location.x / w) * duration), max(0, duration - 0.05))
            })
            .clipShape(.rect(cornerRadius: 7, style: .continuous))
        }
        .frame(height: height)
        .onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

// MARK: - Framing pad

/// The poster with the visible area drawn on it; drag to move the focal point.
struct FramingPad: View {
    let image: CGImage?
    let zoom: Double
    @Binding var focusX: Double
    @Binding var focusY: Double

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width, H = geo.size.height
            let cw = W / zoom, ch = H / zoom
            let x = (W - cw) * focusX, y = (H - ch) * focusY
            ZStack(alignment: .topLeading) {
                Color.black
                    .overlay {
                        if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    }
                    .clipped()
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRect(CGRect(x: x, y: y, width: cw, height: ch))
                }
                .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.white, lineWidth: 2)
                    .frame(width: cw, height: ch)
                    .offset(x: x, y: y)
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                focusX = min(1, max(0, (g.location.x - cw / 2) / max(1, W - cw)))
                focusY = min(1, max(0, (g.location.y - ch / 2) / max(1, H - ch)))
            })
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }
}
