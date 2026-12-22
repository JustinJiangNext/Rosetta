import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Report a conversion or selection problem directly in the window.
struct Problem: LocalizedError {
    let message: String
    /// Preserve a readable diagnostic across asynchronous tasks.
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension URL {
    var ext: String { pathExtension.lowercased() }
    var isSubtitle: Bool { ["srt", "ass", "vtt", "webvtt"].contains(ext) }

    var isImage: Bool { ["gif", "png", "apng", "webp"].contains(ext) }

    /// Apply the same selection rules to a direct drop and a directory entry.
    private var isMedia: Bool {
        if !isImage { return isSubtitle || videoExtensions.contains(ext) }
        guard let image = try? imageSource() else { return false }
        return CGImageSourceGetCount(image) > 1
    }

    /// Open an image for lazy frame access.
    func imageSource() throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithURL(self as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { throw Problem("Unreadable image.") }
        return source
    }

    /// Snapshot unique regular files before converting, leaving symlinks and stills alone.
    static func media(in roots: [URL]) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var files = Set<URL>()
        var readError: Error?
        for root in roots {
            let info = try root.resourceValues(forKeys: keys)
            if info.isSymbolicLink == true { continue }
            if info.isDirectory != true {
                if info.isRegularFile == true && root.isMedia { files.insert(root.standardizedFileURL) }
                continue
            }
            guard let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, error in readError = error; return false }
            ) else { throw Problem("Couldn’t read \(root.lastPathComponent).") }
            for case let file as URL in entries {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true, file.isMedia else { continue }
                files.insert(file.standardizedFileURL)
            }
            if let readError { throw readError }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// ImageIO composites animated WebP frames that FFmpeg 8 cannot demux.
    func ffmpegInput(in directory: URL) throws -> URL {
        guard ext == "webp" else { return self }
        let source = try imageSource()
        let count = CGImageSourceGetCount(source)
        let input = directory.appendingPathComponent("input.apng")
        guard let writer = CGImageDestinationCreateWithURL(input as CFURL, UTType.png.identifier as CFString, count, nil)
        else { throw Problem("Couldn’t prepare the WebP animation.") }
        for index in 0..<count {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                    throw Problem("Unreadable WebP frame \(index + 1).")
                }
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
                let webp = properties?[kCGImagePropertyWebPDictionary as String] as? [String: Double]
                let delay = webp?[kCGImagePropertyWebPUnclampedDelayTime as String] ?? 0.1
                let timing = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay]]
                CGImageDestinationAddImage(writer, frame, timing as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(writer) else { throw Problem("Couldn’t decode the WebP animation.") }
        return input
    }
}

private let videoExtensions = Set(Format.allCases.filter { !$0.videos.isEmpty }.map(\.ext))
    .union(["mts", "m2ts", "mpg", "mpeg", "m2v", "3g2", "asf", "vob", "ogv", "mjpeg", "h264", "h265", "hevc", "ivf"])
