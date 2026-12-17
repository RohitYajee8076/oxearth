import Carbon
import CoreGraphics
import Foundation
import OxEarthCore
import os

/// Resolves characters and shortcuts to the virtual key codes of the user's *current* keyboard layout, so
/// `cmd+a`, `cmd+c`, `cmd+v`, `cmd+n` and punctuation hit the right physical key on US, UK, AZERTY, QWERTZ and
/// Indian layouts. Non-Latin layouts (Devanagari, ...) fall back to the active ASCII-capable layout, the same one
/// macOS uses for Command shortcuts. When nothing can be resolved the static `KeyRegistry` table is used.
public final class KeyboardLayout: @unchecked Sendable {
    public static let shared = KeyboardLayout()

    /// How to produce a character: the key code plus the shift/option it needs on top of what the caller asked for.
    public struct Resolved: Equatable, Sendable {
        public let keyCode: UInt16
        public let modifiers: KeyModifiers
    }

    /// A combo ready to post.
    public struct ResolvedCombo: Equatable, Sendable {
        public let keyCode: UInt16
        public let modifiers: KeyModifiers
        /// `false` when the static US table was used (named keys, unknown layout, or no layout data available).
        public let fromLayout: Bool
    }

    struct Tables: Sendable {
        let layoutID: String
        /// Character -> key for typing (no Command held).
        let typing: [Character: Resolved]
        /// Lowercased character -> key while Command is held (honours "Dvorak - QWERTY ⌘" style layouts).
        let shortcut: [Character: Resolved]
    }

    private struct LayoutSnapshot: Sendable {
        let id: String
        let data: Data
        let keyboardType: UInt32
    }

    private struct State {
        var tables: Tables?
        var dirty = true
        var checkedAt: TimeInterval = -.infinity
    }

    /// Layout ID is re-read at most this often even if the change notification never arrived.
    private static let revalidateInterval: TimeInterval = 1.0
    private static let keypadCodes: Set<UInt16> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var observer: NSObjectProtocol?

