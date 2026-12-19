#if os(iOS)
import CoreImage
import UIKit

/// iOS 26 锁屏全屏封面使用的 3:4 素材排版。
/// 系统会把 3:4 素材按手机锁屏比例铺满并裁掉左右两侧，因此完整封面
/// 必须放进画布中央安全区，画布其余区域用同一封面的模糊放大图铺底。
enum ThreeFourArtwork {
    static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func targetSize(for requested: CGSize) -> CGSize {
        let height: CGFloat
        if requested.width > 0, requested.height > 0 {
            height = min(max(1, requested.height.rounded()), 1600)
        } else {
            height = 800
        }
        return CGSize(width: max(1, (height * 0.75).rounded()), height: height)
    }

    static func compose(image: UIImage, targetSize: CGSize, safeWidthFraction: CGFloat) -> UIImage? {
        guard let source = CIImage(image: image, options: [.applyOrientationProperty: true]) else { return nil }
        let output = compose(source: source, targetSize: targetSize, safeWidthFraction: safeWidthFraction)
        let bounds = CGRect(origin: .zero, size: targetSize)
        guard let cgImage = ciContext.createCGImage(output, from: bounds) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func compose(source: CIImage, targetSize: CGSize, safeWidthFraction: CGFloat) -> CIImage {
        let bounds = CGRect(origin: .zero, size: targetSize)

        // 背景：低分辨率按比例铺满 -> 高斯模糊 -> 放大回 3:4 画布，降低逐帧开销。
        let lowSize = CGSize(width: max(1, (targetSize.width * 0.25).rounded()),
                             height: max(1, (targetSize.height * 0.25).rounded()))
        let lowBounds = CGRect(origin: .zero, size: lowSize)
        let blurredLow = aspectFill(source, to: lowSize)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(3, lowSize.width * 0.055)])
            .cropped(to: lowBounds)
        let background = blurredLow
            .transformed(by: CGAffineTransform(scaleX: targetSize.width / lowSize.width,
                                               y: targetSize.height / lowSize.height))
            .cropped(to: bounds)
        let dimmed = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.22))
            .cropped(to: bounds)
            .composited(over: background)

        // 前景：完整封面等比缩放，放进 3:4 画布中央安全区，不裁切任何一边。
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return dimmed }
        let safeSide = targetSize.width * max(0.1, min(1, safeWidthFraction))
        let scale = min(safeSide / extent.width, safeSide / extent.height)
        let drawWidth = extent.width * scale
        let drawHeight = extent.height * scale
        let dx = (targetSize.width - drawWidth) / 2 - extent.minX * scale
        let dy = (targetSize.height - drawHeight) / 2 - extent.minY * scale
        let transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
        let foreground = source.transformed(by: transform)
        return foreground.composited(over: dimmed)
    }

    private static func aspectFill(_ source: CIImage, to size: CGSize) -> CIImage {
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else {
            return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        }
        let scale = max(size.width / extent.width, size.height / extent.height)
        let dx = (size.width - extent.width * scale) / 2 - extent.minX * scale
        let dy = (size.height - extent.height * scale) / 2 - extent.minY * scale
        let transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
        return source.transformed(by: transform)
            .cropped(to: CGRect(origin: .zero, size: size))
    }
}
#endif