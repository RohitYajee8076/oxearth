import AppKit
import CoreGraphics
import Foundation
import ImageIO
import OxEarthClient
import OxEarthCore
import SwiftUI
import UniformTypeIdentifiers

/// Headless 2× Retina SwiftUI PNG Asset Exporter (`OxEarthApp --render-assets <output-dir>`).
/// Uses completely isolated deterministic sample state — never touches Keychain, UserDefaults, or Brain!
@MainActor
public enum Shots {
    public static func renderAll(to outputDir: String) -> Int32 {
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            fputs("error: failed to create output dir \(outputDir): \(error)\n", stderr)
            return 1
        }

        let popoverSample = makeSamplePopoverBrain()
        let popoverVoice = VoiceEngine()
        let popoverUI = PopoverViewModel(staticSample: true)

        let popoverContent = PopoverView(
            brain: popoverSample,
            voice: popoverVoice,
            ui: popoverUI,
            onSubmitCommand: { _, _ in },
            onOpenPill: {},
            onOpenOnboarding: {},
            onQuit: {}
        )

        let onboardingModel = OnboardingViewModel(initialStep: 4, staticSample: true)
        let onboardingContent = OnboardingView(model: onboardingModel, neutralBackdrop: true, onFinish: {})

        let statesGallery = MeridianStatesGalleryView()

        let confirmSample = PendingConfirmation(
            confirmId: "cfm-8a21",
            ticketNonce: "n-902f",
            command: "press_key",
            actionSummary: "Send Q4 Summary draft",
            intent: "Click Send on the drafted message in Mail",
            reason: "Asks for your okay before sending",
            targetFrame: RectBox(x: 420, y: 540, w: 96, h: 36),
            ttlSeconds: 30
        )
        let confirmModel = ConfirmPillModel(sample: confirmSample, remaining: 24, graceReady: true)
        let confirmContent = ConfirmPillShowcaseWrapper(model: confirmModel)

        let jobs: [(String, AnyView, ColorScheme)] = [
            ("oxearth-popover-light.png", AnyView(popoverContent), .light),
            ("oxearth-popover-dark.png", AnyView(popoverContent), .dark),
            ("oxearth-onboarding-light.png", AnyView(onboardingContent), .light),
            ("oxearth-onboarding-dark.png", AnyView(onboardingContent), .dark),
            ("oxearth-states-light.png", AnyView(statesGallery), .light),
            ("oxearth-states-dark.png", AnyView(statesGallery), .dark),
            ("oxearth-confirm-light.png", AnyView(confirmContent), .light),
            ("oxearth-confirm-dark.png", AnyView(confirmContent), .dark),
        ]

        var allOK = true
        for (filename, view, scheme) in jobs {
            let dest = dirURL.appendingPathComponent(filename)
            let themed = view.environment(\.colorScheme, scheme)
            if let bytes = renderPNG(view: themed, to: dest, scale: 2.0) {
                print("rendered \(dest.path) (\(bytes) bytes)")
            } else {
                fputs("error: failed to render \(filename)\n", stderr)
                allOK = false
            }
        }
        return allOK ? 0 : 1
    }

    private static func renderPNG<V: View>(view: V, to url: URL, scale: CGFloat) -> Int? {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cgImage = renderer.cgImage else { return nil }
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.size] as? Int
    }

    private static func makeSamplePopoverBrain() -> BrainBridge {
        let brain = BrainBridge(isolatedSample: true)
        brain.connected = true
        brain.llmConfigured = true
        brain.modelName = "Gemini Flash"
        brain.statusText = "Ready · Gemini Flash"
        brain.mode = .background
        brain.parallelBrowserOrbit = true
        brain.companionState = .working

        brain.orbits = [
            OrbitSummary(
                id: "orb-01",
                prompt: "Check San Francisco weather (Work profile)",
                lane: "auto",
                mode: "background",
                state: "done",
                statusText: "Completed",
                elapsedMs: 1200,
                steps: [
                    OrbitStepSummary(id: "s1", label: "Open Chrome (Work profile)", command: "open_chrome", status: "done", elapsedMs: 400, verified: false),
                    OrbitStepSummary(id: "s2", label: "Search today's weather", command: "ax_fill", status: "verified", elapsedMs: 800, verified: true, verifiedValue: "San Francisco weather today"),
                    OrbitStepSummary(id: "s3", label: "Read live forecast", command: "read", status: "verified", elapsedMs: 1200, verified: true),
                ],
                answer: "64°F, mostly sunny with a light coastal breeze. High 67°F / Low 53°F."
            ),
            OrbitSummary(
                id: "orb-02",
                prompt: "Draft weekly notes from calendar events",
                lane: "auto",
                mode: "background",
                state: "working",
                statusText: "Organizing notes…",
                elapsedMs: 900,
                steps: [
                    OrbitStepSummary(id: "s4", label: "Check today's Calendar schedule", command: "open_app", status: "done", elapsedMs: 400, verified: false),
                    OrbitStepSummary(id: "s5", label: "Start a clean summary in Notes", command: "ax_fill", status: "running", elapsedMs: 900, verified: false),
                ],
                answer: nil
            ),
        ]

        brain.watchers = [
            WatcherSummary(
                id: "w-export",
                name: "Video Export (Final Cut)",
                condition: "Export completes",
                actionPrompt: "Notify me when the file is ready",
                state: "watching",
                checksCount: 18,
                triggersCount: 0,
                lastChangeAt: nil,
                target: "screen"
            ),
        ]

        brain.chromeProfiles = [
            ChromeProfileInfo(directory: "Default", name: "Personal", email: "alex@example.com", gaiaName: "Alex"),
            ChromeProfileInfo(directory: "Profile 1", name: "Work", email: "alex@studio.example", gaiaName: "Alex Work"),
        ]
        return brain
    }
}

