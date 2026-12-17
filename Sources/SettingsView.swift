import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Generale", systemImage: "gearshape") { GeneralSettings() }
            Tab("Riproduzione", systemImage: "play.rectangle") { PlaybackSettings() }
            Tab("Schermi", systemImage: "display.2") { ScreensSettings() }
            Tab("Rotazione e orari", systemImage: "clock.arrow.2.circlepath") { RotationSettings() }
            Tab("Libreria", systemImage: "books.vertical") { LibrarySettings() }
        }
        .frame(width: 580)
        .frame(minHeight: 420)
    }
}

/// A menu picker listing the library.
struct WallpaperPicker: View {
    @Environment(LibraryStore.self) private var store
    let title: String
    @Binding var selection: String?
    var noneLabel = "Nessuno"

    var body: some View {
        Picker(title, selection: $selection) {
            Text(noneLabel).tag(String?.none)
            Divider()
            ForEach(store.wallpapers.sorted { store.name($0).localizedStandardCompare(store.name($1)) == .orderedAscending }) { w in
                Text(store.name(w)).tag(Optional(w.id))
            }
        }
    }
}

// MARK: - General

struct GeneralSettings: View {
    @Environment(LibraryStore.self) private var store
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Toggle("Apri LiveDesk al login", isOn: Binding(get: { prefs.launchAtLogin },
                                                               set: { prefs.launchAtLogin = $0 }))
                if prefs.loginNeedsApproval {
                    HStack {
                        Text("Da approvare in Impostazioni di Sistema → Elementi login.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Apri") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                if let err = prefs.loginError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
                Toggle("Mostra l'icona nel Dock", isOn: $prefs.showInDock)
            } footer: {
                Text("Al login LiveDesk parte nella barra dei menu, senza aprire la finestra.")
            }
            Section("Barra dei menu") {
                Toggle("Gli sfondi scelti dalla barra dei menu vanno anche sul blocco schermo", isOn: $store.syncLock)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Playback

struct PlaybackSettings: View {
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Form {
            Section {
                Toggle("Riproduci dentro lo sfondo di sistema", isOn: $prefs.systemEngine)
                    .disabled(!SystemWallpaper.isInstalled)
            } header: {
                Text("Motore")
            } footer: {
                Text("Come Wallspace: il video diventa lo sfondo di macOS, quindi segue senza scatti lo swipe tra le scrivanie, Mission Control e il blocco schermo, dove valgono anche filtri e inquadratura senza conversioni. Usa un'interfaccia non documentata di macOS: se dopo un aggiornamento lo sfondo resta nero, spegni questa opzione e LiveDesk torna alle sue finestre.")
            }
            Section("Metti in pausa quando") {
                Toggle("Le finestre coprono la scrivania", isOn: $prefs.pauseWhenCovered)
                Toggle("Un'app è a schermo intero", isOn: $prefs.pauseFullscreen)
                Toggle("Risparmio energetico è attivo", isOn: $prefs.pauseLowPowerMode)
                Toggle("Il Mac è a batteria", isOn: $prefs.pauseOnBattery)
                Toggle(isOn: $prefs.pauseLowBattery) {
                    Picker("La batteria è sotto il", selection: $prefs.lowBatteryThreshold) {
                        ForEach([10, 20, 30, 40, 50], id: \.self) { Text("\($0)%").tag($0) }
                    }
                    .disabled(!prefs.pauseLowBattery || prefs.pauseOnBattery)
                }
            }
            Section {
                Toggle("Limita la scrivania a 30 fps", isOn: $prefs.limit30)
            } header: {
                Text("Qualità")
            } footer: {
                Text("Per i video a più di 30 fps LiveDesk prepara una copia a 30 fps in pochi secondi: metà fotogrammi da decodificare, meno consumo. I video a 30 fps o meno restano come sono.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Screens

struct ScreensSettings: View {
    @Environment(LibraryStore.self) private var store
    @Bindable private var prefs = Preferences.shared
    @State private var screens = NSScreen.screens

    var body: some View {
        Form {
            Section {
                Toggle("Stesso sfondo su tutti gli schermi", isOn: $prefs.sameOnAllScreens)
            } footer: {
                Text(screens.count == 1
                     ? "Ora è collegato uno schermo. Le scelte per gli altri schermi valgono quando li colleghi."
                     : "Schermi collegati: \(screens.count).")
            }
            if !prefs.sameOnAllScreens {
                Section("Sfondo per schermo") {
                    ForEach(screens, id: \.uuid) { screen in
                        WallpaperPicker(title: screen.localizedName,
                                        selection: Binding(get: { store.screenWallpapers[screen.uuid] },
                                                           set: { id in store.setScreen(screen.uuid, to: store.wallpaper(id)) }),
                                        noneLabel: "Come lo sfondo principale")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = NSScreen.screens
        }
    }
}

// MARK: - Rotation and schedule

struct RotationSettings: View {
    @Environment(LibraryStore.self) private var store
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Toggle("Cambia sfondo automaticamente", isOn: $store.rotationEnabled)
                    .disabled(prefs.scheduleMode != .none)
                Picker("Ogni", selection: $store.rotationMinutes) {
                    ForEach([5, 10, 15, 30, 60, 120, 240], id: \.self) { m in
                        Text(m < 60 ? "\(m) minuti" : (m == 60 ? "1 ora" : "\(m / 60) ore")).tag(m)
                    }
                }
                Picker("Tra", selection: $prefs.rotationSource) {
                    Text("Tutta la libreria").tag(RotationSource.all)
                    Text("Preferiti").tag(RotationSource.favorites)
                    if !store.collections.isEmpty { Divider() }
                    ForEach(store.collections) { c in
                        Text(c.name).tag(RotationSource.collection(c.id))
                    }
                }
                Toggle("Ordine casuale", isOn: $prefs.rotationShuffle)
            } header: {
                Text("Rotazione")
            } footer: {
                if prefs.scheduleMode != .none {
                    Text("La rotazione è sospesa mentre gli orari sono attivi.")
                }
            }

            Section {
                Picker("Cambia in base a", selection: $prefs.scheduleMode) {
                    ForEach(ScheduleMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                switch prefs.scheduleMode {
                case .none:
                    EmptyView()
                case .timeOfDay:
                    HStack {
                        hourPicker("Di giorno, dalle", $prefs.dayStartHour)
                        WallpaperPicker(title: "", selection: $prefs.dayWallpaper)
                            .labelsHidden()
                    }
                    HStack {
                        hourPicker("Di sera, dalle", $prefs.nightStartHour)
                        WallpaperPicker(title: "", selection: $prefs.nightWallpaper)
                            .labelsHidden()
                    }
                case .appearance:
                    WallpaperPicker(title: "Aspetto chiaro", selection: $prefs.lightWallpaper)
                    WallpaperPicker(title: "Aspetto scuro", selection: $prefs.darkWallpaper)
                }
            } header: {
                Text("Orari")
            } footer: {
                if let id = store.scheduledWallpaperID, let w = store.wallpaper(id) {
                    Text("Adesso: \(store.name(w)).")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func hourPicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
        }
        .fixedSize()
    }
}

// MARK: - Library

struct LibrarySettings: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store
        Form {
            Section("Wallspace") {
                Toggle("Importa automaticamente i nuovi download", isOn: $store.autoImport)
                HStack {
                    Text("Importa adesso i video scaricati")
                    Spacer()
                    Button("Importa") { store.importNow() }
                        .disabled(store.converter.isBusy)
                }
            }
            Section("Dati") {
                LabeledContent("Cartella", value: baseDir.path.replacingOccurrences(
                    of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                HStack {
                    Button("Mostra nel Finder") { NSWorkspace.shared.open(baseDir) }
                    Button("Gestisci lo spazio…") {
                        store.sidebar = .storage
                        store.openMainWindow?()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
