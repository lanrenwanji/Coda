import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var motionTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        // 二改：动态封面开关变化时立刻重算锁屏全屏动态封面。
        SettingsManager.shared.$motionCoverEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.prepareAnimatedArtwork(for: self?.player?.currentTrack)
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()

        artworkTask?.cancel()
        motionTask?.cancel()
        motionTask = nil
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        if let url = track.album.picUrl?.resizedImageURL(1024) {
            artworkTask = Task { [weak self] in
                let apply: ImageCache.CachedImageHandler = { [weak self] image in
                    guard let self, !Task.isCancelled else { return }
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                }
                if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                    apply(image)
                }
            }
        }
        // 二改：iOS 26 锁屏全屏动态封面（MPMediaItemAnimatedArtwork，3:4 竖版）。
        prepareAnimatedArtwork(for: track)
    }

    /// 二改：把 Lyra 已匹配/缓存的 Apple Music 动态封面视频提供给系统，
    /// iOS 26 锁屏点开封面后以全屏动态封面呈现（3:4 竖版视频）。
    private func prepareAnimatedArtwork(for track: Track?) {
        motionTask?.cancel()
        motionTask = nil
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        guard #available(iOS 26.0, *), let track, SettingsManager.shared.motionCoverEnabled else { return }
        let trackID = track.id
        if let cached = MotionCoverStore.shared.cached(for: track) {
            applyAnimatedArtwork(videoURL: cached, trackID: trackID)
            return
        }
        motionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let url = await MotionCoverStore.shared.video(for: track) else { return }
            guard !Task.isCancelled, self.player?.currentTrack?.id == trackID else { return }
            self.applyAnimatedArtwork(videoURL: url, trackID: trackID)
        }
        #endif
    }

    #if os(iOS) && compiler(>=6.2)
    @available(iOS 26.0, *)
    private func applyAnimatedArtwork(videoURL: URL, trackID: Int) {
        guard player?.currentTrack?.id == trackID else { return }
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return }
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) else { return }
        let artworkID = "lyra.motion." + videoURL.deletingPathExtension().lastPathComponent
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { requestedSize in
                await Self.previewFrame(of: videoURL, matching: requestedSize)
            },
            videoAssetFileURLRequestHandler: { _ in
                FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        RunLog.info(.playback, "已启用锁屏全屏动态封面（3:4）: \(videoURL.lastPathComponent)")
    }

    /// 预览图必须与 3:4 视频同比例，否则系统会忽略动态封面退回静态图。
    private static func previewFrame(of url: URL, matching size: CGSize) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        if size.width > 0, size.height > 0 {
            generator.maximumSize = size
        }
        guard let result = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: result.image)
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        motionTask?.cancel()
        motionTask = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
