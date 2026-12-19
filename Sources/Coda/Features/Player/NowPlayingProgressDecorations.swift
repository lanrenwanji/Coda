import SwiftUI

/// 二改：播放页进度条装扮的实时绘制层。
/// 只画在滑轨上方，不接管触摸；无装扮时完全不挂载，保持原始进度条路径。
struct LyraProgressDecorationView: View {
    let style: LyraProgressBarStyle
    let fraction: Double
    let isPlaying: Bool
    var tint: Color = .primary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animates: Bool { isPlaying && !reduceMotion }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animates)) { timeline in
            let time = animates ? timeline.date.timeIntervalSinceReferenceDate : 0
            let levels = animates ? liveLevels() : []
            Canvas { context, size in
                LyraProgressDecorationRenderer.draw(
                    style: style, fraction: fraction, time: time, levels: levels,
                    moving: animates, tint: tint, in: &context, size: size
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @MainActor
    private func liveLevels() -> [Double] {
        let spectrum = AudioSpectrum.shared
        guard spectrum.tapState == .tapped, spectrum.isLive else { return [] }
        return (0..<AudioSpectrum.backgroundBandCount).map { Double(spectrum.backgroundLevel(at: $0)) }
    }
}

/// 设置页「进度条装扮」的卡片预览；与播放页使用同一套绘制参数。
struct LyraProgressStylePreview: View {
    let style: LyraProgressBarStyle

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let moving = style != .none && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !moving)) { timeline in
            let time = moving ? timeline.date.timeIntervalSinceReferenceDate : 0
            Canvas { context, size in
                let fraction = 0.42
                LyraProgressDecorationRenderer.draw(
                    style: style, fraction: fraction, time: time, levels: [],
                    moving: moving, tint: .white, in: &context, size: size
                )
                let centerY = size.height / 2
                let trackHeight: CGFloat = 4
                let baseRect = CGRect(x: 0, y: centerY - trackHeight / 2,
                                      width: size.width, height: trackHeight)
                context.fill(RoundedRectangle(cornerRadius: trackHeight / 2).path(in: baseRect),
                             with: .color(.white.opacity(0.26)))
                let filledRect = CGRect(x: 0, y: centerY - trackHeight / 2,
                                        width: size.width * fraction, height: trackHeight)
                context.fill(RoundedRectangle(cornerRadius: trackHeight / 2).path(in: filledRect),
                             with: .color(.white.opacity(0.95)))
                let thumbRect = CGRect(x: size.width * fraction - 5, y: centerY - 5,
                                       width: 10, height: 10)
                context.fill(Path(ellipseIn: thumbRect), with: .color(.white))
            }
        }
    }
}

enum LyraProgressDecorationRenderer {
    static func draw(style: LyraProgressBarStyle, fraction: Double, time: Double,
                     levels: [Double], moving: Bool, tint: Color,
                     in context: inout GraphicsContext, size: CGSize) {
        guard style != .none, size.width > 2, size.height > 2 else { return }
        let progress = CGFloat(min(max(fraction.isFinite ? fraction : 0, 0), 1))
        switch style {
        case .none:
            return
        case .beatSteps:
            drawBeatSteps(time: time, levels: levels, moving: moving, progress: progress,
                          tint: tint, in: &context, size: size)
        case .breathingWave:
            drawBreathingWave(time: time, levels: levels, moving: moving, progress: progress,
                              tint: tint, in: &context, size: size)
        case .flowingMelody:
            drawFlowingMelody(time: time, levels: levels, moving: moving, progress: progress,
                              tint: tint, in: &context, size: size)
        }
    }

    private static func sampleLevel(_ levels: [Double], at position: Double) -> Double {
        guard !levels.isEmpty else { return 0 }
        let clamped = min(max(position, 0), 1)
        let scaled = clamped * Double(levels.count - 1)
        let lower = Int(floor(scaled))
        let upper = min(lower + 1, levels.count - 1)
        let blend = scaled - Double(lower)
        let value = levels[lower] * (1 - blend) + levels[upper] * blend
        return min(max(value.isFinite ? value : 0, 0), 1)
    }

    // MARK: 动感音阶

    private static func drawBeatSteps(time: Double, levels: [Double], moving: Bool,
                                      progress: CGFloat, tint: Color,
                                      in context: inout GraphicsContext, size: CGSize) {
        let count = 30
        let step = size.width / CGFloat(count)
        let barWidth = min(2.4, max(1.5, step * 0.42))
        let centerY = size.height / 2
        let maxHeight = min(18, max(6, size.height * 0.44))

        for index in 0..<count {
            let x = (Double(index) + 0.5) / Double(count)
            let position = CGFloat(x)
            let live = sampleLevel(levels, at: x)
            let shimmer = moving ? 0.76 + 0.24 * sin(time * 3.1 + Double(index) * 0.66) : 0.88
            let synthetic: Double
            if levels.isEmpty {
                let first = sin(x * 13.0 + time * 2.4)
                let second = sin(x * 27.0 - time * 3.2 + 0.7)
                let envelope = 0.62 + 0.38 * abs(sin(x * 3.4 - time * 0.9))
                synthetic = 0.18 + 0.58 * abs(first * 0.6 + second * 0.4) * envelope
            } else {
                synthetic = live
            }
            let animated = levels.isEmpty ? synthetic : live
            let level = min(max(animated * shimmer, 0.04), 1)
            let height = max(2, maxHeight * CGFloat(level) + 2)
            let rect = CGRect(x: CGFloat(index) * step + (step - barWidth) / 2,
                              y: centerY - height, width: barWidth, height: height)
            let played = position <= progress
            let opacity = played ? 0.90 : 0.27
            context.fill(RoundedRectangle(cornerRadius: barWidth / 2).path(in: rect),
                         with: .color(tint.opacity(opacity)))
        }
    }

