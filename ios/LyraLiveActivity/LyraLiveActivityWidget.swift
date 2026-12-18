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
                .activityBackgroundTint(Color.black.opacity(0.4))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LyraArtwork(base64: context.state.artworkBase64, size: 48, radius: 12)
                        .padding(.leading, 4)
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
                    VStack(spacing: 8) {
                        if context.state.showLyrics, !context.state.lyricTexts.isEmpty {
                            LyraExpandedLyric(state: context.state)
                        }
                        LyraProgress(state: context.state)
                        LyraControls(state: context.state, compact: true)
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                LyraArtwork(base64: context.state.artworkBase64, size: 22, radius: 6)
            } compactTrailing: {
                LyraEqualizer(
                    levels: context.state.waveLevels,
                    phase: context.state.wavePhase,
                    isPlaying: context.state.isPlaying
                )
                .frame(width: 22, height: 16)
            } minimal: {
                LyraArtwork(base64: context.state.artworkBase64, size: 22, radius: 6)
            }
            .widgetURL(URL(string: "lyra://open"))
            .keylineTint(Color.pink)
        }
    }
}

// MARK: - 锁屏卡片（全屏封面 + 歌词）

struct LyraLockScreenCard: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Button(intent: LyraLiveFavoriteIntent()) {
                    Image(systemName: state.isLoved ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(state.isLoved ? Color.pink : Color.white.opacity(0.9))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
            }

            if state.showLyrics, !state.lyricTexts.isEmpty {
                LyraLockLyrics(state: state)
            }

            LyraProgress(state: state)
            LyraControls(state: state, compact: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                LyraCoverBackground(base64: state.artworkBase64)
                    .ignoresSafeArea()
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.18), location: 0.0),
                        .init(color: .black.opacity(0.46), location: 0.45),
                        .init(color: .black.opacity(0.82), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// 全屏铺满的封面背景（动态封面时 base64 会随播放逐帧刷新）。
struct LyraCoverBackground: View {
    let base64: String?

    var body: some View {
        GeometryReader { geo in
            if let base64, let data = Data(base64Encoded: base64), let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            } else {
                LinearGradient(
                    colors: [Color(red: 0.93, green: 0.45, blue: 0.62), Color(red: 0.45, green: 0.35, blue: 0.86)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }
}

struct LyraLockLyrics: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(state.lyricTexts.enumerated()), id: \.offset) { index, line in
                let isActive = index == state.lyricActive
                Text(line)
                    .font(.system(size: isActive ? 15 : 11, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(Color.white.opacity(isActive ? 1 : 0.52))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(height: 46)
        .clipped()
    }
}

struct LyraExpandedLyric: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        Group {
            if state.lyricActive >= 0, state.lyricActive < state.lyricTexts.count {
                Text(state.lyricTexts[state.lyricActive])
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

// MARK: - 进度与控件

struct LyraProgress: View {
    let state: LyraActivityAttributes.ContentState

    var body: some View {
        let duration = max(state.duration, 0.1)
        let elapsed = min(max(state.elapsed, 0), duration)
        HStack(spacing: 8) {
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
            Text(Self.timeText(elapsed))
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
        HStack(spacing: compact ? 28 : 34) {
            Spacer(minLength: 0)
            Button(intent: LyraLivePreviousIntent()) {
                Image(systemName: "backward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)

            Button(intent: LyraLiveToggleIntent()) {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 32)
            }
            .buttonStyle(.plain)

            Button(intent: LyraLiveNextIntent()) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 30)
            }
            .buttonStyle(.plain)

            Link(destination: URL(string: "lyra://airplay")!) {
                Image(systemName: "airplayaudio")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 32, height: 30)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 32)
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
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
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