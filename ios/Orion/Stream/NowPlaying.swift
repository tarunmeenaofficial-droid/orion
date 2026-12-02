import MediaPlayer
import UIKit

/// Lock-screen / Control Center card while the iPhone is used as the PC's speaker. Play/pause there
/// mutes and unmutes the PC (the stream itself keeps running, so sound returns instantly).
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()
    private var targets: [Any] = []

    func show(host: String, muted: Bool) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: muted ? "PC sound (muted)" : "PC sound",
            MPMediaItemPropertyArtist: "Orion · \(host)",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: muted ? 0.0 : 1.0,
        ]
        if let icon = UIImage(systemName: "hifispeaker.fill")?.withTintColor(.white, renderingMode: .alwaysOriginal) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: CGSize(width: 300, height: 300)) { _ in icon }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard targets.isEmpty else { return }
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.pauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.isEnabled = true
        let toggles: [MPRemoteCommand] = [cc.playCommand, cc.pauseCommand, cc.togglePlayPauseCommand]
        for cmd in toggles {
            targets.append(cmd.addTarget { _ in
                Task { @MainActor in await SessionModel.shared.toggleMuteFromLockScreen() }
                return .success
            })
        }
        let unused: [MPRemoteCommand] = [cc.nextTrackCommand, cc.previousTrackCommand, cc.skipForwardCommand, cc.skipBackwardCommand,
                                         cc.seekForwardCommand, cc.seekBackwardCommand, cc.changePlaybackPositionCommand]
        for cmd in unused {
            cmd.isEnabled = false
        }
    }

    func hide() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let cc = MPRemoteCommandCenter.shared()
        for t in targets {
            cc.playCommand.removeTarget(t)
            cc.pauseCommand.removeTarget(t)
            cc.togglePlayPauseCommand.removeTarget(t)
        }
        targets.removeAll()
    }
}
