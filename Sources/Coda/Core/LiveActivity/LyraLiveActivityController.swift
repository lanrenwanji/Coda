#if os(iOS)
import AVKit
import ActivityKit
import Combine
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
    private var artworkLoadingTrackID: Int?
    private var artworkRetryAt: Date = .distantPast
    private var artworkFailures = 0
    private var isUpdating = false
    private var pendingUpdate: (Activity<LyraActivityAttributes>, ActivityContent<LyraActivityAttributes.ContentState>)?
    private var cancellables: Set<AnyCancellable> = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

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
        observePlayer()
        RunLog.info(.playback, "Lyra 实时活动控制器已启动")
        tick()
    }

    /// 切歌/暂停时立刻刷新实时活动，不依赖 0.5 秒轮询；后台切歌也能马上补拉封面。
    private func observePlayer() {
        let player = PlayerService.shared
        player.$currentTrack
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.lastPush = .distantPast
                    self?.tick()
                    self?.scheduleFollowUpTicks()
                }
            }
            .store(in: &cancellables)
        player.$isPlaying
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.lastPush = .distantPast
                    self?.tick()
                }
            }
            .store(in: &cancellables)
    }

    /// 后台切歌后封面下载/系统刷新可能晚 1~3 秒才完成，额外补几次刷新；
    /// 同时向系统申请一小段后台执行时间，避免 App 刚被唤醒就被挂起。
    private func scheduleFollowUpTicks() {
        extendBackgroundExecutionIfNeeded()
        for delay in [0.4, 1.2, 2.8] as [Double] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self else { return }
                self.lastPush = .distantPast
                self.tick()
            }
        }
    }

    private func extendBackgroundExecutionIfNeeded() {
        guard UIApplication.shared.applicationState != .active else { return }
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LyraLiveActivity") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTask)
                    self.backgroundTask = .invalid
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            if self.backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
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
        scheduleFollowUpTicks()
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
        // 后台更新有频率限制：播放中 1 秒一次足够，避免被系统节流丢更新。
        let interval: TimeInterval = player.isPlaying ? 1.0 : 3.0
        guard now.timeIntervalSince(lastPush) >= interval else { return }
        lastPush = now

        let state = makeState(player: player, track: track, now: now)
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(20))

        if let activity {
            enqueueUpdate(content, to: activity)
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

    /// 串行发送更新：活动更新在后台被系统节流时，只保留最新一份，避免旧状态
    /// 覆盖新封面或排队堆积。
    private func enqueueUpdate(
        _ content: ActivityContent<LyraActivityAttributes.ContentState>,
        to activity: Activity<LyraActivityAttributes>
    ) {
        if isUpdating {
            pendingUpdate = (activity, content)
            return
        }
        isUpdating = true
        Task { @MainActor [weak self] in
            await activity.update(content)
            guard let self else { return }
            self.isUpdating = false
            if let pending = self.pendingUpdate {
                self.pendingUpdate = nil
                self.enqueueUpdate(pending.1, to: pending.0)
            }
        }
    }

    private func endActivityIfNeeded() {
        guard let current = activity else { return }
        pendingUpdate = nil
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
        // Widget 只展示当前这一句歌词；只传 1 行可显著减小 ContentState，
        // 避免带封面/歌词的更新超过实时活动体积预算而在后台被系统丢弃。
        let text = lines[active].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ([], 0, 0) }
        return ([text], 0, 0)
    }

    // MARK: - Artwork

    private func prepareArtwork(for track: Track) {
        let now = Date()
        if artworkTrackID != track.id {
            artworkTrackID = track.id
            artworkBase64 = artworkCache[track.id]
            artworkLoadingTrackID = nil
            artworkRetryAt = .distantPast
            artworkFailures = 0
        }
        guard artworkBase64 == nil else { return }
        // 下载中不重复发起；失败后按退避间隔重试（后台网络偶发失败也能补上封面）。
        guard artworkLoadingTrackID != track.id, now >= artworkRetryAt else { return }
        guard let pic = track.album.picUrl, !pic.isEmpty,
              let url = pic.resizedImageURL(300) ?? URL(string: pic) else { return }

        let trackID = track.id
        artworkLoadingTrackID = trackID

        // 静态封面只用作灵动岛/锁屏实时活动缩略图；锁屏全屏动态封面由系统
        // Now Playing 的 MPMediaItemAnimatedArtwork（NowPlayingManager）接管。
        Task { @MainActor in
            let image = await ImageCache.shared.image(for: url)
            guard self.artworkTrackID == trackID else { return }
            self.artworkLoadingTrackID = nil
            guard let image, let encoded = Self.encodedArtwork(image, maxEncodedLength: 1800) else {
                self.artworkFailures += 1
                self.artworkRetryAt = Date().addingTimeInterval(min(15, 2 * Double(self.artworkFailures)))
                return
            }
            self.artworkCache[trackID] = encoded
            if self.artworkCache.count > 40 {
                // 简单控制内存上限，保留最近缓存即可。
                self.artworkCache = [trackID: encoded]
            }
            self.artworkBase64 = encoded
            self.lastPush = .distantPast
            self.tick()
        }
    }

    /// 实时活动 state 有体积预算，方图按尺寸/质量逐级压到给定 base64 长度以内。
    private static func encodedArtwork(_ image: UIImage, maxEncodedLength: Int) -> String? {
        for side in [160, 140, 120, 104, 96, 80, 64] as [CGFloat] {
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