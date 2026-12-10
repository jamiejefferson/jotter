import AppKit
import Combine
import SwiftUI

/// Vault projects to file a recording under, most recently touched first.
enum Projects {
    static var folder: URL { Profile.notesFolder.appendingPathComponent("Projects", isDirectory: true) }

    static func list() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
        let dirs = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        func touched(_ u: URL) -> Date {
            let index = u.appendingPathComponent("_index.md")
            return ((try? fm.attributesOfItem(atPath: index.path))?[.modificationDate] as? Date) ?? .distantPast
        }
        return dirs.sorted { touched($0) > touched($1) }.map { $0.lastPathComponent }
    }
}

/// What the deck is showing beyond the strip.
@MainActor
final class DeckModel: ObservableObject {
    enum Pane: String { case brief, notes, transcript }

    @Published var pane: Pane = .brief
    /// True while the sheet is open under the strip.
    @Published var open = false
    /// A finished meeting being looked at in the sheet.
    @Published private(set) var review: URL?
    @Published private(set) var reviewNotes: [String: Any] = [:]
    @Published private(set) var reviewTitle = ""
    @Published private(set) var reviewProject = ""
    /// Why the last attempt to file the reviewed meeting failed, shown under "Filed in".
    @Published var reviewProblem: String?
    /// True while right Command is held, which shows the keys.
    @Published var keysHeld = false
    @Published var hoveringStrip = false
    /// Counts up each time the ask field should take the keyboard.
    @Published var askFocus = 0
    @Published var expanded: Set<String> = []
    /// True when the sheet opened because the pointer rested on a word; it folds when the pointer leaves.
    var peeking = false
    private var peekTimer: Timer?

    func show(_ pane: Pane) {
        peeking = false
        if open && self.pane == pane { open = false } else { self.pane = pane; open = true }
    }

    func fold() { open = false; peeking = false }

    /// The pointer rests on a word: show that view until it moves away.
    func hover(_ pane: Pane?, _ inside: Bool) {
        peekTimer?.invalidate()
        guard inside, let pane, !open else { return }
        peekTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.open else { return }
                self.pane = pane
                self.peeking = true
                self.open = true
            }
        }
    }

    func pointerLeft() {
        peekTimer?.invalidate()
        if peeking { fold() }
    }

    func startReview(_ folder: URL) {
        review = folder
        loadReview()
        pane = .notes
        open = true
        peeking = false
    }

    func loadReview() {
        guard let folder = review else { return }
        reviewNotes = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("notes.json")))) as? [String: Any]) ?? [:]
        let info = MeetingNotes.readInfo(folder)
        reviewTitle = (reviewNotes["title"] as? String) ?? ((info["invite"] as? [String: Any])?["title"] as? String) ?? "Meeting"
        reviewProject = ""
        reviewProblem = nil
        if let note = info["note"] as? String {
            let url = URL(fileURLWithPath: note)
            let place = MeetingNotes.place(of: url)
            reviewProject = place == MeetingNotes.needsFiling ? "" : place
        }
    }

    func endReview() {
        review = nil
        reviewNotes = [:]
        open = false
    }
}

/// A panel that can take the keyboard for the ask field without making Jotter the front app.
private final class DeckPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { MainActor.assumeIsolated { Deck.shared.model.fold(); resignKey() } }

    // Anything dropped on the deck before or during a meeting goes into the pre-read. The whole
    // panel takes the drop, so the target is the card itself, buttons and text included.
    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        MainActor.assumeIsolated {
            guard PreRead.shared.accepting else { return [] }
            PreRead.shared.targeted = true
            return .copy
        }
    }
    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        MainActor.assumeIsolated { PreRead.shared.accepting ? .copy : [] }
    }
    func draggingExited(_ sender: NSDraggingInfo?) { MainActor.assumeIsolated { PreRead.shared.targeted = false } }
    func draggingEnded(_ sender: NSDraggingInfo) { MainActor.assumeIsolated { PreRead.shared.targeted = false } }
    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        MainActor.assumeIsolated {
            PreRead.shared.targeted = false
            guard PreRead.shared.accepting else { return false }
            return PreRead.shared.take(sender.draggingPasteboard)
        }
    }
}

/// Jotter's one floating surface. A strip says what Jotter is doing; a tray under it holds
/// one thing that needs an answer; a sheet under it holds the meeting. It never takes focus
/// from the call unless the ask field is used, it can be dragged anywhere, and it remembers where.
@MainActor
final class Deck: NSObject, NSWindowDelegate {
    static let shared = Deck()
    lazy var recorder: Recorder = JotterApp.recorder
    let model = DeckModel()
    private var panel: DeckPanel?
    private var watching: [AnyCancellable] = []
    /// The strip's top-left corner. The sheet opens from it, so the words stay under the pointer.
    private var anchor: NSPoint?
    private var placing = false

    /// Shows or hides the deck to match what Jotter is doing.
    func refresh() {
        let r = recorder
        if r.kind != nil, model.review != nil { model.endReview() }
        let visible = PromptCard.shared.stage != .hidden || r.kind != nil || r.showingResult || model.review != nil
        PreRead.shared.accepting = (PromptCard.shared.stage != .hidden && r.kind == nil) || r.kind == .meeting
        CommandKeys.shared.update(prompt: PromptCard.shared.stage != .hidden && r.kind == nil, note: r.kind == .note,
                                  meeting: r.kind == .meeting, review: r.kind == nil && model.review != nil)
        if visible { show() } else { model.fold(); panel?.orderOut(nil) }
    }

