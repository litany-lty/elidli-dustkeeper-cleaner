import AVFoundation
import CoreImage
import ImageIO

struct RenderSequence: Decodable {
    struct Video: Decodable, Identifiable {
        let path: String
        let ticket: String?
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
    }

    let source, project, folder: String
    let count: Int
    let newest: Date
    let samples: [String]
    let videos: [Video]
}

struct FrameComparison {
    let originals: [CGImage]
    var video: RenderSequence.Video?
    var decoded: [CGImage] = []
    var videoCount: Int?
    var difference: Double?

    // A conservative veto, not proof that the full sequence is identical.
    var similar: Bool { (difference ?? .infinity) <= 12 }

    func canStage(_ frames: RenderSequence, video: RenderSequence.Video) -> Bool {
        guard let ticket = video.ticket, ticket.hasPrefix("frames-"),
              self.video?.ticket == ticket, self.video?.path == video.path,
              frames.videos.contains(where: { $0.path == video.path && $0.ticket == ticket }) else { return false }
        return similar && originals.count == 3 && decoded.count == 3 && videoCount == frames.count
    }

    // Opening a project is the first point at which media is read. Keep
    // decoding off the main thread and retain only three reduced images.
    static func read(_ frames: RenderSequence, video: RenderSequence.Video?) async -> FrameComparison {
        let worker = Task.detached(priority: .userInitiated) {
            var result = FrameComparison(originals: frames.samples.compactMap(thumbnail))
            if result.originals.count != 3 || Task.isCancelled { return result }
            if let video {
                result.video = video
            } else {
                result.video = await closestVideo(frames, originals: result.originals)
            }
            guard !Task.isCancelled, let choice = result.video, let url = localURL(choice.path) else { return result }
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let transform = try? await track.load(.preferredTransform),
                  let reader = try? AVAssetReader(asset: asset) else { return result }
            let settings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return result }
            reader.add(output)
            guard reader.startReading() else { return result }

            let indices: Set<Int> = [0, frames.count / 2, frames.count - 1]
            var count = 0
            while let sample = output.copyNextSampleBuffer() {
                if Task.isCancelled {
                    reader.cancelReading()
                    return result
                }
                if indices.contains(count), let buffer = CMSampleBufferGetImageBuffer(sample) {
                    let image = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
                    let scale = min(1, 540 / max(image.extent.width, image.extent.height))
                    let reduced = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    if let still = context.createCGImage(reduced, from: reduced.extent) {
                        result.decoded.append(still)
                    }
                }
                count += 1
            }
            if reader.status == .completed {
                result.videoCount = count
                result.difference = distance(result.originals, result.decoded)
            }
            return result
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    // Rank likely edits by inexpensive seeks. Only the selected video gets
    // a full decode, which supplies the actual count and comparison images.
    private static func closestVideo(_ frames: RenderSequence, originals: [CGImage]) async -> RenderSequence.Video? {
        guard frames.videos.count > 1 else { return frames.videos.first }
        var best = frames.videos.first
        var score = Double.infinity
        for candidate in frames.videos {
            if Task.isCancelled { return nil }
            guard let url = localURL(candidate.path) else { continue }
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let fps = try? await track.load(.nominalFrameRate), fps > 0,
                  let range = try? await track.load(.timeRange),
                  abs(range.duration.seconds * Double(fps) - Double(frames.count)) < 2 else { continue }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 160, height: 160)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var samples: [CGImage] = []
            for index in [0, frames.count / 2, frames.count - 1] {
                if Task.isCancelled { return nil }
                let sampleTime = range.start + CMTime(seconds: (Double(index) + 0.5) / Double(fps), preferredTimescale: 60000)
                if let sample = try? await generator.image(at: sampleTime) { samples.append(sample.image) }
            }
            if let delta = distance(originals, samples), delta < score {
                best = candidate
                score = delta
            }
        }
        return best
    }

    // Mean absolute RGB difference on a small grid tolerates encoding noise.
    // Use the worst of the three comparisons so two black fades cannot hide
    // a different middle shot.
    private static func distance(_ left: [CGImage], _ right: [CGImage]) -> Double? {
        guard left.count == 3, right.count == 3 else { return nil }
        var worst = 0.0
        for (a, b) in zip(left, right) {
            let aspect = Double(a.width * b.height) / Double(b.width * a.height)
            guard abs(aspect - 1) < 0.015, let x = grid(a), let y = grid(b) else { return nil }
            let sum = zip(x, y).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            worst = max(worst, Double(sum) / Double(32 * 32 * 3))
        }
        return worst
    }

    private static func grid(_ image: CGImage) -> [UInt8]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        return Array(UnsafeRawBufferPointer(start: buffer, count: 4096))
    }

    private static func localURL(_ path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), url.resolvingSymlinksInPath().path == path,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey]),
              values.isRegularFile == true, values.isUbiquitousItem != true else { return nil }
        return url
    }

    private static func thumbnail(_ path: String) -> CGImage? {
        guard !Task.isCancelled, let url = localURL(path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 540,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
