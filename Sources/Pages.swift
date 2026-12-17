import AppKit
import SwiftUI

// MARK: - Desktop / lock screen status

struct ScreenStatusView: View {
    enum Kind { case desktop, lockScreen }
    @Environment(LibraryStore.self) private var store
    let kind: Kind
    @Bindable private var prefs = Preferences.shared

    private var wallpaper: Wallpaper? { store.wallpaper(kind == .desktop ? store.desktopID : store.lockID) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let w = wallpaper {
                    Color.black
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay {
                            if let cg = store.poster(w.id) {
                                Image(decorative: cg, scale: 1).resizable().scaledToFill()
                            }
                        }
                        .clipShape(.rect(cornerRadius: 22, style: .continuous))
                        .overlay(alignment: .bottomLeading) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind == .desktop ? "SULLA SCRIVANIA" : "SUL BLOCCO SCHERMO")
                                    .font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                                Text(store.name(w)).font(.title2.weight(.semibold))
                            }
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .glassEffect(.regular, in: .rect(cornerRadius: 20))
                            .padding(18)
                        }
                        .frame(maxWidth: 820)

                    if kind == .desktop { desktopControls } else { lockControls(w) }
                } else {
                    ContentUnavailableView("Nessuno sfondo", systemImage: kind == .desktop ? "display" : "lock",
                                           description: Text("Scegli uno sfondo dalla libreria e premi Applica."))
                        .frame(maxWidth: .infinity, minHeight: 360)
                }
            }
            .padding(28)
        }
    }

    private var desktopControls: some View {
        Form {
            Section("Riproduzione") {
                Toggle("In pausa", isOn: Binding(get: { store.paused }, set: { store.paused = $0 }))
                Toggle("Metti in pausa quando le finestre coprono la scrivania", isOn: $prefs.pauseWhenCovered)
                Toggle("Metti in pausa quando il Mac è a batteria", isOn: $prefs.pauseOnBattery)
                Toggle("Limita la scrivania a 30 fps", isOn: $prefs.limit30)
            }
            Section {
                SettingsLink { Text("Tutte le impostazioni…") }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(maxWidth: 820)
    }

    private func lockControls(_ w: Wallpaper) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let job = store.converter.job("variant-\(w.key)"), job.state == .running || job.state == .queued {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Preparo la versione per il blocco schermo…").font(.callout)
                    ProgressView(value: job.fraction)
                }
                .frame(maxWidth: 420)
            }
            Text("Il blocco schermo usa lo sfondo animato di macOS: si muove quando blocchi il Mac e rallenta fino a fermarsi quando entri. Filtri, inquadratura e loop vengono inclusi nel video.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 620, alignment: .leading)
            if let d = store.current, d.id != w.id {
                Button("Usa lo stesso sfondo della scrivania") { store.apply(d, to: .lockScreen) }
                    .buttonStyle(.glass)
            }
        }
    }
}

// MARK: - Import

struct ImportView: View {
    @Environment(LibraryStore.self) private var store
    @State private var picking = false

    var body: some View {
        @Bindable var store = store
        let wallspaceCount = ((try? FileManager.default.contentsOfDirectory(atPath: wallspaceDir.path)) ?? [])
            .filter { $0.hasSuffix(".mp4") }.count
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 18) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 34, weight: .regular))
                        .foregroundStyle(.tint)
                        .frame(width: 64, height: 64)
                        .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sfondi da Wallspace").font(.title2.weight(.semibold))
                        Text("\(wallspaceCount) video scaricati in Wallspace · \(store.wallpapers.count) nella libreria")
                            .foregroundStyle(.secondary)
                        Text("Ogni video viene preparato anche per il blocco schermo: circa un minuto ciascuno.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Form {
                    Toggle("Importa automaticamente i nuovi download", isOn: $store.autoImport)
                    HStack {
                        Button("Importa ora") { store.importNow() }
                            .buttonStyle(.glassProminent)
                            .disabled(store.converter.isBusy)
                        Button("Aggiungi video o immagini tuoi…") { picking = true }
                            .buttonStyle(.glass)
                    }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(maxWidth: 720)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Conversioni").font(.headline)
                        Spacer()
                        if store.converter.jobs.contains(where: { $0.state == .done }) {
                            Button("Togli completate") { store.converter.clearFinished() }
                                .buttonStyle(.borderless)
                        }
                    }
                    if store.converter.jobs.isEmpty {
                        Text("Nessuna conversione in corso.")
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(store.converter.jobs) { job in
                                JobRow(job: job)
                                if job.id != store.converter.jobs.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 14)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
                    }
                }
                .frame(maxWidth: 720)
            }
            .padding(28)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.movie, .image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let granted = urls.filter { $0.startAccessingSecurityScopedResource() }
                store.addFiles(urls)
                granted.forEach { $0.stopAccessingSecurityScopedResource() }
            }
        }
    }
}

