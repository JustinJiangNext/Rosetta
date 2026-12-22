/// Each choice identifies an encoder and the settings needed for a usable default.
enum Video: String, CaseIterable {
    case h264 = "H.264", hevc = "H.265", av1 = "AV1", vp8 = "VP8", vp9 = "VP9"
    case mpeg2 = "MPEG-2", mpeg4 = "MPEG-4", proRes = "ProRes", ffv1 = "FFV1"

    /// Match ffprobe codec names independently of the hardware or software encoder.
    var codec: String {
        switch self {
        case .h264: "h264"
        case .hevc: "hevc"
        case .mpeg2: "mpeg2video"
        case .mpeg4: "mpeg4"
        default: rawValue.lowercased()
        }
    }

    /// Return nil when this codec has no Apple hardware encoder.
    var hardware: [String]? {
        switch self {
        case .h264: ["-c:v", "h264_videotoolbox", "-q:v", "65"]
        case .hevc: ["-c:v", "hevc_videotoolbox", "-q:v", "65"]
        case .proRes: ["-c:v", "prores_videotoolbox", "-profile:v", "standard"]
        default: nil
        }
    }

    /// Supply a CPU encoder for every choice, including hardware fallback.
    var software: [String] {
        switch self {
        case .h264: ["-c:v", "libx264", "-preset", "fast"]
        case .hevc: ["-c:v", "libx265", "-preset", "fast"]
        case .av1: ["-c:v", "libsvtav1", "-preset", "8", "-crf", "30"]
        case .vp8: ["-c:v", "libvpx", "-b:v", "2M"]
        case .vp9: ["-c:v", "libvpx-vp9", "-row-mt", "1", "-cpu-used", "3", "-crf", "30", "-b:v", "0"]
        case .mpeg2: ["-c:v", "mpeg2video", "-q:v", "3"]
        case .mpeg4: ["-c:v", "mpeg4", "-q:v", "3"]
        case .proRes: ["-c:v", "prores_ks", "-profile:v", "standard", "-pix_fmt", "yuv422p10le"]
        case .ffv1: ["-c:v", "ffv1", "-level", "3"]
        }
    }
}

/// Pair each audio label with its FFmpeg encoder.
enum Audio: String, CaseIterable {
    case aac = "AAC", mp3 = "MP3", opus = "Opus", flac = "FLAC"
    case vorbis = "Vorbis", pcm = "PCM", ac3 = "AC-3"

    /// Only copy PCM when its sample format matches Rosetta's output.
    var codec: String {
        switch self {
        case .pcm, .ac3: encoder
        default: rawValue.lowercased()
        }
    }

    var encoder: String {
        switch self {
        case .aac: "aac"
        case .mp3: "libmp3lame"
        case .opus: "libopus"
        case .flac: "flac"
        case .vorbis: "libvorbis"
        case .pcm: "pcm_s16le"
        case .ac3: "ac3"
        }
    }
}

/// Define the menu and the muxer constraints in one place. Order sets the defaults.
enum Format: String, CaseIterable {
    case mp4 = "MP4", mkv = "MKV", mov = "MOV", avi = "AVI", webm = "WebM", flv = "FLV"
    case ts = "TS", m4v = "M4V", threeGP = "3GP", mxf = "MXF", wmv = "WMV"
    case gif = "GIF", webp = "WebP", apng = "APNG"
    case srt = "SRT", ass = "ASS", vtt = "WebVTT"

    var ext: String { self == .vtt ? "vtt" : rawValue.lowercased() }
    var isSubtitle: Bool { [.srt, .ass, .vtt].contains(self) }

    /// Select the muxer explicitly, especially for M4V, which also names a raw bitstream.
    var muxer: String {
        switch self {
        case .mkv: "matroska"
        case .ts: "mpegts"
        case .m4v: "mp4"
        case .wmv: "asf"
        case .vtt: "webvtt"
        default: ext
        }
    }

