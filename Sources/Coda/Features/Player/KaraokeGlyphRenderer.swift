import CoreText
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Cached strips of the original Core Text layout preserve shaping, wrapping,
/// emoji and ruby. Only compositing changes at playback cadence; no retypesetting.
/// QQ 音乐歌词效果用的封面主色（sRGB 0...1）。
struct LyricTintRGB: Equatable {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat
}

@MainActor
struct KaraokeGlyphRenderer {
    struct Tile {
        let image: CGImage
        let rect: CGRect
        let timings: [LyricTimingTextAttribute]
        /// 整行中该字的顺序（含标点），用于 QQ 轻盈样式从左到右传播的波纹相位。
        let order: Int
        /// Outside this span the glyph is wholly unsung or wholly settled.
        let begin: TimeInterval
        let finish: TimeInterval
        /// Blurred silhouette, rendered once per tile. Applying `setShadow` per
        /// frame made Core Graphics run a CPU Gaussian blur on the main thread.
        let glow = GlowCache()

        init(image: CGImage, rect: CGRect, timings: [LyricTimingTextAttribute], order: Int = 0) {
            self.image = image
            self.rect = rect
            self.timings = timings
            self.order = order
            begin = timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? 0
            finish = timings.map { timing in
                let span = max(timing.wordEndTime - timing.wordStartTime,
                               timing.syllableEndTime - timing.syllableStartTime, 0)
                return max(timing.endTime, timing.syllableEndTime, timing.wordEndTime) + span * 0.55 + 1
            }.max() ?? 0
        }

        /// 二改：QQ 音乐 21.x 正式版 GL 歌词引擎（com.lyricengine.ui.gl.k +
        /// r/z/z.glsl、r/z/y.glsl）。播放页 PlayerMultiLineLyricViewDelegate
        /// 实际提交给 gl.l 的参数：liftPreludeMs=200、liftMinMs=1000、
        /// liftDurationFactor=1.4、liftAmount=0.07、playedScale=1.0、
        /// introMinScaleY=0.9、glowWidth=2.0。
        var qqWordStart: TimeInterval {
            timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? begin
        }

        var qqWordEnd: TimeInterval {
            timings.map { max($0.endTime, $0.syllableEndTime, $0.wordEndTime) }.max() ?? qqWordStart
        }

        /// z.glsl：liftProgress = easeOutCubic(clamp((t - (start - 200ms)) / max(1000ms, duration × 1.4))).
        func qqLiftProgress(at time: TimeInterval) -> CGFloat {
            let start = qqWordStart
            let duration = max(0, qqWordEnd - start)
            let total = max(1.0, duration * 1.4)
            let elapsed = time - (start - 0.2)
            if elapsed <= 0 { return 0 }
            if elapsed >= total { return 1 }
            let p = CGFloat(elapsed / total)
            return 1 - pow(1 - p, 3)
        }

        /// y.glsl computeHighlightMaskAt：按字内 X 进度硬切已唱/未唱；
        /// nextSentenceStartTimeMs - t <= 100ms 时 QQ 会把整句进度直接置 1。
        func qqPlayProgress(at time: TimeInterval, nextLineStart: TimeInterval?) -> CGFloat {
            let start = qqWordStart
            let end = qqWordEnd
            if let nextLineStart, nextLineStart - time <= 0.1 { return 1 }
            if time <= start { return 0 }
            if time >= end { return 1 }
            return CGFloat((time - start) / max(0.001, end - start))
        }

        func phase(at time: TimeInterval, reduced: Bool) -> KaraokeGlyphVisualState.State {
            if timings.isEmpty { return .init(reveal: 1, lift: 0, emphasis: 0, glow: 0) }
            if time < begin { return .init(reveal: 0, lift: 0, emphasis: 0, glow: 0) }
            if time > finish { return .init(reveal: 1, lift: reduced ? 0 : 1, emphasis: 0, glow: 0) }
            let states = timings.map { KaraokeGlyphVisualState.state(timing: $0, at: time) }
            return .init(
                reveal: states.map(\.reveal).reduce(0, +) / Double(states.count),
                lift: reduced ? 0 : (states.map(\.lift).max() ?? 0),
                emphasis: reduced ? 0 : (states.map(\.emphasis).max() ?? 0),
                glow: reduced ? 0 : (states.map(\.glow).max() ?? 0)
            )
        }
    }
    /// Lazily built, shared by reference so tiles stay immutable values.
    final class GlowCache {
        struct Glow { let image: CGImage; let rect: CGRect }
        private var built = false
        private var value: Glow?