/// Presentation gallery of every Meridian Orb state for README & website visuals.
struct MeridianStatesGalleryView: View {
    @Environment(\.colorScheme) private var colorScheme

    private let states: [(OrbState, Double, Double, CGFloat, Double)] = [
        (.idle, 0.0, 0.4, 0, 0),
        (.listening, 0.78, 0.35, 0, 0),
        (.thinking, 0.0, 1.15, 0, 0),
        (.working, 0.0, 0.80, 0, 0),
        (.confirm, 0.0, 0.50, 0, 0),
        (.paused, 0.0, 0.50, 0, 0),
        (.error, 0.0, 0.25, 4.5, 0),
        (.done, 0.0, 0.50, 0, 0.88),
    ]

    var body: some View {
        let p = OxTheme.palette(for: colorScheme)

        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text("THE MERIDIAN ORB")
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(p.isDark ? p.meridianEmerald : p.buttonEmerald)
                Text("Seven states (+ Paused), readable at a glance")
                    .font(OxTheme.Typography.title)
                    .foregroundColor(p.inkPrimary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    ForEach(0..<4, id: \.self) { idx in
                        stateTile(p, entry: states[idx])
                    }
                }
                HStack(spacing: 12) {
                    ForEach(4..<8, id: \.self) { idx in
                        stateTile(p, entry: states[idx])
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 760)
        .background(p.surface)
    }

    @ViewBuilder
    private func stateTile(_ p: OxTheme.Palette, entry: (OrbState, Double, Double, CGFloat, Double)) -> some View {
        let (st, mic, phase, shake, burst) = entry
        VStack(spacing: 10) {
            ZStack {
                if st == .working {
                    // Showcase miniature silk trail dots behind the working orb
                    ForEach(0..<6, id: \.self) { i in
                        Circle()
                            .fill((i % 2 == 0 ? p.meridianEmerald : p.solarGold).opacity(0.2 + Double(i) * 0.12))
                            .frame(width: CGFloat(3 + i), height: CGFloat(3 + i))
                            .offset(x: CGFloat(-38 + i * 7), y: CGFloat(14 - i * 3))
                    }
                }
                MeridianOrbView(
                    state: st,
                    size: 46,
                    micLevel: mic,
                    phase: phase,
                    tiltDegrees: st == .working ? 14 : 0,
                    shakeOffset: shake,
                    doneBurst: burst
                )
            }
            .frame(height: 78)

            VStack(spacing: 3) {
                Text(st.title)
                    .font(OxTheme.Typography.subhead)
                    .foregroundColor(p.inkPrimary)
                Text(st.cueSummary)
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(p.inkSecondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }
}

/// Tight borderless `ConfirmPillView` render for native Light & Dusk website mounting (zero pastel backdrop!).
struct ConfirmPillShowcaseWrapper: View {
    @ObservedObject var model: ConfirmPillModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = OxTheme.palette(for: colorScheme)
        ConfirmPillView(model: model, onDecision: { _, _, _ in })
            .padding(10)
            .background(p.surface)
    }
}
