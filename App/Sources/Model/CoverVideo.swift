import AVFoundation
import CryptoKit
import ImageIO
import UIKit

/// Turns the animated original behind a Subsonic cover into the short square movie the lock screen
/// plays, and keeps it. The system asks for a movie only where it shows the artwork, and takes a
/// local file it can play itself, so the frames the app plays in the player are written once into a
/// small H.264 file and read from there by every lock screen after.
actor CoverVideo {
    static let shared = CoverVideo()

    /// How long the movie may be: the system plays a loop of thirty seconds at most.
    private static let longest: TimeInterval = 29
    /// The widest square the movie is written at, and the most frames it may hold.
    private static let widest = 720
    private static let most = 900
    /// The time base of the movie's frames, which holds every delay to a six-hundredth of a second.
    private static let scale: Int32 = 600
    /// What a frame with no delay of its own lasts, the shortest a frame may last, and the longest.
    private static let usual: TimeInterval = 1 / 15
    private static let least: TimeInterval = 1 / 60
    private static let mostOne: TimeInterval = 5

    /// What each original came to: the movie's file, or nil when it does not move or could not be
    /// written. Kept so a cover is read once, and a still is not read again.
    private var made: [String: URL?] = [:]
    /// What is being written now, so two asks for one cover share the work.
    private var writing: [String: Task<URL?, Never>] = [:]

    /// The movie for the original at `address`, or nil when it cannot be shown on the lock screen:
    /// not a picture, a still, or a file that could not be written.
    func file(for address: String?) async -> URL? {
        guard let address else { return nil }
        let name = Self.name(for: address)
        let tag = CoverDiag.tag(address)
        if let known = made[name] {
            CoverDiag.note("video \(tag) kept \(known?.lastPathComponent ?? "nil")")
            return known
        }
        if let running = writing[name] {
            CoverDiag.note("video \(tag) waits for the one being written")
            return await running.value
        }
        CoverDiag.note("video \(tag) starts")
        let task = Task { () -> URL? in
            guard let folder = Self.folder() else {
                CoverDiag.note("video \(tag) has no folder")
                return nil
            }
            let file = folder.appendingPathComponent(name + ".mov")
            if FileManager.default.fileExists(atPath: file.path) {
                CoverDiag.note("video \(tag) already on disk")
                return file
            }
            guard let data = await ImageStore.shared.bytes(for: address) else {
                CoverDiag.note("video \(tag) got no bytes")
                return nil
            }
            guard CoverMotion.moves(data) else {
                CoverDiag.note("video \(tag) bytes=\(data.count) are a still or too large")
                return nil
            }
            let began = ProcessInfo.processInfo.systemUptime
            CoverDiag.note("video \(tag) writing bytes=\(data.count)")
            let written = await Task.detached { await Self.write(data, to: file) }.value
            let took = ProcessInfo.processInfo.systemUptime - began
            CoverDiag.note("video \(tag) write \(written ? "ok" : "failed") in \(String(format: "%.2f", took))s")
            return written ? file : nil
        }
        writing[name] = task
        let file = await task.value
        writing[name] = nil
        made[name] = file
        return file
    }

    /// The name a movie is kept under: the cover's address without whatever signs the listener in,
    /// so that a new token, or another song of the same cover, finds the same file.
    private static func name(for address: String) -> String {
        SHA256.hash(data: Data(coverKey(address: address).utf8)).prefix(16).map { String(format: "%02x", $0) }
            .joined()
    }

    /// The folder the movies are kept in, made when it is first needed.
    private static func folder() -> URL? {
        let manager = FileManager.default
        guard let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let folder = caches.appendingPathComponent("CoverFilms", isDirectory: true)
        if !manager.fileExists(atPath: folder.path) {
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return folder
    }

    /// Writes the frames of the picture in `data` into a square H.264 movie at `file`. False when
    /// the file could not be written.
    private static func write(_ data: Data, to file: URL) async -> Bool {
        guard let frames = opened(data), CGImageSourceGetCount(frames) > 1 else { return false }
        let total = CGImageSourceGetCount(frames)
        var plan: [(index: Int, delay: TimeInterval)] = []
        var length: TimeInterval = 0
        for index in 0..<total {
            let delay = Self.delay(of: frames, at: index)
            if length + delay > longest, !plan.isEmpty { break }
            plan.append((index, delay))
            length += delay
            if plan.count >= most { break }
        }
        guard let (width, height) = size(of: frames) else { return false }
        var side = min(widest, min(width, height))
        if side % 2 != 0 { side -= 1 }
        guard side > 0 else { return false }
        CoverDiag.note(
            "write plan frames=\(plan.count) of \(total) \(width)x\(height) side=\(side) length=\(String(format: "%.2f", length))s"
        )

        let manager = FileManager.default
        try? manager.removeItem(at: file)
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mov) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: side,
            AVVideoHeightKey: side,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_500_000,
                AVVideoMaxKeyFrameIntervalKey: 30,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: side,
                kCVPixelBufferHeightKey as String: side,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else {
            NSLog("Sonora: the cover movie could not begin: %@", String(describing: writer.error))
            try? manager.removeItem(at: file)
            return false
        }
        writer.startSession(atSourceTime: .zero)

        func gaveUp() -> Bool {
            writer.cancelWriting()
            try? manager.removeItem(at: file)
            return false
        }

        var ticks: Int64 = 0
        for frame in plan {
            guard let image = CGImageSourceCreateImageAtIndex(frames, frame.index, nil),
                let buffer = pixelBuffer(adaptor.pixelBufferPool, side: side)
            else { return gaveUp() }
            draw(image, into: buffer, side: side)
            var waited = 0
            while !input.isReadyForMoreMediaData, writer.status == .writing, waited < 400 {
                Thread.sleep(forTimeInterval: 0.005)
                waited += 1
            }
            guard writer.status == .writing else { return gaveUp() }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: ticks, timescale: scale)) else {
                NSLog("Sonora: a cover movie frame was refused: %@", String(describing: writer.error))
                return gaveUp()
            }
            // Every frame lasts a whole number of ticks, and at least one, so no two share a moment.
            ticks += max(1, Int64((frame.delay * Double(scale)).rounded()))
        }
        writer.endSession(atSourceTime: CMTime(value: ticks, timescale: scale))
        input.markAsFinished()
        let finished: Bool = await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume(returning: writer.status == .completed) }
        }
        if !finished {
            CoverDiag.note(
                "write did not finish status=\(writer.status.rawValue) error=\(String(describing: writer.error))"
            )
            NSLog("Sonora: a cover movie was not finished: %@", String(describing: writer.error))
            try? manager.removeItem(at: file)
        }
        return finished
    }

    /// The picture in `data`, opened for reading without keeping its frames.
    private static func opened(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    /// The size of the first frame of `source`, in pixels.
    private static func size(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = facts[kCGImagePropertyPixelWidth] as? Int, let height = facts[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { return nil }
        return (width, height)
    }

    /// How long the frame at `index` stays, from the file's own timing. A frame with no delay of
    /// its own lasts a fifteenth of a second, and none is shown faster than sixty a second.
    private static func delay(of source: CGImageSource, at index: Int) -> TimeInterval {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let timings: [(dictionary: CFString, unclamped: CFString, clamped: CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
        ]
        for timing in timings {
            guard let list = properties?[timing.dictionary] as? [CFString: Any] else { continue }
            guard let seconds = (list[timing.unclamped] as? NSNumber)?.doubleValue
                ?? (list[timing.clamped] as? NSNumber)?.doubleValue
            else { continue }
            guard seconds.isFinite, seconds > 0 else { return usual }
            return min(mostOne, max(least, seconds))
        }
        return usual
    }

    /// A buffer of the movie's own shape, from the writer's pool where it has one.
    private static func pixelBuffer(_ pool: CVPixelBufferPool?, side: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        if let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let made { return made }
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, side, side, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
            == kCVReturnSuccess
        else { return nil }
        return made
    }

    /// Draws `image` into `buffer`, cut to its middle square and fitted to `side` pixels on each edge.
    private static func draw(_ image: CGImage, into buffer: CVPixelBuffer, side: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: base, width: side, height: side, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let (width, height) = (CGFloat(image.width), CGFloat(image.height))
        let crop = min(width, height)
        let zoom = CGFloat(side) / crop
        context.interpolationQuality = .high
        context.clear(CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(
            image,
            in: CGRect(
                x: -(width - crop) / 2 * zoom, y: -(height - crop) / 2 * zoom, width: width * zoom, height: height * zoom))
    }
}
