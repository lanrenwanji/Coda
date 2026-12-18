#if os(iOS)
import AVFoundation
import AVKit
import ActivityKit
import CoreFoundation
import CoreLocation
import Foundation
import UIKit

/// 原生实现的锁屏 / 灵动岛实时活动。
///
/// 数据直接读 Lyra 内的 PlayerService / AccountStore / AudioSpectrum，不依赖
/// dylib 注入；锁屏按钮通过 Darwin 通知回传给主 App 进程执行。
@available(iOS 16.2, *)
@MainActor
public final class LyraLiveActivityController {
    public static let shared = LyraLiveActivityController()

    private var activity: Activity<LyraActivityAttributes>?
    private var timer: Timer?
    private var started = false
    private var idleTicks = 0
    private var lastPush: Date = .distantPast

    private var artworkTrackID: Int?
    private var artworkBase64: String?
    private var artworkCache: [Int: String] = [:]

    // 动态封面：把 Apple Music 动态封面视频按当前播放时间抽帧，节流编码进
    // artworkBase64，锁屏全屏背景随播放逐帧变化。
    private var motionURL: URL?
    private var motionTask: Task<Void, Never>?
    private var motionDuration: Double = 0
    private var motionGenerator: AVAssetImageGenerator?
    private var generatingFrame = false

    private let keeper = LyraBackgroundKeeper()

    private init() {}

    public func start() {
        guard !started else { return }
        started = true
        registerDarwinObservers()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        RunLog.info(.playback, "Lyra 实时活动控制器已启动")
        tick()
    }

