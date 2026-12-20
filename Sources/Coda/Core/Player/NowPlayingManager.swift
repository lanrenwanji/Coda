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
    // 二改 beta40：保留当前已发布的 3:4 锁屏素材，模拟参考插件的 hook：
    // 每次写 nowPlayingInfo 都自动带上它，防止任何一次元数据刷新把它冲掉。
    private var activeAnimatedArtwork: Any?
    private var activeAnimatedArtworkKey: String?
    private var activeAnimatedArtworkTrackID: Int?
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
                self?.prepareArtwork(for: self?.player?.currentTrack)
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

    /// 二改 beta40：所有 nowPlayingInfo 写入都走这里，始终把当前曲目的 3:4 动态封面带上，
    /// 等价于参考仓库 coda-dynamic-cover 对 setNowPlayingInfo: 的 swizzle 注入。
    private func publishNowPlayingInfo() {
        var payload = info
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *),
           let activeAnimatedArtwork,
           let activeAnimatedArtworkKey,
           activeAnimatedArtworkTrackID == player?.currentTrack?.id {
            payload[activeAnimatedArtworkKey] = activeAnimatedArtwork
        }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = payload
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
        publishNowPlayingInfo()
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
        publishNowPlayingInfo()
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
        let previousAnimatedKey: String?
        let previousAnimatedArtwork: Any?
        if #available(iOS 26.0, *) {
            previousAnimatedKey = activeAnimatedArtworkKey
            previousAnimatedArtwork = previousAnimatedKey.flatMap { info[$0] }
        } else {
            previousAnimatedKey = nil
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
        if #available(iOS 26.0, *), let previousAnimatedKey, let previousAnimatedArtwork,
           track.album.picUrl?.isEmpty == false || SettingsManager.shared.motionCoverEnabled {
            info[previousAnimatedKey] = previousAnimatedArtwork
        }
        publishNowPlayingInfo()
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
        prepareArtwork(for: track)
    }

    /// 二改 beta39：锁屏 3:4 封面（静态/动态）一次性准备并原子发布。
    /// 预览图必须在发布前算好：系统来要预览时直接返回内存里的图，
    /// 不在锁屏瞬间做取帧/合成，避免系统等预览超时后一直显示静态封面。
    private func prepareArtwork(for track: Track?) {
        artworkTask?.cancel()
        artworkTask = nil
        motionTask?.cancel()
        motionTask = nil
        guard let track else { return }
        artworkTask = Task { @MainActor [weak self] in
            await self?.prepareAndPublishArtwork(for: track)
        }
    }

    private func prepareAndPublishArtwork(for track: Track) async {
        let trackID = track.id
        let picURL: URL? = track.album.picUrl.flatMap { raw in
            guard !raw.isEmpty else { return nil }
            return raw.resizedImageURL(1600) ?? URL(string: raw)
        }

        // 1. 先加载方图封面（也供实时活动取用）。
        var squareImage: UIImage?
        if let picURL {
            squareImage = await ImageCache.shared.image(for: picURL)
        }
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
        if let squareImage {
            latestArtworkImage = squareImage
        }

        // 2. 动态封面视频：当前平台优先 → 其他平台兜底 → Apple Music。
        var videoURL: URL?
        if SettingsManager.shared.motionCoverEnabled {
            videoURL = await MotionCoverStore.shared.video(for: track)
        }
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
        if let candidate = videoURL, !FileManager.default.fileExists(atPath: candidate.path) {
            videoURL = nil
        }
        var usedFallbackMotion = false
        #if os(iOS)
        if SettingsManager.shared.motionCoverEnabled,
           let squareImage {
            // 二改 beta41：参考版 Coda 的 LockScreenMotionCover 只接受 3:4（0.72...0.78）
            // 和 1:1（0.96...1.04）两档视频；锁屏要满屏，优先把非 3:4 素材替换成 3:4 保底动效。
            var needsFallback = videoURL == nil
            if let current = videoURL {
                let ratio = await Self.videoAspectRatio(of: current)
                needsFallback = !(ratio ?? 0).isFinite || !(ratio.map { $0 >= 0.72 && $0 <= 0.78 } ?? false)
            }
            if needsFallback,
               let fallback = await LockScreenFallbackMotion.shared.video(from: squareImage, id: String(trackID)) {
                videoURL = fallback
                usedFallbackMotion = true
            }
        }
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
        #endif

        // 3. 锁屏素材：按视频实际比例选择 3:4 或 1:1 动态封面键；
        // 系统声明支持该键才发布（与参考版 LockScreenMotionCover 一致）。
        var animatedEntry: Any?
        var animatedKey: String?
        var previewDescription = ""
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let supported = Set(MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys)
            RunLog.info(.playback, "锁屏支持动态封面键：\(supported.sorted().joined(separator: ","))")
            var chosenKey: String?
            var previewTarget = CGSize(width: 1080, height: 1440)
            var tag = "3x4"
            if let videoURL {
                let ratio = await Self.videoAspectRatio(of: videoURL)
                if let ratio, ratio >= 0.72, ratio <= 0.78 {
                    chosenKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
                    previewTarget = CGSize(width: 1080, height: 1440)
                    tag = "3x4"
                } else if let ratio, ratio >= 0.96, ratio <= 1.04 {
                    chosenKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
                    previewTarget = CGSize(width: 1080, height: 1080)
                    tag = "1x1"
                } else {
                    RunLog.warning(.playback, "锁屏动态封面视频比例不兼容：\(track.name) ratio=\(ratio ?? -1)")
                }
            }
            if videoURL == nil {
                // 没有视频时仍用 3:4 静态预览守住全屏封面布局。
                chosenKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
                previewTarget = CGSize(width: 1080, height: 1440)
                tag = "static"
            }
            if let key = chosenKey, !supported.contains(key) {
                RunLog.warning(.playback, "系统不支持所选锁屏动态封面键：\(key)")
                chosenKey = nil
            }
            var previewImage: UIImage?
            var resolvedVideoURL: URL?
            if let videoURL, chosenKey != nil {
                previewImage = await Self.previewFrame(of: videoURL, targetSize: previewTarget)
                if previewImage != nil {
                    resolvedVideoURL = videoURL
                    previewDescription = usedFallbackMotion ? "保底动效 \(Int(previewTarget.width))x\(Int(previewTarget.height))" : "动态 \(Int(previewTarget.width))x\(Int(previewTarget.height))"
                }
            }
            if previewImage == nil, let squareImage {
                previewImage = ThreeFourArtwork.compose(image: squareImage, targetSize: previewTarget, safeWidthFraction: 1.0)
                previewDescription = "静态 \(Int(previewTarget.width))x\(Int(previewTarget.height))"
            }
            if previewImage == nil, let picURL, let image = await ImageCache.shared.image(for: picURL) {
                latestArtworkImage = image
                previewImage = ThreeFourArtwork.compose(image: image, targetSize: previewTarget, safeWidthFraction: 1.0)
                previewDescription = "静态 \(Int(previewTarget.width))x\(Int(previewTarget.height))"
            }
            guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
            if let previewImage, let key = chosenKey {
                let artwork = Self.makeAnimatedArtwork(track: track,
                                                       key: key,
                                                       tag: tag,
                                                       videoURL: resolvedVideoURL,
                                                       previewImage: previewImage)
                activeAnimatedArtwork = artwork
                activeAnimatedArtworkKey = key
                activeAnimatedArtworkTrackID = trackID
                animatedEntry = artwork
                animatedKey = key
            }
        }
        #endif

        // 4. 同一次写入里同时提交方图与全屏封面，避免先写方图把锁屏踢回卡片态。
        if let squareImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: squareImage.size) { _ in squareImage }
        }
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // 清掉可能残留的另一种比例键，避免系统继续读取上一首的旧 1x1/3x4 素材。
            if let animatedKey {
                for key in [MPNowPlayingInfoProperty1x1AnimatedArtwork, MPNowPlayingInfoProperty3x4AnimatedArtwork] where key != animatedKey {
                    info.removeValue(forKey: key)
                }
                info[animatedKey] = animatedEntry
            }
        }
        #endif
        let playing = player?.isPlaying ?? true
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        publishNowPlayingInfo()
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        if animatedEntry != nil {
            RunLog.info(.playback, "已发布锁屏全屏封面（\(previewDescription)）：\(track.name)")
        } else if squareImage != nil {
            RunLog.info(.playback, "已发布锁屏方图封面：\(track.name)")
        }
    }

    #if os(iOS) && compiler(>=6.2)
    @available(iOS 26.0, *)
    nonisolated private static func videoAspectRatio(of url: URL) async -> CGFloat? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let naturalSize = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return nil }
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        let width = abs(rect.width), height = abs(rect.height)
        guard width > 1, height > 1 else { return nil }
        return width / height
    }

    /// 在发布 nowPlayingInfo 之前就把首帧和锁屏排版算好，系统请求预览时直接返回。
    @available(iOS 26.0, *)
    private static func previewFrame(of url: URL, targetSize: CGSize) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let strict = AVAssetImageGenerator(asset: asset)
        strict.appliesPreferredTrackTransform = true
        strict.maximumSize = CGSize(width: 1440, height: 1920)
        strict.requestedTimeToleranceBefore = .zero
        strict.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        var frame: UIImage?
        if let result = try? await strict.image(at: .zero) {
            frame = UIImage(cgImage: result.image)
        } else {
            let relaxed = AVAssetImageGenerator(asset: asset)
            relaxed.appliesPreferredTrackTransform = true
            relaxed.maximumSize = CGSize(width: 1440, height: 1920)
            if let result = try? await relaxed.image(at: .zero) {
                frame = UIImage(cgImage: result.image)
            }
        }
        guard let frame else { return nil }
        return ThreeFourArtwork.compose(image: frame, targetSize: targetSize, safeWidthFraction: 1.0)
    }

    @available(iOS 26.0, *)
    nonisolated private static func makeAnimatedArtwork(track: Track,
                                            key: String,
                                            tag: String,
                                            videoURL: URL?,
                                            previewImage: UIImage) -> MPMediaItemAnimatedArtwork {
        let prefix = key == MPNowPlayingInfoProperty1x1AnimatedArtwork ? "lockscreen1x1v13." : "lockscreen3x4v13."
        let artworkID: String
        if let videoURL {
            artworkID = "lyra.motion." + prefix + tag + "." + videoURL.deletingPathExtension().lastPathComponent
        } else {
            artworkID = "lyra.static." + prefix + String(track.id)
        }
        let fileURL = videoURL
        let preview = previewImage
        // 二改 beta41：参考版 Coda（CodaCore.LockScreenMotionCover）使用的是 iOS 26 SDK 的
        // async 闭包初始化器，而不是 completion-block 旧形态；completion 形态在 iOS 27.3
        // 只回调预览图、不回调视频 URL，导致锁屏永远停在静态预览。
        return MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { _ in
                RunLog.info(.playback, "锁屏请求预览图：\(artworkID)")
                return preview
            },
            videoAssetFileURLRequestHandler: { _ in
                guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else {
                    RunLog.warning(.playback, "锁屏请求动态封面视频但文件不存在：\(artworkID)")
                    return nil
                }
                RunLog.info(.playback, "锁屏请求动态封面视频：\(fileURL.lastPathComponent)")
                return fileURL
            }
        )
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

        publishNowPlayingInfo()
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
        activeAnimatedArtwork = nil
        activeAnimatedArtworkTrackID = nil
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
