import AppKit
import OxEarthClient
import OxEarthCore
import SwiftUI

@MainActor
public final class PopoverViewModel: ObservableObject {
    @Published public var quickText: String = ""
    @Published public var showWatchComposer: Bool = false
    @Published public var watchCondition: String = ""
    @Published public var watchAction: String = ""
    @Published public var showSettingsDrawer: Bool = false
    @Published public var axTrusted: Bool = false
    @Published public var screenRecording: Bool = false
    @Published public var micGranted: Bool = false
    @Published public var orbPhase: Double = 0.0
    @Published public var expandedOrbitIds: Set<String> = []
    @Published public var copiedId: String? = nil
    /// The Command Pill shortcut as the user set it, for hint text.
    @Published public var commandPillHint: String = "⌥Space"

    public func toggleExpanded(_ orbitId: String) {
        if expandedOrbitIds.contains(orbitId) {
            expandedOrbitIds.remove(orbitId)
        } else {
            expandedOrbitIds.insert(orbitId)
        }
    }

    public func copyText(_ text: String, tag: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copiedId = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.copiedId == tag { self?.copiedId = nil }
        }
    }

    private var clockTimer: Timer?
    public let isStaticSample: Bool

    public init(staticSample: Bool = false) {
        self.isStaticSample = staticSample
        if staticSample {
            self.axTrusted = true
            self.screenRecording = true
            self.micGranted = true
            self.orbPhase = 0.65
        } else {
            refreshPermissions()
        }
    }

    public func refreshPermissions() {
        guard !isStaticSample else { return }
        axTrusted = AXInspector.isAccessibilityTrusted(prompt: false)
        screenRecording = ScreenCaptureEngine.hasScreenRecordingPermission()
        micGranted = VoiceEngine.hasVoicePermissions()
    }

    public func startClock() {
        guard !isStaticSample, clockTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.orbPhase += 1.0 / 30.0
            }
        }
        RunLoop.main.add(t, forMode: .common)
        clockTimer = t
    }

    public func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }
}

/// 372pt Atmospheric Porcelain & Dusk Oceanic Menu Bar Popover (ZERO bare `@State`).
public struct PopoverView: View {
    @ObservedObject public var brain: BrainBridge
    @ObservedObject public var voice: VoiceEngine
    @ObservedObject public var ui: PopoverViewModel

