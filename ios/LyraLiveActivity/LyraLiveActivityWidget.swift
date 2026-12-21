import AppIntents
import ActivityKit
import Foundation
import SwiftUI
import UIKit
import WidgetKit

private let lyraOpenURL = URL(string: "lyra://open")!
private let lyraAirPlayURL = URL(string: "lyra://airplay")!

@main
struct LyraLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        LyraLiveActivityWidget()
    }
}

/// 二改：按 lanrenwanji/coda-plugins 最新版（v83/v85/v91/v96/v97 补丁后的最终态）
/// 完整移植的实时活动 Widget。锁屏标准卡、锁屏五行歌词卡、灵动岛展开/紧凑/
/// 最小态、CarPlay/小尺寸卡片、声纹、进度与五个控制键均与插件原版一致。
struct LyraLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyraActivityAttributes.self) { context in
            if context.state.showLockScreen ?? true {
                AdaptiveLockActivityCard(state: context.state)
                    .widgetURL(lyraOpenURL)
                    .activityBackgroundTint(Color.white.opacity(0.10))
            } else {
                Color.clear.frame(width: 0, height: 0).activityBackgroundTint(Color.clear)
            }
        } dynamicIsland: { context in
            let showIsland = context.state.showDynamicIsland ?? true
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if showIsland {
                        LyraOpenLink(url: lyraOpenURL) { LyraArtworkBox(base64: context.state.artworkBase64, size: 52) }
                            .padding(.leading, 8).padding(.top, 4)
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    if showIsland {
                        LyraOpenLink(url: lyraOpenURL) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(context.state.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                                Text(context.state.subtitle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if showIsland {
                        LyraOpenLink(url: lyraOpenURL) {
                            LyraEqualizerBars(playing: context.state.isPlaying, phase: Int(context.state.wavePhase.rounded()),
                                              height: 20, levels: context.state.waveLevels)
                                .frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if showIsland {
                        VStack(spacing: 6) {
                            LyraOpenLink(url: lyraOpenURL) {
                                LyraProgressRow(state: context.state).frame(maxWidth: .infinity).contentShape(Rectangle())
                            }
                            LyraTransportControls(state: context.state, spacing: 26, symbolSize: 21)
                        }.padding(.bottom, 2)
                    }
                }
            } compactLeading: {
                if showIsland {
                    LyraArtworkBox(base64: context.state.artworkBase64, size: 27, circle: true).widgetURL(lyraOpenURL)
                }
            } compactTrailing: {
                if showIsland {
                    LyraEqualizerBars(playing: context.state.isPlaying, phase: Int(context.state.wavePhase.rounded()),
                                      height: 16, levels: context.state.waveLevels).widgetURL(lyraOpenURL)
                }
            } minimal: {
                if showIsland {
                    LyraArtworkBox(base64: context.state.artworkBase64, size: 36.67, circle: true).widgetURL(lyraOpenURL)
                }
            }
            .widgetURL(lyraOpenURL)
        }
        // CarPlay 仪表盘小尺寸活动卡片（iOS 18+）。
        .supplementalActivityFamilies([.small])
    }
}

struct LyraOpenLink<Content: View>: View {
    let url: URL
    let content: () -> Content
    init(url: URL, @ViewBuilder content: @escaping () -> Content) { self.url = url; self.content = content }
    var body: some View { Link(destination: url) { content() }.buttonStyle(.plain) }
}

struct LyraArtworkBox: View {
    let base64: String?
    let size: CGFloat
    var circle: Bool = false
    private var cornerRadius: CGFloat { max(4, size * 0.22) }
    private var shape: AnyShape {
        circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
    var body: some View {
        Group {
            if let base64, let data = Data(base64Encoded: base64), let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.12)
                    Image(systemName: "music.note").font(.system(size: size * 0.42, weight: .semibold))
                }
            }
        }
        .frame(width: size, height: size).clipShape(shape).contentShape(shape)
    }
}

struct LyraEqualizerBars: View {
    let playing: Bool
    let phase: Int
    var height: CGFloat = 20
    var levels: [Double]? = nil
    private static let patterns: [[CGFloat]] = [
        [0.35, 0.90, 0.55, 1.00, 0.45], [0.80, 0.45, 0.95, 0.50, 0.70],
        [0.55, 1.00, 0.40, 0.75, 0.60], [1.00, 0.60, 0.85, 0.35, 0.90],
        [0.45, 0.70, 1.00, 0.55, 0.40], [0.90, 0.40, 0.65, 0.95, 0.50],
        [0.60, 0.85, 0.45, 0.70, 1.00], [0.75, 0.50, 1.00, 0.60, 0.35],
    ]
    var body: some View {
        Group {
            if playing {
                let ratios: [CGFloat] = {
                    if let levels, levels.count >= 5 {
                        return levels.prefix(5).map { CGFloat(max(0.12, min(1.0, $0))) }
                    }
                    return Self.patterns[abs(phase) % Self.patterns.count]
                }()
                let barWidth = max(2, height * 0.16)
                HStack(alignment: .center, spacing: max(1.5, barWidth * 0.85)) {
                    ForEach(0..<ratios.count, id: \.self) { index in
                        Capsule(style: .continuous).fill(Color.primary)
                            .frame(width: barWidth, height: max(3, height * ratios[index]))
                    }
                }
            } else {
                HStack(spacing: max(2, height * 0.12)) {
                    ForEach(0..<6, id: \.self) { _ in
                        Circle().fill(Color.primary.opacity(0.38))
                            .frame(width: max(2, height * 0.15), height: max(2, height * 0.15))
                    }
                }.frame(height: height)
            }
        }.frame(height: height)
    }
}