struct JobRow: View {
    let job: Converter.Job

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch job.state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case .running: ProgressView().controlSize(.small)
                case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
                }
            }
            .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.title).lineLimit(1)
                switch job.state {
                case .running: ProgressView(value: job.fraction).controlSize(.small)
                case .queued: Text("In coda").font(.caption).foregroundStyle(.secondary)
                case .done: Text("Pronto").font(.caption).foregroundStyle(.secondary)
                case .failed(let msg): Text(msg).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if job.state == .running {
                Text("\(Int(job.fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 10)
    }
}

// MARK: - Storage

struct StorageRow: Identifiable {
    let id: String
    let wallpaper: Wallpaper
    let original: Int64
    let converted: Int64
    var total: Int64 { original + converted }
}

struct StorageView: View {
    @Environment(LibraryStore.self) private var store
    @State private var rows: [StorageRow] = []
    @State private var freeSpace: Int64 = 0
    @State private var trashing: Wallpaper?
    @State private var sortOrder = [KeyPathComparator(\StorageRow.total, order: .reverse)]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 28) {
                stat("Usato da LiveDesk", rows.reduce(Int64(0)) { $0 + $1.total }.sizeLabel)
                stat("Versioni per il blocco schermo", rows.reduce(Int64(0)) { $0 + $1.converted }.sizeLabel)
                stat("Spazio libero sul disco", freeSpace.sizeLabel)
            }
            Table(rows.sorted(using: sortOrder), sortOrder: $sortOrder) {
                TableColumn("Sfondo") { r in Text(store.name(r.wallpaper)) }
                TableColumn("Originale", value: \.original) { r in Text(r.original.sizeLabel).monospacedDigit() }
                    .width(110)
                TableColumn("Blocco schermo", value: \.converted) { r in Text(r.converted.sizeLabel).monospacedDigit() }
                    .width(120)
                TableColumn("Totale", value: \.total) { r in Text(r.total.sizeLabel).monospacedDigit() }
                    .width(100)
                TableColumn("") { r in
                    Button {
                        trashing = r.wallpaper
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Sposta nel Cestino")
                }
                .width(40)
            }
            .clipShape(.rect(cornerRadius: 14))
            Text("Gli originali di Wallspace sono collegati, non copiati: finché restano anche in Wallspace non occupano spazio in più.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .task(id: store.wallpapers.count) { scan() }
        .confirmationDialog("Spostare “\(trashing.map { store.name($0) } ?? "")” nel Cestino?",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } })) {
            Button("Sposta nel Cestino", role: .destructive) {
                if let w = trashing { store.remove(w) }
                trashing = nil
            }
        } message: {
            Text("Verranno spostati nel Cestino il video e le sue versioni per il blocco schermo.")
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func scan() {
        let fm = FileManager.default
        func size(_ url: URL) -> Int64 {
            (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        let videos = baseDir.appendingPathComponent("videos")
        let variants = (try? JSONSerialization.jsonObject(with: Data(contentsOf: baseDir.appendingPathComponent("variants.json")))) as? [String: [String: Any]] ?? [:]
        rows = store.wallpapers.map { w in
            var converted = size(videos.appendingPathComponent("\(w.id).mov"))
            for (vid, v) in variants where v["key"] as? String == w.key {
                converted += size(videos.appendingPathComponent("\(vid).mov"))
            }
            return StorageRow(id: w.id, wallpaper: w, original: size(w.url), converted: converted)
        }
        let attrs = try? fm.attributesOfFileSystem(forPath: baseDir.path)
        freeSpace = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }
}
