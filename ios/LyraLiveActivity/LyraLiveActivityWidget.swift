import AppIntents
import ActivityKit
import Foundation
import SwiftUI
import UIKit
import WidgetKit

@main
struct LyraLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        LyraLiveActivityWidget()
    }
}

struct LyraLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyraActivityAttributes.self) { context in
            LyraLockScreenCard(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.3))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LyraArtwork(base64: context.state.artworkBase64, size: 52, radius: 26)
                        .padding(.leading, 2)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Button(intent: LyraLiveFavoriteIntent()) {
                        Image(systemName: context.state.isLoved ? "heart.fill" : "heart")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(context.state.isLoved ? Color.pink : Color.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(context.state.subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        if context.state.showLyrics, !context.state.lyricTexts.isEmpty {
                            LyraExpandedLyric(state: context.state)
                        }
                        LyraProgress(state: context.state)
                        LyraControls(state: context.state, compact: true)
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                // 二改：灵动岛紧凑区留出胶囊内边距，28pt 圆形可完整显示不被裁切。
                LyraArtwork(base64: context.state.artworkBase64, size: 28, radius: 14)
            } compactTrailing: {
                LyraEqualizer(
                    levels: context.state.waveLevels,
                    phase: context.state.wavePhase,
                    isPlaying: context.state.isPlaying
                )
                .frame(width: 28, height: 20)
            } minimal: {
                LyraArtwork(base64: context.state.artworkBase64, size: 28, radius: 14)
            }
            .widgetURL(URL(string: "lyra://open"))
            .keylineTint(Color.pink)
        }
        // 二改：移植自 coda-plugins 扩展——支持 CarPlay 仪表盘小尺寸活动卡片（iOS 18+）。
        .supplementalActivityFamilies([.small])
    }
}

// MARK: - 锁屏卡片（紧凑歌词条；全屏封面由系统 Now Playing 全屏封面呈现）

struct LyraLockScreenCard: View {
    let state: LyraActivityAttributes.ContentState
    @Environment(\.activityFamily) private var activityFamily

    private var visibleLyrics: [String] {
        guard state.showLyrics,
              state.lyricActive >= 0,
              state.lyricActive < state.lyricTexts.count else { return [] }
        return state.lyricTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private var activeLyric: String? {
        let lines = visibleLyrics
        guard lines.indices.contains(state.lyricActive), !lines[state.lyricActive].isEmpty else { return nil }
        return lines[state.lyricActive]
    }

    private var previousLyric: String? {
        let lines = visibleLyrics
        guard state.lyricActive - 1 >= 0, lines.indices.contains(state.lyricActive - 1) else { return nil }
        return lines[state.lyricActive - 1].isEmpty ? nil : lines[state.lyricActive - 1]
    }

    private var nextLyric: String? {
        let lines = visibleLyrics
        guard lines.indices.contains(state.lyricActive + 1) else { return nil }
        return lines[state.lyricActive + 1].isEmpty ? nil : lines[state.lyricActive + 1]
    }

    var body: some View {
        if activityFamily == .small {
            LyraCarPlayCard(state: state)
        } else {
            lockScreenBody
        }
    }

    @ViewBuilder
    private var lockScreenBody: some View {
        VStack(spacing: 5) {
            // 顶部：小方形封面 + 歌名 · 歌手 + 声纹
            HStack(spacing: 9) {
                LyraLockArtwork(base64: state.artworkBase64, size: 24)
                Text(state.subtitle.isEmpty ? state.title : "\(state.title) · \(state.subtitle)")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Spacer(minLength: 4)
                LyraEqualizer(
                    levels: state.waveLevels,
                    phase: state.wavePhase,
                    isPlaying: state.isPlaying
                )
                .frame(width: 22, height: 16)
            }
            .frame(height: 24)

            // 固定三行歌词（上一句 / 当前句 / 下一句）；缺行用空格占位，避免卡片高度塌缩。
            if let lyric = activeLyric {
                VStack(spacing: 1) {
                    Text(previousLyric ?? " ")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.50))
                        .lineLimit(1)
                        .minimumScaleFactor(0.70)
                        .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20, alignment: .center)
                    Text(lyric)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.62)
                        .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26, alignment: .center)
                    Text(nextLyric ?? " ")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.50))
                        .lineLimit(1)
                        .minimumScaleFactor(0.70)
                        .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20, alignment: .center)
                }
                .multilineTextAlignment(.center)
            } else {
                Text(state.subtitle.isEmpty ? " " : state.subtitle)
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 66, maxHeight: 66, alignment: .center)
            }

            // 与灵动岛实时活动一致的全部功能：进度 + 收藏 / 上一首 / 播放暂停 / 下一首 / AirPlay
            LyraProgress(state: state)
            LyraLockControls(state: state)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
    }
}

