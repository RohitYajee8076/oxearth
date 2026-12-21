import AppKit
import ApplicationServices
import Carbon
import CryptoKit
import Foundation
import OxEarthCore
import os

public struct LiveSnapshot: @unchecked Sendable {
    public let frontApp: String
    public let bundleID: String
    public let pid: pid_t
    public let windowTitle: String
    public let activeURL: String
    public let screenWidth: Int
    public let screenHeight: Int
    public let elements: [AXElementSnapshot]
    public let secureFieldHeld: Bool
    public let frameHash: String
    public let elementRefs: [String: AXUIElement]
    /// Unique per capture: identifies the exact frozen `#N` element table this snapshot describes.
    public let tableId: String

    public init(
        frontApp: String,
        bundleID: String,
        pid: pid_t,
        windowTitle: String,
        activeURL: String,
        screenWidth: Int,
        screenHeight: Int,
        elements: [AXElementSnapshot],
        secureFieldHeld: Bool,
        frameHash: String,
        elementRefs: [String: AXUIElement],
        tableId: String = UUID().uuidString
    ) {
        self.tableId = tableId
        self.frontApp = frontApp
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.activeURL = activeURL
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.elements = elements
        self.secureFieldHeld = secureFieldHeld
        self.frameHash = frameHash
        self.elementRefs = elementRefs
    }
}

/// What an AX text element looks like right now; two samples around an edit prove whether text really landed.
public struct AXTextMetrics: Equatable, Sendable {
    /// Current value with Chromium's empty-block sentinel removed; `nil` when the app does not expose a value.
    public var value: String?
    /// `AXNumberOfCharacters`, or the value length when the attribute is missing; `nil` when neither is readable.
    public var characterCount: Int?
    /// Start of `AXSelectedTextRange` (the caret).
    public var caretLocation: Int?
    public var selectionLength: Int?

    public init(value: String? = nil, characterCount: Int? = nil, caretLocation: Int? = nil, selectionLength: Int? = nil) {
        self.value = value
        self.characterCount = characterCount
        self.caretLocation = caretLocation
        self.selectionLength = selectionLength
    }

    public var isReadable: Bool { value != nil || characterCount != nil }
}

public final class AXInspector {
    /// Accessibility attributes OxEarth switched on for browsers/Electron apps, so they can be switched back off on exit.
    private struct ManualAccessibilityState: Sendable {
        /// Every PID OxEarth already handled (no repeated toggling).
        var enhancedPIDs: Set<pid_t> = []
        /// PIDs where OxEarth itself flipped an attribute from off to on; only these are restored.
        var flippedEnhancedUI: Set<pid_t> = []
        var flippedManual: Set<pid_t> = []
        var readyAt: [pid_t: TimeInterval] = [:]
        var exitHooksInstalled = false
    }

    private static let manualState = OSAllocatedUnfairLock(initialState: ManualAccessibilityState())
    /// One-time settle delay so Chromium can finish building its `AXWebArea` tree after `AXEnhancedUserInterface` flips on.
    private static let chromiumTreeBuildSeconds: TimeInterval = 0.18

    /// Chromium and Electron report `"\n"` for an empty contenteditable block; that is not user text.
    public static func stripEmptyBlockSentinel(_ raw: String) -> String {
        raw.allSatisfy({ $0 == "\n" || $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" }) ? "" : raw
    }

    /// Switches `AXEnhancedUserInterface` and `AXManualAccessibility` back off on every app where OxEarth turned them on.
    /// Safe to call more than once; runs automatically at app termination.
    public static func restoreManualAccessibilityOnExit() {
        let (enhanced, manual) = manualState.withLock { s -> (Set<pid_t>, Set<pid_t>) in
            let snapshot = (s.flippedEnhancedUI, s.flippedManual)
            s.flippedEnhancedUI.removeAll()
            s.flippedManual.removeAll()
            s.enhancedPIDs.removeAll()
            s.readyAt.removeAll()
            return snapshot
        }
        for pid in enhanced.union(manual) {
            guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.2)
            if enhanced.contains(pid) {
                _ = AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
            }
            if manual.contains(pid) {
                _ = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            }
        }
    }

    /// PIDs where OxEarth turned browser accessibility on and still has to restore it (diagnostics / tests).
    public static var manuallyEnhancedPIDs: Set<pid_t> {
        manualState.withLock { $0.flippedEnhancedUI.union($0.flippedManual) }
    }

    private static func installExitHooksIfNeeded() {
        let needsInstall = manualState.withLock { s -> Bool in
            if s.exitHooksInstalled { return false }
            s.exitHooksInstalled = true
            return true
        }
        guard needsInstall else { return }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            AXInspector.restoreManualAccessibilityOnExit()
        }
        atexit { AXInspector.restoreManualAccessibilityOnExit() }
    }

