import AppKit
import Carbon
import CoreGraphics
import Foundation
import OxEarthCore

/// Hold-to-talk hotkey. `keyCode == nil` means a modifier-only chord (for example holding `fn`).
public struct PushToTalkConfig: Equatable, Sendable {
    public var keyCode: UInt16?
    public var modifiers: KeyModifiers
    public var isEnabled: Bool

    public init(keyCode: UInt16?, modifiers: KeyModifiers, isEnabled: Bool = true) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isEnabled = isEnabled
    }

    /// Hold `fn`. Option + Space belongs to the Command Pill, so a held modifier is the safe default.
    public static let `default` = PushToTalkConfig(keyCode: nil, modifiers: .function)

    public static let enabledDefaultsKey = "oxearth.pushToTalk.enabled"
    /// Human-readable combo such as `option+space`, `ctrl+shift+t` or `fn`. Wins over the numeric keys below.
    public static let comboDefaultsKey = "oxearth.pushToTalk.combo"
    /// Virtual key code; `-1` means modifier-only.
    public static let keyCodeDefaultsKey = "oxearth.pushToTalk.keyCode"
    /// Raw `KeyModifiers` value.
    public static let modifiersDefaultsKey = "oxearth.pushToTalk.modifiers"

    /// Parses `option+space`, `cmd+shift+;` or a modifier-only chord like `fn`.
    public static func parse(combo: String) -> PushToTalkConfig? {
        if let parsed = KeyRegistry.parse(combo) {
            return PushToTalkConfig(keyCode: parsed.keyCode, modifiers: parsed.effectiveModifiers)
        }
        if let mods = KeyRegistry.parseModifiersOnly(combo), !mods.isEmpty {
            return PushToTalkConfig(keyCode: nil, modifiers: mods)
        }
        return nil
    }

    public static func load(from defaults: UserDefaults = .standard) -> PushToTalkConfig {
        var config = PushToTalkConfig.default
        if let combo = defaults.string(forKey: comboDefaultsKey), let parsed = parse(combo: combo) {
            config = parsed
        } else if defaults.object(forKey: keyCodeDefaultsKey) != nil || defaults.object(forKey: modifiersDefaultsKey) != nil {
            let code = defaults.object(forKey: keyCodeDefaultsKey) != nil
                ? defaults.integer(forKey: keyCodeDefaultsKey)
                : (PushToTalkConfig.default.keyCode.map { Int($0) } ?? -1)
            let mods = defaults.object(forKey: modifiersDefaultsKey) != nil
                ? KeyModifiers(rawValue: UInt64(max(0, defaults.integer(forKey: modifiersDefaultsKey)))).intersection(.all)
                : PushToTalkConfig.default.modifiers
            if code < 0 {
                if !mods.isEmpty { config = PushToTalkConfig(keyCode: nil, modifiers: mods) }
            } else if code <= Int(UInt16.max) {
                config = PushToTalkConfig(keyCode: UInt16(code), modifiers: mods)
            }
        }
        if defaults.object(forKey: enabledDefaultsKey) != nil {
            config.isEnabled = defaults.bool(forKey: enabledDefaultsKey)
        }
        return config
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.comboDefaultsKey)
        defaults.set(keyCode.map { Int($0) } ?? -1, forKey: Self.keyCodeDefaultsKey)
        defaults.set(Int(modifiers.rawValue), forKey: Self.modifiersDefaultsKey)
        defaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
    }
}

/// Which kind of keyboard event a push-to-talk sample came from.
public enum PushToTalkPhase: Sendable {
    case keyDown, keyUp, flagsChanged
}

public enum PushToTalkTransition: Equatable, Sendable {
    case pressed, released
}

/// Debounces a held-modifier Push-to-Talk (Right Option by default) so a hold-and-tap chord such as `⌥Space`
/// never starts it. The caller owns the timer: start it when `modifierDown()` returns `true`, feed `activationDelay`
/// of pure modifier hold into `activationTimerFired()`, and report any other key through `otherKeyDown()`.
public struct PushToTalkHoldGate: Equatable, Sendable {
    /// How long the modifier must be held alone before Push-to-Talk starts.
    public static let activationDelay: TimeInterval = 0.180

