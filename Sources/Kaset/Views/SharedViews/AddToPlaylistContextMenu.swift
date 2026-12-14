import SwiftUI

struct AddToPlaylistContextMenu: View {
    private enum LoadState {
        case idle
        case loading
        case loaded(AddToPlaylistMenu)
        case failed(String)
    }

    private struct TimedOut: Error {}

    private static let loadTimeout: Duration = .seconds(12)

    let song: Song
    let album: Album?
    let client: any YTMusicClientProtocol

    @Environment(AuthService.self) private var authService
    @Environment(PlayerService.self) private var playerService
    @State private var loadState = LoadState.idle
    @State private var isCreatingPlaylist = false

    var body: some View {
        if self.authService.hasPersonalAccount {
            self.menu(String(localized: "Add Track to Playlist"), systemImage: "text.badge.plus", album: nil)
            if let album {
                self.menu(String(localized: "Add Album to Playlist"), systemImage: "rectangle.stack.badge.plus", album: album)
            }
        }
    }

    private func menu(_ title: String, systemImage: String, album: Album?) -> some View {
        Menu {
            Group {
                self.options(album: album)
                if case let .loaded(menu) = self.loadState, menu.canCreatePlaylist {
                    Divider()
                    Button {
                        Task { await self.createPlaylist(album: album) }
                    } label: {
                        Label(
                            self.isCreatingPlaylist ? "Creating Playlist…" : "Create Playlist…",
                            systemImage: "plus.rectangle.on.rectangle"
                        )
                    }
                    .disabled(self.isCreatingPlaylist)
                }
            }
            .onAppear(perform: self.loadIfNeeded)
        } label: {
            Label(title, systemImage: systemImage)
        }
        .onAppear(perform: self.loadIfNeeded)
    }

    @ViewBuilder
    private func options(album: Album?) -> some View {
        switch self.loadState {
        case .idle, .loading:
            Label(String(localized: "Loading Playlists…"), systemImage: "hourglass")
        case let .loaded(menu) where menu.options.isEmpty:
            Label(String(localized: "No Playlists"), systemImage: "music.note.list")
        case let .loaded(menu):
            ForEach(menu.options) { option in
                let isSelected = album == nil && option.isSelected
                Button {
                    Task { await self.add(album: album, to: option) }
                } label: {
                    Label(option.title, systemImage: isSelected ? "checkmark.circle.fill" : "music.note.list")
                }
                .disabled(isSelected)
            }
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
            Button {
                Task { await self.load(forceRefresh: true) }
            } label: {
                Label(String(localized: "Retry Loading Playlists"), systemImage: "arrow.clockwise")
            }
        }
    }

    private func loadIfNeeded() {
        guard case .idle = self.loadState else { return }
        Task { await self.load(forceRefresh: false) }
    }

    private func load(forceRefresh: Bool) async {
        self.loadState = .loading
        if forceRefresh {
            APICache.shared.invalidate(matching: "playlist/get_add_to_playlist:")
        }
        let client = self.client
        let videoId = self.song.videoId
        do {
            let menu = try await withThrowingTaskGroup(of: AddToPlaylistMenu.self) { group in
                group.addTask { try await client.getAddToPlaylistOptions(videoId: videoId) }
                group.addTask {
                    try await Task.sleep(for: Self.loadTimeout)
                    throw TimedOut()
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
            self.loadState = .loaded(menu)
        } catch is CancellationError {
            self.loadState = .idle
        } catch {
            self.loadState = .failed("Unable to Load Playlists")
            DiagnosticsLogger.ui.error("Failed to load add-to-playlist options: \(error.localizedDescription)")
        }
    }

    private func add(album: Album?, to option: AddToPlaylistOption) async {
        guard let album else {
            await LibraryMutationActions.addSongToPlaylist(self.song, playlist: option, client: self.client)
            return
        }
        let owner = self.playerService.library.accountMutationOwner
        do {
            try await LibraryMutationActions.addAlbumToPlaylist(album, playlist: option, client: self.client)
            guard self.playerService.acceptsAccountMutationOwner(owner) else { return }
            HapticService.success()
        } catch {
            self.presentAlbumError(error, owner: owner)
        }
    }

    private func presentAlbumError(_ error: any Error, owner: MusicAccountMutationOwner) {
        guard !(error is CancellationError), self.playerService.acceptsAccountMutationOwner(owner) else { return }
        DiagnosticsLogger.api.error("Album playlist action failed: \(error.localizedDescription)")
        SongActionsHelper.presentLibraryUpdateError(error)
    }

    private func createPlaylist(album: Album?) async {
        guard !self.isCreatingPlaylist else { return }
        let owner = self.playerService.library.accountMutationOwner
        let isValid = { self.playerService.acceptsAccountMutationOwner(owner) }
        var videoIds = [self.song.videoId]
        if let album {
            self.isCreatingPlaylist = true
            defer { self.isCreatingPlaylist = false }
            do {
                videoIds = try await LibraryMutationActions.albumVideoIds(album, client: self.client)
            } catch {
                self.presentAlbumError(error, owner: owner)
                return
            }
            guard isValid() else { return }
        }
        SongActionsHelper.presentCreatePlaylistDialog(
            informativeText: "Create a private playlist and add \"\(album?.title ?? self.song.title)\" to it.",
            request: SongActionsHelper.PlaylistCreationRequest(
                client: self.client,
                videoIds: videoIds,
                thumbnailURL: album?.thumbnailURL ?? self.song.thumbnailURL,
                whileValid: isValid
            ),
            onWillCreate: {
                guard !self.isCreatingPlaylist else { return false }
                self.isCreatingPlaylist = true
                return true
            },
            completion: { result in
                self.isCreatingPlaylist = false
                guard isValid() else { return }
                switch result {
                case .success:
                    Task { await self.load(forceRefresh: true) }
                case let .failure(failure):
                    self.loadState = .failed(failure.message)
                }
            }
        )
    }
}
