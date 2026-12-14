import Foundation
import Testing
@testable import Kaset

@Suite(.serialized)
struct LibraryMutationSerialTests {}

extension LibraryMutationSerialTests {
    @Suite(.tags(.service), .timeLimit(.minutes(1)))
    @MainActor
    struct LibraryMutationActionsTests {
        let client = MockYTMusicClient()
        let library: LibraryViewModel

        init() {
            self.library = LibraryViewModel(client: self.client)
            LibraryMutationActions.reconciliationDelay = .milliseconds(1)
            SidebarPinnedItemsManager.shared.reset(with: [])
            APICache.shared.invalidateAll()
        }

        @Test("A playlist stays pending while its request runs and later changes run in order", arguments: [false, true])
        func playlistMutation(shouldFail: Bool) async {
            let playlist = TestFixtures.makePlaylist(id: "VLPL-pending")
            let started = AsyncGate()
            let release = AsyncGate()
            self.client.beforeSubscribeToPlaylistReturn = { _ in
                await started.open()
                await release.wait()
            }
            if shouldFail {
                self.client.shouldThrowError = URLError(.notConnectedToInternet)
            }
            let task = Task { try await LibraryMutationActions.setPlaylist(playlist, inLibrary: true, client: self.client) }
            await started.wait()
            #expect(LibraryMutationActions.isPlaylistMutationPending(playlistId: "PL-pending"))
            let removal = Task { try await LibraryMutationActions.setPlaylist(playlist, inLibrary: false, client: self.client) }
            await Task.yield()
            #expect(self.client.unsubscribeFromPlaylistIds.isEmpty)
            await release.open()
            let result = await task.result
            let removalResult = await removal.result

            #expect(!LibraryMutationActions.isPlaylistMutationPending(playlistId: playlist.id))
            #expect(((try? result.get()) != nil) == !shouldFail)
            #expect(((try? removalResult.get()) != nil) == !shouldFail)
            #expect(self.client.unsubscribeFromPlaylistIds == [playlist.id])
            #expect(!self.library.isInLibrary(playlistId: playlist.id))
        }

        @Test("Adding a song to a playlist calls the client")
        func addSongToPlaylist() async {
            let option = self.option("VL-target")
            await LibraryMutationActions.addSongToPlaylist(TestFixtures.makeSong(id: "song-1"), playlist: option, client: self.client)
            #expect(self.client.addSongToPlaylistCalls == [.init(videoId: "song-1", playlistId: "VL-target")])
        }

        @Test("Adding an album to a playlist adds every playable track once, in order, across pages")
        func addAlbumToPlaylist() async throws {
            let album = TestFixtures.makeAlbum(id: "MPRE-a")
            let option = self.option("VL-target")
            let unplayable = Song(id: "gone", title: "Gone", artists: [], videoId: "gone", isPlayable: false)
            self.client.playlistDetails[album.id] = PlaylistDetail(
                playlist: TestFixtures.makePlaylist(id: album.id),
                tracks: [TestFixtures.makeSong(id: "one"), unplayable, TestFixtures.makeSong(id: "two")]
            )
            self.client.playlistContinuationTracks[album.id] = [[TestFixtures.makeSong(id: "one"), TestFixtures.makeSong(id: "three")]]
            try await LibraryMutationActions.addAlbumToPlaylist(album, playlist: option, client: self.client)
            #expect(self.client.addSongsToPlaylistCalls == [.init(videoIds: ["one", "two", "three"], playlistId: "VL-target")])
            #expect(self.client.addSongToPlaylistCalls.isEmpty)
        }

        @Test("An album without playable tracks, or that fails to load, is reported and adds nothing", arguments: [true, false])
        func addAlbumToPlaylistFailure(isEmpty: Bool) async {
            let album = TestFixtures.makeAlbum(id: "MPRE-a")
            if isEmpty {
                self.client.playlistDetails[album.id] = PlaylistDetail(playlist: TestFixtures.makePlaylist(id: album.id), tracks: [])
            }
            await #expect(throws: YTMusicError.self) {
                try await LibraryMutationActions.addAlbumToPlaylist(album, playlist: self.option("VL-target"), client: self.client)
            }
            #expect(self.client.addSongsToPlaylistCalls.isEmpty)
        }

        @Test("A continuation token that repeats ends album paging")
        func addAlbumToPlaylistStopsOnRepeatedToken() async throws {
            let album = TestFixtures.makeAlbum(id: "MPRE-a")
            self.client.playlistDetails[album.id] = PlaylistDetail(
                playlist: TestFixtures.makePlaylist(id: album.id),
                tracks: [TestFixtures.makeSong(id: "one")]
            )
            self.client.playlistContinuationTracks[album.id] = [[TestFixtures.makeSong(id: "unused")]]
            self.client.forcedPlaylistContinuationResponses = ["two", "three", "four"].map {
                PlaylistContinuationResponse(tracks: [TestFixtures.makeSong(id: $0)], continuationToken: "repeated")
            }
            let videoIds = try await LibraryMutationActions.albumVideoIds(album, client: self.client)
            #expect(videoIds == ["one", "two", "three"])
        }

