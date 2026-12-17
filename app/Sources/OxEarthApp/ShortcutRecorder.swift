import AppKit
import Carbon
import OxEarthClient
import OxEarthCore
import SwiftUI

// MARK: - Actions

public enum ShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case pushToTalk, commandPill, killSwitch

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pushToTalk: return "Push-to-Talk"
        case .commandPill: return "Command Pill"
        case .killSwitch: return "Kill Switch"
        }
    }

    public var detail: String {
        switch self {
        case .pushToTalk: return "Hold to speak, release to send. Hold a modifier key, or use a modifier plus a key."
        case .commandPill: return "Opens the floating prompt from any app."
        case .killSwitch: return "Stops everything at once. Esc × 2 always works as well."
        }
    }

    public var defaultsKey: String { "oxearth.shortcut.\(rawValue)" }

    public var defaultChord: ShortcutChord {
        switch self {
        case .pushToTalk: return .hold(modifierKeyCode: 61)
        case .commandPill: return .key(code: 49, modifiers: .option)
        case .killSwitch: return .doubleEscape
        }
    }
}

// MARK: - Chords

/// A recordable shortcut. A key chord is registered as a Carbon hotkey, which consumes the keystroke, so it can never
/// type a stray character into a text field. A modifier hold (Right Option, Fn) types nothing at all.
public enum ShortcutChord: Equatable, Hashable, Sendable {
    case key(code: UInt16, modifiers: KeyModifiers)
    case hold(modifierKeyCode: UInt16)
    case doubleEscape

    // MARK: Modifier keys

    struct ModifierKey {
        let family: KeyModifiers
        let name: String
        let symbol: String
        /// Device-dependent bit in `NSEvent.modifierFlags.rawValue`; `nil` for Fn, which has its own flag.
        let deviceBit: UInt?
    }

    static let modifierKeys: [UInt16: ModifierKey] = [
        54: ModifierKey(family: .command, name: "Right Command", symbol: "Right ⌘", deviceBit: 0x10),
        55: ModifierKey(family: .command, name: "Left Command", symbol: "Left ⌘", deviceBit: 0x08),
        56: ModifierKey(family: .shift, name: "Left Shift", symbol: "Left ⇧", deviceBit: 0x02),
        60: ModifierKey(family: .shift, name: "Right Shift", symbol: "Right ⇧", deviceBit: 0x04),
        58: ModifierKey(family: .option, name: "Left Option", symbol: "Left ⌥", deviceBit: 0x20),
        61: ModifierKey(family: .option, name: "Right Option", symbol: "Right ⌥", deviceBit: 0x40),
        59: ModifierKey(family: .control, name: "Left Control", symbol: "Left ⌃", deviceBit: 0x01),
        62: ModifierKey(family: .control, name: "Right Control", symbol: "Right ⌃", deviceBit: 0x2000),
        63: ModifierKey(family: .function, name: "Fn", symbol: "Fn", deviceBit: nil),
    ]

    /// Whether the physical modifier key `keyCode` is down, judged from a `flagsChanged` event's raw flags.
    static func isModifierKeyDown(keyCode: UInt16, flagsRaw: UInt) -> Bool {
        guard let key = modifierKeys[keyCode] else { return false }
        if let bit = key.deviceBit { return flagsRaw & bit != 0 }
        return flagsRaw & UInt(KeyModifiers.function.rawValue) != 0
    }

    static func keyModifiers(from flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var out: KeyModifiers = []
        if flags.contains(.command) { out.insert(.command) }
        if flags.contains(.option) { out.insert(.option) }
        if flags.contains(.control) { out.insert(.control) }
        if flags.contains(.shift) { out.insert(.shift) }
        return out
    }

    // MARK: Persistence

    public var serialized: String {
        switch self {
        case .key(let code, let modifiers): return "key:\(code):\(modifiers.rawValue)"
        case .hold(let code): return "hold:\(code)"
        case .doubleEscape: return "double-esc"
        }
    }

