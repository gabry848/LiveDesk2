import AppKit
import SwiftUI

/// The menu bar panel, in the style of Control Center.
struct MenuBarPanel: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var player = LoopingPlayer()
    @Bindable private var prefs = Preferences.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 14) {
            nowPlaying

            HStack {
                Text("Libreria").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("Mostra tutto") { openMain(.all) }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
            }
            .padding(.horizontal, 2)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(store.panelItems) { w in
                    Button {
                        store.quickApply(w)
                        load()
                    } label: {
                        Color.black
                            .aspectRatio(16 / 10, contentMode: .fit)
                            .overlay {
                                if let cg = store.poster(w.id) {
                                    Image(decorative: cg, scale: 1).resizable().scaledToFill()
                                }
                            }
                            .clipShape(.rect(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(w.id == store.desktopID ? Color.accentColor : .clear, lineWidth: 2.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(store.name(w))
                }
            }

            HStack(spacing: 8) {
                Tile(title: "Blocco", subtitle: store.syncLock ? "Sincronizzato" : "Separato",
                     symbol: "lock.fill", isOn: $store.syncLock)
                Tile(title: "Rotazione",
                     subtitle: prefs.scheduleMode != .none ? "Orari attivi" : (store.rotationEnabled ? "Ogni \(store.rotationMinutes) min" : "Spenta"),
                     symbol: "shuffle", isOn: $store.rotationEnabled)
                Tile(title: "Risparmio", subtitle: prefs.pauseOnBattery ? "A batteria" : "Spento",
                     symbol: "bolt.fill", isOn: $prefs.pauseOnBattery)
            }

            Divider()

            HStack(spacing: 14) {
                Button("Apri LiveDesk…") { openMain(nil) }
                    .buttonStyle(.borderless)
                    .fontWeight(.medium)
                Spacer()
                SettingsLink { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Impostazioni")
                    .simultaneousGesture(TapGesture().onEnded { NSApp.activate() })
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .buttonStyle(.borderless)
                    .help("Esci da LiveDesk")
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
        }
        .padding(14)
        .frame(width: 344)
        .onAppear(perform: load)
        .onDisappear { player.stop() }
        .onChange(of: store.desktopID) { _, _ in load() }
    }

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.black
                .frame(width: 316, height: 178)
                .overlay {
                    if let w = store.current {
                        ZStack {
                            if let cg = store.poster(w.id) {
                                Image(decorative: cg, scale: 1).resizable().scaledToFill()
                            }
                            PlayerView(player, adjustments: store.appliedDesktopAdjustments ?? Adjustments())
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topLeading) {
                    Text(store.paused ? "IN PAUSA" : "SULLA SCRIVANIA")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .glassEffect(.regular, in: .capsule)
                        .padding(8)
                }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.current.map { store.name($0) } ?? "Nessuno sfondo")
                        .font(.headline)
                        .lineLimit(1)
                    Text(store.lockID == store.desktopID ? "Scrivania e blocco schermo" : "Solo scrivania")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        transport("backward.fill", "Sfondo precedente") { store.step(-1) }
                        transport(store.paused ? "play.fill" : "pause.fill", store.paused ? "Riprendi" : "Metti in pausa") {
                            store.paused.toggle()
                            store.paused ? player.pause() : player.play()
                        }
                        transport("forward.fill", "Sfondo successivo") { store.step(1) }
                    }
                }
            }
        }
    }

    private func transport(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 18, height: 18)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help(help)
    }

    private func load() {
        guard let w = store.current else { player.stop(); return }
        player.load(w, adjustments: store.appliedDesktopAdjustments ?? Adjustments(), autoplay: !store.paused)
    }

    private func openMain(_ page: SidebarItem?) {
        if let page { store.sidebar = page }
        openWindow(id: "main")
        NSApp.activate()
    }
}

/// A Control Center–style toggle module.
struct Tile: View {
    let title: String
    let subtitle: String
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.smooth(duration: 0.2)) { isOn.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isOn ? .white : .primary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(isOn ? Color.accentColor : Color.primary.opacity(0.1)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.primary.opacity(0.06), in: .rect(cornerRadius: 14, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
