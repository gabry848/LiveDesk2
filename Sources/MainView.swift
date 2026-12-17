import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct LiveDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = LibraryStore.shared

    var body: some Scene {
        Window("LiveDesk", id: "main") {
            MainView()
                .environment(store)
                .frame(minWidth: 1000, minHeight: 640)
                .task { await store.load() }
        }
        .defaultSize(width: 1280, height: 820)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .environment(store)
        }

        MenuBarExtra {
            MenuBarPanel()
                .environment(store)
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // The desktop keeps playing after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Dock icon or a second launch: bring the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { LibraryStore.shared.openMainWindow?() } }
        return true
    }

    /// True when macOS opened the app at login (no window then, only the menu bar).
    @MainActor static var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == AEEventID(kAEOpenApplication),
           event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem) {
            MainActor.assumeIsolated { AppDelegate.launchedAtLogin = true }
        }
        if CommandLine.arguments.contains("--hidden") {
            MainActor.assumeIsolated { AppDelegate.launchedAtLogin = true }
        }
        MainActor.assumeIsolated { Preferences.shared.applyActivationPolicy() }
    }

    /// Started at login: play the wallpaper without opening the window.
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { Preferences.shared.migrateLegacyLoginItem() }
        guard MainActor.assumeIsolated({ AppDelegate.launchedAtLogin }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            for w in NSApp.windows where w.level == .normal && !(w is DesktopWindow) && w.isVisible {
                w.close()
            }
        }
    }
}

/// The menu bar icon. It is always on screen, so it also hands the app a way
/// to open the main window from outside SwiftUI (Dock clicks, relaunches).
struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @MainActor static var launched = false

    var body: some View {
        Image(systemName: "play.rectangle.on.rectangle")
            .onAppear {
                LibraryStore.shared.openMainWindow = {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                // Normal launch: show the window. Login launch (--hidden): stay in the menu bar.
                if !MenuBarLabel.launched, !AppDelegate.launchedAtLogin {
                    MenuBarLabel.launched = true
                    let open = NSApp.windows.contains { $0.isVisible && $0.level == .normal && !($0 is DesktopWindow) }
                    if !open { openWindow(id: "main") }
                }
                MenuBarLabel.launched = true
                // Test hook: open Settings at launch.
                if ProcessInfo.processInfo.environment["LIVEDESK_SETTINGS"] != nil { openSettings() }
            }
    }
}

