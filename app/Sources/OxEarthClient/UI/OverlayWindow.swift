import AppKit
import Foundation
import OxEarthCore
import SwiftUI

// MARK: - Meridian Instrument Atlas palette

/// "Meridian Instrument Atlas": warm stone paper by day, obsidian dusk by night, with emerald and sapphire inks.
public enum OxAtlas {
    public struct Palette: Sendable {
        public let isDark: Bool
        public let paper: Color
        public let raised: Color
        public let sunken: Color
        public let hairline: Color
        public let strongHairline: Color
        public let ink: Color
        public let inkSecondary: Color
        public let inkTertiary: Color
        public let emerald: Color
        public let sapphire: Color
        public let gold: Color
        public let amber: Color
        public let coral: Color
        /// Text on a filled `buttonEmerald` / `buttonSapphire` (WCAG AA or better).
        public let onAccent: Color
        public let buttonEmerald: Color
        public let buttonSapphire: Color
        public let emeraldWash: Color
        public let sapphireWash: Color
        public let amberWash: Color
        public let coralWash: Color
    }

    public static let stone = Palette(
        isDark: false,
        paper: Color(hex: 0xF5F2EB),
        raised: Color(hex: 0xFFFDF8),
        sunken: Color(hex: 0xECE7DB),
        hairline: Color(hex: 0x1C1B18).opacity(0.12),
        strongHairline: Color(hex: 0x1C1B18).opacity(0.22),
        ink: Color(hex: 0x1C1B18),
        inkSecondary: Color(hex: 0x4F4B44),
        inkTertiary: Color(hex: 0x6A655B),
        emerald: Color(hex: 0x16805B),
        sapphire: Color(hex: 0x2864AA),
        gold: Color(hex: 0x946700),
        amber: Color(hex: 0xA85F00),
        coral: Color(hex: 0xB8323C),
        onAccent: Color(hex: 0xFFFFFF),
        buttonEmerald: Color(hex: 0x16805B),
        buttonSapphire: Color(hex: 0x2864AA),
        emeraldWash: Color(hex: 0x16805B).opacity(0.12),
        sapphireWash: Color(hex: 0x2864AA).opacity(0.11),
        amberWash: Color(hex: 0xA85F00).opacity(0.13),
        coralWash: Color(hex: 0xB8323C).opacity(0.11)
    )

    public static let obsidian = Palette(
        isDark: true,
        paper: Color(hex: 0x121110),
        raised: Color(hex: 0x1D1B19),
        sunken: Color(hex: 0x0B0A09),
        hairline: Color(hex: 0xF2EEE5).opacity(0.12),
        strongHairline: Color(hex: 0xF2EEE5).opacity(0.22),
        ink: Color(hex: 0xF2EEE5),
        inkSecondary: Color(hex: 0xB5AEA1),
        inkTertiary: Color(hex: 0x8E877B),
        emerald: Color(hex: 0x3BC094),
        sapphire: Color(hex: 0x6FA8E8),
        gold: Color(hex: 0xE2B14B),
        amber: Color(hex: 0xE8A33D),
        coral: Color(hex: 0xF0707A),
        onAccent: Color(hex: 0x0B0A09),
        buttonEmerald: Color(hex: 0x3BC094),
        buttonSapphire: Color(hex: 0x6FA8E8),
        emeraldWash: Color(hex: 0x3BC094).opacity(0.15),
        sapphireWash: Color(hex: 0x6FA8E8).opacity(0.15),
        amberWash: Color(hex: 0xE8A33D).opacity(0.16),
        coralWash: Color(hex: 0xF0707A).opacity(0.16)
    )

    public static func palette(for scheme: ColorScheme) -> Palette {
        scheme == .dark ? obsidian : stone
    }

