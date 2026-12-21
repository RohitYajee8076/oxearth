import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import OxEarthCore
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct CapturedFrame: Sendable {
    public let jpegBase64: String
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let imageWidth: Int
    public let imageHeight: Int
    public let dirtyRect: RectBox?
    public let capturedAt: TimeInterval
    /// Global (top-left-origin) position of the captured display, so image pixels map to the right screen on multi-display Macs.
    public let displayOriginX: Int
    public let displayOriginY: Int
    /// Last time the stream confirmed this frame still matches the screen (refreshed on unchanged stream callbacks).
    public var lastVerifiedAt: TimeInterval
    public let maskedRectCount: Int
    public let privacyKind: String
    fileprivate let maskRects: [CGRect]

    public init(
        jpegBase64: String,
        logicalWidth: Int,
        logicalHeight: Int,
        imageWidth: Int,
        imageHeight: Int,
        dirtyRect: RectBox? = nil,
        capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        displayOriginX: Int = 0,
        displayOriginY: Int = 0,
        lastVerifiedAt: TimeInterval? = nil,
        maskedRectCount: Int = 0,
        privacyKind: String = PrivacyHoldKind.none.rawValue,
        maskRects: [CGRect] = []
    ) {
        self.jpegBase64 = jpegBase64
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.dirtyRect = dirtyRect
        self.capturedAt = capturedAt
        self.displayOriginX = displayOriginX
        self.displayOriginY = displayOriginY
        self.lastVerifiedAt = lastVerifiedAt ?? capturedAt
        self.maskedRectCount = maskedRectCount
        self.privacyKind = privacyKind
        self.maskRects = maskRects
    }

    fileprivate func matchesPrivacy(_ decision: PrivacyDecision) -> Bool {
        !decision.blocked && privacyKind == decision.kind.rawValue && maskRects == decision.maskRects
    }
}

