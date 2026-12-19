import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// 二改：QQ 音乐 21.0.7「轻盈」歌词的新版魔幻配色表。
///
/// 直接对应 `com.tencent.qqmusic.business.playernew.view.playerlyric.ok`
/// 的 `calculateColors(albumMagicColor, isDarkMode, isDefaultCover)`：
/// 按封面主色相角取 26 个固定色板之一；深色模式的文字恒为白色，
/// 高亮色与底色取自同一色板；浅色模式使用同一色板的浅底深字版本。
struct QQNewStylePalette {
    struct RGB {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        var color: Color { Color(red: r, green: g, blue: b) }
    }

    struct Palette {
        let background: RGB
        let text: RGB
        let highlight: RGB
        let glow: RGB
    }

    /// ok.a 第 6 个参数 glowColorLight（按 lightTextColor 对应）。
    private static let lightGlowByText: [String: String] = [
        "#886C18": "#D2D211", "#797726": "#ACDD19", "#CF4446": "#FF9F4B",
        "#95336B": "#FFA557", "#66751C": "#EBDD15", "#557029": "#C7E826",
        "#4B772B": "#B7E52F", "#3C772F": "#C2F232", "#317A3E": "#A2FF65",
        "#29824E": "#71FF88", "#2D8A68": "#43E3CB", "#32847A": "#86EC9C",
        "#3B7F90": "#4BEAFF", "#3166AF": "#48B3FF", "#A5365B": "#FF9F4B",
        "#3E49BF": "#C766FF", "#623DA9": "#707CFF", "#7634AF": "#FF4BEA",
        "#803E9A": "#FF6CDF", "#98379B": "#FF8386", "#A2378A": "#FF595B",
        "#222226": "#9CCB3D", "#9A3A42": "#FFB74B", "#9C4642": "#F18628",
        "#975339": "#FFB44B", "#91592E": "#FFBB3C", "#885E23": "#FFD651",
    ]

    private struct Entry {
        let darkBackground: String
        let lightBackground: String
        let lightText: String
        let lightHighlight: String
        let darkHighlight: String
    }

    // Default cover (ruleDefault C).
    private static let defaultCover = Entry(
        darkBackground: "#A3181B", lightBackground: "#FFEDED",
        lightText: "#CF4446", lightHighlight: "#CF4446", darkHighlight: "#F25658")
    // Low saturation / brightness fallback (rule26 u).
    private static let neutral = Entry(
        darkBackground: "#474747", lightBackground: "#ECECEC",
        lightText: "#222226", lightHighlight: "#1AB837", darkHighlight: "#FFFFFF")
    // Hue 0 / 348-360 (rule3 v).
    private static let redWrap = Entry(
        darkBackground: "#4A0007", lightBackground: "#FFEDEE",
        lightText: "#9A3A42", lightHighlight: "#EB5461", darkHighlight: "#F54D5B")

    // Hue buckets copied verbatim from ok.a(int hue, boolean dark, boolean defaultCover).
    private static let rules: [(ClosedRange<Int>, Entry)] = [
        (322...334, Entry(darkBackground: "#51002E", lightBackground: "#FFEDF7", lightText: "#95336B", lightHighlight: "#F753B0", darkHighlight: "#EF45A5")),
        (335...347, Entry(darkBackground: "#50011B", lightBackground: "#FFEDF3", lightText: "#A5365B", lightHighlight: "#F24E84", darkHighlight: "#FF4583")),
        (1...10, Entry(darkBackground: "#4E0603", lightBackground: "#FFEEED", lightText: "#9C4642", lightHighlight: "#E8443B", darkHighlight: "#FF6C64")),
        (11...20, Entry(darkBackground: "#531700", lightBackground: "#FFF2ED", lightText: "#975339", lightHighlight: "#E66D3E", darkHighlight: "#FF7E4C")),
        (21...30, Entry(darkBackground: "#5A2802", lightBackground: "#FFF5ED", lightText: "#91592E", lightHighlight: "#E07A2D", darkHighlight: "#FF8B34")),
        (31...40, Entry(darkBackground: "#533100", lightBackground: "#FFF7ED", lightText: "#885E23", lightHighlight: "#D78C1C", darkHighlight: "#FFA830")),
        (41...52, Entry(darkBackground: "#574100", lightBackground: "#FFFAED", lightText: "#886C18", lightHighlight: "#F9BB00", darkHighlight: "#FFD146")),
        (53...63, Entry(darkBackground: "#4A4900", lightBackground: "#FFFFED", lightText: "#797726", lightHighlight: "#D9C700", darkHighlight: "#FFFB42")),
        (64...75, Entry(darkBackground: "#465400", lightBackground: "#FCFFED", lightText: "#66751C", lightHighlight: "#9DD200", darkHighlight: "#E2FF4C")),
        (76...88, Entry(darkBackground: "#395C00", lightBackground: "#F8FFED", lightText: "#557029", lightHighlight: "#87D011", darkHighlight: "#ADFF28")),
        (89...100, Entry(darkBackground: "#245600", lightBackground: "#F4FFED", lightText: "#4B772B", lightHighlight: "#68D019", darkHighlight: "#71FE0B")),
        (101...121, Entry(darkBackground: "#105001", lightBackground: "#F0FFED", lightText: "#3C772F", lightHighlight: "#34CB13", darkHighlight: "#2BEB00")),
        (122...136, Entry(darkBackground: "#025111", lightBackground: "#EDFFF0", lightText: "#317A3E", lightHighlight: "#36C150", darkHighlight: "#00FF2E")),
        (137...152, Entry(darkBackground: "#005022", lightBackground: "#EDFFF4", lightText: "#29824E", lightHighlight: "#0CCA5C", darkHighlight: "#00F265")),
        (153...165, Entry(darkBackground: "#005536", lightBackground: "#EDFFF8", lightText: "#2D8A68", lightHighlight: "#00D277", darkHighlight: "#0CFFA6")),
        (166...180, Entry(darkBackground: "#005247", lightBackground: "#EDFFFD", lightText: "#32847A", lightHighlight: "#1BCFC0", darkHighlight: "#00EACA")),
        (181...200, Entry(darkBackground: "#004253", lightBackground: "#EDFBFF", lightText: "#3B7F90", lightHighlight: "#009BC1", darkHighlight: "#00CCFF")),
        (201...220, Entry(darkBackground: "#032F6C", lightBackground: "#EDF4FF", lightText: "#3166AF", lightHighlight: "#1C6BD9", darkHighlight: "#368AFF")),
        (221...256, Entry(darkBackground: "#111A7B", lightBackground: "#EDEEFF", lightText: "#3E49BF", lightHighlight: "#4353FF", darkHighlight: "#6B70FF")),
        (257...265, Entry(darkBackground: "#2F057D", lightBackground: "#F3EDFF", lightText: "#623DA9", lightHighlight: "#B468FF", darkHighlight: "#965DFF")),
        (266...278, Entry(darkBackground: "#3E0372", lightBackground: "#F6EDFF", lightText: "#7634AF", lightHighlight: "#D664FF", darkHighlight: "#A743FF")),
        (279...290, Entry(darkBackground: "#4C0468", lightBackground: "#FAEDFF", lightText: "#803E9A", lightHighlight: "#E25FFF", darkHighlight: "#CB49FF")),
        (291...305, Entry(darkBackground: "#5C055F", lightBackground: "#FEEDFF", lightText: "#98379B", lightHighlight: "#E13BE7", darkHighlight: "#F83BFF")),
        (306...321, Entry(darkBackground: "#510740", lightBackground: "#FFEDFB", lightText: "#A2378A", lightHighlight: "#EE31C3", darkHighlight: "#FF1FCB")),
    ]

