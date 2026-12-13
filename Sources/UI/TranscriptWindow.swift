import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Transcript Window: searchable, timestamped text from existing captions

@MainActor
final class TranscriptModel: ObservableObject {
    enum Phase {
        case loading
        case ready(TranscriptDocument)
        case unavailable(String)
    }

    @Published var phase: Phase = .loading
    @Published var query: String = ""
    @Published var lang: String = ""

    let title: String
    let langs: [String]
    private let info: MediaInfo?
    private var loadTask: Task<Void, Never>?

    init(info: MediaInfo, preferredLangs: String) {
        self.info = info
        self.title = info.title
        self.langs = Transcript.availableLangs(info.subtitles)
        let wanted = preferredLangs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        self.lang = wanted.first(where: { w in langs.contains { $0 == w || $0.hasPrefix(w + "-") } }) ?? ""
        reload()
    }

    init(file: URL) {
        self.info = nil
        self.title = file.lastPathComponent
        self.langs = []
        do {
            phase = .ready(try Transcript.load(file: file))
        } catch {
            phase = .unavailable(Self.message(for: error))
        }
    }

    var cues: [TranscriptCue] {
        guard case .ready(let doc) = phase else { return [] }
        return Transcript.filtered(doc.cues, query: query)
    }

    func reload() {
        guard let info else { return }
        loadTask?.cancel()
        phase = .loading
        let lang = self.lang
        loadTask = Task {
            let settings = Settings.load()
            let client = DownloadEngine().makeClient(settings: settings, options: DownloadRequestOptions.from(settings: settings))
            let next: Phase
            do {
                next = .ready(try await Transcript.load(info: info, lang: lang, client: client))
            } catch {
                next = .unavailable(Self.message(for: error))
            }
            guard !Task.isCancelled else { return }
            phase = next
        }
    }

    func copyVisible() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Transcript.timestampedText(cues), forType: .string)
    }

    func exportPlainText() {
        guard case .ready(let doc) = phase else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = FormatHelpers.sanitizeFilename(title) + ".txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data((Transcript.plainText(doc.cues) + "\n").utf8).write(to: url, options: .atomic)
    }

    private static func message(for error: Error) -> String {
        let text = error.localizedDescription
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }
}

struct TranscriptView: View {
    @ObservedObject var model: TranscriptModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transcript", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if model.langs.count > 1 {
                    Picker("Language", selection: $model.lang) {
                        Text("Auto").tag("")
                        ForEach(model.langs, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 96)
                    .controlSize(.small)
                    .onChange(of: model.lang) { _, _ in model.reload() }
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            content

            HStack(spacing: 10) {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy") { model.copyVisible() }
                    .disabled(model.cues.isEmpty)
                Button("Export Text…") { model.exportPlainText() }
                    .disabled(!isReady)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(minWidth: 460, minHeight: 360)
        .background(Color(red: 0.06, green: 0.06, blue: 0.07))
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            centered { ProgressView().controlSize(.small) }
        case .unavailable(let message):
            centered {
                VStack(spacing: 6) {
                    Image(systemName: "captions.bubble").font(.system(size: 24)).foregroundStyle(.secondary)
                    Text("Transcript unavailable").font(.system(size: 13, weight: .semibold))
                    Text(message).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        case .ready:
            if model.cues.isEmpty {
                centered { Text("No lines match “\(model.query)”.").font(.system(size: 12)).foregroundStyle(.secondary) }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(model.cues.enumerated()), id: \.offset) { _, cue in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(Transcript.stamp(cue.start))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 56, alignment: .trailing)
                                Text(cue.text)
                                    .font(.system(size: 12.5))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var isReady: Bool {
        if case .ready = model.phase { return true }
        return false
    }

    private var status: String {
        guard case .ready(let doc) = model.phase else { return model.title }
        let source = doc.lang.isEmpty ? doc.name : doc.lang + (doc.isAutoGenerated ? " (auto)" : "")
        let shown = model.query.trimmingCharacters(in: .whitespaces).isEmpty
            ? "\(doc.cues.count) lines"
            : "\(model.cues.count) of \(doc.cues.count) lines"
        return "\(shown) · \(source)"
    }

    private func centered<V: View>(@ViewBuilder _ v: () -> V) -> some View {
        VStack { Spacer(); HStack { Spacer(); v(); Spacer() }; Spacer() }
    }
}

@MainActor
public final class TranscriptWindowController {
    public static let shared = TranscriptWindowController()
    private(set) var window: NSWindow?

    public func show(info: MediaInfo, preferredLangs: String) {
        present(TranscriptModel(info: info, preferredLangs: preferredLangs))
    }

    public func show(file: URL) {
        present(TranscriptModel(file: file))
    }

    /// Lets the user pick a local `.vtt`, `.srt` or caption XML file; nothing leaves the Mac.
    public func openCaptionFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["vtt", "srt", "xml", "srv3"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        show(file: url)
    }

    private func present(_ model: TranscriptModel) {
        let win = window ?? {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            // A tool window: never join the main window's tab group and take over its frame.
            w.tabbingMode = .disallowed
            w.center()
            return w
        }()
        win.title = "Transcript — \(model.title)"
        win.contentView = NSHostingView(rootView: TranscriptView(model: model))
        win.makeKeyAndOrderFront(nil)
        window = win
    }
}