struct LyraCodaBar: View {
    let frac: Double
    var body: some View {
        Canvas { context, size in
            let r = min(size.height / 2, size.width / 2)
            let track = Path(roundedRect: CGRect(x: 0, y: 0, width: size.width, height: size.height), cornerRadius: r)
            context.fill(track, with: .color(Color.primary.opacity(0.28)))
            let f = min(max(frac, 0), 1)
            let fillW = min(size.width, max(size.height, size.width * f))
            let fill = Path(roundedRect: CGRect(x: 0, y: 0, width: fillW, height: size.height), cornerRadius: r)
            context.fill(fill, with: .color(Color.primary))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 4)
    }
}

struct LyraProgressRow: View {
    let state: LyraActivityAttributes.ContentState
    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
    private var startDate: Date { state.timestamp.addingTimeInterval(-max(0, state.elapsed)) }
    private var endDate: Date { startDate.addingTimeInterval(max(0, state.duration)) }
    var body: some View {
        if state.duration > 0.5 {
            if state.isPlaying, endDate > startDate {
                let interval = startDate...endDate
                let live = min(max(state.elapsed + Date().timeIntervalSince(state.timestamp), 0), state.duration)
                let frac = state.duration > 0 ? live / state.duration : 0
                row(left: AnyView(Text(timerInterval: interval, pauseTime: nil, countsDown: false, showsHours: false)), right: AnyView(HStack(spacing: 0) {
                    Text("-")
                    Text(timerInterval: interval, pauseTime: nil, countsDown: true, showsHours: false)
                }), frac: frac)
            } else {
                let now = min(max(state.elapsed, 0), state.duration)
                let remaining = max(0, state.duration - now)
                row(left: AnyView(Text(Self.format(now))), right: AnyView(Text("-" + Self.format(remaining))), frac: state.duration > 0 ? now / state.duration : 0)
            }
        }
    }
    private func row(left: AnyView, right: AnyView, frac: Double) -> some View {
        ZStack {
            LyraCodaBar(frac: frac)
                .padding(.horizontal, 46)
            HStack {
                left.font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary).lineLimit(1).frame(width: 36, alignment: .leading)
                Spacer(minLength: 0)
                right.font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary).lineLimit(1).frame(width: 40, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 16)
    }
}

