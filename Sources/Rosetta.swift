import SwiftUI
import UniformTypeIdentifiers

// The Command Line Tools ship the State property wrapper without the newer macro plugin.
typealias ViewState<Value> = State<Value>
private let titleHeight: CGFloat = 32
private let cyan = Color(red: 0.22, green: 0.81, blue: 1)

/// Keep the native window buttons and extend the dark canvas through the title bar.
@main
struct Rosetta: App {
    var body: some Scene {
        Window("Rosetta", id: "main") { Converter().preferredColorScheme(.dark) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
    }
}

/// Load Finder URLs together and keep cursor tracking confined to the drag.
private struct FileDrop: DropDelegate {
    @Binding var cursor: CGPoint?
    let enabled: Bool
    let select: @MainActor ([URL]) -> Void

    /// Reject a second drop while a scan or conversion is active.
    func validateDrop(info: DropInfo) -> Bool { enabled }

    /// Start lighting the tile beneath the incoming drag.
    func dropEntered(info: DropInfo) { cursor = info.location }

    /// Follow movement without polling the pointer.
    func dropUpdated(info: DropInfo) -> DropProposal? {
        cursor = info.location
        return DropProposal(operation: .copy)
    }

    /// Restore the previous arrangement if the pointer leaves.
    func dropExited(info: DropInfo) { cursor = nil }

    /// Start all provider reads during the drop session, then select the paths together.
    func performDrop(info: DropInfo) -> Bool {
        cursor = nil
        let providers = info.itemProviders(for: [.fileURL])
        let urls = AsyncStream<URL?>.makeStream()
        for provider in providers {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                urls.continuation.yield(data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
            }
        }
        Task {
            var paths = [URL]()
            for await url in urls.stream.prefix(providers.count) {
                if let url, url.isFileURL { paths.append(url) }
            }
            if !paths.isEmpty { select(paths) }
        }
        return !providers.isEmpty
    }
}

/// Keep the selected paths separate from the media discovered within them.
struct Converter: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var files: [URL] = []
    @ViewState private var roots: [URL] = []
    @ViewState private var output = Output()
    @ViewState private var scanning = false
    @ViewState private var job: Task<Void, Never>?
    @ViewState private var progress = 0.0
    @ViewState private var status = ""
    @ViewState private var errors: [String] = []
    @ViewState private var showingErrors = false
    @ViewState private var cursor: CGPoint?

    private var busy: Bool { scanning || job != nil }
    private var phase: Phase {
        if cursor != nil { return .dragging }
        if job != nil { return .converting }
        if !errors.isEmpty { return .error }
        if progress == 1 { return .complete }
        return files.isEmpty ? .idle : .selected
    }

    /// Skip loose subtitles for movie output and animations for subtitle extraction.
    private func accepts(_ file: URL) -> Bool {
        output.format.isSubtitle ? !file.isImage : !file.isSubtitle
    }

    private var hasInput: Bool { files.contains(where: accepts) }