        func glow(for tile: Tile, blur: CGFloat, scale: CGFloat) -> Glow? {
            if built { return value }
            built = true
            let pad = ceil(blur * 1.5 * scale)
            let width = Int(ceil(tile.rect.width * scale) + pad * 2)
            let height = Int(ceil(tile.rect.height * scale) + pad * 2)
            guard width > 0, height > 0, width < 8192, height < 8192,
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            // Drawn in place: Core Graphics culls off-canvas draws together with
            // their shadow. The glyph ink is covered by the white glyph drawn
            // on top, or masked with it by the wipe.
            bitmap.setShadow(offset: .zero, blur: blur * scale, color: CGColor(gray: 1, alpha: 1))
            bitmap.draw(tile.image, in: CGRect(x: pad, y: pad, width: CGFloat(tile.image.width),
                                               height: CGFloat(tile.image.height)))
            guard let image = bitmap.makeImage() else { return nil }
            let inset = pad / scale
            value = Glow(image: image, rect: tile.rect.insetBy(dx: -inset, dy: -inset))
            return value
        }
    }

    private var lastPhases: [SIMD4<Int16>] = []
    private var cachedScale: CGFloat = 0
    private var tiles: [Tile] = []
    private var cachedBounds: CGRect = .null
    private var attributed: NSAttributedString?
    /// 二改：只画注音（底字透明）的整行排版，单独成层，避免逐字切块把悬出的假名裁掉。
    private var rubyLayer: NSAttributedString?
    private var rubyOverlay: (image: CGImage, rect: CGRect)?
    private var timing: [LyricTimingTextAttribute] = []
    /// 二改：QQ 轻盈整句波纹的起始时刻（本行第一个字的开始时间）。
    private var qqWaveAnchor: TimeInterval = 0
    private var ranges: [NSRange] = []
    private var size: CGFloat = 0
    /// 二改：网易云「流光渐变」歌词开关。
    private var auroraEnabled = false
    /// 二改：QQ 音乐歌词效果开关、浅色轻盈标记与封面主色。
    private var qqEnabled = false
    private var qqLightEnabled = false
    private var qqTint: LyricTintRGB?
    /// 二改：QQ GL 歌词原版着色器的 CPU 逐像素移植（QQLyricScene）。
    private var qqNextLineStart: TimeInterval?
    private var qqScene: QQLyricScene?
    private var qqFullImage: CGImage?
    private var qqLineBounds: CGRect = .null
    private var qqLineStart: TimeInterval = 0
    private var qqLineEnd: TimeInterval = 0
    private var qqLineAnimDuration: TimeInterval = 0.4

