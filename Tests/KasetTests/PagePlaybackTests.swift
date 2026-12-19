import Foundation
import Testing
@testable import Kaset

@Suite("Page playback state", .serialized, .tags(.service))
@MainActor
struct PagePlaybackTests {
    private let harness = PlayerHarness()

    private func detail(_ ids: String...) -> PlaylistDetail {
        PlaylistDetail(playlist: TestFixtures.makePlaylist(id: "MPRE-page"), tracks: ids.map { TestFixtures.makeSong(id: $0) })
    }

    @Test("A page follows the player only while one of its tracks is current")
    func followsCurrentTrack() async {
        defer { self.harness.tearDown() }
        let player = self.harness.player
        #expect(PagePlayback(detail: self.detail("a", "b"), player: player) == .other)

        await player.playQueue(PlayerHarness.songs("a", "b"), startingAt: 1)
        self.harness.confirm(progress: 3)
        #expect(PagePlayback(detail: self.detail("a", "b"), player: player) == .playing)
        #expect(PagePlayback(detail: self.detail("c"), player: player) == .other)

        await player.pause()
        #expect(PagePlayback(detail: self.detail("a", "b"), player: player) == .paused)

        player.transport.markEnded()
        #expect(PagePlayback(detail: self.detail("a", "b"), player: player) == .other)
    }
}
