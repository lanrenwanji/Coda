#if os(iOS)
import AVKit
import ActivityKit
import Combine
import CoreFoundation
import Foundation
import UIKit

/// 原生实现的锁屏 / 灵动岛实时活动宿主。
///
/// 二改：完整对齐 lanrenwanji/coda-plugins 的 `CodaLiveActivity.dylib` 宿主逻辑
/// （v99 / CodaVer LiveActivity 1.19）：
/// - `LyraLiveBackgroundKeeper` 粗略定位后台保活，避免 liveactivitiesd 禁止后台音频进程更新活动；
/// - didFinishLaunching / didBecomeActive / 配置变更 / willTerminate 生命周期；
/// - 锁屏显示、灵动岛显示、锁屏歌词独立配置，任意一项关闭即收起整个实时活动；
/// - 0.2 秒轮询 + critical 0.15s / 非 critical 0.35s 节流 + 串行更新队列 + 3900 字节体积保护；
/// - 声纹 0.3~0.75 秒节流、wavePhase 0..63 递增；
/// - NowPlayingManager 最新封面直取（等价 CodaArtworkCapture）+ 128..48 / 0.5..0.12 / ≤2600 字节压缩；
/// - 五行歌词稳定窗口与 30 拍无歌自动结束、退出时同步清理全部残留活动。
@available(iOS 16.2, *)
@MainActor
public final class LyraLiveActivityController {
    public static let shared = LyraLiveActivityController()

    private var activity: Activity<LyraActivityAttributes>?
    private var timer: Timer?
    private var started = false
    private var lifecycleRegistered = false
    private var cancellables: Set<AnyCancellable> = []
    private let backgroundKeeper = LyraLiveBackgroundKeeper()

    // MARK: 宿主状态（与 CodaLiveActivity.swift 对应）
    private var emptyTicks = 0
    private var lastTrackKey = ""
    private var lastPushedTitle = ""
    private var lastPushedSubtitle = ""
    private var lastPushedPlaying = false
    private var lastPushedArtworkBase64: String?
    private var lastPushedLoved = false
    private var lastPushedDuration: Double = -1
    private var lastPushedElapsed: Double = 0
    private var lastPushedTimestamp = Date()
    private var lastPushedShowLock: Bool?
    private var lastPushedShowIsland: Bool?
    private var lastPushedShowLockLyrics: Bool?
    private var lastPushedLyricKey = ""
    private var lastPushedLyricIndex: Int?

    private var waveLevels: [Double]?
    private var wavePhase = 0
    private var lastWavePush = Date.distantPast

    private var pendingState: LyraActivityAttributes.ContentState?
    private var pendingCritical = false
    private var isUpdating = false
    private var lastUpdateStart = Date.distantPast

    // MARK: 封面
    private var artworkTrackID: Int?
    private var artworkBase64: String?
    private var artworkCache: [Int: String] = [:]
    private var artworkLoadingTrackID: Int?
    private var artworkTriedCapturedTrackID: Int?
    private var artworkRetryAt: Date = .distantPast
    private var artworkFailures = 0

    /// 二改：移植插件 v85/v86/v88/v90 的五行歌词稳定窗口。
    private var lyricWindowStart = -1
    private var lyricWindowTrackID: Int?

    private init() {}

    // MARK: 配置

    private var configEnabled: Bool {
        let settings = SettingsManager.shared
        return settings.liveActivityEnabled
            && settings.liveActivityLockScreenEnabled
            && settings.liveActivityDynamicIslandEnabled
    }

    private var lockScreenEnabled: Bool { SettingsManager.shared.liveActivityLockScreenEnabled }
    private var dynamicIslandEnabled: Bool { SettingsManager.shared.liveActivityDynamicIslandEnabled }
    private var lockScreenLyricsEnabled: Bool { SettingsManager.shared.lockScreenLyricsEnabled }

    // MARK: 生命周期

    /// 主 App 启动入口（LyraLiveHost.startLiveActivity）。
    public func start() {
        registerLifecycleIfNeeded()
        startIfNeeded()
    }