    mutating func update(line: LyricLine, words: [LyricWord], segments: [RubySegment],
                         style: RubyAttributedString.Style, aurora: Bool = false,
                         qq: Bool = false, qqLight: Bool = false, qqTint: LyricTintRGB? = nil,
                         qqEndTime: TimeInterval? = nil) {
        if auroraEnabled != aurora || qqEnabled != qq || qqLightEnabled != qqLight || self.qqTint != qqTint {
            auroraEnabled = aurora
            qqEnabled = qq
            qqLightEnabled = qqLight
            self.qqTint = qqTint
            lastPhases = []
        }
        qqNextLineStart = qqEndTime
        qqScene = nil
        qqFullImage = nil
        qqLineBounds = .null
        // QQ「轻盈」的文字色由 QQNewStylePalette 按封面主色相决定，
        // 这里不再保留旧默认皮肤的固定绿色/白色常量。
        // The tiles are cut per character advance so each glyph can be wiped on
        // its own. A reading wider than its base overhangs that advance and
        // used to be clipped by the cut (くちびる over 唇 lost its く), so the
        // base is typeset without ruby for the tiles and the reading is drawn
        // once for the whole line underneath.
        let annotated = segments.contains { !($0.ruby ?? "").isEmpty }
        attributed = RubyAttributedString.make(segments, style: style, annotateRuby: false)
        if annotated {
            var rubyStyle = style
            rubyStyle.color = PlatformColor.clear
            rubyLayer = RubyAttributedString.make(segments, style: rubyStyle)
        } else {
            rubyLayer = nil
        }
        size = style.size
        cachedBounds = .null
        tiles = []
        rubyOverlay = nil
        let joined = words.map(\.text).joined()
        let source = TimedLyricTextBuilder.attributes(from: words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        })
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        if joined == line.text {
            timing = source
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == line.text {
            timing = Array(source.dropFirst(leading).prefix(line.text.count))
        } else {
            timing = [] // Unmatched source must never illuminate unrelated characters.
        }
        // 二改：QQ 音乐效果在只有逐行时间戳（LRC）时，也按本句到下一句的时间
        // 为每个字合成均匀时间，让整句逐字扫亮而不是整行一次性变色。
        if timing.isEmpty, qqEnabled, let qqEndTime, qqEndTime > line.time, !line.text.isEmpty {
            let chars = Array(line.text)
            let singable = max(1, chars.filter { !$0.isWhitespace }.count)
            let span = max(0.8, qqEndTime - line.time - 0.22)
            let per = span / Double(singable)
            var cursor = line.time
            var syllables: [LyricSyllable] = []
            syllables.reserveCapacity(chars.count)
            for character in chars {
                let piece = String(character)
                if character.isWhitespace {
                    syllables.append(LyricSyllable(text: piece, startTime: cursor, endTime: cursor))
                } else {
                    syllables.append(LyricSyllable(text: piece, startTime: cursor, endTime: cursor + per * 0.90))
                    cursor += per
                }
            }
            timing = TimedLyricTextBuilder.attributes(from: syllables)
        }
        ranges = []
        qqWaveAnchor = timing.map { min($0.startTime, $0.syllableStartTime) }.min() ?? line.time
        var location = 0
        for segment in segments {
            // Keep a ruby annotation and its base together to avoid tearing readings.
            let pieces = segment.ruby == nil ? segment.text.map(String.init) : [segment.text]
            for piece in pieces {
                let length = (piece as NSString).length
                ranges.append(NSRange(location: location, length: length))
                location += length
            }
        }
    }

    /// Union of the glyphs whose visible state moved since the last call. Only
    /// these need repainting; nil when the frame would be identical.
    mutating func invalidatedRect(at time: TimeInterval) -> CGRect? {
        // 流光渐变是持续流动的动画：活动行每帧都需要重绘。
        if auroraEnabled {
            guard !tiles.isEmpty else { return nil }
            return cachedBounds.insetBy(dx: -size, dy: -size).integral
        }
        let reduced = Platform.isReduceMotionEnabled
        // 二改：QQ GL 歌词的球体扫过、逐字抬升和硬切高亮都由本行连续驱动，活动期间整行重绘。
        if qqEnabled {
            guard !tiles.isEmpty else { return nil }
            let line = qqLineBounds.isNull ? cachedBounds : qqLineBounds
            // 抬升动画在第一个字前 200ms 就已经开始（liftPreludeMs），
            // 球体扫过和整行着色持续到最后一个字结束后。
            let end = max(qqLineEnd + 0.10,
                          qqLineStart + (reduced ? 0 : qqLineAnimDuration + 0.20))
            guard time >= qqLineStart - 0.20, time <= end else { return nil }
            return line.insetBy(dx: -size * 0.35, dy: -size * 0.35).integral
        }
        let phases = tiles.map { tile in
            let state = tile.phase(at: time, reduced: reduced)
            return SIMD4<Int16>([state.reveal, state.lift, state.emphasis, state.glow]
                .map { Int16(($0 * 128).rounded()) })
        }
        guard lastPhases.count == phases.count else {
            lastPhases = phases
            return tiles.isEmpty ? nil : cachedBounds.insetBy(dx: -size, dy: -size)
        }
        var dirty = CGRect.null
        for index in phases.indices where phases[index] != lastPhases[index] {
            dirty = dirty.union(paintedRect(tiles[index]))
        }
        lastPhases = phases
        return dirty.isNull ? nil : dirty.integral
    }

