import Foundation

/// Modifier flags for a key combo. Raw values mirror `CGEventFlags` so the client can convert with
/// `CGEventFlags(rawValue: mods.rawValue)` and no lookup table.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 0x0002_0000)
    public static let control = KeyModifiers(rawValue: 0x0004_0000)
    public static let option = KeyModifiers(rawValue: 0x0008_0000)
    public static let command = KeyModifiers(rawValue: 0x0010_0000)
    public static let function = KeyModifiers(rawValue: 0x0080_0000)

    /// Every modifier OxEarth cares about (caps lock, numeric pad and help bits are ignored).
    public static let all: KeyModifiers = [.shift, .control, .option, .command, .function]

    /// Carbon `RegisterEventHotKey` modifier mask (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`).
    public var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if contains(.command) { mask |= 0x0100 }
        if contains(.shift) { mask |= 0x0200 }
        if contains(.option) { mask |= 0x0800 }
        if contains(.control) { mask |= 0x1000 }
        return mask
    }
}

/// A fully parsed `press_key` combo such as `cmd+shift+p`, `ctrl-alt-delete` or `cmd pgdn`.
public struct ParsedKeyCombo: Equatable, Sendable {
    /// Canonical key name (`"p"`, `"pagedown"`, `","`, `"f5"`).
    public let keyName: String
    /// Physical (US ANSI) virtual key code. Layout-independent keys such as arrows use this directly.
    public let keyCode: UInt16
    /// Modifiers the caller asked for.
    public let modifiers: KeyModifiers
    /// Modifiers implied by the key name itself (`plus` implies shift on a US layout).
    public let impliedModifiers: KeyModifiers
    /// The printable character this key stands for, when it has one. Keyboard-layout aware code uses it to
    /// find the key that really produces this character on AZERTY, QWERTZ and similar layouts.
    public let character: Character?

    public init(
        keyName: String,
        keyCode: UInt16,
        modifiers: KeyModifiers,
        impliedModifiers: KeyModifiers = [],
        character: Character?
    ) {
        self.keyName = keyName
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.impliedModifiers = impliedModifiers
        self.character = character
    }

    /// Modifiers to use when the key code comes from the static US table.
    public var effectiveModifiers: KeyModifiers { modifiers.union(impliedModifiers) }
}

public enum KeyRegistry {
    // MARK: Key table (US ANSI virtual key codes, identical to Carbon's `kVK_*` constants)

    private static let canonicalCodes: [String: UInt16] = {
        var table: [String: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
            "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
            "=": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
            "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
            "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
            "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
        ]
        table["plus"] = 24
        return table
    }()

    /// Alias (already normalized: lowercase, no spaces/underscores/hyphens) -> canonical key name.
    private static let aliases: [String: String] = [
        "enter": "return", "ret": "return", "cr": "return",
        "spacebar": "space",
        "backspace": "delete", "bksp": "delete", "bs": "delete",
        "fwddelete": "forwarddelete", "del": "forwarddelete", "fdelete": "forwarddelete", "forwarddel": "forwarddelete",
        "esc": "escape",
        "leftarrow": "left", "arrowleft": "left",
        "rightarrow": "right", "arrowright": "right",
        "uparrow": "up", "arrowup": "up",
        "downarrow": "down", "arrowdown": "down",
        "pgup": "pageup", "pup": "pageup",
        "pgdn": "pagedown", "pgdown": "pagedown", "pdown": "pagedown",
        "comma": ",", "period": ".", "dot": ".", "fullstop": ".",
        "slash": "/", "forwardslash": "/",
        "semicolon": ";",
        "quote": "'", "apostrophe": "'", "singlequote": "'",
        "backslash": "\\",
        "grave": "`", "backtick": "`",
        "minus": "-", "dash": "-", "hyphen": "-",
        "equal": "=", "equals": "=",
        "leftbracket": "[", "lbracket": "[", "openbracket": "[",
        "rightbracket": "]", "rbracket": "]", "closebracket": "]",
        "+": "plus",
    ]

    private static let modifierAliases: [String: KeyModifiers] = [
        "cmd": .command, "command": .command, "meta": .command, "super": .command,
        "ctrl": .control, "control": .control,
        "opt": .option, "option": .option, "alt": .option,
        "shift": .shift,
        "fn": .function,
    ]

