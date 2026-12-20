import CryptoKit
import Foundation
import AVFoundation

/// 二改 beta38：先查当前平台自己的动态封面，没有时再依次匹配其他平台的原生动态封面，
/// 最后再由播放层回退 Apple Music。
/// - 网易云：游客身份 `MUSIC_A` + 公开 `/api/songplay/dynamic-cover`
/// - QQ 音乐：专辑详情 `dynamicCoverVid` + `music.stream.MvUrlProxy.GetMvUrls`
/// - 酷狗音乐：`/v2/album/audio` 动态封面接口（标准版签名）
enum PlatformDynamicCover {
    struct ResolvedVideo {
        let url: URL
        let fileName: String
        let sourceName: String
    }

    static func nativeKey(for track: Track) -> String? {
        // 二改 beta43：Apple Music 曲目 ID 是负数（例如 -31885343078558814），
        // 之前 guard track.id > 0 直接把它们挡在跨平台动态封面搜索之外，
        // 导致《声音的隐喻》这类 Apple Music 曲目永远只能走保底/Apple Music 兜底。
        // 这里不再要求 ID 为正，跨平台匹配只依赖歌名 + 歌手。
        guard track.id != 0 else { return nil }
        return "native|v6|\(track.provider.rawValue)|\(track.id)"
    }

    static func candidateScore(track: Track, candidateName: String, candidateArtist: String) -> Int {
        let targetName = RecordingMatcher.normalized(track.name)
        let normalizedCandidate = RecordingMatcher.normalized(candidateName)
        guard !targetName.isEmpty, !normalizedCandidate.isEmpty else { return 0 }
        var score: Int
        if targetName == normalizedCandidate {
            score = 100
        } else if normalizedCandidate.contains(targetName) || targetName.contains(normalizedCandidate) {
            score = 60
        } else {
            return 0
        }
        let targetArtist = RecordingMatcher.normalized(track.artists.first?.name ?? track.artistNames)
        let normalizedArtist = RecordingMatcher.normalized(candidateArtist)
        if !targetArtist.isEmpty, !normalizedArtist.isEmpty {
            if normalizedArtist.contains(targetArtist) || targetArtist.contains(normalizedArtist) {
                score += 30
            } else {
                score -= 20
            }
        }
        return score
    }