    /// Covers the glyph with its lift, swell and glow.
    private func paintedRect(_ tile: Tile) -> CGRect {
        tile.rect.insetBy(dx: -(size * 0.38 + tile.rect.width * 0.04 + 2),
                          dy: -(size * 0.37 + tile.rect.height * 0.04 + 2))
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval, scale tileScale: CGFloat = 2) {
        guard let attributed, bounds.width > 0, bounds.height > 0 else { return }
        if cachedBounds != bounds || cachedScale != tileScale {
            cachedBounds = bounds
            cachedScale = tileScale
            lastPhases = []
            tiles = makeTiles(attributed, bounds: bounds, scale: tileScale)
            computeQQLayout(bounds: bounds, scale: tileScale)
        }
        if let rubyOverlay {
            context.draw(rubyOverlay.image, in: rubyOverlay.rect)
        }
        guard !tiles.isEmpty else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        let reduced = Platform.isReduceMotionEnabled
        if qqEnabled {
            drawQQLine(context: context, at: time, reduced: reduced)
            return
        }
        let clip = context.boundingBoxOfClipPath
        let auroraGradient = auroraEnabled ? Self.auroraGradient(at: time) : nil
        let auroraStart = CGPoint(x: bounds.minX - size * 0.35, y: bounds.midY)
        let auroraEnd = CGPoint(x: bounds.maxX + size * 0.35, y: bounds.midY)
        for tile in tiles where paintedRect(tile).intersects(clip) {
            let state = tile.phase(at: time, reduced: reduced)
            context.saveGState()
            // 其余样式保留原有动效。
            let scale = 1 + CGFloat(state.emphasis) * 0.075
            let lift = CGFloat(state.lift) * size * 0.065
            context.translateBy(x: tile.rect.midX, y: tile.rect.midY + lift)
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(x: -tile.rect.width / 2, y: -tile.rect.height / 2,
                              width: tile.rect.width, height: tile.rect.height)
            context.setAlpha(0.28)
            context.draw(tile.image, in: rect)
            if state.reveal > 0 {
                let glow = state.glow > 0.004
                    ? tile.glow.glow(for: tile, blur: size * 0.24, scale: tileScale) : nil
                // Glow rect in the same translated/scaled space as `rect`.
                let glowRect = glow.map {
                    CGRect(x: $0.rect.minX - tile.rect.midX, y: $0.rect.minY - tile.rect.midY,
                           width: $0.rect.width, height: $0.rect.height)
                }
                if let auroraGradient {
                    // 二改：流光渐变——字形本身作为蒙版，用沿整行流动的柔和渐变填色。
                    let layerRect = (glowRect ?? rect).union(rect)
                    context.beginTransparencyLayer(in: layerRect, auxiliaryInfo: nil)
                    if let glow, let glowRect {
                        context.setAlpha(CGFloat(state.glow * 0.65))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                    if state.reveal < 1 {
                        context.setBlendMode(.destinationIn)
                        let feather = min(rect.width * 0.45, size * 0.22)
                        let front = rect.minX - feather + (rect.width + 2 * feather) * state.reveal
                        context.drawLinearGradient(Self.wipeGradient,
                            start: CGPoint(x: front - feather, y: 0), end: CGPoint(x: front + feather, y: 0),
                            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    }
                    context.setBlendMode(.sourceIn)
                    let start = CGPoint(x: (auroraStart.x - tile.rect.midX) / scale,
                                        y: (auroraStart.y - tile.rect.midY - lift) / scale)
                    let end = CGPoint(x: (auroraEnd.x - tile.rect.midX) / scale,
                                      y: (auroraEnd.y - tile.rect.midY - lift) / scale)
                    context.drawLinearGradient(auroraGradient, start: start, end: end,
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.setBlendMode(.normal)
                    context.endTransparencyLayer()
                } else if state.reveal >= 1 {
                    if let glow, let glowRect {
                        context.setAlpha(CGFloat(state.glow * 0.65))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                } else {
                    // The layer is composited with the alpha current at begin:
                    // reset it from the 0.28 unsung ink first.
                    context.setAlpha(1)
                    // Bounded: an open-ended layer covers the whole line per glyph.
                    context.beginTransparencyLayer(in: glowRect ?? rect, auxiliaryInfo: nil)
                    if let glow, let glowRect {
                        context.setAlpha(CGFloat(state.glow * 0.65))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                    context.setBlendMode(.destinationIn)
                    let feather = min(rect.width * 0.45, size * 0.22)
                    let front = rect.minX - feather + (rect.width + 2 * feather) * state.reveal
                    context.drawLinearGradient(Self.wipeGradient,
                        start: CGPoint(x: front - feather, y: 0), end: CGPoint(x: front + feather, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.endTransparencyLayer()
                }
            }
            context.restoreGState()
        }
    }

    /// 二改：QQ 音乐播放页歌词页走的是 GL 引擎
    /// `com.lyricengine.ui.gl.k` + `r/z/z.glsl` / `r/z/y.glsl`，
    /// 播放器页（PlayerMultiLineLyricViewDelegate）实际提交的 gl.l 参数：
    /// highlightColor = 默认皮肤高亮色 #00CC70（skin_highlight_color），
    /// defaultColor = 默认文字色 #FFFFFF + alpha 178，
    /// glowColor = 默认文字色 #FFFFFF，glowWidth = 2.0，
    /// introMinScaleY = 0.9、liftAmount = 0.07、playedScale = 1.0、
    /// liftPreludeMs = 200、liftMinMs = 1000、liftDurationFactor = 1.4。
    private mutating func computeQQLayout(bounds: CGRect, scale: CGFloat) {
        guard !tiles.isEmpty, let image = qqFullImage else {
            qqScene = nil
            qqLineBounds = .null
            return
        }
        let inputs = tiles.map {
            QQLyricScene.WordInput(rect: $0.rect, start: $0.qqWordStart,
                                   end: $0.qqWordEnd, order: $0.order)
        }
        qqScene = QQLyricScene(tiles: inputs, image: image, bounds: bounds, scale: scale)
        guard let scene = qqScene else {
            qqLineBounds = .null
            return
        }
        var unionRect = CGRect.null
        for tile in tiles { unionRect = unionRect.union(tile.rect) }
        qqLineBounds = unionRect
        qqLineStart = scene.firstStart
        qqLineEnd = inputs.map(\.end).max() ?? qqLineStart
        qqLineAnimDuration = max(0.2, scene.totalAnimationEnd)
    }

    private func qqPalette() -> QQLyricScene.Palette {
        // QQ 21.0.7「轻盈」新版配色：按封面主色相选择 ok.calculateColors 的
        // 固定色板。深色文字恒为白色，高亮色随封面变化（蓝封面 #368AFF、
        // 绿封面 #00FF2E 等），不再固定为旧默认皮肤绿色 #00CC70。
        let palette = QQNewStylePalette.palette(tint: qqTint, light: qqLightEnabled)
        // 轻盈 GL：当前行未唱色 = 封面前景魔幻色（浅色 alpha 140/255≈0.55，
        // 深色模式文字恒为白色 alpha 0.30 / 76）。不再直接用 ok 色板的
        // lightTextColor（那是非当前行文字色，误用会让未唱字变成不透明深橄榄绿）。
        let defaultAlpha: Float = qqLightEnabled ? 0.55 : 0.30
        let highlight: (r: Float, g: Float, b: Float, a: Float) =
            (r: Float(palette.highlight.r), g: Float(palette.highlight.g),
             b: Float(palette.highlight.b), a: 1)
        var defaultRGB: (r: Float, g: Float, b: Float) =
            (Float(palette.text.r), Float(palette.text.g), Float(palette.text.b))
        if qqLightEnabled, let tint = qqTint {
            defaultRGB = (Float(tint.r), Float(tint.g), Float(tint.b))
        }
        let defaultColor: (r: Float, g: Float, b: Float, a: Float) =
            (r: defaultRGB.r, g: defaultRGB.g, b: defaultRGB.b, a: defaultAlpha)
        // 浅色光团用 ok.a 的 glowColorLight（亮黄/亮橙），深色沿用纯白。
        let glowRGB = qqLightEnabled ? palette.glow : palette.text
        let glow: (r: Float, g: Float, b: Float, a: Float) =
            (r: Float(glowRGB.r), g: Float(glowRGB.g),
             b: Float(glowRGB.b), a: 1)
        return QQLyricScene.Palette(highlight: highlight, defaultColor: defaultColor, glow: glow)
    }

    private static func rgbComponents(_ color: PlatformColor) -> (Float, Float, Float) {
        #if os(iOS)
        let cg = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).cgColor
        #else
        let cg = color.usingColorSpace(.sRGB)?.cgColor ?? color.cgColor
        #endif
        let converted = cg.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil) ?? cg
        guard let comps = converted.components, !comps.isEmpty else { return (1, 1, 1) }
        if comps.count >= 3 {
            return (Float(comps[0]), Float(comps[1]), Float(comps[2]))
        }
        let gray = Float(comps[0])
        return (gray, gray, gray)
    }

    /// 二改：逐像素执行 QQ GL 片段着色器（球体纵向压缩、硬切高亮、
    /// 白色发光带），再加上顶点着色器的逐字抬升。
    private func drawQQLine(context: CGContext, at time: TimeInterval, reduced: Bool) {
        guard let scene = qqScene,
              let rendered = scene.render(at: time, nextSentenceStart: qqNextLineStart,
                                          palette: qqPalette(), reduced: reduced) else { return }
        context.draw(rendered.image, in: rendered.rect)
    }

    // MARK: - 二改：流光渐变色板

    private struct AuroraColor {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
    }

    /// 柔和的暖白 / 樱粉 / 薰衣草紫 / 冰蓝 / 暖金 循环色板，在深色背景上保持足够可读性。
    private static let auroraPalette: [AuroraColor] = [
        AuroraColor(r: 1.00, g: 1.00, b: 1.00),
        AuroraColor(r: 1.00, g: 0.86, b: 0.92),
        AuroraColor(r: 0.87, g: 0.84, b: 1.00),
        AuroraColor(r: 0.80, g: 0.94, b: 1.00),
        AuroraColor(r: 1.00, g: 0.97, b: 0.88),
        AuroraColor(r: 1.00, g: 0.90, b: 0.96),
    ]

    /// 按播放时间生成沿整行横向缓慢流动的柔和渐变。
    private static func auroraGradient(at time: TimeInterval) -> CGGradient? {
        let palette = auroraPalette
        let count = palette.count
        let phase = (time * 0.14).truncatingRemainder(dividingBy: 1)
        let steps = 12
        let space = CGColorSpaceCreateDeviceRGB()
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for step in 0...steps {
            let u = Double(step) / Double(steps)
            let sample = ((u + phase).truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1)
            let scaled = sample * Double(count)
            let index = Int(floor(scaled)) % count
            let fraction = CGFloat(scaled - floor(scaled))
            let a = palette[index]
            let b = palette[(index + 1) % count]
            if let color = CGColor(colorSpace: space, components: [
                a.r + (b.r - a.r) * fraction,
                a.g + (b.g - a.g) * fraction,
                a.b + (b.b - a.b) * fraction,
                1,
            ]) {
                colors.append(color)
                locations.append(CGFloat(u))
            }
        }
        guard colors.count == locations.count, colors.count > 1 else { return nil }
        return CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)
    }

    
    private static let wipeGradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(),
        colors: [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray,
        locations: [0, 1])!

    private mutating func makeTiles(_ string: NSAttributedString, bounds: CGRect, scale: CGFloat) -> [Tile] {
        let width = bounds.width
        let plainFitted = RubyAttributedString.fittedSize(string, width: width)
        let rubyFitted = rubyLayer.map { RubyAttributedString.fittedSize($0, width: width) }
        let height = max(bounds.height, max(ceil(plainFitted.height), ceil(rubyFitted?.height ?? 0)))
        guard width.isFinite, height.isFinite, width < 8192, height < 16384,
              let bitmap = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.textMatrix = .identity
        // Without the annotation the first line reports a shorter ascent, and
        // Core Text would pin it to the top of the box — lifting every glyph by
        // the height the reading occupied. Push the plain line back down by
        // exactly that difference so the tiles land on the readings.
        let shift = rubyFitted.map { max(0, ceil($0.height - plainFitted.height)) } ?? 0
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0),
            CGPath(rect: CGRect(x: 0, y: -shift, width: width, height: height), transform: nil), nil)
        CTFrameDraw(frame, bitmap)
        guard let image = bitmap.makeImage() else { return [] }
        qqFullImage = image
        // The readings of the whole line, drawn once. Their base glyphs are
        // transparent, so this layer holds nothing but the annotations.
        rubyOverlay = nil
        if let rubyLayer,
           let rubyBitmap = CGContext(data: nil, width: Int(ceil(width * scale)),
                height: Int(ceil(height * scale)), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            rubyBitmap.scaleBy(x: scale, y: scale)
            rubyBitmap.textMatrix = .identity
            let rubyFramesetter = CTFramesetterCreateWithAttributedString(rubyLayer)
            let rubyFrame = CTFramesetterCreateFrame(rubyFramesetter, CFRangeMake(0, 0),
                CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil), nil)
            CTFrameDraw(rubyFrame, rubyBitmap)
            if let rubyImage = rubyBitmap.makeImage() {
                rubyOverlay = (rubyImage, CGRect(x: bounds.minX, y: bounds.maxY - height,
                                                 width: width, height: height))
            }
        }
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var characterRanges: [NSRange] = []
        var offset = 0
        for character in string.string {
            let length = String(character).utf16.count
            characterRanges.append(NSRange(location: offset, length: length))
            offset += length
        }
        var result: [Tile] = []
        var top = height
        for (index, line) in lines.enumerated() {
            let origin = origins[index]
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = index == lines.count - 1 ? 0 : max(0, origin.y - descent - 1)
            let lineRange = CTLineGetStringRange(line)
            let nsLine = NSRange(location: lineRange.location, length: lineRange.length)
            for range in ranges {
                let intersection = NSIntersectionRange(range, nsLine)
                guard intersection.length > 0,
                      !(string.string as NSString).substring(with: intersection).allSatisfy(\.isWhitespace) else { continue }
                let first = CTLineGetOffsetForStringIndex(line, intersection.location, nil) + origin.x
                let last = CTLineGetOffsetForStringIndex(line, NSMaxRange(intersection), nil) + origin.x
                let left = max(0, floor(min(first, last) * scale))
                let right = min(CGFloat(image.width), ceil(max(first, last) * scale))
                let crop = CGRect(x: left, y: floor((height - top) * scale),
                                  width: right - left, height: ceil((top - bottom) * scale))
                guard crop.width > 0, crop.height > 0, let piece = image.cropping(to: crop) else { continue }
                let indices = characterRanges.indices.filter {
                    NSIntersectionRange(characterRanges[$0], intersection).length > 0
                }
                let times = indices.compactMap { $0 < timing.count ? timing[$0] : nil }
                result.append(Tile(image: piece,
                    rect: CGRect(x: bounds.minX + crop.minX / scale, y: bounds.maxY - crop.maxY / scale,
                                 width: crop.width / scale, height: crop.height / scale),
                    timings: times, order: indices.first ?? (result.count)))
            }
            top = bottom
        }
        return result
    }
}

/// Timing is absolute: pause and seek never leave an independent animation running.
enum KaraokeGlyphVisualState {
    struct State {
        let reveal: Double
        let lift: Double
        let emphasis: Double
        let glow: Double
    }

    static func state(timing: LyricTimingTextAttribute, at time: TimeInterval) -> State {
        guard !timing.isWhitespace else { return State(reveal: time >= timing.startTime ? 1 : 0, lift: 0, emphasis: 0, glow: 0) }
        let reveal = LyricHighlightRevealProgress.progress(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        let progress = min(1, max(0, (time - timing.startTime) / max(0.001, timing.endTime - timing.startTime + 0.32)))
        let lift = progress * progress * (3 - 2 * progress)
        let emphasis = LyricLongToneEmphasis.state(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        let attack = min(1, max(0, (time - timing.startTime) / 0.12))
        let tail = min(1, max(0, 1 - (time - timing.endTime) / 0.55))
        return State(reveal: reveal, lift: lift,
                     emphasis: emphasis.envelope * emphasis.expansionAmount,
                     glow: max(emphasis.envelope * emphasis.glowAmount, attack * tail * 0.48))
    }
}