    /// Names that need shift on the US layout, mapped to the modifier they imply.
    private static let impliedByName: [String: KeyModifiers] = ["plus": .shift]

    // MARK: Lookups

    /// Lowercases and drops separators inside a single key name (`page_up` -> `pageup`, `Forward Delete` -> `forwarddelete`).
    private static func normalize(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.count == 1 { return lower }
        return String(lower.filter { $0 != "_" && $0 != " " && $0 != "-" })
    }

    /// Canonical key name for any supported name or alias, or `nil` when unknown.
    public static func canonicalName(for name: String) -> String? {
        let key = normalize(name)
        guard !key.isEmpty else { return nil }
        if canonicalCodes[key] != nil { return key }
        if let canonical = aliases[key] { return canonical }
        return nil
    }

    /// Physical virtual key code for a key name or alias (`"pgdn"`, `"esc"`, `"comma"`, `"p"`).
    public static func keyCode(for name: String) -> UInt16? {
        guard let canonical = canonicalName(for: name) else { return nil }
        return canonicalCodes[canonical]
    }

    /// Modifier for an alias such as `cmd`, `meta`, `opt`, `alt`, `ctrl`, `fn`, or `nil` when the name is not a modifier.
    public static func modifier(for name: String) -> KeyModifiers? {
        modifierAliases[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    public static func isModifierName(_ name: String) -> Bool { modifier(for: name) != nil }

    /// Every canonical key name, sorted. Useful for prompts and diagnostics.
    public static var allKeyNames: [String] { canonicalCodes.keys.sorted() }

    // MARK: Combo parsing

    /// Splits a combo into tokens. `+`, `-` and whitespace all separate tokens, but a trailing `+` or `-` that follows
    /// another separator is the key itself (`cmd++`, `cmd+-`, `ctrl--`, `-`).
    static func tokenize(_ raw: String) -> [String] {
        let chars = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard !chars.isEmpty else { return [] }

        func isSeparator(_ c: Character) -> Bool { c == "+" || c == "-" || c == " " || c == "\t" }

        var tokens: [String] = []
        var current = ""
        for (index, c) in chars.enumerated() {
            if isSeparator(c) {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                } else if (c == "+" || c == "-"), index == chars.count - 1, index == 0 || isSeparator(chars[index - 1]) {
                    tokens.append(String(c))
                }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// Parses a chord made only of modifiers (`fn`, `ctrl+option`), used for modifier-only hotkeys. `nil` if any token is a key.
    public static func parseModifiersOnly(_ combo: String) -> KeyModifiers? {
        let tokens = tokenize(combo)
        guard !tokens.isEmpty else { return nil }
        var modifiers: KeyModifiers = []
        for token in tokens {
            guard let mod = modifier(for: token) else { return nil }
            modifiers.insert(mod)
        }
        return modifiers
    }

    /// Parses `cmd+shift+p`, `cmd-shift-p`, `cmd shift p`, `ctrl+alt+delete`, `cmd+pgdn`, `page down`, `cmd++` ...
    /// Returns `nil` when no key is present or a name is unknown.
    public static func parse(_ combo: String) -> ParsedKeyCombo? {
        var modifiers: KeyModifiers = []
        var keyTokens: [String] = []
        for token in tokenize(combo) {
            if let mod = modifier(for: token) {
                modifiers.insert(mod)
            } else {
                keyTokens.append(token)
            }
        }
        guard !keyTokens.isEmpty else { return nil }

        // Multi-word key names ("page down", "forward-delete") arrive as several tokens; join them back together.
        guard let canonical = canonicalName(for: keyTokens.joined()),
              let code = canonicalCodes[canonical] else { return nil }

        let character: Character?
        switch canonical {
        case "plus": character = "+"
        default: character = canonical.count == 1 ? canonical.first : nil
        }
        return ParsedKeyCombo(
            keyName: canonical,
            keyCode: code,
            modifiers: modifiers,
            impliedModifiers: impliedByName[canonical] ?? [],
            character: character
        )
    }
}