    public init() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    }

    /// Forces the next lookup to re-read the current layout. Called automatically on input-source changes.
    public func invalidate() {
        state.withLock { $0.dirty = true }
    }

    /// Input source ID of the layout currently used for lookups (for example `com.apple.keylayout.French`).
    public func currentLayoutID() -> String? {
        currentTables()?.layoutID
    }

    // MARK: Resolution

    /// Key that types `character` on the current layout, including the shift/option it needs.
    public func resolve(character: Character) -> Resolved? {
        currentTables()?.typing[character]
    }

    /// Resolves a parsed combo against the current layout. Printable keys follow the layout; named keys
    /// (arrows, return, F-keys, ...) keep their physical code.
    public func resolve(_ combo: ParsedKeyCombo) -> ResolvedCombo {
        let fallback = ResolvedCombo(keyCode: combo.keyCode, modifiers: combo.effectiveModifiers, fromLayout: false)
        guard let character = combo.character, let tables = currentTables() else { return fallback }

        let hit: Resolved?
        if combo.modifiers.contains(.command) {
            hit = Self.lowercased(character).flatMap { tables.shortcut[$0] } ?? tables.typing[character]
        } else {
            hit = tables.typing[character]
        }
        guard let hit else { return fallback }

        // Digits that need Shift/Option on this layout (AZERTY) keep their physical key so `cmd+1` stays `cmd+1`.
        if character.isNumber, !hit.modifiers.isEmpty { return fallback }

        return ResolvedCombo(
            keyCode: hit.keyCode,
            modifiers: combo.modifiers.union(hit.modifiers),
            fromLayout: true
        )
    }

    /// Parses and resolves a combo string such as `cmd+shift+p`; `nil` when the combo is not understood.
    public func resolve(combo: String) -> ResolvedCombo? {
        KeyRegistry.parse(combo).map { resolve($0) }
    }

    // MARK: Cache

    private func currentTables() -> Tables? {
        let now = ProcessInfo.processInfo.systemUptime
        let (cached, stale) = state.withLock { s -> (Tables?, Bool) in
            (s.tables, s.tables == nil || s.dirty || (now - s.checkedAt) > Self.revalidateInterval)
        }
        guard stale else { return cached }

        // Text Input Source calls must run on the main thread. Never block forever waiting for it.
        guard let snapshotResult = Self.onMain({ Self.readCurrentLayout() }), let snapshot = snapshotResult else {
            return cached
        }
        if let cached, cached.layoutID == snapshot.id {
            state.withLock { s in
                s.checkedAt = now
                s.dirty = false
            }
            return cached
        }
        let built = Self.buildTables(layoutID: snapshot.id, layoutData: snapshot.data, keyboardType: snapshot.keyboardType)
        state.withLock { s in
            s.tables = built
            s.checkedAt = now
            s.dirty = false
        }
        return built
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
    }

    private static func onMain<T: Sendable>(timeout: TimeInterval = 0.3, _ work: @escaping @Sendable () -> T) -> T? {
        if Thread.isMainThread { return work() }
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            box.value = work()
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return box.value
    }

    // MARK: Carbon access (main thread only)

    private static func readCurrentLayout() -> LayoutSnapshot? {
        var candidates: [TISInputSource] = []
        if let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() {
            candidates.append(current)
        }
        if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
            candidates.append(ascii)
        }
        for source in candidates {
            guard isASCIICapable(source),
                  let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID),
                  let dataPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
            let cfData = Unmanaged<CFData>.fromOpaque(dataPtr).takeUnretainedValue()
            guard CFDataGetLength(cfData) > 0, let bytes = CFDataGetBytePtr(cfData) else { continue }
            let data = Data(bytes: bytes, count: CFDataGetLength(cfData))
            return LayoutSnapshot(id: id, data: data, keyboardType: UInt32(LMGetKbdType()))
        }
        return nil
    }

    private static func isASCIICapable(_ source: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue())
    }

    // MARK: UCKeyTranslate tables

    private static func lowercased(_ c: Character) -> Character? {
        let s = String(c).lowercased()
        return s.count == 1 ? s.first : nil
    }

    private static func translate(
        _ layout: UnsafePointer<UCKeyboardLayout>,
        keyCode: UInt16,
        carbonModifiers: UInt32,
        keyboardType: UInt32
    ) -> Character? {
        var deadKeyState: UInt32 = 0
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        let status = UCKeyTranslate(
            layout,
            keyCode,
            UInt16(kUCKeyActionDown),
            (carbonModifiers >> 8) & 0xFF,
            keyboardType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            buffer.count,
            &length,
            &buffer
        )
        guard status == noErr, length > 0 else { return nil }
        let text = String(utf16CodeUnits: buffer, count: length)
        guard text.count == 1, let character = text.first, let scalar = text.unicodeScalars.first?.value else { return nil }
        // Skip control characters and the private-use code points macOS uses for function/arrow keys.
        if scalar < 0x20 || scalar == 0x7F || (0xF700...0xF8FF).contains(scalar) { return nil }
        return character
    }

    static func buildTables(layoutID: String, layoutData: Data, keyboardType: UInt32) -> Tables {
        var typing: [Character: Resolved] = [:]
        var shortcut: [Character: Resolved] = [:]

        let shift = UInt32(shiftKey)
        let option = UInt32(optionKey)
        let command = UInt32(cmdKey)

        // Cheapest modifier combination first, so `a` wins over `shift+a` and shifted symbols only use shift when needed.
        let typingVariants: [(UInt32, KeyModifiers)] = [
            (0, []), (shift, .shift), (option, .option), (shift | option, [.shift, .option]),
        ]
        let shortcutVariants: [(UInt32, KeyModifiers)] = [
            (command, []), (command | shift, .shift), (command | option, .option), (command | shift | option, [.shift, .option]),
        ]

        layoutData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)

            // Key codes 0...50 are the main alphanumeric block (incl. the ISO extra key at 10); keypad codes are skipped.
            for (mods, extra) in typingVariants {
                for code in UInt16(0)...50 where !keypadCodes.contains(code) {
                    guard let ch = translate(layout, keyCode: code, carbonModifiers: mods, keyboardType: keyboardType) else { continue }
                    if typing[ch] == nil { typing[ch] = Resolved(keyCode: code, modifiers: extra) }
                }
            }
            for (mods, extra) in shortcutVariants {
                for code in UInt16(0)...50 where !keypadCodes.contains(code) {
                    guard let ch = translate(layout, keyCode: code, carbonModifiers: mods, keyboardType: keyboardType),
                          let key = lowercased(ch) else { continue }
                    if shortcut[key] == nil { shortcut[key] = Resolved(keyCode: code, modifiers: extra) }
                }
            }
        }
        return Tables(layoutID: layoutID, typing: typing, shortcut: shortcut)
    }
}
