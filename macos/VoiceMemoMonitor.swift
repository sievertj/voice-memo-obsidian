import AppKit
import SwiftUI

private let homeURL = FileManager.default.homeDirectoryForCurrentUser
private let configURL = homeURL.appendingPathComponent(".config/voice-memo-obsidian/config.env")
private let stateDirURL = homeURL.appendingPathComponent(".local/state/voice-memo-watcher")
private let logURL = stateDirURL.appendingPathComponent("watcher.log")
private let statusURL = stateDirURL.appendingPathComponent("status.json")
private let snapshotURL = stateDirURL.appendingPathComponent("snapshot.json")
private let processedURL = stateDirURL.appendingPathComponent("processed_voice_memos.txt")
private let watcherServiceLabel = "com.voice-memo-obsidian.watcher"
private let audioExts: Set<String> = ["m4a", "qta", "mp3", "wav", "ogg", "mp4", "webm", "flac"]

private func loadConfigEnv() -> [String: String] {
    guard let raw = try? String(contentsOf: configURL, encoding: .utf8) else {
        return [:]
    }
    var result: [String: String] = [:]
    let homePath = homeURL.path
    for rawLine in raw.split(whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces)
        var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if val.count >= 2 && ((val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'"))) {
            val = String(val.dropFirst().dropLast())
        }
        val = val
            .replacingOccurrences(of: "$HOME", with: homePath)
            .replacingOccurrences(of: "${HOME}", with: homePath)
        val = (val as NSString).expandingTildeInPath
        result[key] = val
    }
    return result
}

private let initialConfig = loadConfigEnv()
private let configuredAudioDirURL: URL = {
    if let path = initialConfig["VAULT_AUDIO_DIR"], !path.isEmpty {
        return URL(fileURLWithPath: path)
    }
    return homeURL.appendingPathComponent("Documents/ObsidianVault/Inbox/Audio")
}()
private let configuredVaultName: String = initialConfig["OBSIDIAN_VAULT_NAME"] ?? ""

struct FileItem: Identifiable {
    let id: URL
    let name: String
    let size: Int64
    let date: Date
    var content: String? = nil
    var relativePath: String? = nil
    var vault: String? = nil
}

struct LogLine: Identifiable {
    let id: Int
    let text: String
}

private func obsidianURL(_ item: FileItem, fallbackVault: String) -> URL? {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
    let vault = item.vault ?? (fallbackVault.isEmpty ? configuredVaultName : fallbackVault)
    guard !vault.isEmpty else { return nil }
    let rel = item.relativePath ?? item.name
    var components = URLComponents()
    components.scheme = "obsidian"
    components.host = "open"
    components.percentEncodedQuery = "vault=\(encode(vault))&file=\(encode(rel))"
    return components.url
}

private func openInObsidian(_ item: FileItem, fallbackVault: String) {
    if let url = obsidianURL(item, fallbackVault: fallbackVault) {
        NSWorkspace.shared.open(url)
    } else {
        NSWorkspace.shared.open(item.id)
    }
}

final class MonitorModel: ObservableObject {
    @Published var state = "idle"
    @Published var file = ""
    @Published var queue: [FileItem] = []
    @Published var notes: [FileItem] = []
    @Published var logLines: [LogLine] = []
    @Published var indexed = 0
    @Published var refreshed = Date()
    @Published var audioDirURL: URL = configuredAudioDirURL
    @Published var vaultName: String = configuredVaultName
    @Published var reanalyzingPath: String? = nil
    @Published var reanalyzeError: String? = nil

    var busy: Bool { state != "idle" }

