import AppIntents
import Foundation

// Actions for Shortcuts and Siri.

struct WallpaperEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Sfondo"
    static var defaultQuery = WallpaperQuery()

    var id: String
    var title: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct WallpaperQuery: EntityStringQuery {
    @MainActor
    private func all() -> [WallpaperEntity] {
        let store = LibraryStore.shared
        return store.wallpapers
            .map { WallpaperEntity(id: $0.id, title: store.name($0)) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func entities(for identifiers: [String]) async throws -> [WallpaperEntity] {
        await MainActor.run { all().filter { identifiers.contains($0.id) } }
    }

    func entities(matching string: String) async throws -> [WallpaperEntity] {
        await MainActor.run { all().filter { $0.title.localizedCaseInsensitiveContains(string) } }
    }

    func suggestedEntities() async throws -> [WallpaperEntity] {
        await MainActor.run { all() }
    }
}

enum WallpaperTarget: String, AppEnum {
    case both, desktop, lockScreen

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Dove"
    static var caseDisplayRepresentations: [WallpaperTarget: DisplayRepresentation] = [
        .both: "Scrivania e blocco schermo",
        .desktop: "Solo scrivania",
        .lockScreen: "Solo blocco schermo",
    ]

    var applyTarget: ApplyTarget {
        switch self {
        case .both: return .both
        case .desktop: return .desktop
        case .lockScreen: return .lockScreen
        }
    }
}

struct SetWallpaperIntent: AppIntent {
    static var title: LocalizedStringResource = "Imposta sfondo"
    static var description = IntentDescription("Mette uno sfondo di LiveDesk sulla scrivania, sul blocco schermo o su entrambi.")

    @Parameter(title: "Sfondo") var wallpaper: WallpaperEntity
    @Parameter(title: "Dove", default: .both) var target: WallpaperTarget

    static var parameterSummary: some ParameterSummary {
        Summary("Imposta \(\.$wallpaper) su \(\.$target)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = await MainActor.run { () -> String? in
            let store = LibraryStore.shared
            guard let w = store.wallpaper(wallpaper.id) else { return nil }
            store.apply(w, to: target.applyTarget)
            return store.name(w)
        }
        guard let name else { return .result(dialog: "Non trovo questo sfondo in LiveDesk.") }
        return .result(dialog: "Ho impostato \(name).")
    }
}

struct NextWallpaperIntent: AppIntent {
    static var title: LocalizedStringResource = "Sfondo successivo"
    static var description = IntentDescription("Passa allo sfondo successivo della rotazione.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = await MainActor.run { () -> String in
            let store = LibraryStore.shared
            store.step(1)
            return store.current.map { store.name($0) } ?? ""
        }
        return .result(dialog: "Ora c'è \(name).")
    }
}

struct PreviousWallpaperIntent: AppIntent {
    static var title: LocalizedStringResource = "Sfondo precedente"
    static var description = IntentDescription("Torna allo sfondo precedente della rotazione.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = await MainActor.run { () -> String in
            let store = LibraryStore.shared
            store.step(-1)
            return store.current.map { store.name($0) } ?? ""
        }
        return .result(dialog: "Ora c'è \(name).")
    }
}

struct PauseWallpaperIntent: AppIntent {
    static var title: LocalizedStringResource = "Metti in pausa lo sfondo"
    static var description = IntentDescription("Mette in pausa o riprende lo sfondo animato sulla scrivania.")

    @Parameter(title: "In pausa", default: true) var paused: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Sfondo in pausa: \(\.$paused)")
    }

    func perform() async throws -> some IntentResult {
        await MainActor.run { LibraryStore.shared.paused = paused }
        return .result()
    }
}

struct LiveDeskShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NextWallpaperIntent(),
                    phrases: ["Sfondo successivo con \(.applicationName)",
                              "Cambia sfondo con \(.applicationName)"],
                    shortTitle: "Sfondo successivo", systemImageName: "forward.fill")
        AppShortcut(intent: PreviousWallpaperIntent(),
                    phrases: ["Sfondo precedente con \(.applicationName)"],
                    shortTitle: "Sfondo precedente", systemImageName: "backward.fill")
        AppShortcut(intent: SetWallpaperIntent(),
                    phrases: ["Imposta sfondo con \(.applicationName)"],
                    shortTitle: "Imposta sfondo", systemImageName: "photo.on.rectangle")
        AppShortcut(intent: PauseWallpaperIntent(),
                    phrases: ["Metti in pausa lo sfondo con \(.applicationName)"],
                    shortTitle: "Pausa sfondo", systemImageName: "pause.fill")
    }
}