        @Test("Only album pages offer themselves as the album to add", arguments: [("MPRE-a", true), ("OLAK5uy_a", true), ("VLPL-a", false)])
        func pageAlbum(id: String, isAlbum: Bool) {
            let detail = PlaylistDetail(playlist: TestFixtures.makePlaylist(id: id), tracks: [])
            #expect(detail.pageAlbum?.id == (isAlbum ? id : nil))
        }

        private func option(_ playlistId: String) -> AddToPlaylistOption {
            AddToPlaylistOption(playlistId: playlistId, title: "Target", subtitle: nil, thumbnailURL: nil, isSelected: false, privacyStatus: nil)
        }

        @Test("Album mutations use the OLAK target and update the visible library")
        func albumMutation() async throws {
            let album = TestFixtures.makeAlbum(id: "MPRE-a")
            try await LibraryMutationActions.setAlbum(album, inLibrary: true, targetPlaylistId: "OLAK-a", client: self.client)
            #expect(self.client.subscribeToPlaylistIds == ["OLAK-a"])
            #expect(self.library.isInLibrary(albumId: "MPRE-a"))

            try await LibraryMutationActions.setAlbum(album, inLibrary: false, targetPlaylistId: "OLAK-a", client: self.client)
            #expect(self.client.unsubscribeFromPlaylistIds == ["OLAK-a"])
            #expect(!self.library.isInLibrary(albumId: "OLAK-a"))
        }

        @Test("Artist subscriptions apply immediately and roll back on failure")
        func artistMutation() async {
            let artist = TestFixtures.makeArtist(id: "MPLAUC-artist", name: "Artist")
            self.client.subscribeToArtistDelay = .milliseconds(50)
            let task = Task {
                try await LibraryMutationActions.setArtist(artist, subscribed: true, channelId: "UC-artist", client: self.client)
            }
            try? await Task.sleep(for: .milliseconds(10))
            #expect(self.library.isInLibrary(artistId: "UC-artist"))
            _ = await task.result

            self.client.shouldThrowError = URLError(.notConnectedToInternet)
            let other = TestFixtures.makeArtist(id: "UC-other")
            _ = try? await LibraryMutationActions.setArtist(other, subscribed: true, channelId: "UC-other", client: self.client)
            #expect(!self.library.isInLibrary(artistId: "UC-other"))
        }

        @Test("Podcast subscriptions update the library")
        func podcastMutation() async throws {
            let show = TestFixtures.makePodcastShow(id: "show-1")
            try await LibraryMutationActions.setPodcast(show, subscribed: true, client: self.client)
            #expect(self.library.isInLibrary(podcastId: "show-1"))
            try await LibraryMutationActions.setPodcast(show, subscribed: false, client: self.client)
            #expect(!self.library.isInLibrary(podcastId: "show-1"))
        }

        @Test("Deleting a playlist unpins it and restores pins and membership on failure", arguments: [false, true])
        func deletePlaylist(shouldFail: Bool) async {
            let playlist = TestFixtures.makePlaylist(id: "VLPL-delete", canDelete: true)
            self.client.libraryPlaylists = [playlist]
            await self.library.load()
            SidebarPinnedItemsManager.shared.add(.from(playlist))
            if shouldFail {
                self.client.shouldThrowError = URLError(.notConnectedToInternet)
            }

            _ = try? await LibraryMutationActions.deletePlaylist(playlist, client: self.client)

            #expect(self.client.deletePlaylistIds == ["VLPL-delete"])
            #expect(SidebarPinnedItemsManager.shared.isPinned(.from(playlist)) == shouldFail)
            #expect(self.library.isInLibrary(playlistId: playlist.id) == shouldFail)
        }

        @Test("Mutations cannot start during an account boundary and in-flight ones are cancelled")
        func accountBoundary() async {
            let playlist = TestFixtures.makePlaylist(id: "VLPL-boundary")
            LibraryMutationActions.beginAccountBoundary()
            await #expect(throws: CancellationError.self) {
                try await LibraryMutationActions.setPlaylist(playlist, inLibrary: true, client: self.client)
            }
            LibraryMutationActions.endAccountBoundary()
            await LibraryMutationActions.awaitAccountBoundaryDrain()

            let started = AsyncGate()
            let release = AsyncGate()
            self.client.beforeSubscribeToPlaylistReturn = { _ in
                await started.open()
                await release.wait()
            }
            let task = Task { try await LibraryMutationActions.setPlaylist(playlist, inLibrary: true, client: self.client) }
            await started.wait()
            LibraryMutationActions.beginAccountBoundary()
            await release.open()
            await LibraryMutationActions.awaitAccountBoundaryDrain()
            LibraryMutationActions.endAccountBoundary()

            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!self.library.isInLibrary(playlistId: playlist.id))
        }

        @Test("A completed mutation refreshes every registered library")
        func mutationRefreshesLibraries() async throws {
            let other = LibraryViewModel(client: self.client)
            let playlist = TestFixtures.makePlaylist(id: "VLPL-refresh")
            try await LibraryMutationActions.setPlaylist(playlist, inLibrary: true, client: self.client)
            #expect(other.isInLibrary(playlistId: playlist.id))
            #expect(other.needsReloadOnActivation)

            let deadline = ContinuousClock.now + .seconds(2)
            while self.client.getLibraryContentCallCount < 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(self.client.getLibraryContentCallCount >= 2)
        }
    }
}