    public let onSubmitCommand: (String, String?) -> Void
    public let onOpenPill: () -> Void
    public let onOpenOnboarding: () -> Void
    public let onQuit: () -> Void
    public let onOpenSettings: () -> Void
    public let onOpenHistory: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        brain: BrainBridge,
        voice: VoiceEngine,
        ui: PopoverViewModel,
        onSubmitCommand: @escaping (String, String?) -> Void,
        onOpenPill: @escaping () -> Void,
        onOpenOnboarding: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void = {},
        onOpenHistory: @escaping () -> Void = {}
    ) {
        self.brain = brain
        self.voice = voice
        self.ui = ui
        self.onSubmitCommand = onSubmitCommand
        self.onOpenPill = onOpenPill
        self.onOpenOnboarding = onOpenOnboarding
        self.onQuit = onQuit
        self.onOpenSettings = onOpenSettings
        self.onOpenHistory = onOpenHistory
    }

    private var headerOrbState: OrbState {
        if voice.isListening { return .listening }
        return OrbState.from(brain.companionState)
    }

    public var body: some View {
        let p = OxAtlas.legacyPalette(for: colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            headerSection(p)
            commandComposerSection(p)
            if let voiceErr = voice.errorText, !voiceErr.isEmpty {
                voiceErrorBanner(p, message: voiceErr)
            }
            modeAndLaneSection(p)
            if let hold = brain.privacyHeldReason, !hold.isEmpty {
                privacyHoldBanner(p, reason: hold)
            }
            if !brain.lastAnswer.isEmpty {
                latestAnswerCard(p, text: brain.lastAnswer, ok: brain.lastTaskOK)
            }
            executionTimelineSection(p)
            ambientWatchersSection(p)
            if ui.showSettingsDrawer {
                settingsDrawerSection(p)
            }
            if !ui.axTrusted || !ui.screenRecording {
                permissionsStrip(p)
            }
            footerSection(p)
        }
        .padding(14)
        .frame(width: 372, alignment: .leading)
        .background(p.surface)
        .onAppear {
            ui.refreshPermissions()
        }
        .onDisappear {
            ui.stopClock()
        }
    }

    // MARK: - Header
    @ViewBuilder
    private func headerSection(_ p: OxTheme.Palette) -> some View {
        HStack(spacing: 10) {
            MeridianOrbView(
                state: headerOrbState,
                size: 26,
                micLevel: voice.micLevel,
                phase: ui.orbPhase
            )
            .frame(width: 34, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("OxEarth")
                        .font(OxTheme.Typography.headline)
                        .foregroundColor(p.inkPrimary)

                    HStack(spacing: 4) {
                        Circle()
                            .fill(brain.connected ? p.meridianEmerald : p.amberHold)
                            .frame(width: 6, height: 6)
                        Text(brain.connected ? "Live" : "Starting")
                            .font(OxTheme.Typography.micro)
                            .foregroundColor(brain.connected ? p.meridianEmerald : p.amberHold)
                            .fixedSize()
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(brain.connected ? p.emeraldWash : p.amberWash))
                }

                Text(brain.statusText)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Active parallel tasks count pill
            let activeCount = brain.activeOrbitCount
            if activeCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "atom")
                        .font(.system(size: 10, weight: .bold))
                    Text("\(activeCount) Active")
                        .font(OxTheme.Typography.micro)
                }
                .foregroundColor(p.stratosphereSapphire)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(p.sapphireWash)
                        .overlay(Capsule().stroke(p.stratosphereSapphire.opacity(0.28), lineWidth: 1))
                )
            }

            Button(action: onOpenOnboarding) {
                Image(systemName: "safari")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(p.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(p.lifted).overlay(Circle().stroke(p.hairline, lineWidth: 1)))
            }
            .buttonStyle(.plain)
            .help("Open setup guide")

            Button(action: { ui.showSettingsDrawer.toggle() }) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(ui.showSettingsDrawer ? p.meridianEmerald : p.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(p.lifted).overlay(Circle().stroke(p.hairline, lineWidth: 1)))
            }
            .buttonStyle(.plain)
            .help("Quick settings & Chrome profiles")
        }
    }

    // MARK: - Command & Mic Bar
    @ViewBuilder
    private func commandComposerSection(_ p: OxTheme.Palette) -> some View {
        HStack(spacing: 7) {
            Button(action: {
                voice.toggle { spoken in
                    ui.quickText = spoken
                    runQuick()
                }
            }) {
                Image(systemName: voice.isListening ? "waveform" : "mic.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(voice.isListening ? p.onAccent : p.buttonEmerald)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(voice.isListening ? p.coralCutaway : p.emeraldWash)
                    )
            }
            .buttonStyle(.plain)
            .help("Speak a command (on-device speech)")

            if ui.isStaticSample {
                Text(ui.quickText.isEmpty ? "Ask OxEarth to act, search, or watch…" : ui.quickText)
                    .font(OxTheme.Typography.body)
                    .foregroundColor(ui.quickText.isEmpty ? p.inkTertiary : p.inkPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
            } else {
                TextField("Ask OxEarth to act, search, or watch…", text: $ui.quickText)
                    .textFieldStyle(.plain)
                    .font(OxTheme.Typography.body)
                    .foregroundColor(p.inkPrimary)
                    .onSubmit { runQuick() }
            }

            Button(action: runQuick) {
                Text("Run")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.onAccent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                            .fill(p.buttonEmerald)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                        .stroke(voice.isListening ? p.stratosphereSapphire.opacity(0.6) : p.strongHairline, lineWidth: 1)
                )
        )
    }

    // MARK: - 4-Mode Picker + Parallel Browser Toggle
    @ViewBuilder
    private func modeAndLaneSection(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(OxMode.allCases) { m in
                    let selected = brain.mode == m
                    Button(action: { brain.setMode(m) }) {
                        Text(m.label)
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(selected ? (p.isDark ? p.surface : .white) : p.inkSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                                    .fill(selected ? p.inkPrimary : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                    .fill(p.sunken)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.hairline, lineWidth: 1))
            )

            HStack(spacing: 6) {
                // Hands-free "Hey Earth" wake word toggle (strictly on-device, like Siri)
                Button(action: {
                    voice.setWakeWordEnabled(!voice.wakeWordEnabled)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: voice.wakeWordEnabled ? "waveform.circle.fill" : "waveform.circle")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(voice.wakeWordEnabled ? "“Hey Earth” On" : "“Hey Earth” Off")
                            .font(OxTheme.Typography.micro)
                    }
                    .foregroundColor(voice.wakeWordEnabled ? p.meridianEmerald : p.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(voice.wakeWordEnabled ? p.emeraldWash : p.lifted)
                            .overlay(
                                Capsule().stroke(
                                    voice.wakeWordEnabled ? p.meridianEmerald.opacity(0.45) : p.hairline,
                                    lineWidth: 1
                                )
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("Say “Hey Earth” anytime to open voice hands-free (processed on-device)")

                Spacer(minLength: 4)

                // Parallel Browser toggle pill
                Button(action: { brain.parallelBrowserOrbit.toggle() }) {
                    HStack(spacing: 5) {
                        Image(systemName: brain.parallelBrowserOrbit ? "sparkles" : "globe")
                            .font(.system(size: 10, weight: .bold))
                        Text("Parallel Browser")
                            .font(OxTheme.Typography.micro)
                    }
                    .foregroundColor(brain.parallelBrowserOrbit ? p.stratosphereSapphire : p.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(brain.parallelBrowserOrbit ? p.sapphireWash : p.lifted)
                            .overlay(
                                Capsule().stroke(
                                    brain.parallelBrowserOrbit ? p.stratosphereSapphire.opacity(0.45) : p.hairline,
                                    lineWidth: 1
                                )
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("Run browser tasks alongside your desktop")
            }

            if voice.isListening {
                Text("Listening… pause ~1 s to run, press Return to run now, or click mic.")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.meridianEmerald)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(brain.mode.subtitle)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Full Scrollable Answer Card (Never Permanently Truncated!)
    @ViewBuilder
    private func latestAnswerCard(_ p: OxTheme.Palette, text: String, ok: Bool) -> some View {
        let accent = ok ? p.meridianEmerald : p.coralCutaway
        let wash = ok ? p.emeraldWash : p.coralWash
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: ok ? "text.bubble.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundColor(accent)
                Text(ok ? "ANSWER" : "WHAT HAPPENED")
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(accent)
                Spacer()
                Button(action: { ui.copyText(text, tag: "latest-answer") }) {
                    Text(ui.copiedId == "latest-answer" ? "Copied" : "Copy")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.inkPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(p.lifted).overlay(Capsule().stroke(p.hairline, lineWidth: 1)))
                }
                .buttonStyle(.plain)

                Button(action: { brain.dismissAnswer() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(p.inkTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Dismiss answer")
            }

            ScrollView(.vertical, showsIndicators: true) {
                Text(text)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(wash)
                .overlay(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                        .stroke(accent.opacity(0.32), lineWidth: 1)
                )
        )
    }

    // MARK: - Voice Error Banner
    @ViewBuilder
    private func voiceErrorBanner(_ p: OxTheme.Palette, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 11.5))
                .foregroundColor(p.coralCutaway)
            Text(message)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkPrimary)
                .lineLimit(2)
            Spacer()
            Button(action: { voice.clearError() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(p.inkTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .fill(p.coralWash)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.coralCutaway.opacity(0.4), lineWidth: 1))
        )
    }

    // MARK: - Synchronous Privacy Hold Banner
    @ViewBuilder
    private func privacyHoldBanner(_ p: OxTheme.Palette, reason: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 12))
                .foregroundColor(p.amberHold)
            Text("Password Guard is on · \(reason)")
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkPrimary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .fill(p.amberWash)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.amberHold.opacity(0.45), lineWidth: 1))
        )
    }

    // MARK: - Live Execution Timeline
    @ViewBuilder
    private func executionTimelineSection(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ACTIVITY")
                    .font(OxTheme.Typography.micro)
                    .foregroundColor(p.inkTertiary)
                Spacer()
                if !brain.orbits.isEmpty {
                    Text("\(brain.orbits.count) recent")
                        .font(OxTheme.Typography.monoSmall)
                        .foregroundColor(p.inkTertiary)
                }
            }

            if brain.orbits.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "compass.drawing")
                        .font(.system(size: 16))
                        .foregroundColor(p.meridianEmerald)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ready for your next task")
                            .font(OxTheme.Typography.subhead)
                            .foregroundColor(p.inkPrimary)
                        Text("Press \(ui.commandPillHint) anywhere, or run browser tasks alongside your desktop.")
                            .font(OxTheme.Typography.caption)
                            .foregroundColor(p.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                        .fill(p.lifted)
                        .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous).stroke(p.hairline, lineWidth: 1))
                )
            } else {
                VStack(spacing: 8) {
                    ForEach(brain.orbits.prefix(3)) { orbit in
                        orbitCard(p, orbit: orbit)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func orbitCard(_ p: OxTheme.Palette, orbit: OrbitSummary) -> some View {
        let isExpanded = ui.expandedOrbitIds.contains(orbit.id)
        let dotColor: Color = {
            switch orbit.state.lowercased() {
            case "done": return p.meridianEmerald
            case "error": return p.coralCutaway
            case "confirm", "paused": return p.amberHold
            default: return p.stratosphereSapphire
            }
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 3) {
                    Text(orbit.prompt)
                        .font(OxTheme.Typography.subhead)
                        .foregroundColor(p.inkPrimary)
                        .lineLimit(isExpanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(orbit.laneBadge)
                            .font(OxTheme.Typography.micro)
                            .foregroundColor(p.stratosphereSapphire)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(p.sapphireWash))

                        Text(String(format: "%.1f s", Double(max(100, orbit.elapsedMs)) / 1000.0))
                            .font(OxTheme.Typography.clock)
                            .foregroundColor(p.inkTertiary)

                        if !orbit.statusText.isEmpty && !isExpanded {
                            Text("· \(orbit.statusText)")
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(p.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                if orbit.isActive {
                    Button(action: {
                        brain.stopTask(orbitId: orbit.id, reason: "Stopped from popover")
                    }) {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5))
                            Text("Stop")
                                .font(OxTheme.Typography.micro)
                        }
                        .foregroundColor(p.coralCutaway)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(p.coralWash)
                                .overlay(Capsule().stroke(p.coralCutaway.opacity(0.35), lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 5) {
                        if orbit.state.lowercased() == "done" {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(p.meridianEmerald)
                        }
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(p.inkTertiary)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                ui.toggleExpanded(orbit.id)
            }

            if isExpanded && !orbit.statusText.isEmpty && orbit.statusText != (orbit.answer ?? "") {
                Text(orbit.statusText)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Per-step live elapsed clocks + Verified badges (all steps when expanded!)
            if !orbit.steps.isEmpty {
                let shownSteps = isExpanded ? orbit.steps : Array(orbit.steps.suffix(4))
                VStack(spacing: 4) {
                    ForEach(shownSteps) { step in
                        HStack(spacing: 6) {
                            Image(systemName: stepIcon(step))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(stepColor(p, step))
                                .frame(width: 12)

                            Text(step.label)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(p.inkPrimary)
                                .lineLimit(isExpanded ? nil : 1)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 4)

                            if step.verified {
                                Text("Verified")
                                    .font(OxTheme.Typography.micro)
                                    .foregroundColor(p.meridianEmerald)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(p.emeraldWash))
                            }

                            Text(step.formattedClock)
                                .font(OxTheme.Typography.clock)
                                .foregroundColor(p.inkTertiary)
                                .frame(minWidth: 34, alignment: .trailing)
                        }
                    }
                }
                .padding(.top, 2)
            }

            // Expandable Full Answer Card (click to read complete answer + Copy button!)
            if let ans = orbit.answer, !ans.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "text.quote")
                            .font(.system(size: 10.5))
                            .foregroundColor(p.meridianEmerald)
                            .padding(.top, 2)
                        if isExpanded {
                            ScrollView(.vertical, showsIndicators: true) {
                                Text(ans)
                                    .font(OxTheme.Typography.caption)
                                    .foregroundColor(p.inkPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 200)
                        } else {
                            Text(ans)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(p.inkPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                                .lineLimit(3)
                        }
                    }
                    HStack(spacing: 8) {
                        Button(action: { ui.toggleExpanded(orbit.id) }) {
                            Text(isExpanded ? "Show less" : "Show full answer")
                                .font(OxTheme.Typography.micro)
                                .foregroundColor(p.meridianEmerald)
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button(action: { ui.copyText(ans, tag: orbit.id) }) {
                            Text(ui.copiedId == orbit.id ? "Copied" : "Copy")
                                .font(OxTheme.Typography.micro)
                                .foregroundColor(p.inkPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(p.lifted).overlay(Capsule().stroke(p.hairline, lineWidth: 1)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                        .fill(p.emeraldWash)
                        .overlay(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                                .stroke(p.meridianEmerald.opacity(0.24), lineWidth: 1)
                        )
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                .fill(p.lifted)
                .overlay(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.md, style: .continuous)
                        .stroke(orbit.isActive ? p.stratosphereSapphire.opacity(0.32) : p.hairline, lineWidth: 1)
                )
        )
    }

    // MARK: - Ambient Watchers Strip
    @ViewBuilder
    private func ambientWatchersSection(_ p: OxTheme.Palette) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 10))
                        .foregroundColor(p.solarGold)
                    Text("SCREEN WATCHES")
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.inkTertiary)
                }

                Spacer()

                Button(action: { ui.showWatchComposer.toggle() }) {
                    HStack(spacing: 3) {
                        Image(systemName: ui.showWatchComposer ? "minus" : "plus")
                            .font(.system(size: 9, weight: .bold))
                        Text(ui.showWatchComposer ? "Close" : "Watch")
                            .font(OxTheme.Typography.micro)
                    }
                    .foregroundColor(p.solarGold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(p.goldWash))
                }
                .buttonStyle(.plain)
            }

            if ui.showWatchComposer {
                VStack(spacing: 6) {
                    TextField("Watch when… (e.g. build turns green or price drops)", text: $ui.watchCondition)
                        .textFieldStyle(.plain)
                        .font(OxTheme.Typography.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.xs, style: .continuous)
                                .fill(p.sunken)
                        )
                    HStack(spacing: 6) {
                        TextField("Then do… (e.g. notify me)", text: $ui.watchAction)
                            .textFieldStyle(.plain)
                            .font(OxTheme.Typography.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: OxTheme.Radius.xs, style: .continuous)
                                    .fill(p.sunken)
                            )
                        Button("Start watch") {
                            brain.startWatcher(
                                name: String(ui.watchCondition.prefix(24)),
                                condition: ui.watchCondition,
                                actionPrompt: ui.watchAction
                            )
                            ui.watchCondition = ""
                            ui.watchAction = ""
                            ui.showWatchComposer = false
                        }
                        .font(OxTheme.Typography.micro)
                        .foregroundColor(p.onAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: OxTheme.Radius.xs).fill(p.buttonGold))
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                        .fill(p.lifted)
                        .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.hairline, lineWidth: 1))
                )
            }

            let activeWatchers = brain.watchers.filter(\.isActive)
            if activeWatchers.isEmpty && !ui.showWatchComposer {
                HStack(spacing: 8) {
                    Text("Quiet local watches use no model calls until something changes.")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                        .fill(p.sunken.opacity(0.7))
                )
            } else {
                // Every active watch is listed so each one keeps its own Stop button.
                if activeWatchers.count > 3 {
                    ScrollView {
                        VStack(spacing: 7) {
                            ForEach(activeWatchers) { w in watcherRow(p, watcher: w) }
                        }
                    }
                    .frame(maxHeight: 168)
                } else {
                    ForEach(activeWatchers) { w in watcherRow(p, watcher: w) }
                }
            }
        }
    }

    @ViewBuilder
    private func watcherRow(_ p: OxTheme.Palette, watcher w: WatcherSummary) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(w.state == "triggered" ? p.meridianEmerald : p.solarGold)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(w.name)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkPrimary)
                    .lineLimit(1)
                Text("\(w.condition) · \(w.checksCount) \(w.checksCount == 1 ? "check" : "checks")")
                    .font(OxTheme.Typography.monoSmall)
                    .foregroundColor(p.inkTertiary)
                    .lineLimit(1)
            }
            Spacer()
            Text(w.state == "triggered" ? "Triggered" : "Watching")
                .font(OxTheme.Typography.micro)
                .foregroundColor(w.state == "triggered" ? p.meridianEmerald : p.solarGold)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(w.state == "triggered" ? p.emeraldWash : p.goldWash))
            Button(action: { brain.stopWatcher(id: w.id) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(p.inkSecondary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("Stop this watch")
            .accessibilityLabel("Stop watch \(w.name)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    // MARK: - Quick Settings Drawer (Chrome Profiles + Security Summary)
    @ViewBuilder
    private func settingsDrawerSection(_ p: OxTheme.Palette) -> some View {
        let profiles = brain.allChromeProfiles
        VStack(alignment: .leading, spacing: 6) {
            Text("CHROME PROFILES (\(profiles.count))")
                .font(OxTheme.Typography.micro)
                .foregroundColor(p.inkTertiary)
            if profiles.isEmpty {
                Text("No Chrome profiles found yet.")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
            } else if profiles.count > 6 {
                // Every profile is listed; a long list scrolls instead of growing the popover.
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(profiles) { prof in profileRow(p, prof) }
                    }
                }
                .frame(maxHeight: 150)
            } else {
                ForEach(profiles) { prof in profileRow(p, prof) }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous)
                .fill(p.sunken)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.sm, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    @ViewBuilder
    private func profileRow(_ p: OxTheme.Palette, _ prof: ChromeProfileInfo) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 11))
                .foregroundColor(p.stratosphereSapphire)
            Text(prof.displayLabel)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkPrimary)
                .lineLimit(1)
            Spacer()
            Text(prof.directory)
                .font(OxTheme.Typography.monoSmall)
                .foregroundColor(p.inkTertiary)
        }
    }

    // MARK: - Permissions Warning Strip
    @ViewBuilder
    private func permissionsStrip(_ p: OxTheme.Palette) -> some View {
        VStack(spacing: 5) {
            if !ui.axTrusted {
                permissionRow(p, title: "Accessibility needed to click & check results") {
                    _ = AXInspector.isAccessibilityTrusted(prompt: true)
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(u)
                    }
                    ui.refreshPermissions()
                }
            }
            if !ui.screenRecording {
                permissionRow(p, title: "Screen Recording needed to see your screen") {
                    _ = ScreenCaptureEngine.requestScreenRecordingPermission()
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(u)
                    }
                    ui.refreshPermissions()
                }
            }
        }
    }

    @ViewBuilder
    private func permissionRow(_ p: OxTheme.Palette, title: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 11.5))
                .foregroundColor(p.amberHold)
            Text(title)
                .font(OxTheme.Typography.caption)
                .foregroundColor(p.inkPrimary)
                .lineLimit(1)
            Spacer()
            Button("Grant", action: action)
                .font(OxTheme.Typography.micro)
                .foregroundColor(p.onAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(p.buttonAmber))
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                .fill(p.lifted)
                .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous).stroke(p.amberHold.opacity(0.35), lineWidth: 1))
        )
    }

    // MARK: - Footer
    @ViewBuilder
    private func footerSection(_ p: OxTheme.Palette) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onOpenPill) {
                    HStack(spacing: 5) {
                        Image(systemName: "command")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Prompt (\(ui.commandPillHint))")
                            .font(OxTheme.Typography.caption)
                    }
                    .foregroundColor(p.inkPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                            .fill(p.lifted)
                            .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous).stroke(p.hairline, lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)

                Spacer()

                footerLink(p, title: "History", icon: "clock.arrow.circlepath", action: onOpenHistory)
                    .help("Past tasks, with every step and check")
                footerLink(p, title: "Settings", icon: "gearshape", action: onOpenSettings)
                    .help("Settings (⌘,)")
            }

            HStack(spacing: 8) {
                Button(action: { brain.stopTask(orbitId: nil, reason: "Esc×2 / Popover stop") }) {
                    Text("Stop all (Esc × 2)")
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                                .fill(p.sunken)
                        )
                }
                .buttonStyle(.plain)

                Spacer()

                Button("Quit", action: onQuit)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkTertiary)
                    .buttonStyle(.plain)
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func footerLink(_ p: OxTheme.Palette, title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(OxTheme.Typography.caption)
            }
            .foregroundColor(p.inkPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous)
                    .fill(p.lifted)
                    .overlay(RoundedRectangle(cornerRadius: OxTheme.Radius.xs + 2, style: .continuous).stroke(p.hairline, lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers
    private func runQuick() {
        if voice.isListening { voice.cancelListening() }
        let q = ui.quickText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        ui.quickText = ""
        let lane = brain.parallelBrowserOrbit ? "cdp" : nil
        onSubmitCommand(q, lane)
    }

    private func shortModel(_ full: String) -> String {
        if full.count <= 20 { return full }
        return String(full.prefix(19)) + "…"
    }

    private func stepIcon(_ step: OrbitStepSummary) -> String {
        switch step.status.lowercased() {
        case "verified": return "checkmark.seal.fill"
        case "done": return "checkmark.circle.fill"
        case "error", "failed": return "xmark.circle.fill"
        case "confirm": return "hand.raised.fill"
        default: return "arrow.triangle.2.circlepath"
        }
    }

    private func stepColor(_ p: OxTheme.Palette, _ step: OrbitStepSummary) -> Color {
        switch step.status.lowercased() {
        case "verified", "done": return p.meridianEmerald
        case "error", "failed": return p.coralCutaway
        case "confirm": return p.amberHold
        default: return p.stratosphereSapphire
        }
    }
}