    private static func searchKeyword(for track: Track) -> String {
        let artist = track.artists.first?.name ?? track.artistNames
        return "\(track.name) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 返回动态封面（优先当前平台，其次其他平台）；nil 表示所有平台都明确没有，抛错表示临时失败可稍后重试。
    static func resolveNativeVideo(for track: Track, session: URLSession) async throws -> ResolvedVideo? {
        var hadError = false
        let own = track.provider

        // 1. 当前平台自己的动态封面
        do {
            switch own {
            case .netease:
                if let url = try await NetEaseDynamicCover.videoURL(for: track, session: session) {
                    return ResolvedVideo(url: url, fileName: "netease-\(track.id).mp4", sourceName: "网易云")
                }
            case .qq:
                if let mid = QQDynamicCover.albumMID(for: track),
                   let url = try await QQDynamicCover.videoURL(albumMID: mid, session: session) {
                    return ResolvedVideo(url: url, fileName: "qq-\(mid).mp4", sourceName: "QQ音乐")
                }
            case .kugou:
                if let audioID = KugouDynamicCover.albumAudioID(for: track),
                   let url = try await KugouDynamicCover.videoURL(albumAudioID: audioID, albumID: KugouDynamicCover.albumID(for: track), session: session) {
                    return ResolvedVideo(url: url, fileName: "kugou-\(audioID).mp4", sourceName: "酷狗")
                }
            default:
                break
            }
        } catch {
            hadError = true
            RunLog.info(.playback, "\(own.rawValue) 本平台动态封面查询失败：\(RunLog.describe(error))")
        }

        // 2. 当前平台没有时，再从其他平台按歌名 + 歌手搜索匹配
        var platforms: [MusicProvider] = []
        switch own {
        case .qq:
            if QQDynamicCover.albumMID(for: track) == nil { platforms.append(.qq) }
        case .kugou:
            if KugouDynamicCover.albumAudioID(for: track) == nil { platforms.append(.kugou) }
        default:
            break
        }
        for platform in [MusicProvider.netease, .qq, .kugou] where platform != own {
            platforms.append(platform)
        }
        var seen = Set<MusicProvider>()
        for platform in platforms {
            guard seen.insert(platform).inserted else { continue }
            do {
                if let resolved = try await searchNativeVideo(on: platform, for: track, session: session) {
                    return resolved
                }
            } catch {
                hadError = true
                RunLog.info(.playback, "\(platform.rawValue) 动态封面匹配失败：\(RunLog.describe(error))")
            }
        }
        if hadError { throw URLError(.badServerResponse) }
        return nil
    }

    private static func searchNativeVideo(on platform: MusicProvider, for track: Track, session: URLSession) async throws -> ResolvedVideo? {
        let keyword = searchKeyword(for: track)
        guard !keyword.isEmpty else { return nil }
        switch platform {
        case .netease:
            guard let songID = try await NetEaseDynamicCover.searchSongID(keyword: keyword, track: track, session: session),
                  let url = try await NetEaseDynamicCover.videoURL(songID: songID, session: session) else { return nil }
            return ResolvedVideo(url: url, fileName: "netease-\(songID).mp4", sourceName: "网易云")
        case .qq:
            guard let albumMID = try await QQDynamicCover.searchAlbumMID(keyword: keyword, track: track, session: session),
                  let url = try await QQDynamicCover.videoURL(albumMID: albumMID, session: session) else { return nil }
            return ResolvedVideo(url: url, fileName: "qq-\(albumMID).mp4", sourceName: "QQ音乐")
        case .kugou:
            guard let audioID = try await KugouDynamicCover.searchAlbumAudioID(keyword: keyword, track: track, session: session),
                  let url = try await KugouDynamicCover.videoURL(albumAudioID: audioID, albumID: nil, session: session) else { return nil }
            return ResolvedVideo(url: url, fileName: "kugou-\(audioID).mp4", sourceName: "酷狗")
        default:
            return nil
        }
    }
}

// MARK: - 网易云音乐

/// 二改 beta37：网易云动态封面不再依赖登录 Cookie。
/// 先用匿名游客接口拿 `MUSIC_A`，再请求 `/api/songplay/dynamic-cover?songId=...`。
enum NetEaseDynamicCover {
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    static func videoURL(for track: Track, session: URLSession) async throws -> URL? {
        guard track.provider == .netease, track.id > 0 else { return nil }
        return try await videoURL(songID: String(track.id), session: session)
    }

    /// 按歌名 + 歌手搜索网易云歌曲，返回匹配度最高的歌曲 ID。
    static func searchSongID(keyword: String, track: Track, session: URLSession) async throws -> String? {
        guard var components = URLComponents(string: "https://music.163.com/api/search/get/web") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "s", value: keyword),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "5"),
            URLQueryItem(name: "offset", value: "0"),
        ]
        guard let url = components.url else { return nil }
        guard let token = await NetEaseGuestSession.shared.musicA(session: session) else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("os=pc; MUSIC_A=\(token)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else { return nil }
        var bestID: String?
        var bestScore = 0
        for song in songs {
            let idValue: String
            if let number = song["id"] as? NSNumber {
                idValue = String(number.int64Value)
            } else if let text = song["id"] as? String {
                idValue = text
            } else {
                continue
            }
            let name = song["name"] as? String ?? ""
            let artists = (song["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.joined(separator: " ")
            let score = PlatformDynamicCover.candidateScore(track: track, candidateName: name, candidateArtist: artists)
            if score > bestScore {
                bestScore = score
                bestID = idValue
            }
        }
        return bestID
    }

    static func videoURL(songID: String, session: URLSession) async throws -> URL? {
        var retried = false
        while true {
            let token = await NetEaseGuestSession.shared.musicA(session: session)
            guard let token else { throw URLError(.userAuthenticationRequired) }
            let urlString = "https://music.163.com/api/songplay/dynamic-cover?songId=\(songID)"
            guard let url = URL(string: urlString) else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 12
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            request.setValue("os=pc; MUSIC_A=\(token)", forHTTPHeaderField: "Cookie")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw URLError(.cannotParseResponse)
            }
            let code = (json["code"] as? NSNumber)?.intValue ?? -1
            if code == 301 {
                await NetEaseGuestSession.shared.invalidate(token)
                if !retried {
                    retried = true
                    continue
                }
                throw URLError(.userAuthenticationRequired)
            }
            guard code == 200 else { return nil }
            guard let dataObject = json["data"] as? [String: Any] else { return nil }
            for key in ["videoPlayUrl", "videoUrl", "url", "coverUrl"] {
                guard let raw = dataObject[key] as? String, !raw.isEmpty else { continue }
                if key == "coverUrl", !raw.lowercased().contains(".mp4") { continue }
                guard let video = normalizedURL(raw) else { continue }
                return video
            }
            return nil
        }
    }

    private static func normalizedURL(_ raw: String) -> URL? {
        let value = raw.hasPrefix("//") ? "https:" + raw : raw
        guard let url = URL(string: value) else { return nil }
        guard let host = url.host?.lowercased(), host.hasSuffix("music.126.net") else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "https"
        return components?.url
    }
}

