#if os(iOS)
import AVFoundation
import SwiftUI

/// A motion cover on disk and the colour the page continues in below it.
struct MotionCover: Equatable {
    let url: URL
    let base: Color
    /// 二改 beta31：首帧静态图，用作动态封面的虚化背景，避免双视频播放器互相抢占。
    let preview: UIImage?

    static func == (lhs: MotionCover, rhs: MotionCover) -> Bool {
        lhs.url == rhs.url
    }

    /// The video's bottom edge, darkened until white text reads on it.
    static func load(_ url: URL) async -> MotionCover? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = CGSize(width: 240, height: 320)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        let preview = UIImage(cgImage: frame)
        let strip = CGRect(x: 0, y: frame.height * 9 / 10, width: frame.width, height: max(1, frame.height / 10))
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let edge = frame.cropping(to: strip),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(edge, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return MotionCover(url: url, base: readable(pixel.prefix(3).map { Double($0) / 255 }), preview: preview)
    }

    /// Scales the colour down to a relative luminance of 0.16, where white
    /// text keeps a contrast of 5:1. Darker colours stay as they are.
    static func readable(_ rgb: [Double]) -> Color {
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1 / 2.2) : 1
        return Color(red: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale)
    }
}

/// The motion cover of the song that is playing: nil until it is matched and
/// saved, so the page starts with the still cover.
@MainActor
final class MotionCoverModel: ObservableObject {
    @Published private(set) var cover: MotionCover?
    @Published private var isReady = false
    private var album: AlbumRef?
    private let store: MotionCoverStore

    init() { store = .shared }

    /// Runs inside the view's task; a track change cancels the wait, not the
    /// lookup itself.
    func load(_ track: Track?) async {
        guard let track else { album = nil; return show(nil) }
        let saved = store.cached(for: track)
        album = track.album
        // The next song of the album keeps the video running.
        if let saved, saved == cover?.url { return objectWillChange.send() }
        show(nil)
        if saved == nil {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        }
        guard let url = await store.video(for: track), !Task.isCancelled else { return }
        let loaded = await MotionCover.load(url)
        guard !Task.isCancelled else { return }
        show(loaded)
    }

    /// Whether the video can stand in for this song's cover right now; false
    /// for the moment between a track change and the lookup it starts.
    func isReady(for track: Track?) -> Bool {
        isReady && cover != nil && album != nil && album == track?.album
    }

    func markReady(_ cover: MotionCover) {
        if self.cover == cover { isReady = true }
    }

    private func show(_ cover: MotionCover?) {
        guard self.cover != cover else { return }
        isReady = false
        self.cover = cover
    }
}

/// 二改 beta25：动态全屏封面与静态一致——整屏虚化视频作氛围背景，
/// 前景是完整的 1:1 方形清晰视频，空余区域全部由虚化背景填充。
/// 二改 beta27：前景上下边缘使用与静态封面相同的羽化过渡。
/// 二改 beta30：前景占满 5:6 画幅区域。
/// 二改 beta31：只保留一个动态视频播放器，背景改用首帧静态虚化，修复动态封面不动。
struct NowPlayingMotionCover: View {
    let cover: MotionCover
    let playing: Bool
    var topInset: CGFloat = 0
    let onReady: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let artworkSide = size.width
            let artworkHeight = artworkSide * 1.2
            ZStack(alignment: .topLeading) {
                cover.base
                if let preview = cover.preview {
                    Image(uiImage: preview)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(1.18)
                        .blur(radius: 32)
                }
                Color.black.opacity(0.16)
                LoopingVideo(url: cover.url, playing: playing, feathered: true, onReady: onReady)
                    .frame(width: artworkSide, height: artworkHeight)
                    .clipped()
                    .position(x: size.width / 2, y: topInset + 8 + artworkHeight / 2)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let feathered: Bool
    let onReady: () -> Void

    func makeUIView(context: Context) -> LoopingVideoView {
        LoopingVideoView(url: url, feathered: feathered)
    }

    func updateUIView(_ view: LoopingVideoView, context: Context) {
        view.onReady = onReady
        view.playing = playing
    }

    static func dismantleUIView(_ view: LoopingVideoView, coordinator: ()) { view.stop() }
}

/// A silent looping video that keeps out of the app's own playback: no sound,
/// no AirPlay video, and no hold on the screen's auto-lock.
final class LoopingVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var onReady: () -> Void = {}
    var playing = false { didSet { if playing != oldValue { apply() } } }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var readiness: NSKeyValueObservation?
    private var activation: NSObjectProtocol?
    private let feathered: Bool
    private var featherMask: CAGradientLayer?

    init(url: URL, feathered: Bool = false) {
        self.feathered = feathered
        super.init(frame: .zero)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let layer = layer as! AVPlayerLayer
        layer.videoGravity = .resizeAspectFill
        layer.player = player
        readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self?.onReady()
                self?.apply()
            }
        }
        // The system pauses video players in the background and leaves them so.
        activation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit { if let activation { NotificationCenter.default.removeObserver(activation) } }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard feathered else { return }
        if featherMask == nil {
            let gradient = CAGradientLayer()
            gradient.startPoint = CGPoint(x: 0.5, y: 0)
            gradient.endPoint = CGPoint(x: 0.5, y: 1)
            gradient.colors = [
                UIColor.clear.cgColor,
                UIColor.white.withAlphaComponent(0.20).cgColor,
                UIColor.white.withAlphaComponent(0.70).cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.white.withAlphaComponent(0.70).cgColor,
                UIColor.white.withAlphaComponent(0.20).cgColor,
                UIColor.clear.cgColor,
            ]
            gradient.locations = [0.00, 0.025, 0.055, 0.09, 0.90, 0.945, 0.975, 1.00]
            layer.mask = gradient
            featherMask = gradient
        }
        featherMask?.frame = bounds
    }

    private func apply() { playing ? player.play() : player.pause() }

    func stop() {
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        (layer as? AVPlayerLayer)?.player = nil
    }
}
#endif