    public func handleOpenURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              ["lyra", "coda", "coda-plugins", "coda-plugins-x"].contains(scheme) else { return }
        switch url.host?.lowercased() {
        case "airplay":
            LyraLiveAirPlayPresenter.shared.present()
        case "like", "favorite":
            toggleLike()
        default:
            break
        }
    }

    // MARK: - Darwin notifications

    private func registerDarwinObservers() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let names = [
            LyraLiveNotify.toggle,
            LyraLiveNotify.next,
            LyraLiveNotify.previous,
            LyraLiveNotify.favorite,
            LyraLiveNotify.airplay,
        ]
        for name in names {
            CFNotificationCenterAddObserver(
                center,
                Unmanaged.passUnretained(self).toOpaque(),
                { _, observer, notificationName, _, _ in
                    guard let observer, let notificationName else { return }
                    let controller = Unmanaged<LyraLiveActivityController>.fromOpaque(observer).takeUnretainedValue()
                    let raw = notificationName.rawValue as String
                    Task { @MainActor in
                        controller.handleNotification(raw)
                    }
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    private func handleNotification(_ name: String) {
        switch name {
        case LyraLiveNotify.toggle:
            PlayerService.shared.togglePlayPause()
        case LyraLiveNotify.next:
            PlayerService.shared.next()
        case LyraLiveNotify.previous:
            PlayerService.shared.previous()
        case LyraLiveNotify.favorite:
            toggleLike()
        case LyraLiveNotify.airplay:
            LyraLiveAirPlayPresenter.shared.present()
        default:
            return
        }
        lastPush = .distantPast
        tick()
    }

    private func toggleLike() {
        guard let track = PlayerService.shared.currentTrack else { return }
        Task { @MainActor in
            await AccountStore.shared.toggleLike(trackID: track.id)
            NowPlayingManager.shared.refreshLikeState()
            self.lastPush = .distantPast
            self.tick()
        }
    }

    // MARK: - Activity updates

    private func tick() {
        guard SettingsManager.shared.liveActivityEnabled else {
            endActivityIfNeeded()
            keeper.stop()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            endActivityIfNeeded()
            return
        }
        if activity == nil {
            activity = Activity<LyraActivityAttributes>.activities.first
        }

        let player = PlayerService.shared
        guard let track = player.currentTrack else {
            idleTicks += 1
            if idleTicks >= 6 {
                endActivityIfNeeded()
                keeper.stop()
            }
            return
        }
        idleTicks = 0
        keeper.start()

        if let current = activity, current.attributes.trackID != track.id {
            endActivityIfNeeded()
        }

        prepareArtwork(for: track)

        let now = Date()
        let elapsed = max(0, player.progress)
        if motionURL != nil, player.isPlaying {
            refreshMotionFrame(at: elapsed)
        }
        let interval: TimeInterval = player.isPlaying ? 0.75 : 2.0
        guard now.timeIntervalSince(lastPush) >= interval else { return }
        lastPush = now

        let state = makeState(player: player, track: track, now: now)
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(20))

        if let activity {
            Task { await activity.update(content) }
        } else {
            let attributes = LyraActivityAttributes(trackID: track.id, trackKey: "\(track.id)")
            do {
                let requested = try Activity.request(attributes: attributes, content: content, pushType: nil)
                activity = requested
                RunLog.info(.playback, "已开启实时活动: \(track.name)")
            } catch {
                RunLog.info(.playback, "开启实时活动失败: \(error.localizedDescription)")
            }
        }
    }

    private func endActivityIfNeeded() {
        guard let current = activity else { return }
        activity = nil
        lastPush = .distantPast
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }

    private func makeState(
        player: PlayerService,
        track: Track,
        now: Date
    ) -> LyraActivityAttributes.ContentState {
        var state = LyraActivityAttributes.ContentState()
        let elapsed = max(0, player.progress)
        let duration = max(player.duration, track.duration)
        state.title = track.name
        state.subtitle = track.artistNames
        state.isPlaying = player.isPlaying
        state.artworkBase64 = artworkBase64
        state.elapsed = elapsed
        state.duration = duration
        state.timestamp = now
        state.isLoved = AccountStore.shared.isLiked(track.id)

        let showLyrics = SettingsManager.shared.lockScreenLyricsEnabled
        state.showLyrics = showLyrics
        if showLyrics {
            let snapshot = lyricSnapshot(player: player, at: elapsed)
            state.lyricTexts = snapshot.texts
            state.lyricBase = snapshot.base
            state.lyricActive = snapshot.active
        }

        let spectrum = AudioSpectrum.shared
        var levels: [Double] = []
        for index in 0..<AudioSpectrum.bandCount {
            levels.append(Double(spectrum.level(at: index)))
        }
        levels.append(Double(spectrum.backgroundLevel(at: 0)))
        state.waveLevels = levels
        state.wavePhase = now.timeIntervalSinceReferenceDate
        return state
    }

    private func lyricSnapshot(
        player: PlayerService,
        at time: TimeInterval
    ) -> (texts: [String], base: Int, active: Int) {
        guard let lyrics = player.lyrics else { return ([], 0, 0) }
        let lines = lyrics.synchronizedLines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !lines.isEmpty else { return ([], 0, 0) }
        var active = 0
        for (index, line) in lines.enumerated() where line.time <= time + 0.15 {
            active = index
        }
        let start = max(0, active - 1)
        let end = min(lines.count - 1, active + 1)
        var texts: [String] = []
        if start <= end {
            for index in start...end {
                texts.append(lines[index].text)
            }
        }
        return (texts, start, active - start)
    }

    // MARK: - Artwork

    private func prepareArtwork(for track: Track) {
        guard artworkTrackID != track.id else { return }
        artworkTrackID = track.id
        artworkBase64 = artworkCache[track.id]
        motionURL = nil
        motionGenerator = nil
        motionDuration = 0
        generatingFrame = false
        motionTask?.cancel()
        motionTask = nil

        let trackID = track.id

        // 动态封面：已经匹配过视频直接启用；开了「动态封面」时后台匹配并下载。
        if let cached = MotionCoverStore.shared.cached(for: track) {
            configureMotion(url: cached, trackID: trackID)
        } else if SettingsManager.shared.motionCoverEnabled {
            motionTask = Task { @MainActor in
                guard let url = await MotionCoverStore.shared.video(for: track) else { return }
                guard self.artworkTrackID == trackID else { return }
                self.configureMotion(url: url, trackID: trackID)
                self.lastPush = .distantPast
                self.tick()
            }
        }

        // 静态封面（同时作为动态封面的首帧兜底）。
        if artworkCache[track.id] == nil,
           let pic = track.album.picUrl, !pic.isEmpty,
           let url = pic.resizedImageURL(600) ?? URL(string: pic) {
            Task { @MainActor in
                let image = await ImageCache.shared.image(for: url)
                guard self.artworkTrackID == trackID else { return }
                guard let image, let encoded = Self.encodedArtwork(image, maxEncodedLength: 2600) else { return }
                self.artworkCache[trackID] = encoded
                if self.motionURL == nil { self.artworkBase64 = encoded }
                self.lastPush = .distantPast
                self.tick()
            }
        }
    }

    private func configureMotion(url: URL, trackID: Int) {
        motionURL = url
        motionDuration = 0
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 220, height: 220)
        let tolerance = CMTime(seconds: 0.35, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        motionGenerator = generator
        Task { @MainActor in
            let duration = (try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0
            guard self.artworkTrackID == trackID, self.motionURL == url else { return }
            self.motionDuration = duration.isFinite && duration > 0 ? duration : 0
            self.refreshMotionFrame(at: PlayerService.shared.progress)
        }
    }

    private func refreshMotionFrame(at time: TimeInterval) {
        guard let url = motionURL, let generator = motionGenerator, !generatingFrame else { return }
        let trackID = artworkTrackID
        let videoTime: TimeInterval
        if motionDuration > 0 {
            videoTime = max(0, time).truncatingRemainder(dividingBy: motionDuration)
        } else {
            videoTime = max(0, time)
        }
        generatingFrame = true
        let cmTime = CMTime(seconds: videoTime, preferredTimescale: 600)
        Task { @MainActor in
            defer { self.generatingFrame = false }
            guard let result = try? await generator.image(at: cmTime) else { return }
            guard self.artworkTrackID == trackID, self.motionURL == url else { return }
            let image = UIImage(cgImage: result.image)
            guard let encoded = Self.encodedArtwork(image, maxEncodedLength: 2600) else { return }
            guard self.artworkBase64 != encoded else { return }
            self.artworkBase64 = encoded
            self.artworkCache[trackID] = encoded
            self.lastPush = .distantPast
            self.tick()
        }
    }

    /// 实时活动 state 有体积预算，方图按尺寸/质量逐级压到给定 base64 长度以内。
    private static func encodedArtwork(_ image: UIImage, maxEncodedLength: Int) -> String? {
        for side in [176, 152, 128, 104, 80, 64, 48] as [CGFloat] {
            let target = square(image, side: side)
            for quality in [0.55, 0.44, 0.34, 0.26, 0.18, 0.12, 0.08] as [CGFloat] {
                guard let data = target.jpegData(compressionQuality: quality) else { continue }
                let encoded = data.base64EncodedString()
                if encoded.count <= maxEncodedLength { return encoded }
            }
        }
        return nil
    }

    private static func square(_ image: UIImage, side: CGFloat) -> UIImage {
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = true
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let from = image.size
            guard from.width > 0, from.height > 0 else { return }
            let scale = max(size.width / from.width, size.height / from.height)
            image.draw(in: CGRect(
                x: (size.width - from.width * scale) / 2,
                y: (size.height - from.height * scale) / 2,
                width: from.width * scale,
                height: from.height * scale
            ))
        }
    }
}

/// 播放期间用低精度定位会话保活：iOS 会限制「仅在后台播放音频」的进程更新
/// Live Activity，开启粗略定位会话后进程拥有正常后台执行权限，歌词/封面/声纹
/// 才能持续刷新。位置数据直接丢弃，不保存不上传。
final class LyraBackgroundKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var wantsRunning = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 1000
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .otherNavigation
    }

    func start() {
        wantsRunning = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            break
        default:
            activate()
        }
    }

    func stop() {
        wantsRunning = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    private func activate() {
        guard wantsRunning else { return }
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard wantsRunning else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            activate()
        default:
            break
        }
    }
}

