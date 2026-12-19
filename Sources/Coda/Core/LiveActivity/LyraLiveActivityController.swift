#if os(iOS)
import AVKit
import ActivityKit
import Combine
import CoreFoundation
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
    private var lastStateKey: String = ""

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
    /// 二改：移植插件 v85/v86/v88 的五行歌词稳定窗口，活动行离开窗口中间槽位才整体平移。
    private var lyricWindowStart = -1
    private var lyricWindowTrackID: Int?

    private init() {}

    public func start() {
        guard !started else { return }
        started = true
        registerDarwinObservers()
        // 二改：移植插件节拍，0.2 秒检测歌词行变化；状态本身仍按内容变化/节流更新。
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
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
                    self?.forceNextUpdate()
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
                    self?.forceNextUpdate()
                    self?.tick()
                }
            }
            .store(in: &cancellables)
        // 歌词加载完成或切到下一句时立刻刷新锁屏歌词卡片。
        player.$lyrics
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.forceNextUpdate()
                    self?.tick()
                }
            }
            .store(in: &cancellables)
        player.lyricsCursor.$activeIndex
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.forceNextUpdate()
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
                self.forceNextUpdate()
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
        forceNextUpdate()
        tick()
        scheduleFollowUpTicks()
    }

    private func toggleLike() {
        guard let track = PlayerService.shared.currentTrack else { return }
        Task { @MainActor in
            await AccountStore.shared.toggleLike(trackID: track.id)
            NowPlayingManager.shared.refreshLikeState()
            self.forceNextUpdate()
            self.tick()
        }
    }

    // MARK: - Activity updates

    private func forceNextUpdate() {
        lastPush = .distantPast
        lastStateKey = ""
    }

    private func tick() {
        guard SettingsManager.shared.liveActivityEnabled else {
            endActivityIfNeeded()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            endActivityIfNeeded()
            return
        }
        if activity == nil {
            // 沿用已有活动；若之前异常残留了多条，只保留一条，其余清掉。
            let existing = Activity<LyraActivityAttributes>.activities
            if let first = existing.first {
                activity = first
                if existing.count > 1 {
                    for extra in existing.dropFirst() {
                        Task { await extra.end(nil, dismissalPolicy: .immediate) }
                    }
                }
            }
        }

        let player = PlayerService.shared
        guard let track = player.currentTrack else {
            idleTicks += 1
            if idleTicks >= 15 {
                endActivityIfNeeded()
            }
            return
        }
        idleTicks = 0
        // 二改：切歌不再结束并重建实时活动。后台调用 Activity.request 会被系统
        // 拒绝或直接关掉活动，表现为后台点「下一首」实时活动消失。现在始终复用
        // 同一个活动，只更新 ContentState（歌名/封面/歌词/声纹）。

        prepareArtwork(for: track)

        let now = Date()
        let state = makeState(player: player, track: track, now: now)
        let lyricJoined = state.lyricTexts.joined(separator: "|")
        let stateKey = "\(track.id)|\(state.title)|\(state.subtitle)|\(state.isPlaying)|\(state.isLoved)|\(state.lyricBase)|\(state.lyricIndex ?? -1)|\(lyricJoined)|\(state.artworkBase64?.count ?? 0)"
        let meaningfulChange = stateKey != lastStateKey
        // 前台每秒刷新一次声纹；锁屏/后台仅在歌曲、播放状态或歌词行变化时立即刷新，
        // 不持续高频占用 ActivityKit 预算。
        let foreground = UIApplication.shared.applicationState == .active
        let interval: TimeInterval = foreground ? 1.0 : 2.0
        guard meaningfulChange || now.timeIntervalSince(lastPush) >= interval else { return }
        lastPush = now
        lastStateKey = stateKey
        let content = ActivityContent(state: state, staleDate: now.addingTimeInterval(20))

        if let activity {
            enqueueUpdate(content, to: activity)
        } else {
            // 固定属性：一条实时活动贯穿整个播放会话，切歌只更新内容。
            let attributes = LyraActivityAttributes(trackID: 0, trackKey: "lyra")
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
        state.showLockLyrics = showLyrics
        state.showLockScreen = true
        state.showDynamicIsland = true
        if showLyrics {
            let snapshot = lyricSnapshot(player: player, trackID: track.id, at: elapsed)
            state.lyricTexts = snapshot.texts
            state.lyricTimes = snapshot.times
            state.lyricBase = snapshot.base
            state.lyricActive = snapshot.active
            state.lyricIndex = snapshot.active
        } else {
            state.lyricTimes = []
            state.lyricIndex = 0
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
        trackID: Int,
        at time: TimeInterval
    ) -> (texts: [String], times: [Double], base: Int, active: Int) {
        guard let lyrics = player.lyrics else { return ([], [], 0, 0) }
        let lines = lyrics.synchronizedLines
        guard !lines.isEmpty else { return ([], [], 0, 0) }
        if lyricWindowTrackID != trackID {
            lyricWindowTrackID = trackID
            lyricWindowStart = -1
        }
        // 与系统 Now Playing 锁屏主卡片保持一致：直接取 LyricsCursor 的 activeIndex，
        // 它在主线程按时钟自动推进，不依赖可能滞后的 player.progress。
        var active = player.lyricsCursor.activeIndex
        if active == nil {
            let position = player.lyricsCursor.playbackTime
            for (index, line) in lines.enumerated() where line.time <= position + 0.15 {
                active = index
            }
        }
        let activeLine: Int
        if let candidate = active, lines.indices.contains(candidate) {
            activeLine = candidate
        } else if let fallback = lines.lastIndex(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.time <= time + 0.15 }) {
            activeLine = fallback
        } else {
            return ([], [], 0, 0)
        }
        // 二改：插件 v90 的五行稳定窗口——active 位于
        // [windowStart+2, windowStart+3] 时窗口不移动，越界才重置到 active-2。
        // 否则 active 会落到局部第 4 行，锁屏卡片只剩上一行+当前行、下方留空。
        let maxStart = max(0, lines.count - 5)
        if lyricWindowStart < 0 || lyricWindowStart > maxStart
            || (activeLine < lyricWindowStart + 2 || activeLine > lyricWindowStart + 3) {
            lyricWindowStart = max(0, min(activeLine - 2, maxStart))
        }
        let start = lyricWindowStart
        let end = min(lines.count, start + 5)
        guard start < end else { return ([], [], 0, 0) }
        let slice = Array(lines[start..<end])
        let texts = slice.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let times = slice.map { $0.time }
        let local = max(0, min(activeLine - start, texts.count - 1))
        return (texts, times, start, local)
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
            self.forceNextUpdate()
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