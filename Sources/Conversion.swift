import Foundation
import ImageIO

typealias ProgressUpdate = @MainActor @Sendable (Double) -> Void

/// Use the same Homebrew binary in Finder and in tests, preferring the full codec set.
func ffmpegExecutable() throws -> URL {
    let paths = ["/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg", "/usr/local/opt/ffmpeg-full/bin/ffmpeg",
                 "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    guard let path = paths.first(where: FileManager.default.isExecutableFile) else {
        throw Problem("FFmpeg is missing. Install it with brew install ffmpeg-full.")
    }
    return URL(fileURLWithPath: path)
}

/// Drain diagnostics independently so FFmpeg's machine-readable output stays clean.
private func run<T>(_ tool: URL, _ arguments: [String], read: (FileHandle) async throws -> T) async throws -> T {
    let process = Process()
    let output = Pipe(), errors = Pipe()
    process.executableURL = tool
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = errors
    // The async reader can resume on a different run loop from the one that launched the child.
    let (exit, signal) = AsyncStream<Int32>.makeStream()
    process.terminationHandler = { signal.yield($0.terminationStatus); signal.finish() }
    try Task.checkCancellation()
    try process.run()
    return try await withTaskCancellationHandler {
        async let diagnostics = errors.fileHandleForReading.readToEnd()
        let result = try await read(output.fileHandleForReading)
        let message = try await diagnostics ?? Data()
        let status = await exit.first { _ in true }
        try Task.checkCancellation()
        if status != 0 {
            let lines = String(decoding: message, as: UTF8.self).split(separator: "\n")
            let error = lines.first { $0.contains("[error]") || $0.contains("[fatal]") } ?? lines.first
            throw Problem(error.map(String.init) ?? "\(tool.lastPathComponent) failed.")
        }
        return result
    } onCancel: {
        if process.isRunning { process.terminate() }
    }
}

/// Probe once for both stream selection and the duration of the input timeline.
struct MediaInfo: Decodable {
    /// Container timing can be absent for elementary streams.
    struct Container: Decodable { let duration: String? }

    /// Read only the stream fields used for copying and timing.
    struct Track: Decodable {
        let codecType: String
        let codecName: String?
        let sampleRate: String?
        let duration: String?
        let disposition: [String: Int]?
    }
    let streams: [Track]
    let format: Container?

    /// Match FFmpeg's 0:V:0 mapping, which skips album art and thumbnails.
    var video: Track? {
        streams.first { $0.codecType == "video" && $0.disposition?.values.contains(1) != true }
    }

    /// Prefer the container duration and fall back to the longest reported stream.
    var duration: Double? {
        if let seconds = format?.duration.flatMap(Double.init), seconds > 0, seconds.isFinite { return seconds }
        return streams.compactMap { $0.duration.flatMap(Double.init) }.filter { $0 > 0 && $0.isFinite }.max()
    }

    /// Missing metadata disables copying and time estimates, leaving normal encoding available.
    static func probe(_ input: URL) async throws -> MediaInfo {
        let tool = try ffmpegExecutable().deletingLastPathComponent().appendingPathComponent("ffprobe")
        let fields = "format=duration:stream=codec_type,codec_name,sample_rate,duration"
            + ":stream_disposition=attached_pic,timed_thumbnails,still_image"
        let data = try await run(tool, ["-v", "error", "-show_entries", fields, "-of", "json", input.path]) {
            try $0.readToEnd() ?? Data()
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(MediaInfo.self, from: data)
    }
}

/// Accept only increasing output timestamps. Completion belongs to the verified file install.
struct EncodeProgress {
    let duration: Double?
    private(set) var fraction = 0.0

    /// Reject malformed, duplicate and regressing timestamps across encoder retries.
    mutating func read(_ line: String) -> Double? {
        guard let duration, duration > 0, line.hasPrefix("out_time_us="),
              let us = Double(line.dropFirst("out_time_us=".count)), us.isFinite else { return nil }
        let next = min(0.99, us / 1_000_000 / duration)
        guard next > fraction else { return nil }
        fraction = next
        return next
    }
}

/// Read complete progress lines as FFmpeg emits them, including the final short-file report.
private func ffmpeg(_ arguments: [String], progress: ((String) async -> Void)? = nil) async throws {
    var options = ["-nostdin", "-v", "level+error", "-nostats", "-xerror", "-abort_on", "empty_output"]
    if progress != nil { options += ["-stats_period", "0.15", "-progress", "pipe:1"] }
    try await run(ffmpegExecutable(), options + arguments) { output in
        var pending = Data()
        while case let chunk = output.availableData, !chunk.isEmpty {
            guard let progress else { continue }
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                await progress(String(decoding: pending[..<end], as: UTF8.self))
                pending.removeSubrange(...end)
            }
        }
    }
}

