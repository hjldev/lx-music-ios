import SwiftUI
import Observation

/// Root dependency container injected across the entire SwiftUI hierarchy.
@Observable
@MainActor
final class AppEnvironment {
    let settingsStore: SettingsStore
    let libraryStore: LibraryStore
    let dislikeStore: DislikeStore
    let userApiStore: UserApiStore
    let favoriteCache: FavoriteCacheStore
    let player: PlayerController

    var showFullPlayer: Bool = false
    var showPlayQueue: Bool = false
    var trackPendingAddToPlaylist: [MusicInfo]? = nil
    var toastMessage: String? = nil
    private var toastTask: Task<Void, Never>?

    init() {
        let settings = SettingsStore()
        let library = LibraryStore()
        let dislike = DislikeStore()
        let userApi = UserApiStore(settingsStore: settings)
        let favoriteCache = FavoriteCacheStore(settingsStore: settings, userApiStore: userApi)
        let player = PlayerController(
            settingsStore: settings,
            libraryStore: library,
            dislikeStore: dislike,
            userApiStore: userApi,
            favoriteCache: favoriteCache
        )
        self.settingsStore = settings
        self.libraryStore = library
        self.dislikeStore = dislike
        self.userApiStore = userApi
        self.favoriteCache = favoriteCache
        self.player = player

        favoriteCache.resolvePlayableURL = { [weak player] track in
            guard let player else { throw CancellationError() }
            let resolved = try await player.resolvePlayURL(
                for: track,
                isRefresh: true,
                excludedSources: [],
                allowToggleSource: true,
                sessionToken: nil
            )
            return (resolved.url, resolved.quality)
        }

        // Wire automatic favorite caching lifecycle
        library.onLoveTracksAdded = { [weak self] tracks in
            guard let self, self.settingsStore.settings.autoCacheLovedTracks else { return }
            self.favoriteCache.enqueueAll(tracks)
        }
        library.onLoveTracksRemoved = { [weak self] ids in
            self?.favoriteCache.removeCaches(for: ids)
        }
        library.onLoveListReplaced = { [weak self] tracks in
            guard let self else { return }
            self.favoriteCache.pruneCachesNotIn(Set(tracks.map(\.id)))
            if self.settingsStore.settings.autoCacheLovedTracks {
                self.favoriteCache.enqueueAll(tracks)
            }
        }
        userApi.onInitialized = { [weak self] in
            guard let self, self.settingsStore.settings.autoCacheLovedTracks else { return }
            self.favoriteCache.enqueueAll(self.libraryStore.loveList.list)
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}
