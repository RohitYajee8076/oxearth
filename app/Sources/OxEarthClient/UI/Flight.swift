import CoreGraphics
import Foundation
import SwiftUI

/// Single trail bead sampled along the Meridian Orb's silk flight arc.
public struct FlightTrailDot: Equatable, Sendable {
    public let point: CGPoint
    public let opacity: Double
    public let scale: Double
    public let index: Int

    public init(point: CGPoint, opacity: Double, scale: Double, index: Int) {
        self.point = point
        self.opacity = opacity
        self.scale = scale
        self.index = index
    }
}

/// Upward quadratic Bézier flight arc for non-blocking Meridian Orb motion.
public struct FlightArc: Equatable, Sendable {
    public let start: CGPoint
    public let end: CGPoint
    public let control: CGPoint
    public let duration: TimeInterval
    public let startedAt: TimeInterval

    public init(start: CGPoint, end: CGPoint, startedAt: TimeInterval, duration: TimeInterval? = nil) {
        self.start = start
        self.end = end
        self.startedAt = startedAt

        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)

        // Upward arc in screen coordinates (negative Y is up on SwiftUI canvas).
        let lift = min(180.0, max(42.0, dist * 0.24))
        self.control = CGPoint(
            x: (start.x + end.x) * 0.5,
            y: min(start.y, end.y) - lift
        )

        if let explicit = duration {
            self.duration = max(0.08, explicit)
        } else {
            self.duration = min(0.58, max(0.24, 0.20 + dist / 2200.0))
        }
    }

    public func progress(at now: TimeInterval) -> Double {
        guard duration > 0 else { return 1.0 }
        return min(1.0, max(0.0, (now - startedAt) / duration))
    }

    /// Cubic ease-in-out curve for crisp takeoff and gentle landing.
    public static func easeInOut(_ t: Double) -> Double {
        let clamped = min(1.0, max(0.0, t))
        if clamped < 0.5 {
            return 4.0 * clamped * clamped * clamped
        }
        let u = -2.0 * clamped + 2.0
        return 1.0 - (u * u * u) / 2.0
    }

    public func point(at rawT: Double) -> CGPoint {
        let t = Self.easeInOut(rawT)
        let omt = 1.0 - t
        let x = omt * omt * start.x + 2.0 * omt * t * control.x + t * t * end.x
        let y = omt * omt * start.y + 2.0 * omt * t * control.y + t * t * end.y
        return CGPoint(x: x, y: y)
    }

    /// Smooth sleek flight tilt angle in degrees derived from the Bézier velocity vector.
    public func tiltDegrees(at rawT: Double) -> Double {
        let t = Self.easeInOut(rawT)
        let omt = 1.0 - t
        let vx = 2.0 * omt * (control.x - start.x) + 2.0 * t * (end.x - control.x)
        let vy = 2.0 * omt * (control.y - start.y) + 2.0 * t * (end.y - control.y)
        let speed = hypot(vx, vy)
        guard speed > 1e-3 else { return 0 }
        // Horizontal velocity drives banking tilt; fades out cleanly near touchdown.
        let fade = sin(min(1.0, max(0.0, rawT)) * .pi)
        let bank = (vx / max(speed, 1.0)) * 22.0 + (vy / max(speed, 1.0)) * 6.0
        return max(-26.0, min(26.0, bank * fade))
    }

    /// Generates the 12-dot glowing silk orbit trail lagging along the Bézier arc.
    public func trailDots(at rawT: Double, count: Int = 12) -> [FlightTrailDot] {
        guard count > 0, rawT > 0.01 else { return [] }
        let span = 0.42
        var dots: [FlightTrailDot] = []
        dots.reserveCapacity(count)
        for i in 1...count {
            let frac = Double(i) / Double(count)
            let sampleT = rawT - frac * span
            if sampleT < 0 { continue }
            let pt = point(at: sampleT)
            let decay = pow(1.0 - frac, 1.45)
            // Taper smoothly at the very end of the flight.
            let landingFade = rawT > 0.86 ? max(0.0, (1.0 - rawT) / 0.14) : 1.0
            let opacity = max(0.0, min(0.90, decay * 0.88 * landingFade))
            let scale = 0.35 + 0.65 * (1.0 - frac)
            dots.append(FlightTrailDot(point: pt, opacity: opacity, scale: scale, index: i - 1))
        }
        return dots
    }
}

/// Renders the 12-dot glowing silk orbit trail on the transparent overlay canvas.
public struct FlightTrailView: View {
    public let dots: [FlightTrailDot]
    @Environment(\.colorScheme) private var colorScheme

    public init(dots: [FlightTrailDot]) {
        self.dots = dots
    }

    public var body: some View {
        let p = OxTheme.palette(for: colorScheme)
        ZStack {
            ForEach(dots, id: \.index) { dot in
                let tint: Color = dot.index % 3 == 0
                    ? p.solarGold
                    : (dot.index % 2 == 0 ? p.meridianEmerald : p.stratosphereSapphire)
                let diameter = CGFloat(3.5 + 6.5 * dot.scale)
                Circle()
                    .fill(tint.opacity(dot.opacity))
                    .frame(width: diameter, height: diameter)
                    .shadow(color: tint.opacity(dot.opacity * 0.7), radius: 5)
                    .position(dot.point)
            }
        }
        .allowsHitTesting(false)
    }
}
