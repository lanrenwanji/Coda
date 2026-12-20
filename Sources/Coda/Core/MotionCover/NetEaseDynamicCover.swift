import CommonCrypto
import CryptoKit
import Foundation
import AVFoundation

/// 二改 beta36：抓取网易云音乐歌曲的动态封面视频。
/// NetEase 的动态封面接口走 eapi，需要登录后的 MUSIC_U。
enum NetEaseDynamicCover {
    private static let host = "https://interface.music.163.com/eapi"
    private static let eapiKey = "e82ckenh8dichen8"
    private static let userAgent = "NeteaseMusic/9.0.0 (iPhone; iOS 18.0; Scale/3.00)"

    static func videoURL(for track: Track, musicU: String, session: URLSession) async -> URL? {
        let token = musicU.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        do {
            var songID: String?
            if track.provider == .netease, track.id > 0 {
                songID = String(track.id)
            } else {
                songID = try await searchSongID(for: track, musicU: token, session: session)
            }
            guard let songID else { return nil }
            let json = try await request(
                path: "/songplay/dynamic-cover",
                payload: ["songId": songID],
                musicU: token,
                session: session
            )
            guard let data = json["data"] as? [String: Any] else { return nil }
            for key in ["videoPlayUrl", "videoUrl", "url", "coverUrl"] {
                guard let raw = data[key] as? String, !raw.isEmpty else { continue }
                if key == "coverUrl", !raw.lowercased().contains(".mp4") { continue }
                let value = raw.hasPrefix("//") ? "https:" + raw : raw
                if let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    return url
                }
            }
            return nil
        } catch {
            RunLog.info(.playback, "网易云动态封面查询失败：\(RunLog.describe(error))")
            return nil
        }
    }

    private static func searchSongID(for track: Track, musicU: String, session: URLSession) async throws -> String? {
        let artist = track.artists.first?.name ?? track.artistNames
        let keyword = "\(track.name) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return nil }
        let json = try await request(
            path: "/cloudsearch/pc",
            payload: ["s": keyword, "type": 1, "limit": 5, "offset": 0],
            musicU: musicU,
            session: session
        )
        let songs = (json["result"] as? [String: Any])?["songs"] as? [[String: Any]]
        guard let first = songs?.first, let value = first["id"] else { return nil }
        if let number = value as? NSNumber { return String(number.int64Value) }
        if let text = value as? String { return text }
        return nil
    }

    private static func request(path: String, payload: [String: Any], musicU: String, session: URLSession) async throws -> [String: Any] {
        guard let url = URL(string: host + path) else { throw URLError(.badURL) }
        let params = try eapiParams(path: "/api" + path, payload: payload)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("MUSIC_U=\(musicU); os=iOS;", forHTTPHeaderField: "Cookie")
        request.httpBody = Data("params=\(params)".utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return json
    }

    private static func eapiParams(path: String, payload: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let json = String(decoding: data, as: UTF8.self)
        let signInput = "nobody\(path)use\(json)md5forencrypt"
        let sign = Insecure.MD5.hash(data: Data(signInput.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let full = "\(path)-36cd479b6b5-\(json)-36cd479b6b5-\(sign)"
        return aesECBHex(full, key: eapiKey)
    }

    private static func aesECBHex(_ text: String, key: String) -> String {
        let input = Data(text.utf8)
        let keyData = Data(key.utf8)
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outBytes in
            input.withUnsafeBytes { inBytes in
                keyData.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, kCCKeySizeAES128, nil,
                            inBytes.baseAddress, input.count,
                            outBytes.baseAddress, outputCapacity, &outputLength)
                }
            }
        }
        guard status == kCCSuccess else { return "" }
        output.removeSubrange(outputLength..<output.count)
        return output.map { String(format: "%02X", $0) }.joined()
    }
}

/// 把任意比例的动态封面视频裁成 3:4 满屏画布；已经是 3:4 的视频直接返回原文件。
enum MotionCoverVideoNormalizer {
    #if os(iOS)
    static func ensureThreeByFour(source: URL, destination: URL) async -> URL? {
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration), duration.isValid, duration.seconds > 0.05,
              let naturalSize = try? await track.load(.naturalSize),
              let preferredTransform = try? await track.load(.preferredTransform) else { return nil }
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let sourceWidth = abs(transformed.width)
        let sourceHeight = abs(transformed.height)
        guard sourceWidth > 10, sourceHeight > 10 else { return nil }
        let ratio = sourceWidth / sourceHeight

        if abs(ratio - 0.75) < 0.02 {
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: source, to: destination)
                return destination
            } catch {
                return FileManager.default.fileExists(atPath: source.path) ? source : nil
            }
        }

        let targetWidth: CGFloat
        let targetHeight: CGFloat
        if ratio > 0.75 {
            targetWidth = floor(sourceHeight * 0.75 / 2.0) * 2.0
            targetHeight = floor(sourceHeight / 2.0) * 2.0
        } else {
            targetWidth = floor(sourceWidth / 2.0) * 2.0
            targetHeight = floor(sourceWidth / 0.75 / 2.0) * 2.0
        }
        guard targetWidth > 10, targetHeight > 10 else { return nil }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(withMediaType: .video,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        do {
            try compositionTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        } catch {
            return nil
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: targetWidth, height: targetHeight)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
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
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else { return nil }
        exporter.videoComposition = videoComposition
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed, FileManager.default.fileExists(atPath: temporary.path) else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }
    #endif
}