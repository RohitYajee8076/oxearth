import SwiftUI

/// OxEarth "Living Cartography / Atmospheric Porcelain" Design Token System.
public enum OxTheme {
    public struct Palette: Sendable {
        public let isDark: Bool

        // Surfaces
        public let surface: Color
        public let lifted: Color
        public let sunken: Color
        public let hairline: Color
        public let strongHairline: Color

        // Ink
        public let inkPrimary: Color
        public let inkSecondary: Color
        public let inkTertiary: Color

        // Signature Accents
        public let meridianEmerald: Color
        public let stratosphereSapphire: Color
        public let solarGold: Color
        public let amberHold: Color
        public let coralCutaway: Color

        // Accessible filled-button tokens (WCAG AA >= 4.5:1 for `onAccent` text on every `button*` fill)
        public let onAccent: Color
        public let buttonEmerald: Color
        public let buttonAmber: Color
        public let buttonGold: Color
        public let buttonSapphire: Color

        // Soft tint washes
        public let emeraldWash: Color
        public let sapphireWash: Color
        public let goldWash: Color
        public let amberWash: Color
        public let coralWash: Color

        // Horizon Gradient Stops
        public let horizonStops: [Color]

        public var horizonGradient: LinearGradient {
            LinearGradient(
                colors: horizonStops,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }

        public var meridianGradient: LinearGradient {
            LinearGradient(
                colors: [meridianEmerald, stratosphereSapphire],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    // MARK: - Canonical Light Porcelain Tokens
    public static let lightPorcelain = Palette(
        isDark: false,
        surface: Color(hex: 0xFAF8F4),
        lifted: Color(hex: 0xFFFFFF),
        sunken: Color(hex: 0xEFECE5),
        hairline: Color(hex: 0x141A22).opacity(0.10),
        strongHairline: Color(hex: 0x141A22).opacity(0.18),
        inkPrimary: Color(hex: 0x141A22),
        inkSecondary: Color(hex: 0x515B69),
        inkTertiary: Color(hex: 0x5C6573),
        meridianEmerald: Color(hex: 0x0D9F78),
        stratosphereSapphire: Color(hex: 0x2563EB),
        solarGold: Color(hex: 0xD49623),
        amberHold: Color(hex: 0xE08E00),
        coralCutaway: Color(hex: 0xDC354E),
        onAccent: Color(hex: 0xFFFFFF),
        buttonEmerald: Color(hex: 0x0B7A5D),
        buttonAmber: Color(hex: 0x9A5B00),
        buttonGold: Color(hex: 0x8A6200),
        buttonSapphire: Color(hex: 0x1D4ED8),
        emeraldWash: Color(hex: 0x0D9F78).opacity(0.11),
        sapphireWash: Color(hex: 0x2563EB).opacity(0.10),
        goldWash: Color(hex: 0xD49623).opacity(0.13),
        amberWash: Color(hex: 0xE08E00).opacity(0.13),
        coralWash: Color(hex: 0xDC354E).opacity(0.11),
        horizonStops: [
            Color(hex: 0xDCEEFF), // Glacier Mist
            Color(hex: 0xD7F2EA), // Pale Jade
            Color(hex: 0xF7EFE2), // Sunlit Sand
        ]
    )

    // MARK: - Canonical Dusk Oceanic Tokens
    public static let duskOceanic = Palette(
        isDark: true,
        surface: Color(hex: 0x0D141D),
        lifted: Color(hex: 0x15202E),
        sunken: Color(hex: 0x090F17),
        hairline: Color(hex: 0xF3F6FA).opacity(0.11),
        strongHairline: Color(hex: 0xF3F6FA).opacity(0.20),
        inkPrimary: Color(hex: 0xF3F6FA),
        inkSecondary: Color(hex: 0x9EABB9),
        inkTertiary: Color(hex: 0x8190A0),
        meridianEmerald: Color(hex: 0x22C997),
        stratosphereSapphire: Color(hex: 0x60A5FA),
        solarGold: Color(hex: 0xF5BC4A),
        amberHold: Color(hex: 0xF59E0B),
        coralCutaway: Color(hex: 0xF25C71),
        onAccent: Color(hex: 0x0B1218),
        buttonEmerald: Color(hex: 0x22C997),
        buttonAmber: Color(hex: 0xF59E0B),
        buttonGold: Color(hex: 0xF5BC4A),
        buttonSapphire: Color(hex: 0x60A5FA),
        emeraldWash: Color(hex: 0x22C997).opacity(0.15),
        sapphireWash: Color(hex: 0x60A5FA).opacity(0.15),
        goldWash: Color(hex: 0xF5BC4A).opacity(0.16),
        amberWash: Color(hex: 0xF59E0B).opacity(0.17),
        coralWash: Color(hex: 0xF25C71).opacity(0.16),
        horizonStops: [
            Color(hex: 0x0C1724), // Dusk Deep Twilight
            Color(hex: 0x122D38), // Aurora Teal
            Color(hex: 0x0D141D), // Oceanic Floor
        ]
    )

    public static func palette(for scheme: ColorScheme) -> Palette {
        scheme == .dark ? duskOceanic : lightPorcelain
    }

    // MARK: - Typography Scale
    public enum Typography {
        public static let display = Font.system(size: 26, weight: .semibold, design: .rounded)
        public static let title = Font.system(size: 18, weight: .semibold, design: .rounded)
        public static let headline = Font.system(size: 14.5, weight: .semibold, design: .rounded)
        public static let subhead = Font.system(size: 12.5, weight: .medium, design: .default)
        public static let body = Font.system(size: 12.5, weight: .regular, design: .default)
        public static let caption = Font.system(size: 11, weight: .medium, design: .default)
        public static let micro = Font.system(size: 10, weight: .semibold, design: .default)
        public static let mono = Font.system(size: 11.5, weight: .medium, design: .monospaced)
        public static let monoSmall = Font.system(size: 10.5, weight: .medium, design: .monospaced)
        public static let clock = Font.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit()
    }

    // MARK: - Corner Radii
    public enum Radius {
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 10
        public static let md: CGFloat = 14
        public static let lg: CGFloat = 18
        public static let xl: CGFloat = 24
        public static let pill: CGFloat = 999
    }

    // MARK: - Spacing Scale
    public enum Spacing {
        public static let xxs: CGFloat = 4
        public static let xs: CGFloat = 8
        public static let sm: CGFloat = 12
        public static let md: CGFloat = 16
        public static let lg: CGFloat = 22
        public static let xl: CGFloat = 28
    }

    // MARK: - Reduced-Motion-Aware Springs & Motion
    public enum Motion {
        public static let floatPeriod: Double = 3.6
        public static let confirmGracePeriod: TimeInterval = 0.50

        public static func spring(reducedMotion: Bool, response: Double = 0.36, damping: Double = 0.80) -> Animation {
            reducedMotion
                ? .easeOut(duration: 0.14)
                : .spring(response: response, dampingFraction: damping)
        }

        public static func snappy(reducedMotion: Bool) -> Animation {
            spring(reducedMotion: reducedMotion, response: 0.24, damping: 0.84)
        }

        public static func gentle(reducedMotion: Bool) -> Animation {
            spring(reducedMotion: reducedMotion, response: 0.52, damping: 0.82)
        }
    }
}

public extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
