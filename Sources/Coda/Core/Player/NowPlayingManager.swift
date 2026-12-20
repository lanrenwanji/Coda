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
    // 二改 beta32：记录上次提交给系统的进度锚点，避免播放时高频重写
    // nowPlayingInfo 导致锁屏动态封面被反复重置、停在首帧。
    private var lastReportedElapsed: TimeInterval = 0
    private var lastReportedElapsedAt: Date?
    private var lastReportedRate: Double = 0
    private var lastReportedTrackID: Int?
    private var lastReportedPlaying = false
    #if os(iOS)
    /// 二改：实时活动宿主等价于 coda-plugins 的 CodaArtworkCapture——
    /// 直接保留 NowPlayingManager 刚下载的原始封面，避免实时活动重复下载或拿不到图。
    private var artworkTrackID: Int?
    private var latestArtworkImage: UIImage?
    func latestArtwork(for trackID: Int) -> UIImage? {
        guard artworkTrackID == trackID else { return nil }
        return latestArtworkImage
    }
    #endif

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

    /// 二改 beta26：系统隔空播放面板打开时，用当前真实播放状态刷新 Now Playing，
    /// 避免播放中面板显示「未在播放」。
    func prepareForSystemPresentation() {
        let playing = player?.isPlaying == true
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        guard !info.isEmpty else { return }
        if let progress = player?.progress {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        baseArtist = track.artistNames
        #if os(iOS)
        artworkTrackID = track.id
        latestArtworkImage = nil
        #endif
        let playing = player?.isPlaying ?? true
        let previousSquareArtwork = info[MPMediaItemPropertyArtwork]
        let previousAnimatedArtwork: Any?
        if #available(iOS 26.0, *) {
            previousAnimatedArtwork = info[MPNowPlayingInfoProperty3x4AnimatedArtwork]
        } else {
            previousAnimatedArtwork = nil
        }
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        // 二改 beta34：切歌时先保留上一首的 3:4 全屏封面，等新封面准备好再原子替换；
        // 中途删掉这个 key 会让 iOS 26 锁屏直接退出全屏封面模式。
        // beta35：同时保留上一首方图，保证切歌瞬间方图与 3:4 封面都不断档。
        if let previousSquareArtwork {
            info[MPMediaItemPropertyArtwork] = previousSquareArtwork
        }
        if #available(iOS 26.0, *), let previousAnimatedArtwork,
           track.album.picUrl?.isEmpty == false || SettingsManager.shared.motionCoverEnabled {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = previousAnimatedArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        lastReportedElapsed = 0
        lastReportedElapsedAt = Date()
        lastReportedRate = playing ? 1.0 : 0.0
        lastReportedTrackID = track.id
        lastReportedPlaying = playing
        refreshLikeState()

        // 二改 beta35：封面加载与 3:4 全屏封面必须合并成一条串行流程。
        // 必须先拿到方图，再把「方图 + 3:4 全屏封面」在同一次 nowPlayingInfo 写入里
        // 原子发布，否则缺少 MPMediaItemPropertyArtwork 时 iOS 26 只显示圆角卡片，
        // 不会进入全屏封面效果。
        prepareAnimatedArtwork(for: track, keepExisting: true)
    }

    /// 加载方图封面并更新 NowPlaying；若 3:4 全屏封面已存在则不单独写回，
    /// 等调用方把新方图和新的 3:4 封面一起原子提交。
    private func loadAndApplySquareArtwork(for track: Track) async {
        guard let pic = track.album.picUrl, !pic.isEmpty,
              let url = pic.resizedImageURL(1600) ?? URL(string: pic) else { return }
        guard let image = await ImageCache.shared.image(for: url),
              !Task.isCancelled else { return }
        guard player?.currentTrack?.id == track.id else { return }
        latestArtworkImage = image
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        var shouldPublish = true
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            shouldPublish = info[MPNowPlayingInfoProperty3x4AnimatedArtwork] == nil
        }
        #endif
        if shouldPublish {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    /// 二改：iOS 26 锁屏全屏封面。无论是否有动态封面，都给系统提供一份
    /// 3:4 的 `MPMediaItemAnimatedArtwork`（封面 aspect-fill 满屏铺满），
    /// 这样锁屏上点封面即可进入系统全屏封面；匹配到动态封面后换成动态视频。
    private func prepareAnimatedArtwork(for track: Track?, keepExisting: Bool = false) {
        artworkTask?.cancel()
        artworkTask = nil
        motionTask?.cancel()
        motionTask = nil
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if !keepExisting {
                info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
        #endif
        guard let track else { return }
        let trackID = track.id
        artworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadAndApplySquareArtwork(for: track)
            guard !Task.isCancelled, self.player?.currentTrack?.id == trackID else { return }
            self.startAnimatedArtwork(for: track)
        }
    }

    private func startAnimatedArtwork(for track: Track) {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // 二改 beta36：关闭动态封面时直接发布静态 3:4 全屏封面。
            guard SettingsManager.shared.motionCoverEnabled else {
                if let pic = track.album.picUrl, !pic.isEmpty {
                    applyAnimatedArtwork(track: track, videoURL: nil)
                }
                return
            }
            // 已有缓存视频时直接发布动态封面。
            if let cachedVideo = MotionCoverStore.shared.cached(for: track) {
                applyAnimatedArtwork(track: track, videoURL: cachedVideo)
                return
            }
            // 二改 beta38：查动态封面期间不再先写静态 3:4 的 animated artwork。
            // iOS 26 会锁住第一次拿到的 3:4 封面预览，后续再替换成动态视频时仍只显示静态封面；
            // 等动态视频（当前平台优先，其他平台兜底，最后 Apple Music）拿到后再一次性发布，只有确实没有动态封面才回退静态。
            let trackID = track.id
            motionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let sourceURL = await MotionCoverStore.shared.video(for: track)
                guard !Task.isCancelled, self.player?.currentTrack?.id == trackID else { return }
                if let sourceURL {
                    self.applyAnimatedArtwork(track: track, videoURL: sourceURL)
                } else if let pic = track.album.picUrl, !pic.isEmpty {
                    self.applyAnimatedArtwork(track: track, videoURL: nil)
                }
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
            return raw.resizedImageURL(1600) ?? URL(string: raw)
        }
        guard videoURL != nil || picURL != nil else { return }

        let artworkID: String
        if let videoURL {
            artworkID = "lyra.motion.original3x4v10." + videoURL.deletingPathExtension().lastPathComponent
        } else {
            artworkID = "lyra.static.fullbleed3x4v10." + String(track.id)
        }

        // 二改 beta11：恢复之前用户认可的满屏封面效果——封面铺满 3:4 画布，
        // 不再缩进安全区或加内部模糊上下边。
        let safeWidthFraction = Self.artworkSafeWidthFraction()
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { requestedSize in
                if let videoURL {
                    return await Self.previewFrame(of: videoURL, matching: requestedSize, safeWidthFraction: safeWidthFraction)
                }
                guard let picURL else { return nil }
                return await Self.staticPreviewFrame(of: picURL, matching: requestedSize, safeWidthFraction: safeWidthFraction)
            },
            videoAssetFileURLRequestHandler: { _ in
                guard let videoURL else { return nil }
                // 二改 beta37：直接返回已规整为 3:4 的本地 mp4 文件（本平台动态封面或 Apple Music 原始动态封面）。
                return FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        RunLog.info(.playback, videoURL == nil
            ? "已启用锁屏全屏封面（静态 3:4 满屏铺满）: \(track.name)"
            : "已启用锁屏全屏动态封面（3:4 满屏铺满）: \(videoURL!.lastPathComponent)")
    }

    /// 满屏封面模式：ThreeFourArtwork 内部直接 aspect-fill 铺满画布。
    private static func artworkSafeWidthFraction() -> CGFloat {
        1.0
    }

    /// 动态封面的首帧（3:4 安全居中，与视频画面一致）。
    private static func previewFrame(of url: URL, matching size: CGSize, safeWidthFraction: CGFloat) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2880, height: 2880)
        guard let result = try? await generator.image(at: .zero) else { return nil }
        let frame = UIImage(cgImage: result.image)
        return ThreeFourArtwork.compose(image: frame,
                                        targetSize: ThreeFourArtwork.targetSize(for: size),
                                        safeWidthFraction: safeWidthFraction)
    }

    /// 静态封面：3:4 画布模糊铺底，完整封面居中放进安全区，左右内容不再超出屏幕。
    @MainActor
    private static func staticPreviewFrame(of url: URL, matching size: CGSize, safeWidthFraction: CGFloat) async -> UIImage? {
        guard let image = await ImageCache.shared.image(for: url) else { return nil }
        return ThreeFourArtwork.compose(image: image,
                                        targetSize: ThreeFourArtwork.targetSize(for: size),
                                        safeWidthFraction: safeWidthFraction)
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // 二改 beta26：播放状态以播放器真实 isPlaying 为准，不再被引擎瞬时
        // rate=0（缓冲/seek/加载回调）误判成暂停导致系统面板显示「未在播放」。
        let playing = player?.isPlaying ?? (rate > 0)
        let now = Date()
        let targetRate = playing ? max(rate, 1.0) : 0.0
        let trackID = player?.currentTrack?.id
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = targetRate
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0

        // 二改 beta32：正常播放时系统会按 playbackRate 自行推算进度，不需要每
        // 0.5 秒重写 nowPlayingInfo；只在播放状态/曲目变化、暂停或明显跳转时提交，
        // 避免高频重写打断锁屏动态封面的播放。
        let stateChanged = playing != lastReportedPlaying
            || abs(targetRate - lastReportedRate) > 0.01
            || lastReportedTrackID != trackID
        let expectedElapsed: TimeInterval
        if let lastReportedElapsedAt {
            expectedElapsed = lastReportedElapsed
                + now.timeIntervalSince(lastReportedElapsedAt) * lastReportedRate
        } else {
            expectedElapsed = elapsed
        }
        let drift = abs(elapsed - expectedElapsed)
        let shouldCommit = stateChanged || !playing || lastReportedElapsedAt == nil || drift > 1.5
        guard shouldCommit else { return }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        lastReportedElapsed = elapsed
        lastReportedElapsedAt = now
        lastReportedRate = targetRate
        lastReportedTrackID = trackID
        lastReportedPlaying = playing
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        motionTask?.cancel()
        motionTask = nil
        baseArtist = ""
        info = [:]
        lastReportedElapsed = 0
        lastReportedElapsedAt = nil
        lastReportedRate = 0
        lastReportedTrackID = nil
        lastReportedPlaying = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
