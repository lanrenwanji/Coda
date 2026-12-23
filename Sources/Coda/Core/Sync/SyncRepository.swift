import Foundation
import os

/// Each installation writes only its own directory. File coordination protects
/// access through both iCloud containers and user-authorized File Provider folders.
actor SyncRepository {
    enum Domain: String, CaseIterable {
        // Plugins come before the accounts that need them.
        case playback, preferences, plugins, accounts
    }

    private var directory: URL?
    private var scopedURL: URL?
    private var connectionID: UUID?
    private var conflicts: [String: [NSFileVersion]] = [:]
    private var presenter: SyncDirectoryPresenter?
    private let log = Logger(subsystem: "wow.caicai.coda", category: "sync-repository")
    private struct FileStamp: Equatable {
        let identity: any NSObjectProtocol
        let generation: any NSObjectProtocol

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity.isEqual(rhs.identity) && lhs.generation.isEqual(rhs.generation)
        }
    }
    private struct CachedRecord {
        let stamp: FileStamp?
        let data: Data
        // Type erasure stays inside the generic repository cache. A different
        // requested payload type must decode and validate its own record.
        let record: Any
    }
    private var decodedFiles: [String: CachedRecord] = [:]
    private var playbackStore: PlaybackSyncStore
    private struct Manifest: Codable {
        let application: String
        let schemaVersion: Int
    }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        playbackStore = PlaybackSyncStore(now: now)
    }

    func connect(to selectedURL: URL, connectionID: UUID, scopeAlreadyStarted: Bool = false) throws -> Data {
        disconnect()
        let scopeStarted = scopeAlreadyStarted || selectedURL.startAccessingSecurityScopedResource()
        if scopeStarted {
            scopedURL = selectedURL
        } else {
            RunLog.warning(.sync, "同步目录未取得安全作用域，书签可能无法在重启后恢复：\(selectedURL.lastPathComponent)")
        }
        RunLog.info(.sync, "连接同步目录：\(selectedURL.lastPathComponent)，path=\(selectedURL.path)，目录标记=\(selectedURL.hasDirectoryPath)，已有作用域=\(scopeAlreadyStarted)，最终作用域=\(scopeStarted)")
        do {
            let root = repositoryRoot(in: selectedURL)
            // 二改 beta67：占位文件必须在安全作用域有效期间清理，不能提前释放选择器授权。
            let placeholder = root.appendingPathComponent(".lyra-folder-placeholder")
            if FileManager.default.fileExists(atPath: placeholder.path) {
                try? FileManager.default.removeItem(at: placeholder)
            }
            // 在 iCloud Drive 等 File Provider 文件夹里，直接对尚不存在的子目录做
            // NSFileCoordinator 写入可能报错；先在已授权的父目录内创建目录，再
            // 由 validateRepository 协调写入 repository.json。
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // 二改 beta50：保存用户实际选中的文件夹（而不是其内部新建的子目录）的
            // 书签，iOS 上使用 .minimalBookmark，保证选完文件夹后能立即保存并在
            // 重启后恢复访问。
            return try connectAuthorizedDirectory(root, bookmarkSource: selectedURL, connectionID: connectionID)
        } catch {
            disconnect()
            throw error
        }
    }

    func restore(bookmark: Data, fallbackPath: String? = nil, connectionID: UUID) throws -> Data {
        disconnect()
        var failures: [String] = []
        if let resolved = resolveBookmark(bookmark) {
            do {
                return try restore(resolved: resolved, connectionID: connectionID)
            } catch {
                failures.append("bookmark: \(RunLog.describe(error))")
            }
        } else {
            failures.append("bookmark resolution failed")
        }
        // 旧版用 .minimalBookmark 保存的书签可能无法在重启后解析；如果
        // 之前记住了目录路径，尝试直接恢复该目录，并在成功后写入新的标准书签。
        if let fallbackPath, !fallbackPath.isEmpty {
            let fallback = URL(fileURLWithPath: fallbackPath, isDirectory: true)
            do {
                return try restore(resolved: fallback, connectionID: connectionID)
            } catch {
                failures.append("path: \(RunLog.describe(error))")
            }
        }
        disconnect()
        RunLog.error(.sync, "恢复同步文件夹失败：\(failures.joined(separator: "；"))")
        throw SyncError.unavailable
    }

    private func resolveBookmark(_ bookmark: Data) -> URL? {
        #if os(macOS)
        let candidates: [URL.BookmarkResolutionOptions] = [[.withSecurityScope, .withoutUI]]
        #else
        // 二改 beta71：先试 .withoutImplicitStartAccessing（解析时不隐式抢占安全范围，
        // 由 restore() 自己 startAccessing），这是 Quinn 推荐的跨平台正确写法；
        // 再依次退回空选项与 .withoutUI。beta68~70 日志里前两种都会直接抛 257。
        let candidates: [URL.BookmarkResolutionOptions] = [
            [.withoutImplicitStartAccessing],
            [.withoutImplicitStartAccessing, .withoutUI],
            [],
            [.withoutUI],
        ]
        #endif
        let prefix = bookmark.prefix(8).map { String(format: "%02x", $0) }.joined()
        RunLog.info(.sync, "同步书签待解析：\(bookmark.count) 字节，前缀=\(prefix)")
        for option in candidates {
            var stale = false
            do {
                let url = try URL(resolvingBookmarkData: bookmark, options: option, relativeTo: nil,
                                  bookmarkDataIsStale: &stale)
                RunLog.info(.sync, "同步文件夹书签已解析（选项=\(option.rawValue)）：\(url.lastPathComponent)，过期=\(stale)")
                return url
            } catch {
                let failure = error as NSError
                log.error("Could not restore directory authorization: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
                RunLog.error(.sync, "同步文件夹书签解析失败（选项=\(option.rawValue)）：\(failure.domain) (\(failure.code)) \(failure.localizedDescription)")
            }
        }
        return nil
    }

    private func restore(resolved url: URL, connectionID: UUID) throws -> Data {
        // iOS 上从书签恢复的 URL 已带安全范围，startAccessing 返回 false 并不
        // 代表没有权限（iOS 仍允许访问）；不要因此提前失败。
        let scopeStarted = url.startAccessingSecurityScopedResource()
        if scopeStarted { scopedURL = url }
        do {
            // A deleted authorized folder requires a new grant. Do not recreate it
            // through an old bookmark or publish into a location the user removed.
            try checkDirectory(url)
            let root = repositoryRoot(in: url)
            return try connectAuthorizedDirectory(root, bookmarkSource: url, connectionID: connectionID)
        } catch {
            if scopeStarted { url.stopAccessingSecurityScopedResource() }
            if scopedURL == url { scopedURL = nil }
            throw error
        }
    }

    private func repositoryRoot(in container: URL) -> URL {
        let child = container.appendingPathComponent(CodaIdentity.syncDirectoryName, isDirectory: true)
        let containsRepository = FileManager.default.fileExists(
            atPath: container.appendingPathComponent("repository.json").path
        )
        let childHasRepository = FileManager.default.fileExists(
            atPath: child.appendingPathComponent("repository.json").path
        )
        // 二改 beta70：兼容之前导出选择器产生的 外层/Lyra/Lyra 嵌套结构。
        if containsRepository { return container }
        if childHasRepository { return child }
        return container.lastPathComponent == CodaIdentity.syncDirectoryName ? container : child
    }

    /// 二改 beta70：对照测试书签 API 在本机/本项目签名下能否解析，以及
    /// 导出目录和普通文件书签是否有区别。
    private func logBookmarkProbe(label: String, url: URL) {
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            var stale = false
            do {
                let resolved = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                       bookmarkDataIsStale: &stale)
                RunLog.info(.sync, "书签探针[\(label)]：成功，\(data.count) 字节，路径=\(resolved.path)，过期=\(stale)")
                resolved.stopAccessingSecurityScopedResource()
            } catch {
                let failure = error as NSError
                RunLog.error(.sync, "书签探针[\(label)]：解析失败，\(data.count) 字节，\(failure.domain) (\(failure.code)) \(failure.localizedDescription)")
            }
        } catch {
            let failure = error as NSError
            RunLog.error(.sync, "书签探针[\(label)]：生成失败，\(failure.domain) (\(failure.code)) \(failure.localizedDescription)")
        }
    }

    /// The caller owns directory authorization until failure or disconnect.
    private func connectAuthorizedDirectory(_ root: URL, bookmarkSource: URL, connectionID: UUID) throws -> Data {
        try validateRepository(at: root)
        let bookmark: Data
        do {
            #if os(macOS)
            bookmark = try bookmarkSource.bookmarkData(options: .withSecurityScope)
            #else
            // 二改 beta70：先做对照探针：App 沙盒内普通文件书签 vs 所选目录内
            // 文件书签，确认书签 API 本身是否可用。
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let probe = docs.appendingPathComponent(".lyra-bookmark-probe")
                try? Data("probe".utf8).write(to: probe)
                logBookmarkProbe(label: "沙盒文件", url: probe)
                try? FileManager.default.removeItem(at: probe)
            }
            logBookmarkProbe(label: "同步目录内文件", url: root.appendingPathComponent("repository.json"))
            logBookmarkProbe(label: "所选目录", url: bookmarkSource)
            // 二改 beta67：DTS 明确说明 iOS 上必须先在安全作用域有效时创建书签；
            // 若作用域未成功取得，bookmarkData 不会报错，但重启解析会报 257。
            // 二改 beta69：beta68 日志显示 .minimalBookmark 生成的目录书签
            // 同进程解析也失败（连 App 沙盒内目录都失败），说明 minimal 书签
            // 没带上 iOS 的隐式安全范围。改回默认选项 []（让系统把安全范围
            // 写进书签），并当场验证能否解析；失败则退回 minimal 再试一次。
            let scoped = scopedURL != nil
            RunLog.info(.sync, "保存同步目录书签：\(bookmarkSource.lastPathComponent)，作用域有效=\(scoped)")
            var chosen: Data?
            var fallback: Data?
            for (name, options) in [("default", URL.BookmarkCreationOptions(rawValue: 0)), ("minimal", .minimalBookmark)] {
                do {
                    let data = try bookmarkSource.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
                    let prefix = data.prefix(8).map { String(format: "%02x", $0) }.joined()
                    var sameProcessStale = false
                    do {
                        let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                          bookmarkDataIsStale: &sameProcessStale)
                        RunLog.info(.sync, "书签已生成：选项=\(name)，\(data.count) 字节，前缀=\(prefix)，同进程解析=true，路径=\(url.path)，过期=\(sameProcessStale)")
                        chosen = data
                    } catch {
                        let failure = error as NSError
                        RunLog.error(.sync, "书签同进程解析失败：选项=\(name)，\(data.count) 字节，前缀=\(prefix)，\(failure.domain) (\(failure.code)) \(failure.localizedDescription)")
                        if fallback == nil { fallback = data }
                    }
                } catch {
                    let failure = error as NSError
                    RunLog.error(.sync, "书签生成失败：选项=\(name)，\(failure.domain) (\(failure.code)) \(failure.localizedDescription)")
                }
                if chosen != nil { break }
            }
            if let chosen {
                bookmark = chosen
            } else if let fallback {
                RunLog.warning(.sync, "目录书签均无法同进程解析，仍保存默认书签以便下次重试")
                bookmark = fallback
            } else {
                throw SyncError.unavailable
            }
            #endif
        } catch {
            let failure = error as NSError
            log.error("Could not save directory authorization: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
            throw SyncError.unavailable
        }
        directory = root
        self.connectionID = connectionID
        return bookmark
    }

    func disconnect(connectionID: UUID? = nil) {
        if let connectionID, self.connectionID != connectionID { return }
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        directory = nil
        self.connectionID = nil
        conflicts.removeAll()
        decodedFiles.removeAll()
        playbackStore.reset()
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
    }

    func observeChanges(_ onChange: @escaping @Sendable (URL) -> Void) {
        guard let directory else { return }
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        let observer = SyncDirectoryPresenter(directory: directory, onChange: onChange)
        presenter = observer
        NSFileCoordinator.addFilePresenter(observer)
    }

    func read<Payload: Codable>(_ domain: Domain, as type: Payload.Type, connectionID: UUID) throws -> [SyncRecord<Payload>] {
        let directory = try connectedDirectory(connectionID: connectionID)
        let devices: [URL] = try coordinate(directory, writing: false) { root in
            let devices = root.appendingPathComponent("Devices", isDirectory: true)
            guard FileManager.default.fileExists(atPath: devices.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil)
                .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        }
        decodedFiles = decodedFiles.filter { FileManager.default.fileExists(atPath: $0.key) }
        return try devices.flatMap { device -> [SyncRecord<Payload>] in
            let file = device.appendingPathComponent(domain.rawValue).appendingPathExtension("json")
            guard FileManager.default.fileExists(atPath: file.path) else {
                try requestPlaceholderDownload(of: file)
                return []
            }
            do {
                return try coordinate(file, writing: false) { url in
                    let records: [SyncRecord<Payload>] = try self.readVersions(at: url)
                    guard records.allSatisfy({ $0.id.uuidString == device.lastPathComponent }) else {
                        throw SyncError.invalidRecord
                    }
                    return records
                }
            } catch {
                // Devices are independent here. A malformed file only hides that
                // device's edits; one still downloading may hold newer ones, so
                // nothing is decided before it arrives.
                guard domain == .accounts || domain == .plugins else { throw error }
                if case SyncError.downloading = error { throw error }
                log.error("Could not read \(domain.rawValue, privacy: .public) for device \(device.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return []
            }
        }
    }

    /// Cache only successfully decoded content. File generations identify in-place
    /// edits; resource identity also detects atomic replacements. Providers without
    /// these identifiers compare bytes, rather than trusting timestamps or size.
    func readRecord<Payload: Codable>(at url: URL) throws -> SyncRecord<Payload> {
        let key = fileKey(for: url)
        do {
            let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                         .fileResourceIdentifierKey, .generationIdentifierKey])
            if values.ubiquitousItemDownloadingStatus == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw SyncError.downloading
            }
            let stamp: FileStamp?
            if let identity = values.fileResourceIdentifier, let generation = values.generationIdentifier {
                stamp = FileStamp(identity: identity, generation: generation)
            } else { stamp = nil }
            if let stamp, let cached = decodedFiles[key], cached.stamp == stamp,
               let record = cached.record as? SyncRecord<Payload> { return record }
            let data = try Data(contentsOf: url)
            if let cached = decodedFiles[key], cached.data == data,
               let record = cached.record as? SyncRecord<Payload> {
                decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
                return record
            }
            let record: SyncRecord<Payload>
            do { record = try JSONDecoder().decode(SyncRecord<Payload>.self, from: data) }
            catch is DecodingError { throw SyncError.invalidRecord }
            decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
            return record
        } catch {
            decodedFiles[key] = nil
            throw error
        }
    }

    /// The caller holds file coordination for the current item and its versions.
    func readVersions<Payload: Codable>(at url: URL) throws -> [SyncRecord<Payload>] {
        let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
        let records = try ([url] + versions.map(\.url)).map { version -> SyncRecord<Payload> in
            try readRecord(at: version)
        }
        conflicts[fileKey(for: url)] = versions.isEmpty ? nil : versions
        return records
    }

    func invalidateCache(at url: URL) {
        let key = fileKey(for: url)
        decodedFiles[key] = nil
        conflicts[key] = nil
    }

    /// File coordination and enumeration can return /var and /private/var for
    /// the same item. Both caches must use its resolved path, not URL spelling.
    private func fileKey(for url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }

    /// Before iOS 17 a file that is not downloaded yet is only a hidden
    /// `.name.icloud` placeholder, which must not be taken for a missing file.
    private func requestPlaceholderDownload(of file: URL) throws {
        let placeholder = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).icloud")
        guard FileManager.default.fileExists(atPath: placeholder.path) else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        throw SyncError.downloading
    }

    // MARK: - Plugin packages

    /// Each device keeps the packages its own record names, so a package
    /// never disappears because another device cleaned up.
    private func packagesDirectory(_ root: URL, deviceID: UUID) -> URL {
        root.appendingPathComponent("Devices/\(deviceID.uuidString)/Packages", isDirectory: true)
    }

    private static func packageName(_ digest: String) throws -> String {
        guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { throw SyncError.invalidRecord }
        return digest + ".json"
    }

    func hasPackage(_ digest: String, deviceID: UUID) -> Bool {
        guard let directory, let name = try? Self.packageName(digest) else { return false }
        let file = packagesDirectory(directory, deviceID: deviceID).appendingPathComponent(name)
        return [file, file.deletingLastPathComponent().appendingPathComponent(".\(name).icloud")]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    func writePackage(_ files: [String: Data], digest: String, deviceID: UUID, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        let file = packagesDirectory(directory, deviceID: deviceID).appendingPathComponent(try Self.packageName(digest))
        let data = try JSONEncoder().encode(files)
        try coordinate(file.deletingLastPathComponent(), writing: true) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try coordinate(file, writing: true) { try data.write(to: $0, options: .atomic) }
    }

    /// The files of a package from whichever device has it. The record can
    /// arrive before the package, which then counts as still downloading.
    func readPackage(_ digest: String, connectionID: UUID) throws -> [String: Data] {
        let directory = try connectedDirectory(connectionID: connectionID)
        let name = try Self.packageName(digest)
        let devices = directory.appendingPathComponent("Devices", isDirectory: true)
        let identities = ((try? FileManager.default.contentsOfDirectory(atPath: devices.path)) ?? []).compactMap(UUID.init(uuidString:))
        for device in identities {
            let file = packagesDirectory(directory, deviceID: device).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else {
                try? requestPlaceholderDownload(of: file)
                continue
            }
            let values = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                try? FileManager.default.startDownloadingUbiquitousItem(at: file)
                continue
            }
            let files = try? coordinate(file, writing: false) { url in
                try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url))
            }
            if let files { return files }
        }
        throw SyncError.downloading
    }

    /// Cleanup is best effort: a leftover package only takes space.
    func prunePackages(keeping digests: Set<String>, deviceID: UUID) {
        guard let directory else { return }
        let folder = packagesDirectory(directory, deviceID: deviceID)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasSuffix(".json") && !name.hasPrefix(".") && !digests.contains(String(name.dropLast(5))) {
            try? coordinate(folder.appendingPathComponent(name), writing: true) { try FileManager.default.removeItem(at: $0) }
        }
    }

    /// Older builds kept this device's NetEase cookies in `login.json`;
    /// `accounts.json` replaced it.
    func removeRetiredLogin(deviceID: UUID, connectionID: UUID) {
        guard self.connectionID == connectionID, let directory else { return }
        let file = directory.appendingPathComponent("Devices/\(deviceID.uuidString)/login.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try? coordinate(file, writing: true) { try FileManager.default.removeItem(at: $0) }
    }

    /// The connected folder's name, shown in settings.
    var directoryName: String? { directory?.lastPathComponent }
    var directoryPath: String? { directory?.path }

    func write<Payload: Codable>(_ record: SyncRecord<Payload>, domain: Domain, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        let file = directory.appendingPathComponent("Devices/\(record.id.uuidString)/\(domain.rawValue).json")
        try write(record, to: file)
    }

    func write<Payload: Codable>(_ record: SyncRecord<Payload>, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)
        try coordinate(file.deletingLastPathComponent(), writing: true) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try coordinate(file, writing: true) { url in
            self.decodedFiles[self.fileKey(for: url)] = nil
            try data.write(to: url, options: .atomic)
            let key = self.fileKey(for: url)
            let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .generationIdentifierKey])
            let stamp: FileStamp?
            if let identity = values.fileResourceIdentifier, let generation = values.generationIdentifier {
                stamp = FileStamp(identity: identity, generation: generation)
            } else { stamp = nil }
            self.decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
            // Only retire conflict versions already read into the domain merge;
            // a version that arrived since the read must survive the next cycle.
            for version in self.conflicts[key] ?? [] {
                version.isResolved = true
                try version.remove()
                self.decodedFiles[self.fileKey(for: version.url)] = nil
            }
            self.conflicts[key] = nil
        }
    }

    func readPlayback(connectionID: UUID) throws -> PlaybackSyncStore.ReadResult {
        _ = try connectedDirectory(connectionID: connectionID)
        return try playbackStore.read(from: self, connectionID: connectionID)
    }

    func loadPlayback(_ record: SyncRecord<PlaybackCheckpoint>, connectionID: UUID) throws -> PlaybackSession {
        let directory = try connectedDirectory(connectionID: connectionID)
        return try playbackStore.load(record, from: self, directory: directory)
    }

    func writePlayback(_ record: SyncRecord<PlaybackSession>, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        try playbackStore.write(record, to: self, directory: directory, connectionID: connectionID)
    }

    private func connectedDirectory(connectionID: UUID) throws -> URL {
        guard self.connectionID == connectionID, let directory else { throw CancellationError() }
        try checkDirectory(directory)
        return directory
    }

    private func checkDirectory(_ url: URL) throws {
        var failureDescription = ""
        do {
            var currentURL = url
            currentURL.removeAllCachedResourceValues()
            if try currentURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { return }
            failureDescription = "not a directory"
        } catch {
            let failure = error as NSError
            failureDescription = "\(failure.domain) (\(failure.code)): \(failure.localizedDescription)"
            log.error("Sync directory check failed: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
        }
        // File Provider 目录在刚启动时偶发 resourceValues 暂时失败；
        // fileExists 能直接确认目录已经存在时允许继续，真正的读写仍会受系统校验。
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return
        }
        RunLog.error(.sync, "同步目录检查失败：\(url.lastPathComponent) \(failureDescription)")
        throw SyncError.unavailable
    }

    private func validateRepository(at directory: URL) throws {
        let file = directory.appendingPathComponent("repository.json")
        try coordinate(directory, writing: true) { _ in
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
                    guard manifest.application == "Coda" else { throw SyncError.invalidRecord }
                    guard manifest.schemaVersion == 1 else { throw SyncError.newerVersion }
                } catch is DecodingError { throw SyncError.invalidRecord }
            } else {
                let manifest = Manifest(application: "Coda", schemaVersion: 1)
                try JSONEncoder().encode(manifest).write(to: file, options: .atomic)
            }
        }
    }

    func coordinate<T>(_ url: URL, writing: Bool, access: @escaping (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        let accessor: (URL) -> Void = { coordinatedURL in
            result = Result { try access(coordinatedURL) }
        }
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SyncError.unavailable }
        return try result.get()
    }

    func coordinate<T>(reading file: URL, writing directory: URL, access: @escaping (URL, URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: file, options: [], writingItemAt: directory, options: [],
                               error: &coordinationError) { file, directory in
            result = Result { try access(file, directory) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SyncError.unavailable }
        return try result.get()
    }
}

private final class SyncDirectoryPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onChange: @Sendable (URL) -> Void

    init(directory: URL, onChange: @escaping @Sendable (URL) -> Void) {
        presentedItemURL = directory
        self.onChange = onChange
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        presentedItemOperationQueue = queue
        super.init()
    }

    func presentedItemDidChange() {
        if let presentedItemURL { onChange(presentedItemURL) }
    }
    func presentedSubitemDidChange(at url: URL) { onChange(url) }
    func presentedSubitemDidAppear(at url: URL) { onChange(url) }
    func presentedItemDidMove(to newURL: URL) { onChange(newURL) }
}
