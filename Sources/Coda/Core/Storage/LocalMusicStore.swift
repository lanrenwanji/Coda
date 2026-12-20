import AVFoundation
import Combine
import CryptoKit
import Foundation

private let localMusicSupportedExtensions: Set<String> = [
    "mp3", "m4a", "aac", "flac", "alac", "wav", "aiff", "aif", "caf", "mp4", "m4b",
]

/// 单独导入的歌曲没有外部文件夹，用固定 ID 作为内部「导入的歌曲」分组。
private let localImportedFolderID = UUID(uuidString: "A11CE000-0000-4000-8000-000000000001")!
/// 文件 App 可见的自动同步文件夹（Documents/本地歌曲）。
private let localDocumentsFolderID = UUID(uuidString: "A11CE000-0000-4000-8000-000000000002")!
extension LocalMusicStore {
    static let documentsFolderID = localDocumentsFolderID
}

/// 二改 beta50：本地歌曲同步。
/// 用户选择文件夹后，把其中的音频复制进 App 自己的存储，读取内嵌标题/歌手/封面
/// 以及同名 `.lrc` 歌词；再次同步时只处理新增或有变化的文件，并删除已移除的歌曲。
/// 二改 beta63：给 App 外壳 target 调用，文件 App「在 Lyra 中打开」传入的文件夹/文件。
public enum LyraFileOpenHandler {
    public static func handle(_ url: URL) {
        Task { @MainActor in
            await LocalMusicStore.shared.addFolders([url])
        }
    }
}

@MainActor
final class LocalMusicStore: ObservableObject {
    static let shared = LocalMusicStore()

    struct FolderSummary: Identifiable, Equatable {
        let id: UUID
        let name: String
        let trackCount: Int
        let lastSyncedAt: Date?
        let error: String?

        var isRemovable: Bool { id != LocalMusicStore.documentsFolderID }
    }

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var folders: [FolderSummary] = []
    @Published private(set) var isSyncing = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private struct StoredFolder: Codable, Sendable, Identifiable {
        let id: UUID
        var name: String
        var bookmark: Data
        var lastSyncedAt: Date?
    }

    private struct StoredTrack: Codable, Sendable {
        let id: Int
        let folderID: UUID
        let relativePath: String
        let storedFileName: String
        let artworkFileName: String?
        let lyricsFileName: String?
        let title: String
        let artist: String
        let album: String
        let durationMS: Int
        let sourceSize: Int64
        let sourceModified: TimeInterval
    }

    private struct Manifest: Codable {
        var folders: [StoredFolder]
        var tracks: [StoredTrack]
    }

    private struct ExtractedMetadata: Sendable {
        let title: String
        let artist: String
        let album: String
        let durationMS: Int
        let artworkData: Data?
    }

    private struct ScanResult: Sendable {
        let folders: [StoredFolder]
        let tracks: [StoredTrack]
        let errors: [UUID: String]
    }

    private let baseDirectory = CodaPaths.applicationSupport.appendingPathComponent("LocalMusic", isDirectory: true)
    private var filesDirectory: URL { baseDirectory.appendingPathComponent("files", isDirectory: true) }
    private var artworksDirectory: URL { baseDirectory.appendingPathComponent("artwork", isDirectory: true) }
    private var lyricsDirectory: URL { baseDirectory.appendingPathComponent("lyrics", isDirectory: true) }
    /// 用户单独导入的歌曲文件先集中放进这里，再按与文件夹相同的方式扫描入库。
    private var importedDirectory: URL { baseDirectory.appendingPathComponent("Imported", isDirectory: true) }
    private var manifestURL: URL { baseDirectory.appendingPathComponent("manifest.json") }

    private var storedFolders: [StoredFolder] = []
    private var storedTracks: [StoredTrack] = []
    private var folderErrors: [UUID: String] = [:]

    
    private init() {
        ensureDirectories()
        loadManifest()
        ensureBuiltInFolders()
        rebuildPublishedState()
    }

