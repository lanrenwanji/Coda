#if os(iOS)
import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import UIKit

/// 二改 beta43：iOS 26+ 锁屏全屏动态封面的统一重编码器。
///
/// 参考公开版 Coda 的 LockScreenArtworkVideoEncoder：
/// - 输出固定 1440×1920（严格 3:4）、H.264、无音频轨、BT.709 的 mp4；
/// - 平台/Apple Music 下载到的动态封面先在这里重新编码，避免原视频的
///   编码档位、音频轨、分辨率或容器差异导致系统拒绝播放；
/// - 拿不到动态封面时用静态封面生成 3 秒缓慢推近的保底动效，锁屏仍有动作；
/// - 缓存文件按来源与曲目做 SHA256 命名，重复打开同一首歌直接命中。
actor LockScreenMotionVideoStore {
    static let shared = LockScreenMotionVideoStore()

    private let targetSize = CGSize(width: 1_440, height: 1_920)
    private var inflight: [String: Task<URL?, Never>] = [:]

    func video(sourceVideo: URL?, coverImage: UIImage?, trackID: Int) async -> URL? {
        let directory = CodaPaths.motionCovers.appendingPathComponent("lockscreen-v2", isDirectory: true)
        let identity = Self.identity(sourceVideo: sourceVideo, trackID: trackID)
        let fileName = "lockscreen-\(identity).mp4"
        let destination = directory.appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: destination.path),
           await Self.isValidVideo(destination) {
            return destination
        }

        if let existing = inflight[destination.path] {
            return await existing.value
        }

        let target = targetSize
        let task = Task.detached(priority: .userInitiated) { () -> URL? in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
            if let sourceVideo,
               let encoded = await Self.encodeDynamic(
                   source: sourceVideo,
                   destination: destination,
                   target: target
               ) {
                return encoded
            }
            if let coverImage,
               let fallback = await Self.encodeFallbackMotion(
                   image: coverImage,
                   destination: destination,
                   target: target
               ) {
                return fallback
            }
            return nil
        }
        inflight[destination.path] = task
        let result = await task.value
        inflight[destination.path] = nil
        return result
    }

    private nonisolated static func identity(sourceVideo: URL?, trackID: Int) -> String {
        var payload = "lyra.lockscreen.v2|1440x1920|h264|track=\(trackID)"
        if let sourceVideo {
            let values = try? sourceVideo.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let stamp = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            payload += "|src=\(sourceVideo.lastPathComponent)|\(size)|\(stamp)"
        } else {
            payload += "|fallback"
        }
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func isValidVideo(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 4_096 else { return false }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.isValid, duration.seconds > 0.08,
              (try? await track.load(.naturalSize)) != nil else { return false }
        return true
    }

    /// 把动态封面按 3:4 满屏裁切后重新编码为干净的 H.264。
    private nonisolated static func encodeDynamic(
        source: URL,
        destination: URL,
        target: CGSize
    ) async -> URL? {
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.isValid, duration.seconds > 0.08 else {
            RunLog.warning(.playback, "锁屏动态封面临时源不可用，改用保底动效：\(source.lastPathComponent)")
            return nil
        }
        let nominalFPS: Float = (try? await track.load(.nominalFrameRate)) ?? 30
        let stride = max(1, Int((Double(nominalFPS > 0 ? nominalFPS : 30) / 15.0).rounded()))
        let outputFPS: Int32 = 15
        let maxFrames = 45

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            RunLog.warning(.playback, "锁屏动态封面读取器创建失败，改用保底动效：\(RunLog.describe(error))")
            return nil
        }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)

        guard let (writer, input, adaptor) = makeWriter(
            destination: destination,
            target: target,
            fps: outputFPS
        ) else { return nil }

        let temporary = writer.outputURL
        defer {
            if writer.status != .completed {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: temporary)
            }
        }

        guard reader.startReading() else {
            RunLog.warning(.playback, "锁屏动态封面读取失败，改用保底动效：\(RunLog.describe(reader.error ?? URLError(.unknown)))")
            return nil
        }
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let context = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bounds = CGRect(origin: .zero, size: target)
        var appended = 0
        var scanned = 0

        while appended < maxFrames, reader.status == .reading {
            guard let sample = output.copyNextSampleBuffer() else { break }
            scanned += 1
            if (scanned - 1) % stride != 0 { continue }
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let frame = aspectFill(CIImage(cvPixelBuffer: imageBuffer), to: bounds)
            guard let pixelBuffer = makePixelBuffer(from: adaptor) else { break }
            context.render(frame, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
            let time = CMTime(value: CMTimeValue(appended), timescale: outputFPS)
            if adaptor.append(pixelBuffer, withPresentationTime: time) {
                appended += 1
            } else {
                break
            }
        }

        guard appended >= 2, writer.status == .writing else {
            RunLog.warning(.playback, "锁屏动态封面重编码失败（帧数 \(appended)），改用保底动效")
            return nil
        }
        input.markAsFinished()
        await finish(writer)
        guard writer.status == .completed, await isValidVideo(temporary) else {
            RunLog.warning(.playback, "锁屏动态封面重编码输出无效，改用保底动效")
            return nil
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            RunLog.info(.playback, "锁屏 3:4 动态封面已重编码（1440x1920，\(appended) 帧）")
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }

    /// 没有官方动态封面时的保底动效：1440×1920 缓慢推近，确保锁屏仍有动作。
    private nonisolated static func encodeFallbackMotion(
        image: UIImage,
        destination: URL,
        target: CGSize
    ) async -> URL? {
        guard let composed = ThreeFourArtwork.compose(
            image: image,
            targetSize: target,
            safeWidthFraction: 1.0
        ), let cgImage = composed.cgImage else {
            return nil
        }
        let fps: Int32 = 12
        let frameCount = 36
        guard let (writer, input, adaptor) = makeWriter(destination: destination, target: target, fps: fps) else { return nil }
        let temporary = writer.outputURL
        defer {
            if writer.status != .completed {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: temporary)
            }
        }
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let context = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let base = CIImage(cgImage: cgImage)
        let bounds = CGRect(origin: .zero, size: target)
        var appended = 0

        for frame in 0..<frameCount {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
            var waits = 0
            while !input.isReadyForMoreMediaData, writer.status == .writing, waits < 400 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                waits += 1
            }
            guard writer.status == .writing, let pixelBuffer = makePixelBuffer(from: adaptor) else { break }
            let progress = CGFloat(frame) / CGFloat(max(frameCount - 1, 1))
            let zoom: CGFloat = 1.0 + 0.07 * progress
            let dx = CGFloat(sin(Double(progress) * Double.pi * 2)) * 5.0
            let dy = (progress - 0.5) * 12.0
            let frameImage = base
                .transformed(by: CGAffineTransform(translationX: -base.extent.midX, y: -base.extent.midY))
                .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))
                .transformed(by: CGAffineTransform(translationX: target.width / 2 + dx, y: target.height / 2 + dy))
                .cropped(to: bounds)
            context.render(frameImage, to: pixelBuffer, bounds: bounds, colorSpace: colorSpace)
            let time = CMTime(value: CMTimeValue(frame), timescale: fps)
            if adaptor.append(pixelBuffer, withPresentationTime: time) {
                appended += 1
            } else {
                break
            }
        }
        guard appended >= 2, writer.status == .writing else { return nil }
        input.markAsFinished()
        await finish(writer)
        guard writer.status == .completed, await isValidVideo(temporary) else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            RunLog.info(.playback, "锁屏 3:4 保底动效已生成（1440x1920，\(appended) 帧）")
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
    }

    private nonisolated static func makeWriter(
        destination: URL,
        target: CGSize,
        fps: Int32
    ) -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor)? {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        guard let writer = try? AVAssetWriter(outputURL: temporary, fileType: .mp4) else { return nil }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(target.width),
            AVVideoHeightKey: Int(target.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps),
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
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
        return (writer, input, adaptor)
    }

    private nonisolated static func makePixelBuffer(
        from adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private nonisolated static func aspectFill(_ image: CIImage, to bounds: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else {
            return CIImage(color: .black).cropped(to: bounds)
        }
        let scale = max(bounds.width / extent.width, bounds.height / extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let crop = CGRect(
            x: scaled.extent.midX - bounds.width / 2,
            y: scaled.extent.midY - bounds.height / 2,
            width: bounds.width,
            height: bounds.height
        )
        let cropped = scaled.cropped(to: crop)
        return cropped.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
    }

    private nonisolated static func finish(_ writer: AVAssetWriter) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
    }
}
#endif