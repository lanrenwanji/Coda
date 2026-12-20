import Foundation

/// Motion covers on disk, and what is known about the albums that have none.
/// Lookups run in the background; until one succeeds the still cover shows.
@MainActor
final class MotionCoverStore {
    static let shared = MotionCoverStore()

    struct Entry: Codable, Equatable {
        /// File name of the video; nil when the album has no motion artwork
        /// or was not found (`matched`).
        var file: String?
        var matched: Bool
        var checkedAt: Date
    }

    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    nonisolated static let maximumFileBytes: Int64 = 30 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 7 * 86_400
    private static let unmatchedLifetime: TimeInterval = 86_400
    private static let failureLifetime: TimeInterval = 5 * 60

    private let directory: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<URL?, Error>] = [:]
    private var generation = 0

    init(directory: URL = CodaPaths.motionCovers, fetcher: MotionCoverFetcher = .init(), now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    private static func index(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// One key for every song of an album; nil when the album is unknown.
    static func albumKey(_ track: Track) -> String? {
        let album = RecordingMatcher.normalized(track.album.name)
        guard !album.isEmpty, let artist = track.artists.first.map({ RecordingArtistName.key($0.name) }), !artist.isEmpty else { return nil }
        // 二改 beta36：缓存键升级，确保旧版只查 Apple Music、没查到动态封面的记录会重新尝试网易云动态封面。
        return "v2|\(artist)|\(album)"
    }

    /// A song that was not found says nothing about the rest of its album.
    private static func songKey(_ track: Track, album: String) -> String {
        "\(album)|\(RecordingMatcher.normalized(track.name))"
    }

    /// The saved video, without waiting.
    func cached(for track: Track) -> URL? {
        guard let key = Self.albumKey(track), let file = entries[key]?.file else { return nil }
        let url = directory.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The video for the song's album, matched and downloaded when needed.
    func video(for track: Track) async -> URL? {
        guard let album = Self.albumKey(track) else { return nil }
        if let url = cached(for: track) {
            try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            return url
        }
        let song = Self.songKey(track, album: album)
        if isCurrent(entries[album]) || isCurrent(entries[song]) { return nil }
        if let failed = failures[song], now().timeIntervalSince(failed) < Self.failureLifetime { return nil }

        // Not tied to the caller: skipping on quickly must not throw away a
        // lookup that the next song of the album would start again.
        let task = inflight[song] ?? Task { try await self.load(track, album: album, song: song) }
        inflight[song] = task
        defer { if inflight[song] == task { inflight[song] = nil } }
        do {
            return try await task.value
        } catch {
            failures[song] = now()
            RunLog.warning(.playback, "动态封面查找失败：\(RunLog.describe(error))")
            return nil
        }
    }

    private func load(_ track: Track, album: String, song: String) async throws -> URL? {
        let started = generation
        // 二改 beta36：网易云歌曲优先使用网易云自己的动态封面，失败或没有时再回退 Apple Music。
        if track.provider == .netease {
            let musicU = MusicProvider.netease.platform.sessionCredentials["MUSIC_U"]
            if let musicU, !musicU.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let videoURL = await fetcher.netEaseVideo(for: track, musicU: musicU) {
                let name = "netease-\(track.id).mp4"
                let destination = directory.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    let raw = directory.appendingPathComponent(name + ".raw")
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        try? FileManager.default.removeItem(at: raw)
                        try await fetcher.downloadDirect(videoURL, to: raw)
                        #if os(iOS)
                        guard let normalized = await MotionCoverVideoNormalizer.ensureThreeByFour(source: raw, destination: destination) else {
                            try? FileManager.default.removeItem(at: raw)
                            throw MotionCoverStore.Failure.unusablePlaylist
                        }
                        if normalized.path != destination.path {
                            try? FileManager.default.moveItem(at: normalized, to: destination)
                        }
                        #else
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: raw, to: destination)
                        #endif
                        try? FileManager.default.removeItem(at: raw)
                    } catch {
                        try? FileManager.default.removeItem(at: raw)
                        RunLog.warning(.playback, "网易云动态封面下载失败：\(RunLog.describe(error))")
                    }
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard generation == started else {
                        try? FileManager.default.removeItem(at: destination)
                        return nil
                    }
                    entries[album] = Entry(file: name, matched: true, checkedAt: now())
                    trim(keeping: name)
                    save()
                    RunLog.info(.playback, "已匹配动态封面（网易云歌曲 \(track.id)）")
                    return destination
                }
            }
        }
        switch try await fetcher.find(track) {
        case .video(let albumID, let playlist):
            let name = "\(albumID).mp4"
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                try await fetcher.download(playlist, to: url)
            }
            // Cleared meanwhile: leave nothing behind.
            guard generation == started else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            entries[album] = Entry(file: name, matched: true, checkedAt: now())
            trim(keeping: name)
            save()
            RunLog.info(.playback, "已匹配动态封面（Apple Music 专辑 \(albumID)）")
            return url
        case .noVideo:
            guard generation == started else { return nil }
            entries[album] = Entry(file: nil, matched: true, checkedAt: now())
        case .unmatched:
            guard generation == started else { return nil }
            entries[song] = Entry(file: nil, matched: false, checkedAt: now())
        }
        save()
        return nil
    }

    private func isCurrent(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil else { return false }
        return now().timeIntervalSince(entry.checkedAt) < (entry.matched ? Self.noVideoLifetime : Self.unmatchedLifetime)
    }

    func clear() {
        generation += 1
        entries = [:]
        failures = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    private func save() {
        entries = entries.filter { $0.value.file != nil || isCurrent($0.value) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Drops the videos unused for longest once the folder outgrows its limit.
    private func trim(keeping current: String) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "mp4" }
            .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
            } }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used }) where total > Self.maximumBytes && file.url.lastPathComponent != current {
            try? FileManager.default.removeItem(at: file.url)
            entries = entries.filter { $0.value.file != file.url.lastPathComponent }
            total -= file.size
        }
    }
}