    /// Opens a finished meeting in the sheet.
    func review(_ folder: URL) {
        guard recorder.kind == nil else { return }
        recorder.companion.open(recording: folder)
        recorder.live.load(transcript: (try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? "")
        model.startReview(folder)
        refresh()
    }

    func closeReview() {
        model.endReview()
        refresh()
    }

    /// Gives the ask field the keyboard. The app in front stays in front.
    func focusAsk() {
        if !model.open { model.peeking = false; model.open = true }
        panel?.makeKey()
        model.askFocus += 1
    }

    private func show() {
        if panel == nil {
            let p = DeckPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 44),
                              styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = .floating
            p.hasShadow = true
            p.isMovableByWindowBackground = false
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.registerForDraggedTypes(PreRead.dropTypes)
            let r = recorder
            let root = DeckView().environmentObject(r).environmentObject(r.brief).environmentObject(r.live)
                .environmentObject(r.companion).environmentObject(PromptCard.shared).environmentObject(model)
                .environmentObject(PreRead.shared)
            let host = NSHostingController(rootView: AnyView(root))
            host.sizingOptions = [.preferredContentSize]
            p.contentViewController = host
            p.appearance = Theme.appearance
            p.delegate = self
            panel = p
            if let saved = UserDefaults.standard.string(forKey: "deckAnchor") {
                let parts = saved.split(separator: ",").compactMap { Double($0) }
                if parts.count == 2 { anchor = NSPoint(x: parts[0], y: parts[1]) }
            }
            watching = [
                model.$open.sink { [weak self] open in self?.share(open: open, visible: r.brief.visibleWhenSharing) },
                r.brief.$visibleWhenSharing.sink { [weak self] visible in self?.share(open: self?.model.open ?? false, visible: visible) },
            ]
        }
        guard let panel else { return }
        DispatchQueue.main.async {
            self.place()
            panel.orderFrontRegardless()
        }
    }

    /// The open sheet is left out of screen shares and screenshots unless the switch says otherwise.
    private func share(open: Bool, visible: Bool) {
        panel?.sharingType = open && !visible ? .none : .readOnly
    }

    /// Puts the panel's top-left corner on the anchor, moved only as far as keeps it on screen.
    private func place() {
        guard let panel else { return }
        let size = panel.contentView?.fittingSize ?? panel.frame.size
        let screen = panel.screen ?? NSScreen.main
        let v = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if anchor == nil { anchor = NSPoint(x: v.midX - size.width / 2, y: v.maxY - 12) }
        guard let anchor else { return }
        var f = NSRect(x: anchor.x, y: anchor.y - size.height, width: size.width, height: size.height)
        if f.maxX > v.maxX { f.origin.x = v.maxX - f.width }
        if f.minX < v.minX { f.origin.x = v.minX }
        if f.minY < v.minY { f.origin.y = v.minY }
        if f.maxY > v.maxY { f.origin.y = v.maxY - f.height }
        guard f != panel.frame else { return }
        placing = true
        panel.setFrame(f, display: true)
        placing = false
    }

    func windowDidResize(_ notification: Notification) {
        if !placing { place() }
    }

    func windowDidMove(_ notification: Notification) {
        guard !placing, let panel, NSEvent.pressedMouseButtons != 0 else { return }
        anchor = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        UserDefaults.standard.set("\(panel.frame.minX),\(panel.frame.maxY)", forKey: "deckAnchor")
    }
}

// MARK: - The deck

struct DeckView: View {
    @EnvironmentObject var r: Recorder
    @EnvironmentObject var b: BriefModel
    @EnvironmentObject var c: PromptCard
    @EnvironmentObject var m: DeckModel
    @EnvironmentObject var live: LiveTranscript
    @EnvironmentObject var jot: Companion
    @EnvironmentObject var pre: PreRead

    enum Mode { case asking, waiting, note, meeting, result, review, none }

    private var mode: Mode {
        if r.kind == .meeting { return .meeting }
        if r.kind == .note { return .note }
        if c.stage == .asking { return .asking }
        if c.stage == .waiting { return .waiting }
        if m.review != nil { return .review }
        if r.showingResult { return .result }
        return .none
    }