    // MARK: 呼吸音浪

    private static func drawBreathingWave(time: Double, levels: [Double], moving: Bool,
                                          progress: CGFloat, tint: Color,
                                          in context: inout GraphicsContext, size: CGSize) {
        let steps = 48
        let centerY = size.height / 2
        let maxHeight = min(18, max(6, size.height * 0.45))

        for layer in 0..<3 {
            let layerValue = Double(layer)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: centerY))
            for step in 0...steps {
                let x = Double(step) / Double(steps)
                let live = sampleLevel(levels, at: x)
                let wave = sin(x * .pi * 2 * (1.12 + layerValue * 0.28)
                    + time * (0.92 + layerValue * 0.26) + layerValue * 0.9)
                let echo = 0.34 * sin(x * .pi * 2 * (2.35 + layerValue * 0.28)
                    - time * (1.10 + layerValue * 0.20) + layerValue * 1.3)
                let breath = moving
                    ? 0.68 + 0.32 * sin(time * 1.42 - layerValue * 0.55)
                    : 0.80
                let audio: Double
                if levels.isEmpty {
                    audio = 0.28 + 0.28 * abs(sin(x * 9.0 + time * 1.25 + layerValue * 1.35))
                } else {
                    audio = live
                }
                let amplitude = min(1.0, max(0.08,
                    0.17 + (wave + echo) * 0.23 * breath + audio * 0.36 * breath))
                let height = max(1, maxHeight * CGFloat(amplitude) * (0.74 + 0.17 * CGFloat(layer)))
                path.addLine(to: CGPoint(x: CGFloat(x) * size.width, y: centerY - height))
            }
            path.addLine(to: CGPoint(x: size.width, y: centerY))
            path.closeSubpath()

            let baseOpacity = 0.10 + Double(layer) * 0.035
            context.fill(path, with: .color(tint.opacity(baseOpacity)))
            guard progress > 0 else { continue }
            context.drawLayer { layerContext in
                layerContext.clip(to: Path(CGRect(x: 0, y: 0,
                    width: size.width * progress, height: size.height)))
                layerContext.fill(path, with: .color(tint.opacity(0.21 + Double(layer) * 0.075)))
            }
        }
    }

    // MARK: 灵动旋律

    private static func drawFlowingMelody(time: Double, levels: [Double], moving: Bool,
                                          progress: CGFloat, tint: Color,
                                          in context: inout GraphicsContext, size: CGSize) {
        let steps = 52
        let centerY = size.height / 2
        let maxHeight = min(18, max(6, size.height * 0.46))

        for line in 0..<3 {
            let lineValue = Double(line)
            var path = Path()
            for step in 0...steps {
                let x = Double(step) / Double(steps)
                let live = sampleLevel(levels, at: min(1, x * 1.15 + lineValue * 0.05))
                let main = sin(x * .pi * 2 * (1.14 + lineValue * 0.24)
                    + time * (1.65 + lineValue * 0.44) + lineValue * 1.25)
                let overtone = 0.36 * sin(x * .pi * 2 * (2.42 + lineValue * 0.18)
                    - time * (1.12 + lineValue * 0.24) + lineValue * 0.7)
                let synthetic = 0.34 + 0.30 * sin(x * 7.0 + time * 1.4 + lineValue * 1.5)
                let energy = levels.isEmpty ? synthetic : live
                let vertical = 0.50
                    + (main * 0.34 + overtone * 0.18) * (moving ? 1 : 0.55)
                    + (energy - 0.25) * 0.22
                let normalized = min(max(vertical, 0.08), 0.96)
                let height = CGFloat(normalized) * maxHeight * (0.86 + 0.10 * CGFloat(line))
                let point = CGPoint(x: CGFloat(x) * size.width, y: centerY - height)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }

            let lineWidth = 1.7 - CGFloat(line) * 0.25
            let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            context.stroke(path, with: .color(tint.opacity(0.25)), style: style)
            guard progress > 0 else { continue }
            context.drawLayer { layerContext in
                layerContext.clip(to: Path(CGRect(x: 0, y: 0,
                    width: size.width * progress, height: size.height)))
                let glowStyle = StrokeStyle(lineWidth: lineWidth + 4,
                                            lineCap: .round, lineJoin: .round)
                layerContext.stroke(path, with: .color(tint.opacity(0.11)), style: glowStyle)
                layerContext.stroke(path, with: .color(tint.opacity(0.94 - Double(line) * 0.16)),
                                    style: style)
            }
        }
    }
}