    public enum Phase: Equatable, Sendable {
        case idle, pending, active, suppressed
    }

    public private(set) var phase: Phase = .idle

    public init() {}

    /// The modifier went down. Returns `true` when the activation timer should start.
    @discardableResult
    public mutating func modifierDown() -> Bool {
        guard phase == .idle else { return false }
        phase = .pending
        return true
    }

    /// Another key went down. A pending hold is dropped until the modifier is released; an active one is left alone.
    /// Returns `true` when a pending hold was cancelled.
    @discardableResult
    public mutating func otherKeyDown() -> Bool {
        guard phase == .pending else { return false }
        phase = .suppressed
        return true
    }

    /// The activation timer fired. Returns `true` when Push-to-Talk should start now.
    public mutating func activationTimerFired() -> Bool {
        guard phase == .pending else { return false }
        phase = .active
        return true
    }

    /// The modifier came up. Returns `true` when an active Push-to-Talk must be released.
    @discardableResult
    public mutating func modifierUp() -> Bool {
        let wasActive = phase == .active
        phase = .idle
        return wasActive
    }
}

/// Tap callback: no captures allowed, so the instance travels through `userInfo`.
private let killSwitchTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    if let userInfo {
        let instance = Unmanaged<GlobalHotkeyAndKillSwitch>.fromOpaque(userInfo).takeUnretainedValue()
        instance.handleTapEvent(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}

/// All mutable state is only touched on the main thread (event tap, hotkey handler and NSEvent monitors all deliver there).
public final class GlobalHotkeyAndKillSwitch: @unchecked Sendable {
    public static let mouseTakeoverThresholdPx: CGFloat = 80.0
    /// Physical scroll distance (points, within 0.8 s) that counts as the user taking over while driving.
    public static let scrollTakeoverThresholdPx: Double = 40.0

    /// A Carbon hotkey: virtual key code plus Carbon modifier mask.
    public struct CarbonChord: Equatable, Sendable {
        public let keyCode: UInt32
        public let modifiers: UInt32
    }

    /// Primary Command Pill hotkey: `⌥Space`. Carbon swallows the keystroke, so it never types a non-breaking space.
    public static let commandPillChord = CarbonChord(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
    /// Conflict-free backup Command Pill hotkey: `⌘⇧O`.
    public static let commandPillBackupChord = CarbonChord(keyCode: UInt32(kVK_ANSI_O), modifiers: UInt32(cmdKey | shiftKey))

    private static let hotKeySignature = OSType(0x4F58_484B) // "OXHK"
    private enum HotKeyID {
        static let primary: UInt32 = 1
        static let backup: UInt32 = 2
    }

    private var hotKeyRef: EventHotKeyRef?
    private var backupHotKeyRef: EventHotKeyRef?
    private var primaryHotkeyRegistered = false
    private var eventHandlerRef: EventHandlerRef?

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var tapRetryTimer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private var lastEscTime: TimeInterval = -.infinity
    private var lastMouseAnchor: CGPoint?
    private var lastMouseEventTime: TimeInterval = 0
    private var scrollAccumulated: Double = 0
    private var scrollWindowStart: TimeInterval = 0
    private var pushToTalkHeld = false

    public var onToggleCommandPill: (() -> Void)?
    /// Fires on the main thread the instant any non-modifier key (or a built-in hotkey) goes down, before the pill
    /// toggles. A held-modifier Push-to-Talk that is still pending uses it to stand down, so `⌥Space` never records.
    public var onNonModifierKeyDown: (() -> Void)?
    public var onKillSwitch: ((String) -> Void)?
    public var onKill: (() -> Void)?
    /// Called when the push-to-talk chord goes down (start listening).
    public var onPushToTalkDown: (() -> Void)?
    /// Called when the push-to-talk chord is released (stop listening and send).
    public var onPushToTalkUp: (() -> Void)?
    /// Return `true` while an orbit is actively driving pointer/keyboard input so physical mouse movement (>80px) takes over.
    public var isDrivingActive: (() -> Bool)?

    /// Current push-to-talk chord; loaded from `UserDefaults` at init. Assigning a new value releases a held chord.
    public var pushToTalk: PushToTalkConfig = PushToTalkConfig.load() {
        didSet {
            guard pushToTalk != oldValue else { return }
            releasePushToTalkIfHeld()
        }
    }

    /// `true` when the listen-only CGEventTap is active; `false` when running on the NSEvent-monitor fallback.
    public private(set) var isUsingEventTap = false

    public init() {}

    deinit {
        stop()
    }

    public func start() {
        registerCommandPillHotkeys()
        pushToTalk = PushToTalkConfig.load()
        startInputMonitoring()
    }

    public func stop() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let bhk = backupHotKeyRef {
            UnregisterEventHotKey(bhk)
            backupHotKeyRef = nil
        }
        primaryHotkeyRegistered = false
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
        tapRetryTimer?.invalidate()
        tapRetryTimer = nil
        removeEventTap()
        removeNSEventMonitors()
        releasePushToTalkIfHeld()
        lastMouseAnchor = nil
        scrollAccumulated = 0
    }

    /// Sets and persists the push-to-talk chord, e.g. `"option+space"`. Returns `false` for an unknown combo.
    @discardableResult
    public func configurePushToTalk(combo: String, defaults: UserDefaults = .standard) -> Bool {
        guard let parsed = PushToTalkConfig.parse(combo: combo) else { return false }
        pushToTalk = parsed
        parsed.save(to: defaults)
        return true
    }

    /// Re-reads the chord from `UserDefaults` (call after Settings changed it).
    public func reloadPushToTalkConfiguration(defaults: UserDefaults = .standard) {
        pushToTalk = PushToTalkConfig.load(from: defaults)
    }

    /// Whether macOS has granted Input Monitoring, which the listen-only event tap needs.
    public static var hasInputMonitoringAccess: Bool { CGPreflightListenEventAccess() }

    private func registerCommandPillHotkeys() {
        guard eventHandlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let handler: EventHandlerUPP = { _, event, userData -> OSStatus in
            guard let event, let ptr = userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            // Other hotkey owners (custom shortcuts) share this event target; only handle our own signature.
            guard status == noErr, hotKeyID.signature == GlobalHotkeyAndKillSwitch.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let instance = Unmanaged<GlobalHotkeyAndKillSwitch>.fromOpaque(ptr).takeUnretainedValue()
            // Synchronous on purpose: a pending Right Option hold must stand down before the pill toggles.
            instance.onNonModifierKeyDown?()
            DispatchQueue.main.async {
                instance.onToggleCommandPill?()
            }
            return noErr
        }

        InstallEventHandler(GetApplicationEventTarget(), handler, 1, &spec, selfPtr, &eventHandlerRef)
        let primary = Self.commandPillChord
        let primaryID = EventHotKeyID(signature: Self.hotKeySignature, id: HotKeyID.primary)
        let status = RegisterEventHotKey(primary.keyCode, primary.modifiers, primaryID, GetApplicationEventTarget(), 0, &hotKeyRef)
        primaryHotkeyRegistered = (status == noErr)
        // Always register a conflict-free backup chord (⌘⇧O) so another app owning ⌥Space never strands the user.
        let backup = Self.commandPillBackupChord
        let backupID = EventHotKeyID(signature: Self.hotKeySignature, id: HotKeyID.backup)
        _ = RegisterEventHotKey(backup.keyCode, backup.modifiers, backupID, GetApplicationEventTarget(), 0, &backupHotKeyRef)
    }

    // MARK: Input monitoring (listen-only CGEventTap, NSEvent fallback)

    private func startInputMonitoring() {
        guard eventTap == nil, globalMonitor == nil, localMonitor == nil else { return }
        if installEventTap() {
            isUsingEventTap = true
            return
        }
        // Input Monitoring is missing: fall back to NSEvent monitors and keep checking for the permission.
        isUsingEventTap = false
        installNSEventMonitors()
        scheduleEventTapRetry()
    }

    @discardableResult
    private func installEventTap() -> Bool {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: killSwitchTapCallback,
            userInfo: selfPtr
        ) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
        return true
    }

    private func removeEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapSource = nil
        }
        isUsingEventTap = false
    }

    private func scheduleEventTapRetry() {
        tapRetryTimer?.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, self.eventTap == nil, CGPreflightListenEventAccess() else { return }
            if self.installEventTap() {
                self.removeNSEventMonitors()
                self.lastMouseAnchor = nil
                self.isUsingEventTap = true
                self.tapRetryTimer?.invalidate()
                self.tapRetryTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tapRetryTimer = timer
    }

    private func installNSEventMonitors() {
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] ev in
            self?.handleNSEvent(ev)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] ev in
            self?.handleNSEvent(ev)
            return ev
        }
    }

    private func removeNSEventMonitors() {
        if let gm = globalMonitor {
            NSEvent.removeMonitor(gm)
            globalMonitor = nil
        }
        if let lm = localMonitor {
            NSEvent.removeMonitor(lm)
            localMonitor = nil
        }
    }

    // MARK: Event routing

    private enum InputSample {
        case pointer(CGPoint)
        case scroll(dx: Double, dy: Double, isMomentum: Bool)
        case key(code: UInt16, phase: PushToTalkPhase, isRepeat: Bool, flags: KeyModifiers)
    }

    /// Called by the CGEventTap on the main run loop.
    func handleTapEvent(type: CGEventType, event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        default:
            break
        }
        let synthetic = InjectedInputTracker.shared.isSyntheticOrRecent(event: event)
        let flags = KeyModifiers(rawValue: event.flags.rawValue).intersection(.all)
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            ingest(.pointer(event.location), synthetic: synthetic)
        case .scrollWheel:
            let dy = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            let dx = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
            ingest(.scroll(dx: dx, dy: dy, isMomentum: momentum), synthetic: synthetic)
        case .keyDown:
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            // NEVER let the 0.30s post-click cooldown swallow a human's real physical Escape or ⌥Space!
            // Only treat Escape/hotkey as synthetic if the event itself explicitly carries OxEarth's tag or PID.
            let explicitSynthetic = event.getIntegerValueField(.eventSourceUserData) == InjectedInputTracker.tag
                || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
            let keySynthetic = (keyCode == UInt16(kVK_Escape) || keyCode == UInt16(kVK_Space)) ? explicitSynthetic : synthetic
            ingest(
                .key(
                    code: keyCode,
                    phase: .keyDown,
                    isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                    flags: flags
                ),
                synthetic: keySynthetic
            )
        case .keyUp:
            ingest(
                .key(code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)), phase: .keyUp, isRepeat: false, flags: flags),
                synthetic: synthetic
            )
        case .flagsChanged:
            ingest(.key(code: 0, phase: .flagsChanged, isRepeat: false, flags: flags), synthetic: synthetic)
        default:
            break
        }
    }

    private static func modifiers(from flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var mods: KeyModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.function) { mods.insert(.function) }
        return mods
    }

    /// NSEvent fallback used only when the listen-only tap cannot be created.
    private func handleNSEvent(_ event: NSEvent) {
        let tracker = InjectedInputTracker.shared
        let synthetic = event.cgEvent.map { tracker.isSyntheticOrRecent(event: $0) } ?? tracker.isInjectingOrRecent()
        let flags = Self.modifiers(from: event.modifierFlags)
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            ingest(.pointer(NSEvent.mouseLocation), synthetic: synthetic)
        case .scrollWheel:
            ingest(
                .scroll(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY), isMomentum: !event.momentumPhase.isEmpty),
                synthetic: synthetic
            )
        case .keyDown:
            let explicitSynthetic = event.cgEvent.map {
                $0.getIntegerValueField(.eventSourceUserData) == InjectedInputTracker.tag
                    || $0.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
            } ?? false
            let keySynthetic = (event.keyCode == UInt16(kVK_Escape) || event.keyCode == UInt16(kVK_Space)) ? explicitSynthetic : synthetic
            ingest(.key(code: event.keyCode, phase: .keyDown, isRepeat: event.isARepeat, flags: flags), synthetic: keySynthetic)
        case .keyUp:
            ingest(.key(code: event.keyCode, phase: .keyUp, isRepeat: false, flags: flags), synthetic: synthetic)
        case .flagsChanged:
            ingest(.key(code: event.keyCode, phase: .flagsChanged, isRepeat: false, flags: flags), synthetic: synthetic)
        default:
            break
        }
    }

    private func ingest(_ sample: InputSample, synthetic: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        switch sample {
        case .pointer(let location):
            let driving = isDrivingActive?() ?? false
            if handlePointerMove(location: location, isSynthetic: synthetic, isDriving: driving, timestamp: now) {
                fireKill(reason: "Mouse takeover detected (>80px)")
            }
        case .scroll(let dx, let dy, let isMomentum):
            let driving = isDrivingActive?() ?? false
            if handleScroll(deltaX: dx, deltaY: dy, isMomentum: isMomentum, isSynthetic: synthetic, isDriving: driving, timestamp: now) {
                fireKill(reason: "Scroll takeover detected")
            }
        case .key(let code, let phase, let isRepeat, let flags):
            if phase == .keyDown, code == UInt16(kVK_Escape),
               handleEscapePress(isRepeat: isRepeat, timestamp: now, isSynthetic: synthetic) {
                fireKill(reason: "Esc×2 kill switch triggered")
            }
            if phase == .keyDown, !synthetic {
                onNonModifierKeyDown?()
            }
            if phase == .keyDown, !isRepeat, !synthetic, !primaryHotkeyRegistered,
               code == UInt16(kVK_Space), flags.intersection(.all) == .option {
                DispatchQueue.main.async { [weak self] in self?.onToggleCommandPill?() }
            }
            if let transition = processPushToTalk(keyCode: code, phase: phase, isRepeat: isRepeat, flags: flags, isSynthetic: synthetic) {
                firePushToTalk(transition)
            }
        }
    }

    // MARK: Push-to-talk

    /// Push-to-talk state machine. Returns `.pressed` when the chord goes down and `.released` when it comes up.
    /// Synthetic input, auto-repeat and chords with extra modifiers are ignored.
    @discardableResult
    public func processPushToTalk(
        keyCode: UInt16?,
        phase: PushToTalkPhase,
        isRepeat: Bool,
        flags: KeyModifiers,
        isSynthetic: Bool
    ) -> PushToTalkTransition? {
        let config = pushToTalk
        guard config.isEnabled, !isSynthetic else { return nil }
        let current = flags.intersection(.all)

        switch phase {
        case .keyDown:
            guard let target = config.keyCode, keyCode == target, !isRepeat, !pushToTalkHeld, current == config.modifiers else {
                return nil
            }
            pushToTalkHeld = true
            return .pressed
        case .keyUp:
            guard let target = config.keyCode, keyCode == target, pushToTalkHeld else { return nil }
            pushToTalkHeld = false
            return .released
        case .flagsChanged:
            if config.keyCode != nil {
                // The user let go of a required modifier before the main key.
                guard pushToTalkHeld, !current.isSuperset(of: config.modifiers) else { return nil }
                pushToTalkHeld = false
                return .released
            }
            let matches = current == config.modifiers
            if matches && !pushToTalkHeld {
                pushToTalkHeld = true
                return .pressed
            }
            if !matches && pushToTalkHeld {
                pushToTalkHeld = false
                return .released
            }
            return nil
        }
    }

    private func firePushToTalk(_ transition: PushToTalkTransition) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch transition {
            case .pressed: self.onPushToTalkDown?()
            case .released: self.onPushToTalkUp?()
            }
        }
    }

    private func releasePushToTalkIfHeld() {
        guard pushToTalkHeld else { return }
        pushToTalkHeld = false
        // Capture the closure, never `self`: this also runs from deinit.
        nonisolated(unsafe) let callback = onPushToTalkUp
        DispatchQueue.main.async { callback?() }
    }

    // MARK: Kill switch logic

    /// Instance-level Esc handler: synthetic presses (OxEarth's own `press_key escape`) never count.
    @discardableResult
    public func handleEscapePress(isRepeat: Bool, timestamp: TimeInterval, isSynthetic: Bool = false) -> Bool {
        guard !isSynthetic else { return false }
        return processEscapeKeyDown(isRepeat: isRepeat, timestamp: timestamp)
    }

    /// Instance-level pointer handler: synthetic moves/clicks re-anchor instead of triggering takeover.
    @discardableResult
    public func handlePointerMove(
        location: CGPoint,
        isSynthetic: Bool,
        isDriving: Bool,
        timestamp: TimeInterval
    ) -> Bool {
        processMouseSample(location: location, isSynthetic: isSynthetic, isDriving: isDriving, timestamp: timestamp)
    }

    /// Physical scrolling while OxEarth is driving counts as the user taking over once it adds up past ~one wheel notch.
    @discardableResult
    public func handleScroll(
        deltaX: Double,
        deltaY: Double,
        isMomentum: Bool,
        isSynthetic: Bool,
        isDriving: Bool,
        timestamp: TimeInterval
    ) -> Bool {
        guard isDriving, !isSynthetic, !isMomentum else {
            scrollAccumulated = 0
            return false
        }
        if timestamp - scrollWindowStart > 0.8 {
            scrollAccumulated = 0
            scrollWindowStart = timestamp
        }
        scrollAccumulated += abs(deltaX) + abs(deltaY)
        guard scrollAccumulated > Self.scrollTakeoverThresholdPx else { return false }
        scrollAccumulated = 0
        return true
    }

    /// Returns `true` on the second distinct Esc press within 1 s. Auto-repeat events from a held key are ignored.
    @discardableResult
    public func processEscapeKeyDown(isRepeat: Bool, timestamp: TimeInterval) -> Bool {
        guard !isRepeat else { return false }
        if timestamp - lastEscTime <= 1.0 {
            lastEscTime = -.infinity
            return true
        }
        lastEscTime = timestamp
        return false
    }

    /// Evaluates a mouse movement sample and returns `true` if genuine user mouse movement exceeded 80px while driving.
    @discardableResult
    public func processMouseSample(
        location: CGPoint,
        isSynthetic: Bool,
        isDriving: Bool,
        timestamp: TimeInterval
    ) -> Bool {
        guard isDriving else {
            lastMouseAnchor = nil
            lastMouseEventTime = timestamp
            return false
        }
        if isSynthetic {
            // Re-anchor on OxEarth's own synthetic pointer moves so programmatic jumps never false-trigger!
            lastMouseAnchor = location
            lastMouseEventTime = timestamp
            return false
        }
        guard let anchor = lastMouseAnchor, (timestamp - lastMouseEventTime) <= 0.8 else {
            lastMouseAnchor = location
            lastMouseEventTime = timestamp
            return false
        }
        lastMouseEventTime = timestamp
        let dist = hypot(location.x - anchor.x, location.y - anchor.y)
        if dist > Self.mouseTakeoverThresholdPx {
            lastMouseAnchor = nil
            return true
        }
        return false
    }

    private func fireKill(reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onKillSwitch?(reason)
            self.onKill?()
        }
    }
}
