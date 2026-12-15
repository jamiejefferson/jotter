import AppKit
import SwiftUI

/// Canon and Indy's visual language, taken from `Canon/canon/ui.py` and
/// `Indy/engine/aircover/ui.py` (Geist, one signature red, pill buttons, 16px-radius cards,
/// the lowercase heavy wordmark with an accent bar), turned to dark: Canon's ink #111111
/// becomes the ground and the greys invert around it.
enum Theme {
    static let ground = Color(hex: 0x111111)   // window and panel background
    static let surface = Color(hex: 0x1A1A1A)  // cards, button fills
    static let zone = Color(hex: 0x232323)     // grouped areas, selected rows
    static let rail = Color(hex: 0x151515)     // side list, footer
    static let rule = Color(hex: 0x2C2C2C)
    static let outline = Color(hex: 0x555555)
    static let ink = Color(hex: 0xF2F2F2)      // primary text and outlines
    static let body = Color(hex: 0xC4C4C4)
    static let muted = Color(hex: 0x8F8F8F)
    static let inverse = Color(hex: 0x111111)  // text on an ink-filled pill
    static let onAccent = Color.white
    static let accent = Color(hex: 0xEC055E)   // the signature red: fills, bars, dots, borders. Never text below 24px
    static let dot = accent
    static let redText = ink                   // small text that needs attention is ink, with a dot beside it (the red is 4.27:1 on the ground)
    static let accentText = ink                // small text that asks for a choice is ink; the system has one red and no tints
    /// EQTR OS secondary colours (2026-12-15). They support the red and never replace it. Use one only
    /// where a design calls for it. On this dark ground lime, coral and blue can carry text and marks;
    /// green is a fill only, under white text. Text on a blue fill is ink.
    static let secondaryGreen = Color(hex: 0x426900)
    static let secondaryBlue = Color(hex: 0x018AEF)
    static let secondaryCoral = Color(hex: 0xFF7385)
    static let secondaryLime = Color(hex: 0xA5F16E)
    /// Quiet fills and hairlines for buttons, fields and pills.
    static let subtleFill = Color.white.opacity(0.06)
    static let subtleLine = Color.white.opacity(0.10)
    static let subtleOn = Color.white.opacity(0.14)
    static let groundNS = NSColor(srgbRed: 0x11 / 255, green: 0x11 / 255, blue: 0x11 / 255, alpha: 1)