struct MainView: View {
    @Environment(LibraryStore.self) private var store
    @State private var importing = false

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            DetailView()
                // Content keeps scrolling under the floating panel's glass.
                .safeAreaPadding(.trailing, store.inspectorOpen && store.selected != nil ? 362 : 0)
                .overlay(alignment: .trailing) {
                    if store.inspectorOpen, let w = store.selected {
                        FloatingInspector(wallpaper: w)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .overlay(alignment: .bottom) {
                    if let toast = store.toast {
                        Label(toast, systemImage: "checkmark.circle.fill")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                            .glassEffect(.regular, in: .capsule)
                            .padding(.bottom, 22)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.35), value: store.inspectorOpen)
                .animation(.smooth(duration: 0.35), value: store.selection)
                .animation(.smooth(duration: 0.35), value: store.toast)
        }
        .searchable(text: $store.search, placement: .toolbar, prompt: "Cerca sfondi")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let granted = urls.filter { $0.startAccessingSecurityScopedResource() }
                store.addFiles(urls)
                granted.forEach { $0.stopAccessingSecurityScopedResource() }
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    importing = true
                } label: {
                    Label("Aggiungi video o immagini", systemImage: "plus")
                }
                .help("Aggiungi i tuoi video (.mp4, .mov) o immagini (JPG, PNG, HEIC)")
            }
            ToolbarItem {
                Menu {
                    Picker("Ordina per", selection: $store.sort) {
                        ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Ordina", systemImage: "arrow.up.arrow.down")
                }
            }
            ToolbarItem {
                Button {
                    if store.selection == nil { store.selection = store.currentID ?? store.wallpapers.first?.id }
                    store.inspectorOpen.toggle()
                } label: {
                    Label("Dettagli", systemImage: "sidebar.trailing")
                }
                .help(store.inspectorOpen ? "Nascondi i dettagli" : "Mostra i dettagli")
            }
        }
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @Environment(LibraryStore.self) private var store
    @State private var naming: NamingRequest?
    @State private var newName = ""

    struct NamingRequest: Identifiable {
        let id = UUID()
        var collection: UUID?
    }

    var body: some View {
        @Bindable var store = store
        List(selection: $store.sidebar) {
            Section("Libreria") {
                Label("Tutti gli sfondi", systemImage: "square.grid.2x2")
                    .badge(store.wallpapers.count)
                    .tag(SidebarItem.all)
                Label("Preferiti", systemImage: "star")
                    .badge(store.favorites.count)
                    .tag(SidebarItem.favorites)
                Label("Usati di recente", systemImage: "clock")
                    .tag(SidebarItem.recent)
            }
            Section("Collezioni") {
                ForEach(store.collections) { c in
                    Label(c.name, systemImage: "rectangle.stack")
                        .badge(c.members.count)
                        .tag(SidebarItem.collection(c.id))
                        .contextMenu {
                            Button("Rinomina…") { newName = c.name; naming = NamingRequest(collection: c.id) }
                            Button("Elimina collezione", role: .destructive) { store.deleteCollection(c.id) }
                        }
                }
                Button {
                    newName = ""
                    naming = NamingRequest(collection: nil)
                } label: {
                    Label("Nuova collezione", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Section("Schermi") {
                Label(NSScreen.main?.localizedName ?? "Display", systemImage: "display")
                    .tag(SidebarItem.display)
                Label("Blocco schermo", systemImage: "lock")
                    .tag(SidebarItem.lockScreen)
            }
            Section("Libreria video") {
                Label("Da Wallspace", systemImage: "square.and.arrow.down")
                    .badge(store.converter.activeJobs.count)
                    .tag(SidebarItem.wallspace)
                Label("Spazio", systemImage: "internaldrive")
                    .tag(SidebarItem.storage)
            }
        }
        .safeAreaInset(edge: .bottom) { StorageFooter() }
        .alert(naming?.collection == nil ? "Nuova collezione" : "Rinomina collezione",
               isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Nome", text: $newName)
            Button("Annulla", role: .cancel) { naming = nil }
            Button(naming?.collection == nil ? "Crea" : "Rinomina") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    if let id = naming?.collection {
                        store.renameCollection(id, to: name)
                    } else {
                        store.sidebar = .collection(store.newCollection(named: name))
                    }
                }
                naming = nil
            }
        }
    }
}

