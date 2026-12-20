// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import SwiftUI

#if os(iOS)
/// Portrait artwork backed by the already-loaded cover image.
struct NowPlayingPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool

    @State private var bounceScale: CGFloat = 1

    var body: some View {
        // The rectangle sets the (square) bounds; the cover fills it from an
        // overlay so non-square artwork is center-cropped instead of growing
        // the view past the frame the parent assigned.
        Rectangle().fill(.white.opacity(0.06))
            .overlay {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .scaleEffect(bounceScale)
        .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowOffset)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isPlaying)
        .task(id: shouldBounce) { await animateBounce() }
        .onChange(of: reduceMotion) { reduced in
            if reduced { resetBounce() }
        }
    }

    private var shouldBounce: Bool { isArtworkPage && isPlaying && !reduceMotion }
    private var shadowOpacity: Double { isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0 }
    private var shadowRadius: CGFloat { isArtworkPage ? (isPlaying ? 26 : 14) : 0 }
    private var shadowOffset: CGFloat { isArtworkPage ? (isPlaying ? 15 : 8) : 0 }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
    }

    private func animateBounce() async {
        resetBounce()
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.17)) { bounceScale = 1.055 }
        do { try await Task.sleep(for: .milliseconds(170)) }
        catch { return }
        guard !Task.isCancelled else { return }
        if #available(iOS 17, *) {
            withAnimation(.spring(duration: 0.42, bounce: 0.24)) { bounceScale = 1 }
        } else {
            // iOS 16 has no duration/bounce spring API.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { bounceScale = 1 }
        }
    }
}

/// 二改 beta27：全屏清晰封面的上下边缘羽化遮罩。
/// 中间保持完全清晰，顶部/底部逐步透明，露出下面同图的虚化背景，
/// 形成锁屏封面从清晰画面到模糊环境背景的无缝过渡。
struct FullBleedArtworkFeatherMask: View {
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.00),
                .init(color: .white.opacity(0.05), location: 0.035),
                .init(color: .white.opacity(0.24), location: 0.075),
                .init(color: .white.opacity(0.62), location: 0.12),
                .init(color: .white.opacity(0.88), location: 0.165),
                .init(color: .white, location: 0.21),
                .init(color: .white, location: 0.71),
                .init(color: .white.opacity(0.88), location: 0.78),
                .init(color: .white.opacity(0.62), location: 0.84),
                .init(color: .white.opacity(0.24), location: 0.91),
                .init(color: .white.opacity(0.05), location: 0.965),
                .init(color: .clear, location: 1.00),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// 二改 beta25：全屏静态封面保持原始 1:1 方形，不再按 3:4 裁切；
/// 没有封面的区域使用同一封面整屏高斯虚化铺底，与锁屏封面层次一致。
struct NowPlayingFullBleedArtwork: View {
    let image: PlatformImage?
    var topInset: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let artworkSide = size.width
            ZStack(alignment: .topLeading) {
                Color.black
                if let image {
                    // 整屏虚化氛围底：没有封面的区域全部用同一张封面虚化填满
                    Image(platformImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(1.18)
                        .blur(radius: 32)
                    Color.black.opacity(0.16)
                    // 锁屏同款清晰封面：完整 1:1 方形，满宽展示不裁左右；
                    // 二改 beta27：顶部和底部做柔和羽化过渡，让清晰封面自然融入虚化背景，
                    // 消除方形封面边缘的硬切横线（锁屏同款过渡）。
                    Image(platformImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: artworkSide, height: artworkSide)
                        .clipped()
                        .mask(FullBleedArtworkFeatherMask())
                        .position(x: size.width / 2, y: topInset + 16 + artworkSide / 2)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 64, weight: .light))
                        .foregroundStyle(.white.opacity(0.28))
                        .position(x: size.width / 2, y: size.height / 2)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// 二改 beta19：播放页封面卡片——完整封面以带圆角的方形卡片浮在顶部，
/// 其余屏幕用同一张封面的虚化版本铺满，对应参考图的卡片层次。
struct NowPlayingArtworkCardBackdrop: View {
    let image: PlatformImage?
    let cardRect: CGRect
    let cornerRadius: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(1.12)
                        .blur(radius: 32)
                    Color.black.opacity(0.16)
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: cardRect.width, height: cardRect.height)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
                        }
                        .shadow(color: .black.opacity(0.34), radius: 26, x: 0, y: 16)
                        .position(x: cardRect.midX, y: cardRect.midY)
                } else {
                    LinearGradient(colors: [Color.white.opacity(0.10), Color.black.opacity(0.72)],
                                   startPoint: .top, endPoint: .bottom)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: 64, weight: .light))
                                .foregroundStyle(.white.opacity(0.28))
                        }
                        .frame(width: cardRect.width, height: cardRect.height)
                        .shadow(color: .black.opacity(0.34), radius: 26, x: 0, y: 16)
                        .position(x: cardRect.midX, y: cardRect.midY)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

struct PortraitArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

struct PortraitLyricsEntranceID: Equatable {
    let expanded: Bool
    let trackID: Int?
    let prepared: Bool
}
#endif
