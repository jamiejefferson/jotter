import AppKit
import SwiftUI

/// Today's calendar, read every ten minutes off the main thread, so the prompt and a
/// recording's project never wait on the calendar. Empty where no calendar is set up.
@MainActor
final class Agenda {
    static let shared = Agenda()
    private(set) var events: [WorkCalendar.Event] = []
    private var fetched: Date?
    private var fetching = false
    private var wait: TimeInterval = 600

    func refreshIfDue() {
        guard Profile.calendarId != nil, !fetching, fetched.map({ Date().timeIntervalSince($0) > wait }) ?? true else { return }
        fetching = true
        let now = Date()
        Task.detached(priority: .utility) {
            let list = WorkCalendar.fetch(from: now.addingTimeInterval(-3 * 3600), to: now.addingTimeInterval(12 * 3600))
            await MainActor.run {
                // A failed read keeps the last list and tries again in a minute: the network is
                // often not back yet in the seconds after the lid opens.
                if let list { Agenda.shared.events = list }
                Agenda.shared.wait = list == nil ? 60 : 600
                Agenda.shared.fetched = Date()
                Agenda.shared.fetching = false
            }
        }
    }

    /// The meeting in progress, counting from ten minutes before its start.
    func current(at now: Date = Date()) -> WorkCalendar.Event? {
        events.filter { now >= $0.start.addingTimeInterval(-600) && now <= $0.end }
            .min { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }
    }

    /// A meeting about to start or just started: three minutes before to two minutes after.
    /// `last` is the previous check. When the Mac slept through that window, a meeting that
    /// began in the last half hour and is still running counts too. Only invites with other
    /// people or a call link count, so "lunch" and reminders in the calendar raise nothing.
    func starting(at now: Date = Date(), since last: Date? = nil) -> WorkCalendar.Event? {
        let slept = last.map { now.timeIntervalSince($0) > 60 } ?? false
        return events.filter { e in
            guard now >= e.start.addingTimeInterval(-180), Self.isMeeting(e) else { return false }
            if now <= e.start.addingTimeInterval(120) { return true }
            guard slept, let last else { return false }
            return last <= e.start.addingTimeInterval(120) && now <= e.start.addingTimeInterval(1800) && now < e.end
        }.max { $0.start < $1.start }
    }

    static func isMeeting(_ e: WorkCalendar.Event) -> Bool {
        let d = e.description.lowercased()
        return !e.invitees.isEmpty || ["teams.microsoft.com", "teams.live.com", "zoom.us", "meet.google.com", "webex.com"].contains { d.contains($0) }
    }
}

/// The meetings the user has said no to. A refused series or kind of call raises no question
/// until "Ask again" in Settings.
enum Refusals {
    private static let d = UserDefaults.standard

    static var series: [String] {
        get { d.stringArray(forKey: "refusedSeries") ?? [] }
        set { d.set(newValue, forKey: "refusedSeries") }
    }
    /// Calls an app starts with no calendar invite behind them.
    static var withoutInvite: Bool {
        get { d.bool(forKey: "refuseCallsWithoutInvite") }
        set { d.set(newValue, forKey: "refuseCallsWithoutInvite") }
    }
    private static var day: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
    static var today: Bool {
        get { d.string(forKey: "refusedDay") == day }
        set { d.set(newValue ? day : "", forKey: "refusedDay") }
    }

    private static func key(_ title: String) -> String { title.trimmingCharacters(in: .whitespaces).lowercased() }

    static func refuse(series title: String) {
        guard !key(title).isEmpty, !series.contains(where: { key($0) == key(title) }) else { return }
        series.append(title.trimmingCharacters(in: .whitespaces))
    }

    static func askAgain(series title: String) { series.removeAll { key($0) == key(title) } }

    /// True when the user has already said no to this kind of meeting.
    static func blocks(event: WorkCalendar.Event?) -> Bool {
        if today { return true }
        if let event { return series.contains { key($0) == key(event.title) } }
        return withoutInvite
    }
}

/// Picks a project with the standard Finder panel, opened at the notes' Projects folder.
/// New Folder in that panel makes a new project.
@MainActor
enum ProjectChooser {
    static func choose(message: String = "Choose the folder for this meeting, or make one with New Folder. A folder in Projects is a project.",
                       done: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        try? FileManager.default.createDirectory(at: Projects.folder, withIntermediateDirectories: true)
        panel.directoryURL = Projects.folder
        panel.prompt = "Choose"
        panel.message = message
        // Above Jotter's own floating surface, which would otherwise cover it.
        panel.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let name = project(for: url) else {
                // The Projects folder holds projects and no notes. Say so and ask again:
                // closing without a word leaves the note where it was with no reason given.
                choose(message: "Projects holds project folders. Open one, make one with New Folder, or choose any other folder.", done: done)
                return
            }
            done(name)
        }
    }

    /// The project a chosen folder belongs to: anything inside a project folder counts as
    /// that project, and a new folder becomes one. Nil for a folder outside Projects.
    static func project(for url: URL, about: String = "") -> String? {
        MeetingNotes.place(forChosen: url, about: about)
    }
}