    var videos: [Video] {
        switch self {
        case .mp4, .m4v: [.h264, .hevc, .av1, .vp9, .mpeg2, .mpeg4, .ffv1]
        case .mkv, .avi: Video.allCases
        case .mov: [.h264, .hevc, .mpeg2, .mpeg4, .proRes, .ffv1]
        case .webm: [.vp9, .vp8, .av1]
        case .flv: [.h264, .hevc, .av1, .vp9]
        case .ts: [.h264, .hevc, .mpeg2, .mpeg4]
        case .threeGP: [.h264, .mpeg4]
        case .mxf: [.mpeg2, .h264, .proRes, .ffv1]
        case .wmv: Video.allCases.filter { $0 != .proRes }
        default: []
        }
    }

    var audio: [Audio] {
        switch self {
        case .mp4, .m4v, .mkv: Audio.allCases
        case .mov: [.aac, .mp3, .vorbis, .pcm, .ac3]
        case .avi, .wmv: [.mp3, .aac, .flac, .vorbis, .pcm, .ac3]
        case .webm: [.opus, .vorbis]
        case .flv: [.aac, .mp3, .opus, .flac, .ac3]
        case .ts: [.aac, .mp3, .opus, .ac3]
        case .threeGP: [.aac]
        case .mxf: [.pcm]
        default: []
        }
    }
}

/// Keep the selected codecs valid as the user switches containers.
struct Output: Equatable {
    var format = Format.mp4 {
        didSet {
            if let first = format.videos.first, !format.videos.contains(video) { video = first }
            if let first = format.audio.first, !format.audio.contains(audio) { audio = first }
        }
    }
    var video = Video.h264
    var audio = Audio.aac
    var replace = true

    /// Preserve the existing track selection and copy matching streams independently.
    func streams(copying input: MediaInfo?) -> [String] {
        if format.isSubtitle { return ["-map", "0:s:0", "-c:s", format.muxer] }
        let picture = ["-map", "0:V:0"]
        switch format {
        case .gif:
            let palette = "split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1"
            return picture + ["-vf", palette, "-loop", "0"]
        case .webp: return picture + ["-c:v", "libwebp_anim", "-loop", "0"]
        case .apng: return picture + ["-c:v", "apng", "-plays", "0"]
        default: break
        }

        var args = picture + audioOptions(input) + subtitleOptions(input)
        if input?.video?.codecName == video.codec {
            args += ["-c:v", "copy"]
        } else if video != .ffv1 && video != .proRes {
            args += ["-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2", "-pix_fmt", "yuv420p"]
        }
        if video == .hevc {
            if [.mp4, .mov, .m4v].contains(format) { args += ["-tag:v", "hvc1"] }
            if [.avi, .wmv].contains(format) { args += ["-tag:v", "HEVC"] }
        }
        return args
    }

    /// FLV uses just the first audio track. MXF requires 48 kHz PCM.
    private func audioOptions(_ input: MediaInfo?) -> [String] {
        let tracks = format == .flv ? "0:a:0?" : "0:a?"
        var args = ["-map", tracks, "-c:a", audio.encoder]
        if format == .mxf { args += ["-ar", "48000"] }
        // An empty FLAC flush packet can repeat the final AVI timestamp.
        if format == .avi && audio == .flac { args += ["-bsf:a", "noise=drop=not(size)"] }
        let audioTracks = input?.streams.filter { $0.codecType == "audio" } ?? []
        for (index, track) in audioTracks.enumerated() {
            if format == .flv && index > 0 { break }
            if track.codecName == audio.codec && (format != .mxf || track.sampleRate == "48000") {
                args += ["-c:a:\(index)", "copy"]
            }
        }
        return args
    }

    /// Preserve compatible embedded text and convert other captions to the container default.
    private func subtitleOptions(_ input: MediaInfo?) -> [String] {
        let codec: String
        switch format {
        case .mkv: codec = "ass"
        case .webm: codec = "webvtt"
        case .mov, .mp4, .m4v, .threeGP: codec = "mov_text"
        default: return []
        }
        var args = ["-map", "0:s?", "-c:s", codec]
        let captions = input?.streams.filter { $0.codecType == "subtitle" } ?? []
        for (index, track) in captions.enumerated() {
            if track.codecName == codec || (format == .mkv && track.codecName == "subrip") {
                args += ["-c:s:\(index)", "copy"]
            }
        }
        return args
    }
}