    private func ensureBuiltInFolders() {
        #if os(iOS)
        guard let directory = CodaPaths.publicLocalMusic else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = String(localized: "本地歌曲（文件 App 自动同步）")
        if let index = storedFolders.firstIndex(where: { $0.id == localDocumentsFolderID }) {
            storedFolders[index].name = name
        } else {
            storedFolders.append(StoredFolder(id: localDocumentsFolderID, name: name, bookmark: Data(), lastSyncedAt: nil))
        }
        saveManifest()
        #endif
    }

    // MARK: - Public API

    func localFileURL(for id: Int) -> URL? {
        guard let stored = storedTracks.first(where: { $0.id == id }) else { return nil }
        return filesDirectory.appendingPathComponent(stored.storedFileName)
    }

    func lyrics(for track: Track) -> ParsedLyrics? {
        guard let stored = storedTracks.first(where: { $0.id == track.id }),
              let name = stored.lyricsFileName,
              let text = try? String(contentsOf: lyricsDirectory.appendingPathComponent(name), encoding: .utf8),
              !text.isEmpty else { return nil }
        let response = LyricResponse(
            lrc: .init(lyric: text),
            tlyric: nil,
            romalrc: nil,
            yrc: nil,
            ytlrc: nil,
            yromalrc: nil,
            lyricUser: nil,
            transUser: nil,
            nolyric: nil,
            uncollected: nil,
            pureMusic: nil,
            ttml: nil
        )
        return LyricsParser.parse(response, track: track)
    }

    func addFolders(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        var changed = false
        var activeScopes: [URL] = []
        defer {
            for url in activeScopes { url.stopAccessingSecurityScopedResource() }
        }
        for url in urls {
            // 安全作用域要一直保持到 syncAll 完成；否则 iCloud Drive /
            // File Provider 目录会在保存书签后立刻失去读取权限。
            if url.startAccessingSecurityScopedResource() { activeScopes.append(url) }
            do {
                let bookmark = try Self.makeBookmark(for: url)
                let name = url.lastPathComponent.isEmpty ? String(localized: "本地文件夹") : url.lastPathComponent
                if let index = storedFolders.firstIndex(where: { Self.sameFolder($0.bookmark, url) }) {
                    // 重新选择同一目录时刷新书签，修复之前无权限的旧授权。
                    storedFolders[index].bookmark = bookmark
                    storedFolders[index].name = name
                    storedFolders[index].lastSyncedAt = nil
                    folderErrors[storedFolders[index].id] = nil
                    changed = true
                } else {
                    storedFolders.append(StoredFolder(
                        id: UUID(),
                        name: name,
                        bookmark: bookmark,
                        lastSyncedAt: nil
                    ))
                    changed = true
                }
            } catch {
                errorMessage = String(localized: "无法保存文件夹授权：\(error.localizedDescription)")
            }
        }
        guard changed else {
            rebuildPublishedState()
            return
        }
        saveManifest()
        await syncAll()
    }