    private func registerLifecycleIfNeeded() {
        guard !lifecycleRegistered else { return }
        lifecycleRegistered = true
        registerDarwinObservers()

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didFinishLaunchingNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startIfNeeded() }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startIfNeeded() }
        }
        center.addObserver(forName: Notification.Name("LyraLiveActivityConfigChanged"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshConfig() }
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.terminate() }
        }
    }

    /// 配置变更即时生效：开启则启动，关闭则收起全部活动。
    public func refreshConfig() {
        if configEnabled {
            startIfNeeded()
        } else {
            end()
        }
    }

    public func startIfNeeded() {
        registerLifecycleIfNeeded()
        guard configEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            end()
            return
        }
        if !started {
            started = true
            timer?.invalidate()
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            if cancellables.isEmpty {
                observePlayer()
            }
            RunLog.info(.playback, "Lyra 实时活动宿主已启动")
        }
        if activity == nil {
            // 沿用已有活动；若之前异常残留了多条，只保留一条，其余清掉。
            let existing = Activity<LyraActivityAttributes>.activities
            if let first = existing.first {
                activity = first
                backgroundKeeper.start()
                for extra in existing.dropFirst() {
                    Task { await extra.end(nil, dismissalPolicy: .immediate) }
                }
            }
        }
        tick()
    }

    /// 切歌/暂停/歌词变化时立刻刷新实时活动，不依赖 0.2 秒轮询。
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

    public func terminate() {
        let current = activity
        let leftovers = Activity<LyraActivityAttributes>.activities
        backgroundKeeper.stop()
        started = false
        timer?.invalidate()
        timer = nil
        activity = nil
        pendingState = nil
        pendingCritical = false
        guard current != nil || !leftovers.isEmpty else { return }
        var endedIDs = Set<String>()
        if let current {
            endedIDs.insert(current.id)
            Task.detached {
                await current.end(nil, dismissalPolicy: .immediate)
            }
        }
        for leftover in leftovers where !endedIDs.contains(leftover.id) {
            Task.detached {
                await leftover.end(nil, dismissalPolicy: .immediate)
            }
        }
        // 进程即将退出，短暂驱动主 RunLoop 等 ActivityKit 完成 end（对应插件 CodaExit.swift）。
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    }

    // MARK: - Deep link / Darwin notifications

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
        lastUpdateStart = .distantPast
    }

    private func tick() {
        guard configEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            end()
            return
        }
        let player = PlayerService.shared
        guard let track = player.currentTrack else {
            emptyTicks += 1
            if emptyTicks >= 30 {
                end()
            }
            return
        }
        emptyTicks = 0

        let now = Date()
        let elapsed = max(0, player.progress)
        let duration = max(player.duration, track.duration)
        let playing = player.isPlaying
        let loved = AccountStore.shared.isLiked(track.id)
        let showLock = lockScreenEnabled
        let showIsland = dynamicIslandEnabled
        let showLyrics = lockScreenLyricsEnabled
        let subtitle = track.artistNames.isEmpty ? "Lyra" : track.artistNames

        let trackKey = "\(track.id)|\(track.name)|\(subtitle)|\(Int(duration.rounded()))"
        let trackChanged = trackKey != lastTrackKey
        if trackChanged {
            lastTrackKey = trackKey
            artworkBase64 = artworkCache[track.id]
            artworkLoadingTrackID = nil
            artworkTriedCapturedTrackID = nil
            lyricWindowTrackID = track.id
            lyricWindowStart = -1
            waveLevels = nil
            lastPushedLyricKey = ""
            lastPushedLyricIndex = nil
        }

        prepareArtwork(for: track)

        let snapshot: (texts: [String], times: [Double], base: Int, active: Int)
        if showLyrics {
            snapshot = lyricSnapshot(player: player, trackID: track.id, at: elapsed)
        } else {
            snapshot = ([], [], 0, 0)
        }
        let lyricKey: String = {
            guard showLyrics, !snapshot.texts.isEmpty else { return "" }
            let times = snapshot.times.map { String(format: "%.2f", $0) }.joined(separator: ",")
            return times + "|" + snapshot.texts.joined(separator: "\u{1F}")
        }()
        let lyricIndex: Int? = showLyrics && !snapshot.texts.isEmpty ? snapshot.active : nil

        // 声纹：与插件一致，0.3 秒起，变化超过 0.025 或距上次 >=0.75 秒才推一次。
        var spectrum: [Double] = []
        if playing {
            let audio = AudioSpectrum.shared
            spectrum = (0..<AudioSpectrum.bandCount).map { Double(audio.level(at: $0)) }
            spectrum.append(Double(audio.backgroundLevel(at: 0)))
        }
        let waveInterval = now.timeIntervalSince(lastWavePush)
        let waveMoved: Bool = {
            guard spectrum.count == 5, let old = waveLevels, old.count == 5 else { return true }
            for index in 0..<5 where abs(old[index] - spectrum[index]) > 0.025 {
                return true
            }
            return false
        }()
        let waveDue = playing && !spectrum.isEmpty && waveInterval >= 0.3 && (waveMoved || waveInterval >= 0.75)
        if waveDue {
            waveLevels = spectrum
            wavePhase = (wavePhase + 1) % 64
            lastWavePush = now
        }

        if activity == nil {
            var state = makeState(
                track: track, subtitle: subtitle, playing: playing, duration: duration,
                elapsed: elapsed, loved: loved, now: now, showLock: showLock,
                showIsland: showIsland, showLyrics: showLyrics, snapshot: snapshot,
                lyricIndex: lyricIndex
            )
            fitStateForDelivery(&state)
            requestActivity(
                state: state, title: track.name, subtitle: subtitle, playing: playing,
                duration: duration, elapsed: elapsed, loved: loved, showLock: showLock,
                showIsland: showIsland, showLyrics: showLyrics, lyricKey: lyricKey,
                lyricIndex: lyricIndex, now: now
            )
            return
        }

        let expectedElapsed: Double = {
            let advance = lastPushedPlaying ? max(0, now.timeIntervalSince(lastPushedTimestamp)) : 0
            return lastPushedElapsed + advance
        }()
        let seeked = abs(elapsed - expectedElapsed) > 2.5 && duration > 0.5
        let artChanged = artworkBase64 != lastPushedArtworkBase64
        let loveChanged = loved != lastPushedLoved
        let durationChanged = abs(duration - lastPushedDuration) > 0.5
        let subtitleChanged = subtitle != lastPushedSubtitle
        let titleChanged = track.name != lastPushedTitle
        let surfaceChanged = showLock != lastPushedShowLock
            || showIsland != lastPushedShowIsland
            || showLyrics != lastPushedShowLockLyrics
        let lyricLineChanged = lyricIndex != lastPushedLyricIndex
        let lyricBlockChanged = lyricKey != lastPushedLyricKey
        let critical = trackChanged || playing != lastPushedPlaying || artChanged
            || loveChanged || durationChanged || seeked || surfaceChanged

        guard lyricBlockChanged || lyricLineChanged || titleChanged || subtitleChanged || critical || waveDue else {
            return
        }

        var state = makeState(
            track: track, subtitle: subtitle, playing: playing, duration: duration,
            elapsed: elapsed, loved: loved, now: now, showLock: showLock,
            showIsland: showIsland, showLyrics: showLyrics, snapshot: snapshot,
            lyricIndex: lyricIndex
        )
        // ActivityKit state 体积上限 4KB：超出时逐级缩小封面而不是直接丢弃。
        fitStateForDelivery(&state)
        markPushed(
            title: track.name, subtitle: subtitle, playing: playing, duration: duration,
            elapsed: elapsed, loved: loved, showLock: showLock, showIsland: showIsland,
            showLyrics: showLyrics, lyricKey: lyricKey, lyricIndex: lyricIndex,
            artwork: state.artworkBase64, now: now
        )
        enqueueUpdate(state, critical: critical || lyricLineChanged)
    }

    private func requestActivity(
        state: LyraActivityAttributes.ContentState,
        title: String, subtitle: String, playing: Bool, duration: Double, elapsed: Double,
        loved: Bool, showLock: Bool, showIsland: Bool, showLyrics: Bool,
        lyricKey: String, lyricIndex: Int?, now: Date
    ) {
        // 固定属性：一条实时活动贯穿整个播放会话，切歌只更新内容。
        let attributes = LyraActivityAttributes(trackID: 0, trackKey: "lyra")
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            let requested = try Activity.request(attributes: attributes, content: content, pushType: nil)
            activity = requested
            markPushed(
                title: title, subtitle: subtitle, playing: playing, duration: duration,
                elapsed: elapsed, loved: loved, showLock: showLock, showIsland: showIsland,
                showLyrics: showLyrics, lyricKey: lyricKey, lyricIndex: lyricIndex,
                artwork: state.artworkBase64, now: now
            )
            lastWavePush = now
            waveLevels = nil
            backgroundKeeper.start()
            RunLog.info(.playback, "已开启实时活动: \(title)")
        } catch {
            activity = nil
            RunLog.info(.playback, "开启实时活动失败: \(error.localizedDescription)")
        }
    }

    private func markPushed(
        title: String, subtitle: String, playing: Bool, duration: Double, elapsed: Double,
        loved: Bool, showLock: Bool, showIsland: Bool, showLyrics: Bool,
        lyricKey: String, lyricIndex: Int?, artwork: String?, now: Date
    ) {
        lastPushedTitle = title
        lastPushedSubtitle = subtitle
        lastPushedPlaying = playing
        lastPushedDuration = duration
        lastPushedElapsed = elapsed
        lastPushedTimestamp = now
        lastPushedLoved = loved
        lastPushedShowLock = showLock
        lastPushedShowIsland = showIsland
        lastPushedShowLockLyrics = showLyrics
        lastPushedLyricKey = lyricKey
        lastPushedLyricIndex = lyricIndex
        lastPushedArtworkBase64 = artwork
    }

    /// 串行更新队列：与插件一致，critical 最小间隔 0.15s，非 critical 0.35s，
    /// 等待期间只保留最新一份 state，避免旧状态覆盖新封面或排队堆积。
    private func enqueueUpdate(_ state: LyraActivityAttributes.ContentState, critical: Bool) {
        guard activity != nil else { return }
        pendingState = state
        if critical { pendingCritical = true }
        guard !isUpdating else { return }
        isUpdating = true
        Task { @MainActor [weak self] in
            while let next = self?.pendingState {
                guard let self, let activity = self.activity else { break }
                let minGap: TimeInterval = self.pendingCritical ? 0.15 : 0.35
                let since = Date().timeIntervalSince(self.lastUpdateStart)
                if since < minGap {
                    try? await Task.sleep(nanoseconds: UInt64((minGap - since) * 1_000_000_000))
                    continue
                }
                self.pendingState = nil
                self.pendingCritical = false
                self.lastUpdateStart = Date()
                await activity.update(ActivityContent(state: next, staleDate: nil))
            }
            self?.isUpdating = false
        }
    }

    /// 与插件 end() 一致：停止保活、停表、清空全部状态，并结束当前与所有残留活动（300ms 后补清一次）。
    private func end() {
        backgroundKeeper.stop()
        started = false
        timer?.invalidate()
        timer = nil
        guard activity != nil || !Activity<LyraActivityAttributes>.activities.isEmpty else { return }

        lastTrackKey = ""
        lastPushedTitle = ""
        lastPushedSubtitle = ""
        lastPushedPlaying = false
        lastPushedArtworkBase64 = nil
        lastPushedLoved = false
        lastPushedDuration = -1
        lastPushedElapsed = 0
        lastPushedTimestamp = Date()
        lastPushedShowLock = nil
        lastPushedShowIsland = nil
        lastPushedShowLockLyrics = nil
        lastPushedLyricKey = ""
        lastPushedLyricIndex = nil
        pendingState = nil
        pendingCritical = false
        lastUpdateStart = .distantPast
        waveLevels = nil
        wavePhase = 0
        lastWavePush = .distantPast
        emptyTicks = 0
        lyricWindowStart = -1
        lyricWindowTrackID = nil

        if let current = activity {
            activity = nil
            Task { await current.end(nil, dismissalPolicy: .immediate) }
        }
        for leftover in Activity<LyraActivityAttributes>.activities {
            Task { await leftover.end(nil, dismissalPolicy: .immediate) }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            for leftover in Activity<LyraActivityAttributes>.activities {
                await leftover.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func makeState(
        track: Track,
        subtitle: String,
        playing: Bool,
        duration: Double,
        elapsed: Double,
        loved: Bool,
        now: Date,
        showLock: Bool,
        showIsland: Bool,
        showLyrics: Bool,
        snapshot: (texts: [String], times: [Double], base: Int, active: Int),
        lyricIndex: Int?
    ) -> LyraActivityAttributes.ContentState {
        var state = LyraActivityAttributes.ContentState()
        state.title = track.name
        state.subtitle = subtitle
        state.isPlaying = playing
        state.artworkBase64 = artworkBase64
        state.elapsed = elapsed
        state.duration = duration
        state.timestamp = now
        state.isLoved = loved
        state.showLyrics = showLyrics
        state.showLockLyrics = showLyrics
        state.showLockScreen = showLock
        state.showDynamicIsland = showIsland
        if showLyrics {
            state.lyricTexts = snapshot.texts
            state.lyricTimes = snapshot.times
            state.lyricBase = snapshot.base
            state.lyricActive = snapshot.active
            state.lyricIndex = lyricIndex
        } else {
            state.lyricTexts = []
            state.lyricTimes = []
            state.lyricBase = 0
            state.lyricActive = 0
            state.lyricIndex = nil
        }
        state.waveLevels = waveLevels ?? []
        state.wavePhase = Double(wavePhase)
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
        // 插件 v90 五行稳定窗口：active 位于 [windowStart+2, windowStart+3] 时窗口不移动，
        // 越界才重置到 active-2。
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

    /// 在 ActivityKit 4KB 预算内尽量保留封面：超出时逐级压缩，而非清空封面。
    private func fitStateForDelivery(_ state: inout LyraActivityAttributes.ContentState) {
        if let encoded = try? JSONEncoder().encode(state), encoded.count <= 3_900 { return }
        guard let artwork = state.artworkBase64,
              let data = Data(base64Encoded: artwork),
              let image = UIImage(data: data) else {
            state.artworkBase64 = nil
            return
        }
        state.artworkBase64 = nil
        let baseBytes = (try? JSONEncoder().encode(state))?.count ?? 0
        var limit = 3_900 - baseBytes - 40
        while limit >= 320 {
            if let smaller = Self.encodedArtwork(image, maxEncodedLength: limit) {
                state.artworkBase64 = smaller
                if let encoded = try? JSONEncoder().encode(state), encoded.count <= 3_900 { return }
                state.artworkBase64 = nil
            }
            limit = limit * 3 / 4
        }
    }

    private func prepareArtwork(for track: Track) {
        let now = Date()
        if artworkTrackID != track.id {
            artworkTrackID = track.id
            artworkBase64 = artworkCache[track.id]
            artworkLoadingTrackID = nil
            artworkTriedCapturedTrackID = nil
            artworkRetryAt = .distantPast
            artworkFailures = 0
        }
        // 二改：优先直接取系统 Now Playing 刚下载的原图（等价插件 CodaArtworkCapture）。
        if artworkTriedCapturedTrackID != track.id,
           let captured = NowPlayingManager.shared.latestArtwork(for: track.id) {
            artworkTriedCapturedTrackID = track.id
            if let encoded = Self.encodedArtwork(captured, maxEncodedLength: 2_600) {
                storeArtwork(encoded, for: track.id)
                return
            }
        }
        guard artworkBase64 == nil else { return }
        // 下载中不重复发起；失败后按退避间隔重试（后台网络偶发失败也能补上封面）。
        guard artworkLoadingTrackID != track.id, now >= artworkRetryAt else { return }
        guard let pic = track.album.picUrl, !pic.isEmpty else { return }
        var urls: [URL] = []
        if let resized = pic.resizedImageURL(300) { urls.append(resized) }
        if let original = URL(string: pic), !urls.contains(original) { urls.append(original) }
        guard !urls.isEmpty else { return }

        let trackID = track.id
        artworkLoadingTrackID = trackID

        Task { @MainActor in
            var image: UIImage?
            for url in urls {
                if let loaded = await ImageCache.shared.image(for: url) { image = loaded; break }
            }
            guard self.artworkTrackID == trackID else { return }
            self.artworkLoadingTrackID = nil
            guard let image, let encoded = Self.encodedArtwork(image, maxEncodedLength: 2_600) else {
                self.artworkFailures += 1
                self.artworkRetryAt = Date().addingTimeInterval(min(15, 2 * Double(self.artworkFailures)))
                return
            }
            self.storeArtwork(encoded, for: trackID)
            self.forceNextUpdate()
            self.tick()
        }
    }

    private func storeArtwork(_ encoded: String, for trackID: Int) {
        artworkCache[trackID] = encoded
        if artworkCache.count > 40 {
            artworkCache = [trackID: encoded]
        }
        artworkBase64 = encoded
    }

    /// 插件 v96：state 有体积预算，方图按 128..48 / 0.5..0.12 逐级压到 2600 字符以内。
    private static func encodedArtwork(_ image: UIImage, maxEncodedLength: Int) -> String? {
        for side in [128, 112, 96, 84, 72, 64, 56, 48] as [CGFloat] {
            let target = square(image, side: side)
            for quality in [0.5, 0.4, 0.32, 0.25, 0.18, 0.12] as [CGFloat] {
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
        format.scale = 1.0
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
        MainActor.assumeIsolated { NowPlayingManager.shared.prepareForSystemPresentation() }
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