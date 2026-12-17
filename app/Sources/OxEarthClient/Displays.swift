import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OxEarthCore

/// Live display enumeration in the global top-left-origin point space (same space as Accessibility and CGEvent).
public enum Displays {
    /// Every active display via `CGGetActiveDisplayList`; the main display is first.
    public static func active() -> [DisplayGeometry] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }

        let list = ids.prefix(Int(count)).map { id -> DisplayGeometry in
            let bounds = CGDisplayBounds(id)
            return DisplayGeometry(
                displayID: id,
                originX: Double(bounds.origin.x),
                originY: Double(bounds.origin.y),
                logicalWidth: Double(bounds.width),
                logicalHeight: Double(bounds.height),
                backingScale: backingScale(of: id, logicalWidth: Double(bounds.width)),
                isMain: CGDisplayIsMain(id) != 0
            )
        }
        return list.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            return a.originX < b.originX
        }
    }

    private static func backingScale(of id: CGDirectDisplayID, logicalWidth: Double) -> Double {
        guard logicalWidth > 0, let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 1.0 }
        let scale = Double(mode.pixelWidth) / Double(mode.width)
        return scale.isFinite && scale >= 1.0 ? scale : 1.0
    }

    public static func mainDisplay() -> DisplayGeometry? {
        let all = active()
        return all.first(where: { $0.isMain }) ?? all.first
    }

    /// Display whose bounds contain the global point (works for negative origins such as `x = -1920`).
    public static func displayContaining(point: CGPoint) -> DisplayGeometry? {
        displayContaining(point: point, in: active())
    }

    /// Pure variant over an explicit display list.
    public static func displayContaining(point: CGPoint, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        displays.first { $0.contains(x: Double(point.x), y: Double(point.y)) }
    }

    /// Display containing the point, or the closest display when the point is in a gap between monitors.
    public static func nearestDisplay(to point: CGPoint, in displays: [DisplayGeometry]? = nil) -> DisplayGeometry? {
        let list = displays ?? active()
        if let hit = displayContaining(point: point, in: list) { return hit }
        func distance(_ d: DisplayGeometry) -> Double {
            let dx = max(d.originX - Double(point.x), 0, Double(point.x) - d.maxX)
            let dy = max(d.originY - Double(point.y), 0, Double(point.y) - d.maxY)
            return hypot(dx, dy)
        }
        return list.min { distance($0) < distance($1) }
    }

    /// Display that holds the frontmost app's main window (by window center). Falls back to the main display.
    public static func displayForFrontmostWindow() -> DisplayGeometry? {
        let list = active()
        guard !list.isEmpty else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID,
           let frame = WindowLocator.mainWindowFrame(pid: front.processIdentifier) {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            if let display = nearestDisplay(to: center, in: list) { return display }
        }
        return list.first(where: { $0.isMain }) ?? list.first
    }
}

/// One on-screen window from `CGWindowListCopyWindowInfo`.
public struct WindowInfo: Equatable, Sendable {
    public let number: Int
    public let ownerPID: pid_t
    public let bounds: CGRect
    public let layer: Int

    public init(number: Int, ownerPID: pid_t, bounds: CGRect, layer: Int) {
        self.number = number
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.layer = layer
    }
}

/// Window lookups for routing background input: which window sits under a point, and where an app's main window is.
public enum WindowLocator {
    /// On-screen windows ordered front to back. Needs no Screen Recording permission (titles are not read).
    public static func onScreenWindows() -> [WindowInfo] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
        var windows: [WindowInfo] = []
        windows.reserveCapacity(raw.count)
        for entry in raw {
            guard let number = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01, bounds.width >= 2, bounds.height >= 2 else { continue }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            windows.append(WindowInfo(number: number, ownerPID: pid, bounds: bounds, layer: layer))
        }
        return windows
    }

    /// Topmost window under `point`. A window of `preferredPID` wins even when another app's window covers it,
    /// because background input is delivered straight to that process. OxEarth's own windows are never returned.
    public static func window(at point: CGPoint, preferredPID: pid_t? = nil) -> WindowInfo? {
        window(at: point, preferredPID: preferredPID, in: onScreenWindows())
    }

    /// Pure variant over an explicit front-to-back window list.
    public static func window(at point: CGPoint, preferredPID: pid_t?, in windows: [WindowInfo]) -> WindowInfo? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let hits = windows.filter { $0.ownerPID != ownPID && $0.bounds.contains(point) }
        if let pid = preferredPID, pid > 0, let mine = hits.first(where: { $0.ownerPID == pid }) {
            return mine
        }
        return hits.first
    }

    /// Frame of the app's main window: Accessibility first (focused, then main window), then the largest normal window.
    public static func mainWindowFrame(pid: pid_t) -> CGRect? {
        guard pid > 0 else { return nil }
        if let ax = AXInspector.mainWindowFrame(pid: pid), ax.width >= 40, ax.height >= 40 {
            return ax
        }
        let candidates = onScreenWindows().filter {
            $0.ownerPID == pid && $0.layer == 0 && $0.bounds.width >= 80 && $0.bounds.height >= 80
        }
        return candidates.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }?.bounds
    }
}
