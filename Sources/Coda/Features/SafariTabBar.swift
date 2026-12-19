#if os(iOS)
import SwiftUI
import UIKit

/// 二改：CodaTweak 同款「Safari 风格」底栏。
/// 三个独立玻璃元素：左/右圆形按钮展示另外两个页面 + 中间播放胶囊。
/// 当前首页：左探索 / 右音乐库；当前探索：左首页 / 右音乐库；当前音乐库：左首页 / 右探索。
/// 中间胶囊：轻点打开播放页；左右滑切上一首/下一首；上滑进入探索页。
struct SafariTabBar: View {
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @EnvironmentObject private var player: PlayerService

    @State private var dragTranslation: CGSize = .zero
    @State private var didTriggerHaptic = false
    @State private var lyricIndex: Int?

    private let circleSize: CGFloat = 49
    private let barHeight: CGFloat = 49

    /// 左侧圆按钮始终指向另外两个页面中的第一个。
    private var leadingTab: IOSTab {
        switch selection {
        case .home: return .search
        case .search: return .home
        case .library: return .home
        }
    }

    /// 右侧圆按钮始终指向另外两个页面中的第二个。
    private var trailingTab: IOSTab {
        switch selection {
        case .home: return .library
        case .search: return .library
        case .library: return .search
        }
    }

    var body: some View {
        HStack(spacing: 13) {
            circleButton(tab: leadingTab)
            playerCapsule
            circleButton(tab: trailingTab)
        }
        .frame(height: barHeight)
        .onReceive(player.lyricsCursor.$activeIndex) { lyricIndex = $0 }
    }

    // MARK: - 左右圆形按钮

    private func circleButton(tab: IOSTab) -> some View {
        Button {
            if selection == tab {
                onReselect(tab)
            } else {
                selection = tab
            }
        } label: {
            tabIcon(tab)
                .foregroundStyle(Color.primary.opacity(0.82))
                .frame(width: circleSize, height: circleSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: circleSize, height: circleSize)
        .compatGlass(interactive: true, in: Circle())
        .accessibilityLabel(tabTitle(tab))
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }

    @ViewBuilder
    private func tabIcon(_ tab: IOSTab) -> some View {
        switch tab {
        case .home:
            Image(systemName: "house.fill")
                .font(.system(size: 20, weight: .semibold))
        case .search:
            Image(systemName: "safari.fill")
                .font(.system(size: 21, weight: .semibold))
        case .library:
            LibraryStackIcon()
                .frame(width: 22, height: 22)
        }
    }

    private func tabTitle(_ tab: IOSTab) -> String {
        switch tab {
        case .home: return "推荐"
        case .search: return "探索"
        case .library: return "音乐库"
        }
    }

    // MARK: - 中间播放胶囊

    private var title: String {
        player.currentTrack?.name ?? String(localized: "未在播放")
    }

    /// 二改：参考 CodaTweak 插件，底栏胶囊主行显示当前歌词，副行显示「歌名 · 歌手」。
    private var currentLyric: String? {
        guard let lyrics = player.lyrics else { return nil }
        let lines = lyrics.synchronizedLines
        guard let rawIndex = lyricIndex ?? player.lyricsCursor.activeIndex,
              lines.indices.contains(rawIndex) else { return nil }
        var cursor = rawIndex
        while cursor >= 0 {
            let text = lines[cursor].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
            cursor -= 1
        }
        return nil
    }

    private var barTitle: String {
        currentLyric ?? title
    }

    private var barSubtitle: String {
        guard let track = player.currentTrack else { return "Lyra" }
        if currentLyric != nil {
            let parts = [track.name, track.artistNames].filter { !$0.isEmpty }
            return parts.isEmpty ? "Lyra" : parts.joined(separator: " · ")
        }
        let parts = [track.artistNames, track.album.name].filter { !$0.isEmpty }
        return parts.isEmpty ? "Lyra" : parts.joined(separator: " · ")
    }

    private var capsuleLift: CGFloat {
        guard dragTranslation.height < 0, abs(dragTranslation.height) > abs(dragTranslation.width) else { return 0 }
        return max(-20, dragTranslation.height * 0.35)
    }

    private var playerCapsule: some View {
        HStack(spacing: 8) {
            Button(action: openNowPlaying) {
                HStack(spacing: 8) {
                    // 二改：移植自 coda-plugins/CodaArtRound——底栏胶囊封面为圆形，
                    // 直径 = 胶囊高度(49) - 4 = 45pt，上下左右各留 2pt。
                    CachedAsyncImage(url: player.currentTrack?.album.picUrl?.resizedImageURL(160)) {
                        Circle()
                            .fill(Color.secondary.opacity(0.18))
                    }
                    .frame(width: barHeight - 4, height: barHeight - 4)
                    .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 1) {
                        SafariMarqueeText(text: barTitle, fontSize: 13, weight: .semibold, color: .primary)
                        SafariMarqueeText(text: barSubtitle, fontSize: 10, weight: .regular, color: .secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.currentTrack == nil ? "未在播放" : "\(barTitle)，\(barSubtitle)")
            .accessibilityHint("打开正在播放")

            Button {
                guard player.hasCurrentTrack else { return }
                player.togglePlayPause()
            } label: {
                Group {
                    if player.showsPlaybackLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
                .foregroundStyle(player.hasCurrentTrack ? Color.primary : Color.secondary.opacity(0.6))
                .frame(width: 30, height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .contentShape(Capsule())
        .compatGlass(interactive: true, in: Capsule())
        .offset(y: capsuleLift)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: capsuleLift)
        .simultaneousGesture(capsuleGesture)
    }

    private var capsuleGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                dragTranslation = value.translation
                let vertical = abs(value.translation.height) > abs(value.translation.width)
                if vertical, value.translation.height < -28, !didTriggerHaptic {
                    didTriggerHaptic = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let reachedUp = didTriggerHaptic
                dragTranslation = .zero
                didTriggerHaptic = false

                if abs(dy) > abs(dx), dy < -28, reachedUp {
                    if selection != .search {
                        selection = .search
                    } else {
                        onReselect(.search)
                    }
                    return
                }
                if abs(dx) > abs(dy), abs(dx) >= 40 {
                    guard player.hasCurrentTrack else { return }
                    if dx < 0 { player.next() } else { player.previous() }
                }
            }
    }

    private func openNowPlaying() {
        guard player.hasCurrentTrack else { return }
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
    }
}

/// 播放胶囊里的单行跑马灯（约 30pt/s，两端各停 1 秒）。
private struct SafariMarqueeText: View {
    let text: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let contentWidth = measuredWidth
            let overflow = max(0, contentWidth - geo.size.width)
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: overflow <= 1)) { context in
                let elapsed = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycleDuration(overflow: overflow))
                Text(text)
                    .font(.system(size: fontSize, weight: weight))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: offset(elapsed: elapsed, overflow: overflow))
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipped()
        }
        .frame(height: fontSize + 4)
    }

    private var measuredWidth: CGFloat {
        let font = UIFont.systemFont(ofSize: fontSize, weight: weight == .semibold ? .semibold : .regular)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private func cycleDuration(overflow: CGFloat) -> Double {
        guard overflow > 1 else { return 1 }
        return 2 + Double(overflow) / 30
    }

    private func offset(elapsed: Double, overflow: CGFloat) -> CGFloat {
        guard overflow > 1 else { return 0 }
        let travel = Double(overflow) / 30
        if elapsed < 1 { return 0 }
        if elapsed < 1 + travel { return -CGFloat((elapsed - 1) * 30) }
        return -overflow
    }
}
#endif