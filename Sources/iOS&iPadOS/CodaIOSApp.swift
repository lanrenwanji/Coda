import SwiftUI
import CodaCore

@main
struct CodaIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate
    var body: some Scene {
        WindowGroup {
            IOSMainWindow()
        }
    }
}

final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RunLog.recordLaunch()
        PerformanceMonitor.shared.start()
        ShakeOrientationController.shared.activate()
        CarAutoPlay.shared.start()
        LyraLiveHost.startLiveActivity()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        OfflineDownloadEvents.handleBackgroundSession(identifier: identifier, completion: completionHandler)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        LyraLiveHost.terminateLiveActivity()
    }

    /// 二改 beta63：文件 App 通过「共享/在 Lyra 中打开」传入文件夹。
    /// 拿到的是系统给的目录 URL，交给本地歌曲存储保存书签并立即同步。
    func application(_ app: UIApplication, open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard url.isFileURL else { return false }
        LyraFileOpenHandler.handle(url)
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ShakeOrientationController.supportedOrientations
    }
}

// MARK: - CarPlay

import CarPlay
import UIKit

/// CarPlay template scene delegate — instantiated automatically by UIApplicationSceneManifest in Info.plist.
/// It just forwards the connect/disconnect callbacks into `CarPlayConnector` inside CodaCore;
/// the app target itself stays as a thin bridge and owns no CarPlay logic of its own.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {}

extension CarPlaySceneDelegate {
    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didConnect(
            interfaceController: interfaceController,
            window: scene.carWindow
        )
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didDisconnect()
    }
}

// MARK: - 快捷指令（追加在 0.1.7 源码之后，源文件见 AppIntents/CodaAppShortcuts.swift）

import AppIntents

struct CodaPlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放"
    static let description = IntentDescription("让 Lyra 从暂停的位置继续播放")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await CodaIntentBridge.play()
        return .result(dialog: "继续播放")
    }
}

struct CodaPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "暂停"
    static let description = IntentDescription("暂停 Lyra 正在播放的歌")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await CodaIntentBridge.pause()
        return .result(dialog: "已暂停")
    }
}

struct CodaPlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放暂停"
    static let description = IntentDescription("在 Lyra 里切换播放与暂停")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await CodaIntentBridge.togglePlayPause()
        return .result(dialog: "已切换播放状态")
    }
}

struct CodaPlayLikedIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放我喜欢的音乐"
    static let description = IntentDescription("把「我喜欢的音乐」整张列表放进 Lyra 播放")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await CodaIntentBridge.playLikedSongs()
        return .result(dialog: "正在播放我喜欢的音乐")
    }
}

struct CodaPlayDailyIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放每日推荐"
    static let description = IntentDescription("取今天的每日推荐并在 Lyra 里播放")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await CodaIntentBridge.playDailySongs()
        return .result(dialog: "正在播放每日推荐")
    }
}

struct CodaPlayRadioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放猜你喜欢"
    static let description = IntentDescription("开启 Lyra 的私人漫游，按口味连续放歌")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await CodaIntentBridge.playRadio()
        return .result(dialog: "正在播放猜你喜欢")
    }
}

struct CodaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CodaPlayIntent(),
                    phrases: ["用 \(.applicationName) 播放", "在 \(.applicationName) 里继续播放"],
                    shortTitle: "播放",
                    systemImageName: "play.fill")
        AppShortcut(intent: CodaPauseIntent(),
                    phrases: ["用 \(.applicationName) 暂停"],
                    shortTitle: "暂停",
                    systemImageName: "pause.fill")
        AppShortcut(intent: CodaPlayPauseIntent(),
                    phrases: ["用 \(.applicationName) 播放暂停"],
                    shortTitle: "播放暂停",
                    systemImageName: "playpause.fill")
        AppShortcut(intent: CodaPlayLikedIntent(),
                    phrases: ["用 \(.applicationName) 播放我喜欢的音乐"],
                    shortTitle: "我喜欢的音乐",
                    systemImageName: "heart.fill")
        AppShortcut(intent: CodaPlayDailyIntent(),
                    phrases: ["用 \(.applicationName) 播放每日推荐"],
                    shortTitle: "每日推荐",
                    systemImageName: "calendar")
        AppShortcut(intent: CodaPlayRadioIntent(),
                    phrases: ["用 \(.applicationName) 播放猜你喜欢"],
                    shortTitle: "猜你喜欢",
                    systemImageName: "sparkles")
    }
}