/// 二改：CarPlay 仪表盘小尺寸活动卡片（移植自 coda-plugins 的 CodaPluginsLiveActivity 扩展）。
/// 封面 + 歌名歌手 + 声纹 + 三行歌词 + 进度条；CarPlay 会禁用按钮所以不带控制条。
struct LyraCarPlayCard: View {
    let state: LyraActivityAttributes.ContentState

    private var visibleLyrics: [String] {
        guard state.showLyrics else { return [] }
        return state.lyricTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private var previousLyric: String? {
        let lines = visibleLyrics
        guard state.lyricActive - 1 >= 0, lines.indices.contains(state.lyricActive - 1), !lines[state.lyricActive - 1].isEmpty else { return nil }
        return lines[state.lyricActive - 1]
    }

    private var activeLyric: String? {
        let lines = visibleLyrics
        guard lines.indices.contains(state.lyricActive), !lines[state.lyricActive].isEmpty else { return nil }
        return lines[state.lyricActive]
    }

    private var nextLyric: String? {
        let lines = visibleLyrics
        guard lines.indices.contains(state.lyricActive + 1), !lines[state.lyricActive + 1].isEmpty else { return nil }
        return lines[state.lyricActive + 1]
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 9) {
                LyraLockArtwork(base64: state.artworkBase64, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                LyraEqualizer(levels: state.waveLevels, phase: state.wavePhase, isPlaying: state.isPlaying)
                    .frame(width: 24, height: 18)
            }
            if let lyric = activeLyric {
                VStack(spacing: 1) {
                    Text(previousLyric ?? " ")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.50))
                        .lineLimit(1).minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity, minHeight: 17, alignment: .center)
                    Text(lyric)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.66)
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .center)
                    Text(nextLyric ?? " ")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.50))
                        .lineLimit(1).minimumScaleFactor(0.72)
                        .frame(maxWidth: .infinity, minHeight: 17, alignment: .center)
                }
                .multilineTextAlignment(.center)
            } else {
                Text(state.subtitle.isEmpty ? " " : state.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .center)
            }
            LyraProgress(state: state)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }
}

/// 锁屏卡片完整控制条：收藏、上一首、播放/暂停、下一首、AirPlay。
struct LyraLockControls: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 0) {
            Button(intent: LyraLiveFavoriteIntent()) {
                Image(systemName: state.isLoved ? "star.fill" : "star")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(state.isLoved ? Color.yellow : Color.white.opacity(0.9))
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.plain)
            Button(intent: LyraLivePreviousIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.plain)
            Button(intent: LyraLiveToggleIntent()) {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.plain)
            Button(intent: LyraLiveNextIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.plain)
            Link(destination: URL(string: "lyra://airplay")!) {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
        }
        .frame(height: 28)
    }
}

/// 锁屏卡片顶部的小方形封面。
struct LyraLockArtwork: View {
    let base64: String?
    let size: CGFloat

