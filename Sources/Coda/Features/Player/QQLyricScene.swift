import CoreGraphics
import Foundation

/// Exact CPU port of QQ Music 21.0.7 `com.lyricengine.ui.gl.k` +
/// `r/z/z.glsl` + `r/z/y.glsl` (the GL engine used by the default lyric page).
///
/// The scene keeps the Core Text glyph bitmap as an alpha texture. Every frame
/// evaluates the original fragment shader in source-texture coordinates
/// (including the line ball's vertical resampling, hard highlight edge and
/// three-stop glow band), then applies the original vertex shader's per-word
/// lift as a sub-pixel translation into the output bitmap.
final class QQLyricScene {
    struct WordInput {
        let rect: CGRect
        let start: TimeInterval
        let end: TimeInterval
        let order: Int
    }

    struct Palette {
        let highlight: (r: Float, g: Float, b: Float, a: Float)
        let defaultColor: (r: Float, g: Float, b: Float, a: Float)
        let glow: (r: Float, g: Float, b: Float, a: Float)
    }

    private struct Word {
        let x0: Float
        let x1: Float
        let yTop: Float
        let yBottom: Float
        let start: TimeInterval
        let end: TimeInterval
    }

    private struct Row {
        let top: Float
        let bottom: Float
        let left: Float
        let right: Float
        let words: [Word]
        let start: TimeInterval
        let end: TimeInterval
        let firstWordTop: Float
        let firstWordBottom: Float
    }

    private struct RowTiming {
        let duration: TimeInterval
        let offset: TimeInterval
    }

    private let width: Int
    private let height: Int
    private let scale: CGFloat
    private let anchorMinX: CGFloat
    private let anchorMaxY: CGFloat
    private let alpha: [UInt8]
    private let rows: [Row]
    private let timings: [RowTiming]
    private let lineHeight: Float
    private let firstWordStart: TimeInterval
    private let sourceImageSize: CGSize
    private let sourceHeightPoints: CGFloat
    private let totalAnimDuration: TimeInterval

    private var frameAppliedPos: TimeInterval?
    private var lastRenderTime: TimeInterval?

    // QQ PlayerMultiLineLyricViewDelegate / gl.l values for the default page.
    private static let liftPrelude: TimeInterval = 0.200
    private static let liftMinDuration: TimeInterval = 1.000
    private static let liftDurationFactor: TimeInterval = 1.4
    private static let liftAmount: Float = 0.07
    private static let playedScale: Float = 1.0
    private static let ballMinScaleY: Float = 0.9
    private static let glowWidthFactor: Float = 2.0
    private static let glowIntensity: Float = 1.0
    private static let flagMinDuration: TimeInterval = 0.400
    private static let flagMaxDuration: TimeInterval = 1.200
    private static let shortLineWordThreshold = 2

