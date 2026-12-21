import AppKit
import SwiftUI

private let homeURL = FileManager.default.homeDirectoryForCurrentUser
private let configURL = homeURL.appendingPathComponent(".config/voice-memo-obsidian/config.env")
private let stateDirURL = homeURL.appendingPathComponent(".local/state/voice-memo-watcher")
private let logURL = stateDirURL.appendingPathComponent("watcher.log")
private let statusURL = stateDirURL.appendingPathComponent("status.json")
private let snapshotURL = stateDirURL.appendingPathComponent("snapshot.json")
private let pauseURL = stateDirURL.appendingPathComponent("pause.json")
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
    var isToday: Bool = false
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

private func jsonDictionary(_ raw: Any?) -> [String: Any]? {
    if let typed = raw as? [String: Any] {
        return typed
    }
    if let dict = raw as? NSDictionary {
        var result: [String: Any] = [:]
        for (key, value) in dict {
            if let name = key as? String {
                result[name] = value
            }
        }
        return result
    }
    return nil
}

private func jsonDictionaries(_ raw: Any?) -> [[String: Any]] {
    if let typed = raw as? [[String: Any]], !typed.isEmpty {
        return typed
    }
    let array: [Any]
    if let typed = raw as? [Any] {
        array = typed
    } else if let nsArray = raw as? NSArray {
        array = nsArray.map { $0 }
    } else {
        return []
    }
    return array.compactMap { jsonDictionary($0) }
}

private func jsonNumber(_ raw: Any?) -> NSNumber? {
    if let number = raw as? NSNumber { return number }
    if let value = raw as? Int { return NSNumber(value: value) }
    if let value = raw as? Double { return NSNumber(value: value) }
    if let value = raw as? String, let parsed = Double(value) { return NSNumber(value: parsed) }
    return nil
}

private func todayStamp(_ date: Date = Date()) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd"
    return formatter.string(from: date)
}

private func noteIsFromToday(_ item: FileItem) -> Bool {
    if item.isToday { return true }
    if Calendar.current.isDateInToday(item.date) { return true }
    return item.name.hasPrefix(todayStamp())
}

private struct PauseState {
    var paused = false
    var pausedUntil: Date? = nil
    var mode: String? = nil

    var summary: String {
        guard paused else { return "" }
        if let until = pausedUntil {
            return "Paused until \(dateFmt.string(from: until))"
        }
        return "Paused until resumed"
    }
}

private func loadPauseState() -> PauseState {
    guard let data = try? Data(contentsOf: pauseURL),
          let object = try? JSONSerialization.jsonObject(with: data),
          let json = jsonDictionary(object) else {
        return PauseState()
    }
    let paused: Bool
    if let flag = json["paused"] as? Bool {
        paused = flag
    } else if let number = jsonNumber(json["paused"]) {
        paused = number.boolValue
    } else {
        paused = false
    }
    var until: Date? = nil
    if let epoch = jsonNumber(json["paused_until"])?.doubleValue, epoch > 0 {
        until = Date(timeIntervalSince1970: epoch)
    }
    if paused, let until = until, until <= Date() {
        writePauseState(paused: false, until: nil)
        return PauseState()
    }
    if !paused {
        return PauseState()
    }
    return PauseState(
        paused: true,
        pausedUntil: until,
        mode: (json["mode"] as? String) ?? (until == nil ? "until_resumed" : "timed")
    )
}

private func writePauseState(paused: Bool, until: Date?) {
    try? FileManager.default.createDirectory(at: stateDirURL, withIntermediateDirectories: true)
    let payload: [String: Any] = [
        "paused": paused,
        "paused_until": paused ? (until.map { Int($0.timeIntervalSince1970) } ?? NSNull()) : NSNull(),
        "paused_at": paused ? Int(Date().timeIntervalSince1970) : NSNull(),
        "mode": paused ? (until == nil ? "until_resumed" : "timed") : NSNull(),
    ]
    guard JSONSerialization.isValidJSONObject(payload),
          let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else {
        return
    }
    try? data.write(to: pauseURL, options: .atomic)
}

