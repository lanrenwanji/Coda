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

/// 二改：完整移植 coda-plugins/CodaLiveControlIntents.swift 的 MediaRemote 控制路径。
/// 实时活动卡片的上一首/下一首/播放暂停直接发 MediaRemote 媒体命令，由系统交给当前
/// Now Playing App（Lyra）执行，即使宿主进程被挂起也能由系统唤醒；失败时才退回 Darwin 通知。
private typealias LyraMRSendCommandFn = @convention(c) (Int32, CFDictionary?) -> UInt8
private typealias LyraMRSetCanBeNowPlayingFn = @convention(c) (UInt8) -> Void

private enum LyraMediaRemote {
    private static let handle: UnsafeMutableRawPointer? = {
        let candidates = [
            "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
            "/usr/lib/libMediaRemote.dylib",
        ]
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW) { return h }
        }
        return nil
    }()

    private static let sendCommand: LyraMRSendCommandFn? = {
        guard let handle, let sym = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(sym, to: LyraMRSendCommandFn.self)
    }()

    private static let setCanBeNowPlaying: LyraMRSetCanBeNowPlayingFn? = {
        guard let handle, let sym = dlsym(handle, "MRMediaRemoteSetCanBeNowPlayingApplication") else { return nil }
        return unsafeBitCast(sym, to: LyraMRSetCanBeNowPlayingFn.self)
    }()

    /// 0=播放 1=暂停 2=播放/暂停 4=下一首 5=上一首。
    @discardableResult
    static func perform(_ command: Int32) -> Bool {
        setCanBeNowPlaying?(1)
        guard let sendCommand else { return false }
        return sendCommand(command, nil) != 0
    }
}

@available(iOS 17.0, *)
public struct LyraLiveToggleIntent: LiveActivityIntent {
    // 只供实时活动按钮使用，不暴露到快捷指令/搜索，避免与 AppShortcuts 重复。
    public static var isDiscoverable: Bool { false }
    public static let title: LocalizedStringResource = "播放暂停"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        if !LyraMediaRemote.perform(2) {
            LyraLiveNotify.post(LyraLiveNotify.toggle)
        }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLiveNextIntent: LiveActivityIntent {
    // 只供实时活动按钮使用，不暴露到快捷指令/搜索，避免与 AppShortcuts 重复。
    public static var isDiscoverable: Bool { false }
    public static let title: LocalizedStringResource = "下一首"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        if !LyraMediaRemote.perform(4) {
            LyraLiveNotify.post(LyraLiveNotify.next)
        }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLivePreviousIntent: LiveActivityIntent {
    // 只供实时活动按钮使用，不暴露到快捷指令/搜索，避免与 AppShortcuts 重复。
    public static var isDiscoverable: Bool { false }
    public static let title: LocalizedStringResource = "上一首"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        if !LyraMediaRemote.perform(5) {
            LyraLiveNotify.post(LyraLiveNotify.previous)
        }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct LyraLiveFavoriteIntent: LiveActivityIntent {
    // 只供实时活动按钮使用，不暴露到快捷指令/搜索，避免与 AppShortcuts 重复。
    public static var isDiscoverable: Bool { false }
    public static let title: LocalizedStringResource = "喜欢"
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        LyraLiveNotify.post(LyraLiveNotify.favorite)
        return .result()
    }
}
#endif