    func refresh() {
        var st = "idle"
        var currentFile = ""
        var running = false

        if let pidStr = try? String(contentsOfFile: "/tmp/voice-memo-watcher.lock/pid", encoding: .utf8),
           let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           kill(pid, 0) == 0 {
            running = true
        }
        if let data = try? Data(contentsOf: statusURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            st = (json["state"] as? String) ?? "idle"
            currentFile = (json["file"] as? String) ?? ""
        }
        // A Re-analyze run is not tied to the watcher lock, but its live status.json
        // progress (for example "Note.md (chunk 2/3)") must stay visible while it runs.
        if reanalyzingPath != nil {
            running = true
        }
        if !running && st != "idle" {
            st = "idle"
            currentFile = ""
        }
        if running && st == "idle" {
            st = "running"
        }
        state = st
        file = st == "idle" ? "" : currentFile

        var snapLoaded = false
        if let data = try? Data(contentsOf: snapshotURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let dirPath = json["audio_dir"] as? String, !dirPath.isEmpty {
                audioDirURL = URL(fileURLWithPath: dirPath)
            }
            if let snapVault = json["vault"] as? String, !snapVault.isEmpty {
                vaultName = snapVault
            }
            func parseItems(_ raw: Any?) -> [FileItem] {
                ((raw as? [[String: Any]]) ?? []).compactMap { entry in
                    guard let path = entry["path"] as? String else { return nil }
                    let url = URL(fileURLWithPath: path)
                    return FileItem(
                        id: url,
                        name: (entry["name"] as? String) ?? url.lastPathComponent,
                        size: (entry["size"] as? NSNumber)?.int64Value ?? 0,
                        date: Date(timeIntervalSince1970: (entry["mtime"] as? NSNumber)?.doubleValue ?? 0),
                        content: entry["content"] as? String,
                        relativePath: entry["relativePath"] as? String,
                        vault: entry["vault"] as? String
                    )
                }
            }
            queue = parseItems(json["queue"])
            notes = parseItems(json["notes"])
            snapLoaded = true
        }

        if !snapLoaded {
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            let items = (try? FileManager.default.contentsOfDirectory(
                at: audioDirURL,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )) ?? []
            func makeItem(_ url: URL) -> FileItem {
                let values = try? url.resourceValues(forKeys: Set(keys))
                return FileItem(
                    id: url,
                    name: url.lastPathComponent,
                    size: Int64(values?.fileSize ?? 0),
                    date: values?.contentModificationDate ?? .distantPast
                )
            }
            queue = items
                .filter { audioExts.contains($0.pathExtension.lowercased()) }
                .map(makeItem)
                .sorted { $0.date < $1.date }
            notes = Array(
                items
                    .filter { $0.pathExtension.lowercased() == "md" }
                    .map(makeItem)
                    .sorted { $0.date > $1.date }
                    .prefix(10)
            )
        }

        if let handle = try? FileHandle(forReadingFrom: logURL) {
            let end = handle.seekToEndOfFile()
            handle.seek(toFileOffset: end > 65536 ? end - 65536 : 0)
            let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
            handle.closeFile()
            let recent = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(50).map(String.init)
            logLines = recent.enumerated().map { LogLine(id: $0.offset, text: $0.element) }
        }

        if let text = try? String(contentsOf: processedURL, encoding: .utf8) {
            indexed = text.split(separator: "\n", omittingEmptySubsequences: true).count
        }
        refreshed = Date()
    }

    func scanNow() {
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["kickstart", "gui/\(getuid())/\(watcherServiceLabel)"]
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    func reanalyze(note: FileItem) {
        guard reanalyzingPath == nil else { return }
        let notePath = note.id.path
        reanalyzingPath = notePath
        reanalyzeError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let script = homeURL.appendingPathComponent(".local/bin/summarize_transcript.py").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", script, "--reanalyze", notePath]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = homeURL.path
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            proc.environment = env
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            let name = URL(fileURLWithPath: notePath).lastPathComponent
            let logger = LiveLogWriter()
            logger.append(line: "Re-analyze \(name)")
            pipe.fileHandleForReading.readabilityHandler = { handle in
                logger.ingest(handle.availableData)
            }
            var exitCode: Int32 = -1
            do {
                try proc.run()
                proc.waitUntilExit()
                exitCode = proc.terminationStatus
            } catch {
                logger.append(line: "Could not start re-analyze: \(error.localizedDescription)")
            }
            // Stop the live handler first, then drain whatever is still buffered in the pipe.
            pipe.fileHandleForReading.readabilityHandler = nil
            logger.ingest(pipe.fileHandleForReading.readDataToEndOfFile())
            logger.finish()
            logger.append(line: "Re-analyze finished (exit \(exitCode))")
            try? pipe.fileHandleForReading.close()
            let lastLine = logger.lastOutputLine
            DispatchQueue.main.async {
                self.reanalyzingPath = nil
                if exitCode != 0 {
                    self.reanalyzeError = lastLine ?? "Re-analyze failed (exit \(exitCode))"
                }
                self.refresh()
            }
        }
    }
}

