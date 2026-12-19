import Foundation

enum PagePlayback: Equatable {
    case playing
    case paused
    case other

    @MainActor
    init(detail: PlaylistDetail, player: PlayerService) {
        guard let videoId = player.currentTrack?.videoId, player.state != .ended,
              detail.tracks.contains(where: { $0.videoId == videoId })
        else {
            self = .other
            return
        }
        self = player.isPlaying ? .playing : .paused
    }
}