struct StorageFooter: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let jobs = store.converter.activeJobs
        VStack(alignment: .leading, spacing: 6) {
            if let job = jobs.first {
                Text(jobs.count == 1 ? "Preparo “\(job.title)”" : "Preparo \(jobs.count) video")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ProgressView(value: job.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                let total = store.info.values.reduce(Int64(0)) { $0 + $1.bytes }
                Text("Video originali: \(total.sizeLabel)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .animation(.default, value: jobs.count)
    }
}

// MARK: - Detail

struct DetailView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Group {
            switch store.sidebar ?? .all {
            case .all, .favorites, .collection:
                LibraryGrid()
            case .recent:
                if store.recent.isEmpty {
                    ContentUnavailableView("Nessuno sfondo recente", systemImage: "clock",
                                           description: Text("Gli sfondi che applichi compariranno qui."))
                } else {
                    LibraryGrid()
                }
            case .display:
                ScreenStatusView(kind: .desktop)
            case .lockScreen:
                ScreenStatusView(kind: .lockScreen)
            case .wallspace:
                ImportView()
            case .storage:
                StorageView()
            }
        }
        .background {
            // Ambient colour from the wallpaper in use, so the glass sidebar and
            // toolbar have something to refract.
            if let id = store.currentID, let cg = store.poster(id) {
                Image(decorative: cg, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 70)
                    .opacity(0.45)
                    .ignoresSafeArea()
                    .backgroundExtensionEffect()
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
    }

    private var title: String {
        switch store.sidebar ?? .all {
        case .all: return "Tutti gli sfondi"
        case .favorites: return "Preferiti"
        case .recent: return "Usati di recente"
        case .collection(let id): return store.collection(id)?.name ?? "Collezione"
        case .display: return NSScreen.main?.localizedName ?? "Display"
        case .lockScreen: return "Blocco schermo"
        case .wallspace: return "Da Wallspace"
        case .storage: return "Spazio"
        }
    }

    private var subtitle: String {
        switch store.sidebar ?? .all {
        case .all, .favorites, .recent, .collection: return "\(store.visible.count) sfondi"
        default: return ""
        }
    }
}

struct LibraryGrid: View {
    @Environment(LibraryStore.self) private var store
    @State private var dropTargeted = false
    private let columns = [GridItem(.adaptive(minimum: 200, maximum: 340), spacing: 18)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let current = store.current, store.search.isEmpty, store.sidebar == .all {
                    HeroView(wallpaper: current)
                }
                if store.visible.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                        ForEach(store.visible) { w in
                            CardView(wallpaper: w)
                        }
                    }
                    .padding(.horizontal, 22)
                }
            }
            .padding(.bottom, 28)
        }
        .dropDestination(for: URL.self) { urls, _ in
            store.addFiles(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .overlay(Label("Rilascia per aggiungere video e immagini", systemImage: "plus.circle.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .glassEffect(.regular, in: .capsule))
                    .padding(14)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        switch store.sidebar ?? .all {
        case .favorites:
            ContentUnavailableView("Nessun preferito", systemImage: "star",
                                   description: Text("Premi la stella su uno sfondo per aggiungerlo qui."))
        case .collection:
            ContentUnavailableView("Collezione vuota", systemImage: "rectangle.stack",
                                   description: Text("Clic destro su uno sfondo → Aggiungi alla collezione."))
        default:
            ContentUnavailableView.search(text: store.search)
        }
    }
}

// MARK: - Hero (wallpaper on the desktop)

struct HeroView: View {
    @Environment(LibraryStore.self) private var store
    let wallpaper: Wallpaper
    @State private var player = LoopingPlayer()
    private var paused: Bool { store.paused }

    var body: some View {
        let a = store.appliedDesktopAdjustments ?? Adjustments()
        ZStack(alignment: .bottomLeading) {
            // The still extends under the glass sidebar; the live video sits on top.
            Color.black
                .frame(height: 300)
                .overlay {
                    if let cg = store.poster(wallpaper.id) {
                        Image(decorative: cg, scale: 1).resizable().scaledToFill()
                    }
                }
                .clipped()
                .backgroundExtensionEffect()

            PlayerView(player, adjustments: a)
                .frame(height: 300)
                .allowsHitTesting(false)

            LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
                .frame(height: 300)
                .allowsHitTesting(false)

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(paused ? "IN PAUSA" : "SULLA SCRIVANIA")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                        Text(store.name(wallpaper))
                            .font(.title3.weight(.semibold))
                        Text(store.lockID == wallpaper.id ? "Anche sul blocco schermo" : "Solo scrivania")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 16)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))

                    Button {
                        store.paused.toggle()
                        store.paused ? player.pause() : player.play()
                    } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .font(.title3)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .help(paused ? "Riprendi lo sfondo" : "Metti in pausa lo sfondo")
                }
            }
            .padding(22)
        }
        .frame(height: 300)
        .onAppear {
            player.load(wallpaper, adjustments: a, autoplay: !paused)
        }
        .onDisappear { player.stop() }
        .onChange(of: wallpaper.id) { _, _ in
            player.load(wallpaper, adjustments: store.appliedDesktopAdjustments ?? Adjustments(), autoplay: !paused)
        }
    }
}

// MARK: - Card

struct CardView: View {
    @Environment(LibraryStore.self) private var store
    let wallpaper: Wallpaper
    @State private var hovering = false
    @State private var preview: LoopingPlayer?
    @State private var hoverTask: Task<Void, Never>?
    @State private var confirmTrash = false

    private var selected: Bool { store.selection == wallpaper.id }
    private var favorite: Bool { store.favorites.contains(wallpaper.id) }
    private var onDesktop: Bool { store.desktopID == wallpaper.id }
    private var onLock: Bool { store.lockID == wallpaper.id }