/// Continuous change-gated ScreenCaptureKit stream keeping the latest masked JPEG hot in RAM (0 ms wait).
public final class ContinuousScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let streamQueue = DispatchQueue(label: "dev.oxearth.scstream", qos: .userInitiated)
    private let stateLock = NSLock()
    private let frameGate = FrameGate()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var stream: SCStream?
    private var running = false
    private var startGeneration: UInt64 = 0
    private var excludedWindowIDs: Set<CGWindowID> = []
    private var logicalWidth: Int = 1440
    private var logicalHeight: Int = 900
    private var displayOriginX: Int = 0
    private var displayOriginY: Int = 0
    private let maxDimension: Int
    private let jpegQuality: CGFloat
    /// Unchanged screens still re-encode this often, so the hot RAM frame never ages out on a quiet screen.
    private let heartbeatInterval: TimeInterval = 1.5

    private var hotCachedFrame: CapturedFrame?
    private var lastEmitTime: TimeInterval = 0
    private var lastPrivacyDecision: PrivacyDecision = .allowed

    private struct Callbacks {
        var frame: (@Sendable (CapturedFrame, RectBox?, Bool) -> Void)?
        var hold: (@Sendable (String) -> Void)?
        var clear: (@Sendable () -> Void)?
        var typedHold: (@Sendable (PrivacyDecision) -> Void)?
        var typedClear: (@Sendable (PrivacyDecision) -> Void)?
        var decision: (@Sendable (PrivacyDecision) -> Void)?
    }
    private var callbacks = Callbacks()

    /// Called on `streamQueue` whenever a new changed (or heartbeat) masked JPEG frame is encoded.
    public var onFrameReady: (@Sendable (CapturedFrame, RectBox?, Bool) -> Void)? {
        get { stateLock.withLock { callbacks.frame } }
        set { stateLock.withLock { callbacks.frame = newValue } }
    }
    /// Called on `streamQueue` when synchronous password privacy holds capture.
    public var onPrivacyHold: (@Sendable (String) -> Void)? {
        get { stateLock.withLock { callbacks.hold } }
        set { stateLock.withLock { callbacks.hold = newValue } }
    }
    /// Called on `streamQueue` when an active password/secure hold clears (even if AX permission is still pending).
    public var onPrivacyClear: (@Sendable () -> Void)? {
        get { stateLock.withLock { callbacks.clear } }
        set { stateLock.withLock { callbacks.clear = newValue } }
    }
    public var onPrivacyHoldDecision: (@Sendable (PrivacyDecision) -> Void)? {
        get { stateLock.withLock { callbacks.typedHold } }
        set { stateLock.withLock { callbacks.typedHold = newValue } }
    }
    public var onPrivacyClearDecision: (@Sendable (PrivacyDecision) -> Void)? {
        get { stateLock.withLock { callbacks.typedClear } }
        set { stateLock.withLock { callbacks.typedClear = newValue } }
    }
    /// Also reports permission-only and mask-only transitions without invoking the hold callbacks.
    public var onPrivacyDecision: (@Sendable (PrivacyDecision) -> Void)? {
        get { stateLock.withLock { callbacks.decision } }
        set { stateLock.withLock { callbacks.decision = newValue } }
    }

    public init(maxDimension: Int = 1280, quality: CGFloat = 0.65) {
        self.maxDimension = maxDimension
        self.jpegQuality = quality
        super.init()
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    /// Starts the continuous `SCStream` excluding OxEarth's own PID and password manager apps.
    public func start() {
        guard ScreenCaptureEngine.hasScreenRecordingPermission() else { return }
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        running = true
        startGeneration &+= 1
        let gen = startGeneration
        stateLock.unlock()

        Task { [weak self] in
            await self?.configureAndStartStream(generation: gen)
        }
    }

    /// Updating exclusions invalidates both the hot frame and in-flight fallback captures immediately.
    public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) {
        let change = stateLock.withLock { () -> (SCStream?, UInt64?)? in
            guard excludedWindowIDs != ids else { return nil }
            excludedWindowIDs = ids
            startGeneration &+= 1
            hotCachedFrame = nil
            let previous = stream
            stream = nil
            return (previous, running ? startGeneration : nil)
        }
        guard let (previous, generation) = change else { return }
        frameGate.reset()
        detach(previous)
        if let generation {
            Task { [weak self] in
                await self?.configureAndStartStream(generation: generation)
            }
        }
    }

    /// Cleanly stops the continuous `SCStream` with zero retain cycles and safe `deinit` teardown.
    public func stop() {
        stateLock.lock()
        startGeneration &+= 1
        let activeStream = stream
        stream = nil
        running = false
        hotCachedFrame = nil
        lastPrivacyDecision = .allowed
        stateLock.unlock()

        frameGate.reset()
        detach(activeStream)
    }

    private func detach(_ activeStream: SCStream?) {
        guard let activeStream else { return }
        try? activeStream.removeStreamOutput(self, type: .screen)
        Task { [activeStream] in
            try? await activeStream.stopCapture()
        }
    }

    /// Instant 0 ms read of the latest masked frame hot in RAM (re-verifies password privacy synchronously!).
    /// Age is measured from the last time the stream confirmed the frame is still accurate, not from when it was encoded.
    public func hotFrame(maxAgeSeconds: TimeInterval = 2.0) -> CapturedFrame? {
        verifiedHotFrame(maxAgeSeconds: maxAgeSeconds)
    }

    /// Returns the hot RAM frame immediately (0 ms) or invokes the watchdog screenshot fallback on a quiet screen.
    public func captureHotOrFallback() async -> CapturedFrame? {
        if let hot = hotFrame() {
            return hot
        }
        return await captureFallback()
    }

    /// Waits up to `timeoutMs` for a genuinely NEW stream frame (`capturedAt > timestamp`), then falls back to a direct
    /// screenshot. Never returns a stale pre-action frame, so Turn 2+ always sees the result of the last action.
    public func captureFreshFrame(after timestamp: TimeInterval, timeoutMs: Int = 350) async -> CapturedFrame? {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutMs)) / 1000.0
        while true {
            let (hasFresh, streaming) = stateLock.withLock {
                ((hotCachedFrame?.capturedAt ?? -.infinity) > timestamp, running)
            }
            if hasFresh {
                if let frame = verifiedHotFrame(after: timestamp) { return frame }
                break
            }
            guard streaming, !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { break }
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        guard !Task.isCancelled, let fallback = await captureFallback(), fallback.capturedAt > timestamp else { return nil }
        return fallback
    }

    private func verifiedHotFrame(
        after timestamp: TimeInterval = -.infinity, maxAgeSeconds: TimeInterval = .infinity
    ) -> CapturedFrame? {
        let privacy = SecureFieldMask.evaluateSynchronously()
        return stateLock.withLock {
            guard let frame = hotCachedFrame else { return nil }
            guard frame.matchesPrivacy(privacy) else {
                hotCachedFrame = nil
                return nil
            }
            let age = ProcessInfo.processInfo.systemUptime - max(frame.capturedAt, frame.lastVerifiedAt)
            return frame.capturedAt > timestamp && age <= maxAgeSeconds ? frame : nil
        }
    }

    /// Marks the cached frame as still matching the screen (an unchanged / idle stream callback).
    private func refreshHotFrameVerification(for activeStream: SCStream, privacy: PrivacyDecision) {
        stateLock.withLock {
            if stream === activeStream, var frame = hotCachedFrame, frame.matchesPrivacy(privacy) {
                frame.lastVerifiedAt = ProcessInfo.processInfo.systemUptime
                hotCachedFrame = frame
            }
        }
    }

    /// High-resolution native Retina crop for `inspect X Y W H` excluding OxEarth's own overlay windows.
    public func captureRegionCropJPEG(
        rect globalRect: CGRect,
        maxDimension: Int = 960,
        quality: CGFloat = 0.78
    ) async -> (jpegBase64: String, cropRect: RectBox, width: Int, height: Int)? {
        let excluded = stateLock.withLock { excludedWindowIDs }
        return await ScreenCaptureEngine.captureRegionCropJPEG(
            rect: globalRect, maxDimension: maxDimension, quality: quality, excludedWindowIDs: excluded
        )
    }

    private func captureFallback() async -> CapturedFrame? {
        let (generation, excluded) = stateLock.withLock { (startGeneration, excludedWindowIDs) }
        guard let frame = await ScreenCaptureEngine.captureActiveDisplayJPEG(
            maxDimension: maxDimension, quality: jpegQuality, excludedWindowIDs: excluded
        ) else { return nil }
        let privacy = SecureFieldMask.evaluateSynchronously()
        return stateLock.withLock {
            guard startGeneration == generation, frame.matchesPrivacy(privacy) else { return nil }
            if hotCachedFrame == nil || (hotCachedFrame?.capturedAt ?? 0) <= frame.capturedAt {
                hotCachedFrame = frame
            }
            return frame
        }
    }

    private func installStreamIfRunning(
        _ newStream: SCStream,
        generation: UInt64,
        logW: Int,
        logH: Int,
        originX: Int,
        originY: Int
    ) -> (installed: Bool, displaced: SCStream?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard running, startGeneration == generation else {
            return (false, nil)
        }
        let previous = stream
        logicalWidth = logW
        logicalHeight = logH
        displayOriginX = originX
        displayOriginY = originY
        stream = newStream
        return (true, previous)
    }

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running && startGeneration == generation
    }

    private func configureAndStartStream(generation: UInt64) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let excluded = stateLock.withLock { running && startGeneration == generation ? excludedWindowIDs : nil }
            guard let excluded else { return }
            guard let display = ScreenCaptureEngine.preferredDisplay(from: content) else {
                markStopped(ifGeneration: generation)
                return
            }

            let logW = max(1, display.width)
            let logH = max(1, display.height)
            let originX = Int(display.frame.origin.x)
            let originY = Int(display.frame.origin.y)
            let scale = min(1.0, Double(maxDimension) / Double(max(logW, logH)))
            let outW = max(320, Int((Double(logW) * scale).rounded()))
            let outH = max(200, Int((Double(logH) * scale).rounded()))

            let filter = ScreenCaptureEngine.contentFilter(display: display, content: content, excludedWindowIDs: excluded)

            let cfg = SCStreamConfiguration()
            cfg.width = outW
            cfg.height = outH
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 4)
            cfg.queueDepth = 3
            cfg.showsCursor = true
            cfg.capturesAudio = false

            let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
            guard isGenerationCurrent(generation) else {
                try? newStream.removeStreamOutput(self, type: .screen)
                return
            }
            try await newStream.startCapture()

            let (installed, displaced) = installStreamIfRunning(
                newStream,
                generation: generation,
                logW: logW,
                logH: logH,
                originX: originX,
                originY: originY
            )
            if let old = displaced {
                try? old.removeStreamOutput(self, type: .screen)
                try? await old.stopCapture()
            }
            if !installed {
                try? newStream.removeStreamOutput(self, type: .screen)
                try? await newStream.stopCapture()
                return
            }
        } catch {
            markStopped(ifGeneration: generation)
        }
    }

    private func markStopped(ifGeneration generation: UInt64) {
        stateLock.lock()
        if startGeneration == generation {
            running = false
            stream = nil
        }
        stateLock.unlock()
    }

    // MARK: - SCStreamOutput
    private static func frameStatus(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }

    private func acceptPrivacyDecision(_ privacy: PrivacyDecision, from activeStream: SCStream) -> Bool {
        let transition = stateLock.withLock { () -> (PrivacyDecision, Callbacks)? in
            guard running, stream === activeStream else { return nil }
            let previous = lastPrivacyDecision
            lastPrivacyDecision = privacy
            if hotCachedFrame?.matchesPrivacy(privacy) == false { hotCachedFrame = nil }
            return (previous, callbacks)
        }
        guard let (previous, callbacks) = transition else { return false }
        if privacy.blocked || privacy.maskRects != previous.maskRects {
            frameGate.reset()
        }
        if (previous.kind, previous.reason, previous.blocked) != (privacy.kind, privacy.reason, privacy.blocked) {
            callbacks.decision?(privacy)
            let wasHeld = previous.blocked && !previous.missingPermission
            let isHeld = privacy.blocked && !privacy.missingPermission
            if isHeld {
                callbacks.typedHold?(privacy)
                callbacks.hold?(privacy.reason)
            } else if wasHeld {
                callbacks.typedClear?(privacy)
                callbacks.clear?()
            }
        }
        return !privacy.blocked
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        let status = ContinuousScreenCapture.frameStatus(of: sampleBuffer)

        guard stateLock.withLock({ running && self.stream === stream }) else { return }
        let privacy = SecureFieldMask.evaluateSynchronously()
        guard acceptPrivacyDecision(privacy, from: stream) else { return }

        // An idle callback carries no pixels: the screen did not change, so the hot frame is still accurate.
        if status == .idle {
            refreshHotFrameVerification(for: stream, privacy: privacy)
            return
        }
        guard status == nil || status == .complete else { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        stateLock.lock()
        let logW = logicalWidth
        let logH = logicalHeight
        let originX = displayOriginX
        let originY = displayOriginY
        let hadHot = hotCachedFrame?.matchesPrivacy(privacy) == true
        let sinceLastEmit = ProcessInfo.processInfo.systemUptime - lastEmitTime
        let quality = jpegQuality
        stateLock.unlock()

        // 2. 256×160 Luma FrameGate change detection
        let gate = frameGate.evaluateBGRA(
            baseAddress: baseAddr,
            bytesPerRow: bytesPerRow,
            width: width,
            height: height,
            logicalWidth: logW,
            logicalHeight: logH
        )

        let needsHeartbeat = hadHot && sinceLastEmit >= heartbeatInterval
        guard gate.changed || !hadHot || needsHeartbeat else {
            refreshHotFrameVerification(for: stream, privacy: privacy)
            return
        }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height)) else { return }
        let displayBounds = CGRect(x: originX, y: originY, width: logW, height: logH)
        let masked = privacy.maskRects.isEmpty ? cgImage
            : SecureFieldMask.applyMaskRects(privacy.maskRects, to: cgImage, displayBounds: displayBounds)
        guard let jpegData = ScreenCaptureEngine.encodeJPEG(masked, quality: quality) else { return }
        let verified = SecureFieldMask.evaluateSynchronously()
        guard acceptPrivacyDecision(verified, from: stream), verified == privacy else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let dirty = hadHot ? gate.dirtyRect : RectBox(x: 0, y: 0, w: Double(logW), h: Double(logH))
        let frame = CapturedFrame(
            jpegBase64: jpegData.base64EncodedString(),
            logicalWidth: logW,
            logicalHeight: logH,
            imageWidth: masked.width,
            imageHeight: masked.height,
            dirtyRect: dirty,
            capturedAt: now,
            displayOriginX: originX,
            displayOriginY: originY,
            maskedRectCount: ScreenCaptureEngine.maskCount(privacy.maskRects, on: displayBounds),
            privacyKind: privacy.kind.rawValue,
            maskRects: privacy.maskRects
        )

        stateLock.lock()
        guard running && self.stream === stream else {
            stateLock.unlock()
            return
        }
        hotCachedFrame = frame
        lastEmitTime = now
        let readyCb = callbacks.frame
        stateLock.unlock()

        readyCb?(frame, dirty, gate.changed || !hadHot)
    }

    // MARK: - SCStreamDelegate
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock()
        guard self.stream === stream else {
            stateLock.unlock()
            return
        }
        self.stream = nil
        self.running = false
        hotCachedFrame = nil
        startGeneration &+= 1
        stateLock.unlock()
    }
}

