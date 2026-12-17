import CoreGraphics
import Foundation

/// One physical display in the global top-left-origin point space that Accessibility and CGEvent use.
/// A secondary monitor left of the main display has a negative `originX` (for example `-1920`).
public struct DisplayGeometry: Equatable, Hashable, Sendable, Codable {
    public let displayID: UInt32
    public let originX: Double
    public let originY: Double
    public let logicalWidth: Double
    public let logicalHeight: Double
    /// Backing pixels per logical point (2.0 on Retina).
    public let backingScale: Double
    public let isMain: Bool

    public init(
        displayID: UInt32,
        originX: Double,
        originY: Double,
        logicalWidth: Double,
        logicalHeight: Double,
        backingScale: Double,
        isMain: Bool
    ) {
        self.displayID = displayID
        self.originX = originX
        self.originY = originY
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.backingScale = backingScale
        self.isMain = isMain
    }

    public var maxX: Double { originX + logicalWidth }
    public var maxY: Double { originY + logicalHeight }
    public var pixelWidth: Double { logicalWidth * backingScale }
    public var pixelHeight: Double { logicalHeight * backingScale }
    public var bounds: CGRect { CGRect(x: originX, y: originY, width: logicalWidth, height: logicalHeight) }
    public var center: CGPoint { CGPoint(x: originX + logicalWidth / 2.0, y: originY + logicalHeight / 2.0) }

    /// `true` when the global point lies inside this display (right/bottom edges are exclusive).
    public func contains(x: Double, y: Double) -> Bool {
        x >= originX && x < maxX && y >= originY && y < maxY
    }
}

/// Numeric types accepted by `CoordinateMapper`, so callers can pass `Int` pixel sizes or `CGFloat` points directly.
public protocol MappingScalar {
    var mappingValue: Double { get }
}

extension Double: MappingScalar { public var mappingValue: Double { self } }
extension Float: MappingScalar { public var mappingValue: Double { Double(self) } }
extension CGFloat: MappingScalar { public var mappingValue: Double { Double(self) } }
extension Int: MappingScalar { public var mappingValue: Double { Double(self) } }
extension Int32: MappingScalar { public var mappingValue: Double { Double(self) } }
extension Int64: MappingScalar { public var mappingValue: Double { Double(self) } }
extension UInt32: MappingScalar { public var mappingValue: Double { Double(self) } }

/// Pure screenshot-pixel <-> global-point conversion for one display. A screenshot may be native Retina pixels,
/// logical points or any downscaled size; only the ratio to the display's logical size matters.
///
/// Results are always clamped to the last addressable point/pixel, so a click can never land on a neighbouring
/// display or outside the screenshot.
public enum CoordinateMapper {
    private static func finite(_ v: Double) -> Double { v.isFinite ? v : 0 }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), max(lo, hi))
    }

    /// A screenshot dimension; falls back to the display's native pixel size when the caller passes zero or garbage.
    private static func axisSize(_ shot: Double, native: Double) -> Double {
        shot.isFinite && shot > 0 ? shot : max(1.0, native)
    }

    /// Screenshot pixel -> global point (negative multi-monitor origins and Retina scale handled).
    public static func toGlobal<X: MappingScalar, Y: MappingScalar, W: MappingScalar, H: MappingScalar>(
        shotX: X,
        shotY: Y,
        shotWidth: W,
        shotHeight: H,
        display: DisplayGeometry
    ) -> (x: Double, y: Double) {
        let sw = axisSize(shotWidth.mappingValue, native: display.pixelWidth)
        let sh = axisSize(shotHeight.mappingValue, native: display.pixelHeight)
        let sx = clamp(finite(shotX.mappingValue), 0, sw - 1)
        let sy = clamp(finite(shotY.mappingValue), 0, sh - 1)
        let gx = display.originX + sx * (display.logicalWidth / sw)
        let gy = display.originY + sy * (display.logicalHeight / sh)
        return (
            clamp(gx, display.originX, display.maxX - 1),
            clamp(gy, display.originY, display.maxY - 1)
        )
    }

    /// Global point -> screenshot pixel, clamped to `0...(shotSize - 1)`.
    public static func toShot<X: MappingScalar, Y: MappingScalar, W: MappingScalar, H: MappingScalar>(
        globalX: X,
        globalY: Y,
        shotWidth: W,
        shotHeight: H,
        display: DisplayGeometry
    ) -> (x: Double, y: Double) {
        let sw = axisSize(shotWidth.mappingValue, native: display.pixelWidth)
        let sh = axisSize(shotHeight.mappingValue, native: display.pixelHeight)
        let lw = max(1.0, display.logicalWidth)
        let lh = max(1.0, display.logicalHeight)
        let sx = (finite(globalX.mappingValue) - display.originX) * (sw / lw)
        let sy = (finite(globalY.mappingValue) - display.originY) * (sh / lh)
        return (clamp(sx, 0, sw - 1), clamp(sy, 0, sh - 1))
    }

    /// `CGPoint` flavour of `toGlobal`.
    public static func globalPoint<X: MappingScalar, Y: MappingScalar, W: MappingScalar, H: MappingScalar>(
        shotX: X,
        shotY: Y,
        shotWidth: W,
        shotHeight: H,
        display: DisplayGeometry
    ) -> CGPoint {
        let p = toGlobal(shotX: shotX, shotY: shotY, shotWidth: shotWidth, shotHeight: shotHeight, display: display)
        return CGPoint(x: p.x, y: p.y)
    }

    /// `CGPoint` flavour of `toShot`.
    public static func shotPoint<X: MappingScalar, Y: MappingScalar, W: MappingScalar, H: MappingScalar>(
        globalX: X,
        globalY: Y,
        shotWidth: W,
        shotHeight: H,
        display: DisplayGeometry
    ) -> CGPoint {
        let p = toShot(globalX: globalX, globalY: globalY, shotWidth: shotWidth, shotHeight: shotHeight, display: display)
        return CGPoint(x: p.x, y: p.y)
    }
}
