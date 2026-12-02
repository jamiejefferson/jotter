import AppKit

/// macOS hides menu bar icons that do not fit beside the notch, and it starts with the ones nearest the notch.
/// A new icon starts nearest the notch, so Jotter asks for a place further right the first time it runs.
enum MenuBarIcon {
    /// The key AppKit writes when someone ⌘-drags the icon. A saved place wins over this one.
    private static let key = "NSStatusItem Preferred Position Item-0"

    static func claimPlace() {
        if UserDefaults.standard.object(forKey: key) == nil { UserDefaults.standard.set(300.0, forKey: key) }
    }

    /// Writes a line to the log each time the icon goes out of sight or comes back.
    @MainActor static func watch() {
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow, window.className.contains("StatusBar") else { return }
            // The icon settles a moment after launch, so the first line waits for that.
            Task { @MainActor in if wasHidden != nil { report() } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Task { @MainActor in report(always: true) } }
    }

    @MainActor private static var wasHidden: Bool?

    @MainActor private static func report(always: Bool = false) {
        let place = shown()
        let hidden = place == nil
        guard always || hidden != wasHidden else { return }
        wasHidden = hidden
        KeyLog.write(place.map { "icon: in the menu bar at x=\(Int($0.x)), \(Int($0.clear)) points clear of the edge" }
                     ?? "icon: out of sight, the menu bar has no room for it")
    }

    /// Where the icon sits, when it sits in a menu bar and clear of the notch.
    @MainActor private static func shown() -> (x: CGFloat, clear: CGFloat)? {
        for window in NSApp.windows where window.className.contains("StatusBar") {
            let frame = window.frame
            guard frame.width > 0 else { continue }
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(frame) }) else { continue }
            // On a screen with a notch the icons live in the area to its right.
            let edge = screen.auxiliaryTopRightArea.map { $0.width > 0 ? $0.minX : screen.frame.minX } ?? screen.frame.minX
            if frame.minX >= edge { return (frame.minX, frame.minX - edge) }
        }
        return nil
    }
}