private func statusBadge(_ state: String) -> (String, Color) {
    switch state {
    case "transcribing": return ("Transcribing", .orange)
    case "summarizing": return ("Summarizing", .blue)
    case "checking": return ("Checking", .purple)
    case "running": return ("Running", .yellow)
    default: return ("Idle", .green)
    }
}

private let sizeFmt: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f
}()

private let dateFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
}()

private let timeFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
}()

struct SectionHeader: View {
    let title: String
    let count: Int?

    var body: some View {
        HStack {
            Text(title).font(.headline)
            if let c = count {
                Text("\(c)")
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
            }
            Spacer()
        }
    }
}

struct NoteDetailView: View {
    let note: FileItem
    let fallbackVault: String
    @ObservedObject var model: MonitorModel
    let back: () -> Void
    @State private var copied = false

    var text: String {
        if let content = note.content, !content.isEmpty { return content }
        if let raw = try? String(contentsOf: note.id, encoding: .utf8) { return raw }
        return "Note content is not available yet. It appears after the next snapshot refresh, or open it in Obsidian."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { back() } label: { Label("Back", systemImage: "chevron.left") }
                Spacer()
                if model.reanalyzingPath == note.id.path {
                    ProgressView().controlSize(.small)
                    Text(reanalyzeProgressText(model.file)).font(.caption).foregroundColor(.secondary)
                } else {
                    Button { model.reanalyze(note: note) } label: {
                        Label("Re-analyze", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(model.reanalyzingPath != nil)
                    .help("Re-summarize this note from its archived transcript")
                }
                Button { openInObsidian(note, fallbackVault: fallbackVault) } label: {
                    Label("Open in Obsidian", systemImage: "arrow.up.right.square")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
            }
            if let err = model.reanalyzeError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }
            Text(note.id.deletingPathExtension().lastPathComponent)
                .font(.title3.bold())
                .lineLimit(2)
            Text(dateFmt.string(from: note.date))
                .font(.caption)
                .foregroundColor(.secondary)
            Divider()
            ScrollView {
                Text(text)
                    .font(.system(size: 12))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.textBackgroundColor).opacity(0.6)))
        }
    }
}

struct MonitorView: View {
    @ObservedObject var model: MonitorModel
    @State private var selected: FileItem? = nil

    var badge: (String, Color) { statusBadge(model.state) }

    var body: some View {
        Group {
            if let note = selected {
                NoteDetailView(
                    note: model.notes.first(where: { $0.id == note.id }) ?? note,
                    fallbackVault: model.vaultName,
                    model: model,
                    back: { selected = nil }
                )
            } else {
                mainView
            }
        }
        .padding(14)
        .frame(width: 460, height: 560)
    }

