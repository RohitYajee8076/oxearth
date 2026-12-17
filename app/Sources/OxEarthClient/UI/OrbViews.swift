import AppKit
import Foundation
import OxEarthCore
import SwiftUI

/// Custom SwiftUI vector/gradient 7-State Meridian Orb (zero bare `@State`).
public struct MeridianOrbView: View {
    public let state: OrbState
    public let size: CGFloat
    public let micLevel: Double
    public let phase: Double
    public let tiltDegrees: Double
    public let shakeOffset: CGFloat
    public let doneBurst: Double

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        state: OrbState,
        size: CGFloat = 44,
        micLevel: Double = 0.0,
        phase: Double = 0.0,
        tiltDegrees: Double = 0.0,
        shakeOffset: CGFloat = 0.0,
        doneBurst: Double = 1.0
    ) {
        self.state = state
        self.size = size
        self.micLevel = micLevel
        self.phase = phase
        self.tiltDegrees = tiltDegrees
        self.shakeOffset = shakeOffset
        self.doneBurst = doneBurst
    }

    private func haloColor(_ p: OxTheme.Palette) -> Color {
        switch state {
        case .idle: return p.meridianEmerald
        case .listening: return p.stratosphereSapphire
        case .thinking: return p.solarGold
        case .working: return p.meridianEmerald
        case .confirm, .paused: return p.amberHold
        case .error: return p.coralCutaway
        case .done: return p.meridianEmerald
        }
    }

    private func sphereColors(_ p: OxTheme.Palette) -> [Color] {
        switch state {
        case .confirm, .paused:
            return [
                Color(hex: 0x3BD5A6),
                p.meridianEmerald,
                p.amberHold.opacity(0.88),
                Color(hex: 0x16273B),
            ]
        case .error:
            return [
                p.coralCutaway,
                Color(hex: 0xB9243B),
                Color(hex: 0x301627),
            ]
        case .done:
            return [
                Color(hex: 0x5FF0C4),
                p.meridianEmerald,
                Color(hex: 0x0A5E56),
            ]
        default:
            return [
                Color(hex: 0x45DFB1),
                p.meridianEmerald,
                p.stratosphereSapphire,
                Color(hex: 0x0B2440),
            ]
        }
    }

    private var floatYOffset: CGFloat {
        guard !reduceMotion else { return 0 }
        switch state {
        case .idle:
            return CGFloat(sin(phase * (2.0 * .pi / OxTheme.Motion.floatPeriod)) * (size * 0.065))
        case .thinking:
            return CGFloat(sin(phase * 3.0) * (size * 0.035))
        default:
            return 0
        }
    }

    private var ringRotationDegrees: Double {
        switch state {
        case .thinking:
            return -22.0 + (reduceMotion ? 0 : (phase * 72.0).truncatingRemainder(dividingBy: 360.0))
        case .working:
            return -14.0 + tiltDegrees * 0.45
        case .error:
            return 18.0
        default:
            return -22.0
        }
    }

    private var satelliteAngle: Double {
        switch state {
        case .thinking: return phase * 3.4
        case .working: return phase * 4.2
        case .listening: return phase * 2.0
        default: return phase * 0.9 + 0.65
        }
    }

    public var body: some View {
        let p = OxTheme.palette(for: colorScheme)
        let halo = haloColor(p)
        let burst = min(1.0, max(0.0, doneBurst))
        let breath = reduceMotion ? 0.5 : (0.5 + 0.5 * sin(phase * (2.0 * .pi / OxTheme.Motion.floatPeriod)))
        let effectiveTilt = state == .working ? (tiltDegrees == 0 ? 11.0 : tiltDegrees) : tiltDegrees

        ZStack {
            // 1. State-specific outer atmospheric cues
            if state == .listening {
                let amp = max(0.22, min(1.0, micLevel))
                ForEach(0..<3, id: \.self) { idx in
                    let wave = (phase * 0.9 + Double(idx) * 0.33).truncatingRemainder(dividingBy: 1.0)
                    let ringScale = 1.0 + CGFloat(wave) * (0.42 + CGFloat(amp) * 0.48)
                    let ringAlpha = max(0.0, (1.0 - wave) * (0.34 + amp * 0.46))
                    Circle()
                        .stroke(
                            idx % 2 == 0 ? p.meridianEmerald.opacity(ringAlpha) : p.stratosphereSapphire.opacity(ringAlpha),
                            lineWidth: max(1.2, size * 0.036)
                        )
                        .frame(width: size, height: size)
                        .scaleEffect(ringScale)
                }
            }

            if state == .confirm || state == .paused {
                Circle()
                    .stroke(p.amberHold.opacity(0.68), lineWidth: max(2.0, size * 0.06))
                    .frame(width: size * 1.24, height: size * 1.24)
                    .shadow(color: p.amberHold.opacity(0.45), radius: size * 0.16)
            }

            if state == .error {
                Circle()
                    .stroke(p.coralCutaway.opacity(0.75), lineWidth: max(2.0, size * 0.065))
                    .frame(width: size * 1.24, height: size * 1.24)
                    .shadow(color: p.coralCutaway.opacity(0.5), radius: size * 0.18)
            }

            if state == .done {
                Circle()
                    .stroke(p.meridianEmerald.opacity(max(0.18, 1.0 - burst * 0.65)), lineWidth: max(1.8, size * 0.055))
                    .frame(width: size * (1.08 + CGFloat(burst) * 0.34), height: size * (1.08 + CGFloat(burst) * 0.34))
            }

            // Soft atmospheric glow behind sphere
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            halo.opacity(state == .idle ? (0.20 + breath * 0.14) : 0.34),
                            halo.opacity(0.0),
                        ],
                        center: .center,
                        startRadius: size * 0.2,
                        endRadius: size * 0.85
                    )
                )
                .frame(width: size * 1.65, height: size * 1.65)

            // 2. Back half of the tilted Solar Gold orbital meridian ring
            Ellipse()
                .trim(from: 0.50, to: 1.0)
                .stroke(
                    LinearGradient(
                        colors: [p.solarGold.opacity(0.35), p.solarGold.opacity(0.70)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    style: StrokeStyle(lineWidth: max(1.4, size * 0.052), lineCap: .round)
                )
                .frame(width: size * 1.42, height: size * 0.50)
                .rotationEffect(.degrees(ringRotationDegrees))

            // 3. Main Atmospheric Glass Sphere
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: sphereColors(p),
                            center: UnitPoint(x: 0.32, y: 0.28),
                            startRadius: size * 0.04,
                            endRadius: size * 0.62
                        )
                    )

                // Etched cartographic meridian & parallel curves inside the orb
                ZStack {
                    Ellipse()
                        .stroke(Color.white.opacity(0.18), lineWidth: max(0.7, size * 0.018))
                        .frame(width: size * 0.44, height: size * 0.94)
                    Ellipse()
                        .stroke(Color.white.opacity(0.14), lineWidth: max(0.7, size * 0.016))
                        .frame(width: size * 0.94, height: size * 0.36)
                }
                .clipShape(Circle())

                // Thinking prism sweep across the porcelain-glass surface
                if state == .thinking {
                    AngularGradient(
                        colors: [
                            Color.clear,
                            p.solarGold.opacity(0.58),
                            Color.white.opacity(0.65),
                            p.stratosphereSapphire.opacity(0.42),
                            Color.clear,
                        ],
                        center: .center,
                        angle: .degrees((phase * 140.0).truncatingRemainder(dividingBy: 360.0))
                    )
                    .blendMode(.screen)
                    .clipShape(Circle())
                }

                // Crisp upper-left porcelain-glass specular highlight
                Ellipse()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.78), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: size * 0.48, height: size * 0.26)
                    .rotationEffect(.degrees(-28))
                    .offset(x: -size * 0.14, y: -size * 0.21)

                // Subtle bottom bounce rim light
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.42), Color.clear, p.solarGold.opacity(0.32)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: max(1.0, size * 0.03)
                    )

                // Center state glyph for unmistakable clarity
                stateCenterGlyph(p)
            }
            .frame(width: size, height: size)
            .shadow(color: halo.opacity(0.36), radius: size * 0.20, y: size * 0.08)

            // 4. Front half of the tilted Solar Gold orbital meridian ring + satellite bead
            ZStack {
                Ellipse()
                    .trim(from: 0.0, to: 0.50)
                    .stroke(
                        LinearGradient(
                            colors: [p.solarGold.opacity(0.88), Color(hex: 0xFFE39E), p.solarGold],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: max(1.6, size * 0.058), lineCap: .round)
                    )
                    .frame(width: size * 1.42, height: size * 0.50)
                    .shadow(color: p.solarGold.opacity(0.55), radius: size * 0.08)

                // Orbiting Solar Gold meridian bead
                let bx = cos(satelliteAngle) * Double(size * 0.71)
                let by = sin(satelliteAngle) * Double(size * 0.25)
                if by >= -Double(size * 0.04) {
                    Circle()
                        .fill(Color(hex: 0xFFF3C7))
                        .overlay(Circle().stroke(p.solarGold, lineWidth: max(0.8, size * 0.022)))
                        .frame(width: max(3.6, size * 0.12), height: max(3.6, size * 0.12))
                        .shadow(color: p.solarGold.opacity(0.8), radius: 3)
                        .offset(x: CGFloat(bx), y: CGFloat(by))
                }
            }
            .rotationEffect(.degrees(ringRotationDegrees))
        }
        .frame(width: size * 1.55, height: size * 1.45)
        .rotationEffect(.degrees(effectiveTilt))
        .offset(x: shakeOffset, y: floatYOffset)
        .accessibilityLabel("OxEarth Meridian Orb, \(state.title)")
    }

    @ViewBuilder
    private func stateCenterGlyph(_ p: OxTheme.Palette) -> some View {
        switch state {
        case .paused:
            HStack(spacing: max(2.2, size * 0.08)) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white)
                    .frame(width: max(2.6, size * 0.11), height: size * 0.34)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white)
                    .frame(width: max(2.6, size * 0.11), height: size * 0.34)
            }
            .shadow(color: .black.opacity(0.35), radius: 2)
        case .confirm:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.32), radius: 2)
        case .error:
            Image(systemName: "xmark")
                .font(.system(size: size * 0.36, weight: .heavy))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.35), radius: 2)
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.40, weight: .heavy))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.28), radius: 2)
        case .listening:
            Image(systemName: "waveform")
                .font(.system(size: size * 0.34, weight: .bold))
                .foregroundColor(.white.opacity(0.95))
        case .working:
            Image(systemName: "location.north.fill")
                .font(.system(size: size * 0.30, weight: .bold))
                .foregroundColor(.white.opacity(0.92))
                .rotationEffect(.degrees(38))
        case .idle, .thinking:
            EmptyView()
        }
    }
}