public enum ScreenCaptureEngine {
    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    internal static func excludedApplications(
        from content: SCShareableContent,
        privateApps: [String] = OxPreferences.privateApps
    ) -> [SCRunningApplication] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        return content.applications.filter { app in
            if app.processID == myPID { return true }
            if SecureFieldMask.isPasswordManagerApp(
                name: app.applicationName,
                bundleID: app.bundleIdentifier
            ) {
                return true
            }
            return OxPreferences.isPrivateApp(
                bundleID: app.bundleIdentifier,
                name: app.applicationName,
                in: privateApps
            )
        }
    }

    fileprivate static func contentFilter(
        display: SCDisplay, content: SCShareableContent, excludedWindowIDs: Set<CGWindowID>
    ) -> SCContentFilter {
        let excludedApps = excludedApplications(from: content)
        let excludedPIDs = Set(excludedApps.map(\.processID))
        // Exceptions invert the app rule: adding an already-excluded app's window would expose it.
        let excludedWindows = content.windows.filter { window in
            excludedWindowIDs.contains(window.windowID)
                && !(window.owningApplication.map { excludedPIDs.contains($0.processID) } ?? false)
        }
        return SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: excludedWindows)
    }

    fileprivate static func maskCount(_ rects: [CGRect], on display: CGRect) -> Int {
        rects.reduce(0) { count, rect in
            let overlap = rect.insetBy(dx: -4, dy: -4).intersection(display)
            return count + (overlap.isNull || overlap.isEmpty ? 0 : 1)
        }
    }

    /// The display the user is actually working on: the one holding the frontmost app's largest normal window,
    /// else the one under the mouse cursor, else the first display. Never blindly `content.displays.first`.
    internal static func preferredDisplay(from content: SCShareableContent) -> SCDisplay? {
        let displays = content.displays
        guard displays.count > 1 else { return displays.first }

        let myPID = ProcessInfo.processInfo.processIdentifier
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID != myPID {
            let windows = content.windows.filter { win in
                win.owningApplication?.processID == frontPID
                    && win.isOnScreen
                    && win.windowLayer == 0
                    && win.frame.width >= 100 && win.frame.height >= 100
            }
            if let main = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                let best = displays.max { a, b in
                    overlapArea(a.frame, main.frame) < overlapArea(b.frame, main.frame)
                }
                if let best, overlapArea(best.frame, main.frame) > 0 {
                    return best
                }
            }
        }

        if let cursor = CGEvent(source: nil)?.location,
           let hit = displays.first(where: { $0.frame.contains(cursor) }) {
            return hit
        }
        return displays.first
    }

    private static func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let r = a.intersection(b)
        return r.isNull ? 0 : r.width * r.height
    }

    /// Fallback watchdog screenshot via ScreenCaptureKit, downscaled to <=1280px JPEG.
    /// Fails closed (returns nil) whenever secure password input is active or permission is missing.
    public static func captureActiveDisplayJPEG(maxDimension: Int = 1280, quality: CGFloat = 0.65) async -> CapturedFrame? {
        await captureActiveDisplayJPEG(maxDimension: maxDimension, quality: quality, excludedWindowIDs: [])
    }

    fileprivate static func captureActiveDisplayJPEG(
        maxDimension: Int, quality: CGFloat, excludedWindowIDs: Set<CGWindowID>
    ) async -> CapturedFrame? {
        guard hasScreenRecordingPermission() else { return nil }
        guard !SecureFieldMask.shouldHoldFrame() else { return nil }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = preferredDisplay(from: content) else { return nil }

            let logicalW = max(1, display.width)
            let logicalH = max(1, display.height)
            let scale = min(1.0, Double(maxDimension) / Double(max(logicalW, logicalH)))
            let outW = max(320, Int((Double(logicalW) * scale).rounded()))
            let outH = max(200, Int((Double(logicalH) * scale).rounded()))

            let filter = contentFilter(display: display, content: content, excludedWindowIDs: excludedWindowIDs)

            let cfg = SCStreamConfiguration()
            cfg.width = outW
            cfg.height = outH
            cfg.showsCursor = true
            cfg.capturesAudio = false

            let privacy = SecureFieldMask.evaluateSynchronously()
            guard !privacy.blocked else { return nil }
            let capturedAt = ProcessInfo.processInfo.systemUptime
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            guard SecureFieldMask.evaluateSynchronously() == privacy else { return nil }
            let masked = privacy.maskRects.isEmpty ? cgImage
                : SecureFieldMask.applyMaskRects(privacy.maskRects, to: cgImage, displayBounds: display.frame)
            guard let jpegData = encodeJPEG(masked, quality: quality),
                  SecureFieldMask.evaluateSynchronously() == privacy else { return nil }
            return CapturedFrame(
                jpegBase64: jpegData.base64EncodedString(),
                logicalWidth: logicalW,
                logicalHeight: logicalH,
                imageWidth: masked.width,
                imageHeight: masked.height,
                dirtyRect: RectBox(x: 0, y: 0, w: Double(logicalW), h: Double(logicalH)),
                capturedAt: capturedAt,
                displayOriginX: Int(display.frame.origin.x),
                displayOriginY: Int(display.frame.origin.y),
                maskedRectCount: maskCount(privacy.maskRects, on: display.frame),
                privacyKind: privacy.kind.rawValue,
                maskRects: privacy.maskRects
            )
        } catch {
            return nil
        }
    }

    public static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Captures a high-resolution native Retina crop for `inspect X Y W H` while enforcing full password-field privacy.
    public static func captureRegionCropJPEG(
        rect globalRect: CGRect,
        maxDimension: Int = 960,
        quality: CGFloat = 0.78,
        excludedWindowIDs: Set<CGWindowID> = []
    ) async -> (jpegBase64: String, cropRect: RectBox, width: Int, height: Int)? {
        guard hasScreenRecordingPermission() else { return nil }
        guard !SecureFieldMask.shouldHoldFrame() else { return nil }
        let excluded = excludedWindowIDs

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let center = CGPoint(x: globalRect.midX, y: globalRect.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(center) })
                ?? ScreenCaptureEngine.preferredDisplay(from: content) else {
                return nil
            }
            let clipped = globalRect.standardized.intersection(display.frame)
            guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else { return nil }

            let filter = ScreenCaptureEngine.contentFilter(display: display, content: content, excludedWindowIDs: excluded)
            let localRect = CGRect(
                x: clipped.minX - display.frame.minX,
                y: clipped.minY - display.frame.minY,
                width: clipped.width,
                height: clipped.height
            )
            // Capture at uniform up-to-2x Retina scale preserving exact aspect ratio (never letterbox!).
            let targetScale = min(2.0, Double(maxDimension) / Double(max(clipped.width, clipped.height)))
            let outW = max(16, Int((Double(clipped.width) * targetScale).rounded()))
            let outH = max(16, Int((Double(clipped.height) * targetScale).rounded()))

            let cfg = SCStreamConfiguration()
            cfg.sourceRect = localRect
            cfg.width = outW
            cfg.height = outH
            cfg.scalesToFit = true
            cfg.showsCursor = true
            cfg.capturesAudio = false

            let privacy = SecureFieldMask.evaluateSynchronously()
            guard !privacy.blocked else { return nil }
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            guard SecureFieldMask.evaluateSynchronously() == privacy else { return nil }
            let masked = privacy.maskRects.isEmpty ? cgImage
                : SecureFieldMask.applyMaskRects(privacy.maskRects, to: cgImage, displayBounds: clipped)
            guard let jpegData = ScreenCaptureEngine.encodeJPEG(masked, quality: quality),
                  SecureFieldMask.evaluateSynchronously() == privacy else { return nil }
            let box = RectBox(x: clipped.minX, y: clipped.minY, w: clipped.width, h: clipped.height)
            return (jpegData.base64EncodedString(), box, masked.width, masked.height)
        } catch {
            return nil
        }
    }
}
