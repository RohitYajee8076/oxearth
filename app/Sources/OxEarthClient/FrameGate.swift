import CoreGraphics
import Foundation
import OxEarthCore

/// 256×160 luma grid change detector that gates unnecessary frame encodes & vision calls.
public final class FrameGate: @unchecked Sendable {
    public static let gridWidth: Int = 256
    public static let gridHeight: Int = 160
    public static let sampleCount: Int = gridWidth * gridHeight
    public static let defaultThreshold: Int = 6

    public struct GateResult: Equatable, Sendable {
        public let changed: Bool
        public let dirtyRect: RectBox?
        public let changedSamples: Int
        public let totalSamples: Int

        public init(changed: Bool, dirtyRect: RectBox?, changedSamples: Int, totalSamples: Int) {
            self.changed = changed
            self.dirtyRect = dirtyRect
            self.changedSamples = changedSamples
            self.totalSamples = totalSamples
        }
    }

    private let lock = NSLock()
    private let threshold: Int
    private var previousGrid: [UInt8]?
    private var scratchGrid: [UInt8]

    public init(threshold: Int = FrameGate.defaultThreshold) {
        self.threshold = max(1, threshold)
        self.scratchGrid = [UInt8](repeating: 0, count: Self.sampleCount)
    }

    /// Clears the baseline so the very next non-blocked frame is guaranteed to emit.
    public func reset() {
        lock.lock()
        previousGrid = nil
        lock.unlock()
    }

    /// Downsamples a 32-bit BGRA pixel buffer directly onto the 256×160 luma grid and diffs against previous frame.
    public func evaluateBGRA(
        baseAddress: UnsafeRawPointer,
        bytesPerRow: Int,
        width: Int,
        height: Int,
        logicalWidth: Int,
        logicalHeight: Int
    ) -> GateResult {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            return GateResult(changed: false, dirtyRect: nil, changedSamples: 0, totalSamples: Self.sampleCount)
        }

        lock.lock()
        defer { lock.unlock() }

        let gw = Self.gridWidth
        let gh = Self.gridHeight
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)

        for gy in 0..<gh {
            let py = min(height - 1, (gy * height) / gh)
            let rowPtr = bytes.advanced(by: py * bytesPerRow)
            let rowOffset = gy * gw
            for gx in 0..<gw {
                let px = min(width - 1, (gx * width) / gw)
                let p = rowPtr.advanced(by: px * 4)
                let b = Int(p[0])
                let g = Int(p[1])
                let r = Int(p[2])
                // Integer BT.601 luma approximation
                scratchGrid[rowOffset + gx] = UInt8((299 * r + 587 * g + 114 * b) / 1000)
            }
        }

        return diffLocked(
            current: scratchGrid,
            logicalWidth: max(1, logicalWidth),
            logicalHeight: max(1, logicalHeight)
        )
    }

    /// Evaluates a precomputed 256×160 luma array (convenient for deterministic unit testing).
    public func evaluateLumaGrid(
        _ current: [UInt8],
        logicalWidth: Int,
        logicalHeight: Int
    ) -> GateResult {
        guard current.count == Self.sampleCount else {
            return GateResult(changed: false, dirtyRect: nil, changedSamples: 0, totalSamples: Self.sampleCount)
        }
        lock.lock()
        defer { lock.unlock() }
        return diffLocked(
            current: current,
            logicalWidth: max(1, logicalWidth),
            logicalHeight: max(1, logicalHeight)
        )
    }

    /// Convenience tuple API matching `(changed: Bool, dirtyRect: RectBox?)`.
    public func evaluate(
        lumaGrid: [UInt8],
        logicalWidth: Int,
        logicalHeight: Int
    ) -> (changed: Bool, dirtyRect: RectBox?) {
        let res = evaluateLumaGrid(lumaGrid, logicalWidth: logicalWidth, logicalHeight: logicalHeight)
        return (res.changed, res.dirtyRect)
    }

    private func diffLocked(current: [UInt8], logicalWidth: Int, logicalHeight: Int) -> GateResult {
        let gw = Self.gridWidth
        let gh = Self.gridHeight

        guard let prev = previousGrid else {
            previousGrid = current
            let full = RectBox(x: 0, y: 0, w: Double(logicalWidth), h: Double(logicalHeight))
            return GateResult(changed: true, dirtyRect: full, changedSamples: Self.sampleCount, totalSamples: Self.sampleCount)
        }

        var minGX = gw
        var minGY = gh
        var maxGX = -1
        var maxGY = -1
        var changedCount = 0
        let thresh = threshold

        for gy in 0..<gh {
            let base = gy * gw
            for gx in 0..<gw {
                let idx = base + gx
                let delta = abs(Int(current[idx]) - Int(prev[idx]))
                if delta > thresh {
                    changedCount += 1
                    if gx < minGX { minGX = gx }
                    if gx > maxGX { maxGX = gx }
                    if gy < minGY { minGY = gy }
                    if gy > maxGY { maxGY = gy }
                }
            }
        }

        guard changedCount > 0, maxGX >= minGX, maxGY >= minGY else {
            return GateResult(changed: false, dirtyRect: nil, changedSamples: 0, totalSamples: Self.sampleCount)
        }

        previousGrid = current

        let scaleX = Double(logicalWidth) / Double(gw)
        let scaleY = Double(logicalHeight) / Double(gh)
        let rx = Double(minGX) * scaleX
        let ry = Double(minGY) * scaleY
        let rw = max(scaleX, Double(maxGX - minGX + 1) * scaleX)
        let rh = max(scaleY, Double(maxGY - minGY + 1) * scaleY)
        let dirty = RectBox(x: rx, y: ry, w: min(Double(logicalWidth) - rx, rw), h: min(Double(logicalHeight) - ry, rh))

        return GateResult(changed: true, dirtyRect: dirty, changedSamples: changedCount, totalSamples: Self.sampleCount)
    }
}