    /// Keep the drop area and output controls fixed as the selection changes.
    var body: some View {
        VStack(spacing: 0) {
            dropArea.frame(height: 206)
            progressLine
            controls.padding(.vertical, 24)
            footer.padding(.bottom, 30)
        }
        .padding(.horizontal, 40)
        .frame(width: 640)
        .overlay(alignment: .bottomTrailing) {
            Text("@JustinJiangNext")
                .font(.system(size: 10)).foregroundStyle(Color(white: 0.45))
                .padding(.trailing, 14).padding(.bottom, 8)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .modifier(MouseTrail(enabled: !reduceMotion && cursor == nil, topInset: titleHeight))
        .background { background }
        .tint(cyan)
        .onDrop(of: [.fileURL], delegate: FileDrop(cursor: $cursor, enabled: !busy, select: select))
        .onChange(of: output) {
            if !status.isEmpty && !busy {
                progress = 0
                status = ""
                errors = []
                if files.isEmpty { roots = [] }
            }
        }
        .onDisappear { job?.cancel() }
    }

    /// Map content coordinates into the canvas that extends beneath the title bar.
    private var lightPosition: CGPoint {
        guard let cursor else { return .zero }
        return CGPoint(x: cursor.x, y: cursor.y + titleHeight)
    }

    /// Crossfade state changes and interpolate only the values that actually changed.
    private var background: some View {
        ZStack(alignment: .top) {
            Color.black
            Tessellation(phase: phase, progress: progress, cursor: lightPosition)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: cursor)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: progress)
                .id(phase)
            Text("Rosetta").font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.8)).frame(height: titleHeight)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: phase)
        .ignoresSafeArea()
    }

    /// Use the separator as a progress track without adding another row.
    private var progressLine: some View {
        GeometryReader { geometry in
            Color.white.opacity(0.14).frame(height: 1)
            if job != nil {
                cyan.frame(width: geometry.size.width * progress)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
            }
        }
        .frame(height: 2)
    }

    /// Show the exact dropped path even if its folder contains a single nested file.
    private var source: String {
        roots.count == 1 ? roots[0].path : roots.map(\.lastPathComponent).joined(separator: ", ")
    }

    private var headline: String {
        if phase == .dragging { return "Release to select" }
        if scanning { return "Looking for media…" }
        if job != nil {
            let percent = min(99, Int((progress * 100).rounded()))
            return percent == 0 ? "Converting…" : "Converting \(percent)%"
        }
        if !status.isEmpty { return status }
        if files.isEmpty { return "Drop files or a folder" }
        if !hasInput { return "No matching files for this output" }
        return roots.count == 1 ? roots[0].lastPathComponent : "\(roots.count) items"
    }

    /// Keep the file picker and diagnostics accessible from the same focal area.
    private var dropArea: some View {
        VStack(spacing: 10) {
            if phase != .idle && phase != .dragging && !scanning && errors.isEmpty {
                Text(conversionLabel)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(cyan)
            }
            Text(headline).font(.system(size: 24, weight: .medium)).tracking(-0.5)
                .foregroundStyle(.white).monospacedDigit().lineLimit(1).truncationMode(.middle)
            if !roots.isEmpty && cursor == nil {
                Text(source).font(.system(size: 13)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(source)
            }
            if !busy && cursor == nil {
                HStack(spacing: 20) {
                    if !errors.isEmpty { details }
                    Button(files.isEmpty ? "Browse…" : "Change selection…", action: choose)
                        .keyboardShortcut("o")
                        .focusEffectDisabled()
                }
                .buttonStyle(.plain).foregroundStyle(cyan).font(.system(size: 13, weight: .medium))
            }
        }
        .frame(width: 380)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 10)
    }

    /// Indicate the source type and destination without exposing batch internals.
    private var conversionLabel: String {
        let input: String
        if roots.count != 1 { input = "Files" }
        else if roots[0].hasDirectoryPath || roots[0].ext.isEmpty { input = "Folder" }
        else { input = roots[0].ext.uppercased() }
        return "\(input)  →  \(output.format.rawValue)"
    }

    /// Allow users to inspect and copy the per-file error messages.
    private var details: some View {
        Button("View errors") { showingErrors = true }
            .popover(isPresented: $showingErrors) {
                ScrollView { Text(errors.joined(separator: "\n\n")).textSelection(.enabled).padding() }
                    .frame(width: 420, height: 220)
            }
    }

    /// Use equally sized native menus and omit irrelevant codecs for images and subtitles.
    private var controls: some View {
        HStack(spacing: 16) {
            menu("Output format", $output.format, Format.allCases, breaks: [.gif, .srt])
            if !output.format.videos.isEmpty {
                menu("Video codec", $output.video, output.format.videos)
                menu("Audio codec", $output.audio, output.format.audio)
            }
        }
        .disabled(busy)
    }

    /// Keep the picker selection and accessibility label intact inside a compact menu button.
    private func menu<T: RawRepresentable & Hashable>(
        _ title: String, _ choice: Binding<T>, _ options: [T], breaks: [T] = []
    ) -> some View where T.RawValue == String {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            Menu {
                Picker(title, selection: choice) {
                    ForEach(options, id: \.self) { option in
                        if breaks.contains(option) { Divider() }
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                HStack {
                    Text(choice.wrappedValue.rawValue).fontWeight(.medium)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).frame(height: 32)
                .background(Color(white: 0.105), in: RoundedRectangle(cornerRadius: 7))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel(title).accessibilityValue(choice.wrappedValue.rawValue)
        }
    }

    /// Keep replacement consequences visible alongside the primary action.
    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Replace originals in place", isOn: $output.replace)
                    .toggleStyle(.checkbox).disabled(busy)
                Text(saveDescription).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }
            Spacer()
            if let job {
                Button("Cancel") { job.cancel() }.keyboardShortcut(.cancelAction).controlSize(.large)
            } else {
                Button { job = Task { await convert(files.filter(accepts)) } } label: {
                    Text("Convert").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.black).frame(width: 128, height: 38)
                        .background(cyan)
                }
                .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                .disabled(!hasInput || scanning)
                .background(.black).clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(height: 42)
    }

    private var saveDescription: String {
        if !output.replace { return "Save a separate copy in the same folder." }
        if output.format.isSubtitle { return "Replace subtitle files only. Source videos are kept." }
        if output.format.videos.isEmpty { return "Animations discard audio and subtitles. Originals are deleted." }
        return "Delete originals only after checking the output."
    }

    /// Choose multiple files and folders in one native panel.
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { select(panel.urls) }
    }

    /// Scan off the main thread and choose a subtitle target for subtitle-only selections.
    private func select(_ urls: [URL]) {
        guard !busy else { return }
        roots = urls
        scanning = true
        status = ""
        progress = 0
        errors = []
        Task {
            defer { scanning = false }
            do {
                files = try await Task.detached { try URL.media(in: urls) }.value
                if files.isEmpty { status = "No media found" }
                else if files.allSatisfy(\.isSubtitle) && !output.format.isSubtitle {
                    output.format = files.first?.ext == "srt" ? .vtt : .srt
                }
            } catch {
                files = []
                status = "Couldn’t read selection"
                errors = [error.localizedDescription]
            }
        }
    }

    /// Track the whole batch and retire source paths that may have been replaced.
    private func convert(_ sources: [URL]) async {
        errors = []
        progress = 0
        await output.batch(sources, progress: { progress = $0 }) { error in
            if let error { errors.append(error) }
        }
        progress = Task.isCancelled ? 0 : 1
        status = Task.isCancelled ? "Conversion cancelled" : "Conversion complete"
        if !errors.isEmpty && !Task.isCancelled { status = "Converted \(sources.count - errors.count) of \(sources.count)" }
        if output.replace { files = [] }
        job = nil
    }
}