    private var sheet: Bool { m.open && (mode == .meeting || mode == .review) }
    private var whisper: Remark? { mode == .meeting && !sheet ? jot.whisper : nil }
    private var keys: Bool { mode == .meeting && !sheet && (m.keysHeld || m.hoveringStrip) && CommandKeys.enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            top
            if let w = whisper { rule; whisperLine(w) }
            if keys { rule; KeysLine(sheet: false) }
            if mode == .asking { rule; AskingTray() }
            if sheet {
                rule
                HStack(alignment: .top, spacing: 0) {
                    Group {
                        switch m.pane {
                        case .brief: BriefPane()
                        case .notes: NotesPane(review: mode == .review)
                        case .transcript: TranscriptPane(review: mode == .review)
                        }
                    }
                    .frame(width: 420, height: 470, alignment: .topLeading)
                    Rectangle().fill(Theme.rule).frame(width: 1, height: 470)
                    JotterSide(review: mode == .review).frame(width: 419, height: 470)
                }
                if CommandKeys.enabled && mode == .meeting { rule; KeysLine(sheet: true) }
            }
        }
        .frame(width: sheet ? 840 : mode == .asking ? 420 : nil, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22).fill(Theme.ground))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(pre.targeted ? Theme.accent : Theme.subtleLine, lineWidth: pre.targeted ? 2 : 1))
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .fixedSize()
        .onHover { inside in if !inside { m.pointerLeft() } }
        .environment(\.colorScheme, .dark)
    }

    private var rule: some View { Rectangle().fill(Theme.rule).frame(height: 1) }
    private var divider: some View { Rectangle().fill(Theme.rule).frame(width: 1, height: 16) }

    // MARK: The top row

    @ViewBuilder private var top: some View {
        HStack(spacing: 10) {
            controls
            divider.allowsHitTesting(false)
            switch mode {
            case .asking:
                Text("Jot notes for this meeting?").font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink).fixedSize().allowsHitTesting(false)
                Spacer(minLength: 8)
            case .waiting:
                Text("starts \(c.event.map { PromptCard.time($0.start) } ?? "")").font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink).fixedSize().allowsHitTesting(false)
                divider.allowsHitTesting(false)
                ProjectButton(project: c.project, urge: true) { c.chooseProject() }
                if !pre.isEmpty {
                    Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        .help("Pre-read: \(pre.items.map(\.name).joined(separator: ", "))")
                }
                Button("Record now") { c.recordNow() }.buttonStyle(PillButtonStyle(primary: true, small: true))
            case .note:
                RecordingState().allowsHitTesting(false)
                Spacer(minLength: 4)
                Controls()
            case .meeting:
                RecordingState().allowsHitTesting(false)
                divider.allowsHitTesting(false)
                words
                if sheet {
                    Spacer(minLength: 8)
                    Text(r.meetingTitle).font(Theme.font(12)).foregroundStyle(Theme.muted).lineLimit(1).allowsHitTesting(false)
                    divider.allowsHitTesting(false)
                } else if r.project.isEmpty {
                    ProjectButton(project: "", urge: true) { r.chooseProject() }
                }
                Controls()
            case .result:
                result
            case .review:
                Text(m.reviewTitle).font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink).lineLimit(1).frame(maxWidth: 260, alignment: .leading).allowsHitTesting(false)
                divider.allowsHitTesting(false)
                words
                Spacer(minLength: 8)
            case .none:
                EmptyView()
            }
        }
        .padding(.leading, 12).padding(.trailing, 8)
        .frame(height: 44)
        // The strip is the window's title bar: drag it anywhere that is not a button.
        .background(WindowDrag())
        .onHover { m.hoveringStrip = $0 }
    }

    /// Close, minimise and expand. Close is dimmed while recording, so a recording only ends with Stop.
    private var controls: some View {
        let canOpen = mode == .meeting || mode == .review
        var close: (() -> Void)?
        var help = "Close"
        switch mode {
        case .asking: close = { c.close() }; help = "Not this time"
        case .waiting: close = { c.close() }; help = "Don't record this meeting"
        case .result: close = { r.dismissResult() }
        case .review: close = { Deck.shared.closeReview() }
        case .note, .meeting, .none: break
        }
        return WindowControls(close: close, closeHelp: help,
                              minimise: sheet ? { m.fold() } : nil,
                              expand: canOpen && !sheet ? { m.peeking = false; m.open = true; jot.seen() } : nil)
    }

    /// The views, written on the strip. Click one to open the sheet on it; click it again to fold.
    private var words: some View {
        HStack(spacing: 2) {
            if mode == .meeting {
                Word(title: "Brief", count: b.left, lit: sheet && m.pane == .brief, key: "1", pane: .brief)
            }
            Word(title: "Notes", count: 0, lit: sheet && m.pane == .notes, key: "2", pane: .notes)
            Word(title: "Transcript", count: 0, lit: sheet && m.pane == .transcript, key: "3", pane: .transcript)
            Button {
                if sheet { m.fold() } else { m.peeking = false; m.open = true }
                jot.seen()
            } label: {
                HStack(spacing: 6) {
                    Text("Jotter")
                    if jot.unread > 0 { Text("\(jot.unread)").monospacedDigit() }
                }
                .font(Theme.font(13, .semibold)).foregroundStyle(Theme.accentText)
                .padding(.horizontal, 12).frame(height: 30)
                .background(Capsule().fill(sheet ? Theme.subtleOn : Color.clear))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("What Jotter noticed, and the ask field (right ⌘ 4)")
        }
    }

    struct Word: View {
        @EnvironmentObject var m: DeckModel
        let title: String
        let count: Int
        let lit: Bool
        let key: String
        let pane: DeckModel.Pane

        var body: some View {
            Button { m.show(pane) } label: {
                HStack(spacing: 6) {
                    Text(title).font(Theme.font(13, lit ? .semibold : .medium)).foregroundStyle(lit ? Theme.inverse : Theme.ink)
                    if count > 0 { Text("\(count)").font(Theme.font(13)).monospacedDigit().foregroundStyle(lit ? Theme.outline : Theme.muted) }
                }
                .padding(.horizontal, 12).frame(height: 30)
                .background(Capsule().fill(lit ? Theme.ink : Color.clear))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .onHover { m.hover(pane, $0) }
            .help("\(title) (right ⌘ \(key))")
        }
    }

    /// After a meeting stops: progress, then where the notes went with what to do next.
    @ViewBuilder private var result: some View {
        if r.saving || r.transcribing || r.writingNotes {
            ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 16, height: 16).allowsHitTesting(false)
            Text(r.saving ? "Saving…" : r.transcribing ? "Transcribing…" : "Writing notes…")
                .font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink).allowsHitTesting(false)
        } else if let last = r.last, let note = last.note {
            Dot(color: Theme.accent).allowsHitTesting(false)
            Text("Notes ready").font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink).allowsHitTesting(false)
            Text(Self.filed(note)).font(Theme.font(13)).foregroundStyle(Theme.muted).lineLimit(1).allowsHitTesting(false)
            Button("Open") { r.viewResult() }.buttonStyle(PillButtonStyle(primary: true, small: true))
            Button("Copy notes") { Clipboard.copy(MeetingNotes.plain(Self.notes(last.folder))) }.buttonStyle(PillButtonStyle(small: true))
            ShareLink(item: MeetingNotes.actionsText(Self.notes(last.folder))) { Text("Share actions") }.buttonStyle(PillButtonStyle(small: true)).fixedSize()
        } else {
            Text(r.last?.warning ?? "Saved, with no notes.").font(Theme.font(13)).foregroundStyle(Theme.body)
                .lineLimit(1).frame(maxWidth: 320, alignment: .leading).allowsHitTesting(false)
            Button("Open") { r.viewResult() }.buttonStyle(PillButtonStyle(small: true))
        }
    }

    static func notes(_ folder: URL) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("notes.json")))) as? [String: Any]) ?? [:]
    }

    static func filed(_ note: URL) -> String {
        "in \(MeetingNotes.label(MeetingNotes.place(of: note)))"
    }

    /// The newest line from Jotter, shown for a few seconds so it can be read without a click.
    private func whisperLine(_ w: Remark) -> some View {
        Button {
            m.expanded.insert(w.id)
            m.peeking = false
            m.open = true
            jot.seen()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(w.kind.label).font(Theme.font(12, .semibold)).foregroundStyle(Theme.accentText).fixedSize()
                Text(w.line).font(Theme.font(13)).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(width: 460, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Click to open it")
    }
}

/// The blinking dot and the clock.
struct RecordingState: View {
    @EnvironmentObject var r: Recorder
    var body: some View {
        HStack(spacing: 10) {
            Dot(color: r.paused ? Theme.muted : Theme.dot)
                // Blinks about once a second while recording, driven by the recording clock.
                .opacity(r.paused || Int(r.elapsed * 1.25) % 2 == 0 ? 1 : 0.3)
            if r.paused || r.kind == .note {
                Text(r.paused ? "paused" : "note").font(Theme.font(13, .semibold)).foregroundStyle(Theme.ink)
            }
            Text(Recorder.clock(r.elapsed)).font(Theme.font(13, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
        }
        .help(r.paused ? "Paused, off the record" : "Recording")
    }
}

/// Pause and Stop.
struct Controls: View {
    @EnvironmentObject var r: Recorder
    var body: some View {
        HStack(spacing: 8) {
            Button { r.togglePause() } label: {
                Image(systemName: r.paused ? "play.fill" : "pause.fill").font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(IconPill())
            .help(r.paused ? "Resume (right ⌘ P)" : "Pause, off the record (right ⌘ P)")
            Button { r.stop() } label: {
                Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(IconPill(primary: true))
            .help("Stop and write the notes (right ⌘ full stop)")
        }
    }
}

/// A round pill holding one icon: ink outline, or accent fill for Stop.
struct IconPill: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(primary ? Theme.onAccent : Theme.ink)
            .frame(width: 28, height: 24)
            .background(Capsule().fill(primary ? Theme.accent : Theme.subtleFill))
            .overlay(Capsule().strokeBorder(primary ? Color.clear : Theme.subtleLine, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// The keys, shown while the pointer is on the strip or right Command is held.
struct KeysLine: View {
    let sheet: Bool
    private var keys: [(String, String)] {
        sheet ? [("1–4", "views"), ("J", "ask"), ("N", "notes so far"), ("P", "pause"), (".", "stop"), ("B", "fold")]
              : [("1", "Brief"), ("2", "Notes"), ("3", "Transcript"), ("4", "Jotter"), ("J", "ask"), ("N", "notes so far"), ("P", "pause"), (".", "stop")]
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("right ⌘ with").font(Theme.font(11)).foregroundStyle(Theme.muted)
            ForEach(keys, id: \.0) { k in
                HStack(spacing: 5) {
                    Text(k.0).font(Theme.font(11, .semibold)).foregroundStyle(Theme.ink)
                        .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.subtleOn))
                    Text(k.1).font(Theme.font(11)).foregroundStyle(Theme.body)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).frame(height: 32)
        .fixedSize(horizontal: !sheet, vertical: false)
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - The question before a meeting

struct AskingTray: View {
    @EnvironmentObject var c: PromptCard
    @EnvironmentObject var pre: PreRead

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(context).font(Theme.font(14, .medium)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            if !c.people.isEmpty {
                Text(c.people).font(Theme.font(12)).foregroundStyle(Theme.body).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
            if !c.about.isEmpty {
                Text(c.about).font(Theme.font(12)).foregroundStyle(Theme.muted).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
            HStack {
                ProjectButton(project: c.project, size: 13) { c.chooseProject() }
                Spacer()
                if c.matched { Text("matched from the invite").font(Theme.font(11)).foregroundStyle(Theme.muted) }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Capsule().fill(Theme.subtleFill))
            .overlay(Capsule().strokeBorder(Theme.subtleLine))
            .padding(.top, 14)
            if !c.summary.isEmpty {
                Text(c.summary).font(Theme.font(13, .light)).foregroundStyle(Theme.body)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            PreReadBox(status: c.prereadStatus).padding(.top, 16)
            HStack(spacing: 8) {
                Button("Record now") { c.recordNow() }.buttonStyle(PillButtonStyle(primary: true))
                if c.canWait, let e = c.event {
                    Button("Start at \(PromptCard.time(e.start))") { c.startAtInvite() }.buttonStyle(PillButtonStyle())
                }
                Spacer(minLength: 0)
                Menu {
                    Button("Not this time") { c.close() }
                    Divider()
                    if let e = c.event { Button("Never for \u{201C}\(e.title)\u{201D}") { c.refuse(.series) } }
                    else { Button("Never for calls with no invite") { c.refuse(.withoutInvite) } }
                    Button("Not again today") { c.refuse(.today) }
                } label: {
                    Text("Not this time").font(Theme.font(13, .medium)).foregroundStyle(Theme.body)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Close this, or stop Jotter asking about meetings like it. Settings lists what you refused.")
            }
            .padding(.top, 16)
        }
        .padding(.horizontal, 18).padding(.vertical, 16)
        .frame(width: 420, alignment: .leading)
    }

    private var context: String {
        if let e = c.event { return "\(e.title) · \(PromptCard.time(e.start))" }
        if let app = c.app { return "\(app) is using your microphone." }
        return "A meeting"
    }
}

// MARK: - Brief

/// What to have in mind: today's aim, context, and the questions and actions earlier notes
/// left open. A tick is written to the note it came from; a deleted question never returns.
struct BriefPane: View {
    @EnvironmentObject var r: Recorder
    @EnvironmentObject var b: BriefModel
    @EnvironmentObject var pre: PreRead
    @State private var question = ""

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    ProjectButton(project: r.project, urge: true, size: 15) { r.chooseProject() }
                    Spacer()
                    if let d = b.lastMet { Text("Last met \(Self.day(d))").font(Theme.font(12)).foregroundStyle(Theme.muted) }
                }
                if !r.people.isEmpty {
                    Text(r.people).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                }
                briefing.padding(.top, 14)
                if !b.toRaise.isEmpty {
                    section("To raise today", b.toRaise.filter { !$0.done }.count)
                    ForEach(b.toRaise) { item in
                        BriefRow(item: item, toggle: { b.toggleRaise(item) }, drop: { b.dropRaise(item) },
                                 dropHelp: "Take this question off today's list").padding(.top, 10)
                    }
                }
                section("Open questions", b.questions.filter { !$0.done }.count)
                ForEach(b.questions) { item in
                    BriefRow(item: item, toggle: { b.toggle(item) }, drop: { b.drop(item) }).padding(.top, 10)
                }
                HStack(spacing: 10) {
                    Image(systemName: "plus").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted).frame(width: 18, height: 18)
                    TextField("Add a question", text: $question)
                        .textFieldStyle(.plain).font(Theme.font(14)).foregroundStyle(Theme.ink)
                        .onSubmit { b.add(question: question); question = "" }
                }
                .padding(.top, 10)
                if !b.actions.isEmpty {
                    section("Actions to chase", b.actions.filter { !$0.done }.count)
                    ForEach(b.actions) { item in BriefRow(item: item, toggle: { b.toggle(item) }, drop: nil).padding(.top, 10) }
                }
                PreReadBox(status: pre.isEmpty ? "Drop notes or a doc here and Jotter drafts questions to raise." : "").padding(.top, 24)
            }
            .padding(18)
            .frame(width: 420, alignment: .leading)
        }
    }

    private func section(_ title: String, _ left: Int) -> some View {
        HStack {
            Text(title).font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted)
            Spacer()
            if left > 0 { Text("\(left) left").font(Theme.font(12)).foregroundStyle(Theme.muted) }
        }
        .padding(.top, 20)
    }

    @ViewBuilder private var briefing: some View {
        if let br = b.briefing {
            VStack(alignment: .leading, spacing: 8) {
                if !br.aim.isEmpty {
                    Text("Today: \(br.aim)").font(Theme.font(15, .medium)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(br.points, id: \.self) { p in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("–").foregroundStyle(Theme.muted).frame(width: 18)
                        Text(p).font(Theme.font(13, .light)).foregroundStyle(Theme.body).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else if b.writingBriefing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                Text("Writing the briefing…").font(Theme.font(12)).foregroundStyle(Theme.muted)
            }
        } else if r.project.isEmpty && pre.isEmpty {
            Text("Choose a project and Jotter shows what its earlier notes left open.").font(Theme.font(13, .light)).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        } else if !b.hasNotes && pre.isEmpty {
            Text("No earlier notes for this project yet.").font(Theme.font(13, .light)).foregroundStyle(Theme.muted)
        }
    }

    static func day(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMM"
        return f.string(from: d)
    }
}

/// One question or action with its tick. The tick, the text and the delete button each keep
/// a fixed column, so rows line up whatever their length.
struct BriefRow: View {
    let item: BriefItem
    let toggle: () -> Void
    let drop: (() -> Void)?
    var dropHelp = "Delete this question. It will not come back in later calls."
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        if item.done {
                            Circle().fill(Theme.subtleOn)
                            Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.body)
                        } else {
                            Circle().strokeBorder(Theme.outline, lineWidth: 1.5)
                        }
                    }
                    .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.text).font(Theme.font(14)).strikethrough(item.done)
                            .foregroundStyle(item.done ? Theme.muted : Theme.ink)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !item.done && item.kind == .action {
                            (Text(item.owner.isEmpty ? "" : "\(item.owner) · ").foregroundColor(Theme.muted)
                                + Text(item.due).foregroundColor(item.overdue ? Theme.accentText : Theme.muted))
                                .font(Theme.font(12))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let drop {
                Button(action: drop) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.muted)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0)
                .help(dropHelp)
            }
        }
        .onHover { hovering = $0 }
    }
}

// MARK: - Notes

/// Notes drawn from a notes dictionary: the gist, the summary, decisions, actions and questions.
struct NotesBody: View {
    let notes: [String: Any]
    /// Adds or removes an action from the user's tasks. Nil where that is not offered.
    var setTask: ((_ headline: String, _ text: String, _ on: Bool) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let gist = notes["gist"] as? String, !gist.isEmpty {
                Text(gist).font(Theme.font(15, .medium)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            }
            let summary = (notes["summary"] as? String ?? "").components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "^[-*•]\\s*", with: "", options: .regularExpression) }
                .filter { !$0.isEmpty }
            if !summary.isEmpty { list(nil, summary) }
            list("Decided", (notes["decisions"] as? [String]) ?? [])
            let actions = (notes["actions"] as? [[String: Any]]) ?? []
            if !actions.isEmpty {
                head("Actions")
                ForEach(Array(actions.enumerated()), id: \.offset) { _, a in action(a) }
            }
            list("Open questions", (notes["openQuestions"] as? [String]) ?? [])
        }
    }

    private func head(_ title: String) -> some View {
        Text(title).font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted).padding(.top, 18)
    }

    @ViewBuilder private func list(_ title: String?, _ items: [String]) -> some View {
        if !items.isEmpty {
            if let title { head(title) }
            ForEach(items, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("–").foregroundStyle(Theme.muted)
                    Text((try? AttributedString(markdown: i)) ?? AttributedString(i)).font(Theme.font(13, .light)).foregroundStyle(Theme.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 8)
            }
        }
    }

    private func action(_ a: [String: Any]) -> some View {
        var who = "to be attributed"
        switch a["attribution"] as? String {
        case "me": who = "You"
        case "other": who = a["owner"] as? String ?? who
        default: break
        }
        let due = (a["due"] as? String).flatMap { $0.isEmpty ? nil : "due \($0)" }
        let meta = [who, due, a["stated"] as? Bool == false ? "suggested" : nil].compactMap { $0 }.joined(separator: " · ")
        let headline = a["headline"] as? String ?? "", text = a["text"] as? String ?? ""
        let task = a["task"] as? Bool == true
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                (Text(headline).font(Theme.font(13, .medium)).foregroundColor(Theme.ink) + Text("  \(text)").font(Theme.font(13, .light)).foregroundColor(Theme.body))
                    .fixedSize(horizontal: false, vertical: true)
                Text(meta).font(Theme.font(12)).foregroundStyle(a["attribution"] as? String == "me" ? Theme.accentText : Theme.muted)
            }
            Spacer(minLength: 0)
            if let setTask {
                Button(task ? "In tasks" : "Add to tasks") { setTask(headline, text, !task) }
                    .buttonStyle(PillButtonStyle(primary: task, small: true)).fixedSize()
                    .help(task ? "Take this out of your tasks" : "Make this a tick box in the note, so your task list picks it up")
            }
        }
        .padding(.top, 10)
    }
}