    public static func parse(_ raw: String) -> ShortcutChord? {
        let parts = raw.split(separator: ":").map(String.init)
        switch parts.first {
        case "double-esc" where parts.count == 1:
            return .doubleEscape
        case "hold" where parts.count == 2:
            guard let code = UInt16(parts[1]), modifierKeys[code] != nil else { return nil }
            return .hold(modifierKeyCode: code)
        case "key" where parts.count == 3:
            guard let code = UInt16(parts[1]), let raw = UInt64(parts[2]) else { return nil }
            return .key(code: code, modifiers: KeyModifiers(rawValue: raw).intersection([.command, .option, .control, .shift]))
        default:
            return nil
        }
    }

    // MARK: Display

    public var displayTokens: [String] {
        switch self {
        case .doubleEscape:
            return ["Esc", "×2"]
        case .hold(let code):
            return [(Self.modifierKeys[code]?.symbol ?? "Key \(code)"), "hold"]
        case .key(let code, let modifiers):
            var tokens: [String] = []
            if modifiers.contains(.control) { tokens.append("⌃") }
            if modifiers.contains(.option) { tokens.append("⌥") }
            if modifiers.contains(.shift) { tokens.append("⇧") }
            if modifiers.contains(.command) { tokens.append("⌘") }
            tokens.append(Self.keyName(code))
            return tokens
        }
    }

    public var display: String {
        switch self {
        case .doubleEscape: return "Esc × 2"
        case .hold(let code): return "\(Self.modifierKeys[code]?.symbol ?? "Key \(code)") (hold)"
        case .key: return displayTokens.joined()
        }
    }

    private static let functionKeyCodes: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
    ]

    private static let namedKeys: [UInt16: String] = [
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 53: "⎋", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
    ]

    /// One canonical name per key code, preferring the short symbol (`=` over `plus`).
    private static let letterNames: [UInt16: String] = {
        var table: [UInt16: String] = [:]
        for name in KeyRegistry.allKeyNames.sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            guard let code = KeyRegistry.keyCode(for: name), table[code] == nil else { continue }
            table[code] = name.uppercased()
        }
        return table
    }()

    static func keyName(_ code: UInt16) -> String {
        functionKeyCodes[code] ?? namedKeys[code] ?? letterNames[code] ?? "Key \(code)"
    }

    static func isFunctionKey(_ code: UInt16) -> Bool { functionKeyCodes[code] != nil }

    /// Letters, digits and punctuation: keys that type something.
    static func isPrintable(_ code: UInt16) -> Bool {
        guard !isFunctionKey(code), namedKeys[code] == nil else { return false }
        return letterNames[code]?.count == 1
    }
}

// MARK: - Rules

public enum ShortcutRules {
    /// Why `chord` cannot be used for `action`, or `nil` when it is fine.
    public static func rejection(of chord: ShortcutChord, for action: ShortcutAction) -> String? {
        switch chord {
        case .doubleEscape:
            return action == .killSwitch ? nil : "Esc × 2 is reserved for the Kill Switch."
        case .hold:
            return action == .pushToTalk ? nil : "Only Push-to-Talk can be a held modifier."
        case .key(let code, let modifiers):
            let strong = modifiers.intersection([.command, .control, .option])
            if strong.isEmpty && !ShortcutChord.isFunctionKey(code) {
                return "Add ⌘, ⌃ or ⌥ so the shortcut never blocks normal typing."
            }
            if let reserved = reservedName(code: code, modifiers: modifiers) {
                return "\(reserved) is used by macOS or by almost every app."
            }
            if modifiers.isSubset(of: [.option, .shift]) && ShortcutChord.isPrintable(code) {
                return "⌥ plus a letter types special characters. Add ⌘ or ⌃."
            }
            return nil
        }
    }

    static func reservedName(code: UInt16, modifiers: KeyModifiers) -> String? {
        let mods = modifiers
        if mods == [.command], (49 == code || 48 == code || 50 == code) {
            return code == 49 ? "⌘Space (Spotlight)" : (code == 48 ? "⌘Tab (app switcher)" : "⌘` (window switcher)")
        }
        if mods == [.command, .control], code == 49 { return "⌃⌘Space (emoji picker)" }
        if mods == [.command, .option], code == 53 { return "⌥⌘Esc (Force Quit)" }
        if mods == [.command, .shift], [20, 21, 23].contains(code) { return "⌘⇧3/4/5 (screenshots)" }
        if mods == [.command], ShortcutChord.isPrintable(code) { return "⌘ plus a letter" }
        if mods == [.control], [123, 124, 125, 126].contains(code) { return "⌃ plus an arrow (Mission Control)" }
        return nil
    }

