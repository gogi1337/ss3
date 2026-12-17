import AppKit
import AVFoundation
import CoreVideo

/// Generates the media files used by the automated tests: real H.264 MP4s
/// written with AVAssetWriter, plus several deliberately broken files.
enum TestMedia {
    enum Failure: Error, CustomStringConvertible {
        case writer(String)
        var description: String { if case .writer(let text) = self { return text }; return "" }
    }

    /// Writes an H.264 MP4 of `size` and `seconds` length: a colour cycle with a
    /// moving white bar, so frames visibly differ.
    static func makeVideo(at url: URL, width: Int, height: Int, seconds: Double, fps: Int32 = 30,
                          fastStart: Bool = false) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = fastStart
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw Failure.writer("cannot add video input") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "startWriting") }
        writer.startSession(atSourceTime: .zero)

        let frameCount = Int(seconds * Double(fps))
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData { usleep(2000) }
            guard let pool = adaptor.pixelBufferPool else { throw Failure.writer("no pixel buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw Failure.writer("no pixel buffer") }
            draw(frame: frame, of: frameCount, into: buffer, width: width, height: height)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                throw Failure.writer(writer.error?.localizedDescription ?? "append failed")
            }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw Failure.writer(writer.error?.localizedDescription ?? "finishWriting failed")
        }
    }

    private static func draw(frame: Int, of total: Int, into buffer: CVPixelBuffer, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        let progress = CGFloat(frame) / CGFloat(max(total, 1))
        context.setFillColor(NSColor(hue: progress, saturation: 0.7, brightness: 0.8, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(NSColor.white.cgColor)
        let barWidth = CGFloat(width) / 10
        context.fill(CGRect(x: progress * (CGFloat(width) - barWidth), y: 0, width: barWidth, height: CGFloat(height)))
    }

    static func writeRandomBytes(to url: URL, count: Int) throws {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
        try Data(bytes).write(to: url)
    }

    /// Copies the first `fraction` of `source` to `destination`.
    static func writeTruncatedCopy(of source: URL, to destination: URL, fraction: Double) throws {
        let data = try Data(contentsOf: source)
        try data.prefix(Int(Double(data.count) * fraction)).write(to: destination)
    }
}
