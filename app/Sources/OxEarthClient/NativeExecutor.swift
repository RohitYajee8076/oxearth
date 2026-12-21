import AppKit
import ApplicationServices
import Carbon
import Darwin
import Foundation
import OxEarthCore
import os

public enum ReadbackOutcome: Equatable, Sendable {
    case skipped
    case unavailable
    case matched(String)
    case mismatched(String)
}

/// What the character-count / caret evidence says about a typing action.
public enum TextLanding: Equatable, Sendable {
    /// The count or caret moved by (about) the typed length.
    case countMatched
    /// Count and caret are readable and did not move at all.
    case unchanged
    /// Not enough readable evidence either way.
    case unknown
}

public enum NativeExecutor {
    public static let syntheticEventTag: Int64 = InjectedInputTracker.tag

    /// One scroll line equals this many pixels when a caller passes `unit: "pixel"`.
    public static let pixelsPerScrollLine: Double = 40.0
    /// Text longer than this (or containing a newline) is pasted through the clipboard instead of typed key by key.
    public static let clipboardPasteThreshold = 60

    private static let cancelState = OSAllocatedUnfairLock(initialState: false)

    private struct HeldInputs {
        var keys: [String: UInt16] = [:]
        var mouseButtons: [String: CGPoint] = [:]
    }

    private static let heldState = OSAllocatedUnfairLock(initialState: HeldInputs())

    public static func requestCancellation() {
        cancelState.withLock { $0 = true }
        releaseAllHeld()
    }

    public static func clearCancellation() {
        cancelState.withLock { $0 = false }
    }

    public static var isCancelled: Bool {
        cancelState.withLock { $0 }
    }

    /// Snapshot of currently held modifier flags so `hold shift` + `drag` applies Shift cleanly.
    private static func activeHeldModifierFlags() -> CGEventFlags {
        let keys = heldState.withLock { Set($0.keys.keys) }
        var flags: CGEventFlags = []
        if keys.contains("shift") { flags.insert(.maskShift) }
        if keys.contains("cmd") { flags.insert(.maskCommand) }
        if keys.contains("alt") { flags.insert(.maskAlternate) }
        if keys.contains("ctrl") { flags.insert(.maskControl) }
        return flags
    }

    /// Releases every modifier key and mouse button currently held by OxEarth (safe on cancel, stop, or error).
    public static func releaseAllHeld() {
        let snapshot = heldState.withLock { state -> HeldInputs in
            let copy = state
            state.keys.removeAll()
            state.mouseButtons.removeAll()
            return copy
        }
        guard !snapshot.keys.isEmpty || !snapshot.mouseButtons.isEmpty else { return }
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else { return }
        tracker.markInjecting()
        defer { tracker.finishInjecting() }
        for (btn, pt) in snapshot.mouseButtons {
            let (upType, cgBtn): (CGEventType, CGMouseButton) = {
                switch btn {
                case "right": return (.rightMouseUp, .right)
                case "middle": return (.otherMouseUp, .center)
                default: return (.leftMouseUp, .left)
                }
            }()
            if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgBtn) {
                tracker.tag(up)
                up.post(tap: .cghidEventTap)
            }
        }
        for (_, code) in snapshot.keys {
            if let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) {
                tracker.tag(up)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    /// Entry in the front-to-back window stack for occlusion checks.
    public struct WindowStackItem: Equatable, Sendable {
        public let ownerPID: pid_t
        public let ownerName: String
        public let bounds: CGRect
        public let alpha: Double

        public init(ownerPID: pid_t, ownerName: String, bounds: CGRect, alpha: Double = 1.0) {
            self.ownerPID = ownerPID
            self.ownerName = ownerName
            self.bounds = bounds
            self.alpha = alpha
        }
    }

    /// Pure occlusion check: returns the occluding foreign app name if another visible window sits in front of
    /// `targetPID` at `point` (ignoring alpha<=0 windows and OxEarth's own overlay windows).
    public static func findOccludingWindow(
        at point: CGPoint,
        targetPID: pid_t,
        ownPID: pid_t,
        stack: [WindowStackItem]
    ) -> String? {
        guard targetPID > 0 else { return nil }
        for w in stack {
            if w.alpha <= 0 || w.ownerPID == ownPID { continue }
            guard w.bounds.contains(point) else { continue }
            if w.ownerPID == targetPID { return nil }
            return w.ownerName.isEmpty ? "another window" : w.ownerName
        }
        return nil
    }

    private static func liveWindowStack() -> [WindowStackItem] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [WindowStackItem] = []
        out.reserveCapacity(info.count)
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            // Only normal application windows (layer 0) can occlude app clicks; system Dock/Menu Bar layers (20-25) sit full-screen above all apps.
            if layer != 0 { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
            out.append(WindowStackItem(ownerPID: pid, ownerName: owner, bounds: rect, alpha: alpha))
        }
        return out
    }

    private static func cancellableSleep(milliseconds: Int, check: () -> Bool) -> Bool {
        guard milliseconds > 0 else { return !check() }
        let deadline = ProcessInfo.processInfo.systemUptime + Double(milliseconds) / 1000.0
        while true {
            if check() { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return true }
            let chunkUs = useconds_t(min(15_000.0, max(1_000.0, remaining * 1_000_000.0)))
            usleep(chunkUs)
        }
    }

    private static func doubleArg(_ args: [String: Any], _ key: String) -> Double? {
        let raw: Double
        if let d = args[key] as? Double { raw = d }
        else if let i = args[key] as? Int { raw = Double(i) }
        else if let n = args[key] as? NSNumber { raw = n.doubleValue }
        else { return nil }
        return raw.isFinite ? raw : nil
    }

    /// Reads a numeric LLM argument as a bounded `Int` (±1,000,000). Non-finite or non-numeric values return `nil`
    /// so oversized model output can never trap on integer conversion.
    private static func intArg(_ args: [String: Any], _ key: String) -> Int? {
        let raw: Double
        if let i = args[key] as? Int { raw = Double(i) }
        else if let d = args[key] as? Double { raw = d }
        else if let n = args[key] as? NSNumber { raw = n.doubleValue }
        else { return nil }
        guard raw.isFinite else { return nil }
        return Int(min(max(raw.rounded(), -1_000_000), 1_000_000))
    }

    /// Scroll deltas in lines, clamped to `-2000...2000`. `unit: "pixel"` converts at 40 px per line (any nonzero delta
    /// scrolls at least one line). With neither `dx` nor `dy` the default is a 6-line scroll down (`dy = -6`).
    public static func clampedScrollDeltas(_ args: [String: Any]) -> (dx: Int32, dy: Int32) {
        let unit = ((args["unit"] as? String) ?? "line").trimmingCharacters(in: .whitespaces).lowercased()
        let isPixel = unit == "pixel" || unit == "pixels" || unit == "px"

        func lines(_ key: String) -> Int? {
            guard let raw = doubleArg(args, key) else { return nil }
            if isPixel { return scrollLines(fromPixels: min(max(raw, -1e9), 1e9)) }
            return Int(min(max(raw.rounded(), -1_000_000), 1_000_000))
        }

        let givenX = lines("dx")
        let givenY = lines("dy")
        let dx = min(2000, max(-2000, givenX ?? 0))
        let dy = min(2000, max(-2000, givenY ?? (givenX == nil ? -6 : 0)))
        return (Int32(clamping: dx), Int32(clamping: dy))
    }

    /// Pixel delta -> wheel lines at 40 px per line, never rounding a nonzero delta down to zero.
    public static func scrollLines(fromPixels pixels: Double) -> Int {
        guard pixels.isFinite, pixels != 0 else { return 0 }
        let lines = Int((pixels / pixelsPerScrollLine).rounded())
        if lines != 0 { return lines }
        return pixels > 0 ? 1 : -1
    }

    /// Wait duration in milliseconds, clamped to `0...60_000` (default 500).
    public static func clampedWaitMilliseconds(_ args: [String: Any]) -> Int {
        min(60_000, max(0, intArg(args, "ms") ?? 500))
    }

    /// Computes exact Guide / Annotate overlay geometry (`circle` radius, `highlight` w/h, `arrow` from->to).
    public static func resolveGuideOverlay(
        args: [String: Any],
        targetFrame: RectBox?,
        defaultLabel: String
    ) -> (point: CGPoint?, box: RectBox?, label: String, shape: String, fromPoint: CGPoint?) {
        let label = (args["label"] as? String) ?? (args["name"] as? String) ?? defaultLabel
        let shape = ((args["shape"] as? String) ?? "circle").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let x = doubleArg(args, "x")
        let y = doubleArg(args, "y")

        switch shape {
        case "arrow":
            if let x, let y, let x2 = doubleArg(args, "x2"), let y2 = doubleArg(args, "y2") {
                return (CGPoint(x: x2, y: y2), targetFrame, label, "arrow", CGPoint(x: x, y: y))
            }
            if let x, let y {
                return (CGPoint(x: x, y: y), targetFrame, label, "arrow", nil)
            }
            if let tf = targetFrame {
                return (CGPoint(x: tf.centerX, y: tf.centerY), tf, label, "arrow", nil)
            }
            return (nil, nil, label, "arrow", nil)

        case "highlight", "box", "ellipse":
            if let x, let y, let w = doubleArg(args, "w"), let h = doubleArg(args, "h"), w > 0, h > 0 {
                let box = RectBox(x: x, y: y, w: w, h: h)
                return (CGPoint(x: box.centerX, y: box.centerY), box, label, shape, nil)
            }
            if let tf = targetFrame {
                return (CGPoint(x: tf.centerX, y: tf.centerY), tf, label, shape, nil)
            }
            if let x, let y {
                let w = max(24.0, doubleArg(args, "w") ?? 120.0)
                let h = max(24.0, doubleArg(args, "h") ?? 44.0)
                let box = RectBox(x: x - w / 2.0, y: y - h / 2.0, w: w, h: h)
                return (CGPoint(x: x, y: y), box, label, shape, nil)
            }
            return (nil, nil, label, shape, nil)

        case "erase", "clear":
            return (nil, nil, label, shape, nil)

        default:
            let explicitRadius = doubleArg(args, "radius") ?? doubleArg(args, "r")
            if let rRaw = explicitRadius {
                let r = max(12.0, rRaw)
                let cx = x ?? targetFrame?.centerX
                let cy = y ?? targetFrame?.centerY
                if let cx, let cy {
                    let box = RectBox(x: cx - r, y: cy - r, w: r * 2.0, h: r * 2.0)
                    return (CGPoint(x: cx, y: cy), box, label, shape.isEmpty ? "circle" : shape, nil)
                }
            }
            if let tf = targetFrame {
                return (CGPoint(x: tf.centerX, y: tf.centerY), tf, label, shape.isEmpty ? "circle" : shape, nil)
            }
            if let x, let y {
                let r = max(12.0, explicitRadius ?? 28.0)
                let box = RectBox(x: x - r, y: y - r, w: r * 2.0, h: r * 2.0)
                return (CGPoint(x: x, y: y), box, label, shape.isEmpty ? "circle" : shape, nil)
            }
            return (nil, nil, label, shape.isEmpty ? "circle" : shape, nil)
        }
    }

    /// Line-ending and NBSP differences between what was typed and what an app reports must not read as a mismatch.
    static func normalizeReadbackText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func evaluateReadback(expected: String, actual: String?) -> ReadbackOutcome {
        let needle = normalizeReadbackText(expected)
        guard !needle.isEmpty else { return .skipped }
        guard let raw = actual else { return .unavailable }
        let actualTrimmed = normalizeReadbackText(AXInspector.stripEmptyBlockSentinel(raw))
        guard !actualTrimmed.isEmpty else { return .unavailable }
        if actualTrimmed.localizedCaseInsensitiveContains(needle) {
            return .matched(raw)
        }
        // A long field value can be cut short; only a substantial visible part of the text counts as a match,
        // so a few dropped characters never read as success.
        if actualTrimmed.count >= 200, needle.localizedCaseInsensitiveContains(actualTrimmed) {
            return .matched(raw)
        }
        return .mismatched(raw)
    }