    /// The Atlas colors in the older `OxTheme.Palette` shape, so the popover and Command Pill share the same look.
    public static func legacyPalette(for scheme: ColorScheme) -> OxTheme.Palette {
        let a = palette(for: scheme)
        return OxTheme.Palette(
            isDark: a.isDark,
            surface: a.paper,
            lifted: a.raised,
            sunken: a.sunken,
            hairline: a.hairline,
            strongHairline: a.strongHairline,
            inkPrimary: a.ink,
            inkSecondary: a.inkSecondary,
            inkTertiary: a.inkTertiary,
            meridianEmerald: a.emerald,
            stratosphereSapphire: a.sapphire,
            solarGold: a.gold,
            amberHold: a.amber,
            coralCutaway: a.coral,
            onAccent: a.onAccent,
            buttonEmerald: a.buttonEmerald,
            buttonAmber: a.isDark ? Color(hex: 0xE8A33D) : Color(hex: 0x9A5700),
            buttonGold: a.isDark ? Color(hex: 0xE2B14B) : Color(hex: 0x7F5C00),
            buttonSapphire: a.buttonSapphire,
            emeraldWash: a.emeraldWash,
            sapphireWash: a.sapphireWash,
            goldWash: a.gold.opacity(0.14),
            amberWash: a.amberWash,
            coralWash: a.coralWash,
            horizonStops: a.isDark
                ? [Color(hex: 0x1A1816), Color(hex: 0x142620), Color(hex: 0x121110)]
                : [Color(hex: 0xF5F2EB), Color(hex: 0xE9F0E8), Color(hex: 0xE4ECF3)]
        )
    }

    /// Parses `#RRGGBB` or `RRGGBB`; anything else is `nil`.
    public static func color(hex: String?) -> Color? {
        guard var text = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return Color(hex: value)
    }
}

// MARK: - Overlay preferences

/// How fast the overlay's own motion plays. Faster feels snappier; gentler is easier to follow.
public enum PointerSpeed: String, CaseIterable, Identifiable, Sendable {
    case fast, balanced, gentle

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .gentle: return "Gentle"
        }
    }

    /// Multiplier applied to overlay animation time.
    public var durationScale: Double {
        switch self {
        case .fast: return 0.6
        case .balanced: return 1.0
        case .gentle: return 1.7
        }
    }
}

/// The General-tab choices that shape the overlay, persisted in `UserDefaults`.
public struct OverlayPreferences: Equatable, Sendable {
    public static let showOrbKey = "oxearth.ui.showOrb"
    public static let followCursorKey = "oxearth.ui.followCursor"
    public static let guideDrawingsKey = "oxearth.ui.guideDrawingsVisible"
    public static let pointerSpeedKey = "oxearth.ui.pointerSpeed"

    public var showOrb: Bool
    public var followCursor: Bool
    public var guideDrawingsVisible: Bool
    public var pointerSpeed: PointerSpeed

    public init(
        showOrb: Bool = true,
        followCursor: Bool = false,
        guideDrawingsVisible: Bool = true,
        pointerSpeed: PointerSpeed = .balanced
    ) {
        self.showOrb = showOrb
        self.followCursor = followCursor
        self.guideDrawingsVisible = guideDrawingsVisible
        self.pointerSpeed = pointerSpeed
    }

