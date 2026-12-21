import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

public enum PrivacyHoldKind: String, Sendable {
    case none, maskedOnly, missingPermission, secureEventInput, passwordManager, unreadableFocus, hiddenWebPage, authDialog
}

public struct PrivacyDecision: Equatable, Sendable {
    public let blocked: Bool
    public let reason: String
    public let missingPermission: Bool
    public let kind: PrivacyHoldKind
    public let maskRects: [CGRect]

    public init(
        blocked: Bool,
        reason: String,
        missingPermission: Bool = false,
        kind: PrivacyHoldKind? = nil,
        maskRects: [CGRect] = []
    ) {
        self.blocked = blocked
        self.reason = reason
        self.missingPermission = missingPermission || kind == .missingPermission
        self.kind = missingPermission ? .missingPermission :
            (kind ?? (blocked ? .unreadableFocus : (maskRects.isEmpty ? .none : .maskedOnly)))
        self.maskRects = maskRects
    }

    public static let allowed = PrivacyDecision(blocked: false, reason: "")
}

/// Live focus is always checked; only the bounded, supplemental window sweep is cached.
public enum SecureFieldMask {
    private static let axFocusTimeoutSeconds: Float = 0.50
    private static let axWindowTimeoutSeconds: TimeInterval = 0.35
    private static let sweepLimit = 250
    private static let sweepBudget: TimeInterval = 0.035
    private static let sweepCache = SweepCache()
    private static let secureRoles: Set<String> = ["AXSecureTextField", "AXPasswordField"]
    private static let webContainers: Set<String> = ["AXWebArea", "AXGroup", "AXScrollArea", "AXLayoutArea", "AXFrame", "AXUnknown"]

    private static let secureBundleSubstrings: [String] = [
        "com.apple.securityagent",
        "com.apple.authorizationhost",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.1password",
        "com.agilebits",
        "com.bitwarden",
        "com.lastpass",
        "com.dashlane",
        "org.keepassxc",
        "me.proton.pass",
        "ch.protonmail.pass",
        "protonpass",
        "in.sinew.enpass",
        "com.enpass",
    ]

    private static let passwordManagerNames: [String] = [
        "1password",
        "keychain access",
        "bitwarden",
        "keepassxc",
        "lastpass",
        "dashlane",
        "proton pass",
        "enpass",
        "securityagent",
    ]

    private static let browserBundleSubstrings: [String] = [
        "safari",
        "chrome",
        "chromium",
        "firefox",
        "brave",
        "edge",
        "arc",
        "opera",
        "vivaldi",
        "orion",
        "webkit",
        "electron",
        "slack",
        "discord",
        "notion",
        "obsidian",
        "microsoft.vscode",
        "microsoft.teams",
        "figma",
    ]

    private static let sensitiveFocusBundleSubstrings: [String] = [
        "securityagent",
        "authorizationhost",
        "keychain",
        "passwords",
        "1password",
        "agilebits",
        "bitwarden",
        "keepass",
        "lastpass",
        "dashlane",
        "proton",
        "enpass",
        "auth",
        "login",
        "terminal",
        "iterm",
        "warp",
        "ghostty",
        "alacritty",
        "kitty",
    ]

    private static let fieldPasswordKeywords: [String] = [
        "password",
        "passcode",
        "passphrase",
        "pin code",
        "enter pin",
        "security code",
        "cvv",
        "cvc",
        "secret key",
        "api key",
        "private key",
        "one-time code",
        "verification code",
        "two-factor",
        "2fa",
        "otp",
        "master key",
        "unlock vault",
        "card number",
        "credit card",
        "debit card",
        "card expiry",
        "card expiration",
        "one-time-code",
        "cc-number",
        "cc-csc",
        "cc-exp",
    ]

