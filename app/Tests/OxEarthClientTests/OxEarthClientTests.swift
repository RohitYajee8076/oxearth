import CoreGraphics
import Foundation
import OxEarthClient
import OxEarthCore
import Testing

@Suite("OxEarthClient Capture, Privacy & Flight Tests")
struct OxEarthClientTests {
    @Test("FrameGate 256x160 luma diff ignores <=6 noise and emits dirtyRect on >6 change")
    func frameGateChangeDetection() {
        let gate = FrameGate(threshold: 6)
        let base = [UInt8](repeating: 100, count: FrameGate.sampleCount)

        // First frame always reports full-display change
        let first = gate.evaluateLumaGrid(base, logicalWidth: 1280, logicalHeight: 800)
        #expect(first.changed == true)
        #expect(first.dirtyRect == RectBox(x: 0, y: 0, w: 1280, h: 800))

        // Identical frame is suppressed
        let same = gate.evaluateLumaGrid(base, logicalWidth: 1280, logicalHeight: 800)
        #expect(same.changed == false)
        #expect(same.dirtyRect == nil)

        // Sub-threshold delta (|106 - 100| == 6, not > 6) is suppressed
        var subtle = base
        subtle[10 * FrameGate.gridWidth + 20] = 106
        let quiet = gate.evaluateLumaGrid(subtle, logicalWidth: 1280, logicalHeight: 800)
        #expect(quiet.changed == false)
        #expect(quiet.dirtyRect == nil)

        // Above-threshold delta (|120 - 100| == 20 > 6) emits accurate logical dirtyRect
        var moved = base
        moved[80 * FrameGate.gridWidth + 128] = 120
        let dirty = gate.evaluateLumaGrid(moved, logicalWidth: 1280, logicalHeight: 800)
        #expect(dirty.changed == true)
        #expect(dirty.changedSamples == 1)
        #expect(dirty.dirtyRect != nil)
        if let rect = dirty.dirtyRect {
            #expect(rect.x >= 639 && rect.x <= 641)
            #expect(rect.y >= 399 && rect.y <= 401)
            #expect(rect.w > 0 && rect.h > 0)
        }

        // Reset guarantees next frame emits again
        gate.reset()
        let afterReset = gate.evaluateLumaGrid(moved, logicalWidth: 1280, logicalHeight: 800)
        #expect(afterReset.changed == true)
    }

    @Test("FrameGate BGRA buffer downsampling detects pixel edits")
    func frameGateBGRAEvaluation() {
        let gate = FrameGate(threshold: 6)
        let w = 256
        let h = 160
        let bpr = w * 4
        var buf = [UInt8](repeating: 40, count: h * bpr)

        let r1 = buf.withUnsafeBytes { raw in
            gate.evaluateBGRA(baseAddress: raw.baseAddress!, bytesPerRow: bpr, width: w, height: h, logicalWidth: 1440, logicalHeight: 900)
        }
        #expect(r1.changed == true)

        let r2 = buf.withUnsafeBytes { raw in
            gate.evaluateBGRA(baseAddress: raw.baseAddress!, bytesPerRow: bpr, width: w, height: h, logicalWidth: 1440, logicalHeight: 900)
        }
        #expect(r2.changed == false)

        // Flip a bright white pixel at (10, 10)
        let off = 10 * bpr + 10 * 4
        buf[off] = 255
        buf[off + 1] = 255
        buf[off + 2] = 255
        buf[off + 3] = 255

        let r3 = buf.withUnsafeBytes { raw in
            gate.evaluateBGRA(baseAddress: raw.baseAddress!, bytesPerRow: bpr, width: w, height: h, logicalWidth: 1440, logicalHeight: 900)
        }
        #expect(r3.changed == true)
        #expect(r3.changedSamples == 1)
    }

    @Test("SecureFieldMask password heuristics, password manager matching & window keywords")
    func secureFieldMaskHeuristics() {
        #expect(SecureFieldMask.matchesPasswordHeuristic(role: "AXSecureTextField", subrole: nil, label: nil))
        #expect(SecureFieldMask.matchesPasswordHeuristic(role: "AXTextField", subrole: "AXPasswordField", label: nil))
        #expect(SecureFieldMask.matchesPasswordHeuristic(role: "AXTextField", subrole: nil, label: "Enter your password"))
        #expect(SecureFieldMask.matchesPasswordHeuristic(role: "AXTextField", subrole: nil, label: "One-Time Code (2FA)"))
        #expect(!SecureFieldMask.matchesPasswordHeuristic(role: "AXSearchField", subrole: nil, label: "Search Google"))

        for pm in ["1Password", "Passwords", "Keychain Access", "Bitwarden", "KeePassXC", "LastPass", "Dashlane", "Proton Pass", "Enpass"] {
            #expect(SecureFieldMask.isPasswordManagerApp(name: pm, bundleID: nil), "Expected \(pm) to be detected as password manager")
        }
        #expect(!SecureFieldMask.isPasswordManagerApp(name: "Safari", bundleID: "com.apple.Safari"))

        // Only real macOS auth dialogs/sheets hold capture; browser tabs with "login"/"secret" never do.
        for kw in ["Authenticate", "Authentication Required", "Enter Your Password", "Unlock Keychain", "Unlock Vault"] {
            #expect(SecureFieldMask.matchesWindowPromptKeyword(kw), "Expected '\(kw)' to match window prompt keyword")
        }
        for title in ["Sign In to Acme", "Account Login - Google Chrome", "Secret Manager", "Passphrase Generator", "San Francisco Weather - Google Search"] {
            #expect(!SecureFieldMask.matchesWindowPromptKeyword(title), "Expected '\(title)' NOT to match window prompt keyword")
        }

        // Keyword heuristics apply only to text-input roles; page structure is never treated as a password field.
        for role in ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXPasswordField"] {
            #expect(SecureFieldMask.isTextInputRole(role))
        }
        for role in ["AXWebArea", "AXGroup", "AXButton", "AXStaticText"] {
            #expect(!SecureFieldMask.isTextInputRole(role))
        }
        // Focus is only uncertain when BOTH the system-wide and app-level AX queries failed.
        #expect(SecureFieldMask.isFocusQueryUncertain(systemQueryFailed: true, appQueryFailed: true))
        #expect(!SecureFieldMask.isFocusQueryUncertain(systemQueryFailed: true, appQueryFailed: false))
        #expect(!SecureFieldMask.isFocusQueryUncertain(systemQueryFailed: false, appQueryFailed: true))