/// The question Jotter asks before a meeting. It names the project matched from the invite,
/// says who is invited and what earlier notes left open, and can wait and start by itself
/// at the invite time. The deck draws it.
@MainActor
final class PromptCard: ObservableObject {
    static let shared = PromptCard()
    enum Stage { case hidden, asking, waiting }

    @Published private(set) var stage: Stage = .hidden { didSet { if stage != oldValue { Deck.shared.refresh() } } }
    @Published private(set) var event: WorkCalendar.Event?
    /// The app holding the microphone, when that is what raised the question.
    @Published private(set) var app: String?
    @Published private(set) var matched = false
    @Published private(set) var summary = ""
    @Published var project = "" { didSet { if project != oldValue { matched = false; summarise(); warm() } } }
    /// True while the briefing is drafted from the pre-read, before the meeting starts.
    @Published private(set) var drafting = false
    /// How many questions to raise the pre-read gave, once drafted.
    @Published private(set) var drafted: Int?
    private var warmTimer: Timer?
    private var watchingPreRead = false

    private var startTimer: Timer?
    private var expiry: Timer?
    var preview = false

    static func time(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    /// True when "Start at" can be offered: the invite time is still ahead.
    var canWait: Bool { event.map { $0.start.timeIntervalSinceNow > 20 } ?? false }

    /// "With Hannah Reid, Michael Osei and 2 others", from the invite.
    var people: String {
        let names = event?.invitees ?? []
        guard !names.isEmpty else { return "" }
        let shown = names.prefix(3).joined(separator: ", ")
        let rest = names.count - 3
        return "With \(shown)" + (rest > 0 ? " and \(rest) other\(rest == 1 ? "" : "s")" : "")
    }

    /// What the invite says the meeting is for, without the join details.
    var about: String { event.map { MeetingNotes.inviteAbout($0.description) } ?? "" }

    func ask(event: WorkCalendar.Event?, app: String?) {
        if !watchingPreRead {
            watchingPreRead = true
            PreRead.shared.whenChanged { PromptCard.shared.warm() }
        }
        self.event = event
        self.app = app
        let match = event.flatMap { ProjectMatch.project(forInvite: $0.title) }
        project = match ?? ""
        matched = match != nil
        summarise()
        stage = .asking
        expiry?.invalidate()
        // An untouched question for a calendar meeting goes ten minutes after the start.
        if app == nil, let event {
            expiry = Timer.scheduledTimer(withTimeInterval: max(60, event.start.timeIntervalSinceNow + 600), repeats: false) { _ in
                // A question with a pre-read in it has been touched, so it stays.
                Task { @MainActor in if PromptCard.shared.stage == .asking && PreRead.shared.isEmpty { PromptCard.shared.close() } }
            }
        }
    }

    private func summarise() {
        guard !project.isEmpty else { summary = ""; return }
        let b = Brief.load(project: project)
        guard let last = b.lastMet else { summary = "No earlier notes for this project."; return }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.dateFormat = "d MMM"
        func count(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }
        if b.questions.isEmpty && b.actions.isEmpty { summary = "Last met \(f.string(from: last)). Nothing left open."; return }
        summary = "Since \(f.string(from: last)): \(count(b.questions.count, "open question", "open questions")), "
            + "\(count(b.actions.count, "action to chase", "actions to chase"))."
    }

    func chooseProject() {
        ProjectChooser.choose { [weak self] name in self?.project = name }
    }

    /// What the pre-read box on the card says.
    var prereadStatus: String {
        if PreRead.shared.isEmpty { return "Jotter reads it before the call and drafts questions to get people talking about." }
        if drafting { return "Reading it and drafting questions to raise…" }
        if ModelAccess.route() == nil { return "Jotter needs its model connection in Settings to draft questions." }
        if let n = drafted, n > 0 { return n == 1 ? "1 question to raise is ready in the brief. Jotter prompts you with it during the call." : "\(n) questions to raise are ready in the brief. Jotter prompts you with them during the call." }
        return "Jotter uses this during the call."
    }

    /// Drafts the briefing as soon as the pre-read settles, so it is ready when the meeting starts.
    /// The recording's brief finds it in the cache under the same key.
    func warm() {
        warmTimer?.invalidate()
        drafted = nil
        guard stage != .hidden, !preview, !PreRead.shared.isEmpty, ModelAccess.route() != nil else { drafting = false; return }
        drafting = true
        warmTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { _ in
            Task { @MainActor in
                let c = PromptCard.shared
                let project = c.project, title = c.event?.title ?? "", about = c.event?.description ?? ""
                let pre = PreRead.shared, mark = pre.fingerprint
                let loaded = Brief.load(project: project)
                let key = Brief.briefingKey(loaded, invite: title, preread: mark)
                let b: Briefing?
                if let cached = Brief.cachedBriefing(project: project, key: key) { b = cached }
                else { b = await Brief.writeBriefing(project: project, loaded: loaded, inviteTitle: title, inviteAbout: about, preread: pre.text(), key: key) }
                guard pre.fingerprint == mark, c.project == project else { return }
                c.drafted = b?.questions?.count ?? 0
                c.drafting = false
            }
        }
    }

    func recordNow() {
        let project = self.project
        hide()
        let r = Deck.shared.recorder
        if !r.isRecording {
            r.start(.meeting, project: project)
            CallWatcher.shared.recordingStartedFromPrompt()
        }
    }

    /// Shrinks to the strip and records by itself at the invite time.
    func startAtInvite() {
        guard let event, canWait else { return recordNow() }
        expiry?.invalidate()
        stage = .waiting
        startTimer?.invalidate()
        startTimer = Timer.scheduledTimer(withTimeInterval: event.start.timeIntervalSinceNow, repeats: false) { _ in
            Task { @MainActor in if PromptCard.shared.stage == .waiting { PromptCard.shared.recordNow() } }
        }
    }

    /// Closing without recording throws the pre-read away with the question.
    func close() { hide(); PreRead.shared.clear() }

    enum Refusal { case series, withoutInvite, today }

    /// "Not this time", with the choice to stop asking about meetings like this one.
    func refuse(_ kind: Refusal) {
        switch kind {
        case .series: if let event { Refusals.refuse(series: event.title) }
        case .withoutInvite: Refusals.withoutInvite = true
        case .today: Refusals.today = true
        }
        hide()
        PreRead.shared.clear()
    }

    /// The call that raised the question has ended, so it no longer applies.
    func withdrawMicPrompt() {
        if stage == .asking, app != nil { hide(); PreRead.shared.clear() }
    }

    private func hide() {
        startTimer?.invalidate(); startTimer = nil
        expiry?.invalidate(); expiry = nil
        stage = .hidden
    }

    /// The project for a recording started by hand: the one in the question if it is for this
    /// meeting, otherwise the match for the invite in progress. The question then steps aside.
    func claimProject(at now: Date = Date()) -> (project: String, event: WorkCalendar.Event?) {
        if stage != .hidden {
            let p = project, e = event
            hide()
            if !p.isEmpty || e != nil { return (p, e) }
        }
        let e = Agenda.shared.current(at: now)
        return (e.flatMap { ProjectMatch.project(forInvite: $0.title) } ?? "", e)
    }
}

/// Close, minimise and expand, where a Mac window keeps them. A control with nothing to do is dimmed.
struct WindowControls: View {
    var close: (() -> Void)?
    var closeHelp = "Close"
    var minimise: (() -> Void)?
    var expand: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            WindowControl(symbol: "xmark", help: close == nil ? "Stop the recording to close" : closeHelp, action: close)
            WindowControl(symbol: "minus", help: "Minimise to the strip", action: minimise)
            WindowControl(symbol: "arrow.up.left.and.arrow.down.right", help: "Expand", action: expand)
        }
    }
}

