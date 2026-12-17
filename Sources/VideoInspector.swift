import AVFoundation
import Foundation

/// Facts about a video that passed validation.
struct VideoInfo {
    let asset: AVURLAsset
    /// Display size after applying the track's rotation transform.
    let displaySize: CGSize
    let duration: TimeInterval
    let codecName: String?
    let hasAudio: Bool

    var summary: String {
        var parts = ["\(Int(displaySize.width.rounded()))×\(Int(displaySize.height.rounded()))",
                     Self.format(duration: duration)]
        if let codecName { parts.append(codecName) }
        if hasAudio { parts.append("audio") }
        return parts.joined(separator: " · ")
    }

    static func format(duration: TimeInterval) -> String {
        let total = Int(duration.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                         : String(format: "%d:%02d", minutes, seconds)
    }
}

/// Why a video cannot be played. `message` is shown to the user.
enum VideoLoadError: Error, Equatable {
    case fileMissing(name: String)
    case notReadable(name: String)
    case emptyFile(name: String)
    case unsupported(name: String)
    case noVideoTrack(name: String)
    case undecodable(name: String)
    case damaged(name: String, reason: String)

    var message: String {
        switch self {
        case .fileMissing(let name):
            return "The video “\(name)” could not be found. It may have been moved, renamed or deleted."
        case .notReadable(let name):
            return "The screensaver is not allowed to read “\(name)”. Select it again in Screen Saver Options."
        case .emptyFile(let name):
            return "The video “\(name)” is empty."
        case .unsupported(let name):
            return "“\(name)” can’t be played. It is not a video format macOS supports, or the file is damaged."
        case .noVideoTrack(let name):
            return "“\(name)” does not contain a video track."
        case .undecodable(let name):
            return "The video codec used by “\(name)” is not supported on this Mac."
        case .damaged(let name, let reason):
            let base = "“\(name)” could not be opened. The file may be damaged."
            return reason.localizedCaseInsensitiveContains("damaged") ? base : "\(base) (\(reason))"
        }
    }
}

enum VideoInspector {
    /// Checks that `url` is an existing, readable, playable video and loads the
    /// properties playback needs. Runs AVFoundation's loading off the main thread.
    static func inspect(_ url: URL) async -> Result<VideoInfo, VideoLoadError> {
        let name = url.lastPathComponent
        let fileManager = FileManager.default

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .failure(.fileMissing(name: name))
        }
        guard fileManager.isReadableFile(atPath: url.path) else {
            return .failure(.notReadable(name: name))
        }
        if let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue == 0 {
            return .failure(.emptyFile(name: name))
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        do {
            let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)
            // Random data, text files and MP4s without their index all end up here.
            guard isPlayable else { return .failure(.unsupported(name: name)) }
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = videoTracks.first else { return .failure(.noVideoTrack(name: name)) }

            let (naturalSize, transform, isDecodable, formats) =
                try await track.load(.naturalSize, .preferredTransform, .isDecodable, .formatDescriptions)
            guard isDecodable else { return .failure(.undecodable(name: name)) }

            let seconds = duration.seconds
            guard duration.isNumeric, seconds.isFinite, seconds > 0 else {
                return .failure(.damaged(name: name, reason: "the video has no duration"))
            }
            let oriented = naturalSize.applying(transform)
            let displaySize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
            guard displaySize.width >= 1, displaySize.height >= 1 else {
                return .failure(.damaged(name: name, reason: "the video has no picture size"))
            }

            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let codec = formats.first.map { codecName(for: CMFormatDescriptionGetMediaSubType($0)) }
            return .success(VideoInfo(asset: asset, displaySize: displaySize, duration: seconds,
                                      codecName: codec, hasAudio: !audioTracks.isEmpty))
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == NSFileReadNoPermissionError || nsError.code == NSFileReadNoSuchFileError {
                return .failure(nsError.code == NSFileReadNoPermissionError ? .notReadable(name: name)
                                                                            : .fileMissing(name: name))
            }
            if nsError.domain == AVFoundationErrorDomain,
               [AVError.Code.fileFormatNotRecognized.rawValue, AVError.Code.failedToParse.rawValue,
                -11829 /* AVErrorCannotOpen */].contains(nsError.code) {
                return .failure(.unsupported(name: name))
            }
            return .failure(.damaged(name: name, reason: nsError.localizedFailureReason ?? nsError.localizedDescription))
        }
    }

    private static func codecName(for subType: FourCharCode) -> String {
        switch subType {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: return "HEVC"
        case kCMVideoCodecType_MPEG4Video: return "MPEG-4"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
             kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422Proxy,
             kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ:
            return "ProRes"
        default:
            let bytes = [24, 16, 8, 0].map { UInt8((subType >> $0) & 0xFF) }
            let text = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            return text.isEmpty ? "unknown codec" : text
        }
    }
}

/// Builds the player used both for the screensaver and the configuration preview.
enum PlayerFactory {
    /// A queue player for `asset`. With `loop`, an `AVPlayerLooper` keeps it
    /// cycling seamlessly (the looper must be retained by the caller); without it,
    /// the player stops on the last frame.
    @MainActor
    static func makePlayer(asset: AVAsset, loop: Bool, muted: Bool) -> (AVQueuePlayer, AVPlayerLooper?) {
        let player = AVQueuePlayer()
        player.isMuted = muted
        // Let the energy saver turn the display off while the saver runs.
        player.preventsDisplaySleepDuringVideoPlayback = false
        // Local files: start immediately instead of buffering for stall avoidance.
        player.automaticallyWaitsToMinimizeStalling = false

        let item = AVPlayerItem(asset: asset)
        if loop {
            let looper = AVPlayerLooper(player: player, templateItem: item)
            return (player, looper)
        }
        player.actionAtItemEnd = .pause
        player.insert(item, after: nil)
        return (player, nil)
    }
}
