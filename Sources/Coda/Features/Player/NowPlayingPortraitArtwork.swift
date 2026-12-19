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

/// 二改 beta24：全屏封面严格复刻锁屏封面排版——
/// 背景为同一封面的整屏虚化氛围层；前景为与锁屏 `ThreeFourArtwork` 相同的
/// 3:4 aspect-fill 构图（保留完整高度、裁掉左右两侧），满屏宽显示、顶部贴近安全区，
/// 因此不再出现“整屏全糊”或“方形封面与锁屏不一样”的问题。
struct NowPlayingFullBleedArtwork: View {
    let image: PlatformImage?
    var topInset: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let artworkHeight = size.width * 4 / 3
            ZStack(alignment: .topLeading) {
                Color.black
                if let image {
                    // 锁屏壁纸的氛围虚化底
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(1.12)
                        .blur(radius: 24)
                    Color.black.opacity(0.16)
                    // 锁屏前景：3:4 裁切后的清晰封面
                    Image(platformImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: artworkHeight)
                        .clipped()
                        .position(x: size.width / 2, y: topInset + artworkHeight / 2)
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