    /// Soft warnings per action. Identical chords are hard conflicts (they are also refused when recording).
    /// A held modifier never conflicts with a chord that reuses it: Push-to-Talk waits `PushToTalkHoldGate.activationDelay`
    /// and stands down as soon as any other key goes down, so `⌥Space` never starts it.
    public static func warnings(for chords: [ShortcutAction: ShortcutChord]) -> [ShortcutAction: [String]] {
        var out: [ShortcutAction: [String]] = [:]
        for action in ShortcutAction.allCases {
            guard let mine = chords[action] else { continue }
            for other in ShortcutAction.allCases where other != action {
                guard let theirs = chords[other] else { continue }
                if mine == theirs {
                    out[action, default: []].append("Same shortcut as \(other.title). Only one of them will work.")
                }
            }
        }
        return out
    }

    /// The other action that already owns `chord`, if any.
    public static func owner(of chord: ShortcutChord, excluding action: ShortcutAction, in chords: [ShortcutAction: ShortcutChord]) -> ShortcutAction? {
        ShortcutAction.allCases.first { $0 != action && chords[$0] == chord }
    }
}

// MARK: - Settings model

@MainActor
public final class ShortcutSettingsModel: ObservableObject {
    @Published public private(set) var chords: [ShortcutAction: ShortcutChord] = [:]
    @Published public private(set) var recording: ShortcutAction?
    /// Live preview while the user holds modifier keys.
    @Published public private(set) var recordingPreview: String = ""
    @Published public private(set) var message: String?
    @Published public private(set) var warnings: [ShortcutAction: [String]] = [:]

    /// Called after a chord changes so the hotkey manager can re-register it.
    public var onChange: ((ShortcutAction) -> Void)?