        // Browser fails closed only when focus, role, and window all failed AND AX did not confirm 0 windows.
        #expect(SecureFieldMask.shouldHoldUnreadableBrowser(
            isBrowserOrAuth: true, resolvedFocus: false, sawReadableRole: false, hasWindow: false, confirmedNoWindows: false
        ))
        #expect(!SecureFieldMask.shouldHoldUnreadableBrowser(
            isBrowserOrAuth: true, resolvedFocus: false, sawReadableRole: false, hasWindow: true, confirmedNoWindows: false
        ))
        #expect(!SecureFieldMask.shouldHoldUnreadableBrowser(
            isBrowserOrAuth: true, resolvedFocus: false, sawReadableRole: false, hasWindow: false, confirmedNoWindows: true
        ))
        #expect(!SecureFieldMask.shouldHoldUnreadableBrowser(
            isBrowserOrAuth: true, resolvedFocus: false, sawReadableRole: true, hasWindow: false, confirmedNoWindows: false
        ))
        #expect(!SecureFieldMask.shouldHoldUnreadableBrowser(
            isBrowserOrAuth: false, resolvedFocus: false, sawReadableRole: false, hasWindow: false, confirmedNoWindows: false
        ))
    }

    @Test("AXInspector drops invisible/off-screen elements; NativeExecutor types in 16-unit chunks")
    func visibilityFilterAndTypingChunks() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        #expect(AXInspector.isVisibleElementFrame(RectBox(x: 100, y: 100, w: 80, h: 24), screenRects: screens))
        #expect(AXInspector.isVisibleElementFrame(RectBox(x: 1500, y: 50, w: 80, h: 24), screenRects: screens))
        #expect(!AXInspector.isVisibleElementFrame(RectBox(x: 100, y: 100, w: 3, h: 24), screenRects: screens))
        #expect(!AXInspector.isVisibleElementFrame(RectBox(x: 100, y: 100, w: 80, h: 0), screenRects: screens))
        #expect(!AXInspector.isVisibleElementFrame(RectBox(x: 100, y: 4000, w: 80, h: 24), screenRects: screens))
        #expect(!AXInspector.isVisibleElementFrame(RectBox(x: -500, y: 100, w: 80, h: 24), screenRects: screens))

        // A 40-char string becomes 3 CGEvents (16 + 16 + 8) instead of 40.
        let forty = String(repeating: "abcdefgh", count: 5)
        let chunks = NativeExecutor.unicodeTypingChunks(forty)
        #expect(chunks.map(\.count) == [16, 16, 8])
        #expect(String(utf16CodeUnits: chunks.flatMap { $0 }, count: forty.utf16.count) == forty)

        // Surrogate pairs and emoji sequences are never split across chunks.
        let emoji = String(repeating: "😀", count: 9)
        let emojiChunks = NativeExecutor.unicodeTypingChunks(emoji)
        #expect(emojiChunks.allSatisfy { $0.count <= 16 && $0.count % 2 == 0 })
        #expect(emojiChunks.flatMap { $0 }.count == emoji.utf16.count)
        #expect(NativeExecutor.unicodeTypingChunks("").isEmpty)
    }

    @Test("NativeExecutor validateExternalURL blocks private/reserved IPv4, IPv6, and shorthand IPs")
    func externalURLValidation() {
        let blocked = [
            "http://localhost/admin",
            "http://sub.localhost:8080/",
            "http://127.0.0.1/",
            "http://127.1/",
            "http://2130706433/",
            "http://0x7f000001/",
            "http://0177.0.0.1/",
            "http://010.0.0.1/",
            "http://10.0.0.1/",
            "http://172.16.0.1/",
            "http://172.31.255.254/",
            "http://192.168.1.1/",
            "http://169.254.169.254/latest/meta-data/",
            "http://100.64.0.1/",
            "http://100.127.255.254/",
            "http://0.0.0.0/",
            "http://0.1.2.3/",
            "http://[::1]/",
            "http://[::]/",
            "http://[fc00::1]/",
            "http://[fd12:3456::1]/",
            "http://[fe80::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[::ffff:7f00:1]/",
            "http://[2002:7f00:1::]/",
            "http://[2001:0:4136:e378:8000:63bf:3fff:fdd2]/",
            "http://[64:ff9b::127.0.0.1]/",
            "file:///etc/passwd",
            "javascript:alert(1)",
        ]
        for raw in blocked {
            #expect(NativeExecutor.validateExternalURL(raw) == nil, "Expected unsafe URL to be blocked: \(raw)")
        }

        let allowed = [
            "https://example.com/path?q=1",
            "https://1.1.1.1/",
            "https://172.32.0.1/",
            "https://100.128.0.1/",
            "https://[2606:4700:4700::1111]/",
        ]
        for raw in allowed {
            #expect(NativeExecutor.validateExternalURL(raw) != nil, "Expected public URL to be allowed: \(raw)")
        }
    }

    @Test("NativeExecutor Chrome profile_dir validation, readback mismatch, guide geometry, and immediate cancel")
    func nativeExecutorSafetyAndGuideFidelity() {
        #expect(NativeExecutor.isValidChromeProfileDir("Default", discoveredProfiles: []))
        #expect(NativeExecutor.isValidChromeProfileDir("Profile 1", discoveredProfiles: []))
        #expect(NativeExecutor.isValidChromeProfileDir("Profile 14", discoveredProfiles: []))
        #expect(!NativeExecutor.isValidChromeProfileDir("--gpu-sandbox", discoveredProfiles: []))
        #expect(!NativeExecutor.isValidChromeProfileDir("../Default", discoveredProfiles: []))
        #expect(!NativeExecutor.isValidChromeProfileDir("Profile abc", discoveredProfiles: []))

        #expect(NativeExecutor.evaluateReadback(expected: "hello world", actual: "completely different") == .mismatched("completely different"))
        #expect(NativeExecutor.evaluateReadback(expected: "hello world", actual: "hello world") == .matched("hello world"))
        #expect(NativeExecutor.evaluateReadback(expected: "hello world", actual: nil) == .unavailable)

        let circle = NativeExecutor.resolveGuideOverlay(
            args: ["shape": "circle", "x": 300, "y": 200, "radius": 45, "label": "Click here"],
            targetFrame: nil,
            defaultLabel: "annotate"
        )
        #expect(circle.box == RectBox(x: 255, y: 155, w: 90, h: 90))
        #expect(circle.point == CGPoint(x: 300, y: 200))

        let hi = NativeExecutor.resolveGuideOverlay(
            args: ["shape": "highlight", "x": 100, "y": 120, "w": 320, "h": 64, "label": "Box"],
            targetFrame: nil,
            defaultLabel: "annotate"
        )
        #expect(hi.box == RectBox(x: 100, y: 120, w: 320, h: 64))

        let arrow = NativeExecutor.resolveGuideOverlay(
            args: ["shape": "arrow", "x": 20, "y": 40, "x2": 400, "y2": 300, "label": "Look"],
            targetFrame: nil,
            defaultLabel: "annotate"
        )
        #expect(arrow.fromPoint == CGPoint(x: 20, y: 40))
        #expect(arrow.point == CGPoint(x: 400, y: 300))

        // Immediate cancellation halts wait immediately
        NativeExecutor.requestCancellation()
        defer { NativeExecutor.clearCancellation() }
        let t0 = ProcessInfo.processInfo.systemUptime
        let emptySnap = LiveSnapshot(
            frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "",
            screenWidth: 1440, screenHeight: 900, elements: [], secureFieldHeld: false,
            frameHash: "no-ax", elementRefs: [:]
        )
        let res = NativeExecutor.execute(
            command: "wait",
            args: ["ms": 5000],
            mode: .background,
            snapshot: emptySnap,
            targetFrame: nil,
            expectedFrameHash: nil
        ) { _, _, _, _, _ in }
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(res.ok == false)
        #expect(elapsed < 0.5)
    }

    @Test("GlobalHotkeyAndKillSwitch mouse takeover triggers on >80px physical movement while driving")
    func mouseTakeoverKillSwitch() {
        let ks = GlobalHotkeyAndKillSwitch()
        // Non-driving movement never triggers
        #expect(!ks.processMouseSample(location: CGPoint(x: 100, y: 100), isSynthetic: false, isDriving: false, timestamp: 1.0))
        #expect(!ks.processMouseSample(location: CGPoint(x: 500, y: 500), isSynthetic: false, isDriving: false, timestamp: 1.1))

        // Synthetic jump while driving re-anchors and never triggers
        #expect(!ks.processMouseSample(location: CGPoint(x: 200, y: 200), isSynthetic: true, isDriving: true, timestamp: 2.0))
        #expect(!ks.processMouseSample(location: CGPoint(x: 600, y: 600), isSynthetic: true, isDriving: true, timestamp: 2.05))

        // Small physical movement <= 80px from anchor does not trigger
        #expect(!ks.processMouseSample(location: CGPoint(x: 650, y: 630), isSynthetic: false, isDriving: true, timestamp: 2.10))

        // Physical movement > 80px while driving triggers takeover immediately!
        #expect(ks.processMouseSample(location: CGPoint(x: 720, y: 600), isSynthetic: false, isDriving: true, timestamp: 2.15))
    }

    @Test("GlobalHotkeyAndKillSwitch ignores held-key Esc auto-repeat and needs two distinct presses within 1 s")
    func escapeKeyRepeatIgnored() {
        let ks = GlobalHotkeyAndKillSwitch()
        // Holding Esc: one real press followed by a stream of auto-repeats never triggers the kill switch
        #expect(!ks.processEscapeKeyDown(isRepeat: false, timestamp: 10.0))
        for i in 1...20 {
            #expect(!ks.processEscapeKeyDown(isRepeat: true, timestamp: 10.0 + Double(i) * 0.03))
        }
        // A genuine second press within 1 s fires, then the state resets
        #expect(ks.processEscapeKeyDown(isRepeat: false, timestamp: 10.5))
        #expect(!ks.processEscapeKeyDown(isRepeat: false, timestamp: 10.6))
        // Presses more than 1 s apart never fire
        #expect(!ks.processEscapeKeyDown(isRepeat: false, timestamp: 12.0))
    }

    @Test("Command Pill is ⌥Space with a ⌘⇧O backup, and Right Option Push-to-Talk waits 180 ms and never fires for ⌥Space")
    func optionSpaceCommandPillAndPushToTalkCoordination() {
        // Carbon values: kVK_Space 49 + optionKey 0x0800; kVK_ANSI_O 31 + cmdKey 0x0100 | shiftKey 0x0200.
        let primary = GlobalHotkeyAndKillSwitch.commandPillChord
        #expect(primary.keyCode == 49 && primary.modifiers == 0x0800)
        let backup = GlobalHotkeyAndKillSwitch.commandPillBackupChord
        #expect(backup.keyCode == 31 && backup.modifiers == 0x0300)

        // The legacy engine never treats ⌥Space as Push-to-Talk, and its default no longer claims it.
        let ks = GlobalHotkeyAndKillSwitch()
        ks.pushToTalk = PushToTalkConfig.default
        #expect(ks.processPushToTalk(keyCode: 49, phase: .keyDown, isRepeat: false, flags: .option, isSynthetic: false) == nil)

        // Hold-and-tap (⌥ down, Space down inside 180 ms): never activates and never reports a release.
        #expect(PushToTalkHoldGate.activationDelay == 0.180)
        var chord = PushToTalkHoldGate()
        let chordStarted = chord.modifierDown()
        let chordCancelled = chord.otherKeyDown()
        let chordRestarted = chord.modifierDown()
        let chordActivated = chord.activationTimerFired()
        let chordReleased = chord.modifierUp()
        #expect(chordStarted && chordCancelled)
        #expect(!chordRestarted && !chordActivated && !chordReleased)
        #expect(chord.phase == .idle)

        // A pure hold activates when the timer fires, survives other keys, and releases with the modifier.
        var hold = PushToTalkHoldGate()
        let holdStarted = hold.modifierDown()
        let holdActivated = hold.activationTimerFired()
        let holdCancelled = hold.otherKeyDown()
        #expect(holdStarted && holdActivated && !holdCancelled)
        #expect(hold.phase == .active)
        let holdReleased = hold.modifierUp()
        #expect(holdReleased)

        // A tap shorter than 180 ms never starts it, even if the timer fires late.
        var tap = PushToTalkHoldGate()
        let tapStarted = tap.modifierDown()
        let tapReleased = tap.modifierUp()
        let tapActivated = tap.activationTimerFired()
        #expect(tapStarted && !tapReleased && !tapActivated)
    }

    @Test("NativeExecutor clamps oversized LLM scroll/wait arguments instead of trapping")
    func nativeExecutorArgumentClamping() {
        let huge = NativeExecutor.clampedScrollDeltas(["dx": 1e20, "dy": 3_000_000_000])
        #expect(huge.dx == 2000 && huge.dy == 2000)

        let hugeNegative = NativeExecutor.clampedScrollDeltas(["dx": -1e20, "dy": NSNumber(value: -3_000_000_000 as Int64)])
        #expect(hugeNegative.dx == -2000 && hugeNegative.dy == -2000)

        let ordinary = NativeExecutor.clampedScrollDeltas(["dx": 3.4, "dy": -12])
        #expect(ordinary.dx == 3 && ordinary.dy == -12)

        // Non-finite and missing values fall back to the defaults (dx 0, dy -6)
        let nonFinite = NativeExecutor.clampedScrollDeltas(["dx": Double.nan, "dy": Double.infinity])
        #expect(nonFinite.dx == 0 && nonFinite.dy == -6)
        let missing = NativeExecutor.clampedScrollDeltas([:])
        #expect(missing.dx == 0 && missing.dy == -6)

        #expect(NativeExecutor.clampedWaitMilliseconds(["ms": 1e20]) == 60_000)
        #expect(NativeExecutor.clampedWaitMilliseconds(["ms": -5]) == 0)
        #expect(NativeExecutor.clampedWaitMilliseconds([:]) == 500)

        // Dry-run previews never post input and label themselves as a preview
        let emptySnap = LiveSnapshot(
            frontApp: "", bundleID: "", pid: 0, windowTitle: "", activeURL: "",
            screenWidth: 1440, screenHeight: 900, elements: [], secureFieldHeld: false,
            frameHash: "no-ax", elementRefs: [:]
        )
        let preview = NativeExecutor.execute(
            command: "scroll",
            args: ["dx": 1e20, "dy": 3_000_000_000],
            mode: .dryRun,
            snapshot: emptySnap,
            targetFrame: nil,
            expectedFrameHash: nil
        ) { _, _, _, _, _ in }
        #expect(preview.ok && preview.detail == "Preview: scroll")
    }

    @Test("AXInspector element matching enforces role and name for #N ids")
    func axElementMatchingEnforcesRoleAndName() {
        let els = [
            AXElementSnapshot(id: "#1", role: "AXButton", name: "Send", title: "Send", frame: nil),
            AXElementSnapshot(id: "#2", role: "AXTextField", name: "Send to", title: "", frame: nil),
            AXElementSnapshot(id: "#3", role: "AXButton", name: "Alex (alex@example.com)", title: "", frame: nil),
        ]
        // Matching id + role + name resolves directly
        #expect(AXInspector.matchElement(elementId: "#1", role: "AXButton", name: "Send", in: els)?.id == "#1")
        // Stale id whose element no longer matches the requested name falls back to a role-enforced name search
        #expect(AXInspector.matchElement(elementId: "#2", role: "AXButton", name: "Send", in: els)?.id == "#1")
        // Role mismatch never resolves, even when the name matches
        #expect(AXInspector.matchElement(elementId: nil, role: "AXCheckBox", name: "Send", in: els) == nil)
        // Substring pass also honors role (the text field is not a button)
        #expect(AXInspector.matchElement(elementId: nil, role: "AXButton", name: "alex@example.com", in: els)?.id == "#3")
        #expect(AXInspector.matchElement(elementId: nil, role: "AXButton", name: "Send to", in: els) == nil)
        // An id alone with a mismatching role does not guess
        #expect(AXInspector.matchElement(elementId: "#2", role: "AXButton", name: nil, in: els) == nil)
    }

    @Test("FlightArc upward quadratic Bézier endpoints and 12-dot silk trail")
    func flightArcGeometry() {
        let start = CGPoint(x: 100, y: 400)
        let end = CGPoint(x: 700, y: 360)
        let arc = FlightArc(start: start, end: end, startedAt: 10.0)

        // Control point arches upward (smaller Y in screen space)
        #expect(arc.control.y < min(start.y, end.y))
        #expect(arc.point(at: 0.0) == start)
        #expect(arc.point(at: 1.0) == end)

        let mid = arc.point(at: 0.5)
        #expect(mid.y < min(start.y, end.y))

        let trail = arc.trailDots(at: 0.65, count: 12)
        #expect(trail.count == 12)
        #expect(trail.first!.opacity > trail.last!.opacity)
    }

    @Test("VoiceEngine resolveBestLocale picks regional global locales, script subtags, and user override")
    func voiceGlobalLocaleResolution() {
        let supported = ["en-US", "en-IN", "en-GB", "hi-IN", "fr-FR", "ja-JP"]

        // Indian English user gets en-IN automatically (not hardcoded en-US!)
        #expect(
            VoiceEngine.resolveBestLocale(
                preferredLanguages: ["en-IN", "hi-IN"],
                currentLocale: "en_IN",
                supportedLocales: supported
            ) == "en-IN"
        )

        // Script subtag like en-Latn-IN compacts cleanly to en-IN
        #expect(
            VoiceEngine.resolveBestLocale(
                preferredLanguages: ["en-Latn-IN"],
                currentLocale: "en_US",
                supportedLocales: supported
            ) == "en-IN"
        )

        // Explicit user override wins over OS preferred languages
        #expect(
            VoiceEngine.resolveBestLocale(
                override: "en_GB",
                preferredLanguages: ["en-US"],
                currentLocale: "en_US",
                supportedLocales: supported
            ) == "en-GB"
        )

        // Non-English regional match (Japanese / French) & strict preference priority (ja-US beats secondary en-US!)
        #expect(
            VoiceEngine.resolveBestLocale(
                preferredLanguages: ["ja-US", "en-US"],
                currentLocale: "en_US",
                supportedLocales: supported
            ) == "ja-JP"
        )

        // Bare override ("hi") wins over lower-priority preferredLanguages ("en-IN") and picks standard hi-IN deterministically!
        #expect(
            VoiceEngine.resolveBestLocale(
                override: "hi",
                preferredLanguages: ["en-IN"],
                currentLocale: "en_IN",
                supportedLocales: ["hi-IN-translit", "hi-Latn", "hi-IN", "en-IN", "en-US"]
            ) == "hi-IN"
        )

        // ICU @calendar=... suffix stripped cleanly so en_IN@calendar=gregorian matches en-IN
        #expect(
            VoiceEngine.resolveBestLocale(
                preferredLanguages: [],
                currentLocale: "en_IN@calendar=gregorian",
                supportedLocales: supported
            ) == "en-IN"
        )

        // Unsupported region falls back cleanly to language or en-US
        #expect(
            VoiceEngine.resolveBestLocale(
                preferredLanguages: ["en-ZZ"],
                currentLocale: "en_ZZ",
                supportedLocales: supported
            ) == "en-US"
        )
        #expect(VoiceEngine.defaultContextualHints.contains("DSA"))
        #expect(VoiceEngine.defaultContextualHints.contains("OxEarth"))
        #expect(VoiceEngine.defaultContextualHints.contains("Hey Earth"))
    }

    @Test("VoiceEngine strict Hey Earth wake-phrase detection and smart clause-aware silence delay")
    func voiceWakeWordAndSmartEndpointing() {
        // Exact "Hey Earth" variants match cleanly
        #expect(VoiceEngine.extractAfterWakePhrase("Hey Earth") == "")
        #expect(VoiceEngine.extractAfterWakePhrase("hey, earth") == "")
        #expect(VoiceEngine.extractAfterWakePhrase("Hey Earth open Safari") == "open Safari")
        #expect(VoiceEngine.extractAfterWakePhrase("hey, earth, what is the weather today") == "what is the weather today")
        #expect(VoiceEngine.extractAfterWakePhrase("okay hey earth check my notes") == "check my notes")

        // MUST reject everything else — ONLY "Hey Earth" wakes OxEarth!
        #expect(VoiceEngine.extractAfterWakePhrase("earth") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("hey") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("hey siri open safari") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("hello earth") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("the earth is round") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("hey there how are you") == nil)
        #expect(VoiceEngine.extractAfterWakePhrase("hey earthly") == nil)

        // Smart sentence-aware silence delay: incomplete connectors get an extended 1.5s pause, finished sentences 0.95s.
        #expect(VoiceEngine.recommendedSilenceDelay(for: "open chrome and") == 1.5)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "open notes then") == 1.5)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "search for") == 1.5)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "open safari") == 0.95)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "what is the weather in Bengaluru") == 0.95)
        // Normal sentence-ending words are NOT connectors, so "please" / "you" / "do" never stall the endpoint.
        #expect(VoiceEngine.recommendedSilenceDelay(for: "open Safari please") == 0.95)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "what can I do for you") == 0.95)
        #expect(VoiceEngine.recommendedSilenceDelay(for: "is that so") == 0.95)
    }

    @Test("EnergyVADState adapts to a -35 dBFS fan hum and closes via noise escape instead of hanging forever")
    func energyVADNoiseEscape() {
        let dt = 2048.0 / 48_000.0
        var vad = EnergyVADState()
        #expect(vad.noiseFloorDb == -55.0)
        #expect(vad.voicedThresholdDb == -43.0)

        // A quiet room stays silent and the floor drifts toward it (EMA 0.95 / 0.05).
        let quiet = vad.process(rmsDb: -60, dt: dt)
        #expect(quiet == .silence(duration: dt))
        #expect(abs(vad.noiseFloorDb - (0.95 * -55.0 + 0.05 * -60.0)) < 1e-9)

        // Speech varying by more than 6 dB never looks like steady noise, so it stays voiced.
        for i in 0..<14 {
            let event = vad.process(rmsDb: i.isMultiple(of: 2) ? -14.0 : -26.0, dt: dt)
            #expect(event == .speech)
        }
        #expect(vad.peakDb == -14.0)

        // The user stops, but a MacBook fan keeps the mic near -35 dBFS (above the -43 dBFS voiced threshold).
        var events: [EnergyVADState.Event] = []
        var elapsed = 0.0
        var endedAt: Double?
        while elapsed < 3.0 {
            let event = vad.process(rmsDb: events.count.isMultiple(of: 2) ? -34.5 : -35.5, dt: dt)
            elapsed += dt
            events.append(event)
            if event == .ended {
                endedAt = elapsed
                break
            }
        }
        // Noise escape closes the utterance after ~0.75 s of steady hum instead of never.
        #expect(endedAt != nil)
        if let endedAt {
            #expect(endedAt >= 0.75 && endedAt < 1.0)
        }
        #expect(events.dropLast().allSatisfy { $0 == .speech })

        // The hum became part of the noise floor: it no longer counts as voiced, while a real voice still does.
        #expect(vad.noiseFloorDb >= -35.0 && vad.noiseFloorDb <= -34.0)
        #expect(vad.voicedThresholdDb > -30.0)
        let hum = vad.process(rmsDb: -35.0, dt: dt)
        if case .silence = hum {} else { Issue.record("Hum must read as silence after the escape, got \(hum)") }
        let voice = vad.process(rmsDb: -12.0, dt: dt)
        #expect(voice == .speech)
    }

    @Test("EnergyVADState keeps sustained loud speech open and clamps the voiced threshold")
    func energyVADKeepsRealSpeechOpen() {
        let dt = 0.043
        var vad = EnergyVADState()
        // A held vowel is steady but sits AT the peak (not 10 dB below it), so it must never end.
        for _ in 0..<60 {
            let event = vad.process(rmsDb: -20, dt: dt)
            #expect(event == .speech)
        }
        // Voiced = db > max(-45, floor + 12).
        #expect(EnergyVADState(noiseFloorDb: -80).voicedThresholdDb == -45.0)
        #expect(EnergyVADState(noiseFloorDb: -30).voicedThresholdDb == -18.0)
    }

    @Test("VoiceEngine auto-submit ceilings, duplicate-callback normalization and Hey Earth carry merge")
    func voiceAutoSubmitAndCarryMerge() {
        // NEVER cuts off a voiced speaker at 1.85 s or 20 s!
        #expect(!VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 1.85, quietFor: 0, sinceStart: 4, neededSilence: 1.6))
        #expect(!VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 0.1, quietFor: 0, sinceStart: 20, neededSilence: 1.6))
        // Still does not submit while mic is active even past neededSilence.
        #expect(!VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 1.7, quietFor: 0.2, sinceStart: 4, neededSilence: 1.6))
        // Submits cleanly once mic has been quiet for neededSilence AND no new word arrived.
        #expect(VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 1.65, quietFor: 1.65, sinceStart: 4, neededSilence: 1.6))
        // A dangling mid-clause waits the longer clause delay (2.6 s) before submitting.
        #expect(!VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 1.8, quietFor: 1.8, sinceStart: 4, neededSilence: 2.6))
        #expect(VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 2.65, quietFor: 2.65, sinceStart: 4, neededSilence: 2.6))
        // Noisy-room safety net only triggers after 4.5 s of zero new words (never cutting off mid-thought!).
        #expect(VoiceEngine.shouldAutoSubmit(sinceLastNewWord: 4.6, quietFor: 0, sinceStart: 8, neededSilence: 1.6))

        // Apple Speech formatting-only callbacks normalize to identical text, so they never reschedule the timer.
        #expect(VoiceEngine.normalizedTranscript("Open Safari.") == VoiceEngine.normalizedTranscript("open  safari"))
        #expect(VoiceEngine.normalizedTranscript("Don't stop") == "dont stop")
        #expect(VoiceEngine.normalizedTranscript("open Safari and") != VoiceEngine.normalizedTranscript("open Safari"))

        // Replayed pre-roll must never duplicate words already heard by the standby recognizer.
        #expect(VoiceEngine.mergeWakeCarry(prefix: "open", spoken: "Open Safari") == "Open Safari")
        #expect(VoiceEngine.mergeWakeCarry(prefix: "open Safari", spoken: "") == "open Safari")
        #expect(VoiceEngine.mergeWakeCarry(prefix: "open Safari", spoken: "open") == "open Safari")
        #expect(VoiceEngine.mergeWakeCarry(prefix: "open Safari and", spoken: "and search cats") == "open Safari and search cats")
        #expect(VoiceEngine.mergeWakeCarry(prefix: "", spoken: "check my notes") == "check my notes")
        #expect(VoiceEngine.mergeWakeCarry(prefix: "open Safari", spoken: "play music") == "open Safari play music")
        #expect(VoiceEngine.stripWakeRemnant("Earth, open Safari") == "open Safari")
        #expect(VoiceEngine.stripWakeRemnant("hey earth open Safari") == "open Safari")
        #expect(VoiceEngine.stripWakeRemnant("Earth") == "")
        #expect(VoiceEngine.stripWakeRemnant("open the earth map") == "open the earth map")
    }

    @Test("KeyRegistry, CoordinateMapper multi-display negative origin, ProcessIdentity and SecureFieldMask pixel blackout")
    func v3CoreSystemsParity() {
        // KeyRegistry covers pagedown/home/end/F1-F12/punctuation/aliases & cmd++ / cmd+-
        #expect(KeyRegistry.parse("pagedown")?.keyCode == 121)
        #expect(KeyRegistry.parse("pgdn")?.keyCode == 121)
        #expect(KeyRegistry.parse("pageup")?.keyCode == 116)
        #expect(KeyRegistry.parse("home")?.keyCode == 115)
        #expect(KeyRegistry.parse("end")?.keyCode == 119)
        #expect(KeyRegistry.parse("forwarddelete")?.keyCode == 117)
        #expect(KeyRegistry.parse("f12")?.keyCode == 111)
        #expect(KeyRegistry.parse("cmd++") != nil)
        #expect(KeyRegistry.parse("cmd+-") != nil)

        // CoordinateMapper handles negative secondary display origin (-1920, 0) & Retina scaling cleanly
        let leftDisplay = DisplayGeometry(
            displayID: 2,
            originX: -1920,
            originY: 0,
            logicalWidth: 1920,
            logicalHeight: 1080,
            backingScale: 2.0,
            isMain: false
        )
        let mapped = CoordinateMapper.toGlobal(shotX: 640, shotY: 360, shotWidth: 1280, shotHeight: 720, display: leftDisplay)
        #expect(mapped.x < -900 && mapped.x > -1000)
        #expect(mapped.y > 530 && mapped.y < 550)

        // ProcessIdentity matches current process cleanly
        let me = ProcessIdentity(pid: getpid())
        #expect(me != nil)
        if let me {
            #expect(ProcessIdentity.isAlive(matching: me))
        }

        // InjectedInputTracker cooldown flags recent synthetic window
        InjectedInputTracker.shared.markInjecting()
        InjectedInputTracker.shared.finishInjecting()
        #expect(InjectedInputTracker.shared.isInjectingOrRecent())
    }

    private func resolveBrain(
        env: [String: String] = [:],
        installed: Set<String>,
        resources: String? = "/Applications/OxEarth.app/Contents/Resources",
        bundlePath: String = "/Applications/OxEarth.app",
        plistRoot: String? = nil
    ) -> BrainLaunchSpec {
        BrainBridge.resolveBrainLaunchSpec(
            env: env.merging(["PATH": "/usr/bin:/bin"]) { given, _ in given },
            bundleResourceURL: resources.map { URL(fileURLWithPath: $0, isDirectory: true) },
            bundlePath: bundlePath,
            infoDictionary: plistRoot.map { ["OxEarthRepoRoot": $0] },
            currentDirectory: URL(fileURLWithPath: "/Users/dev/work", isDirectory: true),
            homeDirectory: URL(fileURLWithPath: "/Users/dev", isDirectory: true),
            isExecutable: { installed.contains($0) }
        )
    }

    @Test("Brain launch priority: OXEARTH_REPO_ROOT > bundled standalone Python > dev checkout > ~/.oxearth")
    func brainLaunchResolutionPriority() {
        let bundledPython = "/Applications/OxEarth.app/Contents/Resources/brain/python/bin/python3"
        let override = "/Users/dev/oxearth/.venv/bin/oxearth"
        let devEngines: Set<String> = [
            "/Users/dev/plist-root/.venv/bin/oxearth",
            "/Users/dev/checkout/.venv/bin/oxearth",
            "/Users/dev/work/.venv/bin/oxearth",
        ]

        // The explicit override beats a bundled brain, and its flows stay in the checkout.
        let overridden = resolveBrain(env: ["OXEARTH_REPO_ROOT": "/Users/dev/oxearth"], installed: [bundledPython, override])
        #expect(overridden.executable.path == override)
        #expect(overridden.arguments == ["serve", "--port", "0", "--flows-dir", "/Users/dev/oxearth/flows", "--exit-on-eof"])
        #expect(overridden.workingDirectory.path == "/Users/dev/oxearth")
        #expect(overridden.extraEnv["PATH"] == "/Users/dev/oxearth/.venv/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")

        // A bundled brain beats every development location.
        let bundled = resolveBrain(installed: devEngines.union([bundledPython]), plistRoot: "/Users/dev/plist-root")
        #expect(bundled.executable.path == bundledPython)

        // Without a runnable bundled Python the dev locations apply in order: plist, ancestor, cwd, ~/.oxearth.
        let devBundlePath = "/Users/dev/checkout/app/build/OxEarth.app"
        func devRoot(_ installed: Set<String>, plistRoot: String? = nil) -> String {
            resolveBrain(installed: installed, resources: devBundlePath + "/Contents/Resources",
                         bundlePath: devBundlePath, plistRoot: plistRoot).workingDirectory.path
        }
        #expect(devRoot(devEngines, plistRoot: "/Users/dev/plist-root") == "/Users/dev/plist-root")
        #expect(devRoot(devEngines) == "/Users/dev/checkout")
        #expect(devRoot(["/Users/dev/work/.venv/bin/oxearth"]) == "/Users/dev/work")
        let fallback = resolveBrain(installed: [])
        #expect(fallback.executable.path == "/Users/dev/.oxearth/.venv/bin/oxearth")
        #expect(fallback.workingDirectory.path == "/Users/dev/.oxearth")
    }

    @Test("Bundled brain runs isolated Python from the app with its own site-packages and a private flows folder")
    func bundledBrainLaunchSpec() throws {
        let brain = "/Applications/OxEarth.app/Contents/Resources/brain"
        let spec = resolveBrain(env: ["PATH": ""], installed: ["\(brain)/python/bin/python3"])

        #expect(spec.executable.path == "\(brain)/python/bin/python3")
        #expect(spec.arguments == ["-I", "-m", "oxearth", "serve", "--port", "0",
                                   "--flows-dir", "/Users/dev/.oxearth/flows", "--exit-on-eof"])
        #expect(spec.workingDirectory.path == "/Users/dev/.oxearth")
        #expect(spec.flowsDirectory?.path == "/Users/dev/.oxearth/flows")
        #expect(spec.extraEnv == [
            "PATH": "/opt/homebrew/bin:/usr/local/bin",
            "PYTHONHOME": "\(brain)/python",
            "PYTHONPATH": "\(brain)/site-packages",
            "PYTHONDONTWRITEBYTECODE": "1",
        ])

        let home = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/brain-launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let local = BrainLaunchSpec(
            executable: spec.executable,
            arguments: ["serve", "--flows-dir", home.appendingPathComponent(".oxearth/flows").path],
            workingDirectory: home.appendingPathComponent(".oxearth"),
            extraEnv: [:]
        )
        try BrainBridge.prepareLaunchDirectories(for: local)
        for dir in [local.workingDirectory, try #require(local.flowsDirectory)] {
            let mode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o700)
        }
    }

    @Test("NativeExecutor routes browsers/canvases to HID while keeping native AppKit apps on zero-cursor background mode, and interpolates smooth drag paths")
    func browserHIDRoutingAndPathInterpolation() {
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.google.Chrome", appName: "Google Chrome"))
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "org.mozilla.firefox", appName: "Firefox"))
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.Safari", appName: "Safari"))
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.freeform", appName: "Freeform"))
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.figma.Desktop", appName: "Figma"))

        // Native AppKit apps MUST stay on pure background mode (zero cursor movement), including "Archive Utility" (must NOT match "arc").
        #expect(!NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.Notes", appName: "Notes"))
        #expect(!NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.finder", appName: "Finder"))
        #expect(!NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.TextEdit", appName: "TextEdit"))
        #expect(!NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "com.apple.archiveutility", appName: "Archive Utility"))
        #expect(NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: "company.thebrowser.Browser", appName: "Arc"))
        #expect(!NativeExecutor.requiresPhysicalHIDForCanvasOrBrowser(bundleID: nil, appName: "FixtureApp"))

        // Web editor overlap check accepts reformatted code pastes and rejects unrelated 1-char mutations.
        #expect(NativeExecutor.hasMeaningfulWebEditorOverlap(
            expected: "def coin_change(coins, amount):\n    return 0",
            actual: "def coin_change(coins, amount):\n  return 0\n",
            before: "# Online Python compiler"
        ))
        #expect(!NativeExecutor.hasMeaningfulWebEditorOverlap(
            expected: "def coin_change(coins, amount):\n    return 0",
            actual: "x",
            before: ""
        ))
        #expect(!NativeExecutor.hasMeaningfulWebEditorOverlap(
            expected: "hello",
            actual: "hello",
            before: "hello"
        ))

        // Overlay geometry preserves explicit (x, y, w, h) for box and ellipse shapes.
        let boxOv = NativeExecutor.resolveGuideOverlay(
            args: ["shape": "box", "x": 10, "y": 20, "w": 240, "h": 90, "label": "API"],
            targetFrame: nil, defaultLabel: "box"
        )
        #expect(boxOv.box == RectBox(x: 10, y: 20, w: 240, h: 90))
        let ellOv = NativeExecutor.resolveGuideOverlay(
            args: ["shape": "ellipse", "x": 30, "y": 40, "w": 180, "h": 60, "label": "DB"],
            targetFrame: nil, defaultLabel: "ellipse"
        )
        #expect(ellOv.box == RectBox(x: 30, y: 40, w: 180, h: 60))

        // Path interpolation produces smooth intermediate drag steps, keeps endpoints exact, and respects cap.
        let line = NativeExecutor.interpolatePath([CGPoint(x: 0, y: 0), CGPoint(x: 120, y: 0)], stepDistance: 12)
        #expect(line.first == CGPoint(x: 0, y: 0))
        #expect(line.last == CGPoint(x: 120, y: 0))
        #expect(line.count == 11)

        let longPoly = (0...40).map { CGPoint(x: CGFloat($0) * 100, y: 0) }
        let capped = NativeExecutor.interpolatePath(longPoly, stepDistance: 10, maxEvents: 60)
        #expect(capped.count == 60)
        #expect(capped.first == longPoly.first)
        #expect(capped.last == longPoly.last)

        // Window occlusion stack detects foreign windows in front of target, skipping own overlay & alpha=0 windows.
        let stack: [NativeExecutor.WindowStackItem] = [
            .init(ownerPID: 999, ownerName: "OxEarth", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), alpha: 1.0),
            .init(ownerPID: 200, ownerName: "Ghost", bounds: CGRect(x: 0, y: 0, width: 500, height: 500), alpha: 0.0),
            .init(ownerPID: 300, ownerName: "Slack", bounds: CGRect(x: 100, y: 100, width: 400, height: 300), alpha: 1.0),
            .init(ownerPID: 100, ownerName: "Google Chrome", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), alpha: 1.0),
        ]
        #expect(NativeExecutor.findOccludingWindow(at: CGPoint(x: 200, y: 200), targetPID: 100, ownPID: 999, stack: stack) == "Slack")
        #expect(NativeExecutor.findOccludingWindow(at: CGPoint(x: 700, y: 200), targetPID: 100, ownPID: 999, stack: stack) == nil)

        // Full overlay shape kinds (including ellipse, box, step, label, clear/erase).
        #expect(DrawGeometry.shapeKind(for: "ellipse") == .circle)
        #expect(DrawGeometry.shapeKind(for: "box") == .box)
        #expect(DrawGeometry.shapeKind(for: "step") == .step)
        #expect(DrawGeometry.shapeKind(for: "label") == .label)
        #expect(DrawGeometry.shapeKind(for: "clear") == .erase)

        // Instant stop phrase detection (whole-utterance only) & sticky web-browser classification.
        #expect(VoiceEngine.isStopPhrase("stop"))
        #expect(VoiceEngine.isStopPhrase("Hey Earth stop here"))
        #expect(VoiceEngine.isStopPhrase("Cancel!"))
        #expect(VoiceEngine.isStopPhrase("रुको"))
        #expect(!VoiceEngine.isStopPhrase("stop the timer"))
        #expect(NativeExecutor.isWebBrowser(bundleID: "com.google.Chrome", appName: "Google Chrome"))
        #expect(NativeExecutor.isWebBrowser(bundleID: "com.apple.Safari", appName: "Safari"))
        #expect(!NativeExecutor.isWebBrowser(bundleID: "com.apple.freeform", appName: "Freeform"))
        #expect(!NativeExecutor.isWebBrowser(bundleID: "com.apple.Notes", appName: "Notes"))
    }
}
