import AppKit
import CryptoKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// What the user gives Jotter to read before a meeting: notes, a document, an email or a few
/// typed lines. The briefing drafts questions to raise from it, Jotter's reads during the call
/// use it to prompt, and the notes treat it as background. It belongs to the next meeting until
/// one starts, then to that recording, where it is kept as `preread.md`.
@MainActor
final class PreRead: ObservableObject {
    static let shared = PreRead()

    struct Item: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let text: String
        var words: Int { text.split(whereSeparator: \.isWhitespace).count }
    }

    @Published private(set) var items: [Item] = [] { didSet { if items != oldValue { changed() } } }
    @Published private(set) var reading = 0
    @Published var problem: String?
    /// True while something is dragged over the deck and the pre-read would take it.
    @Published var targeted = false
    /// True while a pre-read can be added: the question before a meeting, or the meeting itself.
    var accepting = false
    /// The recording the pre-read belongs to, once a meeting has started.
    private var folder: URL?
    private var onChange: [() -> Void] = []

    /// Each item is cut to this many characters; a pre-read is context, and a whole report
    /// would crowd out the transcript.
    static let itemLimit = 60_000

    var isEmpty: Bool { items.isEmpty }
    var words: Int { items.reduce(0) { $0 + $1.words } }

    /// Everything read, each item under its name, cut to `limit` characters in all.
    func text(limit: Int = 12_000) -> String {
        Self.join(items.map { ($0.name, $0.text) }, limit: limit)
    }

    nonisolated static func join(_ parts: [(String, String)], limit: Int) -> String {
        guard !parts.isEmpty else { return "" }
        let share = max(1500, limit / parts.count)
        return parts.map { "### \($0.0)\n\(String($0.1.prefix(share)))" }.joined(separator: "\n\n").prefix(limit).description
    }

    /// Changes when the pre-read changes, so a cached briefing is written again.
    var fingerprint: String {
        guard !items.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(items.map(\.text).joined(separator: "\u{1}").utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    func whenChanged(_ f: @escaping () -> Void) { onChange.append(f) }

    private func changed() {
        save()
        onChange.forEach { $0() }
    }

    // MARK: Adding

    func add(text raw: String, name: String = "Note") {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard !items.contains(where: { $0.text == text }) else { return }
        problem = nil
        items.append(Item(name: name, text: String(text.prefix(Self.itemLimit))))
    }

    func add(urls: [URL]) {
        for url in urls {
            reading += 1
            Task.detached(priority: .userInitiated) {
                let result = Self.read(url)
                await MainActor.run {
                    let me = PreRead.shared
                    me.reading -= 1
                    switch result {
                    case .success(let text): me.add(text: text, name: url.lastPathComponent)
                    case .failure(let e): me.problem = e.message
                    }
                }
            }
        }
    }

    /// Whatever is on the clipboard: copied files, or copied text from an email, a page or a doc.
    func paste() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls: urls)
        } else if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            add(text: text, name: Self.name(for: text))
        } else {
            problem = "The clipboard has no text or files."
        }
    }

    /// The files a text names, when it is nothing but file paths or file URLs.
    nonisolated static func filePaths(in text: String) -> [URL] {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let urls = lines.compactMap { l -> URL? in
            let url = l.hasPrefix("file://") ? URL(string: l) : l.hasPrefix("/") ? URL(fileURLWithPath: l) : nil
            guard let url, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
        return !lines.isEmpty && urls.count == lines.count ? urls : []
    }

    func remove(_ item: Item) { items.removeAll { $0.id == item.id } }

    /// A meeting that never started leaves nothing behind.
    func clear() {
        folder = nil
        items = []
        problem = nil
    }

    /// A recording has started: the pre-read is kept in its folder from now on.
    func attach(to folder: URL) {
        self.folder = folder
        save()
    }

    /// The recording has stopped. Its folder keeps the file; the next meeting starts empty.
    func detach() {
        folder = nil
        items = []
        problem = nil
    }

    private func save() {
        guard let folder else { return }
        let url = folder.appendingPathComponent("preread.md")
        if items.isEmpty { try? FileManager.default.removeItem(at: url); return }
        let body = items.map { "## \($0.name)\n\n\($0.text)" }.joined(separator: "\n\n")
        try? Data(body.utf8).write(to: url)
    }

    /// A saved recording's pre-read, for its notes.
    nonisolated static func saved(in folder: URL, limit: Int = 6000) -> String {
        guard let s = try? String(contentsOf: folder.appendingPathComponent("preread.md"), encoding: .utf8) else { return "" }
        return String(s.prefix(limit))
    }

    /// "Pasted text" for a long paste, or its first words for a short one.
    nonisolated static func name(for text: String) -> String {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if first.isEmpty { return "Pasted text" }
        return first.count > 48 ? String(first.prefix(46)) + "…" : first
    }

    // MARK: Reading files

    struct ReadError: Error { let message: String }

    /// Plain text from a document. Word, RTF, HTML and OpenDocument go through AppKit, PDFs
    /// through PDFKit, PowerPoint and Excel through their XML; anything else is tried as text.
    nonisolated static func read(_ url: URL) -> Result<String, ReadError> {
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        var text: String?
        switch ext {
        case "pdf":
            text = PDFDocument(url: url)?.string
        case "docx", "doc", "rtf", "rtfd", "html", "htm", "odt", "webarchive", "wordml":
            text = (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        case "pptx":
            text = officeText(url, prefix: "ppt/slides/slide", label: "Slide")
        case "xlsx":
            text = officeText(url, prefix: "xl/sharedStrings", label: nil)
        case "png", "jpg", "jpeg", "gif", "heic", "tiff", "mov", "mp4", "m4a", "mp3", "wav", "zip", "key", "pages", "numbers":
            return .failure(ReadError(message: "Jotter reads text, so it can't use \(name). Copy the text out of it and press Paste."))
        default:
            if let d = try? Data(contentsOf: url) {
                text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
                if let t = text, t.contains("\u{0}") { text = nil }
            }
        }
        guard let t = text?.replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
            return .failure(ReadError(message: "Jotter found no text in \(name)."))
        }
        return .success(t)
    }

    /// The words in an Office file's XML parts, read with the Mac's own unzip.
    nonisolated private static func officeText(_ url: URL, prefix: String, label: String?) -> String? {
        guard let list = run("/usr/bin/zipinfo", ["-1", url.path]) else { return nil }
        let parts = list.split(separator: "\n").map(String.init)
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var out: [String] = []
        for (i, part) in parts.enumerated() {
            guard let xml = run("/usr/bin/unzip", ["-p", url.path, part]) else { continue }
            // Each run of text sits in <a:t> (slides) or <t> (spreadsheet strings).
            let runs = matches(#"<(?:a:)?t(?:\s[^>]*)?>([^<]*)</(?:a:)?t>"#, in: xml)
            let paragraph = runs.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !paragraph.isEmpty else { continue }
            // slide10.xml is slide 10 whatever its place in the zip.
            let number = part.split(separator: "/").last.flatMap { Int($0.filter(\.isNumber)) } ?? i + 1
            out.append(label.map { "\($0) \(number): \(paragraph)" } ?? paragraph)
        }
        let text = out.joined(separator: "\n")
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        return text.isEmpty ? nil : text
    }

    nonisolated private static func matches(_ pattern: String, in s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            Range(m.range(at: 1), in: s).map { String(s[$0]) }
        }
    }

    nonisolated private static func run(_ tool: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}

// MARK: - Dropping

extension PreRead {
    /// What a drag may carry: files, text, and the file promises Mail and Outlook use for a message.
    static var dropTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .string, .html, .rtf] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    private static let promiseQueue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()

    /// Takes a drag's files, message or text. False when it carried nothing Jotter can read.
    func take(_ pb: NSPasteboard) -> Bool {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls: urls)
            return true
        }
        if let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !promises.isEmpty {
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("Jotter-preread-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            for p in promises {
                p.receivePromisedFiles(atDestination: dest, options: [:], operationQueue: Self.promiseQueue) { url, error in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if let error { PreRead.shared.problem = "Couldn't take that in: \(error.localizedDescription)" }
                            else { PreRead.shared.add(urls: [url]) }
                        }
                    }
                }
            }
            return true
        }
        let text = pb.string(forType: .string)
            ?? pb.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil)?.string }
            ?? pb.data(forType: .html).flatMap { NSAttributedString(html: $0, documentAttributes: nil)?.string }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        add(text: text, name: Self.name(for: text))
        return true
    }
}