extension Output {
    /// Run two files at a time. Count each equally and avoid double-counting encoder retries.
    @MainActor
    func batch(_ files: [URL], progress: @escaping ProgressUpdate = { _ in }, report: (String?) -> Void) async {
        var total = 0.0
        /// Report each completed attempt independently so a failure never blocks its siblings.
        let run: @MainActor @Sendable (URL) async -> String? = { file in
            var last = 0.0
            let update: ProgressUpdate = { fraction in
                guard fraction > last else { return }
                total += (fraction - last) / Double(files.count)
                last = fraction
                progress(min(total, 1))
            }
            do {
                _ = try await convert(file, progress: update)
                return nil
            } catch {
                if !Task.isCancelled { update(1) }
                return "\(file.path)\n\(error.localizedDescription)"
            }
        }
        await withTaskGroup(of: String?.self) { group in
            var pending = files.dropFirst(2).makeIterator()
            for file in files.prefix(2) { group.addTask { await run(file) } }
            for await error in group {
                if Task.isCancelled { break }
                report(error)
                if let file = pending.next() { group.addTask { await run(file) } }
            }
        }
    }

    /// Copy video without filters or decoder setup. Only encoding uses VideoToolbox and CPU fallback.
    private func encode(_ input: URL, to file: URL, mapping: [String], progress: ((String) async -> Void)?) async throws {
        let start = ["-y", "-i", input.path] + mapping
        let end = ["-f", format.muxer, file.path]
        if format.videos.isEmpty || mapping.contains("-c:v") {
            return try await ffmpeg(start + end, progress: progress)
        }
        if let hardware = video.hardware {
            do {
                return try await ffmpeg(["-hwaccel", "auto"] + start + hardware + end, progress: progress)
            } catch is Problem {
                // A busy or unsupported media engine can fail after opening the output.
            }
        }
        do { try await ffmpeg(start + video.software + end, progress: progress) }
        catch let error as Problem where format == .mxf && error.message.contains("Unsupported frame rate") {
            try await ffmpeg(start + video.software + ["-r", "30"] + end, progress: progress)
        }
    }

    /// Retry without copying if a muxer rejects the source profile or the result cannot be read.
    private func render(_ input: URL, to file: URL, progress: ProgressUpdate?) async throws {
        let info = try? await MediaInfo.probe(input)
        try Task.checkCancellation()
        var meter = EncodeProgress(duration: info?.duration)
        let receive: (String) async -> Void = { line in
            if let fraction = meter.read(line) { await progress?(fraction) }
        }
        let mapping = streams(copying: info)
        do {
            try await encode(input, to: file, mapping: mapping, progress: receive)
            try await verify(file)
        } catch is Problem where mapping.contains("copy") {
            try await encode(input, to: file, mapping: streams(copying: nil), progress: receive)
            try await verify(file)
        }
    }

    /// Require a decodable first picture or a nonempty subtitle stream before committing.
    private func verify(_ file: URL) async throws {
        if format == .webp {
            let image = try file.imageSource()
            guard CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else { throw Problem("Invalid WebP output.") }
            return
        }
        let check = format.isSubtitle
            ? ["-map", "0:s:0", "-c:s", "srt", "-f", "srt", "-"]
            : ["-map", "0:V:0", "-frames:v", "1", "-f", "null", "-"]
        try await ffmpeg(["-i", file.path] + check)
    }

    /// Stage on the same volume. Never delete a video when extracting its subtitles.
    func convert(_ source: URL, progress: ProgressUpdate? = nil) async throws -> URL {
        let manager = FileManager.default
        let folder = source.deletingLastPathComponent().appendingPathComponent(".rosetta-\(UUID())")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("output.\(format.ext)")
        let original = try source.snapshot()
        let input = try source.ffmpegInput(in: folder)
        try await render(input, to: temporary, progress: progress)
        try Task.checkCancellation()
        let replacing = replace && (!format.isSubtitle || source.isSubtitle)
        if replacing, try source.snapshot() != original {
            throw Problem("The source changed during conversion. It was left untouched.")
        }
        let saved = try source.install(temporary, replacing: replacing)
        await progress?(1)
        return saved
    }
}

private extension URL {
    /// Read identity, size and modification time afresh, without URL resource caching.
    func snapshot() throws -> (ino_t, off_t, time_t, Int) {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Problem("Expected a regular file.") }
        return (info.st_ino, info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
    }

    /// Rename atomically over the original only. Reserve every other name exclusively.
    func install(_ temporary: URL, replacing: Bool) throws -> URL {
        let base = deletingPathExtension()
        let samePath = replacing && ext == temporary.ext
        var destination = samePath ? self : base.appendingPathExtension(temporary.ext)
        var number = 2
        while renamex_np(temporary.path, destination.path, samePath ? 0 : UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            if replacing { throw Problem("\(destination.lastPathComponent) already exists. The original was kept.") }
            destination = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent) \(number).\(temporary.ext)")
            number += 1
        }
        if replacing && !samePath && unlink(path) != 0 {
            throw Problem("Saved \(destination.lastPathComponent), but couldn’t remove the original.")
        }
        return destination
    }
}
