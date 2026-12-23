import AVFoundation
import CoreVideo
import Foundation
import ImageIO

/// Turns an animated GIF into the MP4 that Bluesky stores for GIF posts.
///
/// Bluesky has no GIF format: a GIF is posted as a short video with
/// `presentation: gif`. Each GIF frame becomes one video frame held for that
/// frame's own delay, so the timing survives. A fixed frame rate would play a
/// GIF of slow frames far too fast.
enum GIFVideoEncoder {
    enum Failure: Error {
        case unreadable
        case writer(String)
    }

    /// Longest side of the video. Bluesky streams GIFs at 720p at most.
    static let maxDimension = 1280

    /// The delay a frame is shown for, in seconds. Browsers show frames that
    /// claim 0.01 s or less for 0.1 s, and GIFs are made to look right there.
    static func frameDelay(_ properties: [CFString: Any]?) -> Double {
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let unclamped = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue ?? 0
        let clamped = (gif?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue ?? 0
        let delay = unclamped > 0 ? unclamped : clamped
        return delay <= 0.011 ? 0.1 : delay
    }

    /// Writes the GIF as an H.264 MP4 at `destination`. Blocks until done, so
    /// call it off the main thread.
    static func encode(_ data: Data, to destination: URL) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure.unreadable
        }
        let frameCount = CGImageSourceGetCount(source)

        // H.264 needs even dimensions.
        let scale = min(1, Double(maxDimension) / Double(max(first.width, first.height)))
        let width = max(2, Int((Double(first.width) * scale / 2).rounded()) * 2)
        let height = max(2, Int((Double(first.height) * scale / 2).rounded()) * 2)

        try? FileManager.default.removeItem(at: destination)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        } catch {
            throw Failure.writer(error.localizedDescription)
        }
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                // Tagged, so players do not guess the colour space and shift
                // the colours.
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoAverageBitRateKey: max(1_000_000, width * height * 4)
                ]
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        guard writer.canAdd(input) else { throw Failure.writer("Cannot add video input.") }
        writer.add(input)
        guard writer.startWriting() else {
            throw Failure.writer(writer.error?.localizedDescription ?? "Cannot start writing.")
        }
        writer.startSession(atSourceTime: .zero)

        // Times in a 1/1000 s timescale, from the running sum of the
        // rounded delays, so rounding does not accumulate.
        let timescale: CMTimeScale = 1000
        var elapsed = 0.0
        for index in 0..<frameCount {
            // ImageIO returns each GIF frame already composited.
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let time = CMTime(value: CMTimeValue((elapsed * 1000).rounded()), timescale: timescale)
            elapsed += frameDelay(properties)

            while !input.isReadyForMoreMediaData {
                if writer.status != .writing { break }
                usleep(2_000)
            }
            guard writer.status == .writing,
                  let pool = adaptor.pixelBufferPool,
                  let buffer = makeBuffer(image, pool: pool, width: width, height: height) else {
                writer.cancelWriting()
                throw Failure.writer(writer.error?.localizedDescription ?? "Cannot draw a frame.")
            }
            if !adaptor.append(buffer, withPresentationTime: time) {
                writer.cancelWriting()
                throw Failure.writer(writer.error?.localizedDescription ?? "Cannot write a frame.")
            }
        }

        input.markAsFinished()
        // The last frame lasts until the session ends.
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue((elapsed * 1000).rounded()), timescale: timescale))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw Failure.writer(writer.error?.localizedDescription ?? "Cannot finish the video.")
        }
    }

    private static func makeBuffer(
        _ image: CGImage,
        pool: CVPixelBufferPool,
        width: Int,
        height: Int
    ) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        // Video has no transparency: transparent pixels show as black, like
        // the player's background.
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
