#if os(iOS)
import CoreImage
import UIKit

/// iOS 26 锁屏全屏封面使用的 3:4 素材排版。
/// 二改 beta11：恢复 beta6 之前用户认可的满屏铺满效果——封面按 aspect-fill
/// 居中铺满 3:4 画布（短边铺满、长边居中裁切，不出现内部缩小方块和上下模糊横带），
/// 让系统在锁屏上直接呈现全屏封面视觉。
enum ThreeFourArtwork {
    static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func targetSize(for requested: CGSize) -> CGSize {
        let height: CGFloat
        if requested.width > 0, requested.height > 0 {
            // 高分辨率锁屏全屏封面：最高 2160×2880，避免系统放大发糊。
            height = min(max(1, requested.height.rounded()), 2880)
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
        guard source.extent.width > 0, source.extent.height > 0 else {
            return CIImage(color: .black).cropped(to: bounds)
        }
        // 满屏封面：等比放大到短边铺满 3:4 画布，长边超出部分居中裁切。
        // safeWidthFraction 仅为兼容旧调用保留，不再用于缩小封面。
        return aspectFill(source, to: targetSize).cropped(to: bounds)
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