    public static func load(from defaults: UserDefaults = .standard) -> OverlayPreferences {
        func flag(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        return OverlayPreferences(
            showOrb: flag(showOrbKey, true),
            followCursor: flag(followCursorKey, false),
            guideDrawingsVisible: flag(guideDrawingsKey, true),
            pointerSpeed: defaults.string(forKey: pointerSpeedKey).flatMap(PointerSpeed.init(rawValue:)) ?? .balanced
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(showOrb, forKey: Self.showOrbKey)
        defaults.set(followCursor, forKey: Self.followCursorKey)
        defaults.set(guideDrawingsVisible, forKey: Self.guideDrawingsKey)
        defaults.set(pointerSpeed.rawValue, forKey: Self.pointerSpeedKey)
    }
}

// MARK: - Model

@MainActor
public final class OverlayModel: ObservableObject {
    @Published public var state: CompanionState = .idle
    @Published public var label: String = ""
    @Published public var reticlePoint: CGPoint?
    @Published public var highlightBox: RectBox?
    @Published public var arrowFrom: CGPoint?
    @Published public var annotationShape: String?
    /// Every piece of Guide ink currently on screen, in overlay-local points.
    @Published public var annotations: [DrawAnnotation] = []
    /// `true` while a Guide step is on screen and the Brain waits for Next Step / Done.
    @Published public var guideWaiting: Bool = false
    @Published public var guideStep: Int?
    @Published public var preferences = OverlayPreferences()
    /// Height of the menu bar / notch band that labels must stay out of.
    @Published public var topInset: CGFloat = 0

    public init() {}
}

final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class KeyableConfirmPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Clickable but never steals focus from the app being guided.
final class GuidePillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Ink layout

struct ResolvedInk: Identifiable {
    let annotation: DrawAnnotation
    let frame: CGRect
    let arrow: (from: CGPoint, to: CGPoint)?

    var id: String { annotation.id }
}

enum InkMetrics {
    static let labelFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let badgeFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)

    static func badgeSize(_ text: String) -> CGSize {
        let width = (text as NSString).size(withAttributes: [.font: badgeFont]).width
        return CGSize(width: ceil(width) + 22, height: 24)
    }

    static func labelSize(_ text: String, card: Bool) -> CGSize {
        let maxText: CGFloat = card ? 250 : 320
        let box = (text as NSString).boundingRect(
            with: CGSize(width: maxText, height: 200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: labelFont]
        )
        let lines = min(3, max(1, Int((box.height / labelFont.boundingRectForFont.height).rounded())))
        let height = ceil(labelFont.boundingRectForFont.height) * CGFloat(card ? lines : 1)
        return CGSize(width: min(maxText, ceil(box.width) + 4) + 28, height: height + 18)
    }
}

enum InkLayout {
    /// Turns annotations into screen frames: rings stay where they are, the Step pill sits on the target's corner,
    /// and each label card avoids the controls, the pills and the screen edges.
    static func resolve(_ list: [DrawAnnotation], in bounds: CGRect) -> [ResolvedInk] {
        var occupied = list.filter { [.box, .highlight, .circle, .arrow].contains($0.kind) }.map(\.rect)
        var out: [ResolvedInk] = []
        for item in list {
            switch item.kind {
            case .erase:
                continue
            case .box, .highlight, .circle:
                out.append(ResolvedInk(annotation: item, frame: item.rect, arrow: nil))
            case .arrow:
                let start = item.arrowFrom ?? DrawGeometry.defaultArrowOrigin(for: item.rect, in: bounds)
                let end = DrawGeometry.arrowEndpoint(from: start, to: item.rect)
                out.append(ResolvedInk(annotation: item, frame: item.rect, arrow: (start, end)))
            case .step:
                let frame = DrawGeometry.placeStepBadge(for: item.rect, badgeSize: InkMetrics.badgeSize(item.label), in: bounds)
                occupied.append(frame)
                out.append(ResolvedInk(annotation: item, frame: frame, arrow: nil))
            case .label, .card:
                let size = InkMetrics.labelSize(item.label, card: item.kind == .card)
                let frame = DrawGeometry.placeLabel(for: item.rect, labelSize: size, in: bounds, avoiding: occupied)
                occupied.append(frame)
                out.append(ResolvedInk(annotation: item, frame: frame, arrow: nil))
            }
        }
        return out
    }
}

// MARK: - Views

/// Full-screen click-through Living Cartography overlay hosting the 60 Hz Meridian Orb,
/// 12-dot silk flight trail, and the full Guide ink list (rings, arrows, Step pills and label cards).
struct OverlayCanvasView: View {
    @ObservedObject var model: OverlayModel
    @ObservedObject var orb: OrbModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func accent(_ p: OxAtlas.Palette) -> Color {
        switch orb.state {
        case .idle, .working, .done: return p.emerald
        case .listening: return p.sapphire
        case .thinking: return p.gold
        case .confirm, .paused: return p.amber
        case .error: return p.coral
        }
    }

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        let color = accent(p)
        let speed = model.preferences.pointerSpeed.durationScale