    var body: some View {
        let a = store.adjustments(for: wallpaper.id)
        VStack(alignment: .leading, spacing: 9) {
            // Width comes from the grid cell; the image only fills it.
            Color.clear
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay {
                    ZStack {
                        if let cg = store.poster(wallpaper.id) {
                            Image(decorative: cg, scale: 1).resizable().scaledToFill()
                        } else {
                            Rectangle().fill(.quaternary)
                        }
                        if let preview {
                            PlayerView(preview, adjustments: a)
                                .transition(.opacity)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
                }
                .overlay(alignment: .topLeading) {
                    if favorite || hovering {
                        Button {
                            store.toggleFavorite(wallpaper.id)
                        } label: {
                            Image(systemName: favorite ? "star.fill" : "star")
                                .foregroundStyle(favorite ? .yellow : .primary)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .padding(8)
                        .help(favorite ? "Togli dai preferiti" : "Aggiungi ai preferiti")
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if wallpaper.aerialReady == false, !SystemWallpaper.isActive {
                        Image(systemName: "hourglass")
                            .font(.caption.weight(.semibold))
                            .padding(7)
                            .glassEffect(.regular, in: .circle)
                            .padding(8)
                            .help("In preparazione per il blocco schermo")
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if onDesktop || onLock {
                        Label(onDesktop && onLock ? "In uso" : onDesktop ? "Scrivania" : "Blocco",
                              systemImage: onDesktop ? "display" : "lock.fill")
                            .labelStyle(.titleAndIcon)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .glassEffect(.regular.tint(.accentColor), in: .capsule)
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(wallpaper.isImage ? "Immagine" : a.isStill ? "Fermo" : store.effectiveDuration(wallpaper).durationLabel)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: .capsule)
                        .padding(8)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(store.name(wallpaper))
                    .font(.headline)
                    .lineLimit(1)
                if let vi = store.info[wallpaper.id] {
                    Text(wallpaper.isImage ? "\(vi.resolutionLabel) · immagine · \(vi.bytes.sizeLabel)"
                         : "\(vi.resolutionLabel) · \(Int(vi.fps.rounded())) fps · \(vi.bytes.sizeLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)
        }
        .contentShape(.rect)
        .onTapGesture(count: 2) {
            FullScreenPreview.shared.show(wallpaper, store: store, target: .both)
        }
        .onTapGesture {
            store.selection = wallpaper.id
            store.inspectorOpen = true
        }
        .onHover { h in
            hovering = h
            hoverTask?.cancel()
            if h, !wallpaper.isImage {
                hoverTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, hovering else { return }
                    let p = LoopingPlayer()
                    p.load(wallpaper, adjustments: store.adjustments(for: wallpaper.id))
                    withAnimation(.easeOut(duration: 0.25)) { preview = p }
                }
            } else {
                preview?.stop()
                withAnimation(.easeOut(duration: 0.2)) { preview = nil }
            }
        }
        .contextMenu {
            Button("Applica alla scrivania e al blocco schermo") { store.apply(wallpaper, to: .both) }
            Button("Applica solo alla scrivania") { store.apply(wallpaper, to: .desktop) }
            Button("Applica solo al blocco schermo") { store.apply(wallpaper, to: .lockScreen) }
            Button("Anteprima a schermo intero") { FullScreenPreview.shared.show(wallpaper, store: store, target: .both) }
            Divider()
            Button(favorite ? "Togli dai preferiti" : "Aggiungi ai preferiti") { store.toggleFavorite(wallpaper.id) }
            Menu("Aggiungi alla collezione") {
                ForEach(store.collections) { c in
                    Toggle(c.name, isOn: Binding(get: { c.members.contains(wallpaper.id) },
                                                 set: { _ in store.toggle(wallpaper.id, in: c.id) }))
                }
                if !store.collections.isEmpty { Divider() }
                Button("Nuova collezione con questo sfondo") {
                    store.newCollection(named: "Collezione \(store.collections.count + 1)", with: [wallpaper.id])
                }
            }
            Divider()
            Button("Mostra nel Finder") { NSWorkspace.shared.activateFileViewerSelecting([wallpaper.url]) }
            Button("Sposta nel Cestino…", role: .destructive) { confirmTrash = true }
        }
        .confirmationDialog("Spostare “\(store.name(wallpaper))” nel Cestino?", isPresented: $confirmTrash) {
            Button("Sposta nel Cestino", role: .destructive) { store.remove(wallpaper) }
        } message: {
            Text(wallpaper.isImage ? "L'immagine verrà spostata nel Cestino."
                 : "Verranno spostati nel Cestino il video e le sue versioni per il blocco schermo. Non verrà più importato da Wallspace.")
        }
    }
}