/// Live `@ObservedObject`-driven wrapper around `MeridianOrbView`.
public struct LiveMeridianOrbView: View {
    @ObservedObject public var model: OrbModel
    public let size: CGFloat

    public init(model: OrbModel, size: CGFloat = 44) {
        self.model = model
        self.size = size
    }

    public var body: some View {
        MeridianOrbView(
            state: model.state,
            size: size,
            micLevel: model.micLevel,
            phase: model.phase,
            tiltDegrees: model.tiltDegrees,
            shakeOffset: model.shakeOffset,
            doneBurst: model.doneBurst
        )
    }
}

// MARK: - Conservative Inline Confirm Pill (0.5s Anti-Misclick Grace + No Return Shortcut)

@MainActor
public final class ConfirmPillModel: ObservableObject {
    @Published public var confirmation: PendingConfirmation?
    @Published public var remainingSeconds: Double = 30
    @Published public var totalSeconds: Double = 30
    @Published public var graceReady: Bool = false
    @Published public var appearedAt: TimeInterval = 0

    private var timer: Timer?
    private var onTimeout: ((String, String) -> Void)?

    public init(sample: PendingConfirmation? = nil, remaining: Double = 24, graceReady: Bool = true) {
        self.confirmation = sample
        if let s = sample {
            self.totalSeconds = Double(max(1, s.ttlSeconds))
            self.remainingSeconds = remaining
            self.graceReady = graceReady
            self.appearedAt = ProcessInfo.processInfo.systemUptime - (graceReady ? 1.0 : 0.0)
        }
    }