struct NotesPane: View {
    let review: Bool
    @EnvironmentObject var r: Recorder
    @EnvironmentObject var m: DeckModel
    @EnvironmentObject var jot: Companion

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                if review { finished } else { soFar }
            }
            .padding(18)
            .frame(width: 420, alignment: .leading)
            .textSelection(.enabled)
        }
    }

    private func header(_ title: String, @ViewBuilder _ actions: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(title).font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted)
            Spacer()
            actions()
        }
        .padding(.bottom, 14)
    }

    @ViewBuilder private var soFar: some View {
        if jot.writingNotes {
            header("Notes so far") { EmptyView() }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                Text("Writing notes from what has been said. The recording carries on.").font(Theme.font(13, .light)).foregroundStyle(Theme.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let notes = jot.notesSoFar {
            header("Notes so far · up to \(Recorder.clock(jot.notesTo))") {
                Button("Copy") { Clipboard.copy(MeetingNotes.plain(notes)) }.buttonStyle(PillButtonStyle(small: true))
                Button("Bring up to date") { r.writeNotesSoFar() }.buttonStyle(PillButtonStyle(small: true))
            }
            NotesBody(notes: notes)
            Rectangle().fill(Theme.rule).frame(height: 1).padding(.top, 18)
            Text("Still recording. The notes written when you stop cover the whole meeting and replace these.")
                .font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
        } else {
            header("Notes so far") { EmptyView() }
            Text("Jotter can write notes from everything said up to now. The recording carries on, and the notes written when you stop cover the whole meeting.")
                .font(Theme.font(13, .light)).foregroundStyle(Theme.body).fixedSize(horizontal: false, vertical: true)
            Button("Write notes so far") { r.writeNotesSoFar() }.buttonStyle(PillButtonStyle(primary: true)).padding(.top, 14)
        }
        if let p = jot.problem {
            Text(p).font(Theme.font(12)).foregroundStyle(Theme.accentText).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
        }
    }

    @ViewBuilder private var finished: some View {
        if m.reviewNotes.isEmpty {
            header("Notes") { EmptyView() }
            Text("No notes were written for this meeting. The Meetings window can write them.").font(Theme.font(13, .light)).foregroundStyle(Theme.body)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Meetings") { if let f = m.review { MeetingsWindow.shared.show(meeting: f) } }.buttonStyle(PillButtonStyle(small: true)).padding(.top, 12)
        } else {
            header("Notes") {
                Button("Copy notes") { Clipboard.copy(MeetingNotes.plain(m.reviewNotes)) }.buttonStyle(PillButtonStyle(small: true))
                Button("Copy actions") { Clipboard.copy(MeetingNotes.actionsText(m.reviewNotes)) }.buttonStyle(PillButtonStyle(small: true))
                ShareLink(item: MeetingNotes.plain(m.reviewNotes)) { Text("Share") }.buttonStyle(PillButtonStyle(small: true))
            }
            HStack(spacing: 8) {
                Text("Filed in").font(Theme.font(12)).foregroundStyle(Theme.muted)
                ProjectButton(project: m.reviewProject, empty: "Needs filing: choose a folder", urge: true) { refile() }
                Spacer()
            }
            .padding(.bottom, m.reviewProblem == nil ? 14 : 4)
            if let problem = m.reviewProblem {
                Text(problem).font(Theme.font(12)).foregroundStyle(Theme.redText).fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
            }
            NotesBody(notes: m.reviewNotes) { headline, text, on in
                guard let f = m.review else { return }
                MeetingNotes.setTask(recording: f, headline: headline, text: text, on)
                m.loadReview()
            }
        }
    }

    private func refile() {
        guard let folder = m.review else { return }
        ProjectChooser.choose { name in
            do {
                _ = try MeetingNotes.move(recording: folder, to: name)
                m.loadReview()
            } catch {
                m.loadReview()
                m.reviewProblem = "Couldn't file this in \(MeetingNotes.label(name)): \(error.localizedDescription)"
            }
            NotificationCenter.default.post(name: .jotterMeetingsChanged, object: nil)
        }
    }
}

// MARK: - Transcript

struct TranscriptPane: View {
    let review: Bool
    @EnvironmentObject var live: LiveTranscript

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(review ? "Transcript" : "Transcript so far").font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Copy") { Clipboard.copy(live.text().replacingOccurrences(of: "**", with: "")) }.buttonStyle(PillButtonStyle(small: true))
                    .disabled(live.lines.isEmpty)
            }
            .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let p = live.problem {
                            Text("\(p) The recording is not affected, and the full transcript is written when you stop.")
                                .font(Theme.font(12)).foregroundStyle(Theme.accentText).fixedSize(horizontal: false, vertical: true)
                        } else if live.lines.isEmpty {
                            Text(review ? "No transcript for this meeting." : "Words appear here a few seconds after they are said.")
                                .font(Theme.font(13, .light)).foregroundStyle(Theme.muted)
                        }
                        ForEach(live.lines) { l in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(l.who).font(Theme.font(12, .semibold)).foregroundStyle(l.who == "You" ? Theme.ink : Theme.body)
                                    Text(Transcribe.clock(l.start)).font(Theme.font(11)).monospacedDigit().foregroundStyle(Theme.muted)
                                }
                                .frame(width: 40, alignment: .leading)
                                Text(l.text).font(Theme.font(13, .light)).foregroundStyle(Theme.body).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(l.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 18).padding(.bottom, 18)
                    .textSelection(.enabled)
                }
                .onChange(of: live.lines.last) { _ in if !review { proxy.scrollTo("end", anchor: .bottom) } }
                .onAppear { if !review { proxy.scrollTo("end", anchor: .bottom) } }
            }
        }
        .frame(width: 420, alignment: .leading)
    }
}