    private let defaults: UserDefaults
    private var monitor: Any?
    private var heldModifierKeys: Set<UInt16> = []
    private var peakModifierKeys: Set<UInt16> = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        for action in ShortcutAction.allCases {
            chords[action] = Self.load(action, from: defaults)
        }
        warnings = ShortcutRules.warnings(for: chords)
    }

    public func chord(for action: ShortcutAction) -> ShortcutChord { chords[action] ?? action.defaultChord }

    public func setMessage(_ text: String?) { message = text }

    private static func load(_ action: ShortcutAction, from defaults: UserDefaults) -> ShortcutChord {
        if let raw = defaults.string(forKey: action.defaultsKey), let chord = ShortcutChord.parse(raw),
           ShortcutRules.rejection(of: chord, for: action) == nil {
            return chord
        }
        // Earlier builds stored Push-to-Talk as Option+Space, which types a space into the focused field.
        if action == .pushToTalk, defaults.object(forKey: PushToTalkConfig.keyCodeDefaultsKey) != nil
            || defaults.object(forKey: PushToTalkConfig.modifiersDefaultsKey) != nil {
            let legacy = PushToTalkConfig.load(from: defaults)
            if let code = legacy.keyCode {
                let chord = ShortcutChord.key(code: code, modifiers: legacy.modifiers.intersection([.command, .option, .control, .shift]))
                if ShortcutRules.rejection(of: chord, for: .pushToTalk) == nil, chord != .key(code: 49, modifiers: .option) {
                    return chord
                }
            } else if legacy.modifiers == .function {
                return .hold(modifierKeyCode: 63)
            }
        }
        return action.defaultChord
    }

    // MARK: Recording

    public func beginRecording(_ action: ShortcutAction) {
        cancelRecording()
        recording = action
        message = nil
        recordingPreview = ""
        heldModifierKeys = []
        peakModifierKeys = []
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { self.handleRecording(event) }
            return consumed ? nil : event
        }
    }

    public func cancelRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        recordingPreview = ""
        heldModifierKeys = []
        peakModifierKeys = []
    }

    public func reset(_ action: ShortcutAction) {
        cancelRecording()
        apply(action.defaultChord, to: action)
        message = nil
    }

    private func handleRecording(_ event: NSEvent) -> Bool {
        guard let action = recording else { return false }
        switch event.type {
        case .keyDown:
            if event.isARepeat { return true }
            let code = event.keyCode
            let modifiers = ShortcutChord.keyModifiers(from: event.modifierFlags)
            if modifiers.isEmpty, code == 53 {
                cancelRecording()
                return true
            }
            if modifiers.isEmpty, code == 51 || code == 117 {
                reset(action)
                return true
            }
            commit(.key(code: code, modifiers: modifiers), for: action)
            return true
        case .flagsChanged:
            let code = event.keyCode
            guard ShortcutChord.modifierKeys[code] != nil else { return true }
            if ShortcutChord.isModifierKeyDown(keyCode: code, flagsRaw: event.modifierFlags.rawValue) {
                heldModifierKeys.insert(code)
                peakModifierKeys.insert(code)
                recordingPreview = peakModifierKeys.sorted().compactMap { ShortcutChord.modifierKeys[$0]?.symbol }.joined(separator: " + ") + " …"
            } else {
                heldModifierKeys.remove(code)
                if heldModifierKeys.isEmpty {
                    let peak = peakModifierKeys
                    peakModifierKeys = []
                    recordingPreview = ""
                    if peak.count == 1, let only = peak.first {
                        commit(.hold(modifierKeyCode: only), for: action)
                    } else if peak.count > 1 {
                        message = "Hold one modifier on its own, or add a key to the combination."
                    }
                }
            }
            return true
        default:
            return false
        }
    }

    private func commit(_ chord: ShortcutChord, for action: ShortcutAction) {
        if let reason = ShortcutRules.rejection(of: chord, for: action) {
            message = reason
            return
        }
        if let owner = ShortcutRules.owner(of: chord, excluding: action, in: chords) {
            message = "\(chord.display) is already used for \(owner.title). Pick another."
            return
        }
        cancelRecording()
        apply(chord, to: action)
        message = nil
    }

    private func apply(_ chord: ShortcutChord, to action: ShortcutAction) {
        chords[action] = chord
        defaults.set(chord.serialized, forKey: action.defaultsKey)
        warnings = ShortcutRules.warnings(for: chords)
        onChange?(action)
    }
}

// MARK: - Carbon hotkeys

/// Registers key-chord hotkeys with Carbon, which swallows the keystroke (so nothing is typed) and reports press and release.
final class CarbonHotkeyCenter: @unchecked Sendable {
    private struct Handlers {
        let pressed: () -> Void
        let released: (() -> Void)?
    }