    public func present(_ confirm: PendingConfirmation, onTimeout: @escaping (String, String) -> Void) {
        stopTimer()
        let now = ProcessInfo.processInfo.systemUptime
        self.confirmation = confirm
        self.totalSeconds = Double(max(1, confirm.ttlSeconds))
        self.remainingSeconds = self.totalSeconds
        self.appearedAt = now
        self.graceReady = false
        self.onTimeout = onTimeout

        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        self.timer = t
    }

    public func clear() {
        stopTimer()
        confirmation = nil
        graceReady = false
    }

    public func canAcceptAllowClick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard confirmation != nil else { return false }
        // 0.5-second anti-misclick grace period after appearing
        guard (now - appearedAt) >= OxTheme.Motion.confirmGracePeriod else { return false }
        // Reject self-injected synthetic CGEvents
        if let cgEv = NSApp.currentEvent?.cgEvent {
            if cgEv.getIntegerValueField(.eventSourceUserData) == NativeExecutor.syntheticEventTag {
                return false
            }
        }
        return true
    }

    private func tick() {
        guard let c = confirmation else {
            stopTimer()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - appearedAt
        if !graceReady && elapsed >= OxTheme.Motion.confirmGracePeriod {
            graceReady = true
        }
        let rem = max(0.0, totalSeconds - elapsed)
        remainingSeconds = rem
        if rem <= 0 {
            let cid = c.confirmId
            let nonce = c.ticketNonce
            clear()
            onTimeout?(cid, nonce)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Conservative floating Safety Gate Confirmation Pill in Atmospheric Porcelain / Dusk Oceanic.
/// - Live circular countdown ring
/// - Exact action title & detail
/// - 0.5s anti-misclick grace period on Allow Now
/// - Escape cancels; NO Return shortcut on Allow Now!
public struct ConfirmPillView: View {
    @ObservedObject public var model: ConfirmPillModel
    public let onDecision: (String, String, Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme

    public init(model: ConfirmPillModel, onDecision: @escaping (String, String, Bool) -> Void) {
        self.model = model
        self.onDecision = onDecision
    }

    public var body: some View {
        let p = OxTheme.palette(for: colorScheme)
        if let confirm = model.confirmation {
            let progress = model.totalSeconds > 0 ? min(1.0, max(0.0, model.remainingSeconds / model.totalSeconds)) : 0
            let secs = max(0, Int(ceil(model.remainingSeconds)))

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    MeridianOrbView(state: .confirm, size: 28, phase: 0.4)
                        .frame(width: 38, height: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Approval Pause")
                                .font(OxTheme.Typography.headline)
                                .foregroundColor(p.inkPrimary)
                            Text("CONFIRM")
                                .font(OxTheme.Typography.micro)
                                .foregroundColor(p.amberHold)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(p.amberWash))
                        }
                        Text(confirm.reason)
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.inkSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    // Live circular countdown ring
                    ZStack {
                        Circle()
                            .stroke(p.hairline, lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: CGFloat(progress))
                            .stroke(
                                p.amberHold,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                        Text("\(secs)s")
                            .font(OxTheme.Typography.clock)
                            .foregroundColor(p.inkPrimary)
                    }
                    .frame(width: 38, height: 38)
                }

                // Exact action title & detail box
                VStack(alignment: .leading, spacing: 5) {
                    Text(confirm.actionSummary)
                        .font(OxTheme.Typography.mono)
                        .foregroundColor(p.inkPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !confirm.intent.isEmpty && confirm.intent != confirm.actionSummary {
                        Text(confirm.intent)
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.inkSecondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                        .fill(p.sunken)
                        .overlay(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                .stroke(p.hairline, lineWidth: 1)
                        )
                )

                // Footer action buttons: Escape cancels; NO Return shortcut on Allow Now!
                HStack(spacing: 10) {
                    Text("Esc declines · Return disabled")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.inkTertiary)

                    Spacer()

                    Button(action: {
                        onDecision(confirm.confirmId, confirm.ticketNonce, false)
                    }) {
                        Text("Cancel")
                            .font(OxTheme.Typography.subhead)
                            .foregroundColor(p.inkPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                    .fill(p.lifted)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                            .stroke(p.strongHairline, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])

                    Button(action: {
                        guard model.canAcceptAllowClick() else { return }
                        onDecision(confirm.confirmId, confirm.ticketNonce, true)
                    }) {
                        HStack(spacing: 6) {
                            Image(systemName: model.graceReady ? "checkmark.shield.fill" : "clock")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(model.graceReady ? "Allow Now" : "Hold…")
                                .font(OxTheme.Typography.subhead)
                        }
                        .foregroundColor(p.onAccent)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                                .fill(model.graceReady ? p.buttonEmerald : p.inkTertiary)
                        )
                    }
                    .buttonStyle(.plain)
                    .opacity(model.graceReady ? 1.0 : 0.72)
                }
            }
            .padding(16)
            .frame(width: 404, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.lg, style: .continuous)
                    .fill(p.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: OxTheme.Radius.lg, style: .continuous)
                            .stroke(p.amberHold.opacity(0.65), lineWidth: 1.4)
                    )
            )
            .shadow(color: Color.black.opacity(p.isDark ? 0.45 : 0.16), radius: 22, y: 10)
        }
    }
}
