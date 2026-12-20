#if os(iOS)
import AVFoundation
import CoreImage
import Foundation

/// 把 Apple Music 动态封面重新排版成「3:4 满屏封面」视频：
/// 原始视频按 aspect-fill 居中铺满 3:4 画布，恢复用户认可的锁屏全屏视觉效果。
actor AnimatedArtworkComposer {
    static let shared = AnimatedArtworkComposer()

    private var inflight: [String: Task<URL?, Never>] = [:]

    func video(for sourceURL: URL, safeWidthFraction: CGFloat) async -> URL? {
        let directory = CodaPaths.motionCovers.appendingPathComponent("three-by-four-v6-fullbleed", isDirectory: true)
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let destination = directory.appendingPathComponent("\(base)-3x4-fullbleed-v6.mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        if let existing = inflight[destination.path] {
            return await existing.value
        }
        let fraction = safeWidthFraction
        let task = Task.detached(priority: .userInitiated) { () -> URL? in
            await Self.compose(sourceURL: sourceURL, destination: destination, safeWidthFraction: fraction)
        }
        inflight[destination.path] = task
        let result = await task.value
        inflight[destination.path] = nil
        return result
    }

    nonisolated private static func compose(sourceURL: URL, destination: URL, safeWidthFraction: CGFloat) async -> URL? {
        let asset = AVURLAsset(url: sourceURL)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration.seconds > 0.05 else { return nil }
            let naturalSize = try await track.load(.naturalSize)
            let preferredTransform = try await track.load(.preferredTransform)
            let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            let renderSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
            guard renderSize.width > 1, renderSize.height > 1 else { return nil }

            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = renderSize
            videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layerInstruction.setTransform(preferredTransform, at: .zero)
            instruction.layerInstructions = [layerInstruction]
            videoComposition.instructions = [instruction]

            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: [track],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            output.videoComposition = videoComposition
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)

            // 1440×1920 已覆盖锁屏 3:4 全屏所需清晰度，同时降低逐帧合成耗时，
            // 避免系统请求动态封面视频时因合成太慢而退回静态首帧。
            let target = CGSize(width: 1440, height: 1920)
            let directory = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporary = directory.appendingPathComponent(UUID().uuidString + ".mp4")
            try? FileManager.default.removeItem(at: temporary)

            let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(target.width),
                AVVideoHeightKey: Int(target.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 10_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalKey: 30,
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
            guard reader.startReading() else {
                writer.cancelWriting()
                return nil
            }

            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bounds = CGRect(origin: .zero, size: target)
            var appendedFrameCount = 0

            while let sample = output.copyNextSampleBuffer() {
                if Task.isCancelled {
                    reader.cancelReading()
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: temporary)
                    return nil
                }
                guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing { break }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { break }
                var outputBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer) == kCVReturnSuccess,
                      let pixelBuffer = outputBuffer else { continue }
                let source = CIImage(cvPixelBuffer: imageBuffer)
                let composed = ThreeFourArtwork.compose(source: source,
                                                        targetSize: target,
                                                        safeWidthFraction: safeWidthFraction)
                ciContext.render(composed, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
                if adaptor.append(pixelBuffer, withPresentationTime: presentationTime) {
                    appendedFrameCount += 1
                } else {
                    break
                }
            }

            if reader.status == .failed || writer.status == .failed || appendedFrameCount == 0 {
                reader.cancelReading()
                writer.cancelWriting()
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
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }
            do {
                try FileManager.default.moveItem(at: temporary, to: destination)
                return destination
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
        } catch {
            return nil
        }
    }
}
#endif