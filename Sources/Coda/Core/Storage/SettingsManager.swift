import Combine
import SwiftUI

enum AudioQuality: String, CaseIterable, Identifiable, Codable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    /// The one name every platform's tier is shown by. A platform's own
    /// product name (超清母带, 蝰蛇全景声…) is only added beside it, through
    /// `brandName(_:)`, so one platform's brand never names another's file.
    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "全景声")
        case .jymaster: return String(localized: "母带")
        }
    }

    /// The platform's own name for a tier the unified name covers for
    /// several different products; nil where the unified name is enough.
    func brandName(_ provider: MusicProvider) -> String? {
        switch (provider, self) {
        case (.netease, .jymaster): return String(localized: "超清母带")
        case (.netease, .sky): return String(localized: "沉浸环绕声")
        case (.kugou, .jymaster): return String(localized: "蝰蛇超清")
        case (.kugou, .sky): return String(localized: "蝰蛇全景声")
        default: return nil
        }
    }
}

/// Downloads come from custom sources, which offer the LX tiers.
enum DownloadQuality: String, CaseIterable, Identifiable {
    case followPlayback
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case master

    var id: String { rawValue }

    /// Nil follows the playback preference.
    var fixedQuality: AudioQuality? {
        switch self {
        case .followPlayback: return nil
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        }
    }

    var displayName: String {
        fixedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "跟随播放音质")
    }

    static var fixedChoices: [DownloadQuality] { allCases.filter { $0 != .followPlayback } }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭")
        case .romaji: return String(localized: "罗马音")
        case .furigana: return String(localized: "汉字读音")
        }
    }
}

/// Where playback looks for a stream once nothing local plays.
enum PlaybackSourceMode: String, CaseIterable, Identifiable, Sendable {
    /// The platforms' own interfaces and the custom sources, asked at once.
    case auto
    /// Only the platforms' own interfaces.
    case official
    /// Only the imported custom sources.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .official: return String(localized: "官方")
        case .custom: return String(localized: "自定义")
        }
    }

    var summary: String {
        switch self {
        case .auto: return String(localized: "同时查询所有已启用平台的官方接口与自定义音源，最先返回且满足期望音质的音源用于播放。")
        case .official: return String(localized: "同时查询所有已启用平台的官方接口（含登录与游客状态），最先返回且满足期望音质的平台用于播放。")
        case .custom: return String(localized: "只使用已启用的自定义音源，所有歌曲都从自定义音源获取。")
        }
    }

    var usesOfficial: Bool { self != .custom }
    var usesCustom: Bool { self != .official }
}

/// One stop on the expected-quality slider. Spatial audio is a separate
/// switch, since it is a different mix rather than a higher tier.
enum PlaybackQualityLevel: String, CaseIterable, Identifiable, Sendable {
    case standard, higher, exhigh, lossless, hires, master, highest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "Hi-Res")
        case .master: return String(localized: "母带")
        case .highest: return String(localized: "最高")
        }
    }

    /// What the stop asks for, for the label under the slider.
    var detail: String {
        switch self {
        case .standard: return String(localized: "128 kbps")
        case .higher: return String(localized: "192 kbps")
        case .exhigh: return String(localized: "320 kbps")
        case .lossless: return String(localized: "16 bit / 44.1 kHz")
        case .hires: return String(localized: "24 bit 及以上")
        case .master: return String(localized: "母带音质，没有时取最好的一档")
        case .highest: return String(localized: "取能播放的最高一档")
        }
    }

    /// The fixed tier, or nil for "always the highest".
    var quality: AudioQuality? {
        switch self {
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master: return .jymaster
        case .highest: return nil
        }
    }

    init(quality: AudioQuality, alwaysHighest: Bool) {
        if alwaysHighest { self = .highest; return }
        switch quality {
        case .standard: self = .standard
        case .higher: self = .higher
        case .exhigh: self = .exhigh
        case .lossless: self = .lossless
        case .hires, .jyeffect, .sky: self = .hires
        case .jymaster: self = .master
        }
    }
}

