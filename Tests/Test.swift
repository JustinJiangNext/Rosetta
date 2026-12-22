import Foundation
import ImageIO

/// Exercise the production converter with disposable local fixtures.
@main
enum Test {
    /// Fail the suite on an unexpected conversion result.
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Problem(message) }
    }

    /// Build a short video with audio plus a separate subtitle file in a nested folder.
    static func fixtures(in directory: URL) throws -> (URL, URL) {
        let folder = directory.appendingPathComponent("Nested folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("Film 'A'.MP4")
        let subtitle = folder.appendingPathComponent("Titles.srt")
        try "1\n00:00:00,000 --> 00:00:00,300\nHello\n".write(to: subtitle, atomically: true, encoding: .utf8)
        try generate(["-f", "lavfi", "-i", "testsrc2=s=320x240:r=25:d=0.4",
                      "-f", "lavfi", "-i", "sine=d=0.4", "-i", subtitle.path,
                      "-c:v", "libx264", "-c:a", "aac", "-c:s", "mov_text", video.path])
        return (video, subtitle)
    }

    /// Generate only synthetic media, refusing to overwrite existing files.
    static func generate(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = try ffmpegExecutable()
        process.arguments = ["-v", "error", "-n"] + arguments
        try process.run()
        process.waitUntilExit()
        try expect(process.terminationStatus == 0, "Fixture creation failed")
    }

    /// Exercise the folder queue, skipped files, failed siblings, cancellation, and low-rate MXF.
    @MainActor
    static func batch(in folder: URL) async throws {
        let (movie, _) = try fixtures(in: folder)
        let animation = folder.appendingPathComponent("Odd.apng")
        let still = folder.appendingPathComponent("Still.png")
        let broken = folder.appendingPathComponent("Broken.mov")
        try generate(["-f", "lavfi", "-i", "testsrc=s=161x95:r=12:d=0.6", animation.path])
        try generate(["-i", animation.path, "-frames:v", "1", still.path])
        try Data("invalid".utf8).write(to: broken)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Link.mp4"), withDestinationURL: movie)
        let inputs = try URL.media(in: [folder, movie, still]).filter { !$0.isSubtitle }
        try expect(Set(inputs) == [movie, broken, animation], "Unexpected folder contents")
        var output = Output()
        output.format = .mxf
        output.replace = false
        var reports = [String?]()
        var fractions = [Double]()
        await output.batch(inputs, progress: { fractions.append($0) }) { reports.append($0) }
        try expect(fractions == fractions.sorted() && abs((fractions.last ?? 0) - 1) < 1e-9, "Progress must increase to completion")
        try expect(fractions.count > inputs.count, "Missing encoder progress between file completions")
        let errors = reports.compactMap { $0 }
        try expect(reports.count == 3 && errors.count == 1 && errors[0].contains("Broken.mov"), "Batch failed: \(errors)")
        let before = try Data(contentsOf: movie)
        let task = Task { try await Output().convert(movie) }
        task.cancel()
        do {
            _ = try await task.value
            throw Problem("Cancelled job finished")
        } catch is CancellationError {}
        try expect(try Data(contentsOf: movie) == before, "Cancelled job changed its source")
    }

    /// Round-trip each container and animation and cover all video and audio encoders.
    static func roundTrips(_ source: URL) async throws {
        var output = Output()
        output.replace = false
        for format in Format.allCases where !format.isSubtitle {
            output.format = format
            let result = try await output.convert(source)
            try expect(result.ext == format.ext && result != source, "Wrong output path")
            if format == .webp {
                try expect(CGImageSourceGetCount(result.imageSource()) == 10, "WebP frames missing")
            }
            var back = Output()
            back.replace = false
            _ = try await back.convert(result)
            print("Round trip", format.rawValue)
        }
        for format in Format.allCases where !format.videos.isEmpty {
            output.format = format
            let videos = format.videos, audio = format.audio
            for index in 0..<max(videos.count, audio.count) {
                output.video = videos[index % videos.count]
                output.audio = audio[index % audio.count]
                _ = try await output.convert(source)
            }
            print("Codecs", format.rawValue)
        }
    }

    /// Test extraction and standalone subtitle conversion without removing the movie.
    static func subtitles(_ source: URL, _ title: URL) async throws {
        var output = Output()
        output.format = .srt
        let text = try await output.convert(source)
        try expect(try String(contentsOf: text, encoding: .utf8).contains("Hello"), "Missing cue")
        output.format = .ass
        let ass = try await output.convert(title)
        output.format = .vtt
        let vtt = try await output.convert(ass)
        try expect(try String(contentsOf: vtt, encoding: .utf8).contains("Hello"), "Lost subtitle")
        try expect(FileManager.default.fileExists(atPath: source.path), "Extraction removed the movie")
    }

    /// Verify same-name replacement, conflict handling, failure cleanup and extension changes.
    static func replacement(_ source: URL) async throws {
        var output = Output()
        let manager = FileManager.default
        let movie = try await output.convert(source)
        try expect(movie == source, "Same-format replacement renamed the source")
        let before = try Data(contentsOf: source)
        let collision = source.deletingPathExtension().appendingPathExtension("mov")
        let sentinel = Data("existing file".utf8)
        try sentinel.write(to: collision)
        output.format = .mov
        for file in [source, collision] {
            do {
                _ = try await output.convert(file)
            } catch is Problem { continue }
            throw Problem("Unexpected success for \(file.path)")
        }
        try expect(try Data(contentsOf: source) == before, "Changed original after failure")
        try expect(try Data(contentsOf: collision) == sentinel, "Overwrote a different file")
        output.format = .mkv
        let new = try await output.convert(source)
        try expect(!manager.fileExists(atPath: source.path) && new.ext == "mkv", "Original still present")
        let names = try manager.contentsOfDirectory(atPath: source.deletingLastPathComponent().path)
        try expect(!names.contains { $0.hasPrefix(".rosetta-") }, "Leaked a staging directory")
    }

    /// Run the integration checks in isolation and remove only their temporary tree.
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (source, title) = try fixtures(in: root)
        try expect(Set(try URL.media(in: [root, source])) == [source, title], "Wrong scan result")
        try await replacement(source)
        let (movie, text) = try fixtures(in: root.appendingPathComponent("batch"))
        try await subtitles(movie, text)
        try await batch(in: root.appendingPathComponent("queue"))
        try await roundTrips(movie)
        print("Passed")
    }
}