    init?(tiles: [WordInput], image: CGImage, bounds: CGRect, scale: CGFloat) {
        guard !tiles.isEmpty, bounds.width > 0, bounds.height > 0, scale > 0,
              image.width > 0, image.height > 0,
              let provider = image.dataProvider, let data = provider.data,
              let bytes = CFDataGetBytePtr(data) else { return nil }
        let w = image.width
        let h = image.height
        let bytesPerPixel = max(1, image.bitsPerPixel / 8)
        let alphaIndex: Int
        switch image.alphaInfo {
        case .premultipliedFirst, .first, .noneSkipFirst:
            alphaIndex = 0
        default:
            alphaIndex = min(bytesPerPixel - 1, 3)
        }
        var mask = [UInt8](repeating: 0, count: w * h)
        let bpr = image.bytesPerRow
        let len = CFDataGetLength(data)
        guard bpr > 0, bytesPerPixel <= bpr else { return nil }
        mask.withUnsafeMutableBufferPointer { out in
            guard let dst = out.baseAddress else { return }
            var row = 0
            while row < h {
                let srcRow = bytes.advanced(by: row * bpr)
                let dstRow = dst.advanced(by: row * w)
                var col = 0
                while col < w {
                    let offset = col * bytesPerPixel + alphaIndex
                    if offset < bpr && (row * bpr + offset) < len {
                        dstRow[col] = srcRow[offset]
                    }
                    col += 1
                }
                row += 1
            }
        }

        struct MeasuredWord {
            let x0: Float
            let x1: Float
            let yTop: Float
            let yBottom: Float
            let start: TimeInterval
            let end: TimeInterval
            let order: Int
            let userMinY: CGFloat
        }
        let measured: [MeasuredWord] = tiles.compactMap { tile in
            let x0 = Float((tile.rect.minX - bounds.minX) * scale)
            let x1 = Float((tile.rect.maxX - bounds.minX) * scale)
            let yTop = Float((bounds.maxY - tile.rect.maxY) * scale)
            let yBottom = Float((bounds.maxY - tile.rect.minY) * scale)
            guard x1 > x0, yBottom > yTop else { return nil }
            return MeasuredWord(
                x0: min(max(0, x0), Float(w)), x1: min(max(0, x1), Float(w)),
                yTop: min(max(0, yTop), Float(h)), yBottom: min(max(0, yBottom), Float(h)),
                start: tile.start, end: max(tile.start, tile.end), order: tile.order,
                userMinY: tile.rect.minY)
        }
        guard !measured.isEmpty else { return nil }

        // Group automatically wrapped visual lines. Glyph tiles of one visual
        // line share the same Core Text line origin.
        let sorted = measured.sorted { $0.userMinY > $1.userMinY }
        var groups: [[MeasuredWord]] = []
        for word in sorted {
            if let last = groups.last, let anchor = last.first,
               abs(anchor.userMinY - word.userMinY) < 1 {
                groups[groups.count - 1].append(word)
            } else {
                groups.append([word])
            }
        }
        var builtRows: [Row] = []
        for group in groups {
            let ordered = group.sorted { $0.x0 < $1.x0 }
            guard let first = ordered.first else { continue }
            var left = first.x0
            var right = first.x1
            var top = first.yTop
            var bottom = first.yBottom
            for item in ordered.dropFirst() {
                left = min(left, item.x0)
                right = max(right, item.x1)
                top = min(top, item.yTop)
                bottom = max(bottom, item.yBottom)
            }
            let words = ordered.map {
                Word(x0: $0.x0, x1: $0.x1, yTop: $0.yTop, yBottom: $0.yBottom,
                     start: $0.start, end: $0.end)
            }
            builtRows.append(Row(
                top: top, bottom: bottom, left: left, right: right, words: words,
                start: words.map(\.start).min() ?? 0,
                end: words.map(\.end).max() ?? 0,
                firstWordTop: words[0].yTop, firstWordBottom: words[0].yBottom))
        }
        guard !builtRows.isEmpty else { return nil }

        let firstHeight = max(1, builtRows[0].bottom - builtRows[0].top)
        var computedTimings: [RowTiming] = []
        var offset: TimeInterval = 0
        let minFlag = max(0.05, Self.flagMinDuration)
        let maxFlag = max(minFlag, Self.flagMaxDuration)
        for row in builtRows {
            let wordCount = row.words.count
            let lineDuration = row.end - row.start
            let animDuration: TimeInterval
            if wordCount == 0 {
                animDuration = 0
            } else if wordCount <= Self.shortLineWordThreshold ||
                        (lineDuration > 0 && lineDuration < minFlag) {
                animDuration = max(minFlag / 2, lineDuration)
            } else if lineDuration > 0 {
                animDuration = max(minFlag, min(maxFlag, lineDuration))
            } else {
                let widthUv = Double((row.right - row.left) / Float(w))
                animDuration = minFlag + widthUv * (maxFlag - minFlag)
            }
            computedTimings.append(RowTiming(duration: animDuration, offset: offset))
            offset += animDuration
        }

        self.width = w
        self.height = h
        self.scale = scale
        self.anchorMinX = bounds.minX
        self.anchorMaxY = bounds.maxY
        self.alpha = mask
        self.rows = builtRows
        self.timings = computedTimings
        self.lineHeight = firstHeight
        self.firstWordStart = builtRows.map(\.start).min() ?? 0
        self.sourceImageSize = CGSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        self.sourceHeightPoints = CGFloat(h) / scale
        self.totalAnimDuration = offset
    }

    var totalAnimationEnd: TimeInterval {
        (timings.map { $0.offset + $0.duration }.max() ?? 0)
    }

    var firstStart: TimeInterval { firstWordStart }

    /// Renders one frame with QQ's frame-level
    /// `nextSentenceStartTimeMs - t <= 100ms` early-complete rule and returns
    /// the image plus its destination rect in the Core Graphics coordinate
    /// space of `bounds` passed at init.
    func render(at time: TimeInterval, nextSentenceStart: TimeInterval?, palette: Palette,
                reduced: Bool) -> (image: CGImage, rect: CGRect)? {
        // QQ 的 mFrameAppliedPos 在 seek/跳转后由新上传的帧重新建立；时间
        // 大幅回退或跳变时同步重置，避免球体扫过停在旧相位。
        if let last = lastRenderTime, abs(time - last) > 0.75 {
            frameAppliedPos = nil
        }
        lastRenderTime = time
        if frameAppliedPos == nil {
            frameAppliedPos = max(time, firstWordStart)
        }
        let origin = frameAppliedPos ?? max(time, firstWordStart)
        let forceComplete = nextSentenceStart.map { $0 - time <= 0.1 } ?? false
        return renderInternal(at: time, origin: origin, forceComplete: forceComplete, palette: palette, reduced: reduced)
    }