    private static let signature = OSType(0x4F58_5343) // "OXSC"
    private var handlerRef: EventHandlerRef?
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: Handlers] = [:]

    deinit {
        for ref in refs.values { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let handler: EventHandlerUPP = { _, event, userData -> OSStatus in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == CarbonHotkeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let center = Unmanaged<CarbonHotkeyCenter>.fromOpaque(userData).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { center.dispatch(id: hotKeyID.id, pressed: pressed) }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(), handler, specs.count, &specs,
            Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
    }

    private func dispatch(id: UInt32, pressed: Bool) {
        guard let entry = handlers[id] else { return }
        if pressed { entry.pressed() } else { entry.released?() }
    }

    /// Returns `false` when another app already owns the chord.
    @discardableResult
    func register(id: UInt32, code: UInt16, modifiers: KeyModifiers, onPressed: @escaping () -> Void, onReleased: (() -> Void)? = nil) -> Bool {
        unregister(id: id)
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(UInt32(code), modifiers.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs[id] = ref
        handlers[id] = Handlers(pressed: onPressed, released: onReleased)
        return true
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        handlers.removeValue(forKey: id)
    }
}

/// Watches one physical modifier key (for example Right Option) being held and released.
/// Activation is delayed by `PushToTalkHoldGate.activationDelay` of pure modifier hold: any other key pressed in that
/// window (the `Space` of `⌥Space`) cancels the hold, so a chord that reuses the modifier never starts Push-to-Talk.
@MainActor
final class ModifierHoldMonitor {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var targetKeyCode: UInt16?
    private var gate = PushToTalkHoldGate()
    private var activationTimer: DispatchWorkItem?
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

    func start(keyCode: UInt16) {
        stop()
        targetKeyCode = keyCode
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let type = event.type
            let code = event.keyCode
            let raw = event.modifierFlags.rawValue
            MainActor.assumeIsolated { self?.handle(type: type, keyCode: code, flagsRaw: raw) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let type = event.type
            let code = event.keyCode
            let raw = event.modifierFlags.rawValue
            MainActor.assumeIsolated { self?.handle(type: type, keyCode: code, flagsRaw: raw) }
            return event
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        targetKeyCode = nil
        activationTimer?.cancel()
        activationTimer = nil
        if gate.modifierUp() { onUp?() }
    }

    /// Drops a hold that has not started Push-to-Talk yet. Called the moment any other key or hotkey goes down.
    func cancelPending() {
        if gate.otherKeyDown() {
            activationTimer?.cancel()
            activationTimer = nil
        }
    }

    private func handle(type: NSEvent.EventType, keyCode: UInt16, flagsRaw: UInt) {
        guard type == .flagsChanged else {
            cancelPending()
            return
        }
        guard keyCode == targetKeyCode else {
            // Another modifier joined the hold (⌥⌘, ⌥⇧…): that is a chord, not a pure hold.
            cancelPending()
            return
        }
        if ShortcutChord.isModifierKeyDown(keyCode: keyCode, flagsRaw: flagsRaw) {
            guard gate.modifierDown() else { return }
            let timer = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.activate() }
            }
            activationTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + PushToTalkHoldGate.activationDelay, execute: timer)
        } else {
            activationTimer?.cancel()
            activationTimer = nil
            if gate.modifierUp() { onUp?() }
        }
    }

    private func activate() {
        activationTimer = nil
        if gate.activationTimerFired() { onDown?() }
    }
}

// MARK: - Hotkey manager

/// Turns the saved chords into live hotkeys:
/// Push-to-Talk is a held modifier (the existing event-tap engine for Fn, a side-aware monitor for Right Option and
/// friends) or a Carbon chord; the Command Pill and an optional extra Kill Switch chord are Carbon chords.
@MainActor
final class ShortcutHotkeyManager {
    private let model: ShortcutSettingsModel
    private let hotkeys: GlobalHotkeyAndKillSwitch
    private let carbon = CarbonHotkeyCenter()
    private let holdMonitor = ModifierHoldMonitor()

    var onPushToTalkDown: (() -> Void)?
    var onPushToTalkUp: (() -> Void)?
    var onToggleCommandPill: (() -> Void)?
    var onKill: ((String) -> Void)?

    private enum HotkeyID {
        static let pushToTalk: UInt32 = 1
        static let commandPill: UInt32 = 2
        static let killSwitch: UInt32 = 3
    }

    init(model: ShortcutSettingsModel, hotkeys: GlobalHotkeyAndKillSwitch) {
        self.model = model
        self.hotkeys = hotkeys
        holdMonitor.onDown = { [weak self] in self?.onPushToTalkDown?() }
        holdMonitor.onUp = { [weak self] in self?.onPushToTalkUp?() }
        // Any other key (the Space of ⌥Space, or a built-in hotkey) cancels a Right Option hold that is still pending.
        hotkeys.onNonModifierKeyDown = { [weak self] in
            MainActor.assumeIsolated { self?.holdMonitor.cancelPending() }
        }
        model.onChange = { [weak self] action in self?.apply(action) }
    }

    /// The built-in ⌥Space and ⌘⇧O registrations are fixed, so they only toggle the pill while the default is the chosen shortcut.
    var builtInCommandPillActive: Bool {
        model.chord(for: .commandPill) == ShortcutAction.commandPill.defaultChord
    }

    func applyAll() {
        ShortcutAction.allCases.forEach(apply)
    }