private struct WindowControl: View {
    let symbol: String
    let help: String
    let action: (() -> Void)?
    @State private var over = false

    var body: some View {
        Button { action?() } label: {
            Image(systemName: symbol).font(.system(size: 8, weight: .heavy))
                .foregroundStyle(action == nil ? Theme.outline : over ? Theme.inverse : Theme.ink)
                .frame(width: 18, height: 18)
                .background(Circle().fill(action == nil ? Theme.subtleFill : over ? Theme.ink : Theme.subtleOn))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .onHover { over = $0 }
        .help(help)
    }
}

/// Moves its window when dragged, as a title bar does. The deck is never the active window,
/// so the first click has to start the drag.
struct WindowDrag: NSViewRepresentable {
    final class Area: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) {}
}

/// The project a meeting is filed under. Pressing it opens the Finder panel at the notes'
/// Projects folder.
struct ProjectButton: View {
    let project: String
    var empty = "Choose project"
    var urge = false
    var size: CGFloat = 12
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 6) {
                Image(systemName: "folder").font(.system(size: size - 2, weight: .semibold))
                Text(project.isEmpty ? empty : MeetingNotes.label(project)).font(Theme.font(size, project.isEmpty ? .regular : .medium)).lineLimit(1)
            }
            .foregroundStyle(project.isEmpty ? (urge ? Theme.accentText : Theme.muted) : Theme.ink)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Choose the folder, or make one with New Folder")
    }
}