    /// Registers the Geist fonts shipped inside the app, so the layout holds on Macs that
    /// don't have Geist installed. Call once at launch, before any view draws.
    static func registerFonts() {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "ttf" {
            // Fails harmlessly with "already registered" where Geist is also installed.
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    /// Geist, shipped in the app; the system font only if those files are missing.
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        hasGeist ? .custom("Geist", size: size).weight(weight) : .system(size: size, weight: weight)
    }

    /// Checked by family, which the bundled static files and an installed copy both provide.
    private static let hasGeist = NSFontManager.shared.availableFontFamilies.contains("Geist")

    /// Optima, which every Mac ships, for small copy: descriptions, notes, meeting details, status
    /// lines and transcripts. Geist keeps titles and everything pressed or typed into, as in the
    /// EQTR OS standard Catalog holds. Optima has two weights, 400 and 700.
    static func copy(_ size: CGFloat, bold: Bool = false) -> Font {
        .custom(bold ? "Optima-Bold" : "Optima-Regular", size: size)
    }

    // Type scale from Canon's style sheet.
    static let h1 = font(28, .medium)          // Canon h1 is 40px; scaled for a window
    static let h2 = font(17, .semibold)
    // Light weights: regular Geist reads heavy as light text on a dark ground.
    static let text = font(14, .light)
    static let secondary = font(13, .light)
    static let meta = font(12)
    static let kind = font(12, .semibold)
    static let note = copy(13)     // copy at the secondary size
    static let small = copy(12)    // copy at the meta size

    /// Dark only, so system controls (menus, checkboxes, fields) match the palette.
    static let appearance = NSAppearance(named: .darkAqua)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

/// A pill button with a faint fill and hairline, or the accent fill for the one primary action.
struct PillButtonStyle: ButtonStyle {
    var primary = false
    var small = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(small ? Theme.font(12) : Theme.font(13, .medium))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, small ? 12 : 16).padding(.vertical, small ? 4 : 7)
            .foregroundStyle(!enabled ? Theme.muted : primary ? Theme.onAccent : Theme.ink)
            .background(Capsule().fill(primary && enabled ? Theme.accent : enabled ? Theme.subtleFill : Color.clear))
            .overlay(Capsule().strokeBorder(primary && enabled ? Color.clear : Theme.subtleLine, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// A link-style button in Canon's body grey.
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Theme.secondary).foregroundStyle(Theme.body)
            .underline(configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// Canon's status pill.
struct StatusPill: View {
    enum Style { case solid, outline, dashed, accent }
    let text: String
    var style: Style = .outline

    var body: some View {
        Text(text)
            .font(Theme.meta)
            .padding(.horizontal, 9).padding(.vertical, 1)
            .foregroundStyle(style == .solid ? Theme.ink : style == .accent ? Theme.onAccent : style == .dashed ? Theme.muted : Theme.body)
            .background(Capsule().fill(style == .solid ? Theme.subtleOn : style == .accent ? Theme.accent : Color.clear))
            .overlay(Capsule().strokeBorder(style == .dashed ? Theme.subtleOn : Theme.subtleLine,
                                            style: StrokeStyle(lineWidth: 1, dash: style == .dashed ? [3, 2] : []))
                        .opacity(style == .outline || style == .dashed ? 1 : 0))
    }
}

/// The lowercase heavy wordmark with the accent bar, as on Canon and Indy. Canon's CSS
/// (30px type, 36px line, bar `top:28.5px; height:4px; left:1.2px; right:2.6px` with 4px
/// right padding, drawn behind the letters) puts the bar's top edge on the baseline,
/// 0.133em deep, inset 0.04em at the start and running 0.047em past the last letter.
struct Wordmark: View {
    var text = "jotter"
    var size: CGFloat = 22

    var body: some View {
        Text(text)
            .font(Theme.font(size, .black))
            .tracking(-size * 0.05)
            .foregroundStyle(Theme.ink)
            .background(alignment: .topLeading) {
                Rectangle().fill(Theme.accent)
                    .frame(height: size * 0.133)
                    .padding(.leading, size * 0.04)
                    .padding(.trailing, -size * 0.047)
                    // Geist's ascent is 1.005em, so the baseline sits 1.005em below the top of
                    // the text; Canon's bar starts 0.005em above it.
                    .offset(y: size * 1.0)
            }
    }
}

/// Canon's card: white, hairline rule, 16px radius.
struct CardModifier: ViewModifier {
    var padding: CGFloat = 16
    func body(content: Content) -> some View {
        content.padding(padding)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.rule))
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View { modifier(CardModifier(padding: padding)) }
}

/// Canon's 8px notification dot.
struct Dot: View {
    var color = Theme.dot
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

/// A one-line caption reminding people of the key gestures. Plain text with the keys in
/// ink and the words in grey, so it never reads as a button. Follows the key chosen in the panel.
struct KeyHints: View {
    @AppStorage(HoldKey.defaultsKey) private var raw = HoldKey.rightCommand.rawValue
    private var key: HoldKey { HoldKey(rawValue: raw) ?? .rightCommand }

    var body: some View {
        (word("Hold ") + keys(key.symbol) + word(" to dictate, add ") + keys("⇧") + word(" to correct, double-tap to record"))
            .font(Theme.font(12, .light))
            .lineLimit(1)
            .fixedSize()
            .help("Change the key in the Jotter menu-bar panel.")
    }

    private func word(_ s: String) -> Text { Text(s).font(Theme.small).foregroundColor(Theme.muted) }
    private func keys(_ s: String) -> Text { Text(s).font(Theme.font(12, .medium)).foregroundColor(Theme.ink) }
}