    /// Real macOS authentication dialogs / sheets only. Generic words like "login", "sign in" or "secret" are NOT here:
    /// browser tab titles routinely contain them and must never put capture on hold.
    private static let windowPasswordPromptKeywords: [String] = [
        "authenticate",
        "authentication required",
        "authorization required",
        "security agent",
        "enter your password",
        "enter the password",
        "enter password",
        "keychain password",
        "unlock keychain",
        "unlock vault",
    ]

    /// Only genuine text-entry roles can be a password field; page structure (`AXWebArea`, `AXGroup`, ...) never is.
    private static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXPasswordField",
    ]

    /// Pure helper identifying password managers and macOS auth agents by localized name or bundle ID.
    public static func isPasswordManagerApp(name: String?, bundleID: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if secureBundleSubstrings.contains(where: { bid.contains($0) }) {
                return true
            }
        }
        if let rawName = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawName.isEmpty {
            if rawName == "passwords" || rawName == "apple passwords" || rawName.hasPrefix("passwords ") {
                return true
            }
            if passwordManagerNames.contains(where: { rawName.contains($0) }) {
                return true
            }
        }
        return false
    }

    public static func isBrowserOrAuthApp(name: String?, bundleID: String?) -> Bool {
        if isPasswordManagerApp(name: name, bundleID: bundleID) {
            return true
        }
        let keywords = browserBundleSubstrings + sensitiveFocusBundleSubstrings
        if let bid = bundleID?.lowercased(), !bid.isEmpty,
           keywords.contains(where: { bid.contains($0) }) {
            return true
        }
        if let nm = name?.lowercased(), !nm.isEmpty,
           keywords.contains(where: { nm.contains($0) }) {
            return true
        }
        return false
    }

    public static func matchesWindowPromptKeyword(_ title: String) -> Bool {
        let low = title.lowercased()
        guard !low.isEmpty else { return false }
        return windowPasswordPromptKeywords.contains(where: { low.contains($0) })
    }

    /// Evaluates whether a single `AXUIElement` represents a secure/password field.
    public static func isSecureElement(_ element: AXUIElement) -> Bool {
        isSecureElement(element, role: stringAttr(element, kAXRoleAttribute))
    }

    /// Same as `isSecureElement(_:)` when the caller already fetched the element's role (saves an AX round-trip).
    /// Keyword heuristics only apply to text-input roles, so reading an `AXWebArea` or `AXGroup` is never blocked.
    public static func isSecureElement(_ element: AXUIElement, role: String?) -> Bool {
        isSecureElement(element, role: role, budget: nil)
    }

    private static func isSecureElement(_ element: AXUIElement, role: String?, budget: AXBudget?) -> Bool {
        if role.map(secureRoles.contains) == true { return true }
        if let subrole = stringAttr(element, kAXSubroleAttribute, budget), secureRoles.contains(subrole) { return true }
        guard let role, isTextInputRole(role) else { return false }

        let attrs = [
            kAXRoleDescriptionAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            "AXPlaceholderValue",
            kAXIdentifierAttribute,
            kAXHelpAttribute,
            "AXDOMIdentifier",
            "AXInputType",
            "AXDOMInputType",
            "AXAutocompleteValue",
        ]
        for attr in attrs {
            if matchesPasswordHeuristic(role: role, subrole: nil, label: stringAttr(element, attr, budget)) { return true }
        }

        if let classes = valueAttr(element, "AXDOMClassList", budget) as? [String] {
            for cls in classes {
                let low = cls.lowercased()
                if low.contains("password") || low.contains("passcode") || low.contains("secret-input") {
                    return true
                }
            }
        }
        return false
    }

    /// Pure role gate for the keyword heuristics (unit-testable without live AX).
    public static func isTextInputRole(_ role: String) -> Bool {
        textInputRoles.contains(role)
    }

    /// Pure rule: focus state is only "uncertain" when BOTH the system-wide and the app-level queries failed.
    public static func isFocusQueryUncertain(systemQueryFailed: Bool, appQueryFailed: Bool) -> Bool {
        systemQueryFailed && appQueryFailed
    }

    /// Pure rule for failing closed on an unreadable browser/auth app.
    /// Never holds when focus/role/window was inspected OR when AX confirmed the app has zero open windows.
    public static func shouldHoldUnreadableBrowser(
        isBrowserOrAuth: Bool,
        resolvedFocus: Bool,
        sawReadableRole: Bool,
        hasWindow: Bool,
        confirmedNoWindows: Bool
    ) -> Bool {
        guard isBrowserOrAuth else { return false }
        return !resolvedFocus && !sawReadableRole && !hasWindow && !confirmedNoWindows
    }

    /// Pure heuristic check helper (also directly unit-testable without live AX!).
    public static func matchesPasswordHeuristic(role: String?, subrole: String?, label: String?) -> Bool {
        if let r = role, r == "AXSecureTextField" || r == "AXPasswordField" { return true }
        if let s = subrole, s == "AXSecureTextField" || s == "AXPasswordField" { return true }
        guard let role, isTextInputRole(role), let low = label?.lowercased(), !low.isEmpty else { return false }
        if fieldPasswordKeywords.contains(where: { low.contains($0) }) { return true }
        let identifier = low.filter { $0.isLetter || $0.isNumber }
        return ["cardnumber", "onetimecode", "ccnumber", "cccsc", "cardexpiry", "cardexpiration"].contains(identifier)
    }

    public static func evaluateSynchronously() -> PrivacyDecision {
        if IsSecureEventInputEnabled() {
            return hold(.secureEventInput, "Secure input active")
        }

        guard AXIsProcessTrusted() else {
            return hold(.missingPermission, "Accessibility needed to check for password fields")
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let rawFront = NSWorkspace.shared.frontmostApplication
        // OxEarth's own windows are excluded from ScreenCaptureKit, so when OxEarth is frontmost
        // we inspect the topmost non-OxEarth normal window behind us instead of dropping password masks.
        let front: NSRunningApplication?
        if let rawFront, rawFront.processIdentifier == ownPID {
            front = topmostNonSelfApplication(excluding: ownPID)
        } else {
            front = rawFront
        }
        guard let front else { return .allowed }
        let pid = front.processIdentifier
        let bundleID = front.bundleIdentifier?.lowercased() ?? ""
        if bundleID == "com.apple.securityagent" || bundleID == "com.apple.authorizationhost"
            || front.localizedName?.lowercased() == "securityagent" {
            return hold(.authDialog, "System authentication dialog visible")
        }
        if isPasswordManagerApp(name: front.localizedName, bundleID: front.bundleIdentifier) {
            return hold(.passwordManager, "Password manager visible")
        }

        let name = front.localizedName?.lowercased() ?? ""
        let electronFramework = front.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let browser = browserBundleSubstrings.contains { bundleID.contains($0) || name.contains($0) }
            || (electronFramework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        let app = pid > 0 ? AXUIElementCreateApplication(pid) : nil

        // Query the window FIRST on its own budget so a slow Chromium/Electron focus query never starves it.
        let windowBudget = AXBudget(seconds: axWindowTimeoutSeconds)
        let windowLookup = app.map { resolveWindow(for: $0, budget: windowBudget) }
            ?? WindowLookup(window: nil, confirmedNoWindows: false, apiDisabled: false)
        if windowLookup.apiDisabled {
            return hold(.missingPermission, "Accessibility needed to check for password fields")
        }
        let window = windowLookup.window
        let title = window.flatMap { stringAttr($0, kAXTitleAttribute, windowBudget) }

        // Check auth dialogs immediately while `windowBudget` is still fresh (before slow focus queries).
        if let window, let title, matchesWindowPromptKeyword(title) {
            let authBudget = AXBudget(seconds: 0.15)
            let role = stringAttr(window, kAXRoleAttribute, authBudget)
            let subrole = stringAttr(window, kAXSubroleAttribute, authBudget)
            let modal = (valueAttr(window, kAXModalAttribute, authBudget) as? Bool) == true
            if role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog" || modal {
                return hold(.authDialog, "System authentication dialog visible")
            }
        }

        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, axFocusTimeoutSeconds)
        let sysFocusRes = copyAttr(sys, kAXFocusedUIElementAttribute)
        if sysFocusRes.error == .apiDisabled {
            return hold(.missingPermission, "Accessibility needed to check for password fields")
        }
        let systemFocus = asElement(sysFocusRes.ref)

        let budget = AXBudget(seconds: Double(axFocusTimeoutSeconds))
        let appFocusRes = app.map { copyAttr($0, kAXFocusedUIElementAttribute, budget) }
        if appFocusRes?.error == .apiDisabled {
            return hold(.missingPermission, "Accessibility needed to check for password fields")
        }
        let appFocus = asElement(appFocusRes?.ref)

        var rects: [CGRect] = []
        var resolvedFocus: AXUIElement?
        var inspected: [AXUIElement] = []
        var sawReadableRole = false
        for focus in [systemFocus, appFocus].compactMap({ $0 }) {
            if inspected.contains(where: { CFEqual($0, focus) }) { continue }
            inspected.append(focus)
            let role = stringAttr(focus, kAXRoleAttribute, budget)
            if role != nil { sawReadableRole = true }
            let matchingPID = pid == 0 || processID(of: focus) == pid
            let useWebDescent = role == "AXWebArea" || (matchingPID && browser)
            let found = useWebDescent
                ? resolveWebFocus(focus, role: role, budget: budget)
                : role.map { FocusResult(element: focus, secrets: isSecureElement(focus, role: $0, budget: budget) ? [focus] : []) }
            guard let found else { continue }
            for secret in found.secrets {
                guard let rect = bounds(of: secret, budget: budget) else {
                    return hold(.unreadableFocus, "Sensitive field bounds could not be verified")
                }
                if !rects.contains(rect) { rects.append(rect) }
            }
            if budget.expired && found.secrets.isEmpty && role.map(isTextInputRole) == true {
                return hold(.unreadableFocus, "Sensitive field role could not be verified")
            }
            if matchingPID { resolvedFocus = found.element ?? resolvedFocus }
        }

        // Only fail closed when AX cannot read EITHER focus OR any window on a browser/auth app,
        // and AX did not confirm that the app has zero open windows on this Space.
        let browserOrAuth = browser || isBrowserOrAuthApp(name: front.localizedName, bundleID: front.bundleIdentifier)
        if shouldHoldUnreadableBrowser(
            isBrowserOrAuth: browserOrAuth,
            resolvedFocus: resolvedFocus != nil,
            sawReadableRole: sawReadableRole,
            hasWindow: window != nil,
            confirmedNoWindows: windowLookup.confirmedNoWindows
        ) {
            return hold(.unreadableFocus, "Browser window could not be inspected")
        }

        if let window {
            let sweep: [CGRect]
            if let frame = bounds(of: window, budget: AXBudget(seconds: 0.15)) {
                sweep = sweepCache.rects(pid: pid, window: window, title: title, frame: frame, focus: resolvedFocus) {
                    sweepWindow(window)
                }
            } else {
                sweepCache.invalidate()
                sweep = sweepWindow(window)
            }
            for rect in sweep where !rects.contains(rect) { rects.append(rect) }
        } else {
            sweepCache.invalidate()
        }
        guard !rects.isEmpty else { return .allowed }
        rects.sort { ($0.minX, $0.minY, $0.width, $0.height) < ($1.minX, $1.minY, $1.width, $1.height) }
        return PrivacyDecision(blocked: false, reason: "Sensitive fields masked", kind: .maskedOnly, maskRects: rects)
    }

    private static func topmostNonSelfApplication(excluding ownPID: pid_t) -> NSRunningApplication? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue }
            if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { continue }
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid > 0, pid != ownPID,
                  let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
            return app
        }
        return nil
    }

    private struct WindowLookup {
        let window: AXUIElement?
        let confirmedNoWindows: Bool
        let apiDisabled: Bool
    }

    private static func resolveWindow(for app: AXUIElement, budget: AXBudget) -> WindowLookup {
        let focused = copyAttr(app, kAXFocusedWindowAttribute, budget)
        if focused.error == .apiDisabled {
            return WindowLookup(window: nil, confirmedNoWindows: false, apiDisabled: true)
        }
        if let win = asElement(focused.ref) {
            return WindowLookup(window: win, confirmedNoWindows: false, apiDisabled: false)
        }

        let main = copyAttr(app, kAXMainWindowAttribute, budget)
        if main.error == .apiDisabled {
            return WindowLookup(window: nil, confirmedNoWindows: false, apiDisabled: true)
        }
        if let win = asElement(main.ref) {
            return WindowLookup(window: win, confirmedNoWindows: false, apiDisabled: false)
        }

        let windows = copyAttr(app, kAXWindowsAttribute, budget)
        if windows.error == .apiDisabled {
            return WindowLookup(window: nil, confirmedNoWindows: false, apiDisabled: true)
        }
        if windows.error == .success, let arr = windows.ref as? [AnyObject] {
            if let first = arr.compactMap(asElement).first {
                return WindowLookup(window: first, confirmedNoWindows: false, apiDisabled: false)
            }
            return WindowLookup(window: nil, confirmedNoWindows: true, apiDisabled: false)
        }
        return WindowLookup(window: nil, confirmedNoWindows: false, apiDisabled: false)
    }

    private struct FocusResult {
        let element: AXUIElement?
        let secrets: [AXUIElement]
    }

    private static func resolveWebFocus(_ root: AXUIElement, role: String?, budget: AXBudget) -> FocusResult {
        var secrets: [AXUIElement] = []
        var resolved: AXUIElement?
        var seenAncestors: [AXUIElement] = []
        var frames: [AXUIElement] = []
        if role == "AXWebArea" { frames.append(root) }

        func inspect(_ start: AXUIElement, knownRole: String? = nil, isFocus: Bool) {
            var current: AXUIElement? = start
            for level in 0...6 {
                guard let node = current, !budget.expired,
                      !seenAncestors.contains(where: { CFEqual($0, node) }) else { break }
                seenAncestors.append(node)
                let nodeRole = (level == 0 ? knownRole : nil) ?? stringAttr(node, kAXRoleAttribute, budget)
                let secure = isSecureElement(node, role: nodeRole, budget: budget)
                if secure { secrets.append(node) }
                if nodeRole == "AXWebArea", !frames.contains(where: { CFEqual($0, node) }) { frames.append(node) }
                if isFocus, resolved == nil, let nodeRole, !budget.expired || secure,
                   !webContainers.contains(nodeRole), nodeRole != "AXWindow", nodeRole != "AXApplication" {
                    resolved = node
                }
                current = elementAttr(node, kAXParentAttribute, budget)
            }
        }

        inspect(root, knownRole: role, isFocus: true)
        // A concrete control already gives a usable result; document proxies need focus/marker descent.
        guard resolved == nil else { return FocusResult(element: resolved, secrets: secrets) }
        var pending = [root]
        for frame in frames where !CFEqual(frame, root) { pending.append(frame) }
        var index = 0
        let nodeLimit = 64
        while index < pending.count, !budget.expired, resolved == nil {
            let node = pending[index]
            index += 1
            let nodeRole = CFEqual(node, root) ? role : stringAttr(node, kAXRoleAttribute, budget)
            if let focus = elementAttr(node, kAXFocusedUIElementAttribute, budget), !CFEqual(focus, node) {
                inspect(focus, isFocus: true)
            }
            if nodeRole == "AXWebArea" || nodeRole == "AXFrame" {
                if let markerOwner = caretOwner(in: node, budget: budget) {
                    inspect(markerOwner, isFocus: true)
                }
            }
            if let nodeRole, !webContainers.contains(nodeRole), resolved == nil,
               (valueAttr(node, kAXFocusedAttribute, budget) as? Bool) == true {
                inspect(node, knownRole: nodeRole, isFocus: true)
            }
            if resolved == nil, pending.count < nodeLimit {
                pending.append(contentsOf: children(of: node, limit: nodeLimit - pending.count, budget: budget))
            }
        }
        return FocusResult(element: resolved, secrets: secrets)
    }

    private static func caretOwner(in element: AXUIElement, budget: AXBudget) -> AXUIElement? {
        if let marker = valueAttr(element, "AXInsertionPointTextMarker", budget),
           let owner = asElement(parameterizedAttr(element, "AXUIElementForTextMarker", marker, budget)) {
            return owner
        }
        guard let range = valueAttr(element, "AXSelectedTextMarkerRange", budget),
              let marker = parameterizedAttr(element, "AXStartTextMarkerForTextMarkerRange", range, budget) else { return nil }
        return asElement(parameterizedAttr(element, "AXUIElementForTextMarker", marker, budget))
    }

    private static func sweepWindow(_ window: AXUIElement) -> [CGRect] {
        let budget = AXBudget(seconds: sweepBudget)
        var pending = [window]
        var index = 0
        var rects: [CGRect] = []
        while index < pending.count, !budget.expired {
            let node = pending[index]
            index += 1
            let role = stringAttr(node, kAXRoleAttribute, budget)
            if role.map(secureRoles.contains) == true
                || stringAttr(node, kAXSubroleAttribute, budget).map(secureRoles.contains) == true {
                if let rect = bounds(of: node, budget: budget) { rects.append(rect) }
            }
            if pending.count < sweepLimit {
                pending.append(contentsOf: children(of: node, limit: sweepLimit - pending.count, budget: budget))
            }
        }
        return rects
    }

    public static func shouldHoldFrame() -> Bool {
        evaluateSynchronously().blocked
    }

    /// AX and ScreenCaptureKit display frames use global top-left points. Quartz drawing uses bottom-left pixels.
    public static func applyMaskRects(_ rects: [CGRect], to cgImage: CGImage, displayBounds: CGRect) -> CGImage {
        guard !rects.isEmpty else { return cgImage }
        guard isValid(displayBounds) else { return blackImage() }
        let width = cgImage.width, height = cgImage.height
        let scaleX = CGFloat(width) / displayBounds.width
        let scaleY = CGFloat(height) / displayBounds.height
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let pixels = rects.compactMap { rect -> CGRect? in
            guard isValid(rect) else { return nil }
            let clip = rect.insetBy(dx: -4, dy: -4).intersection(displayBounds)
            guard !clip.isNull, !clip.isEmpty else { return nil }
            return CGRect(
                x: (clip.minX - displayBounds.minX) * scaleX,
                y: (displayBounds.maxY - clip.maxY) * scaleY,
                width: clip.width * scaleX,
                height: clip.height * scaleY
            ).integral.intersection(canvas)
        }
        guard !pixels.isEmpty else { return cgImage }
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return blackImage() }
        context.setBlendMode(.copy)
        context.draw(cgImage, in: canvas)
        context.setShouldAntialias(false)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(pixels)
        return context.makeImage() ?? blackImage()
    }

    private static func blackImage() -> CGImage {
        let provider = CGDataProvider(data: Data([0, 0, 0, 255]) as CFData)!
        return CGImage(
            width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func hold(_ kind: PrivacyHoldKind, _ reason: String) -> PrivacyDecision {
        sweepCache.invalidate()
        return PrivacyDecision(blocked: true, reason: reason, kind: kind)
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.size.width > 0 && rect.size.height > 0
            && [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
    }

    private static func bounds(of element: AXUIElement, budget: AXBudget) -> CGRect? {
        guard let position = valueAttr(element, kAXPositionAttribute, budget),
              let size = valueAttr(element, kAXSizeAttribute, budget),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        let rect = CGRect(origin: origin, size: dimensions)
        return isValid(rect) ? rect : nil
    }

    private struct AXBudget {
        let deadline: TimeInterval
        init(seconds: TimeInterval) { deadline = ProcessInfo.processInfo.systemUptime + seconds }
        var expired: Bool { ProcessInfo.processInfo.systemUptime >= deadline }

        func prepare(_ element: AXUIElement) -> Bool {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            return AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success
        }
    }

    private static func copyAttr(_ el: AXUIElement, _ attr: String, _ budget: AXBudget? = nil) -> (ref: CFTypeRef?, error: AXError) {
        guard budget?.prepare(el) != false else { return (nil, .cannotComplete) }
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        return err == .success ? (ref, .success) : (nil, err)
    }

    private static func valueAttr(_ el: AXUIElement, _ attr: String, _ budget: AXBudget? = nil) -> CFTypeRef? {
        copyAttr(el, attr, budget).ref
    }

    private static func parameterizedAttr(
        _ el: AXUIElement, _ attr: String, _ parameter: CFTypeRef, _ budget: AXBudget
    ) -> CFTypeRef? {
        guard budget.prepare(el) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, attr as CFString, parameter, &ref) == .success else { return nil }
        return ref
    }

    private static func asElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func elementAttr(_ el: AXUIElement, _ attr: String, _ budget: AXBudget? = nil) -> AXUIElement? {
        asElement(valueAttr(el, attr, budget))
    }

    private static func stringAttr(_ el: AXUIElement, _ attr: String, _ budget: AXBudget? = nil) -> String? {
        valueAttr(el, attr, budget) as? String
    }

    private static func children(of el: AXUIElement, limit: Int, budget: AXBudget) -> [AXUIElement] {
        guard limit > 0, budget.prepare(el) else { return [] }
        var values: CFArray?
        guard AXUIElementCopyAttributeValues(el, kAXChildrenAttribute as CFString, 0, limit, &values) == .success,
              let values else { return [] }
        return (values as [AnyObject]).prefix(limit).compactMap(asElement)
    }

    private static func processID(of el: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : 0
    }

    private final class SweepCache: @unchecked Sendable {
        private struct Entry {
            let pid: pid_t
            let window: AXUIElement
            let title: String?
            let frame: CGRect
            let focus: AXUIElement?
            let expires: TimeInterval
            var rects: [CGRect]?

            func matches(pid: pid_t, window: AXUIElement, title: String?, frame: CGRect, focus: AXUIElement?) -> Bool {
                guard self.pid == pid, self.title == title, self.frame == frame, CFEqual(self.window, window) else { return false }
                if let lhs = self.focus, let rhs = focus { return CFEqual(lhs, rhs) }
                return self.focus == nil && focus == nil
            }
        }

        private let lock = NSLock()
        private var entry: Entry?
        private var generation: UInt64 = 0

        func invalidate() {
            lock.withLock {
                entry = nil
                generation &+= 1
            }
        }

        func rects(
            pid: pid_t, window: AXUIElement, title: String?, frame: CGRect, focus: AXUIElement?, sweep: () -> [CGRect]
        ) -> [CGRect] {
            let query = lock.withLock { () -> (cached: [CGRect]?, generation: UInt64) in
                let now = ProcessInfo.processInfo.systemUptime
                if let entry, entry.expires > now, entry.matches(pid: pid, window: window, title: title, frame: frame, focus: focus),
                   let rects = entry.rects {
                    return (rects, generation)
                }
                generation &+= 1
                entry = Entry(pid: pid, window: window, title: title, frame: frame, focus: focus, expires: now + 0.125, rects: nil)
                return (nil, generation)
            }
            if let cached = query.cached { return cached }
            let rects = sweep()
            lock.withLock {
                if query.generation == generation { entry?.rects = rects }
            }
            return rects
        }
    }
}
