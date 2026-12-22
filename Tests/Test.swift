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

    /// Read the encoded packets without container headers or timestamps.
    static func packets(_ file: URL, _ stream: String) throws -> Data {
        let raw = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: raw) }
        try generate(["-i", file.path, "-map", "0:\(stream)", "-c", "copy", "-f", "data", raw.path])
        return try Data(contentsOf: raw)
    }

    /// A container change must preserve both streams, and a codec change only affects that track.
    @MainActor
    static func remux(_ movie: URL) async throws {
        let video = try packets(movie, "v:0"), audio = try packets(movie, "a:0")
        var output = Output()
        output.format = .mov
        output.replace = false
        var fractions = [Double]()
        let copy = try await output.convert(movie) { fractions.append($0) }
        try expect(try packets(copy, "v:0") == video && packets(copy, "a:0") == audio, "Remux changed packets")
        try expect(fractions.last == 1 && fractions.dropLast().contains { $0 > 0 && $0 < 1 }, "Missing remux progress")

        output.audio = .pcm
        let pcm = try await output.convert(movie)
        try expect(try packets(pcm, "v:0") == video, "Audio change re-encoded video")
        let info = try await MediaInfo.probe(pcm)
        try expect(info.streams.contains { $0.codecName == "pcm_s16le" }, "Audio did not change")

        output.audio = .aac
        output.video = .mpeg4
        let mpeg = try await output.convert(movie)
        try expect(try packets(mpeg, "a:0") == audio, "Video change re-encoded audio")
        let changed = try await MediaInfo.probe(mpeg)
        try expect(changed.video?.codecName == "mpeg4", "Video did not change")
    }

    /// Keep matching audio packets even when a second audio track needs encoding.
    static func mixedAudio(_ movie: URL) async throws {
        let mixed = movie.deletingLastPathComponent().appendingPathComponent("Mixed.mov")
        try generate(["-i", movie.path, "-map", "0:v", "-map", "0:a", "-map", "0:a",
                      "-c", "copy", "-c:a:1", "pcm_s16le", mixed.path])
        var output = Output()
        output.replace = false
        let result = try await output.convert(mixed)
        let info = try await MediaInfo.probe(result)
        let audio = info.streams.filter { $0.codecType == "audio" }
        try expect(audio.map(\.codecName) == ["aac", "aac"], "Missing or mismatched audio track")
        try expect(try packets(mixed, "a:0") == packets(result, "a:0"), "Re-encoded the matching audio track")
    }

    /// MXF rejects a 12 fps stream copy. The retry must produce a readable H.264 movie.
    static func remuxFallback(in folder: URL) async throws {
        let movie = folder.appendingPathComponent("Slow.mp4")
        try generate(["-f", "lavfi", "-i", "testsrc2=s=320x240:r=12:d=0.6", "-c:v", "libx264", movie.path])
        var output = Output()
        output.format = .mxf
        output.replace = false
        let result = try await output.convert(movie)
        let info = try await MediaInfo.probe(result)
        try expect(info.video?.codecName == "h264", "MXF retry changed the codec")
    }

    /// Only valid microsecond timestamps advance the meter, even when a retry restarts at zero.
    static func progress() throws {
        var meter = EncodeProgress(duration: 2.5)
        let lines = ["out_time_us=N/A", "out_time_us=-1", "out_time_us=500000", "out_time_ms=500000",
                     "out_time_us=500000", "out_time_us=100", "out_time_us=1875000", "out_time_us=2700000", "progress=end"]
        try expect(lines.compactMap { meter.read($0) } == [0.2, 0.75, 0.99], "Wrong progress or premature completion")
        var unknown = EncodeProgress(duration: nil)
        try expect(unknown.read("out_time_us=1000") == nil, "Invented a duration")
        let counts = ["frame=0", "frame=12", "frame=N/A", "fps=60", "frame=12", "frame=4", "frame=15"]
        try expect(counts.compactMap { unknown.frameDelta($0) } == [12, 3], "Wrong frame count after retry")
    }

    /// Compare aggregate FPS over full windows and stop one slot below the plateau.
    static func concurrency() throws {
        var queue = BatchConcurrency(processors: 14, now: 0)
        queue.record(350, at: 1)
        try expect(queue.limit == 2, "Started a trial before the baseline was ready")
        queue.record(700, at: 3)
        try expect(queue.limit == 3, "Did not try a third job at 350 FPS")
        queue.record(398 * 3, at: 6)
        try expect(queue.limit == 4, "Did not continue after a meaningful gain")
        queue.record(405 * 3, at: 9)
        try expect(queue.limit == 3, "Kept a fourth job for a 1.8% gain")
        queue.record(398 * 3, at: 12)
        try expect(queue.limit == 3, "Repeated a rejected trial")

        var bounded = BatchConcurrency(processors: 8, now: 0)
        for i in 1...4 { bounded.record(300 * i, at: Double(i * 3)) }
        try expect(bounded.limit == 4, "Exceeded the processor budget")

        var slower = BatchConcurrency(processors: 6, now: 0)
        slower.record(300, at: 3)
        slower.record(360, at: 7)
        try expect(slower.limit == 2, "Ignored a throughput drop in a longer window")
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
        try progress()
        try concurrency()
        try await replacement(source)
        let (movie, text) = try fixtures(in: root.appendingPathComponent("batch"))
        try await remux(movie)
        try await mixedAudio(movie)
        try await remuxFallback(in: root)
        try await subtitles(movie, text)
        try await batch(in: root.appendingPathComponent("queue"))
        try await roundTrips(movie)
        print("Passed")
    }
}