        GeometryReader { geo in
            let bounds = CGRect(
                x: 0, y: model.topInset,
                width: geo.size.width, height: max(0, geo.size.height - model.topInset)
            )
            let ink = model.preferences.guideDrawingsVisible ? InkLayout.resolve(model.annotations, in: bounds) : []

            ZStack(alignment: .topLeading) {
                Color.clear

                ForEach(ink) { item in
                    InkView(item: item, palette: p, accent: color)
                        .transition(.opacity)
                }

                if let pt = model.reticlePoint, model.preferences.guideDrawingsVisible {
                    ZStack {
                        Circle()
                            .stroke(color, lineWidth: 2.2)
                            .frame(width: 26, height: 26)
                        Circle()
                            .fill(p.gold)
                            .frame(width: 6, height: 6)
                    }
                    .position(pt)
                    .shadow(color: color.opacity(0.55), radius: 8)
                }

                if orb.isVisible && model.preferences.showOrb {
                    FlightTrailView(dots: orb.trail)

                    LiveMeridianOrbView(model: orb, size: 38)
                        .position(orb.position)
                }

                if !model.label.isEmpty && orb.state != .idle {
                    HStack(spacing: 10) {
                        MeridianOrbView(state: orb.state, size: 18, micLevel: orb.micLevel, phase: orb.phase)
                            .frame(width: 24, height: 22)
                        Text(model.label)
                            .font(OxTheme.Typography.subhead)
                            .foregroundColor(p.ink)
                            .lineLimit(1)
                        Text("Esc×2 stops")
                            .font(OxTheme.Typography.monoSmall)
                            .foregroundColor(p.inkTertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(p.paper.opacity(0.95))
                            .overlay(Capsule().stroke(color.opacity(0.45), lineWidth: 1.2))
                    )
                    .shadow(color: Color.black.opacity(p.isDark ? 0.42 : 0.14), radius: 14, y: 6)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .padding(.top, 44 + model.topInset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18 * speed), value: model.annotations)
        }
        .allowsHitTesting(false)
    }
}

/// One resolved piece of ink.
private struct InkView: View {
    let item: ResolvedInk
    let palette: OxAtlas.Palette
    let accent: Color

    var body: some View {
        let a = item.annotation
        let frame = item.frame
        let custom = OxAtlas.color(hex: a.colorHex)

        switch a.kind {
        case .box:
            let color = custom ?? palette.sapphire
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .stroke(color, lineWidth: 2.4)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .shadow(color: color.opacity(0.35), radius: 8)
        case .highlight:
            let color = custom ?? accent
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .stroke(color, lineWidth: 2.6)
                .background(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).fill(color.opacity(0.11)))
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .shadow(color: color.opacity(0.42), radius: 10)
        case .circle:
            let color = custom ?? accent
            Ellipse()
                .stroke(color, lineWidth: 2.6)
                .background(Ellipse().fill(color.opacity(0.11)))
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .shadow(color: color.opacity(0.42), radius: 10)
        case .arrow:
            if let arrow = item.arrow {
                GuideArrowInk(from: arrow.from, to: arrow.to, color: custom ?? accent)
            }
        case .step:
            Text(a.label)
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundColor(palette.onAccent)
                .frame(width: frame.width, height: frame.height)
                .background(Capsule().fill(custom ?? palette.buttonEmerald))
                .overlay(Capsule().stroke(palette.paper.opacity(0.85), lineWidth: 1))
                .shadow(color: Color.black.opacity(palette.isDark ? 0.5 : 0.22), radius: 5, y: 2)
                .position(x: frame.midX, y: frame.midY)
        case .label, .card:
            let isCard = a.kind == .card
            let color = custom ?? accent
            Text(a.label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(palette.ink)
                .lineLimit(isCard ? 3 : 1)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 14)
                .frame(width: frame.width, height: frame.height, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: isCard ? OxTheme.Radius.sm : frame.height / 2, style: .continuous)
                        .fill(palette.paper.opacity(0.97))
                        .overlay(
                            RoundedRectangle(cornerRadius: isCard ? OxTheme.Radius.sm : frame.height / 2, style: .continuous)
                                .stroke(color.opacity(0.6), lineWidth: 1.2)
                        )
                )
                .shadow(color: Color.black.opacity(palette.isDark ? 0.45 : 0.16), radius: 10, y: 4)
                .position(x: frame.midX, y: frame.midY)
        case .erase:
            EmptyView()
        }
    }
}

