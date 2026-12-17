import AppKit
import SwiftUI

/// Borderless window that covers the screen just below the Dock and the menu
/// bar, so the preview looks like the real desktop with your adjustments.
final class PreviewWindow: NSWindow {
    var onClose: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose?() } else { super.keyDown(with: event) }  // Esc
    }
}

@MainActor
final class FullScreenPreview {
    static let shared = FullScreenPreview()
    private var window: PreviewWindow?
    private var player: LoopingPlayer?

    func show(_ w: Wallpaper, store: LibraryStore, target: ApplyTarget) {
        close(animated: false)
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let p = LoopingPlayer()
        p.load(w, adjustments: store.adjustments(for: w.id), preferProxy: false)
        player = p

        let win = PreviewWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isOpaque = true
        win.backgroundColor = .black
        win.isReleasedWhenClosed = false
        win.onClose = { [weak self] in self?.close() }

        let menuBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let dock = max(0, screen.visibleFrame.minY - screen.frame.minY)
        let overlay = PreviewOverlay(
            wallpaper: w, player: p, target: target, topInset: menuBar, bottomInset: dock,
            onClose: { [weak self] in self?.close() },
            onApply: { [weak self] in
                store.apply(w, to: target)
                self?.close()
            })
            .environment(store)
        win.contentView = NSHostingView(rootView: overlay)
        win.setFrame(screen.frame, display: true)
        win.alphaValue = 0
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            win.animator().alphaValue = 1
        }
        window = win
    }

    func close(animated: Bool = true) {
        guard let win = window else { return }
        window = nil
        let p = player
        player = nil
        p?.pause()
        win.ignoresMouseEvents = true
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                win.animator().alphaValue = 0
            }
        }
        // Never depend on the animation finishing: always take the window
        // down and release the 4K player.
        DispatchQueue.main.asyncAfter(deadline: .now() + (animated ? 0.3 : 0)) {
            win.orderOut(nil)
            win.contentView = nil
            p?.stop()
        }
    }
}

struct PreviewOverlay: View {
    @Environment(LibraryStore.self) private var store
    let wallpaper: Wallpaper
    let player: LoopingPlayer
    let target: ApplyTarget
    let topInset: CGFloat
    let bottomInset: CGFloat
    var onClose: () -> Void
    var onApply: () -> Void

    @State private var controlsVisible = true
    /// The adjustments panel, on the right, over the preview.
    @State private var panelOpen = false
    @State private var overControls = false
    @State private var playing = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .top) {
            let a = store.adjustments(for: wallpaper.id)
            PlayerView(player, adjustments: a)
                .ignoresSafeArea()
            if controlsVisible {
                controls
                    .padding(.top, topInset + 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if panelOpen {
                InspectorContent(wallpaper: wallpaper,
                                 presentation: .init(player: player, close: { togglePanel() }))
                    .frame(width: 344)
                    .frame(maxHeight: .infinity)
                    .containerShape(.rect(cornerRadius: FloatingInspector.radius))
                    .glassEffect(.regular, in: .rect(cornerRadius: FloatingInspector.radius))
                    .padding(.top, topInset + 16)
                    .padding(.bottom, bottomInset + 16)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .onContinuousHover { _ in poke() }
        .onAppear { poke() }
    }

    private var subtitle: String {
        let a = store.adjustments(for: wallpaper.id)
        var parts = ["Anteprima"]
        if a.isStill { parts.append("Fermo immagine") }
        if a.filter != .none { parts.append(a.filter.label) }
        if a.speed != 1, !a.isStill, !wallpaper.isImage { parts.append(String(format: "%.2g×", a.speed).replacingOccurrences(of: ".", with: ",")) }
        parts.append("Esc per uscire")
        return parts.joined(separator: " · ")
    }

    private var controls: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Image(systemName: "xmark").fontWeight(.semibold).frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("Chiudi l'anteprima (Esc)")

                VStack(alignment: .leading, spacing: 1) {
                    Text(store.name(wallpaper)).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .glassEffect(.regular, in: .capsule)

                if !player.isStatic {
                    Button {
                        playing.toggle()
                        playing ? player.play() : player.pause()
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 20, height: 20)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                }

                Button(action: togglePanel) {
                    Image(systemName: "slider.horizontal.3").frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help(panelOpen ? "Nascondi le regolazioni" : "Regola filtri, inquadratura e movimento")

                Button(action: onApply) {
                    Text("Applica").fontWeight(.semibold).padding(.horizontal, 6)
                }
                .buttonStyle(.glassProminent)
                .disabled(!store.canApply)
                .help(store.canApply ? "Usa questo sfondo" : "Disponibile nella versione completa")
            }
            .controlSize(.extraLarge)
        }
        .onHover { overControls = $0; poke() }
    }

    private func togglePanel() {
        withAnimation(.smooth(duration: 0.35)) { panelOpen.toggle() }
    }

    private func poke() {
        if !controlsVisible { withAnimation(.smooth(duration: 0.3)) { controlsVisible = true } }
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !overControls else { return }
            withAnimation(.smooth(duration: 0.4)) { controlsVisible = false }
        }
    }
}