struct LyraTransportControls: View {
    let state: LyraActivityAttributes.ContentState
    var spacing: CGFloat = 26
    var symbolSize: CGFloat = 21
    private var loved: Bool { state.isLoved }
    var body: some View {
        HStack(spacing: spacing) {
            Button(intent: LyraLiveFavoriteIntent()) {
                Image(systemName: loved ? "star.fill" : "star").font(.system(size: symbolSize - 1, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
            }
            Button(intent: LyraLivePreviousIntent()) {
                Image(systemName: "backward.fill").font(.system(size: symbolSize, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
            }
            Button(intent: LyraLiveToggleIntent()) {
                Image(systemName: state.isPlaying ? "pause.fill" : "play.fill").font(.system(size: symbolSize + 2, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
            }
            Button(intent: LyraLiveNextIntent()) {
                Image(systemName: "forward.fill").font(.system(size: symbolSize, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
            }
            Link(destination: lyraAirPlayURL) {
                Image(systemName: "airplayaudio").font(.system(size: symbolSize, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
            }
        }.buttonStyle(.plain).foregroundStyle(.primary).tint(.primary)
    }
}

private struct AdaptiveLockActivityCard: View {
    let state: LyraActivityAttributes.ContentState
    var body: some View {
        ActivityFamilyAwareCard(state: state)
    }
}

private struct ActivityFamilyAwareCard: View {
    @Environment(\.activityFamily) private var activityFamily
    let state: LyraActivityAttributes.ContentState
    var body: some View {
        if activityFamily == .small {
            CarPlaySmallCard(state: state)
        } else {
            LockScreenContentCard(state: state)
        }
    }
}

private struct LockScreenContentCard: View {
    let state: LyraActivityAttributes.ContentState
    var body: some View {
        if state.showLockLyrics ?? false {
            LockScreenLyricsCard(state: state)
        } else {
            LockScreenCard(state: state)
        }
    }
}

/// CarPlay / 小尺寸实时活动（240x100 左右）。
/// 二改 beta65：按系统实际给出的卡片高度自适应，避免内容超出卡片底边。
private struct CarPlaySmallCard: View {
    let state: LyraActivityAttributes.ContentState
    private var texts: [String] { state.lyricTexts }
    private var times: [Double] { state.lyricTimes ?? [] }
    private var lyricLines: [LyraLockLyricLine] {
        let base = state.lyricBase
        return texts.enumerated().map { LyraLockLyricLine(id: base + $0.offset, text: $0.element) }
    }
    private var localIndex: Int {
        guard !texts.isEmpty else { return 0 }
        if let idx = state.lyricIndex { return max(0, min(idx, texts.count - 1)) }
        var idx = 0
        for (i, t) in times.enumerated() { if t <= state.elapsed + 0.05 { idx = i } else { break } }
        return max(0, min(idx, texts.count - 1))
    }
    private func column(center: Int, lineHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(lyricLines) { line in
                let active = line.id == center
                Text(line.text)
                    .font(.system(size: min(14, max(11, lineHeight * 0.74)), weight: active ? .bold : .semibold))
                    .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.34))
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .frame(maxWidth: .infinity).frame(height: lineHeight)
            }
        }
    }
    private var header: some View {
        HStack(spacing: 5) {
            LyraArtworkBox(base64: state.artworkBase64, size: 18)
            Text(state.title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            Text("· " + state.subtitle).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 2)
            LyraEqualizerBars(playing: state.isPlaying, phase: Int(state.wavePhase.rounded()), height: 10, levels: state.waveLevels)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
    }
    var body: some View {
        GeometryReader { proxy in
            let verticalPadding: CGFloat = 4
            let headerHeight: CGFloat = 18
            let spacing: CGFloat = 2
            let contentHeight = max(0, proxy.size.height - verticalPadding * 2 - headerHeight - spacing)
            VStack(spacing: spacing) {
                header.frame(height: headerHeight)
                if state.showLockLyrics ?? false {
                    if texts.isEmpty {
                        Text("暂无歌词").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let cur = localIndex
                        let centerGlobal = state.lyricBase + cur
                        let lineHeight = max(10, min(18, contentHeight / 3))
                        let offset = lineHeight - CGFloat(cur) * lineHeight
                        ZStack(alignment: .top) {
                            column(center: centerGlobal, lineHeight: lineHeight).offset(y: offset)
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                        .frame(height: contentHeight, alignment: .top)
                        .clipped()
                        .animation(.easeOut(duration: 0.22), value: centerGlobal)
                    }
                } else {
                    LyraProgressRow(state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, verticalPadding)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

/// 锁屏标准卡（未开启锁屏歌词时）。
private struct LockScreenCard: View {
    let state: LyraActivityAttributes.ContentState
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                LyraArtworkBox(base64: state.artworkBase64, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.title).font(.headline).lineLimit(1)
                    Text(state.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                LyraEqualizerBars(playing: state.isPlaying, phase: Int(state.wavePhase.rounded()), height: 20, levels: state.waveLevels)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            LyraProgressRow(state: state).frame(maxWidth: .infinity).contentShape(Rectangle())
            LyraTransportControls(state: state, spacing: 30, symbolSize: 22)
        }.padding(16)
    }
}

/// 锁屏歌词卡（插件 v91 最终态）：五行滚动窗口，离散 easeOut 0.22 秒滑动。
private struct LockScreenLyricsCard: View {
    let state: LyraActivityAttributes.ContentState
    private var texts: [String] { state.lyricTexts }
    private var times: [Double] { state.lyricTimes ?? [] }
    private var lyricLines: [LyraLockLyricLine] {
        let base = state.lyricBase
        return texts.enumerated().map { LyraLockLyricLine(id: base + $0.offset, text: $0.element) }
    }
    private var localIndex: Int {
        guard !texts.isEmpty else { return 0 }
        if let idx = state.lyricIndex { return max(0, min(idx, texts.count - 1)) }
        var idx = 0
        for (i, t) in times.enumerated() { if t <= state.elapsed + 0.05 { idx = i } else { break } }
        return max(0, min(idx, texts.count - 1))
    }
    private func column(center: Int) -> some View {
        VStack(spacing: 6) {
            ForEach(lyricLines) { line in
                let active = line.id == center
                Text(line.text)
                    .font(.system(size: 17, weight: active ? .bold : .semibold))
                    .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.32))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity).frame(height: 22)
            }
        }
    }
    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                LyraArtworkBox(base64: state.artworkBase64, size: 28)
                HStack(spacing: 4) {
                    Text(state.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text("· " + state.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 4)
                LyraEqualizerBars(playing: state.isPlaying, phase: Int(state.wavePhase.rounded()), height: 14, levels: state.waveLevels)
            }
            if texts.isEmpty {
                Text("暂无歌词").font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 78)
            } else {
                let cur = localIndex
                let centerGlobal = state.lyricBase + cur
                let offset = 28.0 - CGFloat(cur) * 28.0
                ZStack(alignment: .top) {
                    column(center: centerGlobal)
                        .offset(y: offset)
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: 78, alignment: .top)
                .clipped()
                .animation(.easeOut(duration: 0.22), value: centerGlobal)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

private struct LyraLockLyricLine: Identifiable {
    let id: Int
    let text: String
}