    var body: some View {
        Group {
            if let base64, let data = Data(base64Encoded: base64), let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.96, green: 0.46, blue: 0.64), Color(red: 0.46, green: 0.36, blue: 0.9)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

struct LyraExpandedLyric: View {
    let state: LyraActivityAttributes.ContentState

    private var lines: [String] {
        state.lyricTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    var body: some View {
        if state.lyricActive >= 0, state.lyricActive < lines.count, !lines[state.lyricActive].isEmpty {
            VStack(spacing: 0) {
                Text(state.lyricActive - 1 >= 0 && !lines[state.lyricActive - 1].isEmpty ? lines[state.lyricActive - 1] : " ")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity, minHeight: 15, maxHeight: 15, alignment: .center)
                Text(lines[state.lyricActive])
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                    .frame(maxWidth: .infinity, minHeight: 19, maxHeight: 19, alignment: .center)
                Text(state.lyricActive + 1 < lines.count && !lines[state.lyricActive + 1].isEmpty ? lines[state.lyricActive + 1] : " ")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity, minHeight: 15, maxHeight: 15, alignment: .center)
            }
            .multilineTextAlignment(.center)
        }
    }
}

// MARK: - 进度与控件

struct LyraProgress: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        let duration = max(state.duration, 0.1)
        let elapsed = min(max(state.elapsed, 0), duration)
        let remaining = max(0, duration - elapsed)
        HStack(spacing: 8) {
            Text(Self.timeText(elapsed))
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.72))
            if state.isPlaying {
                let start = state.timestamp.addingTimeInterval(-elapsed)
                ProgressView(
                    timerInterval: start...start.addingTimeInterval(duration),
                    countsDown: false
                ) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.linear)
                .tint(.white)
                .labelsHidden()
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.24))
                        Capsule()
                            .fill(Color.white.opacity(0.92))
                            .frame(width: max(2, geo.size.width * CGFloat(elapsed / duration)))
                    }
                }
                .frame(height: 4)
            }
            Text("-\(Self.timeText(remaining))")
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.72))
        }
        .frame(height: 12)
    }

    static func timeText(_ value: Double) -> String {
        let total = Int(max(0, value.isFinite ? value : 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct LyraControls: View {
    let state: LyraActivityAttributes.ContentState
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 28 : 22) {
            if !compact {
                Button(intent: LyraLiveFavoriteIntent()) {
                    Image(systemName: state.isLoved ? "star.fill" : "star")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(state.isLoved ? Color.yellow : Color.white.opacity(0.9))
                        .frame(width: 30, height: 26)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button(intent: LyraLivePreviousIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 26)
            }
            .buttonStyle(.plain)

            Button(intent: LyraLiveToggleIntent()) {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 28)
            }
            .buttonStyle(.plain)

            Button(intent: LyraLiveNextIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 26)
            }
            .buttonStyle(.plain)

            Link(destination: URL(string: "lyra://airplay")!) {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 30, height: 26)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 28)
    }
}

// MARK: - 小组件

struct LyraArtwork: View {
    let base64: String?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        Group {
            if let base64, let data = Data(base64Encoded: base64), let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [Color(red: 0.96, green: 0.46, blue: 0.64), Color(red: 0.46, green: 0.36, blue: 0.9)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.38, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct LyraEqualizer: View {
    let levels: [Double]
    let phase: Double
    let isPlaying: Bool

    var body: some View {
        GeometryReader { geo in
            let count = 4
            let gap = max(2, geo.size.width * 0.12)
            let barWidth = max(1.5, (geo.size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(0..<count, id: \.self) { index in
                    let level = index < levels.count ? levels[index] : 0
                    let wave = isPlaying
                        ? (0.55 + 0.45 * abs(sin(phase * 2.4 + Double(index) * 0.9)))
                        : 0.35
                    let height = max(3, geo.size.height * CGFloat(min(1, max(0.12, level * 0.7 + wave * 0.35))))
                    Capsule()
                        .fill(Color.white)
                        .frame(width: barWidth, height: height)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}