struct GuideArrowInk: View {
    let from: CGPoint
    let to: CGPoint
    let color: Color

    var body: some View {
        Canvas { ctx, _ in
            let control = CGPoint(x: (from.x + to.x) * 0.5, y: min(from.y, to.y) - 24)
            // The head follows the curve's tangent at the tip, so it points the way the shaft arrives.
            let angle = atan2(to.y - control.y, to.x - control.x)
            let headLen: CGFloat = 13
            let spread: CGFloat = 0.48

            var shaft = Path()
            shaft.move(to: from)
            shaft.addQuadCurve(to: to, control: control)
            ctx.stroke(shaft, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))

            var head = Path()
            head.move(to: to)
            head.addLine(to: CGPoint(x: to.x - headLen * cos(angle - spread), y: to.y - headLen * sin(angle - spread)))
            head.move(to: to)
            head.addLine(to: CGPoint(x: to.x - headLen * cos(angle + spread), y: to.y - headLen * sin(angle + spread)))
            ctx.stroke(head, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
        .allowsHitTesting(false)
    }
}

/// The subtle floating bottom pill that lets the user move a Guide forward.
struct GuideActionPillView: View {
    @ObservedObject var model: OverlayModel
    let onNext: () -> Void
    let onDone: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        HStack(spacing: 10) {
            Circle()
                .fill(p.emerald)
                .frame(width: 7, height: 7)
            Text(model.guideStep.map { "Step \($0)" } ?? "Your turn")
                .font(OxTheme.Typography.subhead)
                .foregroundColor(p.ink)
            Text("Do it, then continue")
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkSecondary)
                .lineLimit(1)

            Button(action: onNext) {
                Text("Next Step")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.onAccent)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(p.buttonEmerald))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next Step")

            Button(action: onDone) {
                Text("Done")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.ink)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(p.sunken).overlay(Capsule().stroke(p.strongHairline, lineWidth: 1)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(p.paper.opacity(0.96))
                .overlay(Capsule().stroke(p.hairline, lineWidth: 1))
        )
        .shadow(color: Color.black.opacity(p.isDark ? 0.4 : 0.12), radius: 12, y: 5)
        .padding(14)
    }
}

// MARK: - Controller

@MainActor
public final class OverlayController {
    public let model = OverlayModel()
    public let orb = OrbModel()
    public let confirmModel = ConfirmPillModel()

    private var panel: NSPanel?
    private var confirmPanel: KeyableConfirmPanel?
    private var guidePanel: GuidePillPanel?
    private var hideWorkItem: DispatchWorkItem?
    private var followTimer: Timer?
    private var lastReportedWindowIDs: Set<CGWindowID> = []

    public var onConfirmDecision: ((String, String, Bool) -> Void)?
    /// Fired when the user taps "Next Step" / "Done" on the Guide pill.
    public var onGuideNext: (() -> Void)?
    public var onGuideDone: (() -> Void)?
    /// Fired whenever the set of overlay window IDs changes, so screen capture can leave them out of screenshots.
    public var onWindowIDsChanged: ((Set<CGWindowID>) -> Void)?

    /// Preferences load later (`applyPreferences`), so a headless sample render never reads `UserDefaults`.
    public init() {}

    // MARK: Window IDs