    private static func entry(for hue: Int) -> Entry {
        if hue == 0 || hue >= 348 { return redWrap }
        for rule in rules where rule.0.contains(hue) { return rule.1 }
        return neutral
    }

    private static func rgb(_ hex: String) -> RGB {
        let text = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        let value = UInt64(text, radix: 16) ?? 0xFFFFFF
        return RGB(
            r: CGFloat((value >> 16) & 0xFF) / 255,
            g: CGFloat((value >> 8) & 0xFF) / 255,
            b: CGFloat(value & 0xFF) / 255)
    }

    static func palette(tint: LyricTintRGB?, light: Bool) -> Palette {
        let entry: Entry
        if let tint {
            let maxC = max(tint.r, max(tint.g, tint.b))
            let minC = min(tint.r, min(tint.g, tint.b))
            let delta = maxC - minC
            let saturation = maxC <= 0.00001 ? 0 : delta / maxC
            let brightness = maxC
            if saturation < 0.12 || brightness < 0.12 {
                entry = neutral
            } else {
                let hue: CGFloat
                if delta <= 0.00001 {
                    hue = 0
                } else if tint.r == maxC {
                    hue = ((tint.g - tint.b) / delta).truncatingRemainder(dividingBy: 6)
                } else if tint.g == maxC {
                    hue = (tint.b - tint.r) / delta + 2
                } else {
                    hue = (tint.r - tint.g) / delta + 4
                }
                var degrees = Int((hue * 60).rounded(.down))
                if degrees < 0 { degrees += 360 }
                entry = self.entry(for: min(max(degrees, 0), 360))
            }
        } else {
            entry = defaultCover
        }
        if light {
            let glowHex = lightGlowByText[entry.lightText] ?? entry.lightHighlight
            return Palette(
                background: rgb(entry.lightBackground),
                text: rgb(entry.lightText),
                highlight: rgb(entry.lightHighlight),
                glow: rgb(glowHex))
        }
        return Palette(
            background: rgb(entry.darkBackground),
            text: RGB(r: 1, g: 1, b: 1),
            highlight: rgb(entry.darkHighlight),
            glow: RGB(r: 1, g: 1, b: 1))
    }

    /// Resolves a SwiftUI tint color to sRGB components using the dark appearance,
    /// matching KaraokeLyricLine.tintRGB.
    static func tintRGB(_ color: Color?) -> LyricTintRGB? {
        guard let color else { return nil }
        let platform = PlatformColor(color)
        #if os(iOS)
        let cg = platform.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).cgColor
        #else
        let cg = platform.usingColorSpace(.sRGB)?.cgColor ?? platform.cgColor
        #endif
        let converted = cg.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil) ?? cg
        guard let comps = converted.components, comps.count >= 3 else { return nil }
        return LyricTintRGB(r: comps[0], g: comps[1], b: comps[2])
    }

    static func textColor(tint: Color?, light: Bool) -> Color {
        palette(tint: tintRGB(tint), light: light).text.color
    }

    static func highlightColor(tint: Color?, light: Bool) -> Color {
        palette(tint: tintRGB(tint), light: light).highlight.color
    }
}