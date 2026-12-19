import SwiftData
import SwiftUI

@main
struct TuneApp: App {
    private let container: ModelContainer
    @State private var player = PlayerEngine.shared
    @State private var importer = LibraryImporter()
    @State private var router = Router()
    @State private var screenBackgrounds = ScreenBackgroundCenter()
    @State private var extensions = ExtensionStore.shared
    @State private var downloads = DownloadManager.shared
    @State private var toasts = ToastCenter()
    @State private var downloadCoordinator = DownloadCoordinator()
    @State private var pickle = PickleSyncCenter.shared
    @AppStorage(SettingsKey.theme) private var theme: ThemeOption = .system
    @AppStorage(SettingsKey.accent) private var accent: AccentOption = .pink
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppGroup.migrateFallbackIfNeeded()
        do {
            container = try ModelContainer(
                for: Track.self, Album.self, Artist.self, Playlist.self, PlaylistEntry.self, PlayEvent.self, LyricsCache.self,
                WishItem.self
            )
        } catch {
            // 저장소가 깨졌으면 새로 만든다.
            let config = ModelConfiguration(isStoredInMemoryOnly: false)
            try? FileManager.default.removeItem(at: config.url)
            container = try! ModelContainer(
                for: Track.self, Album.self, Artist.self, Playlist.self, PlaylistEntry.self, PlayEvent.self, LyricsCache.self,
                WishItem.self
            )
        }
        PlayerEngine.shared.attach(context: container.mainContext)
        PlaybackCommandRouter.handler = { command in
            PlayerEngine.shared.handle(command)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(player)
                .environment(importer)
                .environment(router)
                .environment(screenBackgrounds)
                .environment(extensions)
                .environment(downloads)
                .environment(toasts)
                .environment(ActivityCenter.shared)
                .environment(downloadCoordinator)
                .environment(pickle)
                .fontDesign(.rounded)
                .preferredColorScheme(theme.colorScheme)
                .onOpenURL { url in
                    if url.scheme == "tune" {
                        router.showPlayer = true
                    } else if url.isFileURL {
                        Task { await importer.importPicked([url], context: container.mainContext) }
                    }
                }
                .task {
                    downloads.attach(context: container.mainContext)
                    LibraryMaintenance.splitCombinedArtists(context: container.mainContext)
                    LibraryMaintenance.normalizeUnicode(context: container.mainContext)
                    LibraryMaintenance.mergeSplitAlbums(context: container.mainContext)
                    importer.clearUnplayable()
                    await importer.scanDocuments(context: container.mainContext)
                    await importer.refreshIncompleteTracks(context: container.mainContext)
                    LibraryMaintenance.mergeSplitAlbums(context: container.mainContext)
                    LibraryMatcher.pruneWishlist(context: container.mainContext)
                    importer.startWatching(context: container.mainContext)
                    pickle.attach(context: container.mainContext, downloads: downloads, extensionStore: extensions)
                    pickle.scheduleSync(reason: .foreground)
                    Task { @MainActor in await pickle.refreshRecommendations(quiet: true) }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        Task {
                            await importer.scanDocuments(context: container.mainContext)
                            importer.startWatching(context: container.mainContext)
                            pickle.scheduleSync(reason: .foreground)
                            Task { @MainActor in await pickle.refreshRecommendations(quiet: true) }
                        }
                    case .background:
                        // 이 기기에서 고친 플레이리스트를 다른 기기가 볼 수 있게 파일로 남긴다.
                        PlaylistSync.sync(context: container.mainContext)
                        importer.stopWatching()
                        // 앱이 잠들기 전에 바뀐 취향을 한 번 올려 둔다(실패해도 조용히 넘어간다).
                        Task { _ = await pickle.syncNow(context: container.mainContext, manual: false) }
                    default:
                        break
                    }
                }
        }
        .modelContainer(container)
    }
}