    /// Compares two AX samples around a typing action. Works when the value itself cannot be read (Apple Notes,
    /// rich web editors) but the character count or caret still moves.
    public static func assessLanding(
        expected: String,
        before: AXTextMetrics,
        after: AXTextMetrics,
        replacesAll: Bool
    ) -> TextLanding {
        let expectedLength = expected.utf16.count
        guard expectedLength > 0, let countBefore = before.characterCount, let countAfter = after.characterCount else {
            return .unknown
        }
        let newlineSlack = expected.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } + 1
        if replacesAll {
            if abs(countAfter - expectedLength) <= newlineSlack {
                return countAfter != countBefore ? .countMatched : .unknown
            }
            return countAfter == countBefore ? .unchanged : .unknown
        }
        let needed = max(1, Int(Double(expectedLength) * 0.9))
        // Typing over a selection first removes the selected characters.
        let grew = (countAfter - countBefore) + (before.selectionLength ?? 0)
        if grew >= needed { return .countMatched }
        if let caretBefore = before.caretLocation, let caretAfter = after.caretLocation {
            if caretAfter - caretBefore >= needed { return .countMatched }
            if countAfter == countBefore && caretAfter == caretBefore { return .unchanged }
            return .unknown
        }
        return countAfter == countBefore ? .unchanged : .unknown
    }

    /// Strict frame-hash binding is reserved for explicit Confirm Pill approvals; the dispatch marks those with
    /// `confirmed`, `confirm_approved` or a non-empty `confirm_id` in its args.
    public static func requiresStrictFrameBinding(args: [String: Any]) -> Bool {
        if (args["confirmed"] as? Bool) == true || (args["confirm_approved"] as? Bool) == true { return true }
        if let id = args["confirm_id"] as? String, !id.isEmpty { return true }
        return false
    }

    /// Guards against acting after the screen moved on. Returns a block reason, or `nil` to proceed.
    /// - Confirm Pill approvals: the live frame hash must equal the approved one exactly.
    /// - Everything else: only the app identity matters, so clock ticks, title changes and page updates never block.
    private static func frameBindingBlockReason(
        expected: String?,
        args: [String: Any],
        snapshot: LiveSnapshot,
        mode: OxMode
    ) -> String? {
        guard let expected, !expected.isEmpty else { return nil }
        let targetPID: pid_t? = snapshot.pid > 0 ? snapshot.pid : nil

        if requiresStrictFrameBinding(args: args) {
            let fresh = AXInspector.captureFrontApp(targetPID: targetPID)
            if fresh.secureFieldHeld {
                return "Blocked: secure password field became active before dispatch"
            }
            if fresh.frameHash != expected {
                return "Blocked TOCTOU: screen frame changed before dispatch"
            }
            return nil
        }

        if IsSecureEventInputEnabled() || (AXInspector.isAccessibilityTrusted(prompt: false) && AXInspector.isSecureInputActive()) {
            return "Blocked: secure password field became active before dispatch"
        }
        guard let pid = targetPID else { return nil }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return "Blocked: target app quit before dispatch"
        }
        // Drive mode acts on whatever is frontmost, so the target must still be the frontmost app (or OxEarth itself).
        if mode == .drive, let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != pid, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return "Blocked: frontmost app changed before dispatch"
        }
        return nil
    }

    public static func execute(
        command: String,
        args: [String: Any],
        mode: OxMode,
        snapshot: LiveSnapshot,
        targetFrame: RectBox?,
        expectedFrameHash: String?,
        isCancelled cancelCheck: (() -> Bool)? = nil,
        onOverlay: @escaping (_ point: CGPoint?, _ box: RectBox?, _ label: String, _ shape: String?, _ fromPoint: CGPoint?) -> Void
    ) -> (ok: Bool, detail: String, verifiedValue: String?) {
        let checkCancelled: () -> Bool = {
            NativeExecutor.isCancelled || (cancelCheck?() ?? false)
        }

        // Safety cleanup (`release_input`) MUST always execute even during cancellation or frame drift.
        if command == "release_input" {
            let targetPID = resolveTargetPID(snapshot: snapshot)
            let releaseCtx = ExecContext(
                mode: mode, targetPID: targetPID, physicalRequested: true, browserHIDFallback: false
            )
            let r = handleHoldOrRelease(args: args, isHold: false, ctx: releaseCtx)
            return (r.0, r.1, nil)
        }

        if checkCancelled() {
            return (false, "Cancelled by user", nil)
        }

        // Re-verify the screen binding synchronously right before acting (strict only for Confirm Pill approvals).
        if let reason = frameBindingBlockReason(expected: expectedFrameHash, args: args, snapshot: snapshot, mode: mode) {
            return (false, reason, nil)
        }

        let targetPID = resolveTargetPID(snapshot: snapshot)
        let targetApp = targetPID > 0 ? NSRunningApplication(processIdentifier: targetPID) : nil
        let browserHID = requiresPhysicalHIDForCanvasOrBrowser(
            bundleID: targetApp?.bundleIdentifier ?? snapshot.bundleID,
            appName: targetApp?.localizedName ?? snapshot.frontApp
        )
        let ctx = ExecContext(
            mode: mode,
            targetPID: targetPID,
            physicalRequested: physicalCursorRequested(args),
            browserHIDFallback: browserHID
        )

        // Guide mode NEVER clicks or types — only draws visual annotations!
        if mode == .guide {
            let overlay = resolveGuideOverlay(args: args, targetFrame: targetFrame, defaultLabel: command)
            onOverlay(overlay.point, overlay.box, overlay.label, overlay.shape, overlay.fromPoint)
            return (true, "Guide annotation shown: \(overlay.label)", nil)
        }

        // Dry-run mode previews the target and posts zero OS input
        if mode == .dryRun {
            let preview = "Preview: \(command)"
            let pt = targetFrame.map { CGPoint(x: $0.centerX, y: $0.centerY) }
            onOverlay(pt, targetFrame, preview, "highlight", nil)
            return (true, preview, nil)
        }

        switch command {
        case "open_app":
            let appName = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !appName.isEmpty else { return (false, "Missing app name", nil) }
            let r = openMacApp(appName, checkCancelled: checkCancelled)
            return (r.0, r.1, nil)

        case "open_chrome":
            let profileDir = (args["profile_dir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let profileQuery = (args["profile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let r = openChrome(profileDir: profileDir, profileQuery: profileQuery, urlString: rawURL, checkCancelled: checkCancelled)
            return (r.0, r.1, nil)

        case "open_folder":
            let rawPath = (args["path"] as? String) ?? "~"
            let r = openConfinedFolder(rawPath)
            return (r.0, r.1, nil)

        case "open_url":
            let raw = (args["url"] as? String) ?? ""
            var preferredApp = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let profileDir = (args["profile_dir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let profileQuery = (args["profile"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Sticky browser: if no explicit browser app was specified, stay in the browser already active on screen
            // instead of jumping to a different macOS default browser (e.g. Chrome -> Firefox bounce loop).
            if preferredApp.isEmpty && profileDir.isEmpty && profileQuery.isEmpty {
                let candidateBundle = (targetApp?.bundleIdentifier ?? snapshot.bundleID).lowercased()
                let candidateName = targetApp?.localizedName ?? snapshot.frontApp
                if Self.isWebBrowser(bundleID: candidateBundle, appName: candidateName) {
                    preferredApp = !candidateBundle.isEmpty ? candidateBundle : candidateName
                }
            }
            if preferredApp.lowercased().contains("chrome") || !profileDir.isEmpty || !profileQuery.isEmpty {
                let r = openChrome(profileDir: profileDir, profileQuery: profileQuery, urlString: raw, checkCancelled: checkCancelled)
                return (r.0, r.1, nil)
            }
            let r = openSafeExternalURL(raw, preferredApp: preferredApp)
            return (r.0, r.1, nil)

        case "ax_press", "ax_focus":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            let liveSnap = snapshot.elements.isEmpty ? AXInspector.captureFrontApp() : snapshot
            guard let (el, box) = AXInspector.resolveElement(
                elementId: args["element_id"] as? String,
                role: args["role"] as? String,
                name: args["name"] as? String,
                in: liveSnap
            ) else {
                if let tf = targetFrame {
                    let pt = CGPoint(x: tf.centerX, y: tf.centerY)
                    if AXInspector.isSecureElementAt(point: pt) {
                        return (false, "Blocked click on AXSecureTextField", nil)
                    }
                    onOverlay(pt, tf, command, "point", nil)
                    let r = performClick(at: pt, kind: "click", element: nil, ctx: ctx)
                    return (r.0, r.1, nil)
                }
                return (false, "Accessibility element not found", nil)
            }
            if AXInspector.isSecureField(el) {
                return (false, "Refused action on AXSecureTextField", nil)
            }
            if let b = box ?? targetFrame {
                onOverlay(CGPoint(x: b.centerX, y: b.centerY), b, command, "highlight", nil)
            }
            let err: AXError = (command == "ax_focus")
                ? AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                : AXUIElementPerformAction(el, kAXPressAction as CFString)
            if err == .success {
                return (true, "AX \(command) succeeded", nil)
            }
            if let b = box ?? targetFrame {
                let pt = CGPoint(x: b.centerX, y: b.centerY)
                if AXInspector.isSecureElementAt(point: pt) {
                    return (false, "Blocked fallback click on AXSecureTextField", nil)
                }
                let r = performClick(at: pt, kind: "click", element: nil, ctx: ctx, tryAccessibilityFirst: false)
                return (r.0, r.1, nil)
            }
            return (false, "AX \(command) error \(err.rawValue)", nil)

        case "ax_fill":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            let text = (args["text"] as? String) ?? ""
            let pressEnter = (args["submit"] as? Bool) ?? false
            let liveSnap = snapshot.elements.isEmpty ? AXInspector.captureFrontApp() : snapshot
            guard let (el, box) = AXInspector.resolveElement(
                elementId: args["element_id"] as? String,
                role: args["role"] as? String,
                name: args["name"] as? String,
                in: liveSnap
            ) else {
                if let tf = targetFrame {
                    return fallbackClickAndType(
                        box: tf,
                        text: text,
                        selectAllFirst: false,
                        pressEnter: pressEnter,
                        ctx: ctx,
                        checkCancelled: checkCancelled,
                        onOverlay: onOverlay
                    )
                }
                return (false, "Accessibility input not found", nil)
            }
            if AXInspector.isSecureField(el) {
                return (false, "Refused automated write into AXSecureTextField", nil)
            }
            if let b = box ?? targetFrame {
                onOverlay(CGPoint(x: b.centerX, y: b.centerY), b, "ax_fill", "highlight", nil)
            }
            _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            // Sample the field BEFORE writing so the readback can tell whether text really landed.
            let evidence = TypingEvidence(element: el, before: AXInspector.textMetrics(of: el), replacesAll: true)
            let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFTypeRef)
            if err == .success {
                let normalized = normalizeNewlines(text)
                let verdict = awaitReadback(expected: normalized, evidence: evidence, checkCancelled: checkCancelled)
                switch verdict {
                case .mismatch, .unchanged:
                    // Some rich inputs report success without changing anything; type it for real instead.
                    break
                default:
                    return finalizeTyped(
                        verdict: verdict,
                        baseDetail: "AX filled (\(text.count) chars)",
                        pressEnter: pressEnter,
                        ctx: ctx,
                        checkCancelled: checkCancelled
                    )
                }
            }
            // Fallback for Chrome Omnibox / Gemini contenteditable rich inputs: click center + type + readback verify!
            if let b = box ?? targetFrame {
                return fallbackClickAndType(
                    box: b,
                    text: text,
                    selectAllFirst: true,
                    pressEnter: pressEnter,
                    ctx: ctx,
                    checkCancelled: checkCancelled,
                    onOverlay: onOverlay
                )
            }
            return (false, "AX fill error \(err.rawValue)", nil)

        case "scroll":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            let (dx, dy) = clampedScrollDeltas(args)
            let point = resolveScrollTarget(args: args, targetFrame: targetFrame, ctx: ctx)
            onOverlay(point, targetFrame, "scroll", "point", nil)
            let r = postScroll(dx: dx, dy: dy, at: point, ctx: ctx)
            return (r.0, r.1, nil)

        case "press_key":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure password input is active", nil)
            }
            let combo = (args["combo"] as? String) ?? (args["key"] as? String) ?? ""
            let r = pressKey(combo, ctx: ctx)
            return (r.0, r.1, nil)

        case "click", "double_click", "right_click":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure password input is active", nil)
            }
            var loc: CGPoint
            var clickElement: AXUIElement?
            let hasElementHint = !((args["element_id"] as? String) ?? "").isEmpty
            if hasElementHint || (doubleArg(args, "x") == nil && targetFrame == nil),
               let (el, box) = AXInspector.resolveElement(
                   elementId: args["element_id"] as? String,
                   role: args["role"] as? String,
                   name: args["name"] as? String,
                   in: snapshot
               ) {
                clickElement = el
                if let b = box {
                    loc = CGPoint(x: b.centerX, y: b.centerY)
                } else if let tf = targetFrame {
                    loc = CGPoint(x: tf.centerX, y: tf.centerY)
                } else if let f = AXInspector.frame(of: el) {
                    loc = CGPoint(x: f.midX, y: f.midY)
                } else {
                    return (false, "Target element has no on-screen frame", nil)
                }
            } else if let x = doubleArg(args, "x"), let y = doubleArg(args, "y") {
                loc = CGPoint(x: x, y: y)
            } else if let tf = targetFrame {
                loc = CGPoint(x: tf.centerX, y: tf.centerY)
            } else if (args["at_cursor"] as? Bool) == true {
                let mouse = NSEvent.mouseLocation
                let screenH = NSScreen.screens.first?.frame.height ?? 900
                loc = CGPoint(x: mouse.x, y: screenH - mouse.y)
            } else {
                return (false, "Missing click coordinates or matching target element", nil)
            }
            if let el = clickElement, AXInspector.isSecureField(el) {
                return (false, "Blocked click on AXSecureTextField", nil)
            }
            if AXInspector.isSecureElementAt(point: loc) {
                return (false, "Blocked click on AXSecureTextField", nil)
            }
            onOverlay(loc, targetFrame, command, "point", nil)
            let r = performClick(at: loc, kind: command, element: clickElement, ctx: ctx, skipSecurePointCheck: true)
            return (r.0, r.1, nil)

        case "move":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            guard let x = doubleArg(args, "x"), let y = doubleArg(args, "y") else {
                return (false, "Missing move coordinates", nil)
            }
            let loc = CGPoint(x: x, y: y)
            guard isNearAnyDisplay(loc) else {
                return (false, "Move point (\(Int(loc.x)), \(Int(loc.y))) is outside every display", nil)
            }
            onOverlay(loc, nil, "move", "point", nil)
            let r = postMove(to: loc, ctx: ctx)
            return (r.0, r.1, nil)

        case "drag":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            guard let x1 = doubleArg(args, "x"), let y1 = doubleArg(args, "y"),
                  let x2 = doubleArg(args, "x2"), let y2 = doubleArg(args, "y2") else {
                return (false, "Missing drag coordinates", nil)
            }
            let start = CGPoint(x: x1, y: y1)
            let end = CGPoint(x: x2, y: y2)
            onOverlay(end, nil, "drag", "arrow", start)
            let r = postDragPath([start, end], ctx: ctx, checkCancelled: checkCancelled)
            return (r.0, r.1, nil)

        case "stroke":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            guard let rawPoints = args["points"] as? [[String: Any]], rawPoints.count >= 2 else {
                return (false, "Missing stroke points (need at least 2)", nil)
            }
            var points: [CGPoint] = []
            points.reserveCapacity(min(rawPoints.count, 120))
            for raw in rawPoints.prefix(120) {
                guard let px = doubleArg(raw, "x"), let py = doubleArg(raw, "y") else {
                    return (false, "Invalid stroke point coordinates", nil)
                }
                points.append(CGPoint(x: px, y: py))
            }
            onOverlay(points.last, nil, "stroke", "point", points.first)
            let r = postDragPath(points, ctx: ctx, checkCancelled: checkCancelled)
            return (r.0, r.1, nil)

        case "hold_input":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure input is active", nil)
            }
            let r = handleHoldOrRelease(args: args, isHold: true, ctx: ctx)
            return (r.0, r.1, nil)

        case "release_input":
            let r = handleHoldOrRelease(args: args, isHold: false, ctx: ctx)
            return (r.0, r.1, nil)

        case "type_text":
            guard AXInspector.isAccessibilityTrusted(prompt: false) else {
                return (false, "Accessibility permission required — grant it in System Settings > Privacy & Security > Accessibility", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked typing into secure password field", nil)
            }
            let text = normalizeNewlines((args["text"] as? String) ?? "")
            let pressEnter = (args["submit"] as? Bool) ?? false

            // An explicit target element gets focus first, without touching the pointer.
            var targetElement: AXUIElement?
            if let eid = args["element_id"] as? String, !eid.isEmpty,
               let (el, _) = AXInspector.resolveElement(elementId: eid, role: args["role"] as? String, name: args["name"] as? String, in: snapshot),
               !AXInspector.isSecureField(el) {
                _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                targetElement = el
            }
            let evidence = captureEvidence(element: targetElement, ctx: ctx, replacesAll: false)
            let res = typeText(text, ctx: ctx, evidence: evidence, checkCancelled: checkCancelled)
            guard res.0 else {
                return (false, res.1, nil)
            }
            return finalizeTypedReadbackAndSubmit(
                baseDetail: res.1,
                expected: text,
                evidence: evidence,
                pressEnter: pressEnter,
                ctx: ctx,
                checkCancelled: checkCancelled
            )

        case "wait":
            let ms = clampedWaitMilliseconds(args)
            guard cancellableSleep(milliseconds: ms, check: checkCancelled) else {
                return (false, "Cancelled during wait", nil)
            }
            return (true, "Waited \(ms) ms", nil)

        case "annotate":
            let overlay = resolveGuideOverlay(args: args, targetFrame: targetFrame, defaultLabel: "")
            onOverlay(overlay.point, overlay.box, overlay.label, overlay.shape, overlay.fromPoint)
            return (true, "Annotated: \(overlay.label)", nil)

        default:
            return (false, "Unsupported command: \(command)", nil)
        }
    }

    private static func fallbackClickAndType(
        box: RectBox,
        text: String,
        selectAllFirst: Bool,
        pressEnter: Bool,
        ctx: ExecContext,
        checkCancelled: () -> Bool,
        onOverlay: @escaping (_ point: CGPoint?, _ box: RectBox?, _ label: String, _ shape: String?, _ fromPoint: CGPoint?) -> Void
    ) -> (ok: Bool, detail: String, verifiedValue: String?) {
        let pt = CGPoint(x: box.centerX, y: box.centerY)
        if AXInspector.isSecureElementAt(point: pt) {
            return (false, "Blocked fallback click on AXSecureTextField", nil)
        }
        onOverlay(pt, box, "fill", "highlight", nil)
        let clickRes = performClick(at: pt, kind: "click", element: nil, ctx: ctx)
        guard clickRes.0 else { return (false, clickRes.1, nil) }

        // Poll for focus to land (up to 180 ms) instead of sleeping blind.
        guard waitForFocus(near: pt, ctx: ctx, timeoutMs: 180, checkCancelled: checkCancelled) else {
            return (false, "Cancelled after fallback click", nil)
        }
        // Re-verify secure input synchronously AFTER click + wait to eliminate focus-shift TOCTOU!
        guard !AXInspector.isSecureInputActive() else {
            return (false, "Blocked: secure password field gained focus after click", nil)
        }

        if selectAllFirst {
            let selRes = pressKey("cmd+a", ctx: ctx)
            guard selRes.0 else { return (false, selRes.1, nil) }
            guard waitForSelection(ctx: ctx, timeoutMs: 80, checkCancelled: checkCancelled) else {
                return (false, "Cancelled before typing", nil)
            }
            guard !AXInspector.isSecureInputActive() else {
                return (false, "Blocked: secure password field became active before typing", nil)
            }
        }

        let evidence = captureEvidence(element: nil, ctx: ctx, replacesAll: selectAllFirst)
        let normalized = normalizeNewlines(text)
        let typed = typeText(normalized, ctx: ctx, evidence: evidence, checkCancelled: checkCancelled)
        guard typed.0 else {
            return (false, typed.1, nil)
        }
        return finalizeTypedReadbackAndSubmit(
            baseDetail: typed.1,
            expected: normalized,
            evidence: evidence,
            pressEnter: pressEnter,
            ctx: ctx,
            checkCancelled: checkCancelled
        )
    }

    // MARK: Typing verification

    /// Everything known about the target field before text was sent, so the readback can prove (or disprove) it landed.
    private struct TypingEvidence {
        let element: AXUIElement?
        let before: AXTextMetrics
        /// `true` when the action replaces the whole field (`ax_fill`, select-all + type).
        let replacesAll: Bool
    }

    private enum TypedVerdict {
        /// The text (or its character count) was seen in the field.
        case verified(value: String, note: String)
        /// The field is readable and does not contain the text.
        case mismatch(String)
        /// Count and caret are readable and did not move: nothing landed.
        case unchanged
        /// The app exposes nothing to check against.
        case unavailable
        case skipped
    }

    private static func captureEvidence(element: AXUIElement?, ctx: ExecContext, replacesAll: Bool) -> TypingEvidence {
        let scopedPID: pid_t? = (ctx.routesInBackground && ctx.targetPID > 0) ? ctx.targetPID : nil
        let focused = element
            ?? AXInspector.focusedElement(pid: scopedPID)
            ?? (ctx.targetPID > 0 ? AXInspector.focusedElement(pid: ctx.targetPID) : nil)
        guard let el = focused, !AXInspector.isSecureField(el) else {
            return TypingEvidence(element: nil, before: AXTextMetrics(), replacesAll: replacesAll)
        }
        return TypingEvidence(element: el, before: AXInspector.textMetrics(of: el), replacesAll: replacesAll)
    }

    /// Up to ~180 ms of polling for focus to settle on a text input (or on an element under the click point).
    /// Returns `false` only when cancelled.
    private static func waitForFocus(near point: CGPoint, ctx: ExecContext, timeoutMs: Int, checkCancelled: () -> Bool) -> Bool {
        let scopedPID: pid_t? = (ctx.routesInBackground && ctx.targetPID > 0) ? ctx.targetPID : nil
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
        while true {
            if checkCancelled() { return false }
            if IsSecureEventInputEnabled() { return true }
            if let el = AXInspector.focusedElement(pid: scopedPID) {
                let role = AXInspector.role(of: el)
                if SecureFieldMask.isTextInputRole(role) { return true }
                if role != "AXWindow", role != "AXApplication", role != "AXWebArea",
                   let frame = AXInspector.frame(of: el), frame.insetBy(dx: -2, dy: -2).contains(point) {
                    return true
                }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return true }
            if !cancellableSleep(milliseconds: 10, check: checkCancelled) { return false }
        }
    }

    /// Waits briefly for Select All to register: a non-empty selection, or an empty field that has nothing to select.
    private static func waitForSelection(ctx: ExecContext, timeoutMs: Int, checkCancelled: () -> Bool) -> Bool {
        let scopedPID: pid_t? = (ctx.routesInBackground && ctx.targetPID > 0) ? ctx.targetPID : nil
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
        while true {
            if checkCancelled() { return false }
            if let el = AXInspector.focusedElement(pid: scopedPID) {
                let m = AXInspector.textMetrics(of: el)
                if (m.selectionLength ?? 0) > 0 || m.characterCount == 0 { return true }
                // Selection cannot be observed at all: nothing to wait for.
                if m.selectionLength == nil && m.characterCount == nil { return true }
            } else {
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return true }
            if !cancellableSleep(milliseconds: 10, check: checkCancelled) { return false }
        }
    }

    private static func valueContains(_ value: String?, _ expected: String) -> Bool {
        guard let value else { return false }
        if case .matched = evaluateReadback(expected: expected, actual: value) { return true }
        return false
    }

    /// A readable window of the field around the typed text, bounded for the protocol.
    private static func snippet(_ actual: String, around expected: String) -> String {
        let limit = 240
        guard actual.count > limit else { return actual }
        let needle = String(normalizeReadbackText(expected).prefix(40))
        if !needle.isEmpty, let range = actual.range(of: needle, options: .caseInsensitive) {
            return String(actual[range.lowerBound...].prefix(limit))
        }
        return String(actual.prefix(limit))
    }

    /// Polls the field for up to ~200 ms. Returns as soon as the text (or its character count) is seen; otherwise decides
    /// honestly between a real mismatch, "nothing changed" and "cannot tell".
    private static func awaitReadback(expected: String, evidence: TypingEvidence, checkCancelled: () -> Bool) -> TypedVerdict {
        guard case .unavailable = evaluateReadback(expected: expected, actual: nil) else { return .skipped }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        var lastOutcome: ReadbackOutcome = .unavailable
        var lastLanding: TextLanding = .unknown

        repeat {
            guard cancellableSleep(milliseconds: 20, check: checkCancelled) else { return .unavailable }
            let after = evidence.element.map { AXInspector.textMetrics(of: $0) } ?? AXTextMetrics()
            // Legacy path: apps that hide the value on the element but expose it on the focused field.
            let actual = after.value ?? AXInspector.readFocusedValue(maxLength: 50_000)
            let outcome = evaluateReadback(expected: expected, actual: actual)
            let landing = assessLanding(expected: expected, before: evidence.before, after: after, replacesAll: evidence.replacesAll)
            lastOutcome = outcome
            lastLanding = landing

            if case .matched(let raw) = outcome {
                // Text that was already in the field proves nothing unless the field also changed (or was fully replaced).
                let alreadyThere = !evidence.replacesAll && landing == .unchanged && valueContains(evidence.before.value, expected)
                if !alreadyThere {
                    return .verified(value: snippet(raw, around: expected), note: "")
                }
            }
            if landing == .countMatched {
                var valueContradicts = false
                if case .mismatched = outcome { valueContradicts = true }
                if !valueContradicts {
                    let delta = (after.characterCount ?? 0) - (evidence.before.characterCount ?? 0)
                    return .verified(value: "\(delta >= 0 ? "+" : "")\(delta) chars", note: " (character count changed by \(delta))")
                }
            }
        } while ProcessInfo.processInfo.systemUptime < deadline

        if case .mismatched(let actual) = lastOutcome {
            if let beforeVal = evidence.before.value,
               let el = evidence.element, isInsideWebArea(el),
               hasMeaningfulWebEditorOverlap(expected: expected, actual: actual, before: beforeVal) {
                // Report `.unavailable` instead of returning a truncated/reformatted snippet that breaks
                // strict substring readback checks, while confirming the editor updated safely.
                return .verified(value: expected, note: " (web editor updated)")
            }
            return .mismatch(snippet(actual, around: expected))
        }
        if lastLanding == .unchanged {
            return .unchanged
        }
        return .unavailable
    }

    /// Presses Return after typing. Returns a failure detail, or `nil` when submit went out.
    private static func submitReturn(ctx: ExecContext, checkCancelled: () -> Bool) -> String? {
        guard cancellableSleep(milliseconds: 50, check: checkCancelled) else { return "Cancelled before submit" }
        guard !AXInspector.isSecureInputActive() else { return "Blocked submit: secure password input became active" }
        _ = pressKey("return", ctx: ctx)
        return nil
    }

    private static func finalizeTyped(
        verdict: TypedVerdict,
        baseDetail: String,
        pressEnter: Bool,
        ctx: ExecContext,
        checkCancelled: () -> Bool
    ) -> (ok: Bool, detail: String, verifiedValue: String?) {
        if checkCancelled() {
            return (false, "Cancelled during readback", nil)
        }
        switch verdict {
        case .mismatch(let actual):
            // NEVER press Enter if readback clearly mismatches expected text!
            return (false, "Readback mismatch — text did not land", actual)

        case .unchanged:
            // Honest failure: the field did not change, so nothing is verified and Enter is never pressed.
            if pressEnter {
                return (false, "\(baseDetail) · text may not have landed (field unchanged) — submit skipped", nil)
            }
            return (true, "\(baseDetail) · field unchanged, text may not have landed", nil)

        case .verified(let value, let note):
            if pressEnter, let failure = submitReturn(ctx: ctx, checkCancelled: checkCancelled) {
                return (false, failure, value)
            }
            return (true, "\(baseDetail) · verified\(note)", value)

        case .unavailable:
            if pressEnter, let failure = submitReturn(ctx: ctx, checkCancelled: checkCancelled) {
                return (false, failure, nil)
            }
            return (true, "\(baseDetail) · readback unavailable", nil)

        case .skipped:
            if pressEnter, let failure = submitReturn(ctx: ctx, checkCancelled: checkCancelled) {
                return (false, failure, nil)
            }
            return (true, baseDetail, nil)
        }
    }

    private static func finalizeTypedReadbackAndSubmit(
        baseDetail: String,
        expected: String,
        evidence: TypingEvidence,
        pressEnter: Bool,
        ctx: ExecContext,
        checkCancelled: () -> Bool
    ) -> (ok: Bool, detail: String, verifiedValue: String?) {
        if checkCancelled() {
            return (false, "Cancelled before readback", nil)
        }
        let verdict = awaitReadback(expected: expected, evidence: evidence, checkCancelled: checkCancelled)
        return finalizeTyped(verdict: verdict, baseDetail: baseDetail, pressEnter: pressEnter, ctx: ctx, checkCancelled: checkCancelled)
    }

    private static func openConfinedFolder(_ rawPath: String) -> (Bool, String) {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let rawURL = URL(fileURLWithPath: expanded)
        guard let vals = try? rawURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isPackageKey]) else {
            return (false, "Folder not found: \(rawPath)")
        }
        guard vals.isSymbolicLink != true else {
            return (false, "Refused symlink folder path: \(rawPath)")
        }
        guard vals.isDirectory == true, vals.isPackage != true else {
            return (false, "Refused non-folder or package path: \(rawPath)")
        }
        let canonical = rawURL.standardizedFileURL.resolvingSymlinksInPath().path
        let allowedRoots = ["~/Downloads", "~/Desktop", "~/Documents", "~", "/Applications"]
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path }
        let confined = allowedRoots.contains { root in
            canonical == root || canonical.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        guard confined else {
            return (false, "Folder path outside allowed roots: \(rawPath)")
        }
        guard let finderURL = resolveTrustedAppURL("com.apple.finder") else {
            return (false, "Finder not found")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: canonical)], withApplicationAt: finderURL, configuration: cfg, completionHandler: nil)
        return (true, "Opened folder \(rawPath)")
    }

    private static func isBlockedIPv4(_ addr: in_addr) -> Bool {
        let ip = UInt32(bigEndian: addr.s_addr)
        let b0 = UInt8((ip >> 24) & 0xFF)
        let b1 = UInt8((ip >> 16) & 0xFF)
        if b0 == 0 { return true }                         // 0.0.0.0/8
        if b0 == 10 { return true }                        // 10.0.0.0/8
        if b0 == 100 && (b1 & 0xC0) == 64 { return true }  // 100.64.0.0/10 (CGNAT)
        if b0 == 127 { return true }                       // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return true }          // 169.254.0.0/16 (link-local / IMDS)
        if b0 == 172 && (b1 & 0xF0) == 16 { return true }  // 172.16.0.0/12
        if b0 == 192 && b1 == 168 { return true }          // 192.168.0.0/16
        if b0 >= 224 { return true }                       // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return false
    }

    private static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        let bytes: [UInt8] = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return true }

        let prefix12Zero = bytes[0..<12].allSatisfy { $0 == 0 }
        let prefix10Zero = bytes[0..<10].allSatisfy { $0 == 0 }

        // :: (unspecified), ::1 (loopback), and deprecated ::/96 IPv4-compatible
        if prefix12Zero { return true }
        // fc00::/7 (Unique Local Address fc00:: - fdff::)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF { return true }
        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        if prefix10Zero && bytes[10] == 0xFF && bytes[11] == 0xFF { return true }
        // ::ffff:0:0:0/96 (IPv4-translated)
        if bytes[0..<8].allSatisfy({ $0 == 0 }) && bytes[8] == 0xFF && bytes[9] == 0xFF && bytes[10] == 0 && bytes[11] == 0 {
            return true
        }
        // 2002::/16 (6to4)
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return true }
        // 2001::/32 (Teredo: 2001:0000::/32)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00 { return true }
        // 64:ff9b::/96 (Well-known NAT64) and 64:ff9b:1::/48 (Local-use NAT64)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B {
            if bytes[4..<12].allSatisfy({ $0 == 0 }) { return true }
            if bytes[4] == 0x00 && bytes[5] == 0x01 { return true }
        }
        return false
    }

    private static func isAllNumericOrHexHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return true }
        for lbl in labels {
            if lbl.isEmpty { return true }
            let s = String(lbl)
            let isDec = s.allSatisfy { $0 >= "0" && $0 <= "9" }
            let isHex = (s.hasPrefix("0x") || s.hasPrefix("0X"))
                && s.count > 2
                && s.dropFirst(2).allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F") }
            if !isDec && !isHex {
                return false
            }
        }
        return true
    }

    public static func validateExternalURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let rawHost = url.host,
              !rawHost.isEmpty else {
            return nil
        }

        // Reject IPv6 zone IDs and control/whitespace characters in host
        if rawHost.contains("%") || rawHost.contains(where: { $0.isWhitespace }) {
            return nil
        }

        let hadBrackets = rawHost.hasPrefix("[") || rawHost.hasSuffix("]")
        var host = rawHost.lowercased()
        if hadBrackets {
            guard host.hasPrefix("[") && host.hasSuffix("]") else { return nil }
            host = String(host.dropFirst().dropLast())
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return nil }

        if host == "localhost" || host.hasSuffix(".localhost") || host == "ip6-localhost" || host == "ip6-loopback" {
            return nil
        }

        // 1. IPv6 parsing via inet_pton(AF_INET6)
        if hadBrackets || host.contains(":") {
            var addr6 = in6_addr()
            guard host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else {
                return nil
            }
            return isBlockedIPv6(addr6) ? nil : url
        }

        // 2. Canonical IPv4 parsing via inet_pton(AF_INET) + strict canonical roundtrip check
        //    (rejects octal/leading-zero tricks like 0177.0.0.1 that Darwin inet_pton treats as decimal 177.0.0.1
        //     while browsers/getaddrinfo interpret as octal 127.0.0.1!).
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr4, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            let canonical = String(cString: buf)
            guard canonical == host else {
                return nil
            }
            return isBlockedIPv4(addr4) ? nil : url
        }

        // 3. Reject non-canonical shorthand numeric / octal / hex / integer IPv4 hosts (e.g. 127.1, 2130706433, 0x7f000001, 0177.0.0.1)
        var legacy4 = in_addr()
        if host.withCString({ inet_aton($0, &legacy4) }) == 1 {
            return nil
        }
        if isAllNumericOrHexHost(host) {
            return nil
        }

        return url
    }

    private static func openSafeExternalURL(_ raw: String, preferredApp: String = "") -> (Bool, String) {
        guard let url = validateExternalURL(raw) else {
            return (false, "Blocked unsafe or malformed URL: \(raw)")
        }
        if !preferredApp.isEmpty, let appURL = resolveTrustedAppURL(preferredApp) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            let sem = DispatchSemaphore(value: 0)
            var launchErr: Error?
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, err in
                launchErr = err
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 4.0)
            if let err = launchErr {
                return (false, "Could not open URL in \(preferredApp): \(err.localizedDescription)")
            }
            return (true, "Opened \(raw) in \(preferredApp)")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? (true, "Opened \(raw)") : (false, "Could not open \(raw)")
    }

    /// Validates a Chrome `--profile-directory` value (`Default`, `Profile <digits>`, or a discovered Local State directory).
    public static func isValidChromeProfileDir(_ rawDir: String, discoveredProfiles: [ChromeProfileInfo]? = nil) -> Bool {
        let dir = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty,
              !dir.hasPrefix("-"),
              !dir.contains("/"),
              !dir.contains("\\"),
              !dir.contains(".."),
              !dir.contains("\0"),
              !dir.contains("\n"),
              !dir.contains("\r") else {
            return false
        }
        if dir == "Default" { return true }
        if dir.hasPrefix("Profile ") {
            let suffix = dir.dropFirst("Profile ".count)
            if !suffix.isEmpty && suffix.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
                return true
            }
        }
        let known = discoveredProfiles ?? AXInspector.discoverChromeProfiles()
        return known.contains(where: { $0.directory == dir })
    }

    /// Resolve Chrome profile directory dynamically via `AXInspector.discoverChromeProfiles()` (never hardcoded!).
    private static func resolveChromeProfileDirectory(matching query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        let profiles = AXInspector.discoverChromeProfiles()
        // 1. Exact directory / email / name / gaia match first
        for p in profiles {
            let fields = [p.directory, p.email, p.gaiaName, p.name].map { $0.lowercased() }
            if fields.contains(where: { !$0.isEmpty && $0 == q }) {
                return p.directory
            }
        }
        // 2. Substring match
        for p in profiles {
            let fields = [p.directory, p.email, p.gaiaName, p.name].map { $0.lowercased() }
            if fields.contains(where: { !$0.isEmpty && $0.contains(q) }) {
                return p.directory
            }
        }
        return nil
    }

    private static func openChrome(
        profileDir: String,
        profileQuery: String,
        urlString: String,
        checkCancelled: () -> Bool
    ) -> (Bool, String) {
        guard let chromeURL = resolveTrustedAppURL("com.google.Chrome")
            ?? resolveTrustedAppURL("Google Chrome") else {
            return (false, "Google Chrome is not installed")
        }

        var validatedURL: URL? = nil
        if !urlString.isEmpty {
            guard let okURL = validateExternalURL(urlString) else {
                return (false, "Blocked unsafe URL for Chrome: \(urlString)")
            }
            validatedURL = okURL
        }

        var cliArgs: [String] = []
        var matchedProfileDir: String? = nil
        if !profileDir.isEmpty {
            guard isValidChromeProfileDir(profileDir) else {
                return (false, "Invalid Chrome profile_dir: '\(profileDir)'")
            }
            matchedProfileDir = profileDir
            cliArgs.append("--profile-directory=\(profileDir)")
        } else if !profileQuery.isEmpty {
            if isValidChromeProfileDir(profileQuery) {
                matchedProfileDir = profileQuery
            } else {
                matchedProfileDir = resolveChromeProfileDirectory(matching: profileQuery)
            }
            guard let dir = matchedProfileDir else {
                return (false, "Chrome profile matching '\(profileQuery)' not found in Local State")
            }
            cliArgs.append("--profile-directory=\(dir)")
        }
        if let u = validatedURL {
            cliArgs.append(u.absoluteString)
        }

        // Passing --profile-directory to Chrome's native binary cleanly activates that exact profile window!
        let chromeBin = chromeURL.appendingPathComponent("Contents/MacOS/Google Chrome")
        if !cliArgs.isEmpty && FileManager.default.isExecutableFile(atPath: chromeBin.path) {
            let proc = Process()
            proc.executableURL = chromeBin
            proc.arguments = cliArgs
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return (false, "Failed to launch Google Chrome: \(error.localizedDescription)")
            }
            waitForFrontApp(bundleID: "com.google.Chrome", timeoutSec: 2.5, checkCancelled: checkCancelled)
            let desc = matchedProfileDir.map { "Chrome (\($0))" } ?? "Google Chrome"
            return (true, validatedURL != nil ? "Opened \(validatedURL!.absoluteString) in \(desc)" : "Opened \(desc)")
        }

        return launchAndAwait(appURL: chromeURL, label: "Google Chrome", checkCancelled: checkCancelled)
    }

    private static let wellKnownBundleIDs: [String: String] = [
        "safari": "com.apple.Safari",
        "google chrome": "com.google.Chrome",
        "chrome": "com.google.Chrome",
        "microsoft edge": "com.microsoft.edgemac",
        "edge": "com.microsoft.edgemac",
        "brave": "com.brave.Browser",
        "brave browser": "com.brave.Browser",
        "arc": "company.thebrowser.Browser",
        "firefox": "org.mozilla.firefox",
        "finder": "com.apple.finder",
        "system settings": "com.apple.systempreferences",
        "settings": "com.apple.systempreferences",
        "system preferences": "com.apple.systempreferences",
        "notes": "com.apple.Notes",
        "mail": "com.apple.mail",
        "messages": "com.apple.MobileSMS",
        "calendar": "com.apple.iCal",
        "calculator": "com.apple.calculator",
        "music": "com.apple.Music",
        "photos": "com.apple.Photos",
        "preview": "com.apple.Preview",
        "reminders": "com.apple.reminders",
        "maps": "com.apple.Maps",
        "terminal": "com.apple.Terminal",
        "iterm": "com.googlecode.iterm2",
        "iterm2": "com.googlecode.iterm2",
        "activity monitor": "com.apple.ActivityMonitor",
        "facetime": "com.apple.FaceTime",
        "podcasts": "com.apple.podcasts",
        "books": "com.apple.iBooksX",
        "contacts": "com.apple.AddressBook",
        "clock": "com.apple.clock",
        "weather": "com.apple.weather",
        "shortcuts": "com.apple.shortcuts",
        "textedit": "com.apple.TextEdit",
        "app store": "com.apple.AppStore",
        "freeform": "com.apple.freeform",
        "voice memos": "com.apple.VoiceMemos",
        "visual studio code": "com.microsoft.VSCode",
        "vs code": "com.microsoft.VSCode",
        "vscode": "com.microsoft.VSCode",
        "cursor": "com.todesktop.230313mzl4w4u92",
        "slack": "com.tinyspeck.slackmacgap",
        "spotify": "com.spotify.client",
        "discord": "com.hnc.Discord",
        "zoom": "us.zoom.xos",
        "whatsapp": "net.whatsapp.WhatsApp",
        "notion": "notion.id",
        "figma": "com.figma.Desktop",
        "linear": "com.linear",
    ]

    private static let trustedAppRoots: [String] = [
        "/Applications",
        "/System/Applications",
        "/System/Cryptexes/App/System/Applications",
        "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
        "/System/Library/CoreServices",
        "/opt/homebrew/Caskroom",
        (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
    ].map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }

    private static func isValidTrustedAppBundle(_ rawURL: URL) -> URL? {
        let resolvedURL = rawURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonPath = resolvedURL.path
        guard canonPath.lowercased().hasSuffix(".app") else { return nil }
        guard trustedAppRoots.contains(where: { canonPath == $0 || canonPath.hasPrefix($0 + "/") }) else { return nil }
        guard FileManager.default.fileExists(atPath: resolvedURL.appendingPathComponent("Contents/Info.plist").path) else {
            return nil
        }
        return resolvedURL
    }

    public static func resolveTrustedAppURL(_ rawName: String) -> URL? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("-") else { return nil }
        let appName = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
        let low = appName.lowercased()

        // 1. Direct reverse-DNS bundle ID support (e.g. "com.apple.Safari") — ALWAYS validated against trustedAppRoots!
        if trimmed.contains("."), !trimmed.contains(" "),
           let byDirectBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed),
           let valid = isValidTrustedAppBundle(byDirectBundle) {
            return valid
        }

        // 2. Resolve via macOS LaunchServices bundle ID map — ALWAYS validated against trustedAppRoots!
        if let bid = wellKnownBundleIDs[low],
           let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid),
           let valid = isValidTrustedAppBundle(byBundle) {
            return valid
        }

        // 3. Scan all standard macOS Applications directories (including Cryptexes & CoreServices!)
        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Cryptexes/App/System/Applications",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
            "/System/Library/CoreServices",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]

        let normalizedTarget = low.replacingOccurrences(of: " ", with: "")
        var fuzzyCandidate: URL? = nil
        for dir in searchDirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.lowercased().hasSuffix(".app") {
                let rawURL = URL(fileURLWithPath: (dir as NSString).appendingPathComponent(item))
                let stem = String(item.dropLast(4)).lowercased()
                if stem == low, let valid = isValidTrustedAppBundle(rawURL) {
                    return valid
                }
                if fuzzyCandidate == nil && stem.replacingOccurrences(of: " ", with: "") == normalizedTarget,
                   let valid = isValidTrustedAppBundle(rawURL) {
                    fuzzyCandidate = valid
                }
            }
        }
        if let fuzzy = fuzzyCandidate {
            return fuzzy
        }

        // 4. Spotlight `mdfind` fallback (strictly sanitized query + validated against trustedAppRoots!)
        if let spotlight = spotlightResolveApp(appName) {
            return spotlight
        }
        return nil
    }

    private static func spotlightResolveApp(_ appName: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-+"))
        let cleaned = String(appName.unicodeScalars.filter { allowed.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 64 else { return nil }
        let escaped = cleaned.replacingOccurrences(of: "'", with: "")
        let query = "kMDItemContentTypeTree == 'com.apple.application-bundle' && (kMDItemDisplayName == '\(escaped)'cd || kMDItemFSName == '\(escaped).app'cd)"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        proc.arguments = [query]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let candidate = URL(fileURLWithPath: String(line).trimmingCharacters(in: .whitespacesAndNewlines))
            if let valid = isValidTrustedAppBundle(candidate) {
                return valid
            }
        }
        return nil
    }

    private static func launchAndAwait(appURL: URL, label: String, checkCancelled: () -> Bool) -> (Bool, String) {
        if checkCancelled() {
            return (false, "Cancelled before opening \(label)")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let sem = DispatchSemaphore(value: 0)
        var launchedApp: NSRunningApplication?
        var launchErr: Error?
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, err in
            launchedApp = app
            launchErr = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        if let err = launchErr {
            return (false, "Failed to open \(label): \(err.localizedDescription)")
        }
        if let bid = launchedApp?.bundleIdentifier {
            waitForFrontApp(bundleID: bid, timeoutSec: 2.2, checkCancelled: checkCancelled)
        } else {
            _ = cancellableSleep(milliseconds: 350, check: checkCancelled)
        }
        return (true, "Opened \(label)")
    }

    private static func waitForFrontApp(bundleID: String, timeoutSec: Double, checkCancelled: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if checkCancelled() { return }
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier == bundleID {
                let snap = AXInspector.captureFrontApp(targetPID: front.processIdentifier)
                if !snap.elements.isEmpty || !snap.windowTitle.isEmpty {
                    return
                }
            }
            if !cancellableSleep(milliseconds: 100, check: checkCancelled) {
                return
            }
        }
    }

    private static func openMacApp(_ rawName: String, checkCancelled: () -> Bool) -> (Bool, String) {
        guard let appURL = resolveTrustedAppURL(rawName) else {
            return (false, "App not found in macOS Applications: \(rawName)")
        }
        let label = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return launchAndAwait(appURL: appURL, label: label, checkCancelled: checkCancelled)
    }

    // MARK: Input routing (background vs. drive)

    /// Per-action routing: `.background` delivers input straight to the target process and never moves the user's cursor;
    /// only `.drive` (or an explicit `physical` request) uses the real HID pipeline.
    private struct ExecContext {
        let mode: OxMode
        let targetPID: pid_t
        let physicalRequested: Bool
        let browserHIDFallback: Bool

        var routesInBackground: Bool { mode == .background && !physicalRequested && !browserHIDFallback }
        var restoreCursorAfterHID: Bool { mode == .background && !physicalRequested && browserHIDFallback }
    }

    private static let webBrowserBundleSubstrings: [String] = [
        "com.google.chrome",
        "org.chromium.chromium",
        "org.mozilla.firefox",
        "com.apple.safari",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "company.thebrowser.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "com.kagi.kagimacos",
    ]

    private static let webBrowserNameSubstrings: [String] = [
        "google chrome",
        "firefox",
        "safari",
        "microsoft edge",
        "brave",
        "opera",
        "vivaldi",
        "orion",
    ]

    /// True only for real web browsers (used for sticky-browser URL opening; excludes canvas apps like Freeform/Figma).
    public static func isWebBrowser(bundleID: String?, appName: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty,
           webBrowserBundleSubstrings.contains(where: { bid.contains($0) }) {
            return true
        }
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty,
           (name == "arc" || webBrowserNameSubstrings.contains(where: { name == $0 || name.contains($0) })) {
            return true
        }
        return false
    }

    private static let hidBrowserBundleSubstrings: [String] = [
        "com.google.chrome",
        "org.chromium.chromium",
        "org.mozilla.firefox",
        "com.apple.safari",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "company.thebrowser.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "com.kagi.kagimacos",
        "com.figma.desktop",
        "com.apple.freeform",
    ]

    /// Confirms that a rich web editor (CodeMirror/Ace/Monaco) genuinely received the pasted text rather than
    /// suffering an unrelated 1-character change: `actual` must differ from `before` AND share at least 50% of
    /// non-trivial tokens (or a >=12-char normalized prefix) with `expected`.
    public static func hasMeaningfulWebEditorOverlap(expected: String, actual: String, before: String) -> Bool {
        guard actual != before else { return false }
        let expNorm = normalizeReadbackText(expected).trimmingCharacters(in: .whitespacesAndNewlines)
        let actNorm = normalizeReadbackText(actual).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expNorm.isEmpty, !actNorm.isEmpty else { return false }
        let tokens = expNorm.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init).filter { $0.count >= 2 }
        if tokens.isEmpty {
            return actNorm.contains(expNorm)
        }
        let matched = tokens.filter { actNorm.contains($0) }.count
        return Double(matched) / Double(tokens.count) >= 0.5
    }

    private static let hidBrowserNameSubstrings: [String] = [
        "google chrome",
        "firefox",
        "safari",
        "microsoft edge",
        "brave",
        "freeform",
        "figma",
        "opera",
        "vivaldi",
        "orion",
    ]

    /// Multi-process browsers and canvas apps on macOS drop `CGEvent.postToPid` clicks, drags, and pastes.
    /// Native AppKit apps (Notes, Finder, TextEdit, Archive Utility, FixtureApp) stay on pure zero-cursor `postToPid`.
    public static func requiresPhysicalHIDForCanvasOrBrowser(bundleID: String?, appName: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty,
           hidBrowserBundleSubstrings.contains(where: { bid.contains($0) }) {
            return true
        }
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty,
           (name == "arc" || hidBrowserNameSubstrings.contains(where: { name == $0 || name.contains($0) })) {
            return true
        }
        return false
    }

    /// Interpolates a polyline into smooth drag coordinates spaced ~`stepDistance` pt apart (capped at `maxEvents`).
    public static func interpolatePath(
        _ points: [CGPoint],
        stepDistance: CGFloat = 12.0,
        maxEvents: Int = 160
    ) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        let stride = max(2.0, stepDistance)
        let cap = max(2, maxEvents)
        var raw: [CGPoint] = [points[0]]
        for idx in 1..<points.count {
            let a = points[idx - 1]
            let b = points[idx]
            let dist = hypot(b.x - a.x, b.y - a.y)
            let segments = max(1, Int(ceil(dist / stride)))
            for s in 1...segments {
                let t = CGFloat(s) / CGFloat(segments)
                raw.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        guard raw.count > cap else { return raw }
        var sampled: [CGPoint] = []
        sampled.reserveCapacity(cap)
        let denom = Double(cap - 1)
        for i in 0..<cap {
            let pos = Int(round(Double(i) / denom * Double(raw.count - 1)))
            sampled.append(raw[min(raw.count - 1, max(0, pos))])
        }
        return sampled
    }

    private static func ensureTargetActiveForHID(_ ctx: ExecContext) {
        guard ctx.targetPID > 0 else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ctx.targetPID { return }
        guard let app = NSRunningApplication(processIdentifier: ctx.targetPID), !app.isTerminated else { return }
        _ = app.activate(options: [])
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        while ProcessInfo.processInfo.systemUptime < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == ctx.targetPID { break }
            usleep(8_000)
        }
    }

    private static func restoreCursorIfNeeded(_ saved: CGPoint?, ctx: ExecContext) {
        guard ctx.restoreCursorAfterHID, let saved else { return }
        CGWarpMouseCursorPosition(saved)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Fields carrying the window under the pointer for events posted straight to a process.
    private static let windowUnderPointerField = CGEventField(rawValue: 91)
    private static let windowHandlingEventField = CGEventField(rawValue: 92)

    private static func physicalCursorRequested(_ args: [String: Any]) -> Bool {
        (args["physical"] as? Bool) == true || (args["move_cursor"] as? Bool) == true || (args["real_cursor"] as? Bool) == true
    }

    /// The app an action is aimed at: the app of the snapshot the plan was made from, else the frontmost non-OxEarth app.
    private static func resolveTargetPID(snapshot: LiveSnapshot) -> pid_t {
        let own = ProcessInfo.processInfo.processIdentifier
        if snapshot.pid > 0, snapshot.pid != own,
           let app = NSRunningApplication(processIdentifier: snapshot.pid), !app.isTerminated {
            return snapshot.pid
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own {
            return front.processIdentifier
        }
        return 0
    }

    private static func stampWindow(_ event: CGEvent, window: WindowInfo) {
        let number = Int64(window.number)
        if let field = windowUnderPointerField { event.setIntegerValueField(field, value: number) }
        if let field = windowHandlingEventField { event.setIntegerValueField(field, value: number) }
    }

    /// Clicks may land up to 2 pt outside a display edge (rounding); anything further is not on a screen at all.
    private static func isNearAnyDisplay(_ point: CGPoint) -> Bool {
        let displays = Displays.active()
        guard !displays.isEmpty else { return true }
        return displays.contains { $0.bounds.insetBy(dx: -2, dy: -2).contains(point) }
    }

    private static func performClick(
        at point: CGPoint,
        kind: String,
        element: AXUIElement?,
        ctx: ExecContext,
        tryAccessibilityFirst: Bool = true,
        skipSecurePointCheck: Bool = false
    ) -> (Bool, String) {
        if !skipSecurePointCheck && AXInspector.isSecureElementAt(point: point) {
            return (false, "Blocked click on AXSecureTextField")
        }
        guard isNearAnyDisplay(point) else {
            return (false, "Click point (\(Int(point.x)), \(Int(point.y))) is outside every display")
        }
        if tryAccessibilityFirst && ctx.mode == .background && !ctx.physicalRequested {
            let pid: pid_t? = ctx.targetPID > 0 ? ctx.targetPID : nil
            if let target = element ?? AXInspector.element(at: point, pid: pid) {
                if AXInspector.isSecureField(target) {
                    return (false, "Blocked click on AXSecureTextField")
                }
                if let detail = performAccessibilityClick(kind: kind, on: target) {
                    return (true, detail)
                }
            }
        }
        guard ctx.routesInBackground else {
            return postPhysicalClick(at: point, kind: kind, ctx: ctx)
        }
        return postClickToProcess(at: point, kind: kind, ctx: ctx)
    }

    /// Roles where `AXPress` / `AXOpen` / `AXShowMenu` genuinely triggers a discrete control.
    /// Containers like `AXWebArea`, `AXGroup`, `AXScrollArea`, `<canvas>`, and rich web editors
    /// (Excalidraw, CodeMirror, Ace, Monaco) return `.success` on `AXPress` while doing NOTHING —
    /// so coordinate clicks on them MUST fall through to real `(x, y)` mouse events!
    private static let axClickableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton",
        "AXTab", "AXPopUpButton", "AXDisclosureTriangle", "AXMenuButton",
        "AXMenuBarItem", "AXToolbarButton", "AXRow", "AXCell",
    ]

    /// The accessibility equivalent of a click, or `nil` when a real `(x, y)` mouse click is required.
    private static func performAccessibilityClick(kind: String, on element: AXUIElement) -> String? {
        let role = AXInspector.role(of: element)
        guard axClickableRoles.contains(role) else { return nil }
        switch kind {
        case "right_click":
            return AXInspector.performAction(kAXShowMenuAction, on: element) ? "AX show-menu (cursor untouched)" : nil
        case "double_click":
            return AXInspector.performAction("AXOpen", on: element) ? "AX open (cursor untouched)" : nil
        default:
            if AXInspector.performAction(kAXPressAction, on: element) { return "AX press (cursor untouched)" }
            return nil
        }
    }

    /// Background click: events go to the window's process through `postToPid`, tagged with the window number, so the
    /// real cursor stays exactly where the user left it.
    private static func postClickToProcess(at point: CGPoint, kind: String, ctx: ExecContext) -> (Bool, String) {
        let tracker = InjectedInputTracker.shared
        let preferred: pid_t? = ctx.targetPID > 0 ? ctx.targetPID : nil
        guard let window = WindowLocator.window(at: point, preferredPID: preferred) else {
            return (false, "No on-screen window at (\(Int(point.x)), \(Int(point.y))) to receive a background click")
        }
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }
        let isRight = kind == "right_click"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = isRight ? .right : .left
        let clicks = kind == "double_click" ? 2 : 1

        var sequence: [CGEvent] = []
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button) {
            sequence.append(move)
        }
        for i in 1...clicks {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
                return (false, "Failed to build mouse CGEvent")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            sequence.append(down)
            sequence.append(up)
        }

        tracker.markInjecting()
        defer { tracker.finishInjecting() }
        for event in sequence {
            tracker.tag(event)
            stampWindow(event, window: window)
            event.postToPid(window.ownerPID)
            usleep(5_000)
        }
        return (true, "Posted \(kind) to pid \(window.ownerPID) (cursor untouched)")
    }

    /// Drive mode (or browser/canvas HID fallback): posts real HID events through `cghidEventTap`.
    /// When invoked as a browser fallback in `.background` mode, saves and restores the user's cursor immediately.
    private static func postPhysicalClick(at point: CGPoint, kind: String, ctx: ExecContext) -> (Bool, String) {
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }
        let isRight = kind == "right_click"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = isRight ? .right : .left
        let clicks = kind == "double_click" ? 2 : 1

        ensureTargetActiveForHID(ctx)
        if ctx.mode == .drive, ctx.targetPID > 0,
           let blocker = findOccludingWindow(
               at: point,
               targetPID: ctx.targetPID,
               ownPID: ProcessInfo.processInfo.processIdentifier,
               stack: liveWindowStack()
           ) {
            return (false, "off_target_window: click at (\(Int(point.x)), \(Int(point.y))) is blocked by another app's window (\(blocker))")
        }
        let savedCursor = ctx.restoreCursorAfterHID ? CGEvent(source: nil)?.location : nil
        let heldFlags = activeHeldModifierFlags()

        tracker.markInjecting()
        defer {
            restoreCursorIfNeeded(savedCursor, ctx: ctx)
            tracker.finishInjecting()
        }

        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button) {
            if !heldFlags.isEmpty { move.flags = heldFlags }
            tracker.tag(move)
            move.post(tap: .cghidEventTap)
            usleep(6_000)
        }
        for i in 1...clicks {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
                return (false, "Failed to build mouse CGEvent")
            }
            if !heldFlags.isEmpty {
                down.flags = heldFlags
                up.flags = heldFlags
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            tracker.tag(down)
            tracker.tag(up)
            down.post(tap: .cghidEventTap)
            usleep(4_000)
            up.post(tap: .cghidEventTap)
            if i < clicks { usleep(10_000) }
        }
        // Let canvas text editors (e.g. Excalidraw) finish mounting their <textarea> right after a double-click.
        if kind == "double_click" && ctx.browserHIDFallback {
            usleep(35_000)
        }
        return (true, ctx.restoreCursorAfterHID ? "Posted \(kind) (browser HID)" : "Posted \(kind)")
    }

    private static let holdableKeyCodes: [String: UInt16] = [
        "shift": 56,
        "cmd": 55,
        "alt": 58,
        "ctrl": 59,
        "space": 49,
    ]

    private static func handleHoldOrRelease(args: [String: Any], isHold: Bool, ctx: ExecContext) -> (Bool, String) {
        let target = ((args["target"] as? String) ?? "").lowercased()
        if !isHold && target == "all" {
            releaseAllHeld()
            return (true, "Released all held inputs")
        }
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }
        ensureTargetActiveForHID(ctx)
        tracker.markInjecting()
        defer { tracker.finishInjecting() }

        if target == "mouse" {
            let btn = ((args["button"] as? String) ?? "left").lowercased()
            let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) = {
                switch btn {
                case "right": return (.rightMouseDown, .rightMouseUp, .right)
                case "middle": return (.otherMouseDown, .otherMouseUp, .center)
                default: return (.leftMouseDown, .leftMouseUp, .left)
                }
            }()
            let pt = CGEvent(source: nil)?.location ?? .zero
            let evType = isHold ? downType : upType
            guard let ev = CGEvent(mouseEventSource: source, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) else {
                return (false, "Failed to create mouse \(isHold ? "down" : "up") event")
            }
            let heldFlags = activeHeldModifierFlags()
            if !heldFlags.isEmpty { ev.flags = heldFlags }
            tracker.tag(ev)
            ev.post(tap: .cghidEventTap)
            heldState.withLock { state in
                if isHold { state.mouseButtons[btn] = pt } else { state.mouseButtons.removeValue(forKey: btn) }
            }
            return (true, "\(isHold ? "Held" : "Released") mouse \(btn)")
        }

        if target == "key", let key = (args["key"] as? String)?.lowercased(), let code = holdableKeyCodes[key] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: isHold) else {
                return (false, "Failed to create key \(isHold ? "down" : "up") event")
            }
            tracker.tag(ev)
            ev.post(tap: .cghidEventTap)
            heldState.withLock { state in
                if isHold { state.keys[key] = code } else { state.keys.removeValue(forKey: key) }
            }
            return (true, "\(isHold ? "Held" : "Released") \(key)")
        }
        return (false, "Unsupported hold/release target: \(target)")
    }

    private static func postMove(to point: CGPoint, ctx: ExecContext) -> (Bool, String) {
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource(),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return (false, "Failed to create move CGEvent")
        }
        tracker.markInjecting()
        defer { tracker.finishInjecting() }
        tracker.tag(move)
        if ctx.routesInBackground {
            let preferred: pid_t? = ctx.targetPID > 0 ? ctx.targetPID : nil
            guard let window = WindowLocator.window(at: point, preferredPID: preferred) else {
                return (false, "No on-screen window at (\(Int(point.x)), \(Int(point.y)))")
            }
            stampWindow(move, window: window)
            move.postToPid(window.ownerPID)
            return (true, "Moved to (\(Int(point.x)), \(Int(point.y))) in pid \(window.ownerPID)")
        }
        ensureTargetActiveForHID(ctx)
        move.post(tap: .cghidEventTap)
        return (true, "Moved to (\(Int(point.x)), \(Int(point.y)))")
    }

    /// Smoothly drags along a 2+ point path via HID (`drag` and `stroke`), always releasing the mouse button in `defer`.
    private static func postDragPath(
        _ points: [CGPoint],
        ctx: ExecContext,
        checkCancelled: () -> Bool
    ) -> (Bool, String) {
        guard points.count >= 2 else {
            return (false, "Drag path requires at least 2 points")
        }
        for pt in points {
            guard isNearAnyDisplay(pt) else {
                return (false, "Drag point (\(Int(pt.x)), \(Int(pt.y))) is outside every display")
            }
        }
        if AXInspector.isSecureElementAt(point: points[0]) {
            return (false, "Blocked drag starting on AXSecureTextField")
        }

        let path = interpolatePath(points)
        guard let first = path.first, let last = path.last else {
            return (false, "Empty drag path")
        }

        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }

        ensureTargetActiveForHID(ctx)
        let savedCursor = ctx.restoreCursorAfterHID ? CGEvent(source: nil)?.location : nil
        let heldFlags = activeHeldModifierFlags()

        tracker.markInjecting()
        var mouseDown = false
        var currentPoint = first
        defer {
            if mouseDown,
               let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: currentPoint, mouseButton: .left) {
                if !heldFlags.isEmpty { up.flags = heldFlags }
                tracker.tag(up)
                up.post(tap: .cghidEventTap)
            }
            restoreCursorIfNeeded(savedCursor, ctx: ctx)
            tracker.finishInjecting()
        }

        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: first, mouseButton: .left) {
            if !heldFlags.isEmpty { move.flags = heldFlags }
            tracker.tag(move)
            move.post(tap: .cghidEventTap)
            usleep(4_000)
        }
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: first, mouseButton: .left) else {
            return (false, "Failed to create mouseDown CGEvent")
        }
        if !heldFlags.isEmpty { down.flags = heldFlags }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        tracker.tag(down)
        down.post(tap: .cghidEventTap)
        mouseDown = true
        usleep(6_000)

        for pt in path.dropFirst() {
            if checkCancelled() {
                return (false, "Cancelled during stroke")
            }
            if IsSecureEventInputEnabled() {
                return (false, "Blocked stroke: secure input became active")
            }
            guard let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) else {
                return (false, "Failed to create mouseDragged CGEvent")
            }
            if !heldFlags.isEmpty { drag.flags = heldFlags }
            tracker.tag(drag)
            drag.post(tap: .cghidEventTap)
            currentPoint = pt
            usleep(1_500)
        }

        guard let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: last, mouseButton: .left) else {
            return (false, "Failed to create mouseUp CGEvent")
        }
        if !heldFlags.isEmpty { up.flags = heldFlags }
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        tracker.tag(up)
        up.post(tap: .cghidEventTap)
        mouseDown = false
        usleep(4_000)
        return (true, "Drew path (\(points.count) vertices, \(path.count) steps)")
    }

    // MARK: Scrolling

    /// Where a scroll lands: explicit `x`/`y`, else the target element's frame, else the center of the target app's main
    /// window, else the main display. The parked mouse position is never used.
    private static func resolveScrollTarget(args: [String: Any], targetFrame: RectBox?, ctx: ExecContext) -> CGPoint {
        if let x = doubleArg(args, "x"), let y = doubleArg(args, "y") {
            return CGPoint(x: x, y: y)
        }
        if let tf = targetFrame {
            return CGPoint(x: tf.centerX, y: tf.centerY)
        }
        if ctx.targetPID > 0, let frame = WindowLocator.mainWindowFrame(pid: ctx.targetPID) {
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        return Displays.mainDisplay()?.center ?? CGPoint(x: 400, y: 300)
    }

    private static func postScroll(dx: Int32, dy: Int32, at point: CGPoint, ctx: ExecContext) -> (Bool, String) {
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource(),
              let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            return (false, "Failed to create scroll CGEvent")
        }
        event.location = point
        tracker.tag(event)
        let label = "Scrolled (dx=\(dx), dy=\(dy)) at (\(Int(point.x)), \(Int(point.y)))"

        tracker.markInjecting()
        defer { tracker.finishInjecting() }

        if ctx.routesInBackground {
            let preferred: pid_t? = ctx.targetPID > 0 ? ctx.targetPID : nil
            guard let window = WindowLocator.window(at: point, preferredPID: preferred) else {
                return (false, "No on-screen window at (\(Int(point.x)), \(Int(point.y))) to scroll")
            }
            stampWindow(event, window: window)
            event.postToPid(window.ownerPID)
            return (true, label + " in pid \(window.ownerPID) (cursor untouched)")
        }

        // Drive mode / browser HID fallback: park cursor on target, scroll, restore if in background mode.
        ensureTargetActiveForHID(ctx)
        let savedCursor = ctx.restoreCursorAfterHID ? CGEvent(source: nil)?.location : nil
        defer { restoreCursorIfNeeded(savedCursor, ctx: ctx) }
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            tracker.tag(move)
            move.post(tap: .cghidEventTap)
            usleep(6_000)
        }
        event.post(tap: .cghidEventTap)
        return (true, label)
    }

    /// Splits text into UTF-16 chunks of at most `maxUnits` code units, never splitting a user-perceived character
    /// (an over-long grapheme such as a huge emoji sequence falls back to splitting on unicode scalars).
    public static func unicodeTypingChunks(_ text: String, maxUnits: Int = 16) -> [[UniChar]] {
        let limit = max(2, maxUnits)
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        func flush() {
            if !current.isEmpty {
                chunks.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        for character in text {
            let units = Array(String(character).utf16)
            if units.count > limit {
                for scalar in character.unicodeScalars {
                    let scalarUnits = Array(String(scalar).utf16)
                    if current.count + scalarUnits.count > limit { flush() }
                    current.append(contentsOf: scalarUnits)
                }
            } else {
                if current.count + units.count > limit { flush() }
                current.append(contentsOf: units)
            }
        }
        flush()
        return chunks
    }

    /// Text that is long or spans lines goes through the clipboard (one paste, no dropped chunks); short single-line text is typed.
    public static func shouldUseClipboardPaste(_ text: String) -> Bool {
        text.count > clipboardPasteThreshold || text.contains("\n")
    }

    /// `\r\n` and `\r` become `\n`, which typing then turns into real Return key presses.
    static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Delivers a keyboard event: straight to the target process in pure background mode, through HID otherwise.
    private static func deliver(_ event: CGEvent, ctx: ExecContext) {
        if ctx.routesInBackground, ctx.targetPID > 0 {
            event.postToPid(ctx.targetPID)
        } else {
            ensureTargetActiveForHID(ctx)
            event.post(tap: .cghidEventTap)
        }
    }

    /// One key press (down + up) with an explicit source. Callers wrap the call in `markInjecting()` / `finishInjecting()`.
    private static func postRawKey(
        keyCode: UInt16,
        modifiers: KeyModifiers,
        source: CGEventSource,
        ctx: ExecContext
    ) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
            return false
        }
        let flags = CGEventFlags(rawValue: modifiers.rawValue)
        down.flags = flags
        up.flags = flags
        let tracker = InjectedInputTracker.shared
        tracker.tag(down)
        tracker.tag(up)
        deliver(down, ctx: ctx)
        usleep(2_000)
        deliver(up, ctx: ctx)
        return true
    }

    /// Types text as Unicode keyboard events (up to 16 UTF-16 code units per `CGEvent`) from a private event source.
    /// Newlines become real Return key presses (virtual key 36) and tabs real Tab presses, never raw control characters
    /// inside a Unicode string. The caller has already evaluated secure-field privacy; the loop only polls the Carbon flag.
    private static func postUnicodeText(_ text: String, ctx: ExecContext, checkCancelled: () -> Bool) -> (Bool, String) {
        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }
        tracker.markInjecting()
        defer { tracker.finishInjecting() }

        let returnKey: UInt16 = 36
        let tabKey: UInt16 = 48

        func typeSegment(_ segment: String) -> (Bool, String)? {
            for var codeUnits in unicodeTypingChunks(segment) {
                if checkCancelled() {
                    return (false, "Cancelled while typing")
                }
                if IsSecureEventInputEnabled() {
                    return (false, "Blocked typing: secure password input became active")
                }
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                    return (false, "Failed to build keyboard CGEvent")
                }
                down.keyboardSetUnicodeString(stringLength: codeUnits.count, unicodeString: &codeUnits)
                up.keyboardSetUnicodeString(stringLength: codeUnits.count, unicodeString: &codeUnits)
                tracker.tag(down)
                tracker.tag(up)
                deliver(down, ctx: ctx)
                deliver(up, ctx: ctx)
                usleep(2_000)
            }
            return nil
        }

        let lines = normalizeNewlines(text).components(separatedBy: "\n")
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 {
                if checkCancelled() { return (false, "Cancelled while typing") }
                guard postRawKey(keyCode: returnKey, modifiers: [], source: source, ctx: ctx) else {
                    return (false, "Failed to build Return key CGEvent")
                }
                usleep(2_000)
            }
            for (tabIndex, piece) in line.components(separatedBy: "\t").enumerated() {
                if tabIndex > 0 {
                    guard postRawKey(keyCode: tabKey, modifiers: [], source: source, ctx: ctx) else {
                        return (false, "Failed to build Tab key CGEvent")
                    }
                    usleep(2_000)
                }
                if let failure = typeSegment(piece) { return failure }
            }
        }
        return (true, "Typed (\(text.count) chars)")
    }

    private enum PasteResult {
        case done(String)
        /// Cancelled or blocked: do not fall back to typing.
        case stop(String)
        /// The clipboard could not be used: type the text instead.
        case unavailable
    }

    /// Smart paste: stages the text on the clipboard, sends layout-aware Cmd+V, and puts the user's clipboard back
    /// 180 ms after the paste so nothing they copied is lost.
    private static func pasteText(_ text: String, ctx: ExecContext, checkCancelled: () -> Bool) -> PasteResult {
        guard let token = ClipboardGuard.stage(text) else { return .unavailable }
        let paste = KeyboardLayout.shared.resolve(combo: "cmd+v")
            ?? KeyboardLayout.ResolvedCombo(keyCode: 9, modifiers: .command, fromLayout: false)

        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            ClipboardGuard.restore(token: token)
            return .unavailable
        }
        tracker.markInjecting()
        let posted = postRawKey(keyCode: paste.keyCode, modifiers: paste.modifiers, source: source, ctx: ctx)
        tracker.finishInjecting()
        ClipboardGuard.scheduleRestore(token: token, after: 0.18)
        guard posted else { return .unavailable }

        guard cancellableSleep(milliseconds: 60, check: checkCancelled) else {
            return .stop("Cancelled while pasting")
        }
        return .done("Pasted (\(text.count) chars)")
    }

    // MARK: Accessibility text insertion (background mode)

    private static func isInsideWebArea(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<12 {
            guard let el = current else { return false }
            if AXInspector.role(of: el) == "AXWebArea" { return true }
            current = AXInspector.parent(of: el)
        }
        return false
    }

    /// Inserts text at the caret through Accessibility: `AXSelectedText` first, then (outside web content) a spliced
    /// `AXValue`. Only reports success when the field's content or character count really changed.
    private static func axInsertText(_ text: String, into element: AXUIElement) -> Bool {
        guard !AXInspector.isSecureField(element), !text.isEmpty else { return false }
        let before = AXInspector.textMetrics(of: element)

        func landed() -> Bool {
            for _ in 0..<4 {
                usleep(15_000)
                let after = AXInspector.textMetrics(of: element)
                if assessLanding(expected: text, before: before, after: after, replacesAll: false) == .countMatched { return true }
                if let value = after.value, value != before.value, valueContains(value, text) { return true }
            }
            return false
        }

        if AXInspector.isAttributeSettable(element, kAXSelectedTextAttribute),
           AXInspector.setAttribute(element, kAXSelectedTextAttribute, value: text as CFString),
           landed() {
            return true
        }

        // Splicing the value would bypass a web page's own input handling, so it is only used for native fields.
        guard AXInspector.isAttributeSettable(element, kAXValueAttribute), !isInsideWebArea(element) else { return false }
        let current = AXInspector.textMetrics(of: element)
        // The first attempt may have landed late; never insert twice.
        if current.characterCount != before.characterCount { return true }
        guard let value = current.value, let count = current.characterCount, count == value.utf16.count else { return false }

        let nsValue = value as NSString
        let location = min(max(current.caretLocation ?? nsValue.length, 0), nsValue.length)
        let length = min(max(current.selectionLength ?? 0, 0), nsValue.length - location)
        let spliced = nsValue.replacingCharacters(in: NSRange(location: location, length: length), with: text)
        guard AXInspector.setAttribute(element, kAXValueAttribute, value: spliced as CFString) else { return false }
        AXInspector.setSelectedRange(element, location: location + (text as NSString).length, length: 0)
        return landed()
    }

    private static func typeText(
        _ text: String,
        ctx: ExecContext,
        evidence: TypingEvidence,
        checkCancelled: () -> Bool
    ) -> (Bool, String) {
        guard !text.isEmpty else { return (true, "Typed (0 chars)") }

        // Privacy is evaluated once for the whole action; every path below relies on it.
        let privacy = SecureFieldMask.evaluateSynchronously()
        if privacy.blocked {
            return (false, "Blocked typing: \(privacy.reason.isEmpty ? "secure password input is active" : privacy.reason)")
        }

        if ctx.routesInBackground, let element = evidence.element, axInsertText(text, into: element) {
            return (true, "AX inserted (\(text.count) chars)")
        }
        if shouldUseClipboardPaste(text) {
            switch pasteText(text, ctx: ctx, checkCancelled: checkCancelled) {
            case .done(let detail): return (true, detail)
            case .stop(let detail): return (false, detail)
            case .unavailable: break
            }
        }
        return postUnicodeText(text, ctx: ctx, checkCancelled: checkCancelled)
    }

    // MARK: Key presses

    /// `press_key`: parses the combo (`cmd+shift+p`, `pgdn`, `cmd-,`), resolves it against the live keyboard layout and posts it.
    private static func pressKey(_ raw: String, ctx: ExecContext) -> (Bool, String) {
        guard let parsed = KeyRegistry.parse(raw) else {
            return (false, "Unknown key combo: \(raw)")
        }
        let resolved = KeyboardLayout.shared.resolve(parsed)

        // Background mode: a plain character goes in through Accessibility when the focused field accepts it.
        if ctx.routesInBackground, let character = parsed.character, resolved.modifiers.isSubset(of: .shift) {
            let shifted = resolved.modifiers.contains(.shift)
            let text: String? = shifted ? (character.isLetter ? String(character).uppercased() : nil) : String(character)
            let scopedPID: pid_t? = ctx.targetPID > 0 ? ctx.targetPID : nil
            if let text, let element = AXInspector.focusedElement(pid: scopedPID),
               SecureFieldMask.isTextInputRole(AXInspector.role(of: element)),
               axInsertText(text, into: element) {
                return (true, "Pressed \(raw) (AX)")
            }
        }

        let tracker = InjectedInputTracker.shared
        guard let source = tracker.makeSource() else {
            return (false, "Failed to create event source")
        }
        tracker.markInjecting()
        defer { tracker.finishInjecting() }
        guard postRawKey(keyCode: resolved.keyCode, modifiers: resolved.modifiers, source: source, ctx: ctx) else {
            return (false, "Failed to build key CGEvent")
        }
        return (true, "Pressed \(raw)")
    }
}