/// The network side of motion covers.
struct MotionCoverFetcher: Sendable {
    /// Apple answers a desktop browser with the full page.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let storefront = Storefront()

    /// Apple redirects other regions' pages to the visitor's own storefront,
    /// dropping the search; the redirect tells which one to ask instead.
    actor Storefront {
        private(set) var code = "cn"
        func learn(_ code: String) { self.code = code }
    }

    let session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? (UserDefaults.standard.bool(forKey: "settings.motionCoverLowData")
            ? Self.lowDataAllowedSession : Self.defaultSession)
    }

    private static func makeSession(allowsConstrained: Bool) -> URLSession {
        // Pages are parsed once and the result is kept, so nothing is cached
        // here; no cookies either, the pages are public.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.allowsConstrainedNetworkAccess = allowsConstrained
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }

    /// 默认遵守系统低数据模式（constrained=false 时系统拒绝请求）。
    static let defaultSession: URLSession = makeSession(allowsConstrained: false)
    /// 用户打开「低数据模式下下载动态封面」后使用的会话。
    static let lowDataAllowedSession: URLSession = makeSession(allowsConstrained: true)

    func find(_ track: Track) async throws -> MotionCoverMatcher.Outcome {
        try await MotionCoverMatcher(
            searchPage: { term in
                try await page("search", query: [URLQueryItem(name: "term", value: term)])
            },
            albumPage: { id in try await page("album/\(id)") }
        ).find(track)
    }

    func netEaseVideo(for track: Track, musicU: String) async -> URL? {
        await NetEaseDynamicCover.videoURL(for: track, musicU: musicU, session: session)
    }

    func downloadDirect(_ url: URL, to destination: URL) async throws {
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MotionCoverStore.Failure.badResponse
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 1024, size <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func page(_ path: String, query: [URLQueryItem] = []) async throws -> String {
        for _ in 0..<2 {
            let code = await Self.storefront.code
            var address = URLComponents(string: "https://music.apple.com/\(code)/\(path)")!
            if !query.isEmpty { address.queryItems = query }
            let (data, response) = try await session.data(from: address.url!)
            guard let http = response as? HTTPURLResponse else { throw MotionCoverStore.Failure.badResponse }
            if http.statusCode == 404 { return "" }
            guard (200..<300).contains(http.statusCode) else { throw MotionCoverStore.Failure.badResponse }
            if let landed = Self.storefrontCode(in: http.url), landed != code {
                await Self.storefront.learn(landed)
                continue
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw MotionCoverStore.Failure.badResponse
    }

    static func storefrontCode(in url: URL?) -> String? {
        guard let code = url?.pathComponents.dropFirst().first, code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return code
    }

    func download(_ master: URL, to destination: URL) async throws {
        guard let variant = MotionCoverPlaylist.variant(in: try await text(master), at: master),
              let media = MotionCoverPlaylist.mediaFile(in: try await text(variant), at: variant) else {
            throw MotionCoverStore.Failure.unusablePlaylist
        }
        guard media.length <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        let (file, response) = try await session.download(from: media.url)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == media.length else { throw MotionCoverStore.Failure.badResponse }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func text(_ url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MotionCoverStore.Failure.badResponse }
        return String(decoding: data, as: UTF8.self)
    }
}
