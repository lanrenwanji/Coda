import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import AVFoundation
import CoreImage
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
    private var baseArtist = ""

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

        // 二改：锁屏播放器卡片歌词——把当前歌词同步到 Now Playing 副标题（artist 字段），
        // 缺歌词/关闭锁屏歌词时恢复歌手名。
        player.$lyrics
            .combineLatest(player.lyricsCursor.$activeIndex)
            .sink { [weak self] lyrics, index in
                self?.refreshLockScreenLyric(lyrics: lyrics, activeIndex: index)
            }
            .store(in: &playbackStateCancellables)
        SettingsManager.shared.$lockScreenLyricsEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.refreshLockScreenLyric(lyrics: self.player?.lyrics,
                                            activeIndex: self.player?.lyricsCursor.activeIndex)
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

    private func refreshLockScreenLyric(lyrics: ParsedLyrics?, activeIndex: Int?) {
        var lyric = ""
        if SettingsManager.shared.lockScreenLyricsEnabled,
           let lyrics, let activeIndex {
            let lines = lyrics.synchronizedLines
            if lines.indices.contains(activeIndex) {
                lyric = lines[activeIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if lyric.isEmpty {
                    var cursor = activeIndex
                    while cursor >= 0 {
                        let candidate = lines[cursor].text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidate.isEmpty { lyric = candidate; break }
                        cursor -= 1
                    }
                }
            }
        }
        guard !baseArtist.isEmpty || !lyric.isEmpty else { return }
        let value = lyric.isEmpty ? baseArtist : lyric
        guard info[MPMediaItemPropertyArtist] as? String != value else { return }
        info[MPMediaItemPropertyArtist] = value
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        baseArtist = track.artistNames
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

    /// 二改：iOS 26 锁屏全屏封面。无论是否有动态封面，都给系统提供一份
    /// 3:4 的 `MPMediaItemAnimatedArtwork`（静态封面模糊铺底 + 完整封面居中），
    /// 这样锁屏上点封面即可进入系统全屏封面；匹配到动态封面后换成动态视频。
    private func prepareAnimatedArtwork(for track: Track?) {
        motionTask?.cancel()
        motionTask = nil
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            guard let track else { return }

            if SettingsManager.shared.motionCoverEnabled,
               let cached = MotionCoverStore.shared.cached(for: track) {
                applyAnimatedArtwork(track: track, videoURL: cached)
                return
            }
            // 静态封面：即使没有动态封面也给系统一份 3:4 预览图，供锁屏全屏展示。
            if let pic = track.album.picUrl, !pic.isEmpty {
                applyAnimatedArtwork(track: track, videoURL: nil)
            }
            guard SettingsManager.shared.motionCoverEnabled else { return }
            let trackID = track.id
            motionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                guard let url = await MotionCoverStore.shared.video(for: track) else { return }
                guard !Task.isCancelled, self.player?.currentTrack?.id == trackID else { return }
                self.applyAnimatedArtwork(track: track, videoURL: url)
            }
        }
        #endif
    }

    #if os(iOS) && compiler(>=6.2)
    @available(iOS 26.0, *)
    private func applyAnimatedArtwork(track: Track, videoURL: URL?) {
        if let current = player?.currentTrack, current.id != track.id { return }
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) else { return }
        let videoURL = videoURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let picURL: URL? = track.album.picUrl.flatMap { raw in
            guard !raw.isEmpty else { return nil }
            return raw.resizedImageURL(1024) ?? URL(string: raw)
        }
        guard videoURL != nil || picURL != nil else { return }

        let artworkID: String
        if let videoURL {
            artworkID = "lyra.motion." + videoURL.deletingPathExtension().lastPathComponent
        } else {
            artworkID = "lyra.static." + String(track.id)
        }

        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { requestedSize in
                if let videoURL {
                    return await Self.previewFrame(of: videoURL, matching: requestedSize)
                }
                guard let picURL else { return nil }
                return await Self.staticPreviewFrame(of: picURL, matching: requestedSize)
            },
            videoAssetFileURLRequestHandler: { _ in
                guard let videoURL else { return nil }
                return FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        RunLog.info(.playback, videoURL == nil
            ? "已启用锁屏全屏封面（静态 3:4）: \(track.name)"
            : "已启用锁屏全屏动态封面（3:4）: \(videoURL!.lastPathComponent)")
    }

    private static func threeFourSize(_ requested: CGSize) -> CGSize {
        if requested.width > 0, requested.height > 0 {
            return CGSize(width: max(1, (requested.height * 0.75).rounded()), height: requested.height)
        }
        return CGSize(width: 600, height: 800)
    }

    /// 动态封面的首帧（3:4）。
    private static func previewFrame(of url: URL, matching size: CGSize) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = threeFourSize(size)
        guard let result = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: result.image)
    }

    /// 静态封面组成 3:4 锁屏全屏预览：背景用封面模糊铺满，完整方形封面居中缩小，
    /// 避免系统按 3:4 铺满屏幕时把左右两侧的文字/画面裁掉。
    @MainActor
    private static func staticPreviewFrame(of url: URL, matching size: CGSize) async -> UIImage? {
        guard let image = await ImageCache.shared.image(for: url) else { return nil }
        let target = threeFourSize(size)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let blurred = blurredFillImage(image, size: target)
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            if let blurred {
                blurred.draw(in: CGRect(origin: .zero, size: target))
            } else {
                UIColor.black.setFill()
                UIRectFill(CGRect(origin: .zero, size: target))
            }
            UIColor.black.withAlphaComponent(0.28).setFill()
            UIRectFill(CGRect(origin: .zero, size: target))
            let source = image.size
            guard source.width > 0, source.height > 0 else { return }
            // 锁屏系统会用 3:4 画面铺满整屏并左右裁切，中央约 61% 才是可见区域；
            // 方形封面占 3:4 画布宽度的 58%，系统裁切后仍能完整显示。
            let side = target.width * 0.58
            let drawSize = CGSize(width: side, height: side * source.height / source.width)
            let origin = CGPoint(x: (target.width - drawSize.width) / 2,
                                 y: (target.height - drawSize.height) / 2)
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
    }

    /// 封面放大铺满目标尺寸后做高斯模糊，作为 3:4 画布的填充背景。
    private static func blurredFillImage(_ image: UIImage, size: CGSize) -> UIImage? {
        guard let ciInput = CIImage(image: image) else { return nil }
        let extent = ciInput.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(size.width / extent.width, size.height / extent.height)
        let scaledWidth = extent.width * scale
        let scaledHeight = extent.height * scale
        let scaled = ciInput
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(
                translationX: (size.width - scaledWidth) / 2,
                y: (size.height - scaledHeight) / 2))
            .clampedToExtent()
            .cropped(to: CGRect(origin: .zero, size: size))
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(scaled, forKey: kCIInputImageKey)
        filter.setValue(32.0, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: CGRect(origin: .zero, size: size)),
              let cgImage = CIContext().createCGImage(output, from: CGRect(origin: .zero, size: size)) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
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
        baseArtist = ""
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