// MARK: - Jotter's side

/// What Jotter noticed, what it looked up, and the conversation with the meeting. Each is a
/// label and one line that opens for more. The ask field stays at the bottom.
struct JotterSide: View {
    let review: Bool
    @EnvironmentObject var r: Recorder
    @EnvironmentObject var b: BriefModel
    @EnvironmentObject var m: DeckModel
    @EnvironmentObject var jot: Companion
    @State private var question = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("From Jotter").font(Theme.font(12, .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                Text(status).font(Theme.font(12)).foregroundStyle(Theme.muted)
                if !review && ModelAccess.route() != nil {
                    Button { Task { await jot.read() } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.body)
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(jot.reading).help("Read the call now")
                }
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 8)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if jot.remarks.isEmpty {
                        Text(empty).font(Theme.font(13, .light)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 18).padding(.top, 6)
                    }
                    ForEach(jot.remarks) { remark in
                        RemarkRow(remark: remark, boxed: remark.id == boxed, review: review)
                    }
                }
                .padding(.bottom, 12)
            }
            HStack(spacing: 8) {
                TextField("Ask about this meeting, or ask for more ideas", text: $question)
                    .textFieldStyle(.plain).font(Theme.font(13)).foregroundStyle(Theme.ink)
                    .focused($typing)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.inverse)
                        .frame(width: 24, height: 24).background(Circle().fill(question.isEmpty ? Theme.outline : Theme.ink))
                }
                .buttonStyle(.plain).disabled(question.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 36)
            .background(Capsule().fill(Theme.subtleFill))
            .overlay(Capsule().strokeBorder(typing ? Theme.outline : Theme.subtleLine))
            .padding(.horizontal, 18).padding(.bottom, 16)
            .help("Answers come from the transcript and are added to the meeting note. Start with \u{201C}look up\u{201D} to search the web. (right ⌘ J)")
        }
        .onChange(of: m.askFocus) { _ in typing = true }
        .onAppear { jot.seen() }
    }

    /// Only the newest remark still waiting for the user gets a box with its buttons showing.
    private var boxed: String? { jot.remarks.first { $0.fresh && $0.kind != .youAsked && $0.kind != .lookedUp }?.id }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        jot.ask(q)
        if let id = jot.remarks.first?.id { m.expanded.insert(id) }
        question = ""
    }

    private var status: String {
        if review { return jot.remarks.isEmpty ? "" : "\(jot.remarks.count) from the call" }
        if ModelAccess.route() == nil { return "No model connected" }
        if jot.reading { return "Reading the call…" }
        guard JoinIn.minutes > 0 else { return "Joining in is off" }
        let next = jot.nextRead.map { max(1, Int(($0.timeIntervalSinceNow / 60).rounded(.up))) }
        let wait = next.map { "next in \($0) min" } ?? ""
        return jot.readTo > 0 ? "Read to \(Recorder.clock(jot.readTo)) · \(wait)" : "First read \(wait.replacingOccurrences(of: "next ", with: ""))"
    }

    private var empty: String {
        if review { return "Ask anything about this meeting. Answers come from the transcript and are added to the note." }
        if JoinIn.minutes == 0 { return "Joining in is off in Settings. You can still ask about the meeting below." }
        return "Every \(JoinIn.minutes) minutes Jotter reads the call and adds a question, an idea or a loose end here when one is worth your attention."
    }
}