/// Saves the user's clipboard before a paste and restores it afterwards, without racing back-to-back pastes or
/// overwriting something the user copied in the meantime.
enum ClipboardGuard {
    private typealias Entry = (type: NSPasteboard.PasteboardType, data: Data)

    private struct State {
        var original: [[Entry]]?
        var token = 0
        var changeCount = 0
        var exitHookInstalled = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    /// Larger clipboards (big images, file promises) are not copied; those pastes fall back to typing.
    private static let maxSavedBytes = 64 * 1024 * 1024

    static var currentToken: Int { state.withLock { $0.token } }

    private static func capture(_ pasteboard: NSPasteboard) -> [[Entry]]? {
        var total = 0
        var items: [[Entry]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var entries: [Entry] = []
            for type in item.types {
                guard let data = item.data(forType: type) else { continue }
                total += data.count
                if total > maxSavedBytes { return nil }
                entries.append((type, data))
            }
            items.append(entries)
        }
        return items
    }

    /// Puts `text` on the clipboard (flagged transient so clipboard managers ignore it). Returns the new token, or `nil`.
    @discardableResult
    static func stage(_ text: String) -> Int? {
        let pasteboard = NSPasteboard.general
        // A restore may still be pending from the previous paste: keep ITS original, not our own staged text.
        let pending = state.withLock { $0.original }
        guard let original = pending ?? capture(pasteboard) else { return nil }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        guard pasteboard.writeObjects([item]) else {
            write(original, to: pasteboard)
            return nil
        }
        let changeCount = pasteboard.changeCount
        let (token, needsHook) = state.withLock { s -> (Int, Bool) in
            s.original = original
            s.token += 1
            s.changeCount = changeCount
            let hook = !s.exitHookInstalled
            s.exitHookInstalled = true
            return (s.token, hook)
        }
        if needsHook {
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                ClipboardGuard.restore(token: ClipboardGuard.currentToken)
            }
        }
        return token
    }

    static func scheduleRestore(token: Int, after delay: TimeInterval) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
            restore(token: token)
        }
    }

    /// Restores the saved clipboard unless a newer paste owns it or the user copied something else since.
    static func restore(token: Int) {
        let pending = state.withLock { s -> (original: [[Entry]], changeCount: Int)? in
            guard s.token == token, let original = s.original else { return nil }
            s.original = nil
            return (original, s.changeCount)
        }
        guard let pending else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == pending.changeCount else { return }
        write(pending.original, to: pasteboard)
    }

    private static func write(_ items: [[Entry]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.compactMap { entries -> NSPasteboardItem? in
            guard !entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for entry in entries { item.setData(entry.data, forType: entry.type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}
