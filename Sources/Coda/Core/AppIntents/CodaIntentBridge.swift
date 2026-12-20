import Foundation

/// 快捷指令里能看懂的错误。
public enum CodaIntentError: LocalizedError {
    case notLoggedIn
    case noLikedList
    case emptyList
    case nothingToPlay

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn: return String(localized: "先登录 Lyra，才能播放我喜欢的音乐")
        case .noLikedList: return String(localized: "没找到「我喜欢的音乐」")
        case .emptyList: return String(localized: "这个列表里还没有歌")
        case .nothingToPlay: return String(localized: "现在没有可播放的歌，先打开 Lyra 选一首")
        }
    }
}

/// App Intents 与播放器之间唯一的桥。
///
/// 播放器、账号、音乐库都是 CodaCore 的内部类型，快捷指令写在本体 App 的 target 里，
/// 只有从这里转一手才够得着；六条快捷指令的动作全部走这里，不再用 MediaRemote 猜状态。
@MainActor
public enum CodaIntentBridge {
    /// 继续播放：暂停中就从原位置恢复，已经在播就什么都不做。
    public static func play() async throws {
        guard PlayerService.shared.currentTrack != nil else {
            throw CodaIntentError.nothingToPlay
        }
        if !PlayerService.shared.isPlaying {
            PlayerService.shared.togglePlayPause()
        }
    }

    public static func pause() async {
        PlayerService.shared.pause()
    }

    public static func togglePlayPause() async {
        PlayerService.shared.togglePlayPause()
    }

    /// 播放我喜欢的音乐：整张「我喜欢」列表入队。
    public static func playLikedSongs() async throws {
        guard AccountStore.shared.isLoggedIn else { throw CodaIntentError.notLoggedIn }
        guard let liked = AccountStore.shared.likedSongsPlaylist else {
            throw CodaIntentError.noLikedList
        }
        PlayerService.shared.play(context: .playlist(id: liked.id, name: liked.name))
    }

    /// 播放每日推荐。
    public static func playDailySongs() async throws {
        let tracks = try await MusicLibrary.dailyRecommendSongs(afresh: false)
        guard !tracks.isEmpty else { throw CodaIntentError.emptyList }
        PlayerService.shared.play(tracks: tracks, source: .daily, context: .daily)
    }

    /// 播放猜你喜欢：私人漫游（FM），由播放器自己抽歌，不需要先取列表。
    public static func playRadio() async {
        PlayerService.shared.startFM()
    }
}
