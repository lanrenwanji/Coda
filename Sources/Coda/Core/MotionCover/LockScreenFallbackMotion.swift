#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import UIKit

/// 二改 beta40：参考 coda-dynamic-cover 的「保底动效视频」。
/// 任何平台都拿不到官方动态封面时，用静态封面生成一段 5 秒、540×720（严格 3:4）
/// 的缓慢推近 + 轻微平移 H.264 视频，保证锁屏 3:4 槽位永远有可播放素材，不会再退回死图。
actor LockScreenFallbackMotion {
    static let shared = LockScreenFallbackMotion()

    private var inflight: [String: Task<URL?, Never>] = [:]

    func video(from image: UIImage, id: String) async -> URL? {
        let directory = CodaPaths.motionCovers.appendingPathComponent("lockscreen-fallback-v1", isDirectory: true)
        let destination = directory.appendingPathComponent("fallback-\(id)-3x4.mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        if let existing = inflight[destination.path] {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) { () -> URL? in
            await Self.render(image: image, destination: destination)
        }
        inflight[destination.path] = task
        let result = await task.value
        inflight[destination.path] = nil
        return result
    }

    nonisolated private static func render(image: UIImage, destination: URL) async -> URL? {
        let target = CGSize(width: 540, height: 720)
        guard let baseImage = ThreeFourArtwork.compose(image: image, targetSize: target, safeWidthFraction: 1.0),
              let cgImage = baseImage.cgImage else { return nil }
        let base = CIImage(cgImage: cgImage)
        let directory = destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let temporary = directory.appendingPathComponent(UUID().uuidString + "-fallback.mp4")
        try? FileManager.default.removeItem(at: temporary)
        guard let writer = try? AVAssetWriter(outputURL: temporary, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(target.width),
            AVVideoHeightKey: Int(target.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_600_000,
                AVVideoExpectedSourceFrameRateKey: 20,
                AVVideoMaxKeyFrameIntervalKey: 20,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(target.width),
                kCVPixelBufferHeightKey as String: Int(target.height),
            ]
        )
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let context = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bounds = CGRect(origin: .zero, size: target)
        let frameCount = 100
        let timescale: Int32 = 20
        var appended = 0

        for frame in 0..<frameCount {
            if Task.isCancelled {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
            var waits = 0
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
                waits += 1
                if waits > 400 { break }
            }
            guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { break }
            var outputBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer) == kCVReturnSuccess,
                  let pixelBuffer = outputBuffer else { break }
            let progress = CGFloat(frame) / CGFloat(max(frameCount - 1, 1))
            let zoom: CGFloat = 1.0 + 0.08 * progress
            let dx = CGFloat(sin(Double(progress) * Double.pi * 2.0)) * 6.0
            let dy = (progress - 0.5) * 14.0
            let frameImage = base
                .transformed(by: CGAffineTransform(translationX: -base.extent.midX, y: -base.extent.midY))
                .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))
                .transformed(by: CGAffineTransform(translationX: target.width / 2 + dx, y: target.height / 2 + dy))
                .cropped(to: bounds)
            context.render(frameImage, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
            let time = CMTime(value: Int64(frame), timescale: timescale)
            if adaptor.append(pixelBuffer, withPresentationTime: time) {
                appended += 1
            } else {
                break
            }
        }
        guard appended > 0, writer.status == .writing else {
            if writer.status != .completed { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }
}
#endif