    private static func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let value = ref else { return false }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((value as! CFBoolean))
        }
        return (value as? NSNumber)?.boolValue ?? false
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public static func isSecureField(_ element: AXUIElement) -> Bool {
        SecureFieldMask.isSecureElement(element)
    }

    /// Synchronous fail-closed privacy check delegating to `SecureFieldMask`.
    public static func isSecureInputActive() -> Bool {
        SecureFieldMask.shouldHoldFrame()
    }

    /// Synchronously reads the focused non-secure element's value for post-action verification.
    /// Fails closed (returns nil) whenever secure password input is active or focused field is secure.
    public static func readFocusedValue(maxLength: Int = 240) -> String? {
        guard !SecureFieldMask.shouldHoldFrame() else { return nil }
        guard isAccessibilityTrusted(prompt: false) else { return nil }

        func extractValue(from el: AXUIElement) -> String? {
            guard !SecureFieldMask.isSecureElement(el) else { return nil }
            if let raw = stringAttr(el, kAXValueAttribute) {
                let val = stripEmptyBlockSentinel(raw)
                if !val.isEmpty { return String(val.prefix(maxLength)) }
            }
            if let sel = stringAttr(el, kAXSelectedTextAttribute), !sel.isEmpty {
                return String(sel.prefix(maxLength))
            }
            if let title = stringAttr(el, kAXTitleAttribute), !title.isEmpty {
                let role = stringAttr(el, kAXRoleAttribute) ?? ""
                if role == "AXTextField" || role == "AXSearchField" || role == "AXTextArea" || role == "AXComboBox" {
                    return String(title.prefix(maxLength))
                }
            }
            return nil
        }

        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.12)
        var sysFocus: CFTypeRef?
        if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &sysFocus) == .success,
           let focused = sysFocus {
            if let v = extractValue(from: focused as! AXUIElement) {
                return v
            }
        }

        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier > 0 {
            let appEl = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.12)
            var appFocus: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &appFocus) == .success,
               let focused = appFocus {
                return extractValue(from: focused as! AXUIElement)
            }
        }
        return nil
    }

    /// Dynamically discovers local Google Chrome profiles from `Local State` (never hardcodes emails!).
    public static func discoverChromeProfiles(localStatePath: String? = nil) -> [ChromeProfileInfo] {
        let path = localStatePath
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else {
            return []
        }

        var profiles: [ChromeProfileInfo] = []
        profiles.reserveCapacity(cache.count)
        for (dirName, rawMeta) in cache {
            guard let meta = rawMeta as? [String: Any] else { continue }
            let name = (meta["name"] as? String)
                ?? (meta["shortcut_name"] as? String)
                ?? dirName
            let email = (meta["user_name"] as? String) ?? ""
            let gaia = (meta["gaia_name"] as? String) ?? ""
            profiles.append(ChromeProfileInfo(directory: dirName, name: name, email: email, gaiaName: gaia))
        }

        profiles.sort { a, b in
            if a.directory == "Default" && b.directory != "Default" { return true }
            if b.directory == "Default" && a.directory != "Default" { return false }
            return a.directory.localizedStandardCompare(b.directory) == .orderedAscending
        }
        return profiles
    }

    public static func isSecureElementAt(point: CGPoint) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else { return false }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(sysWide, Float(point.x), Float(point.y), &hit) == .success,
           let el = hit {
            return isSecureField(el)
        }
        return false
    }

    /// Enable Chromium / Electron accessibility tree (AXWebArea + Profile Picker + web inputs) once per PID!
    private static func enableEnhancedAccessibilityIfNeeded(appElement: AXUIElement, pid: pid_t, bundleID: String) {
        let low = bundleID.lowercased()
        let isWebHost = low.contains("chrome") || low.contains("chromium") || low.contains("brave")
            || low.contains("edge") || low.contains("arc") || low.contains("electron")
            || low.contains("vscode") || low.contains("cursor") || low.contains("slack")
        guard isWebHost else { return }
        let alreadyDone = manualState.withLock { s -> Bool in
            if s.enhancedPIDs.contains(pid) { return true }
            s.enhancedPIDs.insert(pid)
            s.readyAt[pid] = ProcessInfo.processInfo.systemUptime + chromiumTreeBuildSeconds
            return false
        }
        if !alreadyDone {
            // Only attributes that were off are switched on (and recorded), so apps the user already configured are never touched on exit.
            let enhancedWasOn = boolAttr(appElement, "AXEnhancedUserInterface")
            let manualWasOn = boolAttr(appElement, "AXManualAccessibility")
            if !enhancedWasOn,
               AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success {
                manualState.withLock { _ = $0.flippedEnhancedUI.insert(pid) }
            }
            if !manualWasOn,
               AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                manualState.withLock { _ = $0.flippedManual.insert(pid) }
            }
            installExitHooksIfNeeded()
        }
        // Only the first capture(s) right after the toggle wait; once the window has passed this returns instantly.
        let readyAt = manualState.withLock { $0.readyAt[pid] }
        if let readyAt {
            let remaining = readyAt - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                usleep(useconds_t(remaining * 1_000_000.0))
            }
        }
    }

    /// Pure visibility filter: an element must be at least 4x4 pt, intersect a display, and stay inside any ancestor scroll/web clip rect.
    public static func isVisibleElementFrame(_ frame: RectBox, screenRects: [CGRect], clipRect: CGRect? = nil) -> Bool {
        guard frame.w >= 4, frame.h >= 4 else { return false }
        let rect = CGRect(x: frame.x, y: frame.y, width: frame.w, height: frame.h)
        guard screenRects.contains(where: { $0.intersects(rect) }) else { return false }
        if let clip = clipRect {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return clip.contains(center)
        }
        return true
    }

    /// Every display rect in the global top-left-origin space that Accessibility positions use.
    private static func globalScreenRects() -> [CGRect] {
        let screens = NSScreen.screens
        guard let primary = screens.first else {
            return [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        }
        let primaryHeight = primary.frame.height
        return screens.map { screen in
            CGRect(
                x: screen.frame.minX,
                y: primaryHeight - screen.frame.maxY,
                width: screen.frame.width,
                height: screen.frame.height
            )
        }
    }

    /// Fast (~1-2 ms) focused/main window title lookup without walking the element tree.
    public static func quickWindowTitle(pid: pid_t) -> String? {
        guard pid > 0, isAccessibilityTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef) != .success || winRef == nil {
            guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &winRef) == .success,
                  winRef != nil else { return nil }
        }
        guard let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        return stringAttr(win as! AXUIElement, kAXTitleAttribute)
    }

    public static func captureFrontApp(
        targetPID: pid_t? = nil,
        skipBundleID: String = Bundle.main.bundleIdentifier ?? "dev.oxearth.app"
    ) -> LiveSnapshot {
        let screenFrame = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let sw = Int(screenFrame.width)
        let sh = Int(screenFrame.height)

        if IsSecureEventInputEnabled() {
            return LiveSnapshot(frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "", screenWidth: sw, screenHeight: sh, elements: [], secureFieldHeld: true, frameHash: "secure-held", elementRefs: [:])
        }

        let targetApp: NSRunningApplication?
        if let forcedPID = targetPID, forcedPID > 0, let byPID = NSRunningApplication(processIdentifier: forcedPID), !byPID.isTerminated {
            targetApp = byPID
        } else {
            targetApp = NSWorkspace.shared.frontmostApplication
        }

        let appName = targetApp?.localizedName ?? ""
        let bundleID = targetApp?.bundleIdentifier ?? ""
        let pid = targetApp?.processIdentifier ?? 0

        guard isAccessibilityTrusted(prompt: false), pid > 0, bundleID != skipBundleID else {
            return LiveSnapshot(frontApp: appName, bundleID: bundleID, pid: pid, windowTitle: "", activeURL: "", screenWidth: sw, screenHeight: sh, elements: [], secureFieldHeld: false, frameHash: "no-ax", elementRefs: [:])
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        enableEnhancedAccessibilityIfNeeded(appElement: appElement, pid: pid, bundleID: bundleID)

        if isSecureInputActive() {
            return LiveSnapshot(frontApp: appName, bundleID: bundleID, pid: pid, windowTitle: "", activeURL: "", screenWidth: sw, screenHeight: sh, elements: [], secureFieldHeld: true, frameHash: "secure-held", elementRefs: [:])
        }

        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) != .success || windowRef == nil {
            _ = AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &windowRef)
        }
        guard let win = windowRef else {
            return LiveSnapshot(frontApp: appName, bundleID: bundleID, pid: pid, windowTitle: "", activeURL: "", screenWidth: sw, screenHeight: sh, elements: [], secureFieldHeld: false, frameHash: "no-win-\(bundleID)-\(pid)", elementRefs: [:])
        }
        let axWin = win as! AXUIElement
        let winTitle = stringAttr(axWin, kAXTitleAttribute) ?? ""

        var results: [AXElementSnapshot] = []
        var refs: [String: AXUIElement] = [:]
        var activeURL = ""
        var visited = 0
        let maxNodes = 2200
        let maxElements = 90
        let maxChildrenPerNode = 80
        // Keep a slice of the budget for browser chrome (tabs, omnibox) even on very busy web pages.
        let webElementCap = maxElements - 20
        // `AXGroup` is deliberately NOT interactive: it is traversed *through* so real page buttons/links/inputs inside
        // Chrome's nested `AXWebArea` divs are discovered instead of the element budget filling up with groups.
        let interactiveRoles: Set<String> = [
            "AXButton", "AXTextField", "AXSearchField", "AXTextArea", "AXCheckBox",
            "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXLink", "AXMenuItem",
            "AXTab", "AXRow", "AXSlider", "AXSwitch"
        ]
        let leafRoles: Set<String> = ["AXStaticText", "AXImage"]
        let screenRects = globalScreenRects()

        // Descendants of an `AXWebArea` are traversed first so page content is ALWAYS captured before the budget runs out.
        var webQueue: [(AXUIElement, CGRect?)] = []
        var webHead = 0
        var webResults = 0
        var chromeQueue: [(AXUIElement, CGRect?)] = [(axWin, nil)]
        var chromeHead = 0

        while visited < maxNodes && results.count < maxElements {
            if webResults >= webElementCap { webHead = webQueue.count }
            let node: AXUIElement
            let clipRect: CGRect?
            let inWeb: Bool
            if webHead < webQueue.count {
                (node, clipRect) = webQueue[webHead]
                webHead += 1
                inWeb = true
            } else if chromeHead < chromeQueue.count {
                (node, clipRect) = chromeQueue[chromeHead]
                chromeHead += 1
                inWeb = false
            } else {
                break
            }
            visited += 1

            let role = stringAttr(node, kAXRoleAttribute) ?? ""
            if SecureFieldMask.isSecureElement(node, role: role) { continue }

            if role == "AXWebArea" && activeURL.isEmpty {
                if let urlStr = urlAttr(node) { activeURL = urlStr }
            }

            var childClip = clipRect
            if role == "AXScrollArea" || role == "AXWebArea", let cbox = rectAttr(node), cbox.w >= 4, cbox.h >= 4 {
                let cRect = CGRect(x: cbox.x, y: cbox.y, width: cbox.w, height: cbox.h)
                childClip = clipRect.map { $0.intersection(cRect) } ?? cRect
            }

            if interactiveRoles.contains(role) {
                let title = stringAttr(node, kAXTitleAttribute) ?? ""
                let desc = stringAttr(node, kAXDescriptionAttribute) ?? ""
                let placeholder = stringAttr(node, "AXPlaceholderValue") ?? ""
                let help = stringAttr(node, kAXHelpAttribute) ?? ""
                let valStr: String = (role == "AXTextField" || role == "AXSearchField" || role == "AXTextArea")
                    ? "" // never leak typed text into snapshots; rely on placeholder/title/desc
                    : (stringAttr(node, kAXValueAttribute).map(stripEmptyBlockSentinel) ?? "")

                let bestName = [title, desc, placeholder, help, valStr]
                    .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                let isInput = role == "AXTextField" || role == "AXSearchField" || role == "AXTextArea" || role == "AXComboBox"
                let exposeStateVal = (role == "AXCheckBox" || role == "AXRadioButton" || role == "AXSwitch" || role == "AXPopUpButton") && !valStr.isEmpty

                if !bestName.isEmpty || isInput {
                    let box = rectAttr(node)
                    // Drop invisible, zero-area, off-screen, and scroll-clipped elements; missing frame is tolerated only for inputs.
                    let usable = box.map { isVisibleElementFrame($0, screenRects: screenRects, clipRect: clipRect) } ?? isInput
                    if usable {
                        let id = "#\(results.count + 1)"
                        let labelOut = String(bestName.prefix(80))
                        results.append(AXElementSnapshot(
                            id: id, role: role, name: labelOut, title: String(title.prefix(80)),
                            frame: box, value: exposeStateVal ? String(valStr.prefix(32)) : nil
                        ))
                        refs[id] = node
                        if inWeb { webResults += 1 }
                    }
                }
            }

            if leafRoles.contains(role) { continue }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                let pairs = children.prefix(maxChildrenPerNode).map { ($0, childClip) }
                if inWeb || role == "AXWebArea" {
                    webQueue.append(contentsOf: pairs)
                } else {
                    chromeQueue.append(contentsOf: pairs)
                }
            }
        }

        // Stable identity hash (bundleID + pid + windowTitle) so harmless dynamic page updates never break approvals
        let identityStr = "\(bundleID)|\(pid)|\(winTitle)|\(activeURL)"
        let digest = SHA256.hash(data: Data(identityStr.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return LiveSnapshot(
            frontApp: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: winTitle,
            activeURL: activeURL,
            screenWidth: sw,
            screenHeight: sh,
            elements: results,
            secureFieldHeld: false,
            frameHash: digest,
            elementRefs: refs
        )
    }

    // MARK: Element access for the executor (all AX IPC is time-boxed)

    private static func axElement(from ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    /// Focused UI element of one app, or of the whole system when `pid` is `nil`.
    public static func focusedElement(pid: pid_t?) -> AXUIElement? {
        guard isAccessibilityTrusted(prompt: false) else { return nil }
        let root: AXUIElement
        if let pid, pid > 0 {
            root = AXUIElementCreateApplication(pid)
        } else {
            root = AXUIElementCreateSystemWide()
        }
        AXUIElementSetMessagingTimeout(root, 0.15)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &ref) == .success else { return nil }
        return axElement(from: ref)
    }

    /// Accessibility element under a global point. With a `pid` the hit test is limited to that app (works for covered windows).
    public static func element(at point: CGPoint, pid: pid_t?) -> AXUIElement? {
        guard isAccessibilityTrusted(prompt: false) else { return nil }
        var hit: AXUIElement?
        if let pid, pid > 0 {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let el = hit {
                return el
            }
        }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.2)
        guard AXUIElementCopyElementAtPosition(sysWide, Float(point.x), Float(point.y), &hit) == .success, let el = hit else {
            return nil
        }
        if let pid, pid > 0 {
            var owner: pid_t = 0
            guard AXUIElementGetPid(el, &owner) == .success, owner == pid else { return nil }
        }
        return el
    }

    public static func role(of element: AXUIElement) -> String {
        stringAttr(element, kAXRoleAttribute) ?? ""
    }

    public static func parent(of element: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &ref) == .success else { return nil }
        return axElement(from: ref)
    }

    /// Performs an AX action (`AXPress`, `AXShowMenu`, `AXOpen`, ...) on the element, or on the nearest ancestor that supports it
    /// (a click on a label inside a button presses the button). Secure fields are never actioned.
    @discardableResult
    public static func performAction(_ action: String, on element: AXUIElement, searchAncestors: Int = 3) -> Bool {
        var current: AXUIElement? = element
        var depth = 0
        while let el = current, depth <= searchAncestors {
            if isSecureField(el) { return false }
            let roleName = role(of: el)
            if roleName == "AXWindow" || roleName == "AXApplication" || roleName == "AXWebArea" { return false }
            if AXUIElementPerformAction(el, action as CFString) == .success { return true }
            current = parent(of: el)
            depth += 1
        }
        return false
    }

    public static func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    /// Sets an attribute; `true` only when the app reported success.
    @discardableResult
    public static func setAttribute(_ element: AXUIElement, _ attribute: String, value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
    }

    /// Moves the caret (and selection) of a text element.
    @discardableResult
    public static func setSelectedRange(_ element: AXUIElement, location: Int, length: Int) -> Bool {
        var range = CFRange(location: location, length: length)
        guard let axValue = AXValueCreate(.cfRange, &range) else { return false }
        return setAttribute(element, kAXSelectedTextRangeAttribute, value: axValue)
    }

    /// Frame of an element in global top-left coordinates.
    public static func frame(of element: AXUIElement) -> CGRect? {
        guard let box = rectAttr(element), box.w > 0, box.h > 0 else { return nil }
        return CGRect(x: box.x, y: box.y, width: box.w, height: box.h)
    }

    /// Frame of the app's focused (else main, else first) window in global top-left coordinates.
    public static func mainWindowFrame(pid: pid_t) -> CGRect? {
        guard pid > 0, isAccessibilityTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attribute as CFString, &ref) == .success,
               let win = axElement(from: ref), let box = rectAttr(win), box.w > 0, box.h > 0 {
                return CGRect(x: box.x, y: box.y, width: box.w, height: box.h)
            }
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            for win in windows {
                if let box = rectAttr(win), box.w > 0, box.h > 0 {
                    return CGRect(x: box.x, y: box.y, width: box.w, height: box.h)
                }
            }
        }
        return nil
    }

    /// Reads value, character count and caret of a (non-secure) text element. Secure fields return empty metrics.
    public static func textMetrics(of element: AXUIElement, maxValueLength: Int = 200_000) -> AXTextMetrics {
        guard !isSecureField(element) else { return AXTextMetrics() }
        var metrics = AXTextMetrics()
        var sentinelOnly = false
        if let raw = stringAttr(element, kAXValueAttribute) {
            let cleaned = stripEmptyBlockSentinel(raw)
            sentinelOnly = cleaned.isEmpty && !raw.isEmpty
            metrics.value = String(cleaned.prefix(maxValueLength))
        }
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let n = countRef as? NSNumber {
            metrics.characterCount = n.intValue
        } else if let v = metrics.value {
            metrics.characterCount = v.utf16.count
        }
        if sentinelOnly { metrics.characterCount = 0 }

        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeValue = rangeRef, CFGetTypeID(rangeValue) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) {
                metrics.caretLocation = range.location
                metrics.selectionLength = range.length
            }
        }
        return metrics
    }

    public static func resolveElement(
        elementId: String?,
        role: String?,
        name: String?,
        in snapshot: LiveSnapshot
    ) -> (AXUIElement, RectBox?)? {
        guard let meta = matchElement(elementId: elementId, role: role, name: name, in: snapshot.elements),
              let el = snapshot.elementRefs[meta.id] else { return nil }
        return (el, meta.frame)
    }

    /// Pure element matcher. A `#N` id is positional and can drift between captures, so when the caller also
    /// supplies `role` and/or `name`, the element at that id must match both; otherwise it falls back to a
    /// name search that still enforces `role`. Never guesses when neither a matching id nor a name is available.
    public static func matchElement(
        elementId: String?,
        role: String?,
        name: String?,
        in elements: [AXElementSnapshot]
    ) -> AXElementSnapshot? {
        let wantedRole = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let wantedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        func roleOK(_ meta: AXElementSnapshot) -> Bool {
            wantedRole.isEmpty || meta.role.caseInsensitiveCompare(wantedRole) == .orderedSame
        }
        func nameContains(_ meta: AXElementSnapshot) -> Bool {
            meta.name.localizedCaseInsensitiveContains(wantedName)
                || meta.title.localizedCaseInsensitiveContains(wantedName)
        }

        if let eid = elementId, !eid.isEmpty, let meta = elements.first(where: { $0.id == eid }) {
            let nameOK = wantedName.isEmpty
                || meta.name.localizedCaseInsensitiveContains(wantedName)
                || (!meta.name.isEmpty && wantedName.localizedCaseInsensitiveContains(meta.name))
            if roleOK(meta) && nameOK {
                return meta
            }
        }
        guard !wantedName.isEmpty else { return nil }
        // Exact match first, then substring match (handles Chrome profile cards like "Alex (alex@example.com)")
        if let exact = elements.first(where: {
            roleOK($0) && ($0.name.caseInsensitiveCompare(wantedName) == .orderedSame
                || $0.title.caseInsensitiveCompare(wantedName) == .orderedSame)
        }) {
            return exact
        }
        return elements.first(where: { roleOK($0) && nameContains($0) })
    }

    private static func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func urlAttr(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXURL" as CFString, &ref) == .success else { return nil }
        if let u = ref as? URL { return u.absoluteString }
        if let s = ref as? String { return s }
        return nil
    }

    private static func rectAttr(_ el: AXUIElement) -> RectBox? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sVal as! AXValue, .cgSize, &size)
        // Zero-area frames are returned as-is so the caller can drop them as invisible.
        return RectBox(x: Double(point.x), y: Double(point.y), w: Double(size.width), h: Double(size.height))
    }
}