    /// 导入单个或多个本地歌曲文件。文件会被复制到 App 自己的存储，
    /// 统一放进「导入的歌曲」分组，和文件夹同步的歌曲一样支持播放、封面与离线保存。
    func importFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: importedDirectory, withIntermediateDirectories: true)
        } catch {
            errorMessage = String(localized: "无法创建本地歌曲存储：\(error.localizedDescription)")
            return
        }

        var copiedAny = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard localMusicSupportedExtensions.contains(ext) else { continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard fm.fileExists(atPath: url.path) else { continue }
            let name = url.lastPathComponent.isEmpty
                ? "\(UUID().uuidString).\(ext)"
                : url.lastPathComponent
            let destination = importedDirectory.appendingPathComponent(name, isDirectory: false)
            let temporary = importedDirectory.appendingPathComponent("tmp-\(UUID().uuidString).\(ext)")
            do {
                try fm.copyItem(at: url, to: temporary)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: temporary, to: destination)
                copiedAny = true
            } catch {
                try? fm.removeItem(at: temporary)
                errorMessage = String(localized: "导入歌曲失败：\(error.localizedDescription)")
            }
        }

        guard copiedAny else { return }
        if let index = storedFolders.firstIndex(where: { $0.id == localImportedFolderID }) {
            storedFolders[index].name = String(localized: "导入的歌曲")
        } else {
            storedFolders.append(StoredFolder(
                id: localImportedFolderID,
                name: String(localized: "导入的歌曲"),
                bookmark: Data(),
                lastSyncedAt: nil
            ))
        }
        saveManifest()
        await syncAll()
    }

    func removeFolder(_ id: UUID) {
        guard id != localDocumentsFolderID else { return }
        let removedTracks = storedTracks.filter { $0.folderID == id }
        storedFolders.removeAll { $0.id == id }
        storedTracks.removeAll { $0.folderID == id }
        folderErrors[id] = nil
        saveManifest()
        rebuildPublishedState()
        deleteFiles(for: removedTracks)
        if id == localImportedFolderID,
           let contents = try? FileManager.default.contentsOfDirectory(
               at: importedDirectory, includingPropertiesForKeys: nil
           ) {
            for file in contents { try? FileManager.default.removeItem(at: file) }
        }
        if statusMessage == nil { statusMessage = String(localized: "已移除文件夹") }
    }

    func syncIfNeeded() async {
        guard !storedFolders.isEmpty, !isSyncing else { return }
        let last = storedFolders.compactMap(\.lastSyncedAt).min()
        guard last == nil || Date().timeIntervalSince(last ?? .distantPast) > 60 || storedTracks.isEmpty else { return }
        await syncAll()
    }

    func syncAll() async {
        guard !isSyncing else { return }
        guard !storedFolders.isEmpty else {
            statusMessage = nil
            errorMessage = nil
            return
        }
        isSyncing = true
        statusMessage = String(localized: "正在同步本地歌曲…")
        errorMessage = nil
        defer { isSyncing = false }

        let folders = storedFolders
        let existing = storedTracks
        let files = filesDirectory
        let artworks = artworksDirectory
        let lyrics = lyricsDirectory
        let imported = importedDirectory
        let result = await Task.detached(priority: .userInitiated) {
            await Self.scan(
                folders: folders,
                existingTracks: existing,
                filesDirectory: files,
                artworksDirectory: artworks,
                lyricsDirectory: lyrics,
                importedDirectory: imported
            )
        }.value

        let keepIDs = Set(result.tracks.map(\.id))
        let orphaned = existing.filter { !keepIDs.contains($0.id) }
        storedFolders = result.folders
        storedTracks = result.tracks
        folderErrors = result.errors
        saveManifest()
        rebuildPublishedState()
        deleteFiles(for: orphaned)

        if result.errors.isEmpty {
            let count = storedTracks.count
            statusMessage = String(localized: "已同步 \(count) 首本地歌曲")
            errorMessage = nil
        } else {
            statusMessage = String(localized: "已同步 \(storedTracks.count) 首本地歌曲")
            errorMessage = String(localized: "部分文件夹无法访问或同步失败，请重新选择文件夹")
        }
    }

    // MARK: - Persistence

    private func ensureDirectories() {
        let fm = FileManager.default
        for directory in [baseDirectory, filesDirectory, artworksDirectory, lyricsDirectory, importedDirectory] {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return }
        storedFolders = manifest.folders
        storedTracks = manifest.tracks
    }

    private func saveManifest() {
        ensureDirectories()
        let manifest = Manifest(folders: storedFolders, tracks: storedTracks)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    private func rebuildPublishedState() {
        tracks = storedTracks.map(Self.makeTrack)
        folders = storedFolders.map { folder in
            FolderSummary(
                id: folder.id,
                name: folder.name,
                trackCount: storedTracks.filter { $0.folderID == folder.id }.count,
                lastSyncedAt: folder.lastSyncedAt,
                error: folderErrors[folder.id]
            )
        }
    }

    private func deleteFiles(for entries: [StoredTrack]) {
        guard !entries.isEmpty else { return }
        let files = filesDirectory
        let artworks = artworksDirectory
        let lyrics = lyricsDirectory
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            for entry in entries {
                try? fm.removeItem(at: files.appendingPathComponent(entry.storedFileName))
                if let name = entry.artworkFileName {
                    try? fm.removeItem(at: artworks.appendingPathComponent(name))
                }
                if let name = entry.lyricsFileName {
                    try? fm.removeItem(at: lyrics.appendingPathComponent(name))
                }
            }
        }
    }

    // MARK: - Track builder

    private static func makeTrack(_ stored: StoredTrack) -> Track {
        let artworkURL = stored.artworkFileName.map {
            CodaPaths.applicationSupport
                .appendingPathComponent("LocalMusic", isDirectory: true)
                .appendingPathComponent("artwork", isDirectory: true)
                .appendingPathComponent($0)
        }
        return Track(
            localID: stored.id,
            name: stored.title,
            artist: stored.artist,
            album: stored.album,
            durationMS: stored.durationMS,
            artworkURL: artworkURL
        )
    }

    // MARK: - Folder authorization

    private nonisolated static func makeBookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    private nonisolated static func resolveBookmark(_ data: Data) throws -> URL {
        var stale = false
        #if os(macOS)
        return try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                       relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        return try URL(resolvingBookmarkData: data, options: .withoutUI,
                       relativeTo: nil, bookmarkDataIsStale: &stale)
        #endif
    }

    private nonisolated static func sameFolder(_ bookmark: Data, _ url: URL) -> Bool {
        guard let existing = try? resolveBookmark(bookmark) else { return false }
        return existing.standardizedFileURL.path == url.standardizedFileURL.path
    }

    // MARK: - Scanning

    private nonisolated static func scan(
        folders: [StoredFolder],
        existingTracks: [StoredTrack],
        filesDirectory: URL,
        artworksDirectory: URL,
        lyricsDirectory: URL,
        importedDirectory: URL
    ) async -> ScanResult {
        var updatedFolders: [StoredFolder] = []
        var outputTracks: [StoredTrack] = []
        var errors: [UUID: String] = [:]
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]

        for var folder in folders {
            if Task.isCancelled {
                errors[folder.id] = String(localized: "同步已取消")
                outputTracks.append(contentsOf: existingTracks.filter { $0.folderID == folder.id })
                updatedFolders.append(folder)
                continue
            }
            let existingForFolder = existingTracks.filter { $0.folderID == folder.id }
            var existingByPath: [String: StoredTrack] = [:]
            for track in existingForFolder { existingByPath[track.relativePath] = track }

            let folderURL: URL
            do {
                if folder.id == localImportedFolderID {
                    try FileManager.default.createDirectory(at: importedDirectory, withIntermediateDirectories: true)
                    folderURL = importedDirectory
                } else if folder.id == localDocumentsFolderID, let publicDirectory = CodaPaths.publicLocalMusic {
                    try FileManager.default.createDirectory(at: publicDirectory, withIntermediateDirectories: true)
                    folderURL = publicDirectory
                } else {
                    folderURL = try resolveBookmark(folder.bookmark)
                }
            } catch {
                errors[folder.id] = String(localized: "无法访问文件夹，请重新选择")
                outputTracks.append(contentsOf: existingForFolder)
                updatedFolders.append(folder)
                continue
            }
            let scoped = folderURL.startAccessingSecurityScopedResource()
            defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }

            guard let files = collectFiles(in: folderURL, keys: keys) else {
                errors[folder.id] = String(localized: "无法读取文件夹")
                outputTracks.append(contentsOf: existingForFolder)
                updatedFolders.append(folder)
                continue
            }

            var kept: [StoredTrack] = []
            var seen = Set<String>()
            var hadError = false

            for fileURL in files {
                if Task.isCancelled { break }
                let ext = fileURL.pathExtension.lowercased()
                guard localMusicSupportedExtensions.contains(ext) else { continue }
                // 枚举出来的每个文件 URL 也可能是独立的安全作用域 URL。
                let fileScoped = fileURL.startAccessingSecurityScopedResource()
                defer { if fileScoped { fileURL.stopAccessingSecurityScopedResource() } }
                guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                // iCloud Drive 里的音频可能还没下载到本机，先触发下载并等待。
                if values.isUbiquitousItem == true,
                   values.ubiquitousItemDownloadingStatus == .notDownloaded {
                    try? fm.startDownloadingUbiquitousItem(at: fileURL)
                    for _ in 0..<30 {
                        if Task.isCancelled { break }
                        try? await Task.sleep(for: .milliseconds(500))
                        let current = try? fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                        if current?.ubiquitousItemDownloadingStatus != .notDownloaded { break }
                    }
                }
                let relative = relativePath(of: fileURL, in: folderURL)
                guard !relative.isEmpty else { continue }
                seen.insert(relative)
                let sourceSize = Int64(values.fileSize ?? 0)
                let sourceModified = values.contentModificationDate?.timeIntervalSince1970 ?? 0

                if let old = existingByPath[relative],
                   old.sourceSize == sourceSize,
                   abs(old.sourceModified - sourceModified) < 0.001,
                   fm.fileExists(atPath: filesDirectory.appendingPathComponent(old.storedFileName).path) {
                    kept.append(old)
                    continue
                }

                let id = existingByPath[relative]?.id ?? stableID(folderID: folder.id, relativePath: relative)
                let storedName = "\(abs(id)).\(ext)"
                let destination = filesDirectory.appendingPathComponent(storedName)
                let temporary = filesDirectory.appendingPathComponent("tmp-\(UUID().uuidString).\(ext)")
                do {
                    try fm.copyItem(at: fileURL, to: temporary)
                    if fm.fileExists(atPath: destination.path) {
                        try fm.removeItem(at: destination)
                    }
                    try fm.moveItem(at: temporary, to: destination)
                } catch {
                    try? fm.removeItem(at: temporary)
                    hadError = true
                    continue
                }

                guard let metadata = await extractMetadata(url: destination, originalFileName: fileURL.lastPathComponent) else {
                    try? fm.removeItem(at: destination)
                    continue
                }

                let artworkName: String?
                if let artworkData = metadata.artworkData, !artworkData.isEmpty {
                    let name = "\(abs(id)).img"
                    do {
                        try artworkData.write(to: artworksDirectory.appendingPathComponent(name), options: .atomic)
                        artworkName = name
                    } catch {
                        artworkName = existingByPath[relative]?.artworkFileName
                    }
                } else {
                    artworkName = nil
                }

                let lyricsName = copySidecarLyrics(
                    for: fileURL,
                    trackID: id,
                    lyricsDirectory: lyricsDirectory
                )

                kept.append(StoredTrack(
                    id: id,
                    folderID: folder.id,
                    relativePath: relative,
                    storedFileName: storedName,
                    artworkFileName: artworkName,
                    lyricsFileName: lyricsName,
                    title: metadata.title,
                    artist: metadata.artist,
                    album: metadata.album,
                    durationMS: metadata.durationMS,
                    sourceSize: sourceSize,
                    sourceModified: sourceModified
                ))
            }

            if Task.isCancelled || hadError && kept.isEmpty {
                errors[folder.id] = hadError
                    ? String(localized: "部分文件无法读取或复制")
                    : String(localized: "同步已取消")
                outputTracks.append(contentsOf: existingForFolder)
                updatedFolders.append(folder)
                continue
            }
            if hadError {
                errors[folder.id] = String(localized: "部分文件无法读取或复制")
            }
            folder.lastSyncedAt = Date()
            updatedFolders.append(folder)
            outputTracks.append(contentsOf: kept)
            // `seen` intentionally kept only for readability of the loop above;
            // missing files are omitted because `kept` only receives scanned paths.
            _ = seen
        }

        return ScanResult(folders: updatedFolders, tracks: outputTracks.sorted { lhs, rhs in
            if lhs.title.localizedCaseInsensitiveCompare(rhs.title) != .orderedSame {
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            return lhs.artist.localizedCaseInsensitiveCompare(rhs.artist) == .orderedAscending
        }, errors: errors)
    }

    private nonisolated static func collectFiles(in folderURL: URL, keys: [URLResourceKey]) -> [URL]? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }
        var result: [URL] = []
        for case let url as URL in enumerator {
            result.append(url)
        }
        return result
    }

    private nonisolated static func relativePath(of file: URL, in folder: URL) -> String {
        let folderComponents = folder.standardizedFileURL.pathComponents
        let fileComponents = file.standardizedFileURL.pathComponents
        guard fileComponents.count > folderComponents.count,
              Array(fileComponents.prefix(folderComponents.count)) == folderComponents else {
            return file.lastPathComponent
        }
        return fileComponents.dropFirst(folderComponents.count).joined(separator: "/")
    }

    private nonisolated static func stableID(folderID: UUID, relativePath: String) -> Int {
        let digest = SHA256.hash(data: Data("\(folderID.uuidString)|\(relativePath)".utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(8) { value = (value << 8) | UInt64(byte) }
        value &= 0x7FFF_FFFF_FFFF_FFFF
        return -Int(value == 0 ? 1 : value)
    }

    private nonisolated static func copySidecarLyrics(
        for audioURL: URL,
        trackID: Int,
        lyricsDirectory: URL
    ) -> String? {
        let base = audioURL.deletingPathExtension()
        let candidates = [
            base.appendingPathExtension("lrc"),
            base.appendingPathExtension("LRC"),
        ]
        let name = "\(abs(trackID)).lrc"
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            let scoped = candidate.startAccessingSecurityScopedResource()
            defer { if scoped { candidate.stopAccessingSecurityScopedResource() } }
            if let text = try? String(contentsOf: candidate, encoding: .utf8),
               (try? text.write(to: lyricsDirectory.appendingPathComponent(name), atomically: true, encoding: .utf8)) != nil {
                return name
            }
        }
        return nil
    }

    private nonisolated static func extractMetadata(
        url: URL,
        originalFileName: String
    ) async -> ExtractedMetadata? {
        let asset = AVURLAsset(url: url)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else { return nil }

        var title = ""
        var artist = ""
        var album = ""
        var artworkData: Data?
        for item in (try? await asset.load(.commonMetadata)) ?? [] {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle:
                if let value = try? await item.load(.stringValue), !value.isEmpty { title = value }
            case .commonKeyArtist:
                if let value = try? await item.load(.stringValue), !value.isEmpty { artist = value }
            case .commonKeyAlbumName:
                if let value = try? await item.load(.stringValue), !value.isEmpty { album = value }
            case .commonKeyArtwork:
                if let value = try? await item.load(.dataValue), !value.isEmpty { artworkData = value }
            default:
                break
            }
        }

        var durationMS = 0
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 { durationMS = Int(seconds * 1000) }
        }

        if title.isEmpty {
            let base = (originalFileName as NSString).deletingPathExtension
            if let range = base.range(of: " - ") {
                let left = String(base[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let right = String(base[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !left.isEmpty { artist = left }
                if !right.isEmpty { title = right }
            }
            if title.isEmpty { title = base }
        }
        if artist.isEmpty { artist = String(localized: "未知歌手") }
        if album.isEmpty { album = String(localized: "本地歌曲") }

        return ExtractedMetadata(
            title: title,
            artist: artist,
            album: album,
            durationMS: durationMS,
            artworkData: artworkData
        )
    }
}