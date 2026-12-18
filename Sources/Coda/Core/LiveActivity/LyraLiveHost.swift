import Foundation

/// 主 App 入口（跨平台可调用）：iOS 上转发给 ActivityKit 控制器，
/// macOS 上为空操作，避免各调用点重复写可用性判断。
public enum LyraLiveHost {
    @MainActor public static func startLiveActivity() {
        #if os(iOS)
        if #available(iOS 16.2, *) {
            LyraLiveActivityController.shared.start()
        }
        #endif
    }

    @MainActor public static func handleOpenURL(_ url: URL) {
        #if os(iOS)
        if #available(iOS 16.2, *) {
            LyraLiveActivityController.shared.handleOpenURL(url)
        }
        #endif
    }
}