/// 二改：底栏样式（原始版本 / Safari 风格）。
/// 二改：播放页歌词样式（QQ 音乐「深色轻盈 / 浅色轻盈」/ 网易云「流光渐变」/ 经典纯白逐字）。
enum LyraLyricStyle: String, CaseIterable, Identifiable {
    case qqDark = "qqDark"
    /// 旧版本保存的「浅色轻盈」，仅用于迁移到统一的「轻盈」，不再出现在设置列表。
    case qqLight = "qqLight"
    case aurora
    case classic

    var id: String { rawValue }

    /// 二改：只保留一个「轻盈」，不再区分深色/浅色。
    static var allCases: [LyraLyricStyle] { [.qqDark, .aurora, .classic] }

    var displayName: String {
        switch self {
        case .qqDark, .qqLight: return "轻盈"
        case .aurora: return "流光渐变"
        case .classic: return "经典"
        }
    }

    var isQQ: Bool { self == .qqDark || self == .qqLight }
}

enum LyraBottomBarStyle: String, CaseIterable, Identifiable {
    case original
    case safari

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .original: return "原始版本"
        case .safari: return "Safari 风格"
        }
    }
}

/// 二改：播放页进度条装扮，对应 QQ 音乐「进度条装扮」的四种状态。
enum LyraProgressBarStyle: String, CaseIterable, Identifiable {
    case none
    case beatSteps
    case breathingWave
    case flowingMelody

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "无"
        case .beatSteps: return "动感音阶"
        case .breathingWave: return "呼吸音浪"
        case .flowingMelody: return "灵动旋律"
        }
    }

    var detail: String {
        switch self {
        case .none: return "简洁的经典进度条"
        case .beatSteps: return "频谱随节拍跃动，看见音乐的起伏"
        case .breathingWave: return "音浪层层铺展，随旋律起伏"
        case .flowingMelody: return "频谱线条随旋律起伏，交错流转"
        }
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        static let highestQuality = "settings.alwaysHighestAudioQuality"
        static let preferSpatialAudio = "settings.preferSpatialAudio"
        static let autoPreferSource = "settings.autoPreferSource"  // replaced by `sourceMode`
        static let sourceMode = "settings.playbackSourceMode"
        static let wifiQuality = "settings.wifiPlaybackQuality"
        static let cellularQuality = "settings.cellularPlaybackQuality"
        static let downloadQuality = "settings.downloadQuality"
        static let appearance = "settings.appearance"
        static let showTranslation = "settings.showLyricsTranslation"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        /// Removed settings from older builds, deleted at launch.
        static let legacySourceKeys = ["settings.enableUnblock", "settings.enabledUnblockSources"]
        static let autoCheckUpdates = "settings.autoCheckUpdates"
        static let desktopLyrics = "settings.showDesktopLyrics"
        static let lyraBottomBarStyle = "settings.lyraBottomBarStyle"
        static let lyraLyricStyle = "settings.lyraLyricStyle"
        static let lyraProgressBarStyle = "settings.lyraProgressBarStyle"
        static let lyraQQDefault = "settings.lyraQQDefault"
        static let liveActivityEnabled = "settings.liveActivityEnabled"
        static let liveActivityLockScreenEnabled = "settings.liveActivityLockScreenEnabled"
        static let liveActivityDynamicIslandEnabled = "settings.liveActivityDynamicIslandEnabled"
        static let lockScreenLyricsEnabled = "settings.lockScreenLyricsEnabled"
        static let automix = "settings.automixEnabled"
        /// Removed with the old macOS AutoMix stack, deleted at launch.
        static let legacyAutoMixKeys = [
            "settings.automixTransitions", "settings.automixOrder",
            "settings.loudnessCompensation", "settings.audioCacheLimit",
        ]
        #if os(iOS)
        static let motionCover = "settings.motionCover"
        static let motionCoverLowData = "settings.motionCoverLowData"
        static let keepNowPlayingAwake = "settings.keepNowPlayingAwake"
        static let mixWithOtherApps = "settings.mixWithOtherApps"
        static let shakeToRotate = "settings.shakeToRotate"
        #endif
        static let fuzzySearchEnabled = "settings.fuzzySearchEnabled"
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let wideCoverFlowEnabled = "settings.wideCoverFlowEnabled"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
        static let imageCacheSizeMB = "settings.imageCacheSizeMB"
    }

    /// The tier the current network asks for. Set by the network's slider;
    /// a direct change (picking a tier while playing) becomes that slider's value.
    @Published var audioQuality: AudioQuality {
        didSet {
            RunLog.setting("播放音质", oldValue, audioQuality)
            UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality)
            storeActiveLevel()
        }
    }

    @Published var alwaysHighestAudioQuality: Bool {
        didSet {
            RunLog.setting("始终最高音质", oldValue, alwaysHighestAudioQuality)
            UserDefaults.standard.set(alwaysHighestAudioQuality, forKey: Keys.highestQuality)
            storeActiveLevel()
        }
    }

    /// Expected quality on Wi-Fi and wired networks.
    @Published var wifiPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("Wi-Fi 播放音质", oldValue, wifiPlaybackQuality)
            UserDefaults.standard.set(wifiPlaybackQuality.rawValue, forKey: Keys.wifiQuality)
            if !usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Expected quality on cellular, a personal hotspot or Low Data Mode.
    @Published var cellularPlaybackQuality: PlaybackQualityLevel {
        didSet {
            RunLog.setting("蜂窝网络播放音质", oldValue, cellularPlaybackQuality)
            UserDefaults.standard.set(cellularPlaybackQuality.rawValue, forKey: Keys.cellularQuality)
            if usesCellularQuality, !isApplyingLevel { applyActiveLevel() }
        }
    }

    /// Whether the current network is metered, so the cellular slider applies.
    @Published private(set) var usesCellularQuality = false

    /// Asks for the spatial mix (Dolby Atmos and the like) first, whatever
    /// the slider says, and plays the slider's tier when a song has none.
    @Published var preferSpatialAudio: Bool {
        didSet { RunLog.setting("优先空间音频", oldValue, preferSpatialAudio); UserDefaults.standard.set(preferSpatialAudio, forKey: Keys.preferSpatialAudio) }
    }

    @Published var playbackSourceMode: PlaybackSourceMode {
        didSet { RunLog.setting("音源模式", oldValue, playbackSourceMode); UserDefaults.standard.set(playbackSourceMode.rawValue, forKey: Keys.sourceMode) }
    }

    private var isApplyingLevel = false

    var activePlaybackQuality: PlaybackQualityLevel {
        usesCellularQuality ? cellularPlaybackQuality : wifiPlaybackQuality
    }

    /// Set once the first network report has arrived; until then the Wi-Fi
    /// slider is assumed.
    private var knowsNetwork = false

    /// Follows the network the device is on: the matching slider becomes the
    /// playback preference. The first report always applies, since the tier
    /// restored from the last session may belong to the other network.
    func updateNetwork(metered: Bool) {
        guard !knowsNetwork || metered != usesCellularQuality else { return }
        let previous = activePlaybackQuality
        knowsNetwork = true
        usesCellularQuality = metered
        applyActiveLevel()
        let level = activePlaybackQuality
        RunLog.info(.settings, "当前网络：\(metered ? "蜂窝/计费网络" : "Wi-Fi/常规网络")，期望音质 \(level.title)")
        if level != previous { networkQualityChanged.send(level) }
    }

    /// The expected tier changed because the device moved to another kind of
    /// network; the player moves the song that is playing to it.
    let networkQualityChanged = PassthroughSubject<PlaybackQualityLevel, Never>()

    private func applyActiveLevel() {
        let level = activePlaybackQuality
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        if let quality = level.quality {
            if alwaysHighestAudioQuality { alwaysHighestAudioQuality = false }
            if audioQuality != quality { audioQuality = quality }
        } else if !alwaysHighestAudioQuality {
            alwaysHighestAudioQuality = true
        }
    }

    private func storeActiveLevel() {
        guard !isApplyingLevel else { return }
        let level = PlaybackQualityLevel(quality: audioQuality, alwaysHighest: alwaysHighestAudioQuality)
        isApplyingLevel = true
        defer { isApplyingLevel = false }
        if usesCellularQuality {
            if cellularPlaybackQuality != level { cellularPlaybackQuality = level }
        } else if wifiPlaybackQuality != level {
            wifiPlaybackQuality = level
        }
    }

    var preferredPlaybackQuality: AudioQuality {
        alwaysHighestAudioQuality ? .jymaster : audioQuality
    }

    /// Kept per device: what fits one device's storage may not fit another's.
    @Published var downloadQuality: DownloadQuality {
        didSet { RunLog.setting("下载音质", oldValue, downloadQuality); UserDefaults.standard.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    /// The level new downloads request. Following playback maps "always
    /// highest" to the best tier a custom source can serve.
    var preferredDownloadQuality: AudioQuality {
        if let fixed = downloadQuality.fixedQuality { return fixed }
        return alwaysHighestAudioQuality ? .hires : audioQuality
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    @Published var enableAudioCache: Bool {
        didSet { RunLog.setting("歌曲缓存", oldValue, enableAudioCache); UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { RunLog.setting("自动缓存上限", oldValue, audioCacheAutomatic); UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    /// 二改 beta50：图片缓存上限（MB），超出后按最早访问时间清理旧缓存。
    static let imageCacheSizeOptionsMB = [100, 256, 512, 1_024]
    static let defaultImageCacheSizeMB = 512

    static func normalizedImageCacheSizeMB(_ value: Int) -> Int {
        imageCacheSizeOptionsMB.min(by: { abs($0 - value) < abs($1 - value) }) ?? defaultImageCacheSizeMB
    }

    @Published var imageCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedImageCacheSizeMB(imageCacheSizeMB)
            guard normalizedValue == imageCacheSizeMB else {
                imageCacheSizeMB = normalizedValue
                return
            }
            RunLog.setting("图片缓存上限", oldValue, imageCacheSizeMB)
            UserDefaults.standard.set(imageCacheSizeMB, forKey: Keys.imageCacheSizeMB)
            let bytes = Int64(imageCacheSizeMB) * 1_000_000
            Task { try? await ImageCache.shared.setMaximumDiskBytes(bytes) }
        }
    }

    /// Light, dark, or following the system. Per device: never taken from sync.
    @Published var appearance: AppAppearance {
        didSet { RunLog.setting("主题", oldValue, appearance); UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }


    @Published var showLyricsTranslation: Bool {
        didSet { RunLog.setting("歌词翻译", oldValue, showLyricsTranslation); UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// Check for updates on launch. When off, no update sheet appears
    /// automatically; the user can still check manually (#42).
    @Published var autoCheckUpdates: Bool {
        didSet {
            RunLog.setting("自动检查更新", oldValue, autoCheckUpdates)
            UserDefaults.standard.set(autoCheckUpdates, forKey: Keys.autoCheckUpdates)
            #if os(macOS)
            UpdaterManager.shared.setAutomaticChecks(autoCheckUpdates)
            #endif
        }
    }

    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { RunLog.setting("日语歌词注音", oldValue, lyricsAnnotation); UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting when the song has verbatim
    /// (yrc) lyrics; falls back to line highlighting when it doesn't.
    @Published private(set) var verbatimLyrics = true

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { RunLog.setting("桌面歌词", oldValue, showDesktopLyrics); UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }
    // MARK: - 二改：底栏样式 / 锁屏与灵动岛实时活动

    /// 底栏样式：原始版本、Safari 风格（悬浮胶囊）。
    @Published var bottomBarStyle: LyraBottomBarStyle {
        didSet { RunLog.setting("底栏样式", oldValue.rawValue, bottomBarStyle.rawValue); UserDefaults.standard.set(bottomBarStyle.rawValue, forKey: Keys.lyraBottomBarStyle) }
    }

    /// 二改：播放页歌词样式，默认流光渐变。
    @Published var lyricStyle: LyraLyricStyle {
        didSet { RunLog.setting("歌词样式", oldValue.rawValue, lyricStyle.rawValue); UserDefaults.standard.set(lyricStyle.rawValue, forKey: Keys.lyraLyricStyle) }
    }

    /// 二改：播放页进度条装扮，默认关闭（简洁进度条）。
    @Published var progressBarStyle: LyraProgressBarStyle {
        didSet { RunLog.setting("进度条装扮", oldValue.rawValue, progressBarStyle.rawValue); UserDefaults.standard.set(progressBarStyle.rawValue, forKey: Keys.lyraProgressBarStyle) }
    }

    /// 锁屏 / 灵动岛实时活动总开关。
    @Published var liveActivityEnabled: Bool {
        didSet {
            RunLog.setting("实时活动", oldValue, liveActivityEnabled)
            UserDefaults.standard.set(liveActivityEnabled, forKey: Keys.liveActivityEnabled)
            NotificationCenter.default.post(name: Notification.Name("LyraLiveActivityConfigChanged"), object: nil)
        }
    }

    /// 二改：与 coda-plugins 宿主一致，锁屏显示与灵动岛显示分别可配；
    /// ActivityKit 无法只保留其中一个显示面，任意一项关闭时整个实时活动收起。
    @Published var liveActivityLockScreenEnabled: Bool {
        didSet {
            RunLog.setting("实时活动锁屏显示", oldValue, liveActivityLockScreenEnabled)
            UserDefaults.standard.set(liveActivityLockScreenEnabled, forKey: Keys.liveActivityLockScreenEnabled)
            NotificationCenter.default.post(name: Notification.Name("LyraLiveActivityConfigChanged"), object: nil)
        }
    }

    @Published var liveActivityDynamicIslandEnabled: Bool {
        didSet {
            RunLog.setting("实时活动灵动岛显示", oldValue, liveActivityDynamicIslandEnabled)
            UserDefaults.standard.set(liveActivityDynamicIslandEnabled, forKey: Keys.liveActivityDynamicIslandEnabled)
            NotificationCenter.default.post(name: Notification.Name("LyraLiveActivityConfigChanged"), object: nil)
        }
    }

    /// 实时活动锁屏卡片里显示滚动歌词。
    @Published var lockScreenLyricsEnabled: Bool {
        didSet {
            RunLog.setting("锁屏歌词", oldValue, lockScreenLyricsEnabled)
            UserDefaults.standard.set(lockScreenLyricsEnabled, forKey: Keys.lockScreenLyricsEnabled)
            NotificationCenter.default.post(name: Notification.Name("LyraLiveActivityConfigChanged"), object: nil)
        }
    }

    /// The AutoMix master switch (MeloX AutoMix, both platforms). Opt-in:
    /// AutoMix analyzes the upcoming track's audio, which costs CPU and,
    /// for streamed tracks, an extra download.
    @Published var automixEnabled: Bool {
        didSet { RunLog.setting("AutoMix", oldValue, automixEnabled); UserDefaults.standard.set(automixEnabled, forKey: Keys.automix) }
    }

    #if os(iOS)
    /// Keep the screen from auto-locking while the now-playing page is shown.
    @Published var keepNowPlayingAwake: Bool {
        didSet { RunLog.setting("播放页常亮", oldValue, keepNowPlayingAwake); UserDefaults.standard.set(keepNowPlayingAwake, forKey: Keys.keepNowPlayingAwake) }
    }

    /// Play alongside other apps' audio. The system does not treat a mixable
    /// app as the Now Playing app, so the lock screen and CarPlay lose the song.
    @Published var mixWithOtherApps: Bool {
        didSet { RunLog.setting("与其他应用同时播放", oldValue, mixWithOtherApps); UserDefaults.standard.set(mixWithOtherApps, forKey: Keys.mixWithOtherApps) }
    }

    /// Match albums with Apple Music's motion artwork and fill the iPhone
    /// player's artwork page with it. Experimental, so off until chosen.
    @Published var motionCoverEnabled: Bool {
        didSet { RunLog.setting("动态封面", oldValue, motionCoverEnabled); UserDefaults.standard.set(motionCoverEnabled, forKey: Keys.motionCover) }
    }

    /// 二改：允许在系统低数据模式下也下载动态封面（默认关闭，遵守低数据模式）。
    @Published var motionCoverLowDataEnabled: Bool {
        didSet { RunLog.setting("低数据模式下载动态封面", oldValue, motionCoverLowDataEnabled); UserDefaults.standard.set(motionCoverLowDataEnabled, forKey: Keys.motionCoverLowData) }
    }

    /// Shake the device to flip between portrait and landscape, even with
    /// the system orientation lock on.
    @Published var shakeToRotate: Bool {
        didSet { RunLog.setting("摇一摇切换横竖屏", oldValue, shakeToRotate); UserDefaults.standard.set(shakeToRotate, forKey: Keys.shakeToRotate) }
    }
    #endif

    /// 二改：搜索模糊搜索开关。开启后，精确关键词没有结果时会自动尝试
    /// 忽略标点空格、拼音及少量错别字等近似关键词；关闭时只按原词搜索。
    @Published var fuzzySearchEnabled: Bool {
        didSet { RunLog.setting("搜索模糊搜索", oldValue, fuzzySearchEnabled); UserDefaults.standard.set(fuzzySearchEnabled, forKey: Keys.fuzzySearchEnabled) }
    }

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { RunLog.setting("桌面歌词水平居中", oldValue, desktopLyricsCentered); UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    /// Whether Mac and iPad wide windows present supported library/song pages in Cover Flow.
    /// Defaults to true and persists across launches; iPhone landscape always shows Cover Flow.
    @Published var wideCoverFlowEnabled: Bool {
        didSet { RunLog.setting("宽屏封面流", oldValue, wideCoverFlowEnabled); UserDefaults.standard.set(wideCoverFlowEnabled, forKey: Keys.wideCoverFlowEnabled) }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    /// Retained for compatibility with existing views and older sync records.
    @Published private(set) var showMainWindowAmbientBackground = false

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }
    private init() {
        let defaults = UserDefaults.standard
        let storedQuality = defaults.string(forKey: Keys.quality).flatMap(AudioQuality.init) ?? .exhigh
        let storedHighest = defaults.bool(forKey: Keys.highestQuality)
        audioQuality = storedQuality
        alwaysHighestAudioQuality = storedHighest
        // Both networks start from the single preference older versions kept.
        let legacyLevel = PlaybackQualityLevel(quality: storedQuality, alwaysHighest: storedHighest)
        let wifiLevel = defaults.string(forKey: Keys.wifiQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        wifiPlaybackQuality = wifiLevel
        cellularPlaybackQuality = defaults.string(forKey: Keys.cellularQuality).flatMap(PlaybackQualityLevel.init) ?? legacyLevel
        // The stored tier is whichever network was last active; start from the
        // Wi-Fi slider until the network monitor reports.
        if let quality = wifiLevel.quality {
            audioQuality = quality
            alwaysHighestAudioQuality = false
        } else {
            alwaysHighestAudioQuality = true
        }
        preferSpatialAudio = defaults.bool(forKey: Keys.preferSpatialAudio)
        playbackSourceMode = defaults.string(forKey: Keys.sourceMode).flatMap(PlaybackSourceMode.init) ?? .auto
        defaults.removeObject(forKey: Keys.autoPreferSource)
        downloadQuality = defaults.string(forKey: Keys.downloadQuality).flatMap(DownloadQuality.init) ?? .followPlayback
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        let storedImageCacheSizeMB = defaults.object(forKey: Keys.imageCacheSizeMB) as? Int
            ?? Self.defaultImageCacheSizeMB
        let normalizedImageCacheSizeMB = Self.normalizedImageCacheSizeMB(storedImageCacheSizeMB)
        imageCacheSizeMB = normalizedImageCacheSizeMB
        defaults.set(normalizedImageCacheSizeMB, forKey: Keys.imageCacheSizeMB)
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        defaults.removeObject(forKey: "settings.nowPlayingMode")
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        // Carry over the old on/off romaji toggle for anyone who had it on.
        let storedAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        // 二改：恢复「汉字读音（假名注音）」入口。上游把已存的 .furigana 强制改回
        // .off，代码管线其实一直保留，这里不再抹掉用户的选择。
        let annotation = storedAnnotation
        lyricsAnnotation = annotation
        defaults.set(annotation.rawValue, forKey: Keys.annotation)
        defaults.set(true, forKey: Keys.verbatimLyrics)
        Keys.legacySourceKeys.forEach(defaults.removeObject(forKey:))
        autoCheckUpdates = defaults.object(forKey: Keys.autoCheckUpdates) as? Bool ?? true
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        bottomBarStyle = defaults.string(forKey: Keys.lyraBottomBarStyle).flatMap(LyraBottomBarStyle.init) ?? .original
        progressBarStyle = defaults.string(forKey: Keys.lyraProgressBarStyle).flatMap(LyraProgressBarStyle.init) ?? .none
        let storedLyricStyle = defaults.string(forKey: Keys.lyraLyricStyle)
        if let parsed = storedLyricStyle.flatMap(LyraLyricStyle.init) {
            // 浅色轻盈已合并到统一的「轻盈」。
            lyricStyle = parsed == .qqLight ? .qqDark : parsed
        } else if storedLyricStyle == "qq" {
            // 旧版本保存的「QQ音乐」迁移到「轻盈」。
            lyricStyle = .qqDark
        } else {
            lyricStyle = .qqDark
        }
        // 1.3.4：首次升级默认切到 QQ 音乐歌词效果；用户之后仍可在设置里改回其它样式。
        if !defaults.bool(forKey: Keys.lyraQQDefault) {
            if storedLyricStyle == nil || storedLyricStyle == LyraLyricStyle.aurora.rawValue {
                lyricStyle = .qqDark
            }
            defaults.set(true, forKey: Keys.lyraQQDefault)
        }
        liveActivityEnabled = defaults.object(forKey: Keys.liveActivityEnabled) as? Bool ?? true
        liveActivityLockScreenEnabled = defaults.object(forKey: Keys.liveActivityLockScreenEnabled) as? Bool ?? true
        liveActivityDynamicIslandEnabled = defaults.object(forKey: Keys.liveActivityDynamicIslandEnabled) as? Bool ?? true
        lockScreenLyricsEnabled = defaults.object(forKey: Keys.lockScreenLyricsEnabled) as? Bool ?? true
        automixEnabled = defaults.object(forKey: Keys.automix) as? Bool ?? false
        Keys.legacyAutoMixKeys.forEach(defaults.removeObject(forKey:))
        #if os(iOS)
        keepNowPlayingAwake = defaults.bool(forKey: Keys.keepNowPlayingAwake)
        mixWithOtherApps = defaults.bool(forKey: Keys.mixWithOtherApps)
        motionCoverEnabled = defaults.bool(forKey: Keys.motionCover)
        motionCoverLowDataEnabled = defaults.bool(forKey: Keys.motionCoverLowData)
        shakeToRotate = defaults.bool(forKey: Keys.shakeToRotate)
        #endif
        fuzzySearchEnabled = defaults.object(forKey: Keys.fuzzySearchEnabled) as? Bool ?? true
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        wideCoverFlowEnabled = defaults.object(forKey: Keys.wideCoverFlowEnabled) as? Bool ?? true
        defaults.set(false, forKey: Keys.mainWindowAmbientBackground)
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
    }
}
