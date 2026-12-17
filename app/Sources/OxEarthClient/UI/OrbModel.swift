import CoreGraphics
import Foundation
import OxEarthCore

/// The iconic 7-state (+confirm) Meridian Orb companion state machine.
public enum OrbState: String, Codable, CaseIterable, Identifiable, Sendable {
    case idle
    case listening
    case thinking
    case working
    case confirm
    case paused
    case error
    case done

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .confirm: return "Confirm"
        case .paused: return "Paused"
        case .error: return "Error"
        case .done: return "Done"
        }
    }

    public var cueSummary: String {
        switch self {
        case .idle: return "Gentle float"
        case .listening: return "Voice ripples"
        case .thinking: return "Golden sweep"
        case .working: return "Glides to its target"
        case .confirm: return "Amber hold & countdown"
        case .paused: return "Amber pause bars"
        case .error: return "Coral shake"
        case .done: return "Green ring & check"
        }
    }

    public static func from(_ companion: CompanionState) -> OrbState {
        switch companion {
        case .idle: return .idle
        case .listening: return .listening
        case .thinking: return .thinking
        case .working: return .working
        case .confirm: return .confirm
        case .paused: return .paused
        case .error: return .error
        case .done: return .done
        }
    }
}

/// View model driving the 60 Hz Meridian Orb companion with strictly non-blocking flight.
@MainActor
public final class OrbModel: ObservableObject {
    @Published public var state: OrbState = .idle
    @Published public var label: String = ""
    @Published public var position: CGPoint = CGPoint(x: 96, y: 96)
    @Published public var tiltDegrees: Double = 0
    @Published public var micLevel: Double = 0
    @Published public var trail: [FlightTrailDot] = []
    @Published public var phase: Double = 0
    @Published public var shakeOffset: CGFloat = 0
    @Published public var doneBurst: Double = 0
    @Published public var isVisible: Bool = false

    private var flight: FlightArc?
    private var tickTimer: Timer?
    private var stateEnteredAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var lastTickAt: TimeInterval = ProcessInfo.processInfo.systemUptime

    public init() {}

    public func startClockIfNeeded() {
        guard tickTimer == nil else { return }
        lastTickAt = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.stepFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    public func stopClock() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    public func setState(_ next: OrbState, label: String? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        if state != next {
            state = next
            stateEnteredAt = now
            if next == .error {
                shakeOffset = 0
            } else {
                shakeOffset = 0
            }
            if next == .done {
                doneBurst = 0.05
            } else {
                doneBurst = 0
            }
        }
        if let lbl = label {
            self.label = lbl
        }
        if next != .idle {
            isVisible = true
            startClockIfNeeded()
        }
    }

    /// Non-blocking flight: starts an upward Bézier flight while OS execution runs immediately in parallel.
    public func fly(to destination: CGPoint, label: String? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let start = isVisible ? position : CGPoint(x: max(80, destination.x - 180), y: max(80, destination.y - 60))
        isVisible = true
        if state == .idle {
            state = .working
            stateEnteredAt = now
        }
        if let lbl = label, !lbl.isEmpty {
            self.label = lbl
        }
        flight = FlightArc(start: start, end: destination, startedAt: now)
        startClockIfNeeded()
    }

    public func setMicLevel(_ level: Double) {
        let clamped = min(1.0, max(0.0, level))
        // Smooth attack / gentle release
        micLevel = micLevel * 0.45 + clamped * 0.55
    }

    public func dismiss() {
        flight = nil
        trail = []
        tiltDegrees = 0
        shakeOffset = 0
        isVisible = false
        state = .idle
        label = ""
        stopClock()
    }

    private func stepFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.05, max(0.001, now - lastTickAt))
        lastTickAt = now
        phase += dt

        // Advance active non-blocking Bézier flight
        if let active = flight {
            let t = active.progress(at: now)
            position = active.point(at: t)
            tiltDegrees = active.tiltDegrees(at: t)
            trail = active.trailDots(at: t, count: 12)
            if t >= 1.0 {
                flight = nil
                tiltDegrees = 0
                trail = []
            }
        } else {
            if abs(tiltDegrees) > 0.1 {
                tiltDegrees *= 0.84
            } else {
                tiltDegrees = 0
            }
            if !trail.isEmpty {
                trail = []
            }
        }

        // Error horizontal cutaway shake (decays smoothly over 0.48s)
        if state == .error {
            let elapsed = now - stateEnteredAt
            if elapsed < 0.48 {
                let decay = max(0.0, 1.0 - elapsed / 0.48)
                shakeOffset = CGFloat(sin(elapsed * 48.0) * 7.5 * decay)
            } else {
                shakeOffset = 0
            }
        } else if shakeOffset != 0 {
            shakeOffset = 0
        }

        // Done emerald ring burst (0 -> 1 over 0.55s)
        if state == .done {
            let elapsed = now - stateEnteredAt
            doneBurst = min(1.0, max(0.0, elapsed / 0.55))
        }
    }
}