struct RemarkRow: View {
    let remark: Remark
    let boxed: Bool
    let review: Bool
    @EnvironmentObject var b: BriefModel
    @EnvironmentObject var m: DeckModel
    @EnvironmentObject var jot: Companion

    private var isOpen: Bool { boxed || m.expanded.contains(remark.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if m.expanded.contains(remark.id) { m.expanded.remove(remark.id) } else { m.expanded.insert(remark.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(remark.kind.label).font(Theme.font(12, .semibold))
                        .foregroundStyle(boxed ? Theme.accentText : Theme.muted).frame(width: 82, alignment: .leading)
                    Text(remark.line).font(Theme.font(13, boxed ? .regular : .light)).foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if !boxed {
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.muted)
                            .frame(width: 16)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen { more.padding(.leading, 82).padding(.top, 6) }
        }
        .padding(.horizontal, boxed ? 14 : 0).padding(.vertical, boxed ? 12 : 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(boxed ? Theme.surface : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(boxed ? Theme.rule : Color.clear))
        .padding(.horizontal, boxed ? 10 : 18).padding(.vertical, boxed ? 4 : 0)
    }

    @ViewBuilder private var more: some View {
        VStack(alignment: .leading, spacing: 8) {
            if remark.pending {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                    Text("Reading the transcript…").font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
            }
            if !remark.more.isEmpty {
                Text((try? AttributedString(markdown: remark.more, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(remark.more))
                    .font(Theme.font(13, .light)).foregroundStyle(Theme.body)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            ForEach(remark.sources, id: \.self) { s in
                if let url = URL(string: s.url) {
                    Link(destination: url) {
                        Text(s.title.isEmpty ? (url.host ?? s.url) : s.title).font(Theme.font(12)).underline().foregroundStyle(Theme.body).lineLimit(1)
                    }
                }
            }
            if remark.kind != .youAsked { Text("at \(Recorder.clock(remark.at))").font(Theme.font(11)).monospacedDigit().foregroundStyle(Theme.muted) }
            HStack(spacing: 8) {
                if !review && (remark.kind == .ask || remark.kind == .open) {
                    Button("Add to questions") {
                        b.add(question: remark.line)
                        jot.remove(remark)
                    }
                    .buttonStyle(PillButtonStyle(primary: boxed, small: true)).fixedSize()
                }
                if remark.kind == .youAsked || remark.kind == .lookedUp, !remark.pending {
                    Button("Copy") { Clipboard.copy(remark.kind == .youAsked ? remark.more : "\(remark.line)\n\(remark.more)") }
                        .buttonStyle(PillButtonStyle(small: true))
                }
                if remark.kind != .youAsked {
                    Button(boxed ? "Not useful" : "Remove") { jot.remove(remark) }.buttonStyle(PillButtonStyle(small: true)).fixedSize()
                }
                if boxed { Button("Keep") { jot.settle(remark) }.buttonStyle(PillButtonStyle(small: true)).fixedSize().help("Keep it in the list as one line") }
            }
        }
    }
}
