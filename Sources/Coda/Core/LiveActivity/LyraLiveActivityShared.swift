#if os(iOS)
import ActivityKit
import AppIntents
import CoreFoundation
import Foundation

/// 锁屏 / 灵动岛实时活动的共享定义。
///
/// 这个文件会同时编进主 App（CodaCore 模块）和实时活动 Widget 扩展；扩展的
/// PRODUCT_MODULE_NAME 也设为 CodaCore，ActivityKit 才能按同名类型匹配活动。
enum LyraLiveNotify {
    static let toggle = "com.lanrenwanji.lyra.live.toggle"
    static let next = "com.lanrenwanji.lyra.live.next"
    static let previous = "com.lanrenwanji.lyra.live.previous"
    static let favorite = "com.lanrenwanji.lyra.live.favorite"
    static let airplay = "com.lanrenwanji.lyra.live.airplay"

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }
}

@available(iOS 16.2, *)
public struct LyraActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var title: String
        public var subtitle: String
        public var isPlaying: Bool
        public var artworkBase64: String?
        public var elapsed: Double
        public var duration: Double
        public var timestamp: Date
        public var isLoved: Bool
        public var showLyrics: Bool
        public var lyricTexts: [String]
        public var lyricBase: Int
        public var lyricActive: Int
        public var waveLevels: [Double]
        public var wavePhase: Double
        // 二改：移植 coda-plugins 实时活动的完整字段（插件用 Optional，旧活动无这些字段时回退默认值）。
        public var lyricTimes: [Double]?
        public var lyricIndex: Int?
        public var showLockLyrics: Bool?
        public var showLockScreen: Bool?
        public var showDynamicIsland: Bool?

        public init(
            title: String = "",
            subtitle: String = "",
            isPlaying: Bool = false,
            artworkBase64: String? = nil,
            elapsed: Double = 0,
            duration: Double = 0,
            timestamp: Date = Date(),
            isLoved: Bool = false,
            showLyrics: Bool = false,
            lyricTexts: [String] = [],
            lyricBase: Int = 0,
            lyricActive: Int = 0,
            waveLevels: [Double] = [],
            wavePhase: Double = 0,
            lyricTimes: [Double]? = nil,
            lyricIndex: Int? = nil,
            showLockLyrics: Bool? = nil,
            showLockScreen: Bool? = nil,
            showDynamicIsland: Bool? = nil
        ) {
            self.title = title
            self.subtitle = subtitle
            self.isPlaying = isPlaying
            self.artworkBase64 = artworkBase64
            self.elapsed = elapsed
            self.duration = duration
            self.timestamp = timestamp
            self.isLoved = isLoved
            self.showLyrics = showLyrics
            self.lyricTexts = lyricTexts
            self.lyricBase = lyricBase
            self.lyricActive = lyricActive
            self.waveLevels = waveLevels
            self.wavePhase = wavePhase
            self.lyricTimes = lyricTimes
            self.lyricIndex = lyricIndex
            self.showLockLyrics = showLockLyrics
            self.showLockScreen = showLockScreen
            self.showDynamicIsland = showDynamicIsland
        }
    }

    public var trackID: Int
    public var trackKey: String

    public init(trackID: Int, trackKey: String) {
        self.trackID = trackID
        self.trackKey = trackKey
    }
}

@available(iOS 17.0, *)
public struct LyraLiveToggleIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "播放暂停"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        LyraLiveNotify.post(LyraLiveNotify.toggle)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLiveNextIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "下一首"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        LyraLiveNotify.post(LyraLiveNotify.next)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLivePreviousIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "上一首"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        LyraLiveNotify.post(LyraLiveNotify.previous)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLiveFavoriteIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "喜欢"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        LyraLiveNotify.post(LyraLiveNotify.favorite)
        return .result()
    }
}
#endif