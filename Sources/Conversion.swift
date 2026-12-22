import Foundation
import ImageIO

typealias ProgressUpdate = @MainActor @Sendable (Double) -> Void

/// Read the input duration and timestamp records from the same FFmpeg process.
private struct EncodeLog {
    var error: String?
    private var duration = 0.0

    /// Reserve 100% for successful verification. Unknown durations advance on file completion.
    mutating func read(_ line: String) -> Double? {
        if error == nil, line.contains("[error]") || line.contains("[fatal]") {
            error = line
        }
        if line.hasPrefix("[info]   Duration: ") {
            let time = line.dropFirst("[info]   Duration: ".count).prefix { $0 != "," }
            duration = time.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
        }
        guard duration > 0, line.hasPrefix("out_time_us="),
              let us = Double(line.dropFirst("out_time_us=".count)) else { return nil }
        return min(0.99, max(0, us / (duration * 1_000_000)))
    }
}

/// Use the same Homebrew binary in Finder and in tests, preferring the full codec set.
func ffmpegExecutable() throws -> URL {
    let paths = ["/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg", "/usr/local/opt/ffmpeg-full/bin/ffmpeg",
                 "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    guard let path = paths.first(where: FileManager.default.isExecutableFile) else {
        throw Problem("FFmpeg is missing. Install it with brew install ffmpeg-full.")
    }
    return URL(fileURLWithPath: path)
}

/// Drain diagnostics throughout the encode and stop the child process on cancellation.
private func ffmpeg(_ arguments: [String], progress: ProgressUpdate? = nil) async throws {
    let process = Process()
    let diagnostics = Pipe()
    let logging = progress == nil ? ["-loglevel", "level+error"] : ["-loglevel", "level+info", "-progress", "pipe:2"]
    process.executableURL = try ffmpegExecutable()
    process.arguments = ["-nostdin", "-hide_banner", "-nostats", "-xerror", "-abort_on", "empty_output"] + logging + arguments
    process.standardError = diagnostics
    process.standardOutput = FileHandle.nullDevice
    try Task.checkCancellation()
    try process.run()
    try await withTaskCancellationHandler {
        var log = EncodeLog()
        var pending = Data()
        while case let chunk = diagnostics.fileHandleForReading.availableData, !chunk.isEmpty {
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<end], as: UTF8.self)
                pending.removeSubrange(...end)
                if let fraction = log.read(line) { await progress?(fraction) }
            }
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationStatus != 0 { throw Problem(log.error ?? "FFmpeg failed.") }
    } onCancel: {
        if process.isRunning { process.terminate() }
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
            defer { if !Task.isCancelled { update(1) } }
            do {
                _ = try await convert(file, progress: update)
                return nil
            } catch {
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

    /// Encode into private storage. Retry failed Apple hardware encodes on the CPU.
    private func encode(_ input: URL, to temporary: URL, progress: ProgressUpdate?) async throws {
        let start = ["-y", "-i", input.path] + streams
        let end = ["-f", format.muxer, temporary.path]
        if format.videos.isEmpty { return try await ffmpeg(start + end, progress: progress) }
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
        try await encode(input, to: temporary, progress: progress)
        try await verify(temporary)
        try Task.checkCancellation()
        let replacing = replace && (!format.isSubtitle || source.isSubtitle)
        if replacing, try source.snapshot() != original {
            throw Problem("The source changed during conversion. It was left untouched.")
        }
        return try source.install(temporary, replacing: replacing)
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
