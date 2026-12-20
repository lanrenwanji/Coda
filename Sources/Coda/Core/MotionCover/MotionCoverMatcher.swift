import Foundation

/// Finds the Apple Music release a song belongs to. Motion artwork is made for
/// one release, so the release has to match, not just the song: the wrong
/// moving cover is worse than the right still one.
struct MotionCoverMatcher: Sendable {
    enum Outcome: Equatable, Sendable {
        case video(albumID: String, playlist: URL)
        /// The release was found and has no motion artwork.
        case noVideo
        case unmatched
    }

    /// Album pages opened per song at most.
    static let pageLimit = 4

    /// The search page for a term, and the page of an album. Both throw when
    /// the network fails, which must not be remembered as "no such album".
    let searchPage: @Sendable (String) async throws -> String
    let albumPage: @Sendable (String) async throws -> String

    func find(_ track: Track) async throws -> Outcome {
        let target = RecordingTarget(track: track)
        // 二改 beta41：Apple Music 插件曲目可能没有专辑名；不再强制要求专辑名，
        // 缺专辑时跳过专辑分支，直接用歌名 + 歌手搜索歌曲。
        guard let artist = track.artists.first?.name, !artist.isEmpty else { return .unmatched }
        var opened = Set<String>()
        var matched = false

        func open(_ ids: [String], allowAnyRelease: Bool) async throws -> Outcome? {
            for id in ids where opened.count < Self.pageLimit && opened.insert(id).inserted {
                try Task.checkCancellation()
                guard let album = AppleMusicPage.album(try await albumPage(id)),
                      (allowAnyRelease ? Self.acceptsSong(album, track: track, target: target)
                                       : Self.accepts(album, track: track, target: target)) else { continue }
                matched = true
                if let playlist = album.tallVideo ?? album.squareVideo { return .video(albumID: album.id, playlist: playlist) }
            }
            return nil
        }

        // By album first: its own page settles both questions at once.
        if !target.album.isEmpty,
           let hits = AppleMusicPage.search(try await searchPage("\(track.album.name) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name) && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            // "Midnights" before "Midnights (3am Edition)", whose cover differs.
            let exact = albums.filter { Self.exactTitle($0.title, track.album.name) }
            if let found = try await open((exact.isEmpty ? albums : exact).map(\.id), allowAnyRelease: false) { return found }
        }
        if matched { return .noVideo }
        // Compilations and albums filed under another artist: by the song.
        // 同一首歌可能落在精选集/单曲里（专辑名与曲目元数据不一致），
        // 歌曲分支只要专辑页里有同一录音（标题、歌手、时长匹配）就接受。
        let keyword = RecordingTitle.searchKeyword(for: track)
        for query in [keyword, "\(track.name) \(artist)"] {
            if let hits = AppleMusicPage.search(try await searchPage(query)) {
                let songs = hits.songs.filter {
                    RecordingMatcher.titleMatch($0.title, target: target) != nil
                        && RecordingMatcher.creditsMainArtist($0.artists, target: target)
                }
                if let found = try await open(songs.map(\.albumID), allowAnyRelease: true) { return found }
            }
        }
        return matched ? .noVideo : .unmatched
    }

    /// The same release, and the song is on it at the same length.
    static func accepts(_ album: AppleMusicPage.Album, track: Track, target: RecordingTarget) -> Bool {
        guard sameRelease(album.title, track.album.name) else { return false }
        return album.tracks.contains {
            RecordingMatcher.score(title: $0.title, artists: [$0.artist] + album.artists, album: album.title,
                                   duration: $0.duration, target: target, policy: .playback) != nil
        }
    }

    /// 歌曲分支使用：专辑名可能不同（精选集/单曲），只要专辑页内有同一录音即可。
    static func acceptsSong(_ album: AppleMusicPage.Album, track: Track, target: RecordingTarget) -> Bool {
        album.tracks.contains {
            RecordingMatcher.score(title: $0.title, artists: [$0.artist] + album.artists, album: album.title,
                                   duration: $0.duration, target: target, policy: .playback) != nil
        }
    }

    static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = RecordingTitle(plainAlbum(lhs)), rhs = RecordingTitle(plainAlbum(rhs))
        return !lhs.base.isEmpty && lhs.base == rhs.base && lhs.versions == rhs.versions
    }

    private static func exactTitle(_ lhs: String, _ rhs: String) -> Bool {
        RecordingMatcher.normalized(plainAlbum(lhs)) == RecordingMatcher.normalized(plainAlbum(rhs))
    }

    /// Apple files singles as "稻香 - Single"; other catalogs use the bare title.
    private static func plainAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s+-\s+(single|ep)$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}
