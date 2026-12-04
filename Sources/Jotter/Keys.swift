import AppKit
import CoreGraphics

/// Right Command held with one more key drives the deck from any app: 1 to 4 open a view,
/// J asks, N writes notes so far, B folds, P pauses and full stop stops. The key is taken
/// before the app in front sees it, which needs the Accessibility permission dictation
/// already uses.
///
/// Every key press on the Mac passes through this while it listens, so it listens only while
/// the deck is on screen, runs on its own thread, and decides from a small copy of the
/// deck's state. A busy main thread in Jotter can never hold up typing elsewhere.
final class CommandKeys: @unchecked Sendable {
    static let shared = CommandKeys()

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "rightCommandKeys") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "rightCommandKeys"); shared.setEnabled(newValue) }
    }

    struct State {
        var on = true
        var prompt = false
        var note = false
        var meeting = false
        var review = false
        var any: Bool { prompt || note || meeting || review }
    }

    private let lock = NSLock()
    private var state = State()
    private var port: CFMachPort?
    private var started = false
    /// Keys taken on the way down, so their release is taken too. Touched only on the tap's thread.
    private var swallowed: Set<Int64> = []

    private func setEnabled(_ on: Bool) {
        lock.lock(); state.on = on; let s = state; let p = port; lock.unlock()
        if let p { CGEvent.tapEnable(tap: p, enable: s.on && s.any) }
    }

    /// Called whenever what the deck shows changes.
    func update(prompt: Bool, note: Bool, meeting: Bool, review: Bool) {
        lock.lock()
        state.prompt = prompt; state.note = note; state.meeting = meeting; state.review = review
        state.on = UserDefaults.standard.object(forKey: "rightCommandKeys") as? Bool ?? true
        let s = state; let p = port
        lock.unlock()
        if let p { CGEvent.tapEnable(tap: p, enable: s.on && s.any) }
        else if s.on && s.any { start() }
    }

    /// Which keys mean something in a given state.
    static func handles(_ code: Int64, _ s: State) -> Bool {
        guard s.on else { return false }
        if s.meeting { return [35, 47, 18, 19, 20, 21, 11, 38, 45].contains(code) }   // P . 1 2 3 4 B J N
        if s.note { return code == 35 || code == 47 }
        if s.review { return [19, 20, 21, 11, 38].contains(code) }
        return s.prompt && code == 15                                                   // R
    }

    private func start() {
        lock.lock(); let already = started; lock.unlock()
        guard !already, AXIsProcessTrusted() else { return }
        lock.lock(); started = true; lock.unlock()
        let thread = Thread { [self] in
            let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: CGEventMask(mask), callback: { _, type, event, _ in
                CommandKeys.shared.handle(type, event) ? Unmanaged.passUnretained(event) : nil
            }, userInfo: nil) else {
                lock.lock(); started = false; lock.unlock()
                KeyLog.write("right ⌘ keys: the event tap could not be created")
                return
            }
            lock.lock(); self.port = port; let s = state; lock.unlock()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: s.on && s.any)
            KeyLog.write("right ⌘ keys: listening")
            CFRunLoopRun()
        }
        thread.name = "com.eqtr.jotter.keys"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Runs on the tap's thread. Returns false to keep the key from the app in front.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        lock.lock(); let s = state; let p = port; lock.unlock()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Switching the tap off sends this event too. Answering it with another "off"
            // sends it again, without end, so only a tap that should listen is switched back on.
            if let p, s.on, s.any { CGEvent.tapEnable(tap: p, enable: true) }
            return true
        }
        let flags = event.flags.rawValue
        let rightCommand = flags & 0x10 != 0
        if type == .flagsChanged {
            DispatchQueue.main.async { MainActor.assumeIsolated { CommandKeys.held(rightCommand) } }
            return true
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp { return swallowed.remove(code) == nil }
        // Right Command alone: no left Command, Shift, Control or Option with it.
        let others = CGEventFlags.maskShift.rawValue | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue | 0x08
        guard rightCommand, flags & others == 0, Self.handles(code, s) else { return true }
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.main.async { MainActor.assumeIsolated { CommandKeys.act(code) } }
        }
        swallowed.insert(code)
        return false
    }

    @MainActor private static var showKeys: Timer?

    /// Held for a moment, right Command shows the keys on the deck.
    @MainActor private static func held(_ down: Bool) {
        showKeys?.invalidate()
        if down {
            showKeys = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { _ in Task { @MainActor in Deck.shared.model.keysHeld = true } }
        } else {
            Deck.shared.model.keysHeld = false
        }
    }

    @MainActor static func act(_ code: Int64) {
        let deck = Deck.shared
        let r = deck.recorder
        let m = deck.model
        NotificationCenter.default.post(name: .jotterShortcutUsed, object: nil)
        func toggleSheet() { if m.open { m.fold() } else { m.peeking = false; m.open = true } }
        switch code {
        case 15: if r.kind == nil, PromptCard.shared.stage != .hidden { PromptCard.shared.recordNow() }
        case 35: r.togglePause()
        case 47: r.stop()
        case 18: if r.kind == .meeting { m.show(.brief) }
        case 19: m.show(.notes)
        case 20: m.show(.transcript)
        case 21: toggleSheet(); r.companion.seen()
        case 11: toggleSheet()
        case 38: deck.focusAsk()
        case 45:
            guard r.kind == .meeting else { return }
            m.peeking = false; m.pane = .notes; m.open = true
            r.writeNotesSoFar()
        default: break
        }
    }
}