/// AirPlay 路由面板：优先用系统 MPMediaControls，失败则退回到 AVRoutePickerView。
final class LyraLiveAirPlayPresenter: NSObject {
    static let shared = LyraLiveAirPlayPresenter()
    private var controls: NSObject?
    private weak var anchor: UIView?
    private var picker: AVRoutePickerView?

    private func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) { return key }
        }
        return scenes.flatMap { $0.windows }.first
    }

    func present() {
        guard let window = keyWindow() else { return }
        if controls != nil { dismiss(); return }
        let box = UIView(frame: CGRect(
            x: window.bounds.midX - 22,
            y: window.bounds.midY - 22,
            width: 44,
            height: 44
        ))
        box.backgroundColor = .clear
        box.alpha = 0.01
        box.isUserInteractionEnabled = false
        window.addSubview(box)
        anchor = box
        if let controlsType = NSClassFromString("MPMediaControls") as? NSObject.Type {
            let panel = controlsType.init()
            let selectors = ["setSourceView:", "setPreferredWidth:", "setDismissHandler:", "present", "dismiss"]
            if selectors.allSatisfy({ panel.responds(to: NSSelectorFromString($0)) }) {
                panel.setValue(box, forKey: "sourceView")
                panel.setValue(294.0, forKey: "preferredWidth")
                let dismissHandler: @convention(block) () -> Void = { [weak self] in
                    DispatchQueue.main.async { self?.dismiss() }
                }
                panel.setValue(dismissHandler, forKey: "dismissHandler")
                controls = panel
                panel.perform(NSSelectorFromString("present"))
                return
            }
        }
        let fallback = AVRoutePickerView(frame: box.bounds)
        fallback.prioritizesVideoDevices = false
        fallback.tintColor = .clear
        fallback.activeTintColor = .clear
        box.addSubview(fallback)
        picker = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            if let button = self.routePickerButton(in: fallback) {
                button.sendActions(for: .touchUpInside)
            } else {
                self.dismiss()
            }
        }
    }

    private func routePickerButton(in view: UIView) -> UIButton? {
        if let button = view as? UIButton { return button }
        for sub in view.subviews {
            if let found = routePickerButton(in: sub) { return found }
        }
        return nil
    }

    private func dismiss() {
        controls?.perform(NSSelectorFromString("dismiss"))
        controls = nil
        picker?.removeFromSuperview()
        picker = nil
        anchor?.removeFromSuperview()
        anchor = nil
    }
}
#endif