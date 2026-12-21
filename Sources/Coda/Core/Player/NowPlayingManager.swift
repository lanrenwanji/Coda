import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import AVFoundation
import CoreImage
import CryptoKit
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
        // 二改 beta50：切歌时不再沿用上一首的 3:4 全屏封面，否则动态封面未及时
        // 替换时会一直显示上一首的旧画面。新曲的静态 3:4 会由 prepareArtwork
        // 立刻与方图原子发布。
        activeAnimatedArtwork = nil
        activeAnimatedArtworkKey = nil
        activeAnimatedArtworkTrackID = nil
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
        let rawPic = track.album.picUrl ?? ""
        let candidateURLs = Self.artworkCandidateURLs(raw: rawPic)

        // 1. 先加载静态方图封面，不等待动态封面匹配或转码。
        var squareImage: UIImage?
        for url in candidateURLs {
            if let image = await ImageCache.shared.image(for: url) {
                squareImage = image
                break
            }
            if Task.isCancelled { return }
        }
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
        if let squareImage {
            latestArtworkImage = squareImage
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: squareImage.size) { _ in squareImage }
        }

        let playing = player?.isPlaying ?? true
        // 二改 beta49：iOS 26 只有在「方图 + 3:4 全屏键」同一次写入里发布，
        // 才会进入全屏封面形态；先发方图、稍后再补 3:4 键会一直停在圆角方图卡片。
        // 因此这里立刻用静态封面裁出 3:4 预览，并附带一个按需生成极短静态 3:4
        // 视频的动画封面对象，与方图原子发布：锁屏先全屏显示静态封面。
        #if os(iOS) && compiler(>=6.2)
        // 二改 beta67：如果动态视频已经在本地缓存，直接把它作为首份 3:4 动画封面
        // 与方图原子发布，不再先发一份静态占位 artworkID。iOS 26 会锁住该曲目首次
        // 收到的 3:4 素材；先发静态视频占位后，即使后面换了 artworkID，锁屏也很可能
        // 一直停在静态首帧。
        if #available(iOS 26.0, *), let squareImage,
           SettingsManager.shared.motionCoverEnabled, !track.isLocalFile,
           let cachedVideo = MotionCoverStore.shared.cached(for: track) {
            let target = CGSize(width: 1440, height: 1920)
            let preview = ThreeFourArtwork.compose(image: squareImage, targetSize: target, safeWidthFraction: 1.0)
            if let artwork = await dynamicArtwork(for: track, videoURL: cachedVideo,
                                                  staticPreview: preview, squareImage: squareImage) {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: squareImage.size) { _ in squareImage }
                info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
                info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
                publishNowPlayingInfo()
                MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
                RunLog.info(.playback, "已发布锁屏动态封面（缓存直出）：\(track.name) · \(cachedVideo.lastPathComponent)")
                return
            }
        }

        var staticPreview: UIImage?
        var staticFullscreenPublished = false
        if #available(iOS 26.0, *), let squareImage, SettingsManager.shared.motionCoverEnabled {
            let key = MPNowPlayingInfoProperty3x4AnimatedArtwork
            let supported = Set(MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys)
            RunLog.info(.playback, "锁屏支持动态封面键：\(supported.sorted().joined(separator: ","))")
            if !supported.contains(key) {
                RunLog.warning(.playback, "系统未列出 3:4 锁屏动态封面键，仍按 3:4 提交")
            }
            let target = CGSize(width: 1440, height: 1920)
            if let preview = ThreeFourArtwork.compose(image: squareImage, targetSize: target, safeWidthFraction: 1.0) {
                staticPreview = preview
                let imageForVideo = squareImage
                let artwork = Self.makeAnimatedArtwork(
                    trackID: trackID,
                    videoURL: nil,
                    previewImage: preview,
                    videoProvider: {
                        await LockScreenMotionVideoStore.shared.staticVideo(
                            coverImage: imageForVideo,
                            trackID: trackID
                        )
                    }
                )
                activeAnimatedArtwork = artwork
                activeAnimatedArtworkKey = key
                activeAnimatedArtworkTrackID = trackID
                info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
                info[key] = artwork
                staticFullscreenPublished = true
            }
        }
        #endif

        // 2. 首次发布：方图与静态 3:4 全屏封面一起原子写入，锁屏立即全屏、不空白。
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        publishNowPlayingInfo()
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        if squareImage != nil {
            #if os(iOS) && compiler(>=6.2)
            RunLog.info(.playback, staticFullscreenPublished ? "已发布锁屏静态全屏封面：\(track.name)" : "已发布锁屏静态封面：\(track.name)")
            #else
            RunLog.info(.playback, "已发布锁屏静态封面：\(track.name)")
            #endif
        }

        guard SettingsManager.shared.motionCoverEnabled, !track.isLocalFile else { return }

        // 3. 静态全屏封面已经显示，后台再慢慢匹配并重编码真实动态封面。
        var videoURL = await MotionCoverStore.shared.video(for: track)
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
        if let candidate = videoURL, !FileManager.default.fileExists(atPath: candidate.path) {
            videoURL = nil
        }
        // 没有动态源时保持静态 3:4 全屏封面，不再等待或生成保底推近动效。
        guard let videoURL else { return }

        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return }
            guard await dynamicArtwork(for: track, videoURL: videoURL,
                                       staticPreview: staticPreview, squareImage: squareImage) != nil else {
                return
            }
            if let squareImage {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: squareImage.size) { _ in squareImage }
            }
            info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
            publishNowPlayingInfo()
            MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
            RunLog.info(.playback, "已发布锁屏动态封面（3:4 源直推）：\(track.name) · \(videoURL.lastPathComponent)")
        }
        #endif
    }

    #if os(iOS) && compiler(>=6.2)
    /// 校验并发布一首歌的动态 3:4 封面；成功返回 system artwork。
    @available(iOS 26.0, *)
    private func dynamicArtwork(
        for track: Track,
        videoURL: URL,
        staticPreview: UIImage?,
        squareImage: UIImage?
    ) async -> MPMediaItemAnimatedArtwork? {
        let trackID = track.id
        guard await LockScreenMotionVideoStore.isValidVideo(videoURL) else {
            RunLog.warning(.playback, "动态封面视频无效，保留静态全屏封面：\(track.name)")
            return nil
        }
        let ratio = await Self.videoAspectRatio(of: videoURL)
        guard let ratio, ratio >= 0.72, ratio <= 0.78 else {
            RunLog.warning(.playback, "动态封面比例不是 3:4（\(ratio ?? -1)），保留静态全屏封面：\(track.name)")
            return nil
        }
        let target = CGSize(width: 1440, height: 1920)
        var preview = await Self.previewFrame(of: videoURL, targetSize: target)
        if preview == nil {
            preview = staticPreview
        }
        if preview == nil, let squareImage {
            preview = ThreeFourArtwork.compose(
                image: squareImage,
                targetSize: target,
                safeWidthFraction: 1.0
            )
        }
        guard !Task.isCancelled, player?.currentTrack?.id == trackID else { return nil }
        guard let preview else { return nil }
        let key = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let artwork = Self.makeAnimatedArtwork(
            trackID: trackID,
            videoURL: videoURL,
            previewImage: preview,
            videoProvider: { videoURL }
        )
        activeAnimatedArtwork = artwork
        activeAnimatedArtworkKey = key
        activeAnimatedArtworkTrackID = trackID
        info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        info[key] = artwork
        return artwork
    }
    #endif

    /// 二改 beta47：静态封面候选 URL。网易云/QQ/酷狗走缩放地址；其他 CDN（如 Apple Music
    /// 的 mzstatic）优先原始地址，避免拼上不适用的缩放参数导致取不到图。
    #if os(iOS)
    nonisolated private static func artworkCandidateURLs(raw: String) -> [URL] {
        guard !raw.isEmpty else { return [] }
        var urls: [URL] = []
        let host = URLComponents(string: raw)?.host?.lowercased() ?? ""
        let supportsResize = host.hasSuffix("music.126.net") || host.hasSuffix("qpic.cn")
            || host.hasSuffix("kugou.com") || host.contains("byteimg")
        if !supportsResize, let original = URL(string: raw) {
            urls.append(original)
        }
        // 二改 beta49：优先使用播放页同一张 1536 封面地址，直接命中播放页已加载的
        // 内存/磁盘缓存，避免再去网络重新下载 1600 尺寸导致锁屏封面晚 4 秒才出现。
        for size in [1536, 1600, 1024, 600] {
            if let resized = raw.resizedImageURL(size), !urls.contains(resized) {
                urls.append(resized)
            }
        }
        if let original = URL(string: raw), !urls.contains(original) {
            urls.append(original)
        }
        return urls
    }
    #endif

    #if os(iOS) && compiler(>=6.2)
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
    nonisolated private static func makeAnimatedArtwork(
        trackID: Int,
        videoURL: URL?,
        previewImage: UIImage,
        videoProvider: @escaping () async -> URL?
    ) -> MPMediaItemAnimatedArtwork {
        // 二改 beta43：artworkID 与公开版 Coda 一样用 64 位 SHA256 十六进制，
        // 内容变化时系统会重新读取素材，不会命中旧的坏缓存。
        let file = videoURL?.lastPathComponent ?? "static"
        var size = 0
        var stamp = 0.0
        if let videoURL, let values = try? videoURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
            size = values.fileSize ?? 0
            stamp = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        }
        let identity = "lyra.lockscreen.v16|3x4|\(trackID)|\(file)|\(size)|\(stamp)"
        let artworkID = SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let preview = previewImage
        // 二改 beta67：改用 completion-block 指定初始化器（与可用的参考插件一致）。
        // async convenience init 在 iOS 27.3 上发布后日志里从未出现「锁屏请求动态
        // 封面视频」，这里同时把预览图回调改成同步直接返回，视频回调也在本地缓存
        // 命中时同步返回，减少系统在锁屏瞬间等待异步回调超时的可能。
        let provider = videoProvider
        let idPrefix = artworkID.prefix(12)
        return MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { _, completion in
                RunLog.info(.playback, "锁屏请求预览图：\(idPrefix)")
                completion(preview)
            },
            videoAssetFileURLRequestHandler: { _, completion in
                Task {
                    guard let fileURL = await provider(),
                          FileManager.default.fileExists(atPath: fileURL.path) else {
                        RunLog.warning(.playback, "锁屏请求动态封面视频失败：\(idPrefix)")
                        completion(nil)
                        return
                    }
                    RunLog.info(.playback, "锁屏请求动态封面视频：\(fileURL.lastPathComponent)")
                    completion(fileURL)
                }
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
