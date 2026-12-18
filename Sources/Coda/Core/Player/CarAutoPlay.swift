#if os(iOS)
import Foundation
import UIKit
import AVFoundation
import QuartzCore

/// 车机自动播放（移植自 lanrenwanji/coda-plugins 的 CodaAutoPlay 插件）。
///
/// 不依赖 MediaRemote 私有框架和 dylib 注入：直接调用 PlayerService 续播。
/// 触发时机与原插件一致：冷启动、长时间回前台、音频路由新增车机/蓝牙设备。
/// 开关与参数仍读 Documents/CodaPlugins.plist（可选，没有就用默认值）：
///   AutoplayEnabled（默认 YES）/ CarPlayDisabled（默认 NO）/ USBAudioAsCar（默认 NO）/
///   LaunchDelay（默认 1.2s）/ Cooldown（默认 45s）/ LongBackground（默认 600s）。
@MainActor
public final class CarAutoPlay {
    public static let shared = CarAutoPlay()

    private var started = false
    private var didLaunch = false
    private var enteredBackgroundAt: Date?
    private var lastAttempt: CFTimeInterval = 0
    private var attemptGeneration = 0
    private var issuedPlay = false

    private init() {}

    /// 在 App 启动时调用一次。重复调用无副作用。
    public func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default

        center.addObserver(forName: UIApplication.didFinishLaunchingNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.didLaunch = true
                self.attempt(reason: "冷启动", delay: self.configuration.launchDelay)
            }
        }

        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.enteredBackgroundAt = Date()
            }
        }

        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let longBackground = self.enteredBackgroundAt.map {
                    Date().timeIntervalSince($0) >= self.configuration.longBackground
                } ?? false
                self.enteredBackgroundAt = nil
                if !self.didLaunch || longBackground {
                    self.attempt(reason: longBackground ? "长时间回前台" : "前台", delay: 0.8)
                }
            }
        }

        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                let raw = (note.userInfo?[AVAudioSession.routeChangeReasonKey] as? NSNumber)?.uintValue
                let reason = raw.map { AVAudioSession.RouteChangeReason(rawValue: $0) }
                if reason == .newDeviceAvailable || reason == .routeConfigurationChange {
                    self.attempt(reason: "音频路由变化", delay: 0.8)
                }
            }
        }
    }

    // MARK: - 配置

    private struct Configuration {
        var autoplayEnabled = true
        var carPlayDisabled = false
        var usbAudioAsCar = false
        var launchDelay: TimeInterval = 1.2
        var cooldown: TimeInterval = 45
        var longBackground: TimeInterval = 600
    }

    private var configuration: Configuration {
        var configuration = Configuration()
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let plist = NSDictionary(contentsOf: documents.appendingPathComponent("CodaPlugins.plist")) else {
            return configuration
        }
        if let value = plist["AutoplayEnabled"] { configuration.autoplayEnabled = CarAutoPlay.boolValue(value, fallback: true) }
        if let value = plist["CarPlayDisabled"] { configuration.carPlayDisabled = CarAutoPlay.boolValue(value, fallback: false) }
        if let value = plist["USBAudioAsCar"] { configuration.usbAudioAsCar = CarAutoPlay.boolValue(value, fallback: false) }
        if let value = plist["LaunchDelay"] { configuration.launchDelay = CarAutoPlay.doubleValue(value, fallback: 1.2) }
        if let value = plist["Cooldown"] { configuration.cooldown = CarAutoPlay.doubleValue(value, fallback: 45) }
        if let value = plist["LongBackground"] { configuration.longBackground = CarAutoPlay.doubleValue(value, fallback: 600) }
        return configuration
    }

    private static func boolValue(_ value: Any, fallback: Bool) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            switch string.lowercased() {
            case "1", "yes", "true": return true
            case "0", "no", "false": return false
            default: return fallback
            }
        }
        return fallback
    }

    private static func doubleValue(_ value: Any, fallback: Double) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String, let parsed = Double(string) { return parsed }
        return fallback
    }

    // MARK: - 自动播放

    private func hasCarAudioRoute(includeUSB: Bool) -> Bool {
        for port in AVAudioSession.sharedInstance().currentRoute.outputs {
            let type = port.portType
            if type == .carAudio || type == .bluetoothA2DP || type == .bluetoothHFP || type == .bluetoothLE { return true }
            if includeUSB && type == .usbAudio { return true }
        }
        return false
    }

    private func attempt(reason: String, delay: TimeInterval) {
        let configuration = self.configuration
        guard configuration.autoplayEnabled, !configuration.carPlayDisabled else { return }
        guard hasCarAudioRoute(includeUSB: configuration.usbAudioAsCar) else { return }
        guard !PlayerService.shared.isPlaying else { return }

        let now = CACurrentMediaTime()
        guard now - lastAttempt >= configuration.cooldown else { return }
        lastAttempt = now

        attemptGeneration += 1
        let generation = attemptGeneration
        issuedPlay = false
        RunLog.info(.playback, "车机自动播放：触发（\(reason)）")

        // 冷启动时 PlayerService 会先恢复现场；连试几轮，只真正触发一次，避免连按两次又暂停。
        for attempt in 0..<6 {
            let when = delay + Double(attempt) * 0.6
            DispatchQueue.main.asyncAfter(deadline: .now() + when) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.attemptGeneration == generation, !self.issuedPlay else { return }
                    let configuration = self.configuration
                    guard configuration.autoplayEnabled, !configuration.carPlayDisabled else { return }
                    guard self.hasCarAudioRoute(includeUSB: configuration.usbAudioAsCar) else { return }
                    let player = PlayerService.shared
                    guard !player.isPlaying, player.currentTrack != nil else { return }
                    self.issuedPlay = true
                    RunLog.info(.playback, "车机自动播放：续播当前歌曲")
                    player.togglePlayPause()
                }
            }
        }
    }
}
#endif