actor NetEaseGuestSession {
    static let shared = NetEaseGuestSession()

    private let defaults: UserDefaults
    private var cachedToken: String?
    private var inFlight: Task<String?, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let token = defaults.string(forKey: "lyra.neteaseGuest.musicA"),
           defaults.double(forKey: "lyra.neteaseGuest.expiresAt") > Date().timeIntervalSince1970 {
            cachedToken = token
        }
    }

    func musicA(session: URLSession) async -> String? {
        if let cachedToken, !cachedToken.isEmpty { return cachedToken }
        if let inFlight { return await inFlight.value }
        let task = Task<String?, Never> {
            await self.registerGuest(session: session)
        }
        inFlight = task
        let token = await task.value
        inFlight = nil
        if let token, !token.isEmpty {
            cachedToken = token
            defaults.set(token, forKey: "lyra.neteaseGuest.musicA")
            defaults.set(Date().timeIntervalSince1970 + 150 * 86_400, forKey: "lyra.neteaseGuest.expiresAt")
        }
        return token
    }

    func invalidate(_ token: String) {
        if cachedToken == token {
            cachedToken = nil
            defaults.removeObject(forKey: "lyra.neteaseGuest.musicA")
            defaults.removeObject(forKey: "lyra.neteaseGuest.expiresAt")
        }
    }

    private func registerGuest(session: URLSession) async -> String? {
        for attempt in 0..<6 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            if let token = await registerOnce(session: session) {
                return token
            }
        }
        return nil
    }

    private func registerOnce(session: URLSession) async -> String? {
        let deviceID = (0..<26).map { _ in "0123456789ABCDEF".randomElement()! }.reduce(into: "") { $0.append($1) }
        let username = Self.guestUsername(deviceID: deviceID)
        guard let encoded = username.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://music.163.com/api/register/anonimous?username=\(encoded)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("os=pc", forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["code"] as? NSNumber)?.intValue == 200 else { return nil }
            guard let header = http.allHeaderFields.first(where: {
                ($0.key as? String)?.caseInsensitiveCompare("Set-Cookie") == .orderedSame
            })?.value as? String else { return nil }
            for part in header.components(separatedBy: CharacterSet(charactersIn: ";,")) {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("MUSIC_A=") {
                    let value = String(trimmed.dropFirst("MUSIC_A=".count))
                    return value.isEmpty ? nil : value
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func guestUsername(deviceID: String) -> String {
        let key = Array("3go8&$8*3*3h0k(2)2".utf8)
        let bytes = Array(deviceID.utf8)
        let mixed = bytes.enumerated().map { $0.element ^ key[$0.offset % key.count] }
        let digest = Data(Insecure.MD5.hash(data: Data(mixed))).base64EncodedString()
        return Data("\(deviceID) \(digest)".utf8).base64EncodedString()
    }
}

// MARK: - QQ 音乐

enum QQDynamicCover {
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    static func albumMID(for track: Track) -> String? {
        guard track.provider == .qq else { return nil }
        if let value = track.platformSong?.qq?.albumMID, !value.isEmpty { return value }
        guard let data = track.platformSong?.reference.pluginData else { return nil }
        for key in ["qqAlbumMID", "albumMid", "albumMID"] {
            if let value = data[key]?.string, !value.isEmpty { return value }
        }
        if let album = data["_album"]?.object, let value = album["id"]?.string, !value.isEmpty {
            return value
        }
        return nil
    }

    static func videoURL(for track: Track, session: URLSession) async throws -> URL? {
        guard let albumMID = albumMID(for: track) else { return nil }
        return try await videoURL(albumMID: albumMID, session: session)
    }

    static func searchAlbumMID(keyword: String, track: Track, session: URLSession) async throws -> String? {
        guard var components = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/search_cp") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "w", value: keyword),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "5"),
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = json["data"] as? [String: Any],
              let songObject = dataObject["song"] as? [String: Any],
              let list = songObject["list"] as? [[String: Any]] else { return nil }
        var bestMID: String?
        var bestScore = 0
        for song in list {
            guard let albumMID = song["albummid"] as? String, !albumMID.isEmpty else { continue }
            let name = song["songname"] as? String ?? ""
            let singers = (song["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.joined(separator: " ")
            let score = PlatformDynamicCover.candidateScore(track: track, candidateName: name, candidateArtist: singers)
            if score > bestScore {
                bestScore = score
                bestMID = albumMID
            }
        }
        return bestMID
    }

    static func videoURL(albumMID: String, session: URLSession) async throws -> URL? {
        let detail = try await post([
            "comm": ["ct": 24, "cv": 0],
            "req": [
                "module": "music.musichallAlbum.AlbumInfoServer",
                "method": "GetAlbumDetail",
                "param": ["albumMid": albumMID],
            ],
        ], session: session)
        let detailReq = detail["req"] as? [String: Any]
        let detailCode = (detailReq?["code"] as? NSNumber)?.intValue ?? -1
        guard detailCode == 0 else { throw URLError(.badServerResponse) }
        guard let basic = (detailReq?["data"] as? [String: Any])?["basicInfo"] as? [String: Any],
              let vid = basic["dynamicCoverVid"] as? String, !vid.isEmpty else { return nil }

        let media = try await post([
            "comm": ["ct": 24, "cv": 0],
            "req": [
                "module": "music.stream.MvUrlProxy",
                "method": "GetMvUrls",
                "param": ["vids": [vid]],
            ],
        ], session: session)
        let mediaReq = media["req"] as? [String: Any]
        let mediaCode = (mediaReq?["code"] as? NSNumber)?.intValue ?? -1
        guard mediaCode == 0 else { throw URLError(.badServerResponse) }
        guard let data = mediaReq?["data"] as? [String: Any],
              let entry = data[vid] as? [String: Any],
              let files = entry["mp4"] as? [[String: Any]] else { return nil }
        // 优先 1080P（40），其次 720P（30）、480P（20）、360P（10）；没有就取最高档。
        let preferred: [Int] = [40, 30, 20, 10, 60]
        var chosen: [String: Any]?
        for wanted in preferred {
            if let item = files.first(where: { (($0["filetype"] as? NSNumber)?.intValue ?? -1) == wanted }) {
                chosen = item
                break
            }
        }
        chosen = chosen ?? files.max { a, b in
            ((a["filetype"] as? NSNumber)?.intValue ?? 0) < ((b["filetype"] as? NSNumber)?.intValue ?? 0)
        }
        guard let chosen, let urls = chosen["freeflow_url"] as? [Any] else { return nil }
        for value in urls {
            guard let raw = value as? String, !raw.isEmpty, let url = upgradedURL(raw) else { continue }
            return url
        }
        return nil
    }

    private static func upgradedURL(_ raw: String) -> URL? {
        let value = raw.hasPrefix("//") ? "https:" + raw : raw
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if components?.scheme?.lowercased() == "http" { components?.scheme = "https" }
        return components?.url
    }

    private static func post(_ body: [String: Any], session: URLSession) async throws -> [String: Any] {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return json
    }
}

// MARK: - 酷狗音乐

enum KugouDynamicCover {
    private static let salt = "OIlwieks28dk2k092lksi2UIkp"

    static func albumAudioID(for track: Track) -> String? {
        guard track.provider == .kugou else { return nil }
        if let value = track.platformSong?.kugou?.albumAudioID, !value.isEmpty { return value }
        if let value = track.platformSong?.kugou?.mixSongID, !value.isEmpty { return value }
        guard let data = track.platformSong?.reference.pluginData else { return nil }
        for key in ["kugouAlbumAudioId", "kugouAlbumAudioID", "kugouMixSongID", "kugouMixSongId"] {
            if let value = data[key]?.string, !value.isEmpty { return value }
            if let number = data[key]?.int, number > 0 { return String(number) }
        }
        return nil
    }

    static func albumID(for track: Track) -> String? {
        if let value = track.platformSong?.kugou?.albumID, !value.isEmpty { return value }
        if let data = track.platformSong?.reference.pluginData {
            for key in ["kugouAlbumId", "kugouAlbumID"] {
                if let value = data[key]?.string, !value.isEmpty { return value }
                if let number = data[key]?.int, number > 0 { return String(number) }
            }
            if let album = data["_album"]?.object {
                if let value = album["id"]?.string, !value.isEmpty { return value }
            }
        }
        return nil
    }

    static func videoURL(for track: Track, session: URLSession) async throws -> URL? {
        guard let audioID = albumAudioID(for: track) else { return nil }
        return try await videoURL(albumAudioID: audioID, albumID: albumID(for: track), session: session)
    }

    static func searchAlbumAudioID(keyword: String, track: Track, session: URLSession) async throws -> String? {
        guard var components = URLComponents(string: "https://songsearch.kugou.com/song_search_v2") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: "5"),
            URLQueryItem(name: "platform", value: "WebFilter"),
            URLQueryItem(name: "userid", value: "-1"),
            URLQueryItem(name: "clientver", value: "2000"),
            URLQueryItem(name: "iscorrection", value: "1"),
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let data = json["data"] as? [String: Any],
              let lists = data["lists"] as? [[String: Any]] else { return nil }
        var bestID: String?
        var bestScore = 0
        for item in lists {
            let idValue: String
            if let number = item["MixSongID"] as? NSNumber {
                idValue = String(number.int64Value)
            } else if let text = item["MixSongID"] as? String, !text.isEmpty {
                idValue = text
            } else if let number = item["EMixSongID"] as? NSNumber {
                idValue = String(number.int64Value)
            } else {
                continue
            }
            let name = item["SongName"] as? String ?? item["OriSongName"] as? String ?? ""
            let singer = item["SingerName"] as? String ?? ""
            let score = PlatformDynamicCover.candidateScore(track: track, candidateName: name, candidateArtist: singer)
            if score > bestScore {
                bestScore = score
                bestID = idValue
            }
        }
        return bestID
    }

    static func videoURL(albumAudioID audioID: String, albumID: String?, session: URLSession) async throws -> URL? {
        guard let audioNumber = Int64(audioID), audioNumber > 0 else { return nil }
        let albumNumber = albumID.flatMap { Int64($0) } ?? 0
        let dataJSON = albumNumber > 0
            ? "[{\"album_audio_id\":\(audioNumber),\"album_id\":\(albumNumber)}]"
            : "[{\"album_audio_id\":\(audioNumber)}]"
        let query = "audioPlay"
        let paramsString = "appid=1005clientver=20489data=\(dataJSON)isCdn=1query=\(query)"
        let signature = Self.md5Hex(salt + paramsString + salt)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
        let encodedData = dataJSON.addingPercentEncoding(withAllowedCharacters: allowed) ?? dataJSON
        let urlString = "https://kmrcdn.service.kugou.com/v2/album/audio?appid=1005&clientver=20489&data=\(encodedData)&isCdn=1&query=\(query)&signature=\(signature)"
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("-", forHTTPHeaderField: "dfid")
        request.setValue("undefined", forHTTPHeaderField: "mid")
        request.setValue(String(Int(Date().timeIntervalSince1970)), forHTTPHeaderField: "clienttime")
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        let status = (json["status"] as? NSNumber)?.intValue ?? -1
        guard status == 1 else { throw URLError(.badServerResponse) }
        guard let data = json["data"] as? [[String: Any]],
              let first = data.first,
              let dycover = first["dycover"] as? [String: Any] else { return nil }
        var raw: String?
        if let primary = dycover["h264_url"] as? String, !primary.isEmpty {
            raw = primary
        } else if let backups = dycover["h264_backup_url"] as? [Any] {
            raw = backups.compactMap { $0 as? String }.first(where: { !$0.isEmpty })
        }
        guard let raw, let value = upgradedURL(raw) else { return nil }
        return value
    }

    private static func upgradedURL(_ raw: String) -> URL? {
        let value = raw.hasPrefix("//") ? "https:" + raw : raw
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if components?.scheme?.lowercased() == "http" { components?.scheme = "https" }
        return components?.url
    }

    private static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// 把任意比例的动态封面视频裁成 3:4 满屏画布，并统一重新导出为干净的 H.264 mp4。
enum MotionCoverVideoNormalizer {
    #if os(iOS)
    static func ensureThreeByFour(source: URL, destination: URL) async -> URL? {
        let asset = AVURLAsset(url: source)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            RunLog.warning(.playback, "动态封面规整失败：读取视频轨出错（\(source.lastPathComponent) \(fileSize) 字节）：\(RunLog.describe(error))")
            return nil
        }
        guard let track = videoTracks.first else {
            RunLog.warning(.playback, "动态封面规整失败：没有视频轨（\(source.lastPathComponent) \(fileSize) 字节）")
            return nil
        }
        guard let duration = try? await asset.load(.duration), duration.isValid, duration.seconds > 0.05 else {
            RunLog.warning(.playback, "动态封面规整失败：时长无效")
            return nil
        }
        guard let naturalSize = try? await track.load(.naturalSize),
              let preferredTransform = try? await track.load(.preferredTransform) else {
            RunLog.warning(.playback, "动态封面规整失败：读不到尺寸/变换")
            return nil
        }
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let sourceWidth = abs(transformed.width)
        let sourceHeight = abs(transformed.height)
        guard sourceWidth > 10, sourceHeight > 10 else { return nil }
        let ratio = sourceWidth / sourceHeight

        // 二改 beta41：已经是 3:4（误差 0.02 内）的视频直接原样复制，不做二次转码。
        if abs(ratio - 0.75) < 0.02 {
            let directory = destination.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: source, to: destination)
                RunLog.info(.playback, "动态封面源视频已是 3:4（\(Int(sourceWidth))x\(Int(sourceHeight))），直接使用")
                return destination
            } catch {
                return nil
            }
        }

        let targetWidth: CGFloat
        let targetHeight: CGFloat
        if ratio > 0.75 {
            targetHeight = sourceHeight
            targetWidth = floor(sourceHeight * 0.75 / 2.0) * 2.0
        } else {
            targetWidth = sourceWidth
            targetHeight = floor(sourceWidth / 0.75 / 2.0) * 2.0
        }
        guard targetWidth > 10, targetHeight > 10 else { return nil }

        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        do {
            // 二改 beta42：与参考 coda-dynamic-cover 保持一致，只保留视频轨；
            // 锁屏动态封面不需要音频，带上音频反而可能让部分 HLS/fMP4 导出失败。
            try compTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        } catch {
            RunLog.warning(.playback, "动态封面规整失败：插入视频轨失败 \(RunLog.describe(error))")
            return nil
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: targetWidth, height: targetHeight)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compTrack)
        let offsetX = -transformed.origin.x - (sourceWidth - targetWidth) * 0.5
        let offsetY = -transformed.origin.y - (sourceHeight - targetHeight) * 0.5
        let transform = preferredTransform.concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
        layer.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layer]
        videoComposition.instructions = [instruction]

        let directory = destination.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(UUID().uuidString + "-3x4.mp4")
        try? FileManager.default.removeItem(at: temporary)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            RunLog.warning(.playback, "动态封面规整失败：创建导出器失败")
            return nil
        }
        exporter.videoComposition = videoComposition
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed, FileManager.default.fileExists(atPath: temporary.path) else {
            RunLog.warning(.playback, "动态封面 3:4 裁切导出失败（status=\(exporter.status.rawValue) error=\(RunLog.describe(exporter.error ?? URLError(.unknown)))）")
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            RunLog.info(.playback, "动态封面已裁切为 3:4（\(Int(targetWidth))x\(Int(targetHeight))）")
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }
    #endif
}