/// Where the user drops or pastes the pre-read, and the list of what Jotter has read.
struct PreReadBox: View {
    @EnvironmentObject var p: PreRead
    /// What the box says the pre-read is for, under its title.
    var status: String = ""
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Pre-read").font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                if p.reading > 0 {
                    ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
                } else if !p.isEmpty {
                    Text("\(p.words.formatted()) words").font(Theme.font(11)).foregroundStyle(Theme.muted)
                }
            }
            ForEach(p.items) { item in
                HStack(spacing: 8) {
                    Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(Theme.muted).frame(width: 16)
                    Text(item.name).font(Theme.font(13)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button { p.remove(item) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.muted)
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Take this out of the pre-read")
                }
                .padding(.top, 8)
            }
            HStack(spacing: 8) {
                TextField(p.isEmpty ? "Drop notes, a doc or an email, or type context" : "Drop or type more", text: $typed, axis: .vertical)
                    .textFieldStyle(.plain).font(Theme.font(13)).foregroundStyle(Theme.ink).lineLimit(1...4)
                    .onSubmit { p.add(text: typed, name: PreRead.name(for: typed)); typed = "" }
                    // A file dropped on the field while it is being typed in arrives as its path.
                    .onChange(of: typed) { _, now in
                        let urls = PreRead.filePaths(in: now)
                        if !urls.isEmpty { typed = ""; p.add(urls: urls) }
                    }
                Button("Paste") { p.paste() }.buttonStyle(PillButtonStyle()).fixedSize()
                    .help("Add the text or files on the clipboard")
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12).fill(p.targeted ? Theme.subtleOn : Theme.subtleFill))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(p.targeted ? Theme.accent : Theme.subtleLine,
                                                                    style: StrokeStyle(lineWidth: 1, dash: p.isEmpty && !p.targeted ? [4, 3] : [])))
            .padding(.top, 8)
            if let problem = p.problem {
                Text(problem).font(Theme.font(12)).foregroundStyle(Theme.accentText).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            } else if !status.isEmpty {
                Text(status).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
        }
    }
}
