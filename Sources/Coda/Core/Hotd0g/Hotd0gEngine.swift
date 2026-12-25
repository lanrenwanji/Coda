//
//  Hotd0gEngine.swift
//  Lyra
//
//  hotd0g（上游 blobswap，GPL-3.0）在本进程内的驱动层：
//  连接 com.apple.siri.VoiceShortcuts.xpc，伪造 PhotosFileProvider 书签，
//  消费返回的 sandbox extension，使本进程获得 Media / Library / 其它 App 容器的读写权限。
//
//  原实现是 Objective-C（Sources/Hotd0g 下原样保留，含 bookmark 重写逻辑），
//  这里只做 Swift 侧调用与状态管理，不改动任何算法。
//

#if os(iOS) && canImport(Hotd0g)
import Combine
import Foundation
import UIKit
import Hotd0g

/// hotd0g 的激活流程：三个目标路径依次申请令牌，再为第一个路径签发可复制的 token。
@MainActor
final class Hotd0gModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case active
        case failed

        var title: String {
            switch self {
            case .idle: return "准备激活"
            case .checking: return "激活中…"
            case .active: return "已激活"
            case .failed: return "激活失败"
            }
        }

        var symbol: String {
            switch self {
            case .idle: return "bolt.circle"
            case .checking: return "arrow.triangle.2.circlepath"
            case .active: return "checkmark.shield.fill"
            case .failed: return "exclamationmark.triangle.fill"
            }
        }
    }

    /// 上游固定的三个目标路径（helper 只支持这三个，UI 不自填）。
    static let targets = [
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Media",
        "/private/var/mobile/Library",
    ]

    private static let tokenKey = "hotd0g.token"
    private static let logKey = "hotd0g.log"
    private static let logLimit = 20_000

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var token: String
    @Published private(set) var logText: String
    @Published private(set) var siriGranted = false
    @Published private(set) var bundleMatches = false
    @Published private(set) var profileFound = false
    /// 三个目标路径各自的结果，用于如实展示（Library 经常被 Photos 的扩展拒绝）。
    @Published private(set) var outcomes: [PathOutcome] = []

    struct PathOutcome: Identifiable, Sendable {
        let path: String
        let ok: Bool
        var id: String { path }
        var name: String {
            switch path {
            case "/private/var/mobile/Containers/Data/Application": return "其它 App 容器"
            case "/private/var/mobile/Media": return "Media"
            case "/private/var/mobile/Library": return "Library"
            default: return path
            }
        }
    }

    init() {
        let defaults = UserDefaults.standard
        token = defaults.string(forKey: Self.tokenKey) ?? ""
        logText = defaults.string(forKey: Self.logKey) ?? ""
        phase = token.isEmpty ? .idle : .active
        loadProvision()
    }

    // MARK: - 环境要求

    /// iCloud 云盘是书签载体的来源，必须开启。
    var iCloudAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    var systemSupported: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 16
    }

    var canActivate: Bool { phase != .checking }

    /// token 中带的服务类名，用于展示。
    var tokenClass: String {
        token.split(separator: ";").first { $0.contains("com.apple") }.map(String.init) ?? "N/A"
    }

    var tokenPath: String {
        token.split(separator: ";").last.map(String.init) ?? "N/A"
    }

    /// 读取 App 自身的描述文件，判断证书是否带 Siri 权限、Bundle ID 是否匹配。
    func loadProvision() {
        guard let entitlements = Self.provisionEntitlements() else {
            profileFound = false
            siriGranted = false
            bundleMatches = false
            return
        }
        profileFound = true
        siriGranted = (entitlements["com.apple.developer.siri"] as? Bool) == true

        if let appID = entitlements["application-identifier"] as? String {
            // "TEAMID.com.foo.bar" -> "com.foo.bar"
            let profileBundle = appID.split(separator: ".").dropFirst().joined(separator: ".")
            let actual = Bundle.main.bundleIdentifier ?? ""
            bundleMatches = profileBundle == "*" || profileBundle == actual
        } else {
            bundleMatches = false
        }
    }

    private nonisolated static func provisionEntitlements() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData,
                                                                     options: [],
                                                                     format: nil) as? [String: Any] else { return nil }
        return plist["Entitlements"] as? [String: Any]
    }

    // MARK: - 激活

    func activate() {
        guard phase != .checking else { return }
        phase = .checking
        Task { await run() }
    }

    private func run() async {
        bs_clear_log()
        let targets = Self.targets

        let outcome = await Task.detached(priority: .userInitiated) { () -> (log: String, token: String?, ok: Bool, results: [PathOutcome]) in
            var log = ""
            var results: [PathOutcome] = []
            for path in targets {
                var granted = path.withCString { bs_grant($0) }
                if !granted {
                    // 扩展崩溃后 proxy 已被带坏，丢掉连接再试一次。
                    bs_reset_connection()
                    usleep(300_000)
                    granted = path.withCString { bs_grant($0) }
                }
                results.append(PathOutcome(path: path, ok: granted))
                log += "(lyra) \(path) readable=\(granted ? "true" : "false")\n"
            }

            let issued = Self.issueToken(targets[0])
            let consumed = issued.map { Self.consume($0) } ?? false
            log = Self.readLog() + log
            return (log, issued, issued != nil && consumed, results)
        }.value

        logText = Self.trimmed(outcome.log)
        outcomes = outcome.results
        UserDefaults.standard.set(logText, forKey: Self.logKey)

        if outcome.ok, let issued = outcome.token {
            token = issued
            UserDefaults.standard.set(issued, forKey: Self.tokenKey)
            phase = .active
            let failed = outcome.results.filter { !$0.ok }.map(\.name)
            RunLog.info(.app, failed.isEmpty
                        ? "hotd0g 激活成功：三个路径均可读写"
                        : "hotd0g 激活成功，未拿到：\(failed.joined(separator: "、"))")
            ToastCenter.shared.show("hotd0g 已激活")
        } else {
            phase = .failed
            RunLog.error(.app, "hotd0g 激活失败：未能签发或消费沙盒令牌")
        }
    }

    func clearToken() {
        token = ""
        phase = .idle
        UserDefaults.standard.removeObject(forKey: Self.tokenKey)
        RunLog.info(.app, "已清除 hotd0g 令牌")
    }

    func copyToken() {
        guard !token.isEmpty else { return }
        UIPasteboard.general.string = token
        ToastCenter.shared.show("已复制令牌")
    }

    func copyLog() {
        guard !logText.isEmpty else { return }
        UIPasteboard.general.string = logText
        ToastCenter.shared.show("已复制 hotd0g 日志")
    }

    func clearLog() {
        bs_clear_log()
        logText = ""
        UserDefaults.standard.removeObject(forKey: Self.logKey)
    }

    // MARK: - C 桥接

    private nonisolated static func issueToken(_ path: String) -> String? {
        let result = "com.apple.app-sandbox.read-write".withCString { service in
            path.withCString { sandbox_extension_issue_file(service, $0, 0) }
        }
        guard let result else { return nil }
        defer { free(result) }
        return String(cString: result)
    }

    private nonisolated static func consume(_ token: String) -> Bool {
        token.withCString { sandbox_extension_consume($0) >= 0 }
    }

    private nonisolated static func readLog() -> String {
        guard let pointer = bs_get_log() else { return "" }
        return String(cString: pointer)
    }

    private nonisolated static func trimmed(_ text: String) -> String {
        guard text.count > logLimit else { return text }
        return String(text.suffix(logLimit))
    }
}
#endif