    private func easeOutCubic(_ value: Float) -> Float {
        let inv = 1 - value
        return 1 - inv * inv * inv
    }

    private func smoothstep(_ value: Float) -> Float {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func renderInternal(at time: TimeInterval, origin: TimeInterval, forceComplete: Bool,
                                palette: Palette, reduced: Bool) -> (image: CGImage, rect: CGRect)? {
        let w = width
        let h = height
        let pad = Int(ceil(Double(lineHeight) * 0.09)) + 3
        let outH = h + pad * 2
        guard w > 0, outH > 0, w < 8192, outH < 16384 else { return nil }
        var output = Data(count: w * outH * 4)
        let srcAlpha = alpha
        let lineHeightF = lineHeight
        let playedScale = Self.playedScale
        let liftAmount = Self.liftAmount
        let glowWidth = Self.glowWidthFactor * lineHeightF
        let glowEnabled = Self.glowIntensity > 0.01 && glowWidth > 0.0001
        let defR = palette.defaultColor.r
        let defG = palette.defaultColor.g
        let defB = palette.defaultColor.b
        let defA = palette.defaultColor.a
        let hiR = palette.highlight.r
        let hiG = palette.highlight.g
        let hiB = palette.highlight.b
        let hiA = palette.highlight.a
        let glowR = palette.glow.r
        let glowG = palette.glow.g
        let glowB = palette.glow.b
        let glowA = palette.glow.a

        // Frame-level per-row ball and played-edge state.
        var rowBallActive = [Bool](repeating: false, count: rows.count)
        var rowBallX = [Float](repeating: 0, count: rows.count)
        var rowPlayedX = [Float](repeating: -1, count: rows.count)
        var rowMaskX = [Float](repeating: -1, count: rows.count)

        for (rowIndex, row) in rows.enumerated() {
            let timing = timings[rowIndex]
            if !reduced, timing.duration > 0.0001 {
                let elapsed = time - origin - timing.offset
                if elapsed >= 0 {
                    let raw = Float(elapsed / timing.duration)
                    if raw < 1 {
                        let progress = min(max(raw, 0), 1)
                        let radius = max((row.right - row.left) * 0.5, lineHeightF * 1.2)
                        rowBallActive[rowIndex] = true
                        rowBallX[rowIndex] = row.left - radius + ((row.right - row.left) + radius * 2) * progress
                    }
                }
            }
            var allComplete = true
            var hasPartial = false
            var partialMax: Float = -1
            var partialX: Float = 0
            var completedMaxX: Float = -1
            var hasCompleted = false
            for word in row.words {
                let p: Float
                if forceComplete {
                    p = 1
                } else if time <= word.start {
                    p = 0
                } else if time >= word.end {
                    p = 1
                } else {
                    p = Float((time - word.start) / max(0.001, word.end - word.start))
                }
                if p < 1 { allComplete = false }
                if p > 0 && p < 1 {
                    hasPartial = true
                    if p > partialMax {
                        partialMax = p
                        partialX = word.x0 + (word.x1 - word.x0) * p
                    }
                } else if p >= 1 {
                    hasCompleted = true
                    completedMaxX = max(completedMaxX, word.x1)
                }
            }
            if allComplete {
                rowPlayedX[rowIndex] = -1
            } else if hasPartial {
                rowPlayedX[rowIndex] = max(partialX, completedMaxX)
            } else if hasCompleted {
                rowPlayedX[rowIndex] = completedMaxX
            }
            rowMaskX[rowIndex] = allComplete ? row.right : rowPlayedX[rowIndex]
        }

        srcAlpha.withUnsafeBufferPointer { alphaBuf in
            output.withUnsafeMutableBytes { rawOut in
                guard let aPtr = alphaBuf.baseAddress,
                      let oPtr = rawOut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for (rowIndex, row) in rows.enumerated() {
                    let ballActive = rowBallActive[rowIndex]
                    let ballX = rowBallX[rowIndex]
                    let ballY = row.bottom
                    let radius = max((row.right - row.left) * 0.5, lineHeightF * 1.2)
                    let playedX = rowPlayedX[rowIndex]
                    let maskX = rowMaskX[rowIndex]
                    let canGlow = glowEnabled && playedX >= 0
                    let glowStart = playedX - 0.82 * glowWidth
                    let glowEnd = playedX + 0.18 * glowWidth
                    let lineMinX = row.left - 0.001 * Float(w)
                    let lineMaxX = row.right + 0.001 * Float(w)
                    let lineMinY = row.firstWordTop
                    let lineMaxY = row.firstWordBottom

                    for word in row.words {
                        let start = word.start
                        let end = word.end
                        let liftProgress: Float
                        let lift: Float
                        if reduced {
                            liftProgress = 0
                            lift = 0
                        } else {
                            let total = max(Self.liftMinDuration, (end - start) * Self.liftDurationFactor)
                            let elapsed = time - (start - Self.liftPrelude)
                            if elapsed <= 0 {
                                liftProgress = 0
                            } else if elapsed >= total {
                                liftProgress = 1
                            } else {
                                liftProgress = easeOutCubic(Float(elapsed / total))
                            }
                            lift = liftAmount * lineHeightF * liftProgress
                        }
                        // playedScale is 1.0 on the QQ player page. Keep the
                        // general formula from z.glsl for future style edits.
                        let effectiveScale = 1 + (playedScale - 1) * liftProgress
                        let wordCenterY = (word.yTop + word.yBottom) * 0.5

                        let xBegin = max(0, Int(floor(Double(word.x0))))
                        let xEnd = min(w, Int(ceil(Double(word.x1))))
                        let yBegin = max(-pad, Int(floor(Double(word.yTop - lift))))
                        let yEnd = min(h + pad, Int(ceil(Double(word.yBottom - lift))))
                        guard xBegin < xEnd, yBegin < yEnd else { continue }

                        var oy = yBegin
                        while oy < yEnd {
                            let outCenterY = Float(oy) + 0.5
                            // Inverse of z.glsl's vertex transform:
                            // outY = center + (sourceY - center) * playedScale - lift
                            // (top-down coordinates: positive lift moves up).
                            let sourceY = wordCenterY + (outCenterY + lift - wordCenterY) / effectiveScale
                            if sourceY < word.yTop || sourceY > word.yBottom {
                                oy += 1
                                continue
                            }
                            let outRow = pad + oy
                            guard outRow >= 0, outRow < outH else { oy += 1; continue }
                            let dstRow = oPtr.advanced(by: outRow * w * 4)
                            // 非球体区域整行采样参数一致，提前算好 Y 权重。
                            let baseFy = sourceY - 0.5
                            let baseIy = Int(floor(baseFy))
                            let baseTy = baseFy - Float(baseIy)
                            let baseY0 = min(max(baseIy, 0), h - 1)
                            let baseY1 = min(max(baseIy + 1, 0), h - 1)
                            let baseRow0 = aPtr.advanced(by: baseY0 * w)
                            let baseRow1 = aPtr.advanced(by: baseY1 * w)
                            let r2 = radius * radius
                            let invRadius = 1 / max(radius, 0.000001)
                            var ox = xBegin
                            while ox < xEnd {
                                let px = Float(ox) + 0.5
                                if px < word.x0 || px > word.x1 {
                                    ox += 1
                                    continue
                                }

                                // y.glsl: ball region + vertical resampling.
                                var ballResampled = false
                                var sampleY = sourceY
                                if ballActive {
                                    let dx = px - ballX
                                    let dy = sourceY - ballY
                                    let dist2 = dx * dx + dy * dy
                                    if dist2 < r2 {
                                        let normDist = dist2.squareRoot() * invRadius
                                        let t = 1 - min(max(normDist, 0), 1)
                                        let intensity = t * t * (3 - 2 * t)
                                        if intensity > 0.02 {
                                            let relative = row.bottom - sampleY
                                            let denom = max(1 - (1 - Self.ballMinScaleY) * intensity, 0.01)
                                            sampleY = row.bottom - relative / denom
                                            let clampMin = row.top
                                            var clampMax = row.bottom
                                            if rowIndex < rows.count - 1 {
                                                clampMax = max(clampMin, row.bottom - 1)
                                            }
                                            sampleY = min(max(sampleY, clampMin), clampMax)
                                            ballResampled = true
                                        }
                                    }
                                }

                                let glyph: Float
                                if ballResampled {
                                    glyph = Self.bilinearAlpha(aPtr, w: w, h: h, x: px, y: sampleY)
                                } else {
                                    let fx = px - 0.5
                                    let ix = Int(floor(fx))
                                    let tx = fx - Float(ix)
                                    let x0 = min(max(ix, 0), w - 1)
                                    let x1 = min(max(ix + 1, 0), w - 1)
                                    let a00 = Int(baseRow0[x0])
                                    let a01 = Int(baseRow0[x1])
                                    let a10 = Int(baseRow1[x0])
                                    let a11 = Int(baseRow1[x1])
                                    // 透明像素直接跳过，避免无意义的浮点采样与着色计算。
                                    if (a00 | a01 | a10 | a11) == 0 {
                                        ox += 1
                                        continue
                                    }
                                    let top = Float(a00) + Float(a01 - a00) * tx
                                    let bottom = Float(a10) + Float(a11 - a10) * tx
                                    glyph = (top + (bottom - top) * baseTy) * (1.0 / 255.0)
                                }
                                if glyph <= 0.0001 {
                                    ox += 1
                                    continue
                                }

                                let mask: Float = (maskX >= 0 && px <= maskX) ? 1 : 0
                                var r = defR + (hiR - defR) * mask
                                var g = defG + (hiG - defG) * mask
                                var b = defB + (hiB - defB) * mask
                                let a = defA + (hiA - defA) * mask
                                var finalAlpha = glyph * a

                                // y.glsl: three-stop glow band replaces color.
                                if canGlow && glyph > 0.01 && sourceY >= lineMinY && sourceY <= lineMaxY &&
                                    px >= glowStart && px <= glowEnd && px >= lineMinX && px <= lineMaxX {
                                    var glowT = (px - glowStart) / (glowEnd - glowStart)
                                    glowT = min(max(glowT, 0), 1)
                                    if glowT <= 0.82 {
                                        let q = glowT / 0.82
                                        let t = q * q * (3 - 2 * q)
                                        r = hiR + (glowR - hiR) * t
                                        g = hiG + (glowG - hiG) * t
                                        b = hiB + (glowB - hiB) * t
                                        let ga = hiA + (glowA - hiA) * t
                                        finalAlpha = ga * glyph
                                    } else {
                                        let q = (glowT - 0.82) / 0.18
                                        let t = q * q * (3 - 2 * q)
                                        r = glowR + (defR - glowR) * t
                                        g = glowG + (defG - glowG) * t
                                        b = glowB + (defB - glowB) * t
                                        let ga = glowA + (defA - glowA) * t
                                        finalAlpha = ga * glyph
                                    }
                                }

                                let offset = ox * 4
                                let alphaByte = UInt8(min(1, max(0, finalAlpha)) * 255 + 0.5)
                                if alphaByte > 0 {
                                    dstRow[offset] = UInt8(min(1, max(0, r * finalAlpha)) * 255 + 0.5)
                                    dstRow[offset + 1] = UInt8(min(1, max(0, g * finalAlpha)) * 255 + 0.5)
                                    dstRow[offset + 2] = UInt8(min(1, max(0, b * finalAlpha)) * 255 + 0.5)
                                    dstRow[offset + 3] = alphaByte
                                }
                                ox += 1
                            }
                            oy += 1
                        }
                    }
                }
            }
        }

        let data = output
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(
                  width: w, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: w * 4, space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true,
                  intent: .defaultIntent) else { return nil }
        let drawRect = CGRect(
            x: anchorMinX,
            y: anchorMaxY - sourceHeightPoints - CGFloat(pad) / scale,
            width: CGFloat(w) / scale,
            height: CGFloat(outH) / scale)
        return (cgImage, drawRect)
    }

    @inline(__always)
    private static func bilinearAlpha(_ alpha: UnsafePointer<UInt8>, w: Int, h: Int,
                                      x: Float, y: Float) -> Float {
        // x/y are in texture boundary coordinates (0..w, 0..h).
        let fx = x - 0.5
        let fy = y - 0.5
        let ix = Int(floor(fx))
        let iy = Int(floor(fy))
        let tx = fx - Float(ix)
        let ty = fy - Float(iy)
        let x0 = min(max(ix, 0), w - 1)
        let x1 = min(max(ix + 1, 0), w - 1)
        let y0 = min(max(iy, 0), h - 1)
        let y1 = min(max(iy + 1, 0), h - 1)
        let topLeft = Float(alpha[y0 * w + x0])
        let topRight = Float(alpha[y0 * w + x1])
        let bottomLeft = Float(alpha[y1 * w + x0])
        let bottomRight = Float(alpha[y1 * w + x1])
        let top = topLeft + (topRight - topLeft) * tx
        let bottom = bottomLeft + (bottomRight - bottomLeft) * tx
        return (top + (bottom - top) * ty) / 255
    }
}