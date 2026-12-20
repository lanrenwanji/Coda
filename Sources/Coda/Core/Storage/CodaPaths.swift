import Foundation

enum CodaPaths {
    static var applicationSupport: URL {
        #if DEBUG
        if let path = Bundle.main.object(forInfoDictionaryKey: "LyraTestingDirectory") as? String {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace, isDirectory: true)
    }

    static var imageCache: URL {
        #if DEBUG
        if isOfflineUITest { return applicationSupport.appendingPathComponent("images", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/images", isDirectory: true)
    }

    /// Beside the image cache rather than inside it, which prunes by its own rules.
    static var motionCovers: URL {
        networkCache.appendingPathComponent("motion-covers", isDirectory: true)
    }

    static var isOfflineUITest: Bool {
        #if DEBUG
        return Bundle.main.object(forInfoDictionaryKey: "LyraTestingDirectory") is String
            && Bundle.main.object(forInfoDictionaryKey: "LyraOfflineUITest") as? Bool == true
        #else
        return false
        #endif
    }

    static var networkCache: URL {
        if isOfflineUITest { return applicationSupport.appendingPathComponent("network-cache") }
        let identifier = CodaIdentity.namespace
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identifier, isDirectory: true)
    }

    /// Where downloaded songs live under readable names: on iOS a folder in
    /// Documents, which the Files app shows under On My iPhone ▸ Lyra. The
    /// Mac keeps them in the private store.
    static var publicDownloads: URL? {
        #if os(iOS)
        if isOfflineUITest { return nil }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // A folder made under another interface language stays in use.
        for name in ["下载", "Downloads"] {
            let url = documents.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return documents.appendingPathComponent(String(localized: "下载"), isDirectory: true)
        #else
        return nil
        #endif
    }

    /// 二改：iOS 本地歌曲自动同步文件夹，位于本 App 的 Documents 下，
    /// 文件 App 中可见为「我的 iPhone ▸ Lyra ▸ 本地歌曲」。无需目录授权，
    /// 用户把音乐文件夹放进去后即可持续同步。
    static var publicLocalMusic: URL? {
        #if os(iOS)
        if isOfflineUITest { return nil }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("本地歌曲", isDirectory: true)
        #else
        return nil
        #endif
    }

    static var storageRoots: [URL] {
        if isOfflineUITest { return [applicationSupport] }
        #if os(iOS)
        // These are inside this app's sandbox, including preferences,
        // URLSession data and any update IPA saved to Files.
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
            + FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            + [FileManager.default.temporaryDirectory]
        #else
        return [applicationSupport, networkCache]
        #endif
    }
}