private func tomorrowMorningDate() -> Date {
    let calendar = Calendar.current
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
    return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) ?? tomorrow
}

final class MonitorModel: ObservableObject {
    @Published var state = "idle"
    @Published var file = ""
    @Published var queue: [FileItem] = []
    @Published var notes: [FileItem] = []
    @Published var todayNotes: [FileItem] = []
    @Published var logLines: [LogLine] = []
    @Published var indexed = 0
    @Published var refreshed = Date()
    @Published var audioDirURL: URL = configuredAudioDirURL
    @Published var vaultName: String = configuredVaultName
    @Published var reanalyzingPath: String? = nil
    @Published var reanalyzeError: String? = nil
    @Published var paused = false
    @Published var pausedUntil: Date? = nil
    @Published var pauseSummary = ""

    var busy: Bool { state != "idle" && state != "paused" }

    func refresh() {
        var st = "idle"
        var currentFile = ""
        var running = false
        let pause = loadPauseState()
        if pause.paused == false && paused {
            // A timed pause just expired. Kick the watcher so waiting memos are imported.
            scanNow()
        }
        paused = pause.paused
        pausedUntil = pause.pausedUntil
        pauseSummary = pause.summary

        if let pidStr = try? String(contentsOfFile: "/tmp/voice-memo-watcher.lock/pid", encoding: .utf8),
           let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           kill(pid, 0) == 0 {
            running = true
        }
        if let data = try? Data(contentsOf: statusURL),
           let object = try? JSONSerialization.jsonObject(with: data),
           let json = jsonDictionary(object) {
            st = (json["state"] as? String) ?? "idle"
            currentFile = (json["file"] as? String) ?? ""
        }
        // A Re-analyze run is not tied to the watcher lock, but its live status.json
        // progress (for example "Note.md (chunk 2/3)") must stay visible while it runs.
        if reanalyzingPath != nil {
            running = true
        }
        if pause.paused && reanalyzingPath == nil && !running {
            st = "paused"
            currentFile = pause.summary
        } else {
            if !running && st != "idle" && st != "paused" {
                st = "idle"
                currentFile = ""
            }
            if running && (st == "idle" || st == "paused") {
                st = "running"
            }
        }
        state = st
        file = (st == "idle") ? "" : currentFile

        var snapLoaded = false
        if let data = try? Data(contentsOf: snapshotURL),
           let object = try? JSONSerialization.jsonObject(with: data),
           let json = jsonDictionary(object) {
            if let dirPath = json["audio_dir"] as? String, !dirPath.isEmpty {
                audioDirURL = URL(fileURLWithPath: dirPath)
            }
            if let snapVault = json["vault"] as? String, !snapVault.isEmpty {
                vaultName = snapVault
            }
            func parseItems(_ raw: Any?) -> [FileItem] {
                jsonDictionaries(raw).compactMap { entry in
                    guard let path = entry["path"] as? String else { return nil }
                    let url = URL(fileURLWithPath: path)
                    let name = (entry["name"] as? String) ?? url.lastPathComponent
                    let item = FileItem(
                        id: url,
                        name: name,
                        size: jsonNumber(entry["size"])?.int64Value ?? 0,
                        date: Date(timeIntervalSince1970: jsonNumber(entry["mtime"])?.doubleValue ?? 0),
                        content: entry["content"] as? String,
                        relativePath: entry["relativePath"] as? String,
                        vault: entry["vault"] as? String,
                        isToday: (entry["today"] as? Bool) ?? false
                    )
                    return item
                }
            }
            queue = parseItems(json["queue"])
            notes = parseItems(json["notes"])
            let snapToday = parseItems(json["today_notes"])
            todayNotes = snapToday.isEmpty ? notes.filter(noteIsFromToday) : snapToday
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
            let allNotes = items
                .filter { $0.pathExtension.lowercased() == "md" }
                .map(makeItem)
                .sorted { $0.date > $1.date }
            todayNotes = allNotes.filter(noteIsFromToday)
            var merged: [FileItem] = []
            var seen = Set<URL>()
            for note in todayNotes + Array(allNotes.prefix(10)) {
                if seen.insert(note.id).inserted {
                    merged.append(note)
                }
            }
            notes = merged
        } else if todayNotes.isEmpty {
            todayNotes = notes.filter(noteIsFromToday)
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

    func pauseUntilResumed() {
        writePauseState(paused: true, until: nil)
        refresh()
    }

    func pause(for seconds: TimeInterval) {
        writePauseState(paused: true, until: Date().addingTimeInterval(seconds))
        refresh()
    }

    func pauseUntilTomorrowMorning() {
        writePauseState(paused: true, until: tomorrowMorningDate())
        refresh()
    }

    func resumeProcessing() {
        writePauseState(paused: false, until: nil)
        refresh()
        scanNow()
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
    case "paused": return ("Paused", .gray)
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
        .frame(minWidth: 460, minHeight: 620)
    }

    var mainView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Voice Memo Monitor").font(.title3.bold())
                Spacer()
                Button { model.scanNow() } label: { Label("Scan Now", systemImage: "arrow.clockwise") }
                    .disabled(model.paused)
                    .help(model.paused ? "Resume processing before scanning" : "Import and transcribe waiting memos now")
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
            pauseControls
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
            SectionHeader(title: "Today", count: model.todayNotes.count)
            noteList(model.todayNotes, emptyText: "No notes from today yet")
            Divider()
            SectionHeader(title: "Recent Notes", count: model.notes.count)
            noteList(model.notes, emptyText: "No notes yet")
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

    var pauseControls: some View {
        HStack(spacing: 8) {
            if model.paused {
                Image(systemName: "pause.circle.fill").foregroundColor(.gray)
                Text(model.pauseSummary.isEmpty ? "Paused" : model.pauseSummary)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Resume") { model.resumeProcessing() }
            } else {
                Menu {
                    Button("Pause until resumed") { model.pauseUntilResumed() }
                    Divider()
                    Button("Pause 15 minutes") { model.pause(for: 15 * 60) }
                    Button("Pause 30 minutes") { model.pause(for: 30 * 60) }
                    Button("Pause 1 hour") { model.pause(for: 60 * 60) }
                    Button("Pause 2 hours") { model.pause(for: 2 * 60 * 60) }
                    Button("Pause until tomorrow morning") { model.pauseUntilTomorrowMorning() }
                } label: {
                    Label("Pause", systemImage: "pause.circle")
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    func noteList(_ items: [FileItem], emptyText: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(items) { note in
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
                if items.isEmpty {
                    Text(emptyText).font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .frame(maxHeight: 120)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = MonitorModel()
    var statusItem: NSStatusItem?
    var window: NSWindow?
    var timer: Timer?
    var tick = 0
    var didFinishLaunching = false
    var pendingShowWindow = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        model.refresh()
        updateIcon()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.tick += 1
            let windowVisible = self.window?.isVisible == true
            if (windowVisible && self.tick % 2 == 0) || self.tick % 5 == 0 {
                self.model.refresh()
                self.updateIcon()
            }
        }
        didFinishLaunching = true
        if pendingShowWindow {
            pendingShowWindow = false
            showMonitorWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        requestShowMonitorWindow()
        return true
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        requestShowMonitorWindow()
        return true
    }

    func requestShowMonitorWindow() {
        if didFinishLaunching {
            showMonitorWindow()
        } else {
            pendingShowWindow = true
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    func updateIcon() {
        let symbolName: String
        if model.paused || model.state == "paused" {
            symbolName = "pause.circle"
        } else {
            switch model.state {
            case "idle": symbolName = "waveform"
            case "checking": symbolName = "waveform.badge.magnifyingglass"
            default: symbolName = "waveform.circle.fill"
            }
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Voice Memo Monitor")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Memo Monitor")
        image?.isTemplate = true
        guard let button = statusItem?.button else { return }
        button.image = image

        if model.paused {
            let summary = model.pauseSummary.isEmpty ? "Paused" : model.pauseSummary
            button.toolTip = "Voice Memo Monitor: \(summary)"
        } else {
            let badge = statusBadge(model.state)
            button.toolTip = model.busy
                ? "Voice Memo Monitor: \(badge.0) \(model.file)"
                : "Voice Memo Monitor: Idle"
        }
    }

    func ensureWindow() -> NSWindow {
        if let window = window {
            return window
        }
        let hosting = NSHostingController(rootView: MonitorView(model: model))
        let created = NSWindow(contentViewController: hosting)
        created.title = "Voice Memo Monitor"
        created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        created.setContentSize(NSSize(width: 480, height: 640))
        created.isReleasedWhenClosed = false
        created.delegate = self
        created.center()
        window = created
        return created
    }

    func showMonitorWindow() {
        guard didFinishLaunching else {
            pendingShowWindow = true
            return
        }
        model.refresh()
        updateIcon()
        let monitorWindow = ensureWindow()
        if monitorWindow.isMiniaturized {
            monitorWindow.deminiaturize(nil)
        }
        monitorWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Monitor", action: #selector(openMonitorFromMenu), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        let scan = menu.addItem(withTitle: "Scan Now", action: #selector(scanNowFromMenu), keyEquivalent: "")
        scan.isEnabled = !model.paused
        menu.addItem(NSMenuItem.separator())
        if model.paused {
            let summary = model.pauseSummary.isEmpty ? "Paused" : model.pauseSummary
            let pausedItem = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
            pausedItem.isEnabled = false
            menu.addItem(pausedItem)
            menu.addItem(withTitle: "Resume", action: #selector(resumeFromMenu), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Pause until resumed", action: #selector(pauseUntilResumedFromMenu), keyEquivalent: "")
            let timed = NSMenuItem(title: "Pause for", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.addItem(withTitle: "15 minutes", action: #selector(pause15FromMenu), keyEquivalent: "")
            submenu.addItem(withTitle: "30 minutes", action: #selector(pause30FromMenu), keyEquivalent: "")
            submenu.addItem(withTitle: "1 hour", action: #selector(pause60FromMenu), keyEquivalent: "")
            submenu.addItem(withTitle: "2 hours", action: #selector(pause120FromMenu), keyEquivalent: "")
            submenu.addItem(withTitle: "Until tomorrow morning", action: #selector(pauseTomorrowFromMenu), keyEquivalent: "")
            timed.submenu = submenu
            menu.addItem(timed)
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit Monitor", action: #selector(quitFromMenu), keyEquivalent: "q")
        for item in menu.items where item.action != nil {
            item.target = self
        }
        for item in menu.items {
            if let submenu = item.submenu {
                for sub in submenu.items {
                    sub.target = self
                }
            }
        }
        return menu
    }

    func showStatusMenu() {
        guard let statusItem = statusItem else { return }
        statusItem.menu = buildStatusMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let rightClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if rightClick {
            showStatusMenu()
        } else {
            showMonitorWindow()
        }
    }

    @objc func openMonitorFromMenu() { showMonitorWindow() }
    @objc func scanNowFromMenu() { model.scanNow() }
    @objc func pauseUntilResumedFromMenu() { model.pauseUntilResumed(); updateIcon() }
    @objc func pause15FromMenu() { model.pause(for: 15 * 60); updateIcon() }
    @objc func pause30FromMenu() { model.pause(for: 30 * 60); updateIcon() }
    @objc func pause60FromMenu() { model.pause(for: 60 * 60); updateIcon() }
    @objc func pause120FromMenu() { model.pause(for: 2 * 60 * 60); updateIcon() }
    @objc func pauseTomorrowFromMenu() { model.pauseUntilTomorrowMorning(); updateIcon() }
    @objc func resumeFromMenu() { model.resumeProcessing(); updateIcon() }
    @objc func quitFromMenu() { NSApp.terminate(nil) }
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