    func apply(_ action: ShortcutAction) {
        let chord = model.chord(for: action)
        switch action {
        case .pushToTalk: applyPushToTalk(chord)
        case .commandPill: applyCommandPill(chord)
        case .killSwitch: applyKillSwitch(chord)
        }
    }

    private func applyPushToTalk(_ chord: ShortcutChord) {
        carbon.unregister(id: HotkeyID.pushToTalk)
        holdMonitor.stop()
        let disabled = PushToTalkConfig(keyCode: nil, modifiers: [], isEnabled: false)
        switch chord {
        case .hold(63):
            // Fn has no left/right side, so the existing event-tap engine handles it.
            hotkeys.pushToTalk = PushToTalkConfig(keyCode: nil, modifiers: .function, isEnabled: true)
        case .hold(let code):
            hotkeys.pushToTalk = disabled
            holdMonitor.start(keyCode: code)
        case .key(let code, let modifiers):
            hotkeys.pushToTalk = disabled
            let ok = carbon.register(
                id: HotkeyID.pushToTalk, code: code, modifiers: modifiers,
                onPressed: { [weak self] in self?.onPushToTalkDown?() },
                onReleased: { [weak self] in self?.onPushToTalkUp?() }
            )
            if !ok { model.setMessage("\(chord.display) is already taken by another app. Pick another Push-to-Talk shortcut.") }
        case .doubleEscape:
            hotkeys.pushToTalk = disabled
        }
    }

    private func applyCommandPill(_ chord: ShortcutChord) {
        carbon.unregister(id: HotkeyID.commandPill)
        guard case .key(let code, let modifiers) = chord, chord != ShortcutAction.commandPill.defaultChord else { return }
        let ok = carbon.register(id: HotkeyID.commandPill, code: code, modifiers: modifiers) { [weak self] in
            self?.holdMonitor.cancelPending()
            self?.onToggleCommandPill?()
        }
        if !ok { model.setMessage("\(chord.display) is already taken by another app. Pick another Command Pill shortcut.") }
    }

    private func applyKillSwitch(_ chord: ShortcutChord) {
        carbon.unregister(id: HotkeyID.killSwitch)
        guard case .key(let code, let modifiers) = chord else { return }
        let ok = carbon.register(id: HotkeyID.killSwitch, code: code, modifiers: modifiers) { [weak self] in
            self?.holdMonitor.cancelPending()
            self?.onKill?("Kill shortcut pressed")
        }
        if !ok { model.setMessage("\(chord.display) is already taken by another app. Esc × 2 still stops everything.") }
    }
}

// MARK: - Views

private struct Keycaps: View {
    let tokens: [String]
    let palette: OxAtlas.Palette

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(palette.ink)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 26, minHeight: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.raised)
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(palette.strongHairline, lineWidth: 1))
                            .shadow(color: Color.black.opacity(palette.isDark ? 0.5 : 0.12), radius: 0, y: 1.5)
                    )
            }
        }
    }
}

/// One row of the Shortcuts tab: the action, its current chord, a Record button, and live conflict warnings.
struct ShortcutRecorderView: View {
    let action: ShortcutAction
    @ObservedObject var model: ShortcutSettingsModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        let isRecording = model.recording == action
        let rowWarnings = model.warnings[action] ?? []

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(action.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(p.ink)
                    Text(action.detail)
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)

                if isRecording {
                    Text(model.recordingPreview.isEmpty ? "Press a shortcut…" : model.recordingPreview)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundColor(p.sapphire)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(p.sapphireWash)
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(p.sapphire.opacity(0.6), lineWidth: 1.2))
                        )
                    Button("Cancel") { model.cancelRecording() }
                        .buttonStyle(.plain)
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                } else {
                    Keycaps(tokens: model.chord(for: action).displayTokens, palette: p)
                    Button(action: { model.beginRecording(action) }) {
                        Text("Record")
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.onAccent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(p.buttonSapphire))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Record \(action.title) shortcut")

                    if model.chord(for: action) != action.defaultChord {
                        Button("Reset") { model.reset(action) }
                            .buttonStyle(.plain)
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.inkSecondary)
                    }
                }
            }

            if isRecording, let message = model.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(rowWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.circle.fill")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
