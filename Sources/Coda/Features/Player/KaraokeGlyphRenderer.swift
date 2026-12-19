import CoreText
import Foundation
import SwiftUI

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

        /// 二改：QQ 音乐「轻盈」三态——未唱（压暗待唱）、当前字（亮白）、
        /// 已唱（暖橙）。颜色只在音节边界整字切换，不在一颗字内做扫光。
        enum QQKind: Int {
            case unsung = 0
            case current = 1
            case sung = 2
        }

        /// 二改：QQ 音乐新版歌词视图（LineFeedAnimationLyricView）的实测参数。
        /// 1) 行动画：每颗字从被激活起用 420ms 的 cubic-bezier(0.3, 0.98, 1, 1)
        ///    从普通字号过渡到高亮字号（实测终态约 1.06 倍、上浮约 0.03em），
        ///    不再在音节边界瞬间跳大。
        /// 2) 整行波纹：行首开始以约 0.078 秒/字向右传播一次纵向压缩回弹，
        ///    每字从自身激活时刻起 0.86 秒内压到约 76% 再回到 100%，
        ///    底边基线跟随高亮上浮；覆盖整句（含尚未唱到的字）。
        func qqState(at time: TimeInterval, reduced: Bool,
                     waveAnchor: TimeInterval) -> (kind: QQKind, scaleX: CGFloat, scaleY: CGFloat, lift: CGFloat) {
            let start = timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? 0
            let end = max(timings.map { max($0.endTime, $0.syllableEndTime, $0.wordEndTime) }.max() ?? start, start + 0.08)
            let kind: QQKind
            if time < start {
                kind = .unsung
            } else if time < end {
                kind = .current
            } else {
                kind = .sung
            }
            // 与 QQ 音乐 LineFeedAnimationLyricView 的 mAnimationInterpolator 一致：
            // PathInterpolatorCompat.create(0.3f, 0.98f, 1.0f, 1.0f)，时长 420ms。
            let elapsed = time - start
            let progress: CGFloat
            if elapsed <= 0 {
                progress = 0
            } else if elapsed >= 0.42 {
                progress = 1
            } else {
                progress = CGFloat(Self.qqCurve(elapsed / 0.42))
            }
            let baseScale: CGFloat = 1 + 0.06 * progress
            let lift: CGFloat = 0.03 * progress
            var waveY: CGFloat = 1
            if !reduced {
                let localStart = waveAnchor + Double(order) * 0.078
                let p = time - localStart
                if p > 0, p < 0.86 {
                    let envelope = sin(Double.pi * p / 0.86)
                    waveY = CGFloat(1 - 0.24 * envelope * envelope)
                }
            }
            return (kind, baseScale, baseScale * waveY, lift)
        }

        /// cubic-bezier(0.3, 0.98, 1, 1)：输入时间进度，输出与 QQ 音乐
        /// PathInterpolatorCompat 相同的插值进度。
        private static func qqCurve(_ x: Double) -> Double {
            let x1 = 0.3, y1 = 0.98, x2 = 1.0, y2 = 1.0
            var lo = 0.0, hi = 1.0, t = x
            for _ in 0..<24 {
                let bx = 3 * (1 - t) * (1 - t) * t * x1 + 3 * (1 - t) * t * t * x2 + t * t * t
                if bx < x { lo = t } else { hi = t }
                t = (lo + hi) * 0.5
            }
            return 3 * (1 - t) * (1 - t) * t * y1 + 3 * (1 - t) * t * t * y2 + t * t * t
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
        let phases = tiles.map { tile in
            if qqEnabled {
                let q = tile.qqState(at: time, reduced: reduced, waveAnchor: qqWaveAnchor)
                return SIMD4<Int16>([Double(q.kind.rawValue), Double(q.scaleX), Double(q.scaleY), Double(q.lift)]
                    .map { Int16(($0 * 256).rounded()) })
            }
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
        }
        if let rubyOverlay {
            context.draw(rubyOverlay.image, in: rubyOverlay.rect)
        }
        guard !tiles.isEmpty else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        let reduced = Platform.isReduceMotionEnabled
        let clip = context.boundingBoxOfClipPath
        let auroraGradient = auroraEnabled ? Self.auroraGradient(at: time) : nil
        let qqGradient = qqEnabled ? Self.qqGradient(light: qqLightEnabled, tint: qqTint) : nil
        let auroraStart = CGPoint(x: bounds.minX - size * 0.35, y: bounds.midY)
        let auroraEnd = CGPoint(x: bounds.maxX + size * 0.35, y: bounds.midY)
        for tile in tiles where paintedRect(tile).intersects(clip) {
            // 二改：QQ 音乐「轻盈」原版效果——整字三色切换 + 整句传播的压扁回弹波纹。
            if let qqGradient {
                context.saveGState()
                drawQQGlyph(tile, context: context, at: time, reduced: reduced,
                            gradient: qqGradient, tileScale: tileScale)
                context.restoreGState()
                continue
            }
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

    /// 二改：画一颗 QQ「轻盈」字。未唱压暗、当前亮白、已唱暖橙；
    /// 缩放以字块底部为锚点（对应视频里底边不动的压扁回弹）。
    private func drawQQGlyph(_ tile: Tile, context: CGContext, at time: TimeInterval,
                             reduced: Bool, gradient: CGGradient, tileScale: CGFloat) {
        let q = tile.qqState(at: time, reduced: reduced, waveAnchor: qqWaveAnchor)
        let lift = q.lift * size
        #if os(iOS)
        // iOS 的绘制上下文已翻成 y 向下：字块 maxY 是底边，向上是 -y。
        context.translateBy(x: tile.rect.midX, y: tile.rect.maxY - lift)
        context.scaleBy(x: q.scaleX, y: q.scaleY)
        let rect = CGRect(x: -tile.rect.width / 2, y: -tile.rect.height,
                          width: tile.rect.width, height: tile.rect.height)
        #else
        // macOS 上下文 y 向上：字块 minY 是底边，向上是 +y。
        context.translateBy(x: tile.rect.midX, y: tile.rect.minY + lift)
        context.scaleBy(x: q.scaleX, y: q.scaleY)
        let rect = CGRect(x: -tile.rect.width / 2, y: 0,
                          width: tile.rect.width, height: tile.rect.height)
        #endif
        switch q.kind {
        case .unsung:
            context.setAlpha(qqLightEnabled ? 0.34 : 0.36)
            context.draw(tile.image, in: rect)
        case .current:
            // 当前字亮白阶段带 QQ 音乐的柔光：在字后叠一层模糊白色轮廓。
            if let glow = tile.glow.glow(for: tile, blur: size * 0.22, scale: tileScale) {
                #if os(iOS)
                let glowRect = CGRect(
                    x: glow.rect.minX - tile.rect.minX - tile.rect.width / 2,
                    y: glow.rect.minY - tile.rect.minY - tile.rect.height,
                    width: glow.rect.width, height: glow.rect.height)
                #else
                let glowRect = CGRect(
                    x: glow.rect.minX - tile.rect.minX - tile.rect.width / 2,
                    y: glow.rect.minY - tile.rect.minY,
                    width: glow.rect.width, height: glow.rect.height)
                #endif
                context.setAlpha(0.82)
                context.draw(glow.image, in: glowRect)
            }
            context.setAlpha(1)
            context.draw(tile.image, in: rect)
        case .sung:
            context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
            context.setAlpha(1)
            context.draw(tile.image, in: rect)
            context.setBlendMode(.sourceIn)
            context.drawLinearGradient(gradient,
                start: CGPoint(x: rect.minX, y: rect.midY), end: CGPoint(x: rect.maxX, y: rect.midY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            context.setBlendMode(.normal)
            context.endTransparencyLayer()
        }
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

    /// 二改：QQ 音乐「轻盈」当前行使用跟随专辑封面的强调色渐变。
    /// 深色：强调色提亮并混入少量白；浅色：强调色加深，保证浅底可读。
    private static func qqGradient(light: Bool, tint: LyricTintRGB?) -> CGGradient? {
        let space = CGColorSpaceCreateDeviceRGB()
        func clamp(_ v: CGFloat) -> CGFloat { min(1, max(0, v)) }
        // 参考视频逐帧取色：已唱字是明亮的暖橙（核心接近 #FFA52B）。
        let r: CGFloat = 0.97, g: CGFloat = 0.62, b: CGFloat = 0.16
        let luma = 0.299 * r + 0.587 * g + 0.114 * b
        // 原版「轻盈」已唱字是均匀的单一强调色（视频里为暖橙），不是流光彩虹渐变。
        let target: CGFloat = light ? 0.48 : 0.70
        let scale = luma > 0.01 ? target / luma : 1
        let rr = clamp(r * scale), gg = clamp(g * scale), bb = clamp(b * scale)
        let stops: [(CGFloat, CGFloat, CGFloat)] = [(rr, gg, bb), (rr, gg, bb), (rr, gg, bb), (rr, gg, bb)]
        let colors = stops.compactMap {
            CGColor(colorSpace: space, components: [$0.0, $0.1, $0.2, 1])
        }
        guard colors.count == 4 else { return nil }
        let locations: [CGFloat] = [0, 0.40, 0.72, 1]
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