    var mainView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Voice Memo Watcher").font(.title3.bold())
                Spacer()
                Button { model.scanNow() } label: { Label("Scan Now", systemImage: "arrow.clockwise") }
                Button { NSWorkspace.shared.open(model.audioDirURL) } label: { Label("Open Folder", systemImage: "folder") }
            }
            HStack(spacing: 6) {
                Circle().fill(badge.1).frame(width: 9, height: 9)
                Text(badge.0).font(.subheadline.bold()).foregroundColor(badge.1)
                if !model.file.isEmpty {
                    Text(model.file)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            Divider()
            SectionHeader(title: "In Queue", count: model.queue.count)
            if model.queue.isEmpty {
                Text("No recordings waiting").font(.caption).foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.queue) { item in
                            HStack {
                                Image(systemName: "waveform").foregroundColor(.secondary)
                                Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(sizeFmt.string(fromByteCount: item.size))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
                .frame(maxHeight: 80)
            }
            Divider()
            SectionHeader(title: "Recent Notes", count: nil)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.notes) { note in
                        HStack {
                            Button { selected = note } label: {
                                HStack {
                                    Image(systemName: "doc.text")
                                    Text(note.id.deletingPathExtension().lastPathComponent)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Preview note")
                            Spacer()
                            Text(dateFmt.string(from: note.date))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Button { openInObsidian(note, fallbackVault: model.vaultName) } label: {
                                Image(systemName: "arrow.up.right.square")
                            }
                            .buttonStyle(.borderless)
                            .help("Open in Obsidian")
                            Button { model.reanalyze(note: note) } label: {
                                if model.reanalyzingPath == note.id.path {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(model.reanalyzingPath != nil)
                            .help("Re-analyze from transcript")
                            Button { NSWorkspace.shared.activateFileViewerSelecting([note.id]) } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .buttonStyle(.borderless)
                            .help("Show in Finder")
                        }
                    }
                    if model.notes.isEmpty {
                        Text("No notes yet").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .frame(maxHeight: 150)
            Divider()
            HStack {
                Text("Live Log").font(.headline)
                Spacer()
                Button("Open Full Log") { NSWorkspace.shared.open(logURL) }.buttonStyle(.borderless)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(model.logLines) { line in
                            Text(line.text)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                }
                .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                .onAppear {
                    if let last = model.logLines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onReceive(model.$logLines) { lines in
                    if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            HStack {
                Text("Indexed Voice Memos: \(model.indexed)").font(.caption2)
                Spacer()
                Text("Refreshed \(timeFmt.string(from: model.refreshed))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = MonitorModel()
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    var timer: Timer?
    var tick = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.action = #selector(togglePopover)
        statusItem.button?.target = self

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 460, height: 560)
        popover.contentViewController = NSHostingController(rootView: MonitorView(model: model))

        model.refresh()
        updateIcon()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.tick += 1
            if (self.popover.isShown && self.tick % 2 == 0) || self.tick % 5 == 0 {
                self.model.refresh()
                self.updateIcon()
            }
        }
    }

    func updateIcon() {
        let symbolName: String
        switch model.state {
        case "idle": symbolName = "waveform"
        case "checking": symbolName = "waveform.badge.magnifyingglass"
        default: symbolName = "waveform.circle.fill"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Voice Memo Watcher")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Memo Watcher")
        image?.isTemplate = true
        statusItem.button?.image = image

        let badge = statusBadge(model.state)
        statusItem.button?.toolTip = model.busy
            ? "Voice Memo Watcher: \(badge.0) \(model.file)"
            : "Voice Memo Watcher: Idle"
    }

    @objc func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            model.refresh()
            updateIcon()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

/// Turns a status.json file string like "Note.md (chunk 2/3)" into "Re-analyzing (chunk 2/3)...".
func reanalyzeProgressText(_ file: String) -> String {
    if let open = file.lastIndex(of: "("), file.hasSuffix(")") {
        return "Re-analyzing \(file[open...])..."
    }
    return "Re-analyzing..."
}

/// Appends timestamped lines to watcher.log as soon as the child process flushes them.
/// All mutable state is guarded by a serial queue because readabilityHandler runs on
/// a background thread.
final class LiveLogWriter {
    private let queue = DispatchQueue(label: "voice-memo-obsidian.reanalyze-log")
    private var buffer = Data()
    private var lastLine: String?

    var lastOutputLine: String? { queue.sync { lastLine } }

    func ingest(_ data: Data) {
        guard !data.isEmpty else { return }
        queue.sync {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                emit(lineData)
            }
        }
    }

    func finish() {
        queue.sync {
            if !buffer.isEmpty {
                emit(buffer)
                buffer.removeAll()
            }
        }
    }

    func append(line: String) {
        queue.sync { write(line) }
    }

    private func emit(_ lineData: Data) {
        guard let line = String(data: lineData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { return }
        lastLine = line
        write(line)
    }

    private func write(_ line: String) {
        let entry = "[\(timeFmt.string(from: Date()))] \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: stateDirURL, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}