    /// Every overlay window (ink, Confirm Pill, Guide pill) so none of it can bleed into a screenshot.
    public func overlayWindowIDs() -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for window in [panel, confirmPanel, guidePanel] as [NSWindow?] {
            if let number = window?.windowNumber, number > 0 {
                ids.insert(CGWindowID(number))
            }
        }
        return ids
    }

    private func reportWindowIDs() {
        let ids = overlayWindowIDs()
        guard ids != lastReportedWindowIDs else { return }
        lastReportedWindowIDs = ids
        onWindowIDsChanged?(ids)
    }

    /// Creates the overlay windows up front (hidden), so their IDs are known before the first frame is captured.
    public func prepareWindows() {
        _ = makeOverlayPanel(for: NSScreen.main ?? NSScreen.screens.first)
        _ = makeConfirmPanel()
        _ = makeGuidePanel()
        reportWindowIDs()
    }

    public func applyPreferences(_ preferences: OverlayPreferences) {
        model.preferences = preferences
        updateFollowTimer()
    }

    // MARK: Coordinates

    private func primaryScreenHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? 900
    }

    private func screenContaining(cgPoint: CGPoint?) -> NSScreen? {
        guard let pt = cgPoint else { return NSScreen.main ?? NSScreen.screens.first }
        let pH = primaryScreenHeight()
        let cocoaPt = NSPoint(x: pt.x, y: pH - pt.y)
        return NSScreen.screens.first(where: { $0.frame.contains(cocoaPt) }) ?? (NSScreen.main ?? NSScreen.screens.first)
    }

    private func cgToLocal(_ pt: CGPoint, in screenFrame: NSRect) -> CGPoint {
        let pH = primaryScreenHeight()
        let localX = pt.x - screenFrame.minX
        let localY = pt.y - (pH - screenFrame.maxY)
        return CGPoint(x: localX, y: localY)
    }

    private func cgBoxToLocal(_ box: RectBox, in screenFrame: NSRect) -> RectBox {
        let tl = cgToLocal(CGPoint(x: box.x, y: box.y), in: screenFrame)
        return RectBox(x: Double(tl.x), y: Double(tl.y), w: box.w, h: box.h)
    }

    // MARK: Windows

    private func makeOverlayPanel(for screen: NSScreen?) -> NSPanel? {
        if let panel { return panel }
        guard let screen else { return nil }
        let frame = screen.frame
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.isReleasedWhenClosed = false

        let host = NSHostingView(rootView: OverlayCanvasView(model: model, orb: orb))
        host.frame = NSRect(origin: .zero, size: frame.size)
        p.contentView = host
        model.topInset = max(0, frame.maxY - screen.visibleFrame.maxY)
        self.panel = p
        return p
    }

    private func makeConfirmPanel() -> KeyableConfirmPanel {
        if let confirmPanel { return confirmPanel }
        let cp = KeyableConfirmPanel(
            contentRect: NSRect(x: 0, y: 0, width: 410, height: 185),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cp.isOpaque = false
        cp.backgroundColor = .clear
        cp.level = .screenSaver
        cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        cp.hasShadow = false
        cp.isReleasedWhenClosed = false
        cp.contentView = FirstClickHostingView(
            rootView: ConfirmPillView(model: confirmModel) { [weak self] cid, nonce, allow in
                self?.clearConfirm()
                self?.onConfirmDecision?(cid, nonce, allow)
            }
        )
        self.confirmPanel = cp
        return cp
    }

    private func makeGuidePanel() -> GuidePillPanel {
        if let guidePanel { return guidePanel }
        let gp = GuidePillPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        gp.isOpaque = false
        gp.backgroundColor = .clear
        gp.level = .screenSaver
        gp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        gp.hasShadow = false
        gp.isReleasedWhenClosed = false
        let host = FirstClickHostingView(
            rootView: GuideActionPillView(
                model: model,
                onNext: { [weak self] in self?.onGuideNext?() },
                onDone: { [weak self] in self?.onGuideDone?() }
            )
        )
        host.sizingOptions = [.intrinsicContentSize]
        gp.contentView = host
        self.guidePanel = gp
        return gp
    }

    public func ensureWindow(for cgPoint: CGPoint? = nil) {
        guard let targetScreen = screenContaining(cgPoint: cgPoint) else { return }
        let frame = targetScreen.frame
        guard let existing = makeOverlayPanel(for: targetScreen) else { return }
        if existing.frame != frame {
            existing.setFrame(frame, display: true)
            existing.contentView?.frame = NSRect(origin: .zero, size: frame.size)
        }
        model.topInset = max(0, frame.maxY - targetScreen.visibleFrame.maxY)
        existing.orderFrontRegardless()
        reportWindowIDs()
    }

    // MARK: Status

    public func updateMicLevel(_ level: Double) {
        orb.setMicLevel(level)
    }

    private func clearInk() {
        model.reticlePoint = nil
        model.highlightBox = nil
        model.arrowFrom = nil
        model.annotationShape = nil
        model.annotations = []
    }

    public func updateStatus(state: CompanionState, label: String) {
        if state == .idle {
            // Idle means nothing is running: drop any lingering orb, ribbon, and ink immediately.
            hideWorkItem?.cancel()
            hideWorkItem = nil
            guard panel != nil, confirmModel.confirmation == nil, !model.guideWaiting else { return }
            model.state = .idle
            model.label = ""
            clearInk()
            orb.dismiss()
            return
        }
        ensureWindow()
        model.state = state
        model.label = label
        let orbState = OrbState.from(state)
        orb.setState(orbState, label: label)

        if !orb.isVisible, let f = panel?.frame {
            orb.position = CGPoint(x: f.width - 76, y: 84)
        }

        hideWorkItem?.cancel()
        // A Guide step stays on screen until the user taps Next Step / Done, even while the Brain reports "paused".
        if (state == .done || state == .error || state == .paused) && !model.guideWaiting {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.confirmModel.confirmation == nil && !self.model.guideWaiting {
                    self.model.state = .idle
                    self.model.label = ""
                    self.clearInk()
                    self.orb.dismiss()
                }
            }
            hideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: item)
        }
    }

    // MARK: Guide ink

    /// Shows target ink (ring, arrow, Step pill, label card) and launches a non-blocking Bézier Meridian Orb flight toward it.
    public func showTarget(
        point: CGPoint?,
        box: RectBox?,
        label: String,
        shape: String?,
        fromPoint: CGPoint? = nil,
        stepNumber: Int? = nil,
        showLabelCard: Bool = false,
        eraseTargetId: String? = nil,
        append: Bool = false
    ) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        let anchor = point ?? box.map { CGPoint(x: $0.centerX, y: $0.centerY) } ?? fromPoint
        ensureWindow(for: anchor)
        let frame = panel?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let localPt = point.map { cgToLocal($0, in: frame) }
        let localBox = box.map { cgBoxToLocal($0, in: frame) }
        let localFrom = fromPoint.map { cgToLocal($0, in: frame) }

        model.arrowFrom = localFrom ?? (shape == "arrow" ? model.reticlePoint : nil)
        model.reticlePoint = localPt
        model.highlightBox = localBox
        model.annotationShape = shape
        if !label.isEmpty { model.label = label }

        let targetRect = localBox.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        let kind = DrawGeometry.shapeKind(for: shape)
        let isErase = kind == .erase
        if isErase {
            if let tid = eraseTargetId?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                model.annotations.removeAll { $0.id == tid || $0.id.hasPrefix("\(tid)-") }
            } else {
                model.annotations = []
            }
        } else {
            let ink = DrawGeometry.makeAnnotations(
                shape: shape,
                target: targetRect,
                point: localPt,
                arrowFrom: model.arrowFrom,
                label: (showLabelCard || stepNumber != nil || kind == .label || kind == .card) ? label : "",
                stepNumber: stepNumber,
                idPrefix: stepNumber.map { "guide-\($0)" } ?? "ink-\(UUID().uuidString.prefix(8))"
            )
            model.annotations = DrawGeometry.apply(ink, to: append ? model.annotations : [])
        }
        if isErase && model.annotations.isEmpty {
            model.reticlePoint = nil
            model.highlightBox = nil
        }
        if let stepNumber { model.guideStep = stepNumber }

        if !isErase, let dest = localPt ?? localBox.map({ CGPoint(x: $0.centerX, y: $0.centerY) }) {
            // Offset orb gracefully slightly above-right of the target so it never obscures the button text
            let hoverDest = CGPoint(x: min(frame.width - 42, dest.x + 28), y: max(48, dest.y - 26))
            orb.fly(to: hoverDest, label: label)
        }
    }

    /// Adds ink to what is already on screen (instead of replacing it). An `.erase` annotation wipes what it touches.
    public func addAnnotations(_ items: [DrawAnnotation]) {
        ensureWindow()
        model.annotations = DrawGeometry.apply(items, to: model.annotations)
    }

    public func clearAnnotations() {
        model.annotations = []
    }

    /// Shows or hides the Guide Action Pill and keeps the current step's ink on screen while the Brain waits.
    public func setGuideWaiting(_ waiting: Bool, stepNumber: Int? = nil) {
        model.guideWaiting = waiting
        if let stepNumber { model.guideStep = stepNumber }
        if waiting {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            let pill = makeGuidePanel()
            positionGuidePill(pill)
            pill.orderFrontRegardless()
            reportWindowIDs()
        } else {
            model.guideStep = nil
            guidePanel?.orderOut(nil)
        }
    }

    /// Clears a finished Guide step: its ink, the pill, and the target reticle.
    public func endGuideStep() {
        setGuideWaiting(false)
        clearInk()
    }

    private func positionGuidePill(_ pill: GuidePillPanel) {
        let screen = panel?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        pill.contentView?.layoutSubtreeIfNeeded()
        let size = pill.contentView?.fittingSize ?? pill.frame.size
        let width = max(300, size.width)
        let height = max(52, size.height)
        pill.setContentSize(NSSize(width: width, height: height))
        pill.setFrameOrigin(NSPoint(x: screen.frame.midX - width / 2, y: screen.visibleFrame.minY + 22))
    }

    // MARK: Follow cursor

    private func updateFollowTimer() {
        followTimer?.invalidate()
        followTimer = nil
        guard model.preferences.followCursor else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followCursorTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        followTimer = timer
    }

    /// While the orb is idle-visible (listening, thinking) it stays beside the pointer. It never fights a flight or ink.
    private func followCursorTick() {
        guard orb.isVisible, orb.trail.isEmpty, model.annotations.isEmpty, model.reticlePoint == nil,
              orb.state == .listening || orb.state == .thinking,
              let frame = panel?.frame else { return }
        let mouse = NSEvent.mouseLocation
        guard frame.contains(mouse) else { return }
        let target = CGPoint(
            x: min(frame.width - 40, max(40, mouse.x - frame.minX + 30)),
            y: min(frame.height - 40, max(40, frame.maxY - mouse.y + 30))
        )
        let ease = 0.22
        orb.position = CGPoint(
            x: orb.position.x + (target.x - orb.position.x) * ease,
            y: orb.position.y + (target.y - orb.position.y) * ease
        )
    }

    // MARK: Confirm Pill

    public func showConfirm(_ confirm: PendingConfirmation) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        let anchor = confirm.targetFrame.map { CGPoint(x: $0.centerX, y: $0.centerY) }
        ensureWindow(for: anchor)
        let screenFrame = panel?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        model.state = .confirm
        model.label = "Confirm: \(confirm.actionSummary)"
        let localBox = confirm.targetFrame.map { cgBoxToLocal($0, in: screenFrame) }
        model.highlightBox = localBox
        model.annotations = localBox.map {
            DrawGeometry.makeAnnotations(
                shape: "highlight",
                target: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h),
                point: nil, arrowFrom: nil, label: "", stepNumber: nil, idPrefix: "confirm-target"
            )
        } ?? []
        orb.setState(.confirm, label: model.label)

        confirmModel.present(confirm) { [weak self] cid, nonce in
            self?.clearConfirm()
            self?.onConfirmDecision?(cid, nonce, false)
        }

        let cp = makeConfirmPanel()
        reportWindowIDs()
        let origin = NSPoint(x: screenFrame.midX - 205, y: screenFrame.maxY - 270)
        cp.setFrameOrigin(origin)
        cp.makeKeyAndOrderFront(nil)
    }

    public func clearConfirm() {
        confirmModel.clear()
        confirmPanel?.orderOut(nil)
        if model.annotations.contains(where: { $0.id.hasPrefix("confirm-target") }) {
            model.annotations.removeAll { $0.id.hasPrefix("confirm-target") }
            model.highlightBox = nil
        }
        if orb.state == .confirm {
            orb.setState(.working)